//! Frame pacing: the title sets a frame interval and waits for each frame
//! to begin. Ours is a clock started by the first interval set, ticking
//! once per interval; the token is the frame number. Each event kind
//! (origin, vblank, flip) happens once per tick, so two waits for the same
//! kind never end on the same tick: the title polls the origin
//! with "token on time-out" (starting its next frame at once) and is paced
//! by a blocking wait for the flip before each present.
//!
//! shortcut: event offsets are ignored (every event is at the tick); tie
//! the clock to presentation if a title paces by them.
#![allow(clippy::not_unsafe_ptr_arg_deref)]

use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use crate::object::{HRESULT, S_FALSE, S_OK, This};

/// What a wait returns when its time is up first.
const TIMEOUT: HRESULT = S_FALSE;
/// The frame-origin event: the one that starts frames and makes tokens.
const ORIGIN: u32 = 0;
const FLIP: u32 = 2;
/// Make the frame's token even if the wait times out (the title starts the
/// frame early).
const TOKEN_ON_TIMEOUT: u32 = 2;
const SIXTIETH: Duration = Duration::from_micros(16_667);

struct Clock {
    start: Instant,
    interval: Duration,
    /// The tick number at `start` (ticks go on across interval changes).
    first: u64,
}

static CLOCK: Mutex<Option<Clock>> = Mutex::new(None);
static FRAME: AtomicU64 = AtomicU64::new(0);

fn clock() -> std::sync::MutexGuard<'static, Option<Clock>> {
    CLOCK.lock().unwrap_or_else(|e| e.into_inner())
}

/// mac: tests: held by [`tests`]' tick-timing test and by every D3D12 host
/// test in `shadow::copy_back_bench` (two keep a title thread writing flat
/// out), so none of them makes a wait miss its tick.
#[cfg(test)]
pub(crate) fn timing_tests() -> std::sync::MutexGuard<'static, ()> {
    static LOCK: Mutex<()> = Mutex::new(());
    LOCK.lock().unwrap_or_else(|e| e.into_inner())
}

/// A frame-rate limit the player chose (F10's `frame_rate`, `WINMAC_FRAME_RATE`): the layer writes it into the
/// title's own frame-rate setting, from which the title makes both the interval it asks for and the least step
/// of its game clock, so the world keeps its speed at any limit. The clock takes the limit at once, and for
/// [`CAP_WINDOW`] frames after a change it ignores what the title asks (it reads its old value just before it
/// takes the new one). After that, the title's 60 Hz request (a display commit) and any request faster than the
/// limit keep the limit; a slower one (a cutscene's own rate) is the title's.
#[derive(Clone, Copy)]
struct Cap {
    interval: Duration,
    /// The last frame of the window after a change.
    until: u64,
}

/// Frames after a change of limit in which the title's requests are its old value.
const CAP_WINDOW: u64 = 4;

static CAP: Mutex<Option<Cap>> = Mutex::new(None);

fn cap() -> std::sync::MutexGuard<'static, Option<Cap>> {
    CAP.lock().unwrap_or_else(|e| e.into_inner())
}

/// The interval of a limit of `fps` frames a second (> 0), to the nearest microsecond.
fn interval_of(fps: u32) -> Duration {
    Duration::from_micros((1_000_000 + u64::from(fps) / 2) / u64::from(fps))
}

/// The interval the clock runs at when the title asks for `requested` at `frame`.
fn capped_interval(cap: Option<Cap>, requested: Duration, frame: u64) -> Duration {
    match cap {
        Some(c) if frame <= c.until || requested == SIXTIETH || requested < c.interval => c.interval,
        _ => requested,
    }
}

/// The player's frame-rate limit, in frames a second.
#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) fn cap_now() -> Option<u32> {
    cap().as_ref().map(|c| (1.0 / c.interval.as_secs_f64()).round() as u32)
}

/// Sets (or with `None` clears) the player's frame-rate limit, effective at once. Limits the title's
/// own setting cannot hold (outside 10 to 240) are refused.
pub fn set_cap(fps: Option<u32>) {
    let fps = fps.filter(|f| (10..=240).contains(f));
    let new = fps.map(|f| Cap { interval: interval_of(f), until: current() + CAP_WINDOW });
    *cap() = new;
    if let Some(c) = new {
        let mut clock = clock();
        if clock.is_some() {
            restart(&mut clock, c.interval);
        }
        tracing::info!(fps = fps.unwrap_or(0), interval = ?c.interval, "frame interval: frame-rate limit");
    } else {
        tracing::info!("frame interval: no frame-rate limit (the title's own)");
    }
}

/// The player's frame-rate limit, if one is set.
pub fn cap_fps() -> Option<u32> {
    cap().map(|c| {
        // interval_of rounds to the nearest microsecond. Round back to the nearest whole rate too.
        let us = c.interval.as_micros().max(1);
        ((1_000_000 + us / 2) / us) as u32
    })
}

/// Starts the clock at `interval` from now, after the last tick handed out.
fn restart(clock: &mut Option<Clock>, interval: Duration) {
    let first = LAST.iter().map(|t| t.load(Ordering::Relaxed)).max().unwrap_or(0);
    *clock = Some(Clock { start: Instant::now(), interval, first });
}

/// `WINMAC_FRAME_HZ=<n>` gives the frame clock
/// `n` ticks a second whatever interval the title asks for, in every build
/// (it was the diagnostics build's alone). Unset, the title's interval.
fn test_interval(requested: Duration, hz: Option<&str>) -> Duration {
    hz.and_then(|hz| hz.parse::<u32>().ok())
        .and_then(|hz| Duration::from_secs(1).checked_div(hz))
        .filter(|interval| !interval.is_zero())
        .unwrap_or(requested)
}

/// Device method: a frame every `length` microseconds. The period is how
/// many intervals a frame may take to reach the display (pipeline depth),
/// not part of the rate.
pub(crate) extern "system" fn set_interval(
    _: This,
    _output: This,
    length: u32,
    _period: u32,
    _flags: u32,
) -> HRESULT {
    let requested = match length {
        0 => SIXTIETH,
        us => Duration::from_micros(u64::from(us)),
    };
    let capped = capped_interval(*cap(), requested, current());
    let interval = test_interval(capped, std::env::var("WINMAC_FRAME_HZ").ok().as_deref());
    if interval != requested {
        tracing::info!(?interval, ?requested, "frame interval override");
    } else {
        tracing::info!(?interval, "frame interval");
    }
    // A new interval starts from now, after the last tick handed out.
    restart(&mut clock(), interval);
    S_OK
}

/// Device method: events are scheduled at every tick.
pub(crate) extern "system" fn schedule(
    _: This,
    _kind: u32,
    _offset: u32,
    _list: *const u8,
    _flags: u32,
) -> HRESULT {
    S_OK
}

/// Frames begun so far (frame waits that ended).
pub(crate) fn current() -> u64 {
    FRAME.load(Ordering::Relaxed)
}

/// The next frame, for a test of what counts by frames.
#[cfg(test)]
pub(crate) fn advance_for_test() {
    FRAME.fetch_add(1, Ordering::Relaxed);
}

/// Per event kind (origin, vblank, flip and later kinds): the last tick a
/// wait for it ended on.
static LAST: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];

fn last(kind: u32) -> &'static AtomicU64 {
    &LAST[(kind as usize).min(LAST.len() - 1)]
}

/// The tick a wait for `kind` ends on, and how long until it: the first
/// one after the last a wait for `kind` took (an event happens once per
/// tick: a wait woken a little early must not let the next one end on the
/// same tick), the latest one passed if that is later. A wait begun after
/// its tick passed (a frame slower than the interval) so ends at once, as
/// an event signalled at the tick and left signalled until a wait takes it
/// would (assumed: nothing we have says what a late wait does); waiting for
/// the next tick instead cost the cutscene's frames 0-33 ms each (4 % of
/// the frame thread, run perf3). A wait that
/// comes within `limit` takes the tick here, under the clock's lock, so two
/// threads waiting for one kind never take the same tick.
fn next_tick(kind: u32, limit: Duration) -> (u64, Duration) {
    let mut clock = clock();
    let c = clock.get_or_insert_with(|| Clock {
        start: Instant::now(),
        interval: SIXTIETH,
        first: 0,
    });
    c.next_tick(c.start.elapsed(), last(kind), limit)
}

impl Clock {
    /// Caller holds the clock lock while choosing and reserving the tick.
    fn next_tick(&self, elapsed: Duration, last: &AtomicU64, limit: Duration) -> (u64, Duration) {
        let elapsed = elapsed.as_nanos();
        let interval = self.interval.as_nanos().max(1);
        let tick = (self.first + (elapsed / interval) as u64).max(last.load(Ordering::Relaxed) + 1);
        let at = u128::from(tick - self.first) * interval;
        let wait = Duration::from_nanos(at.saturating_sub(elapsed) as u64);
        if wait <= limit {
            last.fetch_max(tick, Ordering::Relaxed);
        }
        (tick, wait)
    }
}

/// Tokens count frames (consecutive), not ticks. A timed-out origin with
/// TOKEN_ON_TIMEOUT begins a frame without taking a tick.
fn frame_token(frame: &AtomicU64, origin: bool, hr: HRESULT, flags: u32) -> Option<u64> {
    if origin && (hr == S_OK || flags & TOKEN_ON_TIMEOUT != 0) {
        Some(frame.fetch_add(1, Ordering::Relaxed) + 1)
    } else {
        None
    }
}

/// When the last tick was that a wait for the flip took, and how far apart they are.
fn flip_tick() -> Option<(Instant, Duration)> {
    let clock = clock();
    let c = clock.as_ref()?;
    let ticks = last(FLIP).load(Ordering::Relaxed).checked_sub(c.first)?;
    Some((c.start + c.interval.checked_mul(ticks.try_into().ok()?)?, c.interval))
}

/// Device method: blocks until the next tick (or the time-out); an origin
/// wait then hands out the new frame's token. Other events keep the token
/// The title passes. Ticks are absolute (start plus whole intervals), so
/// lateness never accumulates.
pub(crate) extern "system" fn wait(
    _: This,
    kind: u32,
    timeout_ms: u32,
    _list: *const u8,
    flags: u32,
    token: *mut u64,
) -> HRESULT {
    let origin = kind == ORIGIN;
    let limit = Duration::from_millis(u64::from(timeout_ms));
    // The tick is only logged (diagnostics); taking it is what counts.
    #[cfg_attr(not(feature = "diagnostics"), allow(unused_variables))]
    let (tick, wait) = next_tick(kind, limit);
    if kind == FLIP
        && crate::anti_lag::on()
        && let Some((tick, apart)) = flip_tick()
    {
        crate::anti_lag::waits(tick, apart);
    }
    let hr = if wait > limit {
        crate::pause::sleep_exact(limit);
        TIMEOUT
    } else {
        crate::pause::sleep_exact(wait);
        S_OK
    };
    #[cfg(feature = "diagnostics")]
    {
        WAITS[0].fetch_add(1, Ordering::Relaxed);
        if hr == S_OK && wait.is_zero() {
            WAITS[1].fetch_add(1, Ordering::Relaxed);
        }
    }
    // A frame begun on a time-out takes no tick: its flip still does.
    if let Some(frame) = frame_token(&FRAME, origin, hr, flags) {
        crate::anti_lag::begins(frame);
        if !token.is_null() {
            // SAFETY: checked non-null; the title passes its token.
            unsafe { token.write(frame) };
        }
    }
    #[cfg(feature = "diagnostics")]
    tracing::debug!(
        kind,
        timeout_ms,
        flags,
        hr,
        tick,
        wait_us = wait.as_micros() as u64,
        frame = current(),
        "frame wait"
    );
    hr
}

/// Diagnostics: frame waits, and those that ended at once (their tick had
/// passed); presents whose flip tick was the previous present's.
#[cfg(feature = "diagnostics")]
static WAITS: [AtomicU64; 3] = [const { AtomicU64::new(0) }; 3];
#[cfg(feature = "diagnostics")]
static PRESENT_TICK: AtomicU64 = AtomicU64::new(0);

/// Diagnostics: a frame was presented (counts presents sharing a flip tick).
#[cfg(feature = "diagnostics")]
pub(crate) fn presented() {
    let flip = LAST[2].load(Ordering::Relaxed);
    if flip != 0 && PRESENT_TICK.swap(flip, Ordering::Relaxed) == flip {
        WAITS[2].fetch_add(1, Ordering::Relaxed);
    }
}

/// Diagnostics: logs [`WAITS`] since the last call.
#[cfg(feature = "diagnostics")]
pub(crate) fn log() {
    let [waits, at_once, shared] = [0, 1, 2].map(|i| WAITS[i].swap(0, Ordering::Relaxed));
    tracing::info!("frame waits: {waits}, {at_once} of them ended at once; presents sharing a flip tick: {shared}");
}

/// Device method: no statistics are kept, so none are returned.
pub(crate) extern "system" fn statistics(
    _: This,
    _token: u64,
    _kinds: u32,
    count: *mut u32,
    _out: *mut u8,
) -> HRESULT {
    if !count.is_null() {
        // SAFETY: checked non-null.
        unsafe { count.write(0) };
    }
    S_OK
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_frame_rate_limit_reads_back_as_set() {
        let _timing = timing_tests();
        let saved_cap = *cap();
        let saved_clock = clock().take();
        let mut mismatches = Vec::new();
        for fps in 10..=240 {
            set_cap(Some(fps));
            let read = cap_fps();
            if read != Some(fps) {
                mismatches.push((fps, read));
            }
        }
        *cap() = saved_cap;
        *clock() = saved_clock;
        assert!(mismatches.is_empty(), "{} mismatches: {mismatches:?}", mismatches.len());
    }

    #[test]
    fn a_frame_rate_limit_holds_against_stale_and_60_hz_requests_only() {
        let thirtieth = Duration::from_micros(33_333);
        let cap = Some(Cap { interval: interval_of(45), until: 10 });
        assert_eq!(interval_of(45), Duration::from_micros(22_222));
        assert_eq!(interval_of(120), Duration::from_micros(8_333));
        // In the window after a change, every request is the title's old value.
        assert_eq!(capped_interval(cap, thirtieth, 10), interval_of(45));
        // After it, a 60 Hz display commit keeps the limit; a cutscene's 30 is the title's.
        assert_eq!(capped_interval(cap, SIXTIETH, 11), interval_of(45));
        assert_eq!(capped_interval(cap, thirtieth, 11), thirtieth);
        // A limit below what the title asks for is kept.
        let slow = Some(Cap { interval: interval_of(15), until: 10 });
        assert_eq!(capped_interval(slow, thirtieth, 11), interval_of(15));
        // No limit: the title's request.
        assert_eq!(capped_interval(None, SIXTIETH, 0), SIXTIETH);
    }

    #[test]
    fn a_test_frame_rate_changes_the_interval_only_when_valid() {
        let requested = Duration::from_micros(33_333);
        assert_eq!(
            test_interval(requested, Some("60")),
            Duration::from_nanos(16_666_666)
        );
        for value in [None, Some("0"), Some("invalid"), Some("1000000001")] {
            assert_eq!(test_interval(requested, value), requested);
        }
    }

    fn ms(value: u64) -> Duration {
        Duration::from_millis(value)
    }

    fn test_clock(first: u64) -> Clock {
        Clock {
            start: Instant::now(),
            interval: ms(50),
            first,
        }
    }

    #[test]
    fn waits_end_on_ticks_and_count_frames() {
        let clock = test_clock(10);
        let origin = AtomicU64::new(10);
        let flip = AtomicU64::new(10);
        let frame = AtomicU64::new(0);

        // Early polls time out without consuming a tick. The flag starts a
        // frame anyway; only an origin can change the frame token.
        assert_eq!(
            clock.next_tick(ms(10), &origin, Duration::ZERO),
            (11, ms(40))
        );
        assert_eq!(origin.load(Ordering::Relaxed), 10);
        assert_eq!(frame_token(&frame, true, TIMEOUT, 0), None);
        assert_eq!(
            frame_token(&frame, true, TIMEOUT, TOKEN_ON_TIMEOUT),
            Some(1)
        );
        assert_eq!(origin.load(Ordering::Relaxed), 10);

        // A blocking wait takes its tick when it is reserved, even before
        // sleeping. The exact time-out boundary is a successful wait.
        assert_eq!(clock.next_tick(ms(10), &flip, ms(40)), (11, ms(40)));
        assert_eq!(flip.load(Ordering::Relaxed), 11);
        assert_eq!(frame_token(&frame, false, S_OK, 0), None);
        assert_eq!(frame_token(&frame, false, TIMEOUT, TOKEN_ON_TIMEOUT), None);

        // A late origin poll can take the already-passed tick immediately.
        assert_eq!(
            clock.next_tick(ms(51), &origin, Duration::ZERO),
            (11, Duration::ZERO)
        );
        assert_eq!(origin.load(Ordering::Relaxed), 11);
        assert_eq!(frame_token(&frame, true, S_OK, 0), Some(2));

        // No duplicate event on that tick, and a failed poll doesn't claim
        // the next one. A blocking origin wait can then take it.
        assert_eq!(
            clock.next_tick(ms(51), &origin, Duration::ZERO),
            (12, ms(49))
        );
        assert_eq!(origin.load(Ordering::Relaxed), 11);
        assert_eq!(clock.next_tick(ms(51), &origin, ms(49)), (12, ms(49)));
        assert_eq!(frame_token(&frame, true, S_OK, 0), Some(3));
        assert_eq!(origin.load(Ordering::Relaxed), 12);
        assert_eq!(flip.load(Ordering::Relaxed), 11);
        assert_eq!(frame.load(Ordering::Relaxed), 3);
    }

    #[test]
    fn a_late_wait_takes_the_latest_passed_tick() {
        let clock = test_clock(10);
        let flip = AtomicU64::new(10);
        assert_eq!(clock.next_tick(ms(0), &flip, ms(50)), (11, ms(50)));
        assert_eq!(clock.next_tick(ms(50), &flip, ms(50)), (12, ms(50)));
        // The caller did not run for two more intervals. It should not
        // wait for the next tick or step through each missed tick.
        assert_eq!(
            clock.next_tick(ms(204), &flip, Duration::ZERO),
            (14, Duration::ZERO)
        );
        assert_eq!(flip.load(Ordering::Relaxed), 14);
        assert_eq!(clock.next_tick(ms(204), &flip, ms(46)), (15, ms(46)));
        assert_eq!(flip.load(Ordering::Relaxed), 15);

        // A clock restart continues numbering from the last reserved tick.
        let restarted = test_clock(15);
        assert_eq!(restarted.next_tick(ms(0), &flip, ms(50)), (16, ms(50)));
    }

    /// Two waits beginning together reserve different ticks before sleeping.
    #[test]
    fn waits_begun_together_take_different_ticks() {
        let clock = test_clock(0);
        let vblank = AtomicU64::new(0);
        assert_eq!(clock.next_tick(ms(10), &vblank, ms(100)), (1, ms(40)));
        assert_eq!(clock.next_tick(ms(10), &vblank, ms(100)), (2, ms(90)));
        assert_eq!(
            clock.next_tick(ms(10), &vblank, Duration::ZERO),
            (3, ms(140))
        );
        assert_eq!(vblank.load(Ordering::Relaxed), 2);
    }

    // Exercise the real clock, device entry points and token pointer without
    // assuming that the host will schedule this thread in a particular tick.
    #[test]
    fn device_frame_waits_write_origin_tokens_only() {
        let _timing = timing_tests();
        let null = std::ptr::null();
        assert_eq!(set_interval(null, null, 50_000, 1, 0), S_OK);
        let mut first = 0;
        assert_eq!(
            wait(null, ORIGIN, u32::MAX, std::ptr::null(), 0, &mut first),
            S_OK
        );
        assert!(first > 0);
        let mut second = 0;
        assert_eq!(
            wait(null, ORIGIN, u32::MAX, std::ptr::null(), 0, &mut second),
            S_OK
        );
        assert!(second > first);
        let mut token = second;
        assert_eq!(
            wait(
                null,
                2,
                u32::MAX,
                std::ptr::null(),
                TOKEN_ON_TIMEOUT,
                &mut token
            ),
            S_OK
        );
        assert_eq!(token, second);
    }
}
