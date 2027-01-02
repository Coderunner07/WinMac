// WinMac by sahib453 and the WinMac contributors, https://github.com/sahib453/WinMac. GPL-3.0-or-later, credit required: see NOTICE.
//! Wine can signal that spatial audio is ready before a full period fits.
//! Retry just that failure briefly so the title can keep its existing stream.
//! The Mac launcher sets WINMAC_AUDIO_STEADY. Diagnostics can also observe
//! the original behavior with retries disabled.
//!
//! It can also give the title a period it cannot take, see [`max_period`].

mod queued;

use std::ffi::c_void;
use std::os::windows::io::{AsRawHandle, FromRawHandle, OwnedHandle};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::time::{Duration, Instant};

use windows::Win32::Foundation::{DUPLICATE_SAME_ACCESS, DuplicateHandle, E_POINTER, HANDLE};
use windows::Win32::Media::Audio::{
    AUDCLNT_E_BUFFER_TOO_LARGE, AUDCLNT_E_DEVICE_INVALIDATED, AudioObjectType, DEVICE_STATE,
    EDataFlow, ERole, IAudioClient, IAudioClient3, IAudioFormatEnumerator, IMMDevice,
    IMMDevice_Impl, IMMDeviceCollection, IMMDeviceEnumerator, IMMDeviceEnumerator_Impl,
    IMMNotificationClient, ISpatialAudioClient, ISpatialAudioClient_Impl, ISpatialAudioObject,
    ISpatialAudioObjectRenderStream, ISpatialAudioObjectRenderStream_Impl,
    ISpatialAudioObjectRenderStreamBase_Impl, SpatialAudioObjectRenderStreamActivationParams,
    WAVEFORMATEX,
};
use windows::Win32::System::Com::StructuredStorage::PROPVARIANT;
use windows::Win32::System::Com::{CLSCTX, CLSCTX_ALL, CoTaskMemFree, STGM};
use windows::Win32::System::Threading::{GetCurrentProcess, ResetEvent};
use windows::Win32::System::Variant::VT_BLOB;
use windows::Win32::UI::Shell::PropertiesSystem::IPropertyStore;
use windows::core::{GUID, Interface, PCWSTR, PWSTR, Ref, Result, implement};

/// How long a full buffer is waited out before the title is told.
const RETRY_FOR: Duration = Duration::from_millis(40);

/// Calls that met a full buffer, and those that still failed after [`RETRY_FOR`].
static WAITED: AtomicU64 = AtomicU64::new(0);
static GAVE_UP: AtomicU64 = AtomicU64::new(0);

static STREAMS: AtomicU64 = AtomicU64::new(0);
static MAX_WAIT_US: AtomicU64 = AtomicU64::new(0);

pub(super) fn on() -> bool {
    queued::enabled() || super::super::apu::audio_diag_on() || retry() || output_marked() || max_period() != 0
}

/// The thread that writes the stream's periods is told apart for `WINMAC_SLEEP_DIRECT` and `WINMAC_AUDIO_OUTPUT_RT`.
fn output_marked() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| {
        super::super::sleep_direct::on() || std::env::var_os("WINMAC_AUDIO_OUTPUT_RT").is_some_and(|v| v == "1")
    })
}

fn retry() -> bool {
    static ON: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    *ON.get_or_init(|| std::env::var("WINMAC_AUDIO_STEADY").as_deref() == Ok("1"))
}

/// `WINMAC_AUDIO_MAX_PERIOD`: the longest period the title's output may get, in frames at 48 kHz. 0 is any.
///
/// The title holds four blocks of 256 frames between its mixer and its output. The mixer adds a block when one
/// fits. The output takes a period when more than a whole one is held, and plays silence otherwise, without an
/// error. Over 768 frames both can wait for each other for good, and with the mixer every thread that hands it
/// commands, the main thread among them: the picture stands still until the title's own hang check ends it.
///
/// Wine 12 makes such periods. It reads the device's buffer in the device's rate, and when a stream opens it sets
/// that buffer to as many frames as the period has at the stream's 48 kHz. A headset at 24 kHz (in a call) goes
/// from 10 to 20 ms that way, and an output at 44.1 kHz grows by 9% with each stream the title opens.
fn max_period() -> u32 {
    static MAX: std::sync::OnceLock<u32> = std::sync::OnceLock::new();
    *MAX.get_or_init(|| std::env::var("WINMAC_AUDIO_MAX_PERIOD").ok().and_then(|v| v.trim().parse().ok()).unwrap_or(0))
}

/// The period a stream on `device` gets, in frames at 48 kHz.
fn period(device: &IMMDevice) -> Option<u32> {
    let mut period = 0;
    // SAFETY: calls on a live device with an out pointer of ours.
    unsafe {
        let client: IAudioClient = device.Activate(CLSCTX_ALL, None).ok()?;
        client.GetDevicePeriod(Some(&mut period), None).ok()?;
    }
    // In units of 100 ns, rounded as Wine's spatial stream rounds it.
    u32::try_from((period * 48 + 5_000) / 10_000).ok()
}

/// Sets `device`'s buffer back to 10 ms: Wine does that when a stream opens in the device's own format with such a
/// period. The stream goes again at once, the buffer stays.
fn shorten(device: &IMMDevice) -> Result<()> {
    // SAFETY: calls on a live device; the format is read and passed on before it is given back.
    unsafe {
        let client: IAudioClient3 = device.Activate(CLSCTX_ALL, None)?;
        let format = client.GetMixFormat()?;
        let set = client.InitializeSharedAudioStream(0, (*format).nSamplesPerSec / 100, format, None);
        CoTaskMemFree(Some(format as *const c_void));
        set
    }
}

fn report() {
    tracing::info!(
        streams = STREAMS.load(Ordering::Relaxed),
        full = WAITED.load(Ordering::Relaxed),
        returned_full = GAVE_UP.load(Ordering::Relaxed),
        max_wait_us = MAX_WAIT_US.swap(0, Ordering::Relaxed),
        retry = retry(),
        "spatial audio diag"
    );
}

/// The host's enumerator, its default render device's spatial streams kept steady.
pub(super) fn wrap(host: IMMDeviceEnumerator) -> IMMDeviceEnumerator {
    SteadyEnumerator { host }.into()
}

#[implement(IMMDeviceEnumerator)]
struct SteadyEnumerator {
    host: IMMDeviceEnumerator,
}

impl IMMDeviceEnumerator_Impl for SteadyEnumerator_Impl {
    fn EnumAudioEndpoints(&self, flow: EDataFlow, mask: DEVICE_STATE) -> Result<IMMDeviceCollection> {
        // SAFETY: a plain call on the host's live enumerator.
        unsafe { self.host.EnumAudioEndpoints(flow, mask) }
    }
    fn GetDefaultAudioEndpoint(&self, flow: EDataFlow, role: ERole) -> Result<IMMDevice> {
        // SAFETY: as above.
        let device = unsafe { self.host.GetDefaultAudioEndpoint(flow, role) }?;
        Ok(SteadyDevice { host: device, max: max_period() }.into())
    }
    fn GetDevice(&self, id: &PCWSTR) -> Result<IMMDevice> {
        // SAFETY: as above, with the title's id.
        let device = unsafe { self.host.GetDevice(*id) }?;
        Ok(SteadyDevice { host: device, max: max_period() }.into())
    }
    fn RegisterEndpointNotificationCallback(&self, client: Ref<IMMNotificationClient>) -> Result<()> {
        // SAFETY: as above, with the title's callback.
        unsafe { self.host.RegisterEndpointNotificationCallback(client.as_ref()) }
    }
    fn UnregisterEndpointNotificationCallback(&self, client: Ref<IMMNotificationClient>) -> Result<()> {
        // SAFETY: as above.
        unsafe { self.host.UnregisterEndpointNotificationCallback(client.as_ref()) }
    }
}

#[implement(IMMDevice)]
struct SteadyDevice {
    host: IMMDevice,
    /// [`max_period`]
    max: u32,
}

impl IMMDevice_Impl for SteadyDevice_Impl {
    fn Activate(&self, iid: *const GUID, context: CLSCTX, params: *const PROPVARIANT, out: *mut *mut c_void) -> Result<()> {
        if iid.is_null() || out.is_null() {
            return Err(E_POINTER.into());
        }
        // SAFETY: the title's GUID, out pointer and parameters, passed to the host's live device.
        unsafe {
            if *iid != ISpatialAudioClient::IID {
                return (Interface::vtable(&self.host).Activate)(Interface::as_raw(&self.host), iid, context, params, out).ok();
            }
            let client: ISpatialAudioClient = self.host.Activate(context, (!params.is_null()).then_some(params))?;
            let wrapped: ISpatialAudioClient = SteadyClient { host: client, device: self.host.clone(), max: self.max }.into();
            *out = wrapped.into_raw();
        }
        Ok(())
    }
    fn OpenPropertyStore(&self, access: STGM) -> Result<IPropertyStore> {
        // SAFETY: a plain call on the host's live device.
        unsafe { self.host.OpenPropertyStore(access) }
    }
    fn GetId(&self) -> Result<PWSTR> {
        // SAFETY: as above.
        unsafe { self.host.GetId() }
    }
    fn GetState(&self) -> Result<DEVICE_STATE> {
        // SAFETY: as above.
        unsafe { self.host.GetState() }
    }
}

/// Static speaker directions when the host has no positions. LFE is non-directional.
#[allow(non_upper_case_globals)]
pub(super) fn speaker_position(kind: AudioObjectType) -> Option<(f32, f32, f32)> {
    use windows::Win32::Media::Audio::*;
    // cos(30°) keeps the front and rear pairs on the unit circle.
    let a = 0.8660254;
    // 1 / sqrt(3) normalizes the diagonal height channels.
    let b = 0.57735026;
    Some(match kind {
        AudioObjectType_FrontLeft => (-0.5, 0., -a),
        AudioObjectType_FrontRight => (0.5, 0., -a),
        AudioObjectType_FrontCenter => (0., 0., -1.),
        AudioObjectType_LowFrequency => (0., 0., 0.),
        AudioObjectType_SideLeft => (-1., 0., 0.),
        AudioObjectType_SideRight => (1., 0., 0.),
        AudioObjectType_BackLeft => (-0.5, 0., a),
        AudioObjectType_BackRight => (0.5, 0., a),
        AudioObjectType_BackCenter => (0., 0., 1.),
        AudioObjectType_TopFrontLeft => (-b, b, -b),
        AudioObjectType_TopFrontRight => (b, b, -b),
        AudioObjectType_TopBackLeft => (-b, b, b),
        AudioObjectType_TopBackRight => (b, b, b),
        AudioObjectType_BottomFrontLeft => (-b, -b, -b),
        AudioObjectType_BottomFrontRight => (b, -b, -b),
        AudioObjectType_BottomBackLeft => (-b, -b, b),
        AudioObjectType_BottomBackRight => (b, -b, b),
        _ => return None,
    })
}

#[implement(ISpatialAudioClient)]
struct SteadyClient {
    device: IMMDevice,
    host: ISpatialAudioClient,
    max: u32,
}

impl ISpatialAudioClient_Impl for SteadyClient_Impl {
    fn GetStaticObjectPosition(&self, kind: AudioObjectType, x: *mut f32, y: *mut f32, z: *mut f32) -> Result<()> {
        if queued::enabled() && (x.is_null() || y.is_null() || z.is_null()) {
            return Err(E_POINTER.into());
        }
        // SAFETY: the title's out pointers, passed to the host's live client.
        let result = unsafe { self.host.GetStaticObjectPosition(kind, x, y, z) };
        if queued::enabled()
            && matches!(&result, Err(e) if e.code() == windows::Win32::Foundation::E_NOTIMPL)
            && let Some(position) = speaker_position(kind)
        {
            // SAFETY: all three caller-provided outputs are non-null.
            unsafe { (*x, *y, *z) = position; }
            return Ok(());
        }
        result
    }
    fn GetNativeStaticObjectTypeMask(&self) -> Result<AudioObjectType> {
        // SAFETY: a plain call on the host's live client.
        unsafe { self.host.GetNativeStaticObjectTypeMask() }
    }
    fn GetMaxDynamicObjectCount(&self) -> Result<u32> {
        // SAFETY: as above.
        unsafe { self.host.GetMaxDynamicObjectCount() }
    }
    fn GetSupportedAudioObjectFormatEnumerator(&self) -> Result<IAudioFormatEnumerator> {
        // SAFETY: as above.
        unsafe { self.host.GetSupportedAudioObjectFormatEnumerator() }
    }
    fn GetMaxFrameCount(&self, format: *const WAVEFORMATEX) -> Result<u32> {
        // SAFETY: the title's format, passed on.
        unsafe {
            let native = self.host.GetMaxFrameCount(format)?;
            if queued::enabled() && queued::supports(format) {
                return Ok(queued::FRAMES);
            }
            Ok(native)
        }
    }
    fn IsAudioObjectFormatSupported(&self, format: *const WAVEFORMATEX) -> Result<()> {
        // SAFETY: as above.
        unsafe { self.host.IsAudioObjectFormatSupported(format) }
    }
    fn IsSpatialAudioStreamAvailable(&self, stream: *const GUID, params: *const PROPVARIANT) -> Result<()> {
        // SAFETY: the title's GUID and parameters, passed on.
        unsafe { self.host.IsSpatialAudioStreamAvailable(stream, (!params.is_null()).then_some(params)) }
    }
    fn ActivateSpatialAudioStream(&self, params: *const PROPVARIANT, iid: *const GUID, out: *mut *mut c_void) -> Result<()> {
        if iid.is_null() || out.is_null() {
            return Err(E_POINTER.into());
        }
        // SAFETY: the title's parameters go to the host's live client; the stream it makes is wrapped and
        // handed out as the interface the title asked for.
        unsafe {
            if *iid != ISpatialAudioObjectRenderStream::IID {
                return (Interface::vtable(&self.host).ActivateSpatialAudioStream)(
                    Interface::as_raw(&self.host), params, iid, out,
                ).ok();
            }
            *out = std::ptr::null_mut();
            let mut frames = if self.max != 0 { period(&self.device).unwrap_or(0) } else { 0 };
            if frames > self.max {
                let long = frames;
                let set = shorten(&self.device);
                frames = period(&self.device).unwrap_or(long);
                tracing::info!(long, frames, ?set, "sound output: a period this long stops the title, set back");
            }
            if queued::enabled() && let Some(stream) = queued::open(&self.device, params)? {
                *out = stream.into_raw();
                return Ok(());
            }
            // The device refused: the title fills WinMac's queue, 256 frames at a time. Should that not open, the
            // stream below reports the long period as an error (see `BeginUpdatingAudioObjects`).
            if frames > self.max && let Ok(Some(stream)) = queued::open(&self.device, params) {
                tracing::warn!(frames, "sound output: a period this long stops the title, it goes through the queue");
                *out = stream.into_raw();
                return Ok(());
            }
            let stream: ISpatialAudioObjectRenderStream = self.host.ActivateSpatialAudioStream(params)?;
            let streams = STREAMS.fetch_add(1, Ordering::Relaxed) + 1;
            if self.max != 0 {
                tracing::info!(streams, frames, "sound output: stream opened");
            }
            if super::super::apu::audio_diag_on() && streams.is_power_of_two() {
                tracing::info!(streams, retry = retry(), "spatial audio stream opened");
            }
            let wrapped: ISpatialAudioObjectRenderStream = SteadyStream {
                host: stream,
                event: dup_stream_event(params),
                retried: AtomicBool::new(false),
                max: self.max,
            }
            .into();
            *out = wrapped.into_raw();
            Ok(())
        }
    }
}

/// Duplicate the caller's spatial-audio event handle from `ActivateSpatialAudioStream`'s
/// `PROPVARIANT` blob so `SteadyStream` can clear a stale timer wake after a full-buffer retry.
// SAFETY: `params` is the caller's activation parameter pointer for the duration of this call.
unsafe fn dup_stream_event(params: *const PROPVARIANT) -> Option<OwnedHandle> {
    if params.is_null() {
        return None;
    }
    // SAFETY: inspect the variant tag and blob size before reading the packed struct.
    let raw = unsafe {
        let v = &(*params).Anonymous.Anonymous;
        if v.vt != VT_BLOB {
            return None;
        }
        let b = v.Anonymous.blob;
        if b.pBlobData.is_null()
            || (b.cbSize as usize) < size_of::<SpatialAudioObjectRenderStreamActivationParams>()
        {
            return None;
        }
        b.pBlobData
            .cast::<SpatialAudioObjectRenderStreamActivationParams>()
            .read_unaligned()
            .EventHandle
    };
    if raw.is_invalid() {
        return None;
    }
    let mut dup = HANDLE::default();
    // SAFETY: `raw` is a live event handle passed by the caller; DuplicateHandle creates an
    // independent reference to the same kernel event object owned by `SteadyStream`.
    unsafe {
        let me = GetCurrentProcess();
        DuplicateHandle(me, raw, me, &mut dup, 0, false, DUPLICATE_SAME_ACCESS).ok()?;
        Some(OwnedHandle::from_raw_handle(dup.0))
    }
}

fn reset_stale_event(event: Option<&OwnedHandle>) {
    let Some(h) = event else { return };
    // SAFETY: `h` is an OwnedHandle duplicated from the stream's live EventHandle.
    let _ = unsafe { ResetEvent(HANDLE(h.as_raw_handle())) };
}

#[implement(ISpatialAudioObjectRenderStream)]
struct SteadyStream {
    host: ISpatialAudioObjectRenderStream,
    event: Option<OwnedHandle>,
    retried: AtomicBool,
    max: u32,
}

impl ISpatialAudioObjectRenderStreamBase_Impl for SteadyStream_Impl {
    fn GetAvailableDynamicObjectCount(&self) -> Result<u32> {
        // SAFETY: a plain call on the host's live stream.
        unsafe { self.host.GetAvailableDynamicObjectCount() }
    }
    fn GetService(&self, iid: *const GUID, out: *mut *mut c_void) -> Result<()> {
        // SAFETY: the title's GUID and out pointer, passed on.
        unsafe {
            let base: windows::Win32::Media::Audio::ISpatialAudioObjectRenderStreamBase = self.host.cast()?;
            (Interface::vtable(&base).GetService)(Interface::as_raw(&base), iid, out).ok()
        }
    }
    fn Start(&self) -> Result<()> {
        // SAFETY: as above.
        unsafe { self.host.Start() }
    }
    fn Stop(&self) -> Result<()> {
        // SAFETY: as above.
        unsafe { self.host.Stop() }
    }
    fn Reset(&self) -> Result<()> {
        // SAFETY: as above.
        unsafe { self.host.Reset() }
    }
    fn BeginUpdatingAudioObjects(&self, available: *mut u32, frames: *mut u32) -> Result<()> {
        static CALLS: AtomicU64 = AtomicU64::new(0);
        if super::super::apu::audio_diag_on() && CALLS.fetch_add(1, Ordering::Relaxed) % 256 == 0 {
            report();
        }
        if output_marked() {
            super::super::apu::promote_audio_thread("audio-output");
        }
        let (result, retried) = retry_full(retry(), RETRY_FOR, || {
            // SAFETY: the title's output pointers remain live for the synchronous call.
            unsafe { self.host.BeginUpdatingAudioObjects(available, frames) }
        });
        self.retried.store(retried && result.is_ok(), Ordering::Relaxed);
        // SAFETY: the host has just written the title's pointer.
        if result.is_ok() && self.max != 0 && unsafe { *frames } > self.max {
            // The device changed between the question and the opening. The title answers an error with a new stream.
            // SAFETY: a plain call on the host's live stream, which ends the update just begun.
            let _ = unsafe { self.host.EndUpdatingAudioObjects() };
            return Err(AUDCLNT_E_DEVICE_INVALIDATED.into());
        }
        result
    }
    fn EndUpdatingAudioObjects(&self) -> Result<()> {
        // SAFETY: a plain call on the host's live stream.
        let result = unsafe { self.host.EndUpdatingAudioObjects() };
        if self.retried.swap(false, Ordering::Relaxed) {
            // Wine 12's wall-clock audio timer can signal the stream's event while
            // `retry_full` waits for CoreAudio to drain a full buffer. Clear that
            // stale wake so the next WaitForSingleObject waits for the following
            // period instead of looping immediately back into a 100%-full buffer.
            reset_stale_event(self.event.as_ref());
        }
        result
    }
}

impl ISpatialAudioObjectRenderStream_Impl for SteadyStream_Impl {
    fn ActivateSpatialAudioObject(&self, kind: AudioObjectType) -> Result<ISpatialAudioObject> {
        // SAFETY: a plain call on the host's live stream.
        unsafe { self.host.ActivateSpatialAudioObject(kind) }
    }
}

fn retry_full(enabled: bool, budget: Duration, mut begin: impl FnMut() -> Result<()>) -> (Result<()>, bool) {
    let mut result = begin();
    if !matches!(&result, Err(e) if e.code() == AUDCLNT_E_BUFFER_TOO_LARGE) {
        return (result, false);
    }
    WAITED.fetch_add(1, Ordering::Relaxed);
    let start = Instant::now();
    while enabled && start.elapsed() < budget {
        // Use `sleep_direct::sleep` when enabled so Wine's `Sleep(1)` yield does not
        // stretch the 1 ms retry to a full scheduler quantum on macOS.
        super::super::sleep_direct::sleep(1);
        result = begin();
        if !matches!(&result, Err(e) if e.code() == AUDCLNT_E_BUFFER_TOO_LARGE) {
            MAX_WAIT_US.fetch_max(start.elapsed().as_micros() as u64, Ordering::Relaxed);
            let ok = result.is_ok();
            return (result, ok);
        }
    }
    GAVE_UP.fetch_add(1, Ordering::Relaxed);
    MAX_WAIT_US.fetch_max(start.elapsed().as_micros() as u64, Ordering::Relaxed);
    (result, false)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use std::sync::atomic::AtomicU32;
    use windows::Win32::Foundation::E_NOTIMPL;
    use windows::Win32::Media::Audio::{
        AUDCLNT_E_INVALID_DEVICE_PERIOD, AUDCLNT_SHAREMODE, AUDIO_STREAM_CATEGORY, AudioClientProperties,
        DEVICE_STATE_ACTIVE, IAudioClient_Impl, IAudioClient2_Impl, IAudioClient3_Impl,
    };
    use windows::Win32::System::Com::CoTaskMemAlloc;
    use windows::core::{BOOL, HRESULT, IUnknown};

    /// The period the title's sound buffer takes at most.
    const MAX: u32 = 768;

    /// An output as Wine 12 drives it. `buffer` counts frames in the device's own `rate`, and a stream that opens sets
    /// it to its period in frames at 48 kHz.
    #[derive(Clone)]
    struct Output {
        rate: u32,
        buffer: Arc<AtomicU32>,
        /// The shortest buffer the device takes.
        least: u32,
        /// The buffer it has by the time the title's stream opens, if it changes before.
        late: Option<u32>,
        ended: Arc<AtomicU64>,
    }

    impl Output {
        fn new(rate: u32, buffer: u32) -> Self {
            Self { rate, buffer: Arc::new(AtomicU32::new(buffer)), least: 15, late: None, ended: Arc::default() }
        }
        /// In units of 100 ns, never under 10 ms.
        fn period(&self) -> i64 {
            let (buffer, rate) = (i64::from(self.buffer.load(Ordering::Relaxed)), i64::from(self.rate));
            ((buffer * 10_000_000 + rate / 2) / rate).max(100_000)
        }
    }

    /// The output as the device, its clients and a stream with so many frames a period.
    #[implement(IMMDevice, IAudioClient3, ISpatialAudioClient, ISpatialAudioObjectRenderStream)]
    struct Device(Output, u32);

    impl IMMDevice_Impl for Device_Impl {
        fn Activate(&self, iid: *const GUID, _: CLSCTX, _: *const PROPVARIANT, out: *mut *mut c_void) -> Result<()> {
            let me: IUnknown = Device(self.0.clone(), 0).into();
            // SAFETY: the caller's GUID and out pointer.
            unsafe { me.query(&*iid, out).ok() }
        }
        fn OpenPropertyStore(&self, _: STGM) -> Result<IPropertyStore> {
            Err(E_NOTIMPL.into())
        }
        fn GetId(&self) -> Result<PWSTR> {
            Err(E_NOTIMPL.into())
        }
        fn GetState(&self) -> Result<DEVICE_STATE> {
            Ok(DEVICE_STATE_ACTIVE)
        }
    }

    impl IAudioClient_Impl for Device_Impl {
        fn Initialize(
            &self, _: AUDCLNT_SHAREMODE, _: u32, _: i64, _: i64, _: *const WAVEFORMATEX, _: *const GUID,
        ) -> Result<()> {
            Err(E_NOTIMPL.into())
        }
        fn GetBufferSize(&self) -> Result<u32> {
            Err(E_NOTIMPL.into())
        }
        fn GetStreamLatency(&self) -> Result<i64> {
            Err(E_NOTIMPL.into())
        }
        fn GetCurrentPadding(&self) -> Result<u32> {
            Err(E_NOTIMPL.into())
        }
        fn IsFormatSupported(
            &self, _: AUDCLNT_SHAREMODE, _: *const WAVEFORMATEX, _: *mut *mut WAVEFORMATEX,
        ) -> HRESULT {
            E_NOTIMPL
        }
        fn GetMixFormat(&self) -> Result<*mut WAVEFORMATEX> {
            // SAFETY: room for one format; the caller frees it with CoTaskMemFree.
            unsafe {
                let format = CoTaskMemAlloc(size_of::<WAVEFORMATEX>()).cast::<WAVEFORMATEX>();
                format.write(WAVEFORMATEX { nSamplesPerSec: self.0.rate, ..Default::default() });
                Ok(format)
            }
        }
        fn GetDevicePeriod(&self, default: *mut i64, _: *mut i64) -> Result<()> {
            // SAFETY: the caller's out pointer.
            unsafe { *default = self.0.period() };
            Ok(())
        }
        fn Start(&self) -> Result<()> {
            Err(E_NOTIMPL.into())
        }
        fn Stop(&self) -> Result<()> {
            Err(E_NOTIMPL.into())
        }
        fn Reset(&self) -> Result<()> {
            Err(E_NOTIMPL.into())
        }
        fn SetEventHandle(&self, _: HANDLE) -> Result<()> {
            Err(E_NOTIMPL.into())
        }
        fn GetService(&self, _: *const GUID, _: *mut *mut c_void) -> Result<()> {
            Err(E_NOTIMPL.into())
        }
    }

    impl IAudioClient2_Impl for Device_Impl {
        fn IsOffloadCapable(&self, _: AUDIO_STREAM_CATEGORY) -> Result<BOOL> {
            Err(E_NOTIMPL.into())
        }
        fn SetClientProperties(&self, _: *const AudioClientProperties) -> Result<()> {
            Err(E_NOTIMPL.into())
        }
        fn GetBufferSizeLimits(&self, _: *const WAVEFORMATEX, _: BOOL, _: *mut i64, _: *mut i64) -> Result<()> {
            Err(E_NOTIMPL.into())
        }
    }

    impl IAudioClient3_Impl for Device_Impl {
        fn GetSharedModeEnginePeriod(
            &self, _: *const WAVEFORMATEX, _: *mut u32, _: *mut u32, _: *mut u32, _: *mut u32,
        ) -> Result<()> {
            Err(E_NOTIMPL.into())
        }
        fn GetCurrentSharedModeEnginePeriod(&self, _: *mut *mut WAVEFORMATEX, _: *mut u32) -> Result<()> {
            Err(E_NOTIMPL.into())
        }
        fn InitializeSharedAudioStream(
            &self, _: u32, frames: u32, format: *const WAVEFORMATEX, _: *const GUID,
        ) -> Result<()> {
            // SAFETY: the caller's format.
            let rate = unsafe { (*format).nSamplesPerSec };
            assert_eq!(rate, self.0.rate);
            if frames < self.0.least {
                return Err(AUDCLNT_E_INVALID_DEVICE_PERIOD.into());
            }
            self.0.buffer.store(frames, Ordering::Relaxed);
            Ok(())
        }
    }

    impl ISpatialAudioClient_Impl for Device_Impl {
        fn GetStaticObjectPosition(&self, _: AudioObjectType, _: *mut f32, _: *mut f32, _: *mut f32) -> Result<()> {
            Err(E_NOTIMPL.into())
        }
        fn GetNativeStaticObjectTypeMask(&self) -> Result<AudioObjectType> {
            Err(E_NOTIMPL.into())
        }
        fn GetMaxDynamicObjectCount(&self) -> Result<u32> {
            Ok(0)
        }
        fn GetSupportedAudioObjectFormatEnumerator(&self) -> Result<IAudioFormatEnumerator> {
            Err(E_NOTIMPL.into())
        }
        fn GetMaxFrameCount(&self, _: *const WAVEFORMATEX) -> Result<u32> {
            Err(E_NOTIMPL.into())
        }
        fn IsAudioObjectFormatSupported(&self, _: *const WAVEFORMATEX) -> Result<()> {
            Ok(())
        }
        fn IsSpatialAudioStreamAvailable(&self, _: *const GUID, _: *const PROPVARIANT) -> Result<()> {
            Ok(())
        }
        fn ActivateSpatialAudioStream(
            &self, _: *const PROPVARIANT, iid: *const GUID, out: *mut *mut c_void,
        ) -> Result<()> {
            if let Some(buffer) = self.0.late {
                self.0.buffer.store(buffer, Ordering::Relaxed);
            }
            let frames = ((self.0.period() * 48 + 5_000) / 10_000) as u32;
            self.0.buffer.store(frames, Ordering::Relaxed);
            let me: IUnknown = Device(self.0.clone(), frames).into();
            // SAFETY: the caller's GUID and out pointer.
            unsafe { me.query(&*iid, out).ok() }
        }
    }

    impl ISpatialAudioObjectRenderStreamBase_Impl for Device_Impl {
        fn GetAvailableDynamicObjectCount(&self) -> Result<u32> {
            Ok(0)
        }
        fn GetService(&self, _: *const GUID, _: *mut *mut c_void) -> Result<()> {
            Err(E_NOTIMPL.into())
        }
        fn Start(&self) -> Result<()> {
            Ok(())
        }
        fn Stop(&self) -> Result<()> {
            Ok(())
        }
        fn Reset(&self) -> Result<()> {
            Ok(())
        }
        fn BeginUpdatingAudioObjects(&self, available: *mut u32, frames: *mut u32) -> Result<()> {
            // SAFETY: the caller's out pointers.
            unsafe { (*available, *frames) = (0, self.1) };
            Ok(())
        }
        fn EndUpdatingAudioObjects(&self) -> Result<()> {
            self.0.ended.fetch_add(1, Ordering::Relaxed);
            Ok(())
        }
    }

    impl ISpatialAudioObjectRenderStream_Impl for Device_Impl {
        fn ActivateSpatialAudioObject(&self, _: AudioObjectType) -> Result<ISpatialAudioObject> {
            Err(E_NOTIMPL.into())
        }
    }

    /// Opens a stream on `output` and begins one update: the frames asked for, or the error.
    fn first_update(output: &Output, max: u32) -> Result<u32> {
        let device: IMMDevice = SteadyDevice { host: Device(output.clone(), 0).into(), max }.into();
        let (mut available, mut frames) = (0, 0);
        // SAFETY: calls on our own objects with out pointers of ours.
        unsafe {
            let client: ISpatialAudioClient = device.Activate(CLSCTX_ALL, None).unwrap();
            let mut stream = std::ptr::null_mut();
            (Interface::vtable(&client).ActivateSpatialAudioStream)(
                Interface::as_raw(&client), std::ptr::null(), &ISpatialAudioObjectRenderStream::IID, &mut stream,
            )
            .unwrap();
            ISpatialAudioObjectRenderStream::from_raw(stream).BeginUpdatingAudioObjects(&mut available, &mut frames)?;
        }
        Ok(frames)
    }

    /// The reason for 768: whether sound still flows through the title's buffer of four blocks of 256 frames after a
    /// while. At the start it holds three blocks of silence, of which the title drops 480 frames.
    fn flows(period: u32) -> bool {
        let mut held = 3 * 256 - 480;
        let mut turns = 0;
        while turns < 5_000 {
            while held + 256 <= 4 * 256 {
                held += 256;
            }
            if held <= period {
                return false;
            }
            held -= period;
            turns += 1;
        }
        true
    }

    #[test]
    fn the_titles_buffer_stands_still_over_768_frames() {
        assert!((1..=MAX).all(flows));
        assert!(!(MAX + 1..=4_096).any(flows));
    }

    #[test]
    fn a_long_period_is_set_back_before_the_title_gets_it() {
        let openings = |rate, buffer, max| {
            let output = Output::new(rate, buffer);
            [(); 12].map(|()| first_update(&output, max).unwrap())
        };
        // Without the limit: as measured under Wine 12 with an output at 44.1 kHz.
        assert_eq!(openings(44_100, 512, 0), [557, 606, 660, 718, 781, 850, 925, 1_007, 1_096, 1_193, 1_299, 1_414]);
        assert_eq!(openings(44_100, 512, MAX), [557, 606, 660, 718, 480, 522, 568, 618, 673, 733, 480, 522]);
        // Headsets in a call.
        assert_eq!(openings(24_000, 240, MAX), [480; 12]);
        assert_eq!(openings(16_000, 512, MAX), [480; 12]);
        // Up to the limit nothing changes; one frame more is over it.
        assert_eq!(openings(48_000, MAX, MAX), [MAX; 12]);
        assert_eq!(openings(48_000, MAX + 1, MAX), [480; 12]);
    }

    #[test]
    fn a_stream_with_a_longer_period_reports_an_error() {
        // The device changed between the question and the opening.
        let grown = Output { late: Some(480), ..Output::new(24_000, 240) };
        assert_eq!(first_update(&grown, MAX).unwrap_err().code(), AUDCLNT_E_DEVICE_INVALIDATED);
        assert_eq!(grown.ended.load(Ordering::Relaxed), 1);
        assert_eq!(first_update(&grown, 0).unwrap(), 960);
        // A device that refuses 10 ms, and the queue does not open.
        let long = Output { least: 512, ..Output::new(24_000, 512) };
        assert_eq!(first_update(&long, MAX).unwrap_err().code(), AUDCLNT_E_DEVICE_INVALIDATED);
    }

    /// For a run by hand under Wine: opens the default output again and again as the title does. An output at 44.1 kHz
    /// shows the growth with `WINMAC_AUDIO_MAX_PERIOD` unset.
    #[test]
    #[ignore = "plays silence on the host's default output"]
    fn reopened_output_keeps_its_period() {
        use windows::Win32::Media::Audio::{
            AudioCategory_GameEffects, AudioObjectType_FrontLeft, AudioObjectType_FrontRight, MMDeviceEnumerator,
            eRender,
        };
        use windows::Win32::System::Com::{BLOB, COINIT_MULTITHREADED, CoCreateInstance, CoInitializeEx};
        use windows::Win32::System::Threading::{CreateEventW, WaitForSingleObject};
        let format = WAVEFORMATEX {
            wFormatTag: 3,
            nChannels: 1,
            nSamplesPerSec: 48_000,
            nAvgBytesPerSec: 192_000,
            nBlockAlign: 4,
            wBitsPerSample: 32,
            cbSize: 0,
        };
        // SAFETY: COM calls with arguments that live through them.
        unsafe {
            CoInitializeEx(None, COINIT_MULTITHREADED).unwrap();
            let outputs = wrap(CoCreateInstance(&MMDeviceEnumerator, None, CLSCTX_ALL).unwrap());
            let event = CreateEventW(None, false, false, None).unwrap();
            let asked = SpatialAudioObjectRenderStreamActivationParams {
                ObjectFormat: &format,
                StaticObjectTypeMask: AudioObjectType_FrontLeft | AudioObjectType_FrontRight,
                Category: AudioCategory_GameEffects,
                EventHandle: event,
                ..Default::default()
            };
            let mut params = PROPVARIANT::default();
            let inner = &mut *params.Anonymous.Anonymous;
            inner.vt = VT_BLOB;
            inner.Anonymous.blob = BLOB {
                cbSize: size_of_val(&asked) as u32,
                pBlobData: (&raw const asked).cast_mut().cast(),
            };
            let mut longest = 0;
            for opening in 1..=12 {
                let device = outputs.GetDefaultAudioEndpoint(eRender, ERole(0)).unwrap();
                let client: ISpatialAudioClient = device.Activate(CLSCTX_ALL, None).unwrap();
                let stream: ISpatialAudioObjectRenderStream = client.ActivateSpatialAudioStream(&params).unwrap();
                let objects = [AudioObjectType_FrontLeft, AudioObjectType_FrontRight]
                    .map(|kind| stream.ActivateSpatialAudioObject(kind).unwrap());
                stream.Start().unwrap();
                let (mut available, mut frames, mut seen) = (0, 0, Vec::new());
                for _ in 0..5 {
                    assert_eq!(WaitForSingleObject(event, 1_000).0, 0, "no period signal");
                    stream.BeginUpdatingAudioObjects(&mut available, &mut frames).unwrap();
                    for object in &objects {
                        let (mut buffer, mut bytes) = (std::ptr::null_mut(), 0);
                        object.GetBuffer(&mut buffer, &mut bytes).unwrap();
                        buffer.write_bytes(0, bytes as usize);
                    }
                    stream.EndUpdatingAudioObjects().unwrap();
                    seen.push(frames);
                }
                println!("opening {opening}: {seen:?} frames");
                longest = longest.max(frames);
                stream.Stop().unwrap();
            }
            std::mem::forget(params); // the blob is ours
            assert!(max_period() == 0 || longest <= max_period(), "{longest} frames");
        }
    }

    #[test]
    fn first_try_success_does_not_mark_retried() {
        let mut calls = 0;
        let (res, retried) = retry_full(true, RETRY_FOR, || {
            calls += 1;
            Ok(())
        });
        res.unwrap();
        assert!(!retried);
        assert_eq!(calls, 1);
    }

    #[test]
    fn transient_full_buffer_recovers() {
        let mut calls = 0;
        let (res, retried) = retry_full(true, RETRY_FOR, || {
            calls += 1;
            if calls == 1 { Err(AUDCLNT_E_BUFFER_TOO_LARGE.into()) } else { Ok(()) }
        });
        res.unwrap();
        assert!(retried);
        assert_eq!(calls, 2);
    }

    #[test]
    fn full_buffer_respects_disabled_and_expired_limits() {
        for (enabled, budget) in [(false, RETRY_FOR), (true, Duration::ZERO)] {
            let mut calls = 0;
            let (res, retried) = retry_full(enabled, budget, || {
                calls += 1;
                Err(AUDCLNT_E_BUFFER_TOO_LARGE.into())
            });
            let error = res.unwrap_err();
            assert_eq!(error.code(), AUDCLNT_E_BUFFER_TOO_LARGE);
            assert!(!retried);
            assert_eq!(calls, 1);
        }
    }

    #[test]
    fn other_errors_are_returned_immediately() {
        let mut calls = 0;
        let (res, retried) = retry_full(true, RETRY_FOR, || {
            calls += 1;
            Err(E_POINTER.into())
        });
        let error = res.unwrap_err();
        assert_eq!(error.code(), E_POINTER);
        assert!(!retried);
        assert_eq!(calls, 1);
    }

    #[test]
    fn retried_full_buffer_clears_stale_auto_reset_event() {
        use windows_sys::Win32::Foundation::{WAIT_OBJECT_0, WAIT_TIMEOUT};
        use windows_sys::Win32::System::Threading::{CreateEventW, SetEvent, WaitForSingleObject};

        // SAFETY: create a local auto-reset event and wrap it in an OwnedHandle for cleanup.
        let raw = unsafe { CreateEventW(std::ptr::null(), 0, 0, std::ptr::null()) };
        assert!(!raw.is_null());
        // SAFETY: `raw` is a newly created valid handle owned exclusively by this test.
        let owned = unsafe { OwnedHandle::from_raw_handle(raw) };

        // Simulate Wine 12's timer firing SetEvent while retry_full sleeps on a full buffer.
        let mut calls = 0;
        let (res, retried) = retry_full(true, RETRY_FOR, || {
            calls += 1;
            if calls == 1 {
                Err(AUDCLNT_E_BUFFER_TOO_LARGE.into())
            } else {
                // SAFETY: `owned` is live for the duration of this test.
                unsafe { SetEvent(owned.as_raw_handle()) };
                Ok(())
            }
        });
        res.unwrap();
        assert!(retried);
        reset_stale_event(Some(&owned));
        // SAFETY: poll the live event with zero timeout.
        assert_eq!(unsafe { WaitForSingleObject(owned.as_raw_handle(), 0) }, WAIT_TIMEOUT);

        // When no retry occurred, the event is not cleared.
        // SAFETY: signal and poll our live event.
        unsafe { SetEvent(owned.as_raw_handle()) };
        let (res2, retried2) = retry_full(true, RETRY_FOR, || Ok(()));
        res2.unwrap();
        assert!(!retried2);
        if retried2 {
            reset_stale_event(Some(&owned));
        }
        // SAFETY: poll the live event with zero timeout.
        assert_eq!(unsafe { WaitForSingleObject(owned.as_raw_handle(), 0) }, WAIT_OBJECT_0);
    }
}
