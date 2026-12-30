//! mac (`WINMAC_CLOUD_MOTION=1`): the title's program that lays its clouds over the picture, known by what it does.
//!
//! Nothing here names a program or a place in a table: each player's Mac looks through the programs its own title passes.
//! Looked for is a program that takes clouds drawn smaller than the picture, asks each point where it was in the picture before,
//! and mixes the two. Told in our own words, such a program
//!
//! 1. runs in groups of 8 by 8 points and holds 2 KB for each group: the points of a tile with a border around them;
//! 2. gets its tiles from a list (a buffer of single words), as only the tiles with clouds in them are worth the work;
//! 3. waits for the whole group exactly once: ahead of that it fills the group's memory, behind it it mixes;
//! 4. reads, behind that, one picture for where a point was across and down and for a weight, and leaves the third number,
//!    the distance, alone: it is the only picture it asks for just these three;
//! 5. reads, last ahead of that, a picture of three colours: the light the cloud lets through;
//! 6. reads at least two more pictures of the same table point by point behind it. A twin of it, for tiles with less in
//!    them, reads none; both run in the same picture and read the same clouds, so one is enough.
//!
//! 4 and 5 are the two pictures wanted. Whether they can be what they are taken for (format, size) is asked again at
//! every dispatch (`crate::list::metal`) and once more where they are used (tools/metal/bridge/cloud-motion.h).
//!
//! The first two are in the head of a program, so only a handful is read any further.

use winmac_shader::gfx10::{self, Encoding, Fields, NULL, Operand};
use winmac_shader::native::StageIo;
use winmac_shader::{NativeProgram, ResourceType, RootType};

/// Where such a program has the two pictures: the root parameter of the table, and dwords into it.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct Pictures {
    pub slot: u8,
    pub motion: u32,
    pub light: u32,
}

/// The dwords of a texture's descriptor.
const TEXTURE: u32 = 8;
/// Which channels a read asks for: across, down and the weight; three colours.
const PLACE_AND_WEIGHT: u8 = 0b1011;
const COLOURS: u8 = 0b0111;

/// Whether its head says so (1 and 2 above): costs nothing.
pub(crate) fn may_lay_clouds(p: &NativeProgram) -> bool {
    matches!(&p.io, StageIo::Cs(io) if io.threads == [8, 8, 1] && io.lds_bytes() == 2048)
        && p.used.iter().any(|u| u.kind == ResourceType::Srv && u.root == RootType::Table && u.dwords == 4 && u.stride == 4)
}

/// A descriptor by the scalar register its table's address is in, and its dword there.
type At = (u8, u32);

/// Where a program that lays clouds over the picture has the two pictures; `None` for any other.
pub(crate) fn lays_clouds(p: &NativeProgram) -> Option<Pictures> {
    if !may_lay_clouds(p) {
        return None;
    }
    // Which texture's descriptor a scalar register begins.
    let mut held: [Option<At>; 128] = [None; 128];
    let mut waits = 0;
    let (mut motion, mut light) = (None, None);
    let mut behind: Vec<At> = Vec::new();
    for i in gfx10::decode(&p.code).ok()? {
        match i.encoding {
            Encoding::Sopp if i.name() == Some("s_barrier") => waits += 1,
            Encoding::Smem => {
                let Fields::Smem { data: Some(Operand::Scalar { code, dwords }), base, offset, soffset, .. } = i.fields(p.wave64) else { continue };
                // What was there is gone, also of a descriptor that only reaches into it.
                let (from, to) = (usize::from(code), usize::from(code) + usize::from(dwords));
                held.iter_mut().take(to).skip(from.saturating_sub(TEXTURE as usize - 1)).for_each(|h| *h = None);
                let Operand::Scalar { code: base, dwords: 2 } = base else { continue };
                if matches!(soffset, Operand::Scalar { code: NULL, .. }) && offset >= 0 && offset % 4 == 0 {
                    for k in 0..u32::from(dwords) / TEXTURE {
                        if let Some(h) = held.get_mut(from + (k * TEXTURE) as usize) {
                            *h = Some((base, offset as u32 / 4 + k * TEXTURE));
                        }
                    }
                }
            }
            Encoding::Mimg if i.name() == Some("image_load") => {
                let Fields::Image { rsrc: Operand::Scalar { code, .. }, dmask, .. } = i.fields(p.wave64) else { continue };
                let at = held.get(usize::from(code)).copied().flatten();
                match (waits, dmask) {
                    // A second one, or one whose place cannot be told: another program than the one looked for.
                    (_, PLACE_AND_WEIGHT) if waits == 0 || at.is_none() || motion.is_some_and(|m| Some(m) != at) => return None,
                    (_, PLACE_AND_WEIGHT) => motion = at,
                    (0, COLOURS) => light = Some(at?),
                    (0, _) => {}
                    _ => behind.extend(at),
                }
            }
            _ => {}
        }
    }
    let (motion, light): (At, At) = (motion?, light?);
    behind.retain(|b| b.0 == motion.0 && b.1 != motion.1);
    behind.sort_unstable();
    behind.dedup();
    if waits != 1 || behind.len() < 2 || light.0 != motion.0 || light.1 == motion.1 {
        return None;
    }
    // The one table that has a texture to read at both places.
    let holds = |slot: u8, at: u32| {
        p.used.iter().any(|u| {
            (u.kind, u.root, u.slot, u.table_offset_dwords, u32::from(u.dwords)) == (ResourceType::Srv, RootType::Table, slot, at, TEXTURE)
        })
    };
    let mut slots: Vec<u8> = p.used.iter().map(|u| u.slot).filter(|s| holds(*s, motion.1) && holds(*s, light.1)).collect();
    slots.dedup();
    match slots[..] {
        [slot] => Some(Pictures { slot, motion: motion.1, light: light.1 }),
        _ => None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use winmac_shader::native::ComputeIo;
    use winmac_shader::{HwStage, UsedResource};

    // Console code of a few made-up programs, by AMD's public instruction reference. The table is in s20, another one in s4.
    const TABLE: u32 = 20;
    const OTHER: u32 = 4;
    const WAIT: u32 = 0xBF8A_0000;
    const END: u32 = 0xBF81_0000;

    /// `s_load_dwordx8 s<to>, s<base>, <dword * 4>`: a texture's descriptor.
    fn descriptor(to: u32, base: u32, dword: u32) -> Vec<u32> {
        vec![0x3D << 26 | 3 << 18 | to << 6 | base >> 1, 125 << 25 | dword * 4]
    }

    /// `image_load` of the texture in s<from>.
    fn point(from: u32, channels: u8) -> Vec<u32> {
        vec![0x3C << 26 | u32::from(channels) << 8 | 1 << 3, (from >> 2) << 16]
    }

    /// A program that lays clouds over the picture: light at dword 40 of its table, motion at 8, two more pictures at 56 and 64.
    fn parts() -> Vec<Vec<u32>> {
        vec![
            descriptor(32, TABLE, 24),
            descriptor(40, TABLE, 40),
            point(32, 0b0111),
            point(40, 0b0111),
            point(32, 0b0001),
            vec![WAIT],
            descriptor(48, TABLE, 8),
            point(48, 0b1011),
            descriptor(56, TABLE, 56),
            point(56, 0b0111),
            descriptor(56, TABLE, 64),
            point(56, 0b0001),
            point(48, 0b1011),
            vec![END],
        ]
    }

    fn used(slot: u8, dword: u32, dwords: u8, stride: u32) -> UsedResource {
        UsedResource { kind: ResourceType::Srv, root: RootType::Table, table_offset_dwords: dword, lower_bound: 0, stride, dwords, user_data: slot + 4, slot }
    }

    fn program(parts: &[Vec<u32>]) -> NativeProgram {
        let mut used_here = vec![used(3, 0, 4, 4)];
        used_here.extend([8, 24, 40, 56, 64].map(|at| used(3, at, 8, 4)));
        used_here.extend([8, 16].map(|at| used(0, at, 8, 4)));
        NativeProgram {
            stage: HwStage::Cs,
            wave64: false,
            vgprs: 8,
            layout: Vec::new(),
            used: used_here,
            io: StageIo::Cs(ComputeIo { rsrc2: 4 << 15, threads: [8, 8, 1] }),
            code: parts.iter().flatten().flat_map(|w| w.to_le_bytes()).collect(),
        }
    }

    /// The program with one of its parts replaced.
    fn with(at: usize, part: Vec<u32>) -> Option<Pictures> {
        let mut parts = parts();
        parts[at] = part;
        lays_clouds(&program(&parts))
    }

    const FOUND: Option<Pictures> = Some(Pictures { slot: 3, motion: 8, light: 40 });

    #[test]
    fn the_program_and_its_two_pictures_are_found() {
        assert_eq!(lays_clouds(&program(&parts())), FOUND);
        // Two descriptors read at once are two pictures: s_load_dwordx16 of 32 and 40.
        let both = vec![0x3D << 26 | 4 << 18 | 32 << 6 | TABLE >> 1, 125 << 25 | 32 * 4];
        let mut p = parts();
        p[0] = both;
        p.remove(1);
        assert_eq!(lays_clouds(&program(&p)), FOUND);
    }

    #[test]
    fn a_head_that_differs_is_not_read_any_further() {
        let head = |change: fn(&mut NativeProgram)| {
            let mut p = program(&parts());
            change(&mut p);
            (may_lay_clouds(&p), lays_clouds(&p))
        };
        assert_eq!(head(|_| {}), (true, FOUND));
        assert_eq!(head(|p| p.io = StageIo::Cs(ComputeIo { rsrc2: 4 << 15, threads: [8, 4, 1] })), (false, None));
        assert_eq!(head(|p| p.io = StageIo::Cs(ComputeIo { rsrc2: 3 << 15, threads: [8, 8, 1] })), (false, None));
        assert_eq!(head(|p| p.io = StageIo::None), (false, None));
        // No list of tiles: only a buffer of larger things.
        assert_eq!(head(|p| p.used[0].stride = 16), (false, None));
    }

    #[test]
    fn a_program_that_does_something_else_is_none() {
        // Never waits, or waits twice.
        assert_eq!(with(5, vec![]), None);
        assert_eq!(with(13, vec![WAIT, END]), None);
        // Asks for the distance too, or asks two pictures for a place and a weight.
        assert_eq!((with(7, point(48, 0b1111)), with(12, point(48, 0b1111))), (FOUND, FOUND));
        let mut never = parts();
        never[7] = point(48, 0b1111);
        never[12] = point(48, 0b1111);
        assert_eq!(lays_clouds(&program(&never)), None);
        assert_eq!(with(13, [point(56, 0b1011), descriptor(56, TABLE, 24), point(56, 0b0001), vec![END]].concat()), None);
        // Asks for it ahead of the wait, as well or only there.
        assert_eq!(with(4, point(32, 0b1011)), None);
        let mut early = parts();
        early[4] = [descriptor(48, TABLE, 8), point(48, 0b1011)].concat();
        early[7] = vec![];
        early[12] = vec![];
        assert_eq!(lays_clouds(&program(&early)), None);
        // No three colours ahead of the wait.
        assert_eq!(with(2, vec![]), FOUND);
        let mut dark = parts();
        dark[2] = vec![];
        dark[3] = vec![];
        assert_eq!(lays_clouds(&program(&dark)), None);
        // Its twin reads less behind the wait: one picture, or two of which one is another table's.
        assert_eq!(with(11, vec![]), None);
        assert_eq!(with(10, descriptor(56, OTHER, 16)), None);
    }

    #[test]
    fn a_place_that_cannot_be_told_is_none() {
        // The descriptor is from an address that is worked out, or something else has been read over it.
        let worked_out = vec![0x3D << 26 | 3 << 18 | 48 << 6 | TABLE >> 1, 8 << 25 | 32];
        assert_eq!(with(6, worked_out), None);
        let one_word = |to: u32| vec![0x3D << 26 | to << 6 | TABLE >> 1, 125 << 25];
        assert_eq!(with(8, [descriptor(56, TABLE, 56), one_word(58)].concat()), None);
        assert_eq!(with(8, [descriptor(56, TABLE, 56), one_word(64)].concat()), FOUND);
        // The light is another table's, the table has no texture there, or two tables have.
        assert_eq!(with(1, descriptor(40, OTHER, 16)), None);
        let mut p = program(&parts());
        p.used.retain(|u| (u.slot, u.table_offset_dwords) != (3, 40));
        assert_eq!(lays_clouds(&p), None);
        let mut p = program(&parts());
        p.used.push(used(0, 40, 8, 4));
        assert_eq!(lays_clouds(&p), None);
        // Code that does not decode.
        let mut p = program(&parts());
        p.code.pop();
        assert_eq!(lays_clouds(&p), None);
    }
}
