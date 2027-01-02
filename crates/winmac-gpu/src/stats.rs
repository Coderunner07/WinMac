//! The full statistics panel over the game: a switch of the settings menu
//! (F10), off unless turned on. The small counter in the corner is the
//! bridge's own and has nothing to do with it.
//!
//! Off, a present reads one flag. On, a present keeps its frame's time, and
//! twice a second the numbers are looked at and the panel is written as a
//! [`Sheet`], which the bridge draws on a queue of its own.

#![cfg_attr(not(windows), allow(dead_code))]

use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Mutex, MutexGuard};

use crate::live::FrameMaker;
use crate::overlay::sheet::{self, AMBER, DIM, LINE_INK, MINT, Sheet, Stand, TEXT_INK, WELL, Weight, Which};

static ON: AtomicBool = AtomicBool::new(false);
/// How solid the panel's ground is, in percent.
static GROUND: AtomicU32 = AtomicU32::new(GROUND_USUAL);
/// Its size, and where it stands.
static STAND: Mutex<Stand> = Mutex::new(Stand { size: SIZE_USUAL, across: None, down: None });
pub const GROUND_USUAL: u32 = 94;
pub const SIZE_USUAL: u32 = 100;
/// What the player made of that with the mouse, until the menu's file has it.
static DRAGGED: Mutex<Option<Stand>> = Mutex::new(None);
/// Bytes read from the title's files.
static READ: AtomicU64 = AtomicU64::new(0);

/// The settings menu is open: its head shows the rate and the last frames.
static WATCHED: AtomicBool = AtomicBool::new(false);
/// Pictures shown a second, as an `f32`'s bits; 0: as many as are drawn.
static SHOWN: AtomicU32 = AtomicU32::new(0);

/// The settings menu opens or closes.
pub fn watch(open: bool) {
    WATCHED.store(open, Ordering::Release);
}

/// Whether a present has anything to do for the panel or for the menu's head.
pub(crate) fn wanted() -> bool {
    on() || WATCHED.load(Ordering::Acquire)
}

/// What the menu's head shows.
#[derive(Debug, Clone, Default)]
pub struct Glance {
    /// The title's own rate over the last second.
    pub fps: Option<f32>,
    /// What is shown with frame generation.
    pub shown: Option<f32>,
    /// The last frames, in milliseconds, oldest first.
    pub frames: Vec<f32>,
}

/// The rate and the last frames, while the menu is open or the panel is shown.
pub fn glance() -> Glance {
    let times = TIMES.lock().unwrap_or_else(|e| e.into_inner());
    let shown = f32::from_bits(SHOWN.load(Ordering::Acquire));
    Glance {
        fps: rate_of(times.iter().rev().copied(), 1000.0),
        shown: (shown > 0.0).then_some(shown),
        frames: times.iter().skip(times.len().saturating_sub(GRAPH / 2)).copied().collect(),
    }
}

/// The title's own rate over the last `time`; `None` until so much was seen.
pub fn rate(time: std::time::Duration) -> Option<f32> {
    rate_of(TIMES.lock().unwrap_or_else(|e| e.into_inner()).iter().rev().copied(), time.as_secs_f32() * 1000.0)
}

/// The rate over the newest frames (first) that fill `ms`.
fn rate_of(newest: impl Iterator<Item = f32>, ms: f32) -> Option<f32> {
    let (mut all, mut n) = (0.0, 0);
    for took in newest {
        all += took;
        n += 1;
        if all >= ms {
            return Some(n as f32 * 1000.0 / all);
        }
    }
    None
}

/// What the last frames took, in milliseconds.
static TIMES: std::sync::Mutex<std::collections::VecDeque<f32>> = std::sync::Mutex::new(std::collections::VecDeque::new());

pub fn on() -> bool {
    ON.load(Ordering::Acquire)
}

/// Turns the panel on or off from the next present on.
pub fn set(on: bool) {
    if ON.swap(on, Ordering::AcqRel) && !on {
        sheet::hide(Which::Stats);
    }
}

/// The ground's solidity in percent; `None`: the usual.
pub fn set_ground(percent: Option<u32>) {
    GROUND.store(percent.unwrap_or(GROUND_USUAL).min(100), Ordering::Release);
}

/// The panel's size in percent; `None`: the usual.
pub fn set_size(percent: Option<u32>) {
    stand().size = percent.unwrap_or(SIZE_USUAL).clamp(50, 150);
}

/// How far across the panel stands, in percent of the room beside it; `None`: its usual place.
pub fn set_across(percent: Option<u32>) {
    stand().across = percent.map(|p| p.min(100));
}

/// The same from the top down.
pub fn set_down(percent: Option<u32>) {
    stand().down = percent.map(|p| p.min(100));
}

fn stand() -> MutexGuard<'static, Stand> {
    STAND.lock().unwrap_or_else(|e| e.into_inner())
}

/// The size and the place the player gave the panel with the mouse since the last call.
pub fn dragged() -> Option<Stand> {
    DRAGGED.lock().unwrap_or_else(|e| e.into_inner()).take()
}

/// The next present writes what each frame took into the log and does not wait for its five seconds to be over.
static TELL_FRAMES: AtomicBool = AtomicBool::new(false);

/// At the end of a measured scene: its last frames go into the log too.
pub fn tell_frame_times() {
    TELL_FRAMES.store(true, Ordering::Release);
}

pub(crate) fn frame_times_asked() -> bool {
    TELL_FRAMES.load(Ordering::Acquire) && TELL_FRAMES.swap(false, Ordering::AcqRel)
}

/// `bytes` more were read from one of the title's files.
pub fn read(bytes: usize) {
    READ.fetch_add(bytes as u64, Ordering::Relaxed);
}

/// Frames the graph shows, and those the lows are taken from.
const GRAPH: usize = 120;
const KEPT: usize = 1000;

/// What the frames of the last while took, in milliseconds.
#[derive(Debug, Clone, Copy, Default, PartialEq)]
struct Times {
    average: f32,
    least: f32,
    most: f32,
    /// 99 of 100 frames took no longer.
    p99: f32,
    /// The rate of the slowest hundredth and the slowest thousandth; 0: too few frames to say.
    low1: f32,
    low01: f32,
}

impl Times {
    fn of(frames: &[f32]) -> Times {
        if frames.is_empty() {
            return Times::default();
        }
        let mut sorted = frames.to_vec();
        sorted.sort_by(f32::total_cmp);
        let n = sorted.len();
        let at = |part: f32| sorted[((n as f32 * part).ceil() as usize).clamp(1, n) - 1];
        let low = |one_in: usize| {
            let count = n / one_in;
            if count == 0 { 0.0 } else { 1000.0 * count as f32 / sorted[n - count..].iter().sum::<f32>() }
        };
        Times { average: sorted.iter().sum::<f32>() / n as f32, least: sorted[0], most: sorted[n - 1], p99: at(0.99), low1: low(100), low01: low(1000) }
    }
}

/// What holds the frame rate back.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Limit {
    Gpu,
    Cpu,
    /// The frame-rate limit, or nothing that stands out.
    Steady,
}

impl Limit {
    /// From the time between two frames, the GPU's work for one, and the rate the title is held to (0: none).
    fn of(frame_ms: f32, gpu_ms: f32, cap: u32) -> Limit {
        if frame_ms <= 0.0 || gpu_ms <= 0.0 || (cap != 0 && frame_ms <= 1000.0 / cap as f32 * 1.03) {
            Limit::Steady
        } else if gpu_ms >= frame_ms * 0.9 {
            Limit::Gpu
        } else {
            Limit::Cpu
        }
    }
}

/// Everything the panel says. A number below 0, or an empty text, is not known.
#[derive(Debug, Clone, Default)]
struct Facts {
    frames: Vec<f32>,
    fps: f32,
    shown: f32,
    gpu_ms: f32,
    cap: u32,
    cpu_all: f32,
    cpu_game: f32,
    cores: u64,
    gpu_cores: u64,
    chip: String,
    heat: i64,
    draws: (u32, u32),
    shows: (u32, u32),
    upscaler: String,
    maker: Option<FrameMaker>,
    /// Pictures a second frame generation aims for, or its multiplier.
    target: u32,
    factor: u32,
    lighting: &'static str,
    errors: u64,
    /// Bytes.
    memory: u64,
    memory_used: u64,
    footprint: u64,
    swap: u64,
    pressure: u64,
    metal: u64,
    metal_limit: u64,
    /// Where WinMac starts to give memory back; 0: it does not.
    metal_line: u64,
    textures: u64,
    targets: u64,
    buffers: u64,
    rays: u64,
    wrapped: u64,
    pool: Option<(u64, u64)>,
    read_per_s: f64,
    upload_ms: f32,
    making: u64,
    made: u64,
    skipped: u64,
    skipped_lately: u64,
    seconds: u64,
    frame: u64,
}

const W: f32 = 640.0;
const H: f32 = 560.0;
/// The two columns.
const A: (f32, f32) = (18.0, 309.0);
const B: (f32, f32) = (341.0, 622.0);
const ROW: f32 = 19.0;

/// The parts of Metal's memory, in the order of the bar. Told apart also with a colour vision deficiency.
const PARTS: [(&str, sheet::Colour); 6] = [
    ("Textures", [31, 169, 127, 255]),
    ("Render targets", [76, 147, 240, 255]),
    ("Buffers", [184, 134, 11, 255]),
    ("Ray tracing", [166, 115, 232, 255]),
    ("Game's own", [217, 96, 90, 255]),
    ("Other", [125, 135, 150, 255]),
];

fn gb(bytes: u64) -> String {
    format!("{:.1}", bytes as f64 / f64::from(1u32 << 30))
}

/// 1234567 as 1,234,567.
fn grouped(n: u64) -> String {
    let digits = n.to_string();
    let mut out = String::new();
    for (i, c) in digits.chars().enumerate() {
        if i != 0 && (digits.len() - i).is_multiple_of(3) {
            out.push(',');
        }
        out.push(c);
    }
    out
}

/// The release, and the commit where the launch script says it.
fn build() -> String {
    let revision = std::env::var("WINMAC_REVISION").unwrap_or_default();
    let commit = revision.split_whitespace().next().unwrap_or_default();
    format!("WinMac {} {commit}", env!("CARGO_PKG_VERSION")).trim_end().to_owned()
}

/// A pen that goes down one column.
struct Column<'a> {
    s: &'a mut Sheet,
    x: (f32, f32),
    y: f32,
}

impl Column<'_> {
    fn head(&mut self, name: &str, right: &str) {
        self.y += 11.0;
        self.s.text(self.x.0, self.y, 130.0, 13.0, Weight::Heavy, MINT, name);
        self.s.right(self.x.1, self.y, 190.0, 12.0, Weight::Plain, TEXT_INK, right);
        self.y += 20.0;
    }

    fn row(&mut self, name: &str, value: &str) {
        self.row_in(name, value, TEXT_INK);
    }

    fn row_in(&mut self, name: &str, value: &str, ink: sheet::Colour) {
        self.s.text(self.x.0, self.y, 130.0, 12.0, Weight::Plain, DIM, name);
        self.s.right(self.x.1, self.y, 190.0, 12.0, Weight::Bold, ink, value);
        self.y += ROW;
    }

    /// A bar of parts out of `all`, with a mark.
    fn bar(&mut self, parts: &[(u64, sheet::Colour)], all: u64, mark: u64) {
        let (x, w) = (self.x.0, self.x.1 - self.x.0);
        self.s.fill([x, self.y - 5.0, w, 10.0], 3.0, LINE_INK);
        let along = |bytes: u64| if all == 0 { 0.0 } else { (bytes as f64 / all as f64).min(1.0) as f32 * w };
        let mut at = 0;
        for &(bytes, colour) in parts {
            let (from, to) = (along(at), along(at + bytes));
            // A gap tells neighbours apart; a part too small to see is left out.
            if to - from > 2.0 {
                self.s.fill([x + from, self.y - 5.0, to - from - 1.5, 10.0], 2.0, colour);
            }
            at += bytes;
        }
        if mark != 0 && mark < all {
            self.s.fill([x + along(mark), self.y - 8.0, 2.0, 16.0], 1.0, TEXT_INK);
        }
        self.y += 20.0;
    }

    /// Names with their colour and value, two beside each other.
    fn legend(&mut self, items: &[(&str, sheet::Colour, String)]) {
        let half = (self.x.1 - self.x.0 - 14.0) / 2.0;
        for (i, (name, colour, value)) in items.iter().enumerate() {
            let x = self.x.0 + if i % 2 == 0 { 0.0 } else { half + 14.0 };
            self.s.fill([x, self.y - 4.0, 8.0, 8.0], 2.0, *colour);
            self.s.text(x + 14.0, self.y, half - 44.0, 12.0, Weight::Plain, DIM, name);
            self.s.right(x + half, self.y, 30.0, 12.0, Weight::Bold, TEXT_INK, value);
            if i % 2 == 1 || i + 1 == items.len() {
                self.y += ROW;
            }
        }
    }
}

fn heat(level: i64) -> (&'static str, sheet::Colour) {
    match level {
        0 => ("0, normal", TEXT_INK),
        1 => ("1, warm", TEXT_INK),
        2 => ("2, hot: the Mac slows down", AMBER),
        3.. => ("very hot: the Mac slows down", AMBER),
        _ => ("not known", DIM),
    }
}

fn size(v: (u32, u32)) -> String {
    if v.0 == 0 { "not known".into() } else { format!("{} × {}", v.0, v.1) }
}

fn maker(f: &Facts) -> String {
    let who = match f.maker {
        Some(FrameMaker::Nobody) => return "off".into(),
        None => return "not known".into(),
        Some(FrameMaker::NotNow) => return "waits for the world".into(),
        Some(FrameMaker::Redstone | FrameMaker::RedstoneNeural) => "AMD Redstone",
        Some(_) => "MetalFX",
    };
    if f.target > 1 { format!("{who}, steady {}", f.target) } else { format!("{who}, {}x", f.factor.max(2)) }
}

fn write(f: &Facts, ground: u32) -> Sheet {
    let mut s = Sheet::new(W, H, sheet::ground(ground));
    s.edge(ground);
    let lately = &f.frames[f.frames.len().saturating_sub(GRAPH)..];
    let times = Times::of(&f.frames);

    // The rate that is seen, the one that is drawn, and what holds it.
    let real = format!("{:.1}", f.fps);
    let making = f.shown >= 0.0;
    let big = if making { format!("{:.0}", f.shown) } else { format!("{:.0}", f.fps) };
    s.text(A.0, 36.0, 0.0, 42.0, Weight::Heavy, TEXT_INK, &big);
    let x = A.0 + sheet::width(&big, 42.0) + 10.0;
    s.text(x, 29.0, 0.0, 12.0, Weight::Plain, DIM, if making { "shown a second" } else { "frames a second" });
    if making {
        s.text(x, 45.0, 0.0, 12.0, Weight::Bold, TEXT_INK, &real);
        s.text(x + sheet::width(&real, 12.0) + 4.0, 45.0, 0.0, 12.0, Weight::Plain, DIM, "really drawn");
    }
    let frame_ms = if f.fps > 0.0 { 1000.0 / f.fps } else { 0.0 };
    s.right(A.1, 26.0, 100.0, 18.0, Weight::Heavy, TEXT_INK, &format!("{frame_ms:.1} ms"));
    let tag = match Limit::of(frame_ms, f.gpu_ms, f.cap) {
        Limit::Gpu => "GPU is the limit",
        Limit::Cpu => "CPU is the limit",
        Limit::Steady => "",
    };
    if !tag.is_empty() {
        let w = sheet::width(tag, 11.0) + 14.0;
        s.fill([A.1 - w, 40.0, w, 17.0], 5.0, AMBER);
        s.no_edge();
        s.centre(A.1 - w, 48.5, w, 11.0, Weight::Heavy, [20, 23, 29, 255], tag);
        s.edge(ground);
    }

    // The last frames, against a round number above the longest of them.
    let most = lately.iter().copied().fold(0.0f32, f32::max);
    let top = [20.0f32, 35.0, 50.0, 70.0, 100.0, 150.0, 250.0, 500.0].into_iter().find(|t| most <= *t).unwrap_or(1000.0);
    s.fill([A.0, 68.0, A.1 - A.0, 80.0], 8.0, WELL);
    s.graph([A.0 + 7.0, 76.0, A.1 - A.0 - 14.0, 65.0], MINT, lately.iter().map(|ms| ms / top));
    s.text(A.0 + 9.0, 78.0, 0.0, 11.0, Weight::Plain, DIM, &format!("{top:.0} ms"));
    s.right(A.1 - 9.0, 78.0, 120.0, 11.0, Weight::Plain, DIM, &format!("last {GRAPH} frames"));

    let low = |v: f32| if v > 0.0 { format!("{v:.1}") } else { "–".into() };
    let cells = [
        (format!("{:.1}", times.average), "average ms"), (low(times.low1), "1% low fps"), (low(times.low01), "0.1% low fps"),
        (format!("{:.1}", times.least), "shortest ms"), (format!("{:.1}", times.most), "longest ms"), (format!("{:.1}", times.p99), "99 of 100 under"),
    ];
    for (i, (value, name)) in cells.iter().enumerate() {
        let (x, y) = (A.0 + (i % 3) as f32 * 99.0, 168.0 + (i / 3) as f32 * 40.0);
        s.text(x, y, 95.0, 16.0, Weight::Heavy, TEXT_INK, value);
        s.text(x, y + 16.0, 95.0, 11.0, Weight::Plain, DIM, name);
    }

    let mut a = Column { s: &mut s, x: A, y: 240.0 };
    a.head("Processor", &format!("{} cores", f.cores));
    for (i, (percent, name)) in [(f.cpu_game, "the game"), (f.cpu_all, "whole Mac")].into_iter().enumerate() {
        let (x, y) = (A.0 + 24.0 + i as f32 * 135.0, a.y + 17.0);
        a.s.ring([x, y], 20.0, 5.0, 1.0, LINE_INK);
        if percent > 0.5 {
            a.s.ring([x, y], 20.0, 5.0, percent / 100.0, MINT);
        }
        let text = if percent >= 0.0 { format!("{percent:.0}%") } else { "–".into() };
        a.s.text(x + 32.0, y - 7.0, 60.0, 16.0, Weight::Heavy, TEXT_INK, &text);
        a.s.text(x + 32.0, y + 10.0, 80.0, 11.0, Weight::Plain, DIM, name);
    }
    a.y += 53.0;
    let (text, ink) = heat(f.heat);
    a.row_in("Heat", text, ink);
    let cores = if f.gpu_cores == 0 { String::new() } else { format!(", {} cores", f.gpu_cores) };
    a.head("Graphics", &format!("{}{cores}", f.chip));
    a.row("Work for each frame", &format!("{:.1} ms", f.gpu_ms));
    a.row("Draws", &size(f.draws));
    a.row("Shows", &size(f.shows));
    a.row("Upscaler", &f.upscaler);
    a.row("Frame generation", &maker(f));
    a.row("Lighting", f.lighting);
    a.row_in("Graphics errors", &grouped(f.errors), if f.errors == 0 { TEXT_INK } else { AMBER });

    s.fill([324.5, 18.0, 1.0, H - 56.0], 0.0, LINE_INK);
    let mut b = Column { s: &mut s, x: B, y: 16.0 };
    b.head("Memory of this Mac", &format!("{} of {:.0} GB", gb(f.memory_used), f.memory as f64 / f64::from(1u32 << 30)));
    let others = f.memory_used.saturating_sub(f.footprint);
    b.bar(&[(f.footprint, PARTS[0].1), (others, PARTS[1].1)], f.memory, 0);
    b.legend(&[("Game", PARTS[0].1, gb(f.footprint)), ("Other apps", PARTS[1].1, gb(others))]);
    b.row_in("Pressure", match f.pressure { 1 => "normal", 2 => "high", 4 => "critical", _ => "not known" }, if f.pressure > 1 { AMBER } else { TEXT_INK });
    b.row("Swapped to disk", &format!("{} GB", gb(f.swap)));
    b.head("Graphics memory", &format!("{} of {} GB", gb(f.metal), gb(f.metal_limit)));
    b.s.text(B.0, b.y, B.1 - B.0, 11.0, Weight::Plain, DIM, if f.metal_line != 0 {
        "Part of the game's. At the line WinMac tidies up."
    } else {
        "Part of the game's memory."
    });
    b.y += 20.0;
    // What the parts are counted from can overlap a little, so the game's own takes what the others leave at most.
    let mut left = f.metal;
    let mut parts = [f.textures, f.targets, f.buffers, f.rays, f.wrapped, 0].map(|v| {
        let v = v.min(left);
        left -= v;
        v
    });
    parts[5] = left;
    b.bar(&std::array::from_fn::<_, 6, _>(|i| (parts[i], PARTS[i].1)), f.metal_limit, f.metal_line);
    b.legend(&std::array::from_fn::<_, 6, _>(|i| (PARTS[i].0, PARTS[i].1, gb(parts[i]))));
    b.head("Loading", "");
    b.row("Stream pool", &f.pool.map_or("not known".into(), |(used, all)| format!("{} of {} GB", gb(used), gb(all))));
    b.row("Read from disk", &format!("{:.0} MB a second", f.read_per_s / 1e6));
    b.row("Preparing textures", &format!("{:.1} ms a frame", f.upload_ms));
    b.head("Shaders", "");
    b.row("Being made", &grouped(f.making));
    b.row("Made", &grouped(f.made));
    b.row("Left out of the picture", &format!("{}, last 5 s: {}", grouped(f.skipped), grouped(f.skipped_lately)));

    s.fill([A.0, H - 31.0, B.1 - A.0, 1.0], 0.0, LINE_INK);
    let y = H - 15.0;
    s.text(A.0 + 10.0, y, 180.0, 11.0, Weight::Plain, DIM, &build());
    let played = if f.seconds >= 3600 {
        format!("{}:{:02}:{:02}", f.seconds / 3600, f.seconds / 60 % 60, f.seconds % 60)
    } else {
        format!("{}:{:02}", f.seconds / 60, f.seconds % 60)
    };
    s.centre(A.0, y, B.1 - A.0, 11.0, Weight::Plain, DIM, &format!("Playing for {played}"));
    s.right(B.1, y, 180.0, 11.0, Weight::Plain, DIM, &format!("Frame {}", grouped(f.frame)));
    // The corner to drag (sheet.h).
    s.line([6.0, H - 17.0], [6.0, H - 6.0], 2.0, MINT);
    s.line([6.0, H - 6.0], [17.0, H - 6.0], 2.0, MINT);
    s.line([7.0, H - 7.0], [14.0, H - 14.0], 2.0, MINT);
    if ground < 80 {
        s.brighten();
    }
    s
}

/// What the numbers were at the last look.
#[cfg(windows)]
struct Seen {
    at: std::time::Instant,
    read: u64,
    upload_ns: u64,
    skipped: std::collections::VecDeque<u64>,
    looks: u64,
    pools: crate::metal::StatsMemory,
}

#[cfg(windows)]
struct State {
    /// Since the last look: frames, their time and the GPU's work, in ns.
    frames: u64,
    ns: u64,
    gpu_ns: u64,
    /// When the last frame was told.
    last: Option<std::time::Instant>,
    seen: Option<Seen>,
}

#[cfg(windows)]
static STATE: std::sync::Mutex<State> =
    std::sync::Mutex::new(State { frames: 0, ns: 0, gpu_ns: 0, last: None, seen: None });

/// One presented frame: the time since the one before and the GPU's work
/// that ended in it. On the presenting thread.
#[cfg(windows)]
pub(crate) fn frame(m: &crate::metal::Metal, frame: u64, took_ns: u64, gpu_ns: u64) {
    use std::time::{Duration, Instant};
    /// The heaps are walked under a lock for the parts of the memory: every fourth look.
    const POOLS: u64 = 4;
    let mut state = STATE.lock().unwrap_or_else(|e| e.into_inner());
    let state = &mut *state;
    {
        let mut times = TIMES.lock().unwrap_or_else(|e| e.into_inner());
        // Nobody looked for a while: what is kept is of another time.
        if state.last.is_some_and(|last| last.elapsed() > Duration::from_nanos(took_ns) + Duration::from_secs(1)) {
            times.clear();
            (state.frames, state.ns, state.gpu_ns, state.seen) = (0, 0, 0, None);
        }
        state.last = Some(Instant::now());
        if times.len() == KEPT {
            times.pop_front();
        }
        times.push_back(took_ns as f32 / 1e6);
    }
    state.frames += 1;
    state.ns += took_ns;
    state.gpu_ns += gpu_ns;
    if frame.is_multiple_of(10)
        && let Some(new) = m.sheet_dragged()
    {
        *stand() = new;
        *DRAGGED.lock().unwrap_or_else(|e| e.into_inner()) = Some(new);
    }
    let now = Instant::now();
    if state.seen.as_ref().is_some_and(|s| now.duration_since(s.at) < Duration::from_millis(500)) {
        return;
    }
    let Some(n) = m.sheet_numbers() else { return };
    let (read, upload_ns, skipped) = (READ.load(Ordering::Relaxed), crate::metal::upload_all_ns(), crate::pipeline::skips_so_far());
    let looks = state.seen.as_ref().map_or(0, |s| s.looks + 1);
    let pools = match &state.seen {
        Some(s) if !looks.is_multiple_of(POOLS) => s.pools.with(m.stats_memory(false)),
        _ => m.stats_memory(true),
    };
    let (read_per_s, upload_ms, mut lately) = match state.seen.take() {
        Some(s) => {
            let seconds = now.duration_since(s.at).as_secs_f64();
            (
                read.saturating_sub(s.read) as f64 / seconds,
                upload_ns.saturating_sub(s.upload_ns) as f32 / 1e6 / state.frames.max(1) as f32,
                s.skipped,
            )
        }
        None => (0.0, 0.0, std::collections::VecDeque::new()),
    };
    lately.push_back(skipped);
    if lately.len() > 11 {
        lately.pop_front();
    }
    let seconds = state.ns as f64 / 1e9;
    let fps = if seconds > 0.0 { (state.frames as f64 / seconds) as f32 } else { 0.0 };
    let pair = |v: u64| ((v >> 32) as u32, v as u32);
    let fsr = n.fsr4 > FSR4_SEEN.swap(n.fsr4, Ordering::Relaxed);
    let live = |o| crate::live::state(o).map_or(0, |(v, ok)| if ok { v } else { 0 });
    // The pictures beside the title's own; what is shown is both.
    let shown = if n.shown > -1e8 { (fps + n.shown as f32).max(0.0) } else { -1.0 };
    SHOWN.store(if shown > 0.0 { shown.to_bits() } else { 0 }, Ordering::Release);
    let facts = Facts {
        frames: TIMES.lock().unwrap_or_else(|e| e.into_inner()).iter().copied().collect(),
        fps,
        shown,
        gpu_ms: state.gpu_ns as f32 / 1e6 / state.frames.max(1) as f32,
        // The title holds itself to 30 where nothing else is asked.
        cap: crate::frame::cap_now().unwrap_or(30),
        cpu_all: n.cpu_all as f32,
        cpu_game: n.cpu_game as f32,
        cores: n.cores,
        gpu_cores: n.gpu_cores,
        chip: String::from_utf8_lossy(n.chip.split(|b| *b == 0).next().unwrap_or(&[])).into_owned(),
        heat: n.heat,
        draws: pair(n.scaler_in),
        shows: if n.scaler_out != 0 { pair(n.scaler_out) } else { pair(n.window) },
        upscaler: upscaler(fsr, pair(n.scaler_in), pair(n.scaler_out)),
        maker: crate::live::frame_maker(),
        target: live(crate::live::Live::FrameGenerationTarget),
        factor: live(crate::live::Live::FrameGenerationFactor),
        lighting: lighting(),
        errors: m.errors(),
        memory: n.memory,
        memory_used: n.memory_used,
        footprint: n.footprint,
        swap: n.swap,
        pressure: n.pressure,
        metal: pools.allocated,
        metal_limit: pools.limit,
        metal_line: pools.line,
        textures: pools.textures,
        targets: pools.targets,
        buffers: pools.buffers,
        rays: pools.rays,
        wrapped: pools.wrapped,
        pool: crate::pager::stream_pool(),
        read_per_s,
        upload_ms,
        making: crate::pipeline::making(),
        made: crate::pipeline::made_so_far(),
        skipped,
        skipped_lately: skipped - lately.front().copied().unwrap_or(skipped),
        seconds: crate::metal::since_start().as_secs(),
        frame,
    };
    state.seen = Some(Seen { at: now, read, upload_ns, skipped: lately, looks, pools });
    (state.frames, state.ns, state.gpu_ns) = (0, 0, 0);
    if !on() {
        return; // only the menu looks
    }
    sheet::show(Which::Stats, write(&facts, GROUND.load(Ordering::Acquire)), *stand());
}

#[cfg(windows)]
static FSR4_SEEN: AtomicU64 = AtomicU64::new(0);

/// The upscaler's name and how much of each side the title draws.
fn upscaler(fsr: bool, from: (u32, u32), to: (u32, u32)) -> String {
    if from.0 == 0 || to.0 == 0 {
        return "none".into();
    }
    let name = if fsr {
        match std::env::var("WINMAC_FSR4_MODE").as_deref() {
            Ok(m) if m.starts_with("full") => "FSR 4 full",
            _ => "FSR 4 Lite",
        }
    } else {
        "MetalFX"
    };
    format!("{name}, {:.0}%", f64::from(from.0) / f64::from(to.0) * 100.0)
}

#[cfg(windows)]
fn lighting() -> &'static str {
    static LIGHTING: std::sync::OnceLock<&str> = std::sync::OnceLock::new();
    LIGHTING.get_or_init(|| {
        let set = |name: &str| std::env::var(name).ok().filter(|v| !v.is_empty() && v != "0");
        match set("RAYS").as_deref() {
            Some("compute") => "compute rays",
            Some("hybrid") => "hybrid",
            Some(_) => "hardware rays",
            None if set("WINMAC_METAL_RT").is_some() => "hardware rays",
            None => "no rays",
        }
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn facts() -> Facts {
        Facts {
            frames: (0..500).map(|i| if i % 50 == 0 { 60.0 } else { 42.0 }).collect(),
            fps: 23.6,
            shown: 60.0,
            gpu_ms: 40.1,
            cap: 30,
            cpu_all: 46.0,
            cpu_game: 38.0,
            cores: 15,
            gpu_cores: 16,
            chip: "Apple M5 Pro".into(),
            draws: (1536, 960),
            shows: (2304, 1440),
            upscaler: "FSR 4 Lite, 67%".into(),
            maker: Some(FrameMaker::Redstone),
            target: 60,
            factor: 2,
            lighting: "hardware rays",
            memory: 24 << 30,
            memory_used: 21 << 30,
            footprint: 15 << 30,
            pressure: 1,
            metal: 15 << 30,
            metal_limit: 17 << 30,
            metal_line: 16 << 30,
            textures: 5 << 30,
            targets: 2 << 30,
            buffers: 1 << 30,
            rays: 1 << 30,
            wrapped: 9 << 30,
            pool: Some((1 << 30, 3 << 29)),
            made: 11_542,
            seconds: 2115,
            frame: 49_880,
            ..Facts::default()
        }
    }

    #[test]
    fn the_lows_are_the_slowest_frames() {
        let t = Times::of(&facts().frames);
        assert_eq!((t.least, t.most, t.p99), (42.0, 60.0, 60.0));
        assert!((t.low1 - 1000.0 / 60.0).abs() < 0.01);
        assert_eq!(t.low01, 0.0, "500 frames have no slowest thousandth");
        assert_eq!(Times::of(&[]), Times::default());
    }

    #[test]
    fn the_limit_is_the_gpu_the_processor_or_the_cap() {
        assert_eq!(Limit::of(42.4, 40.1, 30), Limit::Gpu);
        assert_eq!(Limit::of(42.4, 20.0, 30), Limit::Cpu);
        assert_eq!(Limit::of(33.4, 20.0, 30), Limit::Steady);
        assert_eq!(Limit::of(0.0, 0.0, 0), Limit::Steady);
    }

    #[test]
    fn the_panel_says_what_is_shown_and_what_is_drawn() {
        let s = write(&facts(), 94);
        let texts = s.texts();
        for text in ["60", "23.6", "42.4 ms", "GPU is the limit", "AMD Redstone, steady 60", "1536 × 960", "Apple M5 Pro, 16 cores", "11,542", "Playing for 35:15", "Frame 49,880"] {
            assert!(texts.contains(&text), "{text} in {texts:?}");
        }
        // The parts never say more than there is: 5 + 2 + 1 + 1 leave 6 of the game's 9.
        assert!(texts.contains(&"6.0") && !texts.contains(&"9.0"));
        // Without generated frames there is one rate.
        let plain = write(&Facts { shown: -1.0, maker: Some(FrameMaker::Nobody), ..facts() }, 50);
        assert!(plain.texts().contains(&"24") && !plain.texts().contains(&"really drawn"));
        // Nothing known yet is no reason to fall over.
        write(&Facts::default(), 0);
    }

    /// For tools/macos/tests/sheet.sh, which draws it: `WINMAC_SHEET_OUT=<folder>`.
    #[test]
    fn panel_to_draw() {
        let Some(folder) = std::env::var_os("WINMAC_SHEET_OUT").map(std::path::PathBuf::from) else { return };
        for ground in [94, 30] {
            std::fs::write(folder.join(format!("panel-{ground}.{W}x{H}.sheet")), write(&facts(), ground).bytes()).unwrap();
        }
    }

    #[test]
    fn a_rate_needs_enough_frames() {
        assert_eq!(rate_of([40.0f32; 10].into_iter(), 1000.0), None);
        assert_eq!(rate_of([40.0f32; 30].into_iter(), 1000.0), Some(25.0));
        // The newest count: 10 quick ones and then the slow ones of before.
        assert_eq!(rate_of([20.0f32; 50].into_iter().chain([100.0; 50]), 1000.0), Some(50.0));
    }

    #[test]
    fn numbers_read_well() {
        assert_eq!([grouped(0), grouped(999), grouped(1000), grouped(1_234_567)], ["0", "999", "1,000", "1,234,567"]);
        assert_eq!(upscaler(true, (1536, 960), (2304, 1440)), "FSR 4 Lite, 67%");
        assert_eq!(upscaler(false, (0, 0), (0, 0)), "none");
    }

    #[test]
    fn what_was_dragged_is_told_once_and_the_usual_comes_back() {
        assert_eq!(dragged(), None);
        let new = Stand { size: 85, across: Some(20), down: Some(70) };
        *DRAGGED.lock().unwrap() = Some(new);
        assert_eq!((dragged(), dragged()), (Some(new), None));
        set_size(Some(400));
        set_across(Some(500));
        set_down(Some(0));
        assert_eq!(*stand(), Stand { size: 150, across: Some(100), down: Some(0) });
        set_size(None);
        set_across(None);
        set_down(None);
        set_ground(None);
        assert_eq!(*stand(), Stand { size: SIZE_USUAL, across: None, down: None });
        assert_eq!(GROUND.load(Ordering::Acquire), GROUND_USUAL);
    }
}
