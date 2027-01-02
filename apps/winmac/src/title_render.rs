//! The pools of render targets for `WINMAC_PRO_LOOK=1`, whose targets are larger than the console profile's own.
//!
//! The title takes its targets from two pools made at start, and stops itself (`0x80000003`) when one is full. With the
//! look on, Series X's own pools hold the targets of 1920x1080, 2560x1080 and 2304x1440, not those of 2560x1440, 4K,
//! 3440x1440 or 3456x2160; Series S's hold none. Both are committed whole at start, so a size that fits keeps what it has.

// Heap 2 of the per-console sizes, matching the table in `winmac-ultrawide`; its allocator keeps 32 bits.
#[cfg(any(windows, test))]
const HEAP_S: usize = 0x6186250 + 8 + 2 * 8;
#[cfg(any(windows, test))]
const HEAP_X: usize = HEAP_S + 0x50;
/// Series X's own.
#[cfg(any(windows, test))]
const STOCK: u64 = 2199 << 20;
#[cfg(any(windows, test))]
const STOCK_PAGES: u32 = 0x2c60; // 710 MiB in 64 KiB pages
/// What the look needs at 4K and the sizes below it.
#[cfg(any(windows, test))]
const PRO: u64 = 3 << 30;
#[cfg(any(windows, test))]
const PRO_PAGES: u32 = 16384; // 1024 MiB
#[cfg(any(windows, test))]
const MOST: u64 = 0xfff0_0000;

/// The bytes of the target heap and the pages of the page pool the look needs at `output` (`None`: the console's own,
/// 4K), where the heap has `heap` bytes now. `None`: the console profile's pools hold them.
#[cfg(any(windows, test))]
fn needed(series_s: bool, output: Option<(u32, u32)>, heap: u64) -> Option<(u64, u32)> {
    let px = |(w, h): (u32, u32)| u64::from(w) * u64::from(h);
    let size = output.unwrap_or((3840, 2160));
    // The largest output and the largest UI plane (that of 2560x1080) seen to fit.
    let fits = px(size) <= 2304 * 1440 && px(winmac_ultrawide::ui_plane(size.0, size.1)) <= 5120 * 2160;
    if fits {
        return series_s.then_some((STOCK.max(heap), STOCK_PAGES));
    }
    // Past 4K the ultrawide patches grew the heap with the picture: the look's share comes on top.
    Some(((heap.max(STOCK) * PRO / STOCK).next_multiple_of(2 << 20).min(MOST), PRO_PAGES))
}

#[cfg(windows)]
pub fn pro_targets(base: usize, size: usize, series_s: bool, output: Option<(u32, u32)>) -> anyhow::Result<()> {
    use winmac_ultrawide::{PAGE_BLOCK, page_counts, raise_pages};
    let at = if series_s { HEAP_S } else { HEAP_X };
    if size < HEAP_X + 8 {
        return Ok(());
    }
    // SAFETY: the title image is mapped, its size checked, and no title thread runs yet.
    let read = |at: usize, len: usize| unsafe { std::slice::from_raw_parts((base + at) as *const u8, len) }.to_vec();
    let now = read(at, 8);
    let heap = u64::from_le_bytes(now[..].try_into()?);
    anyhow::ensure!((256 << 20..=MOST).contains(&heap), "render pool image mismatch at {at:#x}");
    let Some((bytes, pages)) = needed(series_s, output, heap) else {
        return Ok(());
    };
    let mut edits = Vec::new();
    if bytes > heap {
        edits.push((at, now, bytes.to_le_bytes().to_vec()));
    }
    // (`None`: the patches for a size past 4K have sized the page pool, for more than the look needs.)
    let block = read(PAGE_BLOCK, 24);
    let had = page_counts(&block).map(|(s, x)| if series_s { s } else { x });
    if had.is_some_and(|had| had < pages) {
        edits.extend(
            raise_pages(base, size, &block, series_s, pages)
                .ok_or_else(|| anyhow::anyhow!("could not reserve the Pro Look page table"))?,
        );
    }
    for (at, old, _) in &edits {
        anyhow::ensure!(*at + old.len() <= size, "render pool site outside image");
        anyhow::ensure!(read(*at, old.len()) == *old, "render pool image mismatch at {at:#x}");
    }
    if edits.is_empty() {
        return Ok(());
    }
    for (at, old, new) in edits {
        anyhow::ensure!(
            winmac_loader::patch_code(base as u64, at as u32, &old, &new),
            "render pool write failed at {at:#x}"
        );
    }
    println!(
        "pro targets    render-target heap {} -> {} MiB, page pool {} -> {} MiB",
        heap >> 20,
        bytes.max(heap) >> 20,
        had.map_or("as sized".to_string(), |had| (had / 16).to_string()),
        had.map_or("as sized".to_string(), |had| (had.max(pages) / 16).to_string()),
    );
    Ok(())
}

#[test]
fn the_look_grows_the_pools_only_where_they_are_too_small() {
    const S: u64 = 1277 << 20;
    // The sizes that run on Series X's own pools, at no cost.
    for size in [(1280, 720), (1728, 1080), (1920, 1080), (2560, 1080), (2304, 1440)] {
        assert_eq!(needed(false, Some(size), STOCK), None, "{size:?}");
        assert_eq!(needed(true, Some(size), S), Some((STOCK, STOCK_PAGES)), "{size:?}: Series S gets Series X's");
    }
    // Those that stopped the title, its own 4K among them.
    for size in [None, Some((3840, 2160)), Some((2560, 1440)), Some((3440, 1440)), Some((3456, 2160))] {
        for (series_s, heap) in [(false, STOCK), (true, S), (true, STOCK)] {
            assert_eq!(needed(series_s, size, heap), Some((PRO, PRO_PAGES)), "{size:?}");
        }
    }
    // A UI plane larger than any seen to fit, at a small output.
    assert_eq!(needed(false, Some((2560, 720)), STOCK), Some((PRO, PRO_PAGES)));
    // Past 4K on top of what the size needs, within the allocator's 32 bits.
    let grown = needed(false, Some((5120, 2160)), 2932 << 20).unwrap().0;
    assert!(grown > PRO && grown <= MOST);
    assert_eq!(needed(false, Some((7680, 4320)), MOST), Some((MOST, PRO_PAGES)));
    // The title was seen to ask for 0x320d pages; a count is shifted to bytes in 32 bits.
    assert!((0x320d..=u32::MAX >> 16).contains(&PRO_PAGES));
}
