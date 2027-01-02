//! The settings menu over the game: toggled with F10, driven by a pad's
//! d-pad or left stick, A, B, Y and the shoulders, or by the keyboard's
//! arrows, Enter, Escape, Backspace, Tab and the page keys
//! (`crate::modules::gameinput` gives the buttons held at each of its
//! polls). Left and right change the selected value at once; the file is
//! written when the player has come to rest. While it is open, and on the
//! closing poll, the title gets neutral input. GameInput filters individual
//! held controls after that. Written as a `winmac_gpu::overlay::sheet`,
//! which the Metal bridge draws on the left of the picture, so that a
//! change is seen while it is made.
//!
//! mac: a pad's View and Menu buttons together toggle it too
//! (`crate::modules::gameinput`).

use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use super::options::{Page, Target, When};
use winmac_gpu::overlay::sheet::{self, AMBER, DIM, LINE_INK, MINT, OFF, ON, ON_MINT, PICKED, Sheet, TEXT_INK, WELL, WHITE, Weight, Which};

use super::{Opt, Pick, State, save_choice, state};

/// The menu's actions, as bits of what is held.
pub const UP: u32 = 1;
pub const DOWN: u32 = 2;
pub const LEFT: u32 = 4;
pub const RIGHT: u32 = 8;
pub const CONFIRM: u32 = 0x10;
pub const BACK: u32 = 0x20;
pub const PREV_PAGE: u32 = 0x40;
pub const NEXT_PAGE: u32 = 0x80;
pub const TOGGLE: u32 = 0x100;
/// The selected option back to its default.
pub const RESET: u32 = 0x200;

const DIRECTIONS: u32 = UP | DOWN | LEFT | RIGHT;
/// A direction held repeats after this, then this often.
const REPEAT_AFTER: Duration = Duration::from_millis(350);
const REPEAT_EVERY: Duration = Duration::from_millis(90);
/// A changed value is written to the file once nothing was changed for this long.
const SAVE_AFTER: Duration = Duration::from_millis(600);
/// The rate at the top is looked at again this often.
const LOOK_EVERY: Duration = Duration::from_millis(500);
/// A change is judged by the frames of this long, once they all came after it.
const JUDGED_BY: Duration = Duration::from_secs(3);
const SETTLES: Duration = Duration::from_secs(1);

/// Rows shown at once; the list scrolls past them.
const VISIBLE: usize = 8;

/// The last thing pressed was on a pad: the hints name its buttons.
static PAD_USED: AtomicBool = AtomicBool::new(false);

/// Whether the menu's last action came from a pad or from the keyboard.
pub fn pad_used(pad: bool) {
    PAD_USED.store(pad, Ordering::Relaxed);
}

/// The menu's pages. The settings file has sections of its own ([`Page`]), which stay as they were.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Tab {
    Speed,
    Picture,
    Hdr,
    Controls,
    Keys,
    Gamepad,
    Stats,
}

const TABS: [Tab; 7] = [Tab::Speed, Tab::Picture, Tab::Hdr, Tab::Controls, Tab::Keys, Tab::Gamepad, Tab::Stats];

/// The options of the two pages made from the file's picture section, in their order there; the rest is on Picture.
const SPEED: [&str; 8] = [
    "frame_generation", "frame_generation_target", "frame_generation_factor", "frame_rate", "upscaler", "detail_distance", "anti_lag",
    "frame_generation_cleanup",
];
const STATS: [&str; 6] = ["frame_counter", "full_panel", "panel_background", "panel_size", "panel_across", "panel_down"];

impl Tab {
    fn name(self) -> &'static str {
        match self {
            Tab::Speed => "Speed",
            Tab::Picture => "Picture",
            Tab::Hdr => "HDR",
            Tab::Controls => "Controls",
            Tab::Keys => "Keys",
            Tab::Gamepad => "DualSense",
            Tab::Stats => "Stats",
        }
    }

    fn of(def: &super::options::Setting) -> Tab {
        match def.page {
            Page::Picture if SPEED.contains(&def.key) => Tab::Speed,
            Page::Picture if STATS.contains(&def.key) => Tab::Stats,
            Page::Picture => Tab::Picture,
            Page::Hdr => Tab::Hdr,
            Page::Controls => Tab::Controls,
            Page::DualSense => Tab::Gamepad,
        }
    }
}

/// What a change did to the title's own frame rate.
#[derive(Debug, Clone, Copy, PartialEq)]
enum Judged {
    Nothing,
    Measuring { before: f32, since: Instant },
    Done { before: f32, after: f32 },
}

pub(super) struct Menu {
    open: bool,
    /// The page shown, by its place in [`TABS`].
    page: usize,
    dualsense: bool,
    usb: winmac_gpu::dualsense::UsbStatus,
    speaker: u32,
    /// What was shown of who makes the pictures in between.
    maker: Option<winmac_gpu::live::FrameMaker>,
    /// Per page: the row the cursor is on and the first one shown.
    cursor: [usize; TABS.len()],
    top: [usize; TABS.len()],
    /// What was held at the last poll.
    held: u32,
    /// The direction repeating and when it repeats next.
    repeat: Option<(u32, Instant)>,
    /// A line for the next sheet (a refused change).
    note: Option<String>,
    /// The Keys page's bindings, read when the menu opens; empty outside the PC layout (the page is a list then).
    binds: Vec<crate::modules::gameinput::KeyBinding>,
    /// Waiting for the key or mouse button to bind to the selected action.
    capture: bool,
    /// The keys and mouse buttons down at the last poll, and those pressed since the one before.
    raw: Vec<u8>,
    fresh: Vec<u8>,
    /// Options changed and not in the file yet, and when the last one was.
    unsaved: Vec<usize>,
    changed: Option<Instant>,
    judged: Judged,
    drawn_at: Option<Instant>,
}

impl Default for Menu {
    fn default() -> Self {
        Menu {
            open: false,
            page: 0,
            dualsense: false,
            usb: Default::default(),
            speaker: 0,
            maker: None,
            cursor: [0; TABS.len()],
            top: [0; TABS.len()],
            held: 0,
            repeat: None,
            note: None,
            binds: Vec::new(),
            capture: false,
            raw: Vec::new(),
            fresh: Vec::new(),
            unsaved: Vec::new(),
            changed: None,
            judged: Judged::Nothing,
            drawn_at: None,
        }
    }
}

impl Menu {
    fn tab(&self) -> Tab {
        TABS[self.page]
    }

    /// The pages there are, by their places in [`TABS`]: DualSense only with one.
    fn pages(&self) -> Vec<usize> {
        (0..TABS.len()).filter(|&i| self.dualsense || TABS[i] != Tab::Gamepad).collect()
    }

    fn turn(&mut self, forward: bool) {
        let pages = self.pages();
        let at = pages.iter().position(|&p| p == self.page).unwrap_or(0);
        self.page = pages[if forward { at + 1 } else { at + pages.len() - 1 } % pages.len()];
        self.repeat = None;
    }

    fn route(&mut self, dualsense: bool) {
        self.dualsense = dualsense;
        if !dualsense && self.tab() == Tab::Gamepad {
            self.page = 0;
            self.repeat = None;
            self.note = None;
        }
    }
}

/// The line every page shows at its foot: the title's own menus would undo or fight what WinMac sets.
const DONT_TOUCH: &str = "Leave the graphics and control settings in the game's own menus alone: they work against these.";

/// The keys page: each key (the keyboard and mouse keymap's defaults, `controls.ini` changes them) and what it does.
const KEY_LINES: &[(&str, &str)] = &[
    ("W A S D", "move; in a car W / S gas and brake, A / D steer"),
    ("Mouse", "look and aim; in a car the camera"),
    ("Left mouse", "shoot; with fists: punch, smash a window (as B)"),
    ("Right mouse", "aim"),
    ("Space", "jump; in a car the handbrake"),
    ("B", "melee, climb, smash a window"),
    ("Shift", "sprint"),
    ("Ctrl", "crouch / reload on foot"),
    ("F", "get in or out of a vehicle"),
    ("E", "interact (the d-pad's right)"),
    ("Q / Mouse 5", "take cover"),
    ("Tab / 1-9", "weapon wheel"),
    ("Scroll wheel", "next or last weapon"),
    ("C / Middle mouse", "look behind"),
    ("X / Caps Lock", "both sticks in (the prompts' Shift + C)"),
    ("V, held", "hotwire; + mouse: turn right stick (break-in)"),
    ("M", "the map"),
    ("Up arrow", "the phone"),
    ("Arrows", "the d-pad's other ways"),
    ("G", "walk"),
    ("N in a car", "horn"),
    ("O, held", "half pressure on the triggers (safe dials, minigames)"),
    ("H", "headlights"),
    ("Z / Q in a car", "radio wheel"),
    ("Arrows in a car", "navigate the phone while WASD drives"),
    ("Alt, held", "the mouse moves the right stick"),
    ("Esc", "pause; back in menus and on the map"),
    ("Backspace", "pad B in play, on the phone, in menus and on the map"),
    ("Enter", "confirm"),
    ("Map: left drag", "move the map; a click picks"),
    ("Map: right click", "set the waypoint"),
    ("Map: scroll", "zoom in and out"),
    ("F10", "this menu"),
];
const XBOX_KEYS: &[(&str, &str)] = &[
    ("W A S D", "left stick, hold Left Alt to walk"),
    ("Mouse / I J K L", "right stick"),
    ("Left / right click", "RT / LT"),
    ("Shift / Enter", "A"),
    ("R / Backspace", "B"),
    ("Space / F", "X / Y"),
    ("Tab / Q or E", "LB / RB"),
    ("Scroll up / down", "LB / RB"),
    ("Left Ctrl / C", "left stick click"),
    ("Z / Middle mouse", "right stick click"),
    ("Arrows", "D-pad"),
    ("V / Esc or P", "View / Menu"),
    ("F8 / Option+Esc", "release mouse"),
    ("F10", "this menu"),
];

/// The Keys page's name for an action (the title's Default scheme, as the launcher's editor).
fn action_label(action: &str) -> String {
    let known = match action {
        "sprint" => "Jump (A)",
        "jump" => "Melee / climb (X)",
        "crouch" => "Sprint (L3)",
        "reload" => "Crouch / reload (B)",
        "confirm" => "Confirm (A)",
        "cancel" => "Back / cancel (B)",
        "enter_vehicle" => "Enter / exit vehicle (Y)",
        "interact" => "Interact (d-pad right)",
        "focus" => "Both sticks in",
        "spin" => "Hotwire (held)",
        "shoot_key" => "Shoot",
        "aim_key" => "Aim",
        "right_stick_mouse" => "Mouse as right stick",
        "soft_trigger" => "Half trigger pressure",
        "look_behind" => "Look behind (R3)",
        "cover" => "Cover (RB)",
        "weapon_wheel" => "Weapon wheel (LB)",
        "view" => "Map / view",
        "menu" => "Pause / back",
        _ => {
            let words = action.replace('_', " ");
            let mut chars = words.chars();
            return chars.next().map_or_else(String::new, |c| c.to_uppercase().chain(chars).collect());
        }
    };
    known.to_owned()
}

/// The keys of a binding as the page shows them.
fn keys_text(keys: &str) -> String {
    if keys.eq_ignore_ascii_case("none") { "unbound".into() } else { keys.to_owned() }
}

/// The keys and mouse buttons down at this poll (`crate::modules::gameinput`, before [`input`]), for the key editor.
pub fn raw_keys(down: &[u8]) {
    let mut guard = state();
    let Some(s) = guard.as_mut() else { return };
    let fresh: Vec<u8> = down.iter().copied().filter(|vk| !s.menu.raw.contains(vk)).collect();
    s.menu.fresh = fresh;
    s.menu.raw.clear();
    s.menu.raw.extend_from_slice(down);
}

/// Binds the Keys page's selected action to `keys` (`None`: its default), with a line saying so.
fn bind_selected(s: &mut State, keys: Option<&str>) {
    let at = s.menu.cursor[Tab::Keys as usize].min(s.menu.binds.len().saturating_sub(1));
    let Some(bind) = s.menu.binds.get(at).cloned() else { return };
    let label = action_label(bind.action);
    s.menu.note = Some(match crate::modules::gameinput::set_key_binding(bind.action, keys) {
        Ok(()) => {
            let now = keys.unwrap_or(bind.default);
            format!("{label}: {}. In use when you close this menu.", keys_text(&now.to_ascii_uppercase()))
        }
        Err(e) => format!("{label} not changed: controls.ini not written ({e})."),
    });
    s.menu.binds = crate::modules::gameinput::key_bindings().unwrap_or_default();
}

/// `text` with a capital first.
fn capital(text: &str) -> String {
    let mut chars = text.chars();
    chars.next().map_or_else(String::new, |c| c.to_uppercase().chain(chars).collect())
}

/// The Keys page edits bindings (the PC layout) rather than listing keys.
fn keys_editable(s: &State) -> bool {
    !s.menu.binds.is_empty()
}

fn key_lines() -> &'static [(&'static str, &'static str)] {
    if crate::modules::gameinput::xbox_layout() { XBOX_KEYS } else { KEY_LINES }
}

/// The options of a page, by index into the state's.
fn on_page(s: &State, tab: Tab) -> Vec<usize> {
    use winmac_gpu::dualsense::{Control, Observer};
    let mut list: Vec<usize> = (0..s.opts.len())
        .filter(|&i| Tab::of(s.opts[i].def) == tab)
        .filter(|&i| {
            match s.opts[i].def.target {
                Target::DualSense(Control::Limiter) => Observer::Limiter.ready(),
                // Without HDR10 output they would change nothing.
                Target::Hdr(tune) => {
                    tune == winmac_gpu::hdr::Tune::Output || winmac_gpu::hdr::standing() == winmac_gpu::hdr::Standing::Hdr
                }
                Target::TestSpeaker | Target::DualSense(Control::Speaker | Control::Scanner | Control::SpeakerLevel) => Observer::Speaker.ready(),
                _ => true,
            }
        })
        .collect();
    if tab == Tab::Speed {
        list.sort_by_key(|&i| SPEED.iter().position(|k| *k == s.opts[i].def.key));
    }
    list
}

/// Consume the opening, open and closing polls. Do not wait on analog drift.
pub fn input(held: u32) -> bool {
    let mut guard = state();
    let Some(s) = guard.as_mut() else {
        return false;
    };
    // mac: no backend draws the menu in this run (`super::load`).
    if !s.drawn {
        return false;
    }
    dragged(s);
    poll(s, held, winmac_gpu::dualsense::available())
}

/// A size and a place the player gave the statistics with the mouse go where the menu's own choices would.
fn dragged(s: &mut State) {
    let Some(new) = winmac_gpu::stats::dragged() else { return };
    take_over(s, new);
    save(s);
    if s.menu.open {
        show(s);
    }
}

fn take_over(s: &mut State, new: sheet::Stand) {
    for (target, percent) in [(Target::PanelSize, Some(new.size)), (Target::PanelAcross, new.across), (Target::PanelDown, new.down)] {
        let Some(o) = s.opts.iter().position(|o| o.def.target == target) else { continue };
        let to = percent.and_then(|p| s.opts[o].def.choices.iter().position(|c| c.value == f64::from(p)));
        // A size that was not touched stays at its default.
        if standing(&s.opts[o]) != to {
            give(s, o, to);
        }
    }
}

/// Option `o` becomes `to` for the layer, and is to be written by the next [`save`].
fn give(s: &mut State, o: usize, to: Pick) {
    s.opts[o].wanted = to;
    super::ours(s.opts[o].def.target, s.opts[o].written());
    if !s.menu.unsaved.contains(&o) {
        s.menu.unsaved.push(o);
    }
}

fn poll(s: &mut State, held: u32, dualsense: bool) -> bool {
    let pressed = held & !s.menu.held;
    s.menu.held = held;
    if s.menu.dualsense != dualsense {
        s.menu.route(dualsense);
        if s.menu.open {
            // A button from the replacement pad must not change a value.
            show(s);
            return true;
        }
    }
    let fresh = std::mem::take(&mut s.menu.fresh);
    if pressed & TOGGLE != 0 {
        if s.menu.open {
            close(s);
        } else {
            s.menu.open = true;
            winmac_gpu::live::watch(true);
            winmac_gpu::stats::watch(true);
            s.menu.binds = crate::modules::gameinput::key_bindings().unwrap_or_default();
            show(s);
        }
        return true;
    }
    if !s.menu.open {
        return false;
    }
    let now = Instant::now();
    if s.menu.changed.is_some_and(|at| now.duration_since(at) >= SAVE_AFTER) {
        save(s);
        show(s);
    }
    if s.menu.capture {
        // The first key or button pressed after Enter binds; Esc (or a pad's B) cancels. F10 is the menu's.
        if let Some(name) = fresh
            .iter()
            .filter(|vk| !matches!(vk, 0x1B | 0x79))
            .find_map(|&vk| crate::modules::gameinput::key_name(vk))
        {
            s.menu.capture = false;
            bind_selected(s, Some(name));
            show(s);
        } else if pressed & BACK != 0 {
            s.menu.capture = false;
            s.menu.note = None;
            show(s);
        }
        s.menu.repeat = None;
        return true;
    }
    // Delete unbinds the selected action.
    if s.menu.tab() == Tab::Keys && keys_editable(s) && fresh.contains(&0x2E) {
        bind_selected(s, Some("NONE"));
        show(s);
        return true;
    }
    let mut act = pressed;
    match s.menu.repeat {
        _ if pressed & DIRECTIONS != 0 => {
            let d = pressed & DIRECTIONS;
            s.menu.repeat = Some((d & d.wrapping_neg(), now + REPEAT_AFTER));
        }
        Some((d, _)) if held & d == 0 => s.menu.repeat = None,
        Some((d, at)) if now >= at => {
            act |= d;
            s.menu.repeat = Some((d, now + REPEAT_EVERY));
        }
        _ => {}
    }
    if act != 0 {
        act_on(s, act);
    }
    // The rate at the top goes on, and what stands below changes by itself too: a controller's sound is found after a
    // choice, and Redstone gets ready or is too slow for a while.
    if s.menu.open {
        let usb = winmac_gpu::dualsense::usb_status();
        let speaker = winmac_gpu::dualsense::speaker_status();
        let maker = winmac_gpu::live::frame_maker();
        let other = maker != s.menu.maker || (s.menu.tab() == Tab::Gamepad && (usb != s.menu.usb || speaker != s.menu.speaker));
        if act != 0 || other || s.menu.drawn_at.is_none_or(|at| now.duration_since(at) >= LOOK_EVERY) {
            if speaker != s.menu.speaker {
                s.menu.note = None;
            }
            (s.menu.maker, s.menu.speaker, s.menu.usb) = (maker, speaker, usb);
            judge(&mut s.menu, now, winmac_gpu::stats::rate(JUDGED_BY));
            show(s);
        }
    }
    true
}

/// Takes the rate after a change once every frame it is made of came after the change had settled.
fn judge(menu: &mut Menu, now: Instant, rate: Option<f32>) {
    if let Judged::Measuring { before, since } = menu.judged
        && now.duration_since(since) >= SETTLES + JUDGED_BY
        && let Some(after) = rate
    {
        menu.judged = Judged::Done { before, after };
    }
}

fn close(s: &mut State) {
    save(s);
    s.menu.open = false;
    s.menu.capture = false;
    s.menu.repeat = None;
    s.menu.note = None;
    s.menu.judged = Judged::Nothing;
    winmac_gpu::live::watch(false);
    winmac_gpu::stats::watch(false);
    sheet::hide(Which::Menu);
}

// Keep the saved strength intact if driving support was disabled or could
// not start for this build. Only an installed observer can apply live edits.
fn inactive(target: Target) -> bool {
    use winmac_gpu::dualsense::{Control, Observer};
    target == Target::DualSense(Control::Resistance) && !Observer::Vehicle.ready()
}

/// Rows the page has.
fn rows(s: &State) -> usize {
    match s.menu.tab() {
        Tab::Keys if keys_editable(s) => s.menu.binds.len(),
        Tab::Keys => key_lines().len(),
        tab => on_page(s, tab).len(),
    }
}

fn act_on(s: &mut State, act: u32) {
    let page = s.menu.page;
    s.menu.note = None;
    if act & BACK != 0 {
        close(s);
        return;
    }
    if act & (PREV_PAGE | NEXT_PAGE) != 0 {
        s.menu.turn(act & NEXT_PAGE != 0);
        return;
    }
    let n = rows(s).max(1);
    let at = s.menu.cursor[page].min(n - 1);
    if act & (UP | DOWN) != 0 {
        s.menu.cursor[page] = if act & UP != 0 { at + n - 1 } else { at + 1 } % n;
    } else if s.menu.tab() == Tab::Keys {
        if keys_editable(s) {
            if act & CONFIRM != 0 {
                s.menu.capture = true;
            } else if act & RESET != 0 {
                bind_selected(s, None);
            }
        }
    } else if let Some(&o) = on_page(s, s.menu.tab()).get(at) {
        if s.opts[o].def.target == Target::TestSpeaker {
            if act & CONFIRM != 0 {
                if winmac_gpu::dualsense::test_speaker() {
                    s.menu.note = Some("Test started. Listen for two rising notes on the controller.".into());
                } else if winmac_gpu::dualsense::speaker_status() == 4 {
                    s.menu.note = Some("Speaker busy. Wait a moment and try again.".into());
                }
            }
        } else if !inactive(s.opts[o].def.target) {
            let to = if act & RESET != 0 { None } else { Some(next(&s.opts[o], act)) };
            set(s, o, to);
            // The usual place is one: its default takes both ways back.
            if act & RESET != 0 && is_place(s.opts[o].def.target) {
                for other in (0..s.opts.len()).filter(|&i| is_place(s.opts[i].def.target)).collect::<Vec<_>>() {
                    set(s, other, None);
                }
            }
        }
    }
    // The cursor's row stays in view.
    let at = s.menu.cursor[page];
    let top = &mut s.menu.top[page];
    *top = (*top).clamp((at + 1).saturating_sub(VISIBLE), at);
}

fn is_place(target: Target) -> bool {
    matches!(target, Target::PanelAcross | Target::PanelDown)
}

/// About where the panel's usual place is, in the percent of its two options: at the right, a little down.
fn usual_place(target: Target) -> usize {
    if target == Target::PanelAcross { 100 } else { 15 }
}

/// Where a press takes an option: left and right one choice on, to the ends; Enter to the next, around.
fn next(opt: &Opt, act: u32) -> usize {
    let n = opt.def.choices.len();
    if is_place(opt.def.target) {
        // In steps of 5, from wherever the mouse or the usual place has it.
        let at = standing(opt).unwrap_or(usual_place(opt.def.target));
        return if act & LEFT != 0 { at.saturating_sub(1) / 5 * 5 } else { (at / 5 * 5 + 5).min(n - 1) };
    }
    let Some(at) = standing(opt) else {
        // The title's own value is none of the choices.
        return if act & LEFT != 0 { 0 } else { (n - 1) / 2 };
    };
    if act & CONFIRM != 0 || n == 2 {
        (at + 1) % n
    } else if act & LEFT != 0 {
        at.saturating_sub(1)
    } else {
        (at + 1).min(n - 1)
    }
}

/// The choice an option stands at: the player's, or the one that its default comes to, where that is one.
fn standing(opt: &Opt) -> Pick {
    if opt.wanted.is_some() {
        return opt.wanted;
    }
    let choices = opt.def.choices;
    let value = |v: f64| choices.iter().position(|c| (c.value - v).abs() < 1e-4);
    if let Target::DualSense(control) = opt.def.target {
        return value(f64::from(control.launch_value()));
    }
    if let Some(text) = super::launcher_value(opt.def) {
        return choices.iter().position(|c| c.text == text);
    }
    match opt.def.target {
        Target::Upscaler | Target::StickCurve(_) | Target::FirstPerson | Target::FullPanel | Target::Hdr(winmac_gpu::hdr::Tune::Output) => value(0.0),
        Target::StickSensitivity(_) | Target::ScreenEffect(_) | Target::FrameCounter => value(1.0),
        Target::FrameRate => value(30.0),
        Target::PanelGround => value(f64::from(winmac_gpu::stats::GROUND_USUAL)),
        Target::PanelSize => value(f64::from(winmac_gpu::stats::SIZE_USUAL)),
        _ => None,
    }
}

/// Option `o` becomes `to` at once; the file follows when the player has come to rest ([`save`]).
fn set(s: &mut State, o: usize, to: Pick) {
    if s.opts[o].wanted == to {
        return;
    }
    let now = Instant::now();
    if !matches!(s.menu.judged, Judged::Measuring { .. })
        && let Some(before) = winmac_gpu::stats::rate(JUDGED_BY)
    {
        s.menu.judged = Judged::Measuring { before, since: now };
    } else if let Judged::Measuring { since, .. } = &mut s.menu.judged {
        *since = now;
    }
    give(s, o, to);
    s.menu.changed = Some(now);
}

/// Writes what was changed to the file.
fn save(s: &mut State) {
    s.menu.changed = None;
    for o in std::mem::take(&mut s.menu.unsaved) {
        let def = s.opts[o].def;
        let text = s.opts[o].wanted.map_or("default", |i| def.choices[i].text);
        let saved = match save_choice(&s.path, &mut s.file, def, text) {
            Ok(()) => format!("written to {}", s.path.display()),
            Err(e) => {
                s.menu.note = Some(format!("Used now, but not saved: {e}."));
                format!("not written to {} ({e})", s.path.display())
            }
        };
        println!("settings       menu: {} {}, at once; {saved}", def.key, s.opts[o].text(s.opts[o].wanted));
    }
}

/// The file's value of option `o` becomes `to`: given to the layer and
/// written to the file at once.
pub(super) fn change(s: &mut State, o: usize, to: Pick) {
    if s.opts[o].wanted == to {
        return;
    }
    give(s, o, to);
    save(s);
}

/// When a change of `def` takes effect in this run: HDR can only be turned off and on again at once where the title began with it.
fn when_of(def: &super::options::Setting) -> When {
    let started = winmac_gpu::hdr::standing() == winmac_gpu::hdr::Standing::Hdr;
    if def.target == Target::Hdr(winmac_gpu::hdr::Tune::Output) && !started { When::NextLaunch } else { def.when }
}

/// What an option does, in the menu's two lines, where the file's own text is longer.
fn about(def: &super::options::Setting) -> &'static str {
    match def.key {
        "frame_generation" => "Shows made pictures between the real ones. AMD Redstone needs its files: see Setup in WinMac.",
        "frame_generation_target" => "Shows this many pictures a second, evenly, while the real rate goes up and down. Measured on M5 only.",
        "frame_generation_factor" => "Pictures shown for each real one, while the steady frame rate is off. Measured on M5 only.",
        "frame_generation_cleanup" => "Less flicker around moving things in the made pictures.",
        "frame_rate" => "The most real frames a second. The world keeps its speed. Set it as high as your Mac holds steadily.",
        "upscaler" => "Fills the picture up to its full size. Temporal is the sharpest, and frame generation needs it.",
        "detail_distance" => "How far away things keep their detail, against the game's own 1. Lower also saves memory.",
        "first_person_fov" => "How wide the first-person view is, in degrees. Wider shows more at the sides.",
        "anti_lag" => "What you press is on the screen sooner.",
        "present_filter" => "How the picture is fitted to the window. MetalFX works where the window is the larger one.",
        "frame_counter" => "The counter in the corner: frame rate, frame time, processor, memory, and shaders while they are made.",
        _ => def.about,
    }
}

/// What a change does to the speed and to the picture, for the options where that is the question.
fn effect(key: &str) -> Option<(&'static str, &'static str)> {
    Some(match key {
        "frame_generation" | "frame_generation_target" => ("a little lower", "much smoother"),
        "frame_generation_factor" => ("lower with more", "smoother with more"),
        "frame_generation_cleanup" => ("a little lower", "calmer"),
        "frame_rate" => ("sets the ceiling", "the same"),
        "upscaler" => ("temporal costs the most", "temporal is the best"),
        "detail_distance" => ("faster when lower", "far things come later"),
        "anti_lag" => ("a little lower", "the same"),
        "present_filter" => ("MetalFX costs a bit", "MetalFX is the sharpest"),
        "depth_of_field" => ("a little higher when off", "sharper when off"),
        "full_panel" => ("about the same", "covers part of it"),
        _ => return None,
    })
}

const W: f32 = 580.0;
/// The head with the rate, the row of pages, a row, what the selected row does, the hints with the line below.
const HEAD: f32 = 66.0;
const TAB_ROW: f32 = 42.0;
const ROW: f32 = 44.0;
const ABOUT: f32 = 100.0;
const FOOT: f32 = 62.0;
/// The rows' inner sides.
const LEFT_EDGE: f32 = 24.0;
const RIGHT_EDGE: f32 = 556.0;

/// How a value is shown.
enum Control {
    Switch(bool),
    /// Every choice beside the others, the one it stands at marked.
    Choices(Vec<&'static str>, Pick),
    /// A bar filled up to the choice it stands at (0 to 1), and its text.
    Bar(f32, String),
    Word(String),
}

fn control(opt: &Opt) -> Control {
    let choices = opt.def.choices;
    let at = standing(opt);
    // The file has the filter's name in small letters.
    let texts: Vec<&str> = choices.iter().map(|c| if c.text == "metalfx" { "MetalFX" } else { c.text }).collect();
    if opt.def.target == Target::TestSpeaker {
        return Control::Word("Play chime".into());
    }
    if inactive(opt.def.target) {
        return Control::Word("off in the launcher".into());
    }
    if texts == ["off", "on"] {
        return match at {
            Some(i) => Control::Switch(i == 1),
            None => Control::Choices(texts, None),
        };
    }
    if choices.len() <= 4 && segments(&texts).iter().sum::<f32>() < 300.0 {
        return Control::Choices(texts, at);
    }
    match at {
        Some(i) => Control::Bar(i as f32 / (choices.len() - 1) as f32, choices[i].text.to_owned()),
        None if is_place(opt.def.target) => Control::Bar(usual_place(opt.def.target) as f32 / 100.0, "usual".into()),
        None => Control::Bar(0.0, "game's own".into()),
    }
}

/// How wide each choice's field is.
fn segments(texts: &[&str]) -> Vec<f32> {
    texts.iter().map(|t| sheet::width(t, 13.0) + 22.0).collect()
}

/// Draws a row's value against the right edge, `y` its middle; where it begins.
fn value(s: &mut Sheet, y: f32, control: &Control) -> f32 {
    match control {
        Control::Switch(on) => {
            let x = RIGHT_EDGE - 46.0;
            s.fill([x, y - 14.0, 46.0, 28.0], 14.0, if *on { ON } else { OFF });
            s.fill([if *on { x + 21.0 } else { x + 3.0 }, y - 11.0, 22.0, 22.0], 11.0, WHITE);
            s.right(x - 8.0, y, 30.0, 13.0, Weight::Plain, DIM, if *on { "on" } else { "off" });
            x - 34.0
        }
        Control::Choices(texts, at) => {
            let widths = segments(texts);
            let mut x = RIGHT_EDGE - widths.iter().sum::<f32>() - 6.0;
            let left = x;
            s.fill([x, y - 17.0, RIGHT_EDGE - x, 34.0], 8.0, WELL);
            x += 3.0;
            for (i, (text, w)) in texts.iter().zip(widths).enumerate() {
                let on = *at == Some(i);
                if on {
                    s.fill([x, y - 14.0, w, 28.0], 6.0, MINT);
                }
                s.centre(x, y, w, 13.0, Weight::Bold, if on { ON_MINT } else { TEXT_INK }, text);
                x += w;
            }
            left
        }
        Control::Bar(part, text) => {
            let (w, x) = (88.0, RIGHT_EDGE - 88.0);
            s.fill([x, y - 14.0, w, 28.0], 7.0, WELL);
            s.centre(x, y, w, 13.0, Weight::Bold, TEXT_INK, text);
            let (bar, length) = (x - 160.0, 148.0);
            s.fill([bar, y - 3.0, length, 6.0], 3.0, LINE_INK);
            s.fill([bar, y - 3.0, (length * part).max(6.0), 6.0], 3.0, MINT);
            s.fill([bar + (length - 12.0) * part, y - 6.0, 12.0, 12.0], 6.0, WHITE);
            bar
        }
        Control::Word(text) => {
            let w = sheet::width(text, 13.0) + 24.0;
            s.fill([RIGHT_EDGE - w, y - 14.0, w, 28.0], 7.0, WELL);
            s.centre(RIGHT_EDGE - w, y, w, 13.0, Weight::Bold, TEXT_INK, text);
            RIGHT_EDGE - w
        }
    }
}

/// The rate at the top: what is seen, what is drawn, the last frames, and what the last change did.
fn head(s: &mut Sheet, menu: &Menu) {
    let now = winmac_gpu::stats::glance();
    let big = now.shown.or(now.fps).map_or("–".into(), |v| format!("{v:.0}"));
    s.text(20.0, 35.0, 0.0, 38.0, Weight::Heavy, TEXT_INK, &big);
    let x = 20.0 + sheet::width(&big, 38.0) + 9.0;
    s.text(x, 28.0, 0.0, 12.0, Weight::Plain, DIM, if now.shown.is_some() { "shown a second" } else { "frames a second" });
    if let (Some(_), Some(fps)) = (now.shown, now.fps) {
        let real = format!("{fps:.1}");
        s.text(x, 44.0, 0.0, 12.0, Weight::Bold, TEXT_INK, &real);
        s.text(x + sheet::width(&real, 12.0) + 4.0, 44.0, 0.0, 12.0, Weight::Plain, DIM, "really drawn");
    }
    let most = now.frames.iter().copied().fold(50.0f32, f32::max);
    s.graph([222.0, 16.0, 170.0, 36.0], MINT, now.frames.iter().map(|ms| ms / most));
    let (label, text) = match menu.judged {
        Judged::Nothing => ("for a real frame", now.fps.filter(|f| *f > 0.0).map_or(String::new(), |f| format!("{:.1} ms", 1000.0 / f))),
        Judged::Measuring { .. } => ("real fps, last change", "measuring…".into()),
        Judged::Done { before, after } => ("real fps, last change", format!("{before:.1} → {after:.1}")),
    };
    s.right(W - 20.0, 26.0, 150.0, 12.0, Weight::Plain, DIM, label);
    s.right(W - 20.0, 44.0, 150.0, 16.0, Weight::Heavy, TEXT_INK, &text);
}

/// The keys or buttons at the foot: a cap with its name, and what it does.
fn hints(s: &mut Sheet, y: f32, list: &[(&str, &str)], pad: bool) {
    let widths: Vec<(f32, f32)> = list.iter().map(|(k, t)| ((sheet::width(k, 12.0) + 14.0).max(24.0), sheet::width(t, 12.0))).collect();
    let all: f32 = widths.iter().map(|(a, b)| a + 6.0 + b).sum();
    let gap = ((W - 40.0 - all) / (list.len().max(2) - 1) as f32).clamp(8.0, 40.0);
    let mut x = 20.0;
    for ((key, text), (cap, word)) in list.iter().zip(widths) {
        s.stroke([x, y - 12.0, cap, 24.0], if pad { 12.0 } else { 5.0 }, 1.0, [118, 128, 143, 255]);
        s.centre(x, y, cap, 12.0, Weight::Bold, TEXT_INK, key);
        s.text(x + cap + 6.0, y, 0.0, 12.0, Weight::Plain, DIM, text);
        x += cap + 6.0 + word + gap;
    }
}

/// The sheet for the menu as it stands, shown from the next present.
fn show(s: &mut State) {
    s.menu.drawn_at = Some(Instant::now());
    sheet::show(Which::Menu, write(s), sheet::Stand::default());
}

fn write(s: &State) -> Sheet {
    let tab = s.menu.tab();
    let page = s.menu.page;
    let n = rows(s);
    let shown = n.clamp(5, VISIBLE);
    let list_h = shown as f32 * ROW + 16.0;
    let mut out = Sheet::new(W, HEAD + TAB_ROW + list_h + ABOUT + FOOT, sheet::ground(94));
    head(&mut out, &s.menu);

    // The pages.
    let pages = s.menu.pages();
    let widths: Vec<f32> = pages.iter().map(|&p| sheet::width(TABS[p].name(), 14.0)).collect();
    let pad = (W - 24.0 - widths.iter().sum::<f32>()) / pages.len() as f32;
    let mut x = 12.0;
    out.fill([0.0, HEAD + TAB_ROW - 1.0, W, 1.0], 0.0, LINE_INK);
    for (&p, w) in pages.iter().zip(widths) {
        let w = w + pad;
        out.centre(x, HEAD + 20.0, w, 14.0, Weight::Bold, if p == page { TEXT_INK } else { DIM }, TABS[p].name());
        if p == page {
            out.fill([x + 4.0, HEAD + TAB_ROW - 3.0, w - 8.0, 3.0], 1.5, MINT);
        }
        x += w;
    }

    let list = on_page(s, tab);
    let at = s.menu.cursor[page].min(n.saturating_sub(1));
    let top = s.menu.top[page].min(n.saturating_sub(shown));
    let first = HEAD + TAB_ROW + 8.0;
    for slot in 0..shown.min(n) {
        let i = top + slot;
        let y = first + slot as f32 * ROW + ROW / 2.0;
        let selected = i == at;
        if selected {
            out.fill([10.0, y - 22.0, W - 20.0, 44.0], 10.0, PICKED);
            out.stroke([11.0, y - 21.0, W - 22.0, 42.0], 9.0, 2.0, MINT);
        }
        let weight = if selected { Weight::Heavy } else { Weight::Bold };
        if tab == Tab::Keys {
            let (name, keys, own) = match s.menu.binds.get(i) {
                Some(b) if selected && s.menu.capture => (action_label(b.action), "press a key".to_owned(), b.own),
                Some(b) => (action_label(b.action), keys_text(&b.keys), b.own),
                None => key_lines().get(i).map_or_else(Default::default, |(key, what)| (capital(what), (*key).to_owned(), false)),
            };
            let left = value(&mut out, y, &Control::Word(keys));
            out.text(LEFT_EDGE, y, left - LEFT_EDGE - 12.0, 15.0, weight, TEXT_INK, &name);
            if own {
                out.fill([15.0, y - 2.5, 5.0, 5.0], 2.5, MINT);
            }
            continue;
        }
        let Some(opt) = list.get(i).map(|&o| &s.opts[o]) else { continue };
        let mut left = value(&mut out, y, &control(opt));
        if when_of(opt.def) == When::NextLaunch {
            out.right(left - 10.0, y, 70.0, 12.0, Weight::Bold, AMBER, "next start");
            left -= 80.0;
        }
        // A mark at what the player has set: Y or Backspace takes it back.
        if opt.wanted.is_some() {
            out.fill([15.0, y - 2.5, 5.0, 5.0], 2.5, MINT);
        }
        // The multiplier waits while the steady rate decides.
        let waits = opt.def.key == "frame_generation_factor"
            && s.opts.iter().any(|o| o.def.key == "frame_generation_target" && standing(o).is_some_and(|i| i != 0));
        out.text(LEFT_EDGE, y, left - LEFT_EDGE - 12.0, 15.0, weight, if waits { DIM } else { TEXT_INK }, opt.def.label);
    }
    if n > shown {
        // Where the rows shown are among all.
        let (track, part) = (list_h - 16.0, shown as f32 / n as f32);
        out.fill([W - 6.0, first + track * top as f32 / n as f32, 3.0, track * part], 1.5, [118, 128, 143, 255]);
    }

    // What the selected row does.
    let y = HEAD + TAB_ROW + list_h;
    out.fill([1.0, y, W - 2.0, ABOUT], 0.0, WELL);
    let selected = list.get(at).map(|&o| &s.opts[o]);
    let (text, status) = match (tab, selected) {
        (Tab::Keys, _) => match s.menu.binds.get(at) {
            Some(b) => (
                format!("Default: {}. Delete leaves the action without a key.", keys_text(&b.default.to_ascii_uppercase())),
                "A change works when you close this menu; on-screen prompts show it from the next start.".to_owned(),
            ),
            None => ("The keys as they are; controls.ini in the saves folder changes them.".to_owned(), String::new()),
        },
        (_, Some(o)) => (about(o.def).to_owned(), super::ours_status(o.def.target)),
        (_, None) => (String::new(), String::new()),
    };
    out.wrapped(20.0, y + 10.0, W - 40.0, 2, 14.0, TEXT_INK, &text);
    let (line, ink) = match (&s.menu.note, dualsense_silent(s)) {
        (Some(note), _) => (note.clone(), AMBER),
        (None, Some(text)) if tab == Tab::Gamepad => (text.to_owned(), AMBER),
        _ => (status, DIM),
    };
    out.text(20.0, y + 62.0, W - 40.0, 12.0, Weight::Plain, ink, &line);
    if let Some(o) = selected.filter(|_| tab != Tab::Keys) {
        let mut x = 20.0;
        if let Some((speed, look)) = effect(o.def.key) {
            for (name, text) in [("Speed:", speed), ("Picture:", look)] {
                out.text(x, y + 83.0, 0.0, 13.0, Weight::Bold, DIM, name);
                x += sheet::width(name, 13.0) + 5.0;
                out.text(x, y + 83.0, 0.0, 13.0, Weight::Bold, TEXT_INK, text);
                x += sheet::width(text, 13.0) + 18.0;
            }
        }
        let (text, ink) = match when_of(o.def) {
            When::Now => ("Works at once", MINT),
            When::NextLaunch => ("Works at the next start", AMBER),
        };
        out.text(x, y + 83.0, 0.0, 13.0, Weight::Bold, ink, text);
    }

    let y = y + ABOUT;
    let pad = PAD_USED.load(Ordering::Relaxed);
    let sony = pad && s.menu.dualsense;
    let (enter, back, reset, turn) = match (pad, sony) {
        (_, true) => ("✕", "○", "△", "L1 R1"),
        (true, _) => ("A", "B", "Y", "LB RB"),
        _ => ("Enter", "Esc", "⌫", "Tab"),
    };
    let list: Vec<(&str, &str)> = if s.menu.capture {
        vec![(back, "Cancel")]
    } else if tab == Tab::Keys {
        vec![("↑ ↓", "Move"), (enter, "New key"), (reset, "Default"), (turn, "Page"), (back, "Close")]
    } else {
        vec![("↑ ↓", "Move"), ("← →", "Change"), (reset, "Default"), (turn, "Page"), (back, "Close")]
    };
    hints(&mut out, y + 21.0, &list, pad);
    out.text(20.0, y + 47.0, W - 40.0, 11.0, Weight::Plain, DIM, DONT_TOUCH);
    out
}

/// The controller's own sound was found silent: what to look at.
fn dualsense_silent(s: &State) -> Option<&'static str> {
    (s.menu.usb == winmac_gpu::dualsense::UsbStatus::SilentOutput).then(|| {
        if std::env::var("WINMAC_DUALSENSE_USB_VOLUME").as_deref() == Ok("1") {
            "USB silent. Check controller mute, volume and headphone jack."
        } else {
            "USB silent. Check Temporary USB volume in the launcher."
        }
    })
}

#[cfg(test)]
mod page_tests {
    use super::*;
    use crate::settings::{file, options::SETTINGS, parse};

    fn a_state(path: std::path::PathBuf, text: &str) -> State {
        State {
            path,
            file: file::File::parse(text),
            opts: SETTINGS.iter().map(|def| Opt { def, wanted: None }).collect(),
            menu: Menu::default(),
            drawn: true,
        }
    }

    fn temp(name: &str) -> std::path::PathBuf {
        std::env::temp_dir().join(format!("winmac-{name}-{}.ini", std::process::id()))
    }

    fn option(s: &State, key: &str) -> usize {
        s.opts.iter().position(|o| o.def.key == key).unwrap()
    }

    fn select(s: &mut State, key: &str) {
        let o = option(s, key);
        let tab = Tab::of(s.opts[o].def);
        s.menu.page = tab as usize;
        s.menu.cursor[tab as usize] = on_page(s, tab).iter().position(|&i| i == o).unwrap();
    }

    #[test]
    fn left_and_right_change_the_value_at_once_and_the_file_follows() {
        let path = temp("values");
        let original = "[picture]\nupscaler = spatial\n; keep this\n";
        std::fs::write(&path, original).unwrap();
        let mut s = a_state(path.clone(), original);
        select(&mut s, "panel_size");
        let o = option(&s, "panel_size");
        let text = |s: &State| s.opts[o].wanted.map(|i| s.opts[o].def.choices[i].text);
        assert_eq!(standing(&s.opts[o]).map(|i| s.opts[o].def.choices[i].text), Some("100%"));
        act_on(&mut s, RIGHT);
        act_on(&mut s, RIGHT);
        assert_eq!(text(&s), Some("110%"));
        assert_eq!(std::fs::read_to_string(&path).unwrap(), original, "not written while the player is at it");
        save(&mut s);
        let saved = std::fs::read_to_string(&path).unwrap();
        assert!(saved.contains("panel_size = 110%") && saved.contains("; keep this") && saved.contains("upscaler = spatial"));
        // To the end, and no further.
        for _ in 0..40 {
            act_on(&mut s, LEFT);
        }
        assert_eq!(text(&s), Some("50%"));
        act_on(&mut s, RESET);
        assert_eq!(text(&s), None);
        // Closing writes what is left.
        s.menu.open = true;
        act_on(&mut s, BACK);
        assert!(!s.menu.open && std::fs::read_to_string(&path).unwrap().contains("panel_size = default"));
        std::fs::remove_file(path).unwrap();
        winmac_gpu::stats::set_size(None);
    }

    #[test]
    fn the_panels_place_comes_from_the_mouse_and_goes_back_to_the_usual() {
        let path = temp("place");
        std::fs::write(&path, "[picture]\n").unwrap();
        let mut s = a_state(path.clone(), "[picture]\n");
        let text = |s: &State, key: &str| s.opts[option(s, key)].wanted.map(|i| s.opts[option(s, key)].def.choices[i].text);
        take_over(&mut s, sheet::Stand { size: 100, across: Some(37), down: Some(4) });
        save(&mut s);
        assert_eq!((text(&s, "panel_size"), text(&s, "panel_across"), text(&s, "panel_down")), (None, Some("37%"), Some("4%")));
        let saved = std::fs::read_to_string(&path).unwrap();
        assert!(saved.contains("panel_across = 37%") && saved.contains("panel_down = 4%") && !saved.contains("panel_size"), "{saved}");
        // By the keys in steps of 5, to the ends.
        select(&mut s, "panel_across");
        act_on(&mut s, RIGHT);
        assert_eq!(text(&s, "panel_across"), Some("40%"));
        act_on(&mut s, LEFT);
        assert_eq!(text(&s, "panel_across"), Some("35%"));
        for _ in 0..30 {
            act_on(&mut s, RIGHT);
        }
        assert_eq!(text(&s, "panel_across"), Some("100%"));
        // The default of one is the usual place, which is both.
        act_on(&mut s, RESET);
        assert_eq!((text(&s, "panel_across"), text(&s, "panel_down")), (None, None));
        save(&mut s);
        let saved = std::fs::read_to_string(&path).unwrap();
        assert!(saved.contains("panel_across = default") && saved.contains("panel_down = default"), "{saved}");
        assert!(write(&s).texts().contains(&"usual"));
        select(&mut s, "panel_down");
        act_on(&mut s, LEFT);
        assert_eq!(text(&s, "panel_down"), Some("10%"), "from the usual place");
        std::fs::remove_file(path).unwrap();
        winmac_gpu::stats::set_across(None);
        winmac_gpu::stats::set_down(None);
    }

    #[test]
    fn enter_goes_around_and_a_switch_flips_either_way() {
        let mut s = a_state(temp("enter"), "");
        let o = option(&s, "scroll_zoom");
        s.opts[o].wanted = Some(0);
        for act in [LEFT, RIGHT, CONFIRM] {
            let was = s.opts[o].wanted;
            assert_eq!(Some(next(&s.opts[o], act)), was.map(|i| 1 - i));
        }
        let o = option(&s, "present_filter");
        s.opts[o].wanted = Some(2);
        assert_eq!((next(&s.opts[o], CONFIRM), next(&s.opts[o], RIGHT), next(&s.opts[o], LEFT)), (0, 2, 1));
    }

    #[test]
    fn every_option_is_on_one_page_and_the_file_keeps_its_sections() {
        let mut s = a_state(Default::default(), "");
        s.menu.route(true);
        let mut all: Vec<usize> = TABS.iter().flat_map(|t| (0..s.opts.len()).filter(|&i| Tab::of(s.opts[i].def) == *t).collect::<Vec<_>>()).collect();
        all.sort_unstable();
        assert_eq!(all, (0..s.opts.len()).collect::<Vec<_>>());
        for key in SPEED.iter().chain(&STATS) {
            assert_eq!(s.opts[option(&s, key)].def.page, Page::Picture, "{key} is in [picture] in every player's file");
        }
        let speed: Vec<&str> = on_page(&s, Tab::Speed).iter().map(|&i| s.opts[i].def.key).collect();
        assert_eq!(speed, SPEED);
        assert_eq!(on_page(&s, Tab::Stats).len(), STATS.len());
    }

    #[test]
    fn a_page_is_left_when_its_controller_goes() {
        let mut s = a_state(Default::default(), "");
        assert!(!s.menu.pages().contains(&(Tab::Gamepad as usize)));
        act_on(&mut s, PREV_PAGE);
        assert_eq!(s.menu.tab(), Tab::Stats);
        act_on(&mut s, PREV_PAGE);
        assert_eq!(s.menu.tab(), Tab::Keys);
        s.menu.route(true);
        act_on(&mut s, NEXT_PAGE);
        assert_eq!(s.menu.tab(), Tab::Gamepad);
        s.menu.route(false);
        assert_eq!(s.menu.tab(), Tab::Speed);
        for _ in 0..s.menu.pages().len() {
            act_on(&mut s, NEXT_PAGE);
        }
        assert_eq!(s.menu.tab(), Tab::Speed);
    }

    #[test]
    fn inactive_driving_keeps_saved_resistance_and_rejects_changes() {
        let mut s = a_state(Default::default(), "[dualsense]\ndualsense_resistance = 25%\n");
        let o = option(&s, "dualsense_resistance");
        let saved = parse(s.opts[o].def, "25%").unwrap();
        s.opts[o].wanted = saved;
        s.menu.route(true);
        select(&mut s, "dualsense_resistance");
        assert!(inactive(s.opts[o].def.target));
        assert!(!inactive(Target::DualSense(winmac_gpu::dualsense::Control::Grip)));
        for act in [CONFIRM, LEFT, RIGHT, RESET] {
            act_on(&mut s, act);
            assert_eq!(s.opts[o].wanted, saved);
        }
        assert!(write(&s).texts().contains(&"off in the launcher"));
    }

    #[test]
    fn speaker_and_scanner_preferences_are_independent() {
        let mut file = file::File::parse("[dualsense]\ndualsense_scanner = on\ndualsense_speaker_level = 5\n");
        let pick = |file: &file::File, key: &str| {
            let value = file.entries().find(|e| e.key == key).unwrap().value;
            let def = SETTINGS.iter().find(|s| s.key == key).unwrap();
            parse(def, value).unwrap()
        };
        file.set("dualsense_controller_speaker", "off", Page::DualSense);
        assert_eq!(pick(&file, "dualsense_scanner"), Some(1));
        assert_eq!(pick(&file, "dualsense_controller_speaker"), Some(0));
        file.set("dualsense_scanner", "0", Page::DualSense);
        file.set("dualsense_controller_speaker", "on", Page::DualSense);
        let saved = file::File::parse(&file.text());
        assert_eq!(pick(&saved, "dualsense_controller_speaker"), Some(1));
        assert_eq!(pick(&saved, "dualsense_scanner"), Some(0));
        assert_eq!(pick(&saved, "dualsense_speaker_level"), Some(5));
    }

    #[test]
    fn every_choice_reads_back_from_the_file() {
        for def in SETTINGS {
            for (index, c) in def.choices.iter().enumerate() {
                assert_eq!(parse(def, c.text), Some(Some(index)), "{} {}", def.key, c.text);
            }
            assert_eq!(parse(def, "default"), Some(None));
            assert_eq!(parse(def, "999"), None);
        }
        let scanner = SETTINGS.iter().find(|s| s.key == "dualsense_scanner").unwrap();
        assert_eq!(parse(scanner, "on"), parse(scanner, "Dispatch"));
    }

    #[test]
    fn f10_returns_gameplay_on_the_poll_after_close() {
        let mut s = a_state(temp("close"), "");
        for native in [false, true] {
            for close in [BACK, TOGGLE] {
                assert!(poll(&mut s, TOGGLE, native));
                assert!(poll(&mut s, 0, native));
                assert!(poll(&mut s, close, native));
                for _ in 0..500 {
                    assert!(!poll(&mut s, close, native));
                }
                assert!(!poll(&mut s, 0, native));
            }
        }
    }

    #[test]
    fn hdr_rows_show_only_with_hdr() {
        // No HDR10 output in a test: the page offers to turn it on from the next start, and nothing else.
        let mut s = a_state(Default::default(), "");
        let shown: Vec<_> = on_page(&s, Tab::Hdr).iter().map(|&i| s.opts[i].def).collect();
        assert_eq!(shown.iter().map(|def| def.key).collect::<Vec<_>>(), ["hdr"]);
        assert_eq!(when_of(shown[0]), When::NextLaunch);
        s.menu.page = Tab::Hdr as usize;
        assert!(write(&s).texts().contains(&"next start"));
    }

    /// For tools/macos/tests/sheet.sh, which draws them: `WINMAC_SHEET_OUT=<folder>`.
    #[test]
    fn sheets_to_draw() {
        let Some(folder) = std::env::var_os("WINMAC_SHEET_OUT").map(std::path::PathBuf::from) else { return };
        let mut s = a_state(Default::default(), "");
        s.opts.push(Opt { def: &super::super::options::TEST_SPEAKER, wanted: None });
        s.menu.route(true);
        for (key, pick) in [("frame_generation", 2), ("frame_generation_target", 1), ("depth_of_field", 0)] {
            let o = option(&s, key);
            s.opts[o].wanted = Some(pick);
        }
        s.menu.judged = Judged::Done { before: 25.1, after: 23.6 };
        for page in s.menu.pages() {
            s.menu.page = page;
            s.menu.cursor[page] = 2;
            let sheet = write(&s);
            std::fs::write(folder.join(format!("menu-{}.{}x{}.sheet", TABS[page].name(), sheet.width, sheet.height)), sheet.bytes()).unwrap();
        }
    }

    #[test]
    fn a_change_is_judged_by_the_frames_after_it() {
        let mut menu = Menu::default();
        let since = Instant::now();
        menu.judged = Judged::Measuring { before: 25.0, since };
        judge(&mut menu, since + JUDGED_BY, Some(24.0));
        assert!(matches!(menu.judged, Judged::Measuring { .. }), "some of those frames came before the change had settled");
        judge(&mut menu, since + SETTLES + JUDGED_BY, None);
        assert!(matches!(menu.judged, Judged::Measuring { .. }));
        judge(&mut menu, since + SETTLES + JUDGED_BY, Some(23.5));
        assert_eq!(menu.judged, Judged::Done { before: 25.0, after: 23.5 });
    }

    #[test]
    fn words_and_values_fit_on_every_page() {
        for def in SETTINGS.iter().chain([&super::super::options::TEST_SPEAKER]) {
            // Two lines of 540 points.
            assert!(sheet::width(about(def), 14.0) < 2.0 * (W - 40.0) * 0.94, "{}: {}", def.key, about(def));
            let later = if def.when == When::NextLaunch { 80.0 } else { 0.0 };
            for pick in std::iter::once(None).chain((0..def.choices.len()).map(Some)) {
                let mut out = Sheet::new(W, 100.0, sheet::ground(94));
                let left = value(&mut out, 50.0, &control(&Opt { def, wanted: pick })) - later;
                assert!(sheet::width(def.label, 15.0) * 1.05 < left - LEFT_EDGE - 12.0, "{}", def.label);
            }
            if let Some((speed, look)) = effect(def.key) {
                let line = format!("Speed: {speed}   Picture: {look}     Works at the next start");
                assert!(sheet::width(&line, 13.0) < W - 40.0, "{}", def.key);
            }
        }
        assert!(sheet::width(DONT_TOUCH, 11.0) < W - 40.0);
        for (key, what) in KEY_LINES.iter().chain(XBOX_KEYS) {
            assert!(sheet::width(key, 13.0) + 24.0 + sheet::width(what, 15.0) < RIGHT_EDGE - LEFT_EDGE - 12.0, "{key}");
        }
    }

    #[test]
    fn every_page_can_be_written_and_the_cursor_stays_in_view() {
        let mut s = a_state(Default::default(), "");
        s.opts.push(Opt { def: &super::super::options::TEST_SPEAKER, wanted: None });
        for dualsense in [false, true] {
            s.menu.route(dualsense);
            for page in s.menu.pages() {
                s.menu.page = page;
                for act in std::iter::repeat_n(DOWN, rows(&s) + 1).chain(std::iter::repeat_n(UP, 3)) {
                    act_on(&mut s, act);
                    let (at, top) = (s.menu.cursor[page], s.menu.top[page]);
                    assert!(top <= at && at < top + VISIBLE, "{}: row {at} of a list from {top}", TABS[page].name());
                    let sheet = write(&s);
                    assert!(sheet.height <= 640.0 && sheet.texts().contains(&TABS[page].name()));
                }
            }
        }
    }
}
