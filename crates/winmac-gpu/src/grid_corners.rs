//! mac: `WINMAC_GRID_CORNERS=1` (unset or `0`: off; the launch script sets it): what sorts lamps into the cells of a coarse
//! grid is drawn again at the four corners of a cell.
//!
//! To light a picture the title draws what each lamp and fog volume reaches into a pass without a target, one pixel a cell,
//! and asks for every pixel a triangle touches (D3D12's conservative rasterization). Apple's chips draw only the pixels whose
//! centre is covered, so a cell that a volume reaches without covering its centre did not get that lamp: its light ended at
//! a straight edge, the side of a cell. After each such draw the same pipeline draws the same again, with the same
//! arguments, moved to the four corners of a cell. A straight edge then reaches each cell it touches. What is smaller than a
//! cell and lies between those five places is still missed.
//!
//! The pixel program is asked more than once for a cell. It is with conservative rasterization in any case: triangles that
//! share an edge touch the same cells. With no colour and no depth target there is nothing but memory a pixel program could
//! write ([`Asked::pixel`]), whatever is known of it: views of a descriptor table are not.
//!
//! `WINMAC_CONSERVATIVE_GRID=1` is the other answer to the same (`crate::pipeline::metal`): a geometry program that covers the
//! bounds of each triangle. It goes first. A draw that went through its geometry program is not drawn again here, and one it
//! does not take (a mesh program, an input layout, inputs that are not flat, no triangle list) is.
//!
//! `WINMAC_GRID_CORNER_LAYERS=<n>` (read by the bridge, tools/metal/bridge/grid-corners.h): the drawings go to layers of
//! their own, so that all cores of the GPU take part ([`apart`]).

use std::sync::OnceLock;

/// What a pipeline that asks for conservative rasterization draws.
#[derive(Clone, Copy, Debug, Default)]
pub(crate) struct Asked {
    /// Filled triangles, one sample a pixel, by a program of the title's (no rectangles, no geometry program).
    pub(crate) triangles: bool,
    /// Its colour targets.
    pub(crate) targets: u32,
    /// It has a depth target.
    pub(crate) depth: bool,
    /// Its stencil operations give the same when done twice.
    pub(crate) stencil_twice: bool,
    /// One of its programs is known to write memory.
    pub(crate) writes: bool,
    /// It has a pixel program.
    pub(crate) pixel: bool,
}

/// Whether draws of `a` sort into cells, and may be drawn again.
pub(crate) fn sorts(a: Asked) -> bool {
    a.triangles && a.stencil_twice && a.targets == 0 && (a.writes || a.pixel && !a.depth)
}

/// Whether the drawings of such a pipeline may go side by side, each to a layer of its own: which of two drawings writes
/// first is nobody's to say. `locks`: one of its programs has locks. `layered`: its first program says itself which layer.
pub(crate) fn apart(sorts: bool, locks: bool, layered: impl FnOnce() -> bool) -> bool {
    sorts && !locks && !layered()
}

/// Whether the program in the translated `container` gives its primitives a layer to be drawn into (also where that cannot
/// be read).
pub(crate) fn layered(container: &[u8]) -> bool {
    /// `D3D_NAME_RENDER_TARGET_ARRAY_INDEX`.
    const LAYER: u32 = 4;
    const ELEMENT: usize = 32;
    let word = |b: &[u8], at: usize| Some(u32::from_le_bytes(b.get(at..at + 4)?.try_into().ok()?));
    let Ok(c) = winmac_shader::Container::parse(container) else { return true };
    let Some(part) = c.part(winmac_shader::FourCC::OSG1) else { return true };
    // The elements' count and where the first is; each with its stream, name, index and meaning first.
    let (Some(n), Some(first)) = (word(part.data, 0), word(part.data, 4)) else { return true };
    (0..n as usize).any(|i| word(part.data, first as usize + ELEMENT * i + 12).is_none_or(|meaning| meaning == LAYER))
}

/// Where a draw goes again, in pixels: a hair inside the corners, so that what only borders on a pixel stays out of it.
#[cfg_attr(not(windows), allow(dead_code))]
pub(crate) const CORNERS: [(f32, f32); 4] = [(-0.499, -0.499), (0.499, -0.499), (-0.499, 0.499), (0.499, 0.499)];

/// The switch, read once.
pub(crate) fn on() -> bool {
    static ON: OnceLock<bool> = OnceLock::new();
    *ON.get_or_init(|| crate::switch::on("WINMAC_GRID_CORNERS"))
}

#[cfg(test)]
mod tests {
    use super::*;

    const LAMP: Asked = Asked { triangles: true, targets: 0, depth: false, stencil_twice: true, writes: true, pixel: true };

    #[test]
    fn what_sorts_into_cells_is_told_from_wires() {
        assert!(sorts(LAMP));
        assert!(sorts(Asked { depth: true, ..LAMP }));
        // The title's own: its lamps write a view of a table, which its programs' notes do not say.
        assert!(sorts(Asked { writes: false, ..LAMP }));
        // With nothing to write there is nothing to draw, and a depth picture alone is a wire's or a shadow's.
        assert!(!sorts(Asked { writes: false, pixel: false, ..LAMP }));
        assert!(!sorts(Asked { writes: false, depth: true, ..LAMP }));
        assert!(!sorts(Asked { targets: 4, depth: true, ..LAMP }));
    }

    #[test]
    fn what_may_not_be_drawn_twice_is_left_alone() {
        assert!(!sorts(Asked { triangles: false, ..LAMP }));
        assert!(!sorts(Asked { stencil_twice: false, ..LAMP }));
    }

    #[test]
    fn only_what_sorts_into_cells_goes_side_by_side() {
        assert!(apart(true, false, || false));
        assert!(!apart(false, false, || false) && !apart(true, true, || false) && !apart(true, false, || true));
    }

    /// A container with only a signature of outputs, of these meanings.
    fn outputs(meanings: &[u32]) -> Vec<u8> {
        let mut part = vec![meanings.len() as u32, 8];
        for m in meanings {
            part.extend([0, 0, 0, *m, 0, 0, 0, 0]);
        }
        let data: Vec<u8> = part.iter().flat_map(|w| w.to_le_bytes()).collect();
        let mut c = b"DXBC".to_vec();
        c.extend([0u8; 16]);
        c.extend(1u32.to_le_bytes());
        c.extend((36 + 8 + data.len() as u32).to_le_bytes());
        c.extend(1u32.to_le_bytes());
        c.extend(36u32.to_le_bytes());
        c.extend(b"OSG1");
        c.extend((data.len() as u32).to_le_bytes());
        c.extend(data);
        c
    }

    #[test]
    fn a_program_that_chooses_a_layer_is_known_by_its_outputs() {
        assert!(!layered(&outputs(&[1, 0, 0])));
        assert!(layered(&outputs(&[1, 0, 4])));
        assert!(layered(b"no container"));
    }

    /// A straight edge at any slant: a cell it touches has its centre inside the shape moved to one of the corners.
    #[test]
    fn the_corners_reach_every_cell_a_straight_edge_touches() {
        for step in 0..360 {
            let (ny, nx) = (step as f32).to_radians().sin_cos();
            // The shape is all of `n * p <= d`; the cell is the unit square around the origin, its corner nearest the shape at -reach.
            let reach = 0.5 * (nx.abs() + ny.abs());
            for d in [-reach + 0.003, -0.25 * reach, 0.0, 0.5] {
                assert!(CORNERS.iter().any(|(x, y)| -(nx * x + ny * y) <= d), "slant {step}, distance {d}");
            }
            assert!(CORNERS.iter().all(|(x, y)| -(nx * x + ny * y) > -reach - 0.003), "slant {step}: too far");
        }
    }
}
