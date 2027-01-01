//! mac: what the settings menu (`winmac_hle::settings`) changes on the
//! native Metal backend while the title runs: MetalFX frame interpolation,
//! the present filter and the frame-rate counter, each read once from the
//! environment by the bridge until now. Asked for from any thread; the
//! presenting thread gives what is asked to the bridge ahead of its next
//! present (tools/macos/metal-bridge.sh, entry 18, op 2), so the bridge
//! changes them between two presents and on the thread that presents.


use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};

/// One of the bridge's options, by its number there.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Live {
    /// The pictures in between: 0 none, 1 MetalFX's, 3 AMD Redstone's (2 is the environment's choice).
    /// The bridge answers with what it is then: 1 for a 3 without Redstone's files.
    FrameGeneration = 0,
    /// The frame-rate counter: 0 off, 1 on.
    FrameCounter = 1,
    /// The present filter: 0 nearest, 1 linear, 2 MetalFX spatial.
    PresentFilter = 2,
    /// Frame interpolation's mended motion vectors and real camera: 0 off, 1 on.
    FrameGenerationClean = 3,
    /// Anti-lag ([`crate::anti_lag`]): 0 off, 1 on.
    AntiLag = 4,
    /// Pictures shown for each of the title's, by whoever makes them: 2, 3 or 4.
    FrameGenerationFactor = 5,
    /// Pictures shown a second, however many the title makes and whoever makes the others: 0 off, 40 to 240.
    FrameGenerationTarget = 6,
}

/// Who really makes the pictures in between, as the bridge says (tools/metal/bridge/fg-maker.h has the same
/// numbers). From `Prepares` to `Cannot` AMD Redstone was chosen and MetalFX makes them.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
#[repr(u32)]
pub enum FrameMaker {
    Nobody,
    MetalFx,
    Redstone,
    RedstoneNeural,
    Prepares,
    LacksSize,
    Rests,
    GivenUp,
    Missing,
    Cannot,
    /// Frame generation is on, and nobody made a picture for a while.
    NotNow,
}

impl FrameMaker {
    pub const ALL: [FrameMaker; 11] = {
        use FrameMaker::*;
        [Nobody, MetalFx, Redstone, RedstoneNeural, Prepares, LacksSize, Rests, GivenUp, Missing, Cannot, NotNow]
    };
}

/// The bridge's last word on that, [`NONE`] before the first.
static MAKER: AtomicU32 = AtomicU32::new(NONE);
/// The settings menu is open: it shows the answer, so the bridge is asked again and again.
static WATCHED: AtomicBool = AtomicBool::new(false);
/// Presents between two such questions.
const LOOK: u64 = 10;

/// Who makes the pictures in between, while the menu is open ([`watch`]); `None` while nobody knows.
pub fn frame_maker() -> Option<FrameMaker> {
    FrameMaker::ALL.get(MAKER.load(Ordering::Acquire) as usize).copied()
}

/// The settings menu opens or closes.
pub fn watch(open: bool) {
    WATCHED.store(open, Ordering::Release);
}

/// Whether the bridge is to be asked at the present of `frame`.
pub(crate) fn asks_maker(frame: u64) -> bool {
    (WATCHED.load(Ordering::Acquire) || crate::stats::on()) && frame % LOOK == 0
}

/// The bridge's answer; one that does not know the question says no to it.
pub(crate) fn maker_answered(value: u64, ok: bool) {
    MAKER.store(if ok { value as u32 } else { NONE }, Ordering::Release);
}

const OPTIONS: usize = 7;
/// Nothing asked, or nothing answered yet.
const NONE: u32 = u32::MAX;

/// What is asked and not yet given to the bridge.
static ASKED: [AtomicU32; OPTIONS] = [const { AtomicU32::new(NONE) }; OPTIONS];
/// The one thing a present reads while nothing is asked.
static PENDING: AtomicBool = AtomicBool::new(false);
/// What the bridge last answered: the value in the low byte, and 0x100
/// when this Mac has the option.
static ANSWERED: [AtomicU32; OPTIONS] = [const { AtomicU32::new(NONE) }; OPTIONS];

impl Live {
    /// The value that means "as the environment says" to the bridge.
    const fn environment(self) -> u32 {
        match self {
            Live::FrameGeneration | Live::FrameCounter | Live::FrameGenerationClean | Live::AntiLag => 2,
            Live::PresentFilter => 3,
            Live::FrameGenerationFactor => 0,
            Live::FrameGenerationTarget => 1,
        }
    }
}

/// Asks for `option` to be `value` from the next present on; `None`: as
/// the option's environment variable says (the launcher's choice).
pub fn ask(option: Live, value: Option<u32>) {
    ASKED[option as usize].store(value.unwrap_or(option.environment()), Ordering::Release);
    PENDING.store(true, Ordering::Release);
}

/// What the bridge last said `option` is, and whether this Mac has it;
/// `None` before the first present after something was asked of it.
pub fn state(option: Live) -> Option<(u32, bool)> {
    match ANSWERED[option as usize].load(Ordering::Acquire) {
        NONE => None,
        v => Some((v & 0xFF, v & 0x100 != 0)),
    }
}

/// The title's frame reset begins (no caller at present: a hook of the title's frame reset would call it): the
/// render targets it gives up from here on may be released once nothing
/// uses them (`WINMAC_METAL_TARGET_EVICT`, `crate::metal::texture`).
pub fn frame_reset_begins() {
    #[cfg(windows)]
    crate::metal::texture::frame_reset_begins();
}

/// Asked by the settings menu before a change that makes the title reset
/// its frame (a row marked "now, resets", the upscaler's mode): `Some` with
/// a line for the panel when the change is refused, the device having too
/// little memory left for the title's old and new render targets together
/// (`WINMAC_METAL_GOVERNOR=1`, `crate::metal::governor`). `None`: go on.
pub fn reset_refused() -> Option<String> {
    #[cfg(windows)]
    return crate::metal::governor::reset_refusal();
    #[cfg(not(windows))]
    None
}

/// Whether anything asked waits for the bridge.
pub(crate) fn pending() -> bool {
    PENDING.load(Ordering::Acquire)
}

/// What waits for the bridge: each option's number and the value asked.
pub(crate) fn take() -> Vec<(u64, u64)> {
    PENDING.store(false, Ordering::Release);
    (0..OPTIONS)
        .filter_map(|i| match ASKED[i].swap(NONE, Ordering::AcqRel) {
            NONE => None,
            v => Some((i as u64, u64::from(v))),
        })
        .collect()
}

/// The bridge's answer for option `slot`.
pub(crate) fn answered(slot: u64, value: u64, ok: bool) {
    if let Some(a) = ANSWERED.get(slot as usize) {
        a.store((value as u32 & 0xFF) | if ok { 0x100 } else { 0 }, Ordering::Release);
    }
    if slot == Live::AntiLag as u64 && ok {
        crate::anti_lag::turned(value != 0);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn what_is_asked_is_taken_once_and_default_is_the_environments_value() {
        // One test owns the statics.
        assert!(!pending());
        ask(Live::FrameGeneration, Some(1));
        ask(Live::PresentFilter, None);
        ask(Live::FrameGenerationFactor, None);
        ask(Live::FrameGenerationTarget, None);
        ask(Live::FrameGeneration, Some(0));
        assert!(pending());
        assert_eq!(take(), vec![(0, 0), (2, 3), (5, 0), (6, 1)]);
        assert!(!pending());
        assert!(take().is_empty());
        assert_eq!(state(Live::FrameGeneration), None);
        answered(0, 1, true);
        answered(2, 1, false);
        answered(9, 1, true);
        assert_eq!(state(Live::FrameGeneration), Some((1, true)));
        assert_eq!(state(Live::PresentFilter), Some((1, false)));
        assert_eq!(state(Live::FrameCounter), None);
    }

    #[test]
    fn the_maker_is_asked_for_only_while_the_menu_is_open() {
        assert!(!asks_maker(0) && frame_maker().is_none());
        watch(true);
        assert!(asks_maker(0) && !asks_maker(1) && asks_maker(LOOK));
        for (number, maker) in FrameMaker::ALL.into_iter().enumerate() {
            assert_eq!(maker as usize, number);
            maker_answered(number as u64, true);
            assert_eq!(frame_maker(), Some(maker));
        }
        maker_answered(FrameMaker::ALL.len() as u64, true);
        assert_eq!(frame_maker(), None);
        maker_answered(2, false);
        assert_eq!(frame_maker(), None);
        watch(false);
        assert!(!asks_maker(0));
    }
}
