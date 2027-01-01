//! `WINMAC_METAL_DEPTH_COPY=1` (off unless set; the launcher sets it on Apple family 10, M5, the only one it has run on):
//! the title's own copy of a shadow map, run as a copy of the texture.
//!
//! The title keeps each lamp's shadow map without what moves, and every frame copies it and draws the moving things into
//! the copy. It copies with a compute program that gathers each texel and stores it. Shaders cannot write a depth
//! texture on Metal, so the program writes the copy's twin ([`crate::metal::texture::DepthTwin`]), and the whole map is
//! copied into the twin before it and out of it after. Metal copies one depth texture into another by itself: one copy
//! in place of two and the program.
//!
//! The program is [`PROGRAM`]. A group stores 32 x 32 texels of one slice: each thread gathers four texels at
//! `(2 * thread + 0.5) * scale` of slice `group.z + first` of its source and stores them as they are, in the same places
//! of slice `group.z + first` of its target. It reads the scales and both firsts from a buffer. With scales of one over
//! the size, textures of one size and format, views of all their slices and groups over all of it, that is a copy of
//! the texture ([`whole`], [`shows_all`]). Anything else runs as the title asked.
//!
//! The buffer is read when the list is recorded. `check` reads it again when the list is handed in, and says so if the
//! title wrote it in between.

use crate::descriptor::View;
use std::sync::atomic::{AtomicU64, Ordering};

/// The program's container hash.
pub(crate) const PROGRAM: &str = "ec982aaadc623a49";
/// Texels a group stores each way.
const GROUP: u32 = 32;

const NAME: &str = "WINMAC_METAL_DEPTH_COPY";

fn parse(v: &str) -> (bool, bool) {
    match v.trim() {
        "1" => (true, false),
        "check" => (true, true),
        _ => (false, false),
    }
}

/// The switch: on, and whether the buffer is read again.
pub(crate) fn mode() -> (bool, bool) {
    static MODE: std::sync::LazyLock<(bool, bool)> = std::sync::LazyLock::new(|| {
        let mode = parse(&std::env::var(NAME).unwrap_or_default());
        if mode.0 {
            tracing::info!(check = mode.1, "WINMAC_METAL_DEPTH_COPY: the title's copies of shadow maps run as texture copies");
        }
        mode
    });
    crate::ab::value(NAME, *MODE, |m| (!m.0, m.1), parse)
}

/// Whether `groups` of the program with `words` in its buffer copy all `slices` slices of a texture of `size`.
pub(crate) fn whole(words: [u32; 4], size: (u32, u32), slices: u32, groups: [u32; 3]) -> bool {
    // One over the size, as the title's processor or its compiler rounds it.
    let scaled = |word: u32, size: u32| word.abs_diff((1.0 / size as f32).to_bits()) <= 1;
    let covers = |size: u32, groups: u32| size != 0 && size % 2 == 0 && u64::from(groups) * u64::from(GROUP) >= u64::from(size);
    scaled(words[0], size.0)
        && scaled(words[1], size.1)
        && covers(size.0, groups[0])
        && covers(size.1, groups[1])
        && (words[2], words[3], groups[2]) == (0, 0, slices)
}

/// Whether `view` shows every slice of a texture of one level and `slices` slices, to be written (`writes`) or read.
pub(crate) fn shows_all(view: &View, writes: bool, slices: u32) -> bool {
    let words = match view {
        View::Shader(_, None) if !writes => return true,
        View::Unordered(_, _, None) if writes => return true,
        View::Shader(_, Some(d)) if !writes => &d[..],
        View::Unordered(_, _, Some(d)) if writes => &d[..],
        View::Placed(unordered, _, d) if *unordered == writes => &d[..10],
        _ => return false,
    };
    // Of an array's description: a read view's first slice and count follow its levels, a written one's its level.
    const TEXTURE2D: u32 = 4;
    const TEXTURE2D_ARRAY: u32 = 5;
    let at = if writes { 3 } else { 6 };
    match words[1] {
        TEXTURE2D => slices == 1,
        TEXTURE2D_ARRAY => words[at] == 0 && words[at + 1] >= slices,
        _ => false,
    }
}

/// Dispatches of the program that ran as copies, and those that did not.
static COUNTS: [AtomicU64; 2] = [const { AtomicU64::new(0) }; 2];

/// Counts a dispatch of the program; each reason one did not run as a copy is said once.
pub(crate) fn count(copied: Result<(), &'static str>) {
    static SAID: std::sync::Mutex<Vec<&str>> = std::sync::Mutex::new(Vec::new());
    COUNTS[usize::from(copied.is_err())].fetch_add(1, Ordering::Relaxed);
    if let Err(why) = copied {
        let mut said = SAID.lock().unwrap_or_else(|e| e.into_inner());
        if !said.contains(&why) {
            said.push(why);
            tracing::info!(why, "WINMAC_METAL_DEPTH_COPY: a copy runs as the title's program");
        }
    }
}

/// With the frame line: what [`COUNTS`] counted over `frames` frames.
pub(crate) fn log(frames: f64) {
    let [copies, programs] = std::array::from_fn(|i| COUNTS[i].swap(0, Ordering::Relaxed));
    if copies + programs != 0 {
        tracing::info!(
            copies = format_args!("{:.1}", copies as f64 / frames),
            programs = format_args!("{:.1}", programs as f64 / frames),
            "WINMAC_METAL_DEPTH_COPY: the title's shadow map copies a frame, run as texture copies and as its program"
        );
    }
}

/// `check`: the buffer at `at` held `words` when the copy was recorded.
pub(crate) fn recheck(at: u64, words: [u32; 4]) {
    static LATE: AtomicU64 = AtomicU64::new(0);
    let now = read(at);
    if now != Some(words) && LATE.fetch_add(1, Ordering::Relaxed) < 16 {
        tracing::error!(
            at = format_args!("{at:#x}"),
            ?words,
            ?now,
            "WINMAC_METAL_DEPTH_COPY: the title changed a copy's constants after recording it"
        );
    }
}

/// The title memory the program's buffer view is of: its start and bytes.
pub(crate) fn constants(view: &View) -> Option<(u64, u64)> {
    match view {
        View::Constant(at, bytes) => Some((*at, u64::from(*bytes))),
        other => crate::descriptor::host::buffer_range(other),
    }
}

/// The program's four words in title memory.
pub(crate) fn read(at: u64) -> Option<[u32; 4]> {
    let mut bytes = [0u8; 16];
    crate::host::read_into(at as *const u8, &mut bytes)
        .then(|| std::array::from_fn(|i| u32::from_le_bytes(bytes[i * 4..i * 4 + 4].try_into().unwrap())))
}

#[cfg(test)]
mod tests {
    use super::{parse, shows_all, whole};
    use crate::descriptor::View;

    #[test]
    fn only_a_copy_of_the_whole_texture_is_one() {
        let one_over = |n: u32| (1.0 / n as f32).to_bits();
        let words = |n: u32, from, to| [one_over(n), one_over(n), from, to];
        for (size, slices) in [(128, 6), (256, 3), (512, 1), (768, 6), (2048, 1)] {
            assert!(whole(words(size, 0, 0), (size, size), slices, [size / 32, size / 32, slices]), "{size}, {slices}");
        }
        assert!(whole(words(512, 0, 0), (512, 512), 1, [17, 16, 1]), "groups past the edge store nothing");
        assert!(whole([one_over(256), one_over(128), 0, 0], (256, 128), 1, [8, 4, 1]));
        let refused = [
            ("a smaller source", words(128, 0, 0), (256, 256), 1, [8, 8, 1]),
            ("another height", words(256, 0, 0), (256, 128), 1, [8, 4, 1]),
            ("a part of it", words(256, 0, 0), (256, 256), 1, [7, 8, 1]),
            ("some slices", words(256, 0, 0), (256, 256), 6, [8, 8, 5]),
            ("more slices", words(256, 0, 0), (256, 256), 6, [8, 8, 7]),
            ("from another slice", words(256, 1, 0), (256, 256), 6, [8, 8, 6]),
            ("into another slice", words(256, 0, 1), (256, 256), 6, [8, 8, 6]),
            ("an odd size", words(255, 0, 0), (255, 255), 1, [8, 8, 1]),
            ("nothing read", [0; 4], (256, 256), 1, [8, 8, 1]),
        ];
        for (what, words, size, slices, groups) in refused {
            assert!(!whole(words, size, slices, groups), "{what}");
        }
    }

    #[test]
    fn a_view_of_some_slices_is_not_all() {
        let read = |dimension, first, count| View::Shader(1, Some([56, dimension, 0x1688, 0, 0, 1, first, count, 0, 0]));
        let written = |dimension, first, count| View::Unordered(1, 0, Some([56, dimension, 0, first, count, 0, 0, 0, 0, 0]));
        for (writes, view) in [(false, &read as &dyn Fn(u32, u32, u32) -> View), (true, &written)] {
            assert!(shows_all(&view(5, 0, 6), writes, 6));
            assert!(shows_all(&view(5, 0, u32::MAX), writes, 6));
            assert!(!shows_all(&view(5, 1, 5), writes, 6), "from the second slice on");
            assert!(!shows_all(&view(5, 0, 3), writes, 6), "half of them");
            assert!(shows_all(&view(4, 0, 0), writes, 1));
            assert!(!shows_all(&view(4, 0, 0), writes, 6), "one slice of an array");
            assert!(!shows_all(&view(9, 0, 6), writes, 6), "a cube");
            assert!(!shows_all(&view(5, 0, 6), !writes, 6), "a view of the other kind");
        }
        assert!(shows_all(&View::Shader(1, None), false, 6) && shows_all(&View::Unordered(1, 0, None), true, 6));
        assert!(!shows_all(&View::Constant(0x1000, 16), false, 1));
    }

    #[test]
    fn the_switch_takes_one_and_check() {
        assert_eq!([parse("1"), parse("check"), parse("0"), parse("")], [(true, false), (true, true), (false, false), (false, false)]);
    }
}
