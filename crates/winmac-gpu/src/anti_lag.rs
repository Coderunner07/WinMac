//! mac: anti-lag (`WINMAC_ANTI_LAG`): the title is held where it looks at the controller, instead of standing in line
//! with the input already read. For how long the bridge works out, which has the graphics chip's times
//! (`tools/metal/bridge/anti-lag.h`). Here is told when the title looks, when it hands a picture over and for how long
//! that one had been recorded, and when its own clock lets it go.
//!
//! A picture's number is that of its present. The title hands one over before that is known, so it is told from the
//! frame tokens: the title gets one when it begins to hand over a picture and gives it to the present, and both count
//! one by one.

#[cfg(windows)]
use std::sync::Once;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread::ThreadId;
use std::time::{Duration, Instant};

static ON: AtomicBool = AtomicBool::new(false);

/// Whether the title's threads tell anything: as the environment says at first, then as the menu does ([`turned`]).
pub(crate) fn on() -> bool {
    #[cfg(windows)]
    {
        static ENVIRONMENT: Once = Once::new();
        ENVIRONMENT.call_once(|| {
            let mode = std::env::var("WINMAC_ANTI_LAG").ok().and_then(|v| v.trim().parse::<usize>().ok()).unwrap_or(0);
            let what = ["the title looks at the controller as late as it can", "only measured", "in turn with and without"];
            if (1..=what.len()).contains(&mode) && crate::metal::on() {
                tracing::info!("WINMAC_ANTI_LAG={mode}: {}", what[mode - 1]);
                ON.store(true, Ordering::Relaxed);
            }
        });
    }
    ON.load(Ordering::Relaxed)
}

/// The bridge has turned it on or off (`crate::live`). What was told before that is old: a picture whose token is too
/// far ahead of the last one presented is not told, so it begins anew with the next present.
pub(crate) fn turned(to: bool) {
    on();
    if ON.swap(to, Ordering::Relaxed) != to {
        tracing::info!("anti-lag: {}", if to { "on" } else { "off" });
    }
}

/// What the bridge is told (`struct anti_lag_args`).
#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) enum Told {
    /// The title begins to hand over `picture`, the first list of which it had recorded `ago`.
    Begins { picture: u64, ago: Duration },
    /// It presents `picture`, was done with it `ago` and waited for its clock from then on, whose tick came at `tick`
    /// (`None`: it did not wait for one). Its lists had lain there for `slack` at least.
    Presents { picture: u64, ago: Duration, tick: Option<i64>, slack: Duration },
    /// It is about to look at the controller. `picture` took the last tick of its clock, at `tick`; they are `apart`.
    /// Returns once it may.
    Looks { picture: u64, tick: i64, apart: Duration },
}

fn tell(told: Told) {
    #[cfg(windows)]
    if let Some(metal) = crate::metal::metal() {
        metal.anti_lag(told);
    }
    #[cfg(not(windows))]
    let _ = told;
}

/// Nanoseconds from `now` until `then`, below 0 once it is over.
fn until(now: Instant, then: Instant) -> i64 {
    let ns = |d: Duration| d.as_nanos().min(i64::MAX as u128) as i64;
    if then >= now { ns(then - now) } else { -ns(now - then) }
}

/// What the title's threads have said so far.
#[derive(Default)]
struct Title {
    /// The last picture presented: its number and its token.
    presented: Option<(u64, u64)>,
    /// The token of the picture being handed over, by which thread, and whether its first lists have come.
    begun: Option<(u64, ThreadId)>,
    handing: bool,
    /// For so long at least its lists had lain there.
    slack: Option<Duration>,
    /// Since when it waits for its clock.
    waits: Option<Instant>,
    /// The last tick of the clock a picture took: when, that picture's token, and how far apart they are.
    tick: Option<(Instant, u64, Duration)>,
}

impl Title {
    /// The number the present of the picture with `token` will have, if the title is at most two ahead.
    fn picture_of(&self, token: u64) -> Option<u64> {
        let (number, with) = self.presented?;
        let ahead = token.checked_sub(with)?;
        (ahead <= 2).then(|| number + ahead)
    }

    fn begins(&mut self, token: u64, thread: ThreadId) {
        (self.begun, self.handing, self.slack, self.waits) = (Some((token, thread)), false, None, None);
    }

    /// Lists come that other threads have recorded, one after the other from `first` to `last`.
    fn hands_over(&mut self, now: Instant, thread: ThreadId, first: Instant, last: Instant) -> Option<Told> {
        let (token, by) = self.begun?;
        if by != thread {
            return None;                // the title's streaming, on a queue of its own
        }
        let lay = now.saturating_duration_since(last);
        self.slack = Some(self.slack.map_or(lay, |s| s.min(lay)));
        if std::mem::replace(&mut self.handing, true) {
            return None;
        }
        Some(Told::Begins { picture: self.picture_of(token)?, ago: now.saturating_duration_since(first) })
    }

    fn waits(&mut self, now: Instant, tick: Instant, apart: Duration) {
        self.waits = Some(now);
        if let Some((token, _)) = self.begun {
            self.tick = Some((tick, token, apart));
        }
    }

    fn presents(&mut self, now: Instant, number: u64, token: u64, came: Instant) -> Told {
        let done = self.waits.take().map_or(came, |waited| waited.min(came));
        let tick = self.tick.filter(|&(_, with, _)| with == token).map(|(at, ..)| until(now, at));
        self.presented = Some((number, token));
        Told::Presents { picture: number, ago: now.saturating_duration_since(done), tick, slack: self.slack.take().unwrap_or_default() }
    }

    fn looks(&self, now: Instant) -> Option<Told> {
        let (number, token) = self.presented?;
        let (at, with, apart) = self.tick.unwrap_or((now, token, Duration::ZERO));
        // A picture that was presented without a wait for the clock has left its tick to the next one.
        let through = with.max(token);
        Some(Told::Looks { picture: self.picture_of(through).unwrap_or(number), tick: until(now, at), apart })
    }
}

static TITLE: Mutex<Option<Title>> = Mutex::new(None);

fn title<R>(f: impl FnOnce(&mut Title) -> R) -> R {
    f(TITLE.lock().unwrap_or_else(|e| e.into_inner()).get_or_insert_default())
}

/// When a list is closed: the time and the thread, for [`hands_over`].
pub(crate) type Closed = Option<(Instant, ThreadId)>;
pub(crate) fn closes() -> Closed {
    on().then(|| (Instant::now(), std::thread::current().id()))
}

/// The title begins to hand over the picture `token`.
pub(crate) fn begins(token: u64) {
    if on() {
        title(|t| t.begins(token, std::thread::current().id()));
    }
}

/// The title hands over lists that were `closed`. One it has recorded before and hands over again says nothing (`None`),
/// nor does one the same thread has recorded.
pub(crate) fn hands_over(closed: impl Iterator<Item = Closed>) {
    let me = std::thread::current().id();
    let times = closed.flatten().filter(|&(_, by)| by != me).map(|(at, _)| at);
    let Some((first, last)) = times.fold(None, |span: Option<(Instant, Instant)>, at| {
        Some(span.map_or((at, at), |(first, last)| (first.min(at), last.max(at))))
    }) else {
        return;
    };
    if let Some(told) = title(|t| t.hands_over(Instant::now(), me, first, last)) {
        tell(told);
    }
}

/// The title is done with its picture and waits for its clock from now on, whose tick comes at `tick`; they are `apart`.
pub(crate) fn waits(tick: Instant, apart: Duration) {
    if on() {
        title(|t| t.waits(Instant::now(), tick, apart));
    }
}

/// The title presents picture `number`, which has `token`, since `came`.
pub(crate) fn presents(number: u64, token: u64, came: Option<Instant>) {
    let Some(came) = came else { return };
    let told = title(|t| t.presents(Instant::now(), number, token, came));
    tell(told);
}

/// The title looks at the controller more than once for a picture, from several threads, all within this time.
const ONE_LOOK: Duration = Duration::from_millis(4);

/// The title is about to look at the controller: returns once it may, and has run `before` then (`WINMAC_INPUT_FRESH`)
/// where this is its first look for a picture.
pub fn looks(before: Option<impl FnOnce()>) {
    static LAST: Mutex<Option<Instant>> = Mutex::new(None);
    if !on() && before.is_none() {
        return;
    }
    // The threads that come meanwhile wait here, and find it done.
    let mut last = LAST.lock().unwrap_or_else(|e| e.into_inner());
    if last.is_some_and(|last| last.elapsed() < ONE_LOOK) {
        return;
    }
    if on()
        && let Some(told) = title(|t| t.looks(Instant::now()))
    {
        tell(told);
    }
    if let Some(before) = before {
        before();
    }
    *last = Some(Instant::now());
}

#[cfg(test)]
mod tests {
    use super::*;

    const MS: Duration = Duration::from_millis(1);

    #[test]
    fn a_picture_is_told_from_its_token() {
        // Token 41 was presented as picture 7: 42 will be the eighth.
        let t = Title { presented: Some((7, 41)), ..Default::default() };
        assert_eq!((t.picture_of(41), t.picture_of(42), t.picture_of(43)), (Some(7), Some(8), Some(9)));
        // Far ahead, an older one, or nothing presented yet: not told.
        assert_eq!((t.picture_of(44), t.picture_of(40), Title::default().picture_of(42)), (None, None, None));
    }

    #[test]
    fn a_picture_from_its_first_lists_to_its_present() {
        let (me, start) = (std::thread::current().id(), Instant::now());
        let other = std::thread::spawn(|| std::thread::current().id()).join().unwrap();
        let mut t = Title { presented: Some((7, 41)), ..Default::default() };
        let at = |ms: u32| start + ms * MS;
        t.begins(42, me);
        assert_eq!(t.hands_over(at(20), other, at(5), at(6)), None, "another thread's lists are no picture's");
        assert_eq!(t.hands_over(at(20), me, at(12), at(15)), Some(Told::Begins { picture: 8, ago: 8 * MS }));
        assert_eq!(t.hands_over(at(21), me, at(14), at(18)), None, "told once");
        assert_eq!(t.hands_over(at(22), me, at(10), at(10)), None);
        t.waits(at(23), at(30), 33 * MS);
        // Its lists had lain there for 3 ms at least; it was done at 23 and got its tick at 30.
        assert_eq!(t.presents(at(31), 8, 42, at(30)), Told::Presents { picture: 8, ago: 8 * MS, tick: Some(-1_000_000), slack: 3 * MS });
        // The next picture's tick comes one interval behind that.
        assert_eq!(t.looks(at(31)), Some(Told::Looks { picture: 8, tick: -1_000_000, apart: 33 * MS }));
        // The ninth went without a wait for the clock: the tick it left is the tenth's.
        t.begins(43, me);
        assert_eq!(t.presents(at(50), 9, 43, at(50)), Told::Presents { picture: 9, ago: Duration::ZERO, tick: None, slack: Duration::ZERO });
        assert_eq!(t.looks(at(50)), Some(Told::Looks { picture: 9, tick: -20_000_000, apart: 33 * MS }));
        // The tenth waits for its tick already.
        t.begins(44, me);
        t.waits(at(55), at(63), 33 * MS);
        assert_eq!(t.looks(at(56)), Some(Told::Looks { picture: 10, tick: 7_000_000, apart: 33 * MS }));
    }

    #[test]
    fn nothing_is_noted_while_it_is_off() {
        begins(2);
        waits(Instant::now(), MS);
        presents(1, 1, None);
        assert!(closes().is_none() && title(|t| t.presented.is_none() && t.begun.is_none() && t.tick.is_none()));
        let mut ran = 0;
        looks(Some(|| ran += 1));
        looks(Some(|| ran += 1));
        assert_eq!(ran, 1, "what goes before a look goes before it all the same, and once for a picture");
    }
}
