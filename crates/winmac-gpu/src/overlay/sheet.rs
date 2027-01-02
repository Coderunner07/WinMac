//! What stands where on a sheet: the settings menu and the full statistics
//! panel, as a list of shapes and lines of text in points. The Metal bridge
//! draws it with the Mac's own fonts (tools/metal/bridge/sheet.h, which has
//! the same numbers) and lays it over every picture presented.

use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};

const FILL: u32 = 1;
const STROKE: u32 = 2;
const TEXT: u32 = 3;
const RING: u32 = 4;
const GRAPH: u32 = 5;
const CLIP: u32 = 6;
const LINE: u32 = 7;
const EDGE: u32 = 8;

const CENTRE: u32 = 1;
const RIGHT: u32 = 2;
const WRAP: u32 = 16;

/// A colour with its alpha: red, green, blue, 255 for solid.
pub type Colour = [u8; 4];

pub const TEXT_INK: Colour = [243, 245, 248, 255];
pub const DIM: Colour = [174, 182, 194, 255];
pub const MINT: Colour = [97, 242, 196, 255];
pub const ON_MINT: Colour = [8, 20, 15, 255];
pub const AMBER: Colour = [255, 196, 107, 255];
pub const LINE_INK: Colour = [58, 65, 76, 255];
pub const WELL: Colour = [13, 16, 21, 255];
pub const PICKED: Colour = [36, 68, 59, 255];
pub const ON: Colour = [31, 158, 120, 255];
pub const OFF: Colour = [89, 98, 115, 255];
pub const WHITE: Colour = [255, 255, 255, 255];

/// A sheet's ground, `percent` solid.
pub fn ground(percent: u32) -> Colour {
    [18, 21, 27, (percent.min(100) * 255 / 100) as u8]
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Weight {
    Plain = 0,
    Bold = 4,
    Heavy = 8,
}

#[derive(Debug, Clone, Copy, PartialEq)]
struct Item {
    kind: u32,
    colour: u32,
    place: [f32; 4],
    r: f32,
    style: u32,
    at: u32,
    len: u32,
}

/// A list being written. Text is placed by the middle of its capitals.
#[derive(Debug, Clone, PartialEq)]
pub struct Sheet {
    pub width: f32,
    pub height: f32,
    items: Vec<Item>,
    tail: Vec<u8>,
}

impl Sheet {
    /// A sheet with its ground, its outline and its corners cut.
    pub fn new(width: f32, height: f32, ground: Colour) -> Sheet {
        let mut s = Sheet { width, height, items: Vec::with_capacity(128), tail: Vec::with_capacity(1024) };
        s.item(CLIP, [0; 4], [0.0, 0.0, width, height], 16.0, 0);
        s.fill([0.0, 0.0, width, height], 0.0, ground);
        s.stroke([0.5, 0.5, width - 1.0, height - 1.0], 15.5, 1.0, [255, 255, 255, 41]);
        s
    }

    fn item(&mut self, kind: u32, colour: Colour, place: [f32; 4], r: f32, style: u32) {
        self.items.push(Item { kind, colour: u32::from_le_bytes(colour), place, r, style, at: 0, len: 0 });
    }

    /// A rectangle (x, y, width, height) with round corners.
    pub fn fill(&mut self, place: [f32; 4], radius: f32, colour: Colour) {
        self.item(FILL, colour, place, radius, 0);
    }

    pub fn stroke(&mut self, place: [f32; 4], radius: f32, width: f32, colour: Colour) {
        self.item(STROKE, colour, place, radius, (width * 16.0) as u32);
    }

    /// From one point to another.
    pub fn line(&mut self, from: [f32; 2], to: [f32; 2], width: f32, colour: Colour) {
        self.item(LINE, colour, [from[0], from[1], to[0], to[1]], width, 0);
    }

    /// A part (0 to 1) of a circle from the top on, around `middle`.
    pub fn ring(&mut self, middle: [f32; 2], radius: f32, width: f32, part: f32, colour: Colour) {
        self.item(RING, colour, [middle[0], middle[1], radius, width], part.clamp(0.0, 1.0), 0);
    }

    /// The text from here on stands on a dark outline, the stronger the less solid the `ground` behind it is (percent).
    pub fn edge(&mut self, ground: u32) {
        if ground < 90 {
            let clear = (90 - ground.min(90)) as f32 / 90.0;
            self.item(EDGE, [8, 10, 14, (120.0 + 120.0 * clear) as u8], [0.0; 4], 0.7 + 0.7 * clear, 0);
        }
    }

    /// No outline from here on: dark letters on a light field.
    pub fn no_edge(&mut self) {
        self.item(EDGE, [0; 4], [0.0; 4], 0.0, 0);
    }

    /// Quiet text is brighter where the ground lets the picture through: on its outline grey would be lost.
    pub fn brighten(&mut self) {
        for i in self.items.iter_mut().filter(|i| i.kind == TEXT && i.colour == u32::from_le_bytes(DIM)) {
            i.colour = u32::from_le_bytes([222, 227, 234, 255]);
        }
    }

    fn words(&mut self, place: [f32; 4], size: f32, style: u32, colour: Colour, text: &str) {
        if text.is_empty() {
            return;
        }
        let at = self.tail.len() as u32;
        self.tail.extend_from_slice(text.as_bytes());
        self.item(TEXT, colour, place, size, style);
        let last = self.items.last_mut().expect("just pushed");
        (last.at, last.len) = (at, text.len() as u32);
    }

    /// Text from `x` on, cut past `width` (0: never).
    pub fn text(&mut self, x: f32, y: f32, width: f32, size: f32, weight: Weight, colour: Colour, text: &str) {
        self.words([x, y, width, 0.0], size, weight as u32, colour, text);
    }

    /// Text that ends at `right`, cut past `width`.
    pub fn right(&mut self, right: f32, y: f32, width: f32, size: f32, weight: Weight, colour: Colour, text: &str) {
        self.words([right - width, y, width, 0.0], size, weight as u32 | RIGHT, colour, text);
    }

    /// Text in the middle of `width` from `x` on.
    pub fn centre(&mut self, x: f32, y: f32, width: f32, size: f32, weight: Weight, colour: Colour, text: &str) {
        self.words([x, y, width, 0.0], size, weight as u32 | CENTRE, colour, text);
    }

    /// Text in lines of `width`, `lines` at most; `y` is the top of the first.
    pub fn wrapped(&mut self, x: f32, y: f32, width: f32, lines: u32, size: f32, colour: Colour, text: &str) {
        self.words([x, y, width, 0.0], size, WRAP | lines << 16, colour, text);
    }

    /// A line graph of values from 0 to 1, oldest first, filled below.
    pub fn graph(&mut self, place: [f32; 4], colour: Colour, values: impl Iterator<Item = f32>) {
        while !self.tail.len().is_multiple_of(4) {
            self.tail.push(b' ');
        }
        let at = self.tail.len() as u32;
        let mut n = 0;
        for v in values {
            self.tail.extend_from_slice(&v.to_le_bytes());
            n += 1;
        }
        self.item(GRAPH, colour, place, 1.5, 0);
        let last = self.items.last_mut().expect("just pushed");
        (last.at, last.len) = (at, n);
    }

    /// The list as the bridge reads it (`struct sheet_list`).
    pub fn bytes(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(8 + self.items.len() * 40 + self.tail.len());
        out.extend_from_slice(&(self.items.len() as u32).to_le_bytes());
        out.extend_from_slice(&(self.tail.len() as u32).to_le_bytes());
        for i in &self.items {
            out.extend_from_slice(&i.kind.to_le_bytes());
            out.extend_from_slice(&i.colour.to_le_bytes());
            for v in i.place.iter().chain([&i.r]) {
                out.extend_from_slice(&v.to_le_bytes());
            }
            for v in [i.style, i.at, i.len] {
                out.extend_from_slice(&v.to_le_bytes());
            }
        }
        out.extend_from_slice(&self.tail);
        out
    }

    /// Every text of the sheet, for tests.
    pub fn texts(&self) -> Vec<&str> {
        self.items
            .iter()
            .filter(|i| i.kind == TEXT)
            .filter_map(|i| std::str::from_utf8(&self.tail[i.at as usize..(i.at + i.len) as usize]).ok())
            .collect()
    }
}

/// About how wide `text` is in the Mac's font, in points: for boxes around
/// words. The bridge measures the words themselves.
pub fn width(text: &str, size: f32) -> f32 {
    let em: f32 = text
        .chars()
        .map(|c| match c {
            'i' | 'j' | 'l' | 'I' | '.' | ',' | ':' | '\'' | '|' | ' ' => 0.27,
            'f' | 'r' | 't' | '(' | ')' | '[' | ']' | '-' => 0.37,
            'm' | 'w' => 0.83,
            'M' | 'W' | '%' => 0.9,
            '0'..='9' => 0.63,
            'A'..='Z' => 0.68,
            '\u{2190}'..='\u{21ff}' => 0.95,
            _ => 0.56,
        })
        .sum();
    em * size
}

/// The sheets, by their number at the bridge.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Which {
    Menu = 0,
    Stats = 1,
}

/// The size and the place of the statistics, which the player can change with the mouse.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct Stand {
    /// In percent; 0 says nothing (the menu's, which has one size and one place).
    pub size: u32,
    /// How far across and down, in percent of the room beside the sheet; `None`: its usual place.
    pub across: Option<u32>,
    pub down: Option<u32>,
}

impl Stand {
    /// A part of the place as the bridge has it: one more than the percent, 0 for the usual place.
    pub(crate) fn told(part: Option<u32>) -> u64 {
        part.map_or(0, |p| u64::from(p.min(100)) + 1)
    }

    pub(crate) fn heard(part: u64) -> Option<u32> {
        part.checked_sub(1).map(|p| p.min(100) as u32)
    }
}

/// What is to be told about a sheet at the next present.
pub(crate) enum News {
    Show(Box<Sheet>, Stand),
    Hide,
}

static NEWS: [Mutex<Option<News>>; 2] = [const { Mutex::new(None) }; 2];
/// The one thing a present reads while nothing changed.
static CHANGED: AtomicBool = AtomicBool::new(false);

fn put(which: Which, news: News) {
    *NEWS[which as usize].lock().unwrap_or_else(|e| e.into_inner()) = Some(news);
    CHANGED.store(true, Ordering::Release);
}

/// Shows `sheet` from one of the next presents on, in place of the one before.
pub fn show(which: Which, sheet: Sheet, stand: Stand) {
    put(which, News::Show(Box::new(sheet), stand));
}

pub fn hide(which: Which) {
    put(which, News::Hide);
}

pub(crate) fn changed() -> bool {
    CHANGED.load(Ordering::Acquire)
}

pub(crate) fn take() -> Vec<(u64, News)> {
    CHANGED.store(false, Ordering::Release);
    NEWS.iter()
        .enumerate()
        .filter_map(|(i, n)| n.lock().unwrap_or_else(|e| e.into_inner()).take().map(|n| (i as u64, n)))
        .collect()
}

/// A sheet the bridge could not take yet (no window): tried again, unless
/// there is a newer one.
pub(crate) fn again(which: u64, news: News) {
    let mut slot = NEWS[which as usize].lock().unwrap_or_else(|e| e.into_inner());
    if slot.is_none() {
        *slot = Some(news);
        CHANGED.store(true, Ordering::Release);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_list_has_the_bridges_layout() {
        let mut s = Sheet::new(100.0, 50.0, ground(94));
        s.text(1.0, 2.0, 0.0, 13.0, Weight::Bold, MINT, "é60");
        s.graph([0.0, 0.0, 10.0, 10.0], MINT, [0.0f32, 0.5, 1.0].into_iter());
        let b = s.bytes();
        let u = |at: usize| u32::from_le_bytes(b[at..at + 4].try_into().unwrap());
        assert_eq!(u(0), 5);
        assert_eq!(u(4), 16, "the text's 4 bytes and three floats");
        assert_eq!(b.len(), 8 + 5 * 40 + 16);
        let text = 8 + 3 * 40;
        assert_eq!((u(text), u(text + 4), u(text + 28), u(text + 32), u(text + 36)), (TEXT, u32::from_le_bytes(MINT), 4, 0, 4));
        let graph = text + 40;
        assert_eq!((u(graph), u(graph + 32), u(graph + 36)), (GRAPH, 4, 3));
        assert_eq!(s.texts(), ["é60"]);
    }

    #[test]
    fn a_place_goes_to_the_bridge_and_back() {
        for part in [None, Some(0), Some(37), Some(100)] {
            assert_eq!(Stand::heard(Stand::told(part)), part);
        }
        assert_eq!((Stand::told(None), Stand::told(Some(0)), Stand::told(Some(900))), (0, 1, 101));
    }

    #[test]
    fn a_ground_is_as_solid_as_asked() {
        assert_eq!(ground(100)[3], 255);
        assert_eq!(ground(0)[3], 0);
        assert_eq!(ground(250)[3], 255);
    }
}
