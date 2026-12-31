//! How long a thread that gives title memory back waits for the GPU's work over it (`memory::wait_for_serial`).
//!
//! The title reuses that memory at once, so a wait that gives up early lets work still on its way write over the
//! title's data. Waiting for good is no choice either: once a command buffer has failed, Metal may ignore the ones
//! behind it, and the event for those never comes.

use std::time::Duration;

/// With no error so far, the event is waited for in steps of this, to look around in between.
const STEP: Duration = Duration::from_secs(2);
/// With one, what has finished is looked at this often.
const LOOK: Duration = Duration::from_millis(1);
/// A command buffer failed during the wait. What runs on behind it was seen to end within 160 ms (M3).
const AFTER_NEW: Duration = Duration::from_secs(1);
/// One failed before the wait. The longest a submission was seen to take is 5.8 s (M3). Not much more than that: a
/// queue that stands still is replaced by the next submission only (mtl4-lifeline.h), and this thread may hold it up.
const AFTER_OLD: Duration = Duration::from_secs(8);
/// The same with [`until_finished`]'s `long` off, or when the GPU has finished nothing since a wait gave up.
const AFTER_OLD_SHORT: Duration = Duration::from_millis(200);

/// What the wait sees of the GPU; made up in the tests.
pub(crate) trait Gpu {
    /// The last serial finished.
    fn completed(&self) -> u64;
    /// Command buffers that failed so far.
    fn errors(&self) -> u64;
    /// Waits for `serial`, at most `timeout`; the last serial finished.
    fn wait(&self, serial: u64, timeout: Duration) -> u64;
    /// Since the wait began.
    fn waited(&self) -> Duration;
    /// Says that it still waits.
    fn still_waiting(&self);
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub(crate) enum End {
    Finished,
    /// A command buffer failed during the wait.
    NewError,
    /// The GPU did not get there in time.
    Stuck,
}

/// Waits until `gpu` has finished `serial`. `long` off (`WINMAC_METAL_WAIT_AFTER_ERROR=0`): after an error it gives up
/// at the next one, or after 200 ms. `stuck`: the GPU has finished nothing since a wait gave up on it, so the next
/// piece of memory does not wait that long again.
pub(crate) fn until_finished(gpu: &impl Gpu, serial: u64, long: bool, stuck: bool) -> End {
    let after_new = if long { AFTER_NEW } else { Duration::ZERO };
    let after_old = if long && !stuck { AFTER_OLD } else { AFTER_OLD_SHORT };
    let before = gpu.errors();
    let mut failed_at = None;
    let mut say_at = Duration::from_secs(10);
    while gpu.completed() < serial {
        let waited = gpu.waited();
        if failed_at.is_none() && gpu.errors() != before {
            failed_at = Some(waited);
        }
        let step = match failed_at {
            Some(at) if waited - at >= after_new => return End::NewError,
            None if before > 0 && waited >= after_old => return End::Stuck,
            None if before == 0 => STEP,
            _ => LOOK,
        };
        if gpu.wait(serial, step) >= serial {
            break;
        }
        // A submission that never finishes holds this thread, and with it the title, for good and without a word.
        if gpu.waited() >= say_at {
            say_at += Duration::from_secs(10);
            gpu.still_waiting();
        }
    }
    End::Finished
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::Cell;

    const fn ms(ms: u64) -> Duration {
        Duration::from_millis(ms)
    }

    /// A GPU whose clock moves by what is waited. It has to finish serial 7.
    #[derive(Default)]
    struct Made {
        now: Cell<Duration>,
        /// Command buffers that failed before the wait began.
        old_errors: u64,
        /// When serial 7 finishes.
        done: Option<Duration>,
        /// When a command buffer fails during the wait.
        fails: Option<Duration>,
        /// The event stays silent and only the completion word moves, as behind a command buffer Metal ignored.
        silent: bool,
        /// When submissions halt: all counts as finished from then on.
        halts: Option<Duration>,
        said: Cell<u32>,
        waits: Cell<u32>,
    }

    impl Made {
        fn past(&self, at: Option<Duration>) -> bool {
            at.is_some_and(|at| at <= self.now.get())
        }
        /// How the wait ends, and when.
        fn run(&self, long: bool, stuck: bool) -> (End, Duration) {
            self.now.set(Duration::ZERO);
            let end = until_finished(self, 7, long, stuck);
            (end, self.now.get())
        }
    }

    impl Gpu for Made {
        fn completed(&self) -> u64 {
            if self.past(self.done) || self.past(self.halts) { 7 } else { 6 }
        }
        fn errors(&self) -> u64 {
            self.old_errors + u64::from(self.past(self.fails))
        }
        fn wait(&self, serial: u64, timeout: Duration) -> u64 {
            self.waits.set(self.waits.get() + 1);
            assert!(self.waits.get() < 100_000, "it waits for good");
            let until = self.now.get() + timeout;
            let wakes = [self.done.filter(|_| !self.silent), self.halts].into_iter().flatten().min();
            self.now.set(wakes.map_or(until, |at| at.clamp(self.now.get(), until)));
            if self.past(self.halts) || (!self.silent && self.past(self.done)) { serial } else { serial - 1 }
        }
        fn waited(&self) -> Duration {
            self.now.get()
        }
        fn still_waiting(&self) {
            self.said.set(self.said.get() + 1);
        }
    }

    #[test]
    fn an_error_from_before_does_not_cut_a_wait_short() {
        for silent in [false, true] {
            let slow = Made { old_errors: 1, done: Some(ms(600)), silent, ..Made::default() };
            assert_eq!(slow.run(true, false), (End::Finished, ms(600)), "silent: {silent}");
        }
    }

    #[test]
    fn work_behind_a_command_buffer_that_fails_is_waited_for() {
        for old_errors in [0, 1] {
            let behind = Made { old_errors, fails: Some(ms(500)), done: Some(ms(660)), ..Made::default() };
            assert_eq!(behind.run(true, false), (End::Finished, ms(660)), "{old_errors} errors before");
        }
    }

    #[test]
    fn a_failed_command_buffer_ends_the_wait_a_second_later() {
        let gone = Made { old_errors: 1, fails: Some(ms(500)), silent: true, ..Made::default() };
        let (end, at) = gone.run(true, false);
        assert_eq!(end, End::NewError);
        assert!(at >= ms(1500) && at <= ms(1502), "{at:?}");
        // The first error of the session is seen when a step of the wait for the event has passed.
        let first = Made { fails: Some(ms(500)), silent: true, ..Made::default() };
        let (end, at) = first.run(true, false);
        assert_eq!(end, End::NewError);
        assert!(at >= ms(1500) && at <= ms(3002), "{at:?}");
    }

    #[test]
    fn after_an_error_it_never_waits_for_good() {
        let dead = Made { old_errors: 1, ..Made::default() };
        let (end, at) = dead.run(true, false);
        assert_eq!(end, End::Stuck);
        assert!(at >= ms(8000) && at <= ms(8001), "{at:?}");
        // The next range does not wait that long again while nothing moves.
        let (end, at) = dead.run(true, true);
        assert_eq!(end, End::Stuck);
        assert!(at >= ms(200) && at <= ms(201), "{at:?}");
    }

    #[test]
    fn without_an_error_it_waits_as_long_as_it_takes() {
        for long in [false, true] {
            let slow = Made { done: Some(ms(95_000)), ..Made::default() };
            assert_eq!(slow.run(long, false), (End::Finished, ms(95_000)));
            assert_eq!(slow.said.get(), 9, "once every ten seconds");
        }
    }

    #[test]
    fn a_halt_ends_it_at_once() {
        for old_errors in [0, 1] {
            let halted = Made { old_errors, halts: Some(ms(123)), ..Made::default() };
            assert_eq!(halted.run(true, false), (End::Finished, ms(123)), "{old_errors} errors before");
        }
    }

    #[test]
    fn switched_off_it_gives_up_as_before() {
        let slow = Made { old_errors: 1, done: Some(ms(600)), ..Made::default() };
        let (end, at) = slow.run(false, false);
        assert_eq!(end, End::Stuck);
        assert!(at >= ms(200) && at <= ms(201), "{at:?}");
        let behind = Made { old_errors: 1, fails: Some(ms(50)), done: Some(ms(60)), ..Made::default() };
        assert_eq!(behind.run(false, false), (End::NewError, ms(50)));
    }
}
