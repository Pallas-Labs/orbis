//! Things the app does later: a toast leaving, an Undo running out, a poll's next turn.
//! `App::after` keeps each one in the app on Rune's clock, and `poll` runs it when it is due
//! and asks Rune to wake the window for the next. Nothing sleeps on a thread, so headless
//! renders and tests run them as the real app does.

use std::time::Duration;

use crate::App;

type Later = Box<dyn FnOnce(&mut App)>;

/// The window's first seconds, on Rune's clock, in which what lands shows at once.
const LAUNCH: f64 = 1.0;

/// One thing to do later: when, whether the view reads what it changes, and what.
struct Due {
    at: f64,
    shows: bool,
    then: Later,
}

#[derive(Default)]
pub struct Timers {
    /// Rune's clock at the last `poll` or landing, in seconds.
    now: f64,
    due: Vec<Due>,
    /// A timer was set since the last `poll`, which asks Rune to wake for it.
    armed: bool,
}

impl Timers {
    /// Rune's clock at the last `poll` or landing, in seconds.
    pub fn now(&self) -> f64 {
        self.now
    }

    /// Empty timers on the same clock, for a new session.
    pub fn carried(&self) -> Timers {
        Timers { now: self.now, ..Timers::default() }
    }
}

impl App {
    /// Runs `land`, work that came back or a live event, as Rune lands it, and returns what
    /// `land` returns: whether it changed what the view reads. Every landing comes through here.
    ///
    /// - Rune's clock moved on while the window idled, so timers `land` sets start from
    ///   `tx.clock()`, not the last `poll`.
    /// - What lands in the window's first second shows at once, so the launch doesn't fade in
    ///   piece by piece. Later landings keep their motion.
    /// - A timer `land` sets asks for a wake at once: after a landing that changed nothing, Rune
    ///   neither polls nor draws, but keeps a wake, and the next `poll` asks for the timer's own.
    pub fn landed(&mut self, tx: &mut rune::Tx, land: impl FnOnce(&mut App) -> bool) -> bool {
        self.timers.now = tx.clock();
        if self.timers.now < LAUNCH {
            tx.instant();
        }
        let changed = land(self);
        if std::mem::take(&mut self.timers.armed) {
            tx.wake_after(Duration::ZERO);
        }
        changed
    }

    /// Runs `then` once `wait` has passed.
    pub fn after(&mut self, wait: Duration, then: impl FnOnce(&mut App) + 'static) {
        self.later(wait, true, Box::new(then));
    }

    /// `after` for work the view doesn't read, such as a report or a renewal: running it
    /// redraws nothing. What its own call lands redraws as any landing does.
    pub fn after_quiet(&mut self, wait: Duration, then: impl FnOnce(&mut App) + 'static) {
        self.later(wait, false, Box::new(then));
    }

    fn later(&mut self, wait: Duration, shows: bool, then: Later) {
        let at = self.timers.now + wait.as_secs_f64();
        self.timers.due.push(Due { at, shows, then });
        self.timers.armed = true;
    }
}

/// Runs, earliest first, everything due at `clock`, and what that adds which is due too.
/// Returns whether anything ran that the view reads, and how long until the next one.
pub fn run(s: &mut App, clock: f64) -> (bool, Option<Duration>) {
    s.timers.now = clock;
    let mut shown = false;
    while let Some(i) = s.timers.due.iter().enumerate().filter(|(_, d)| d.at <= clock).min_by(|a, b| a.1.at.total_cmp(&b.1.at)).map(|(i, _)| i) {
        let due = s.timers.due.remove(i);
        (due.then)(s);
        shown |= due.shows;
    }
    (shown, next(s))
}

/// How long until the next timer is due, from the last `poll`. Run it after everything `poll`
/// does, so a timer set there is counted.
pub fn next(s: &mut App) -> Option<Duration> {
    s.timers.armed = false;
    let now = s.timers.now;
    s.timers.due.iter().map(|d| d.at).min_by(f64::total_cmp).map(|at| Duration::from_secs_f64((at - now).max(0.0)))
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use crate::App;

    #[test]
    fn a_toast_leaves_after_four_seconds() {
        let mut s = App::default();
        super::run(&mut s, 10.0);
        s.say("Saved".to_owned());
        let (ran, next) = super::run(&mut s, 13.9);
        assert!(!ran && s.toast.is_some());
        assert!(next.is_some_and(|d| d < Duration::from_millis(101)), "{next:?}");
        assert!(super::run(&mut s, 14.0).0);
        assert!(s.toast.is_none());
    }

    #[test]
    fn a_quiet_timer_runs_without_a_redraw() {
        let mut s = App::default();
        super::run(&mut s, 0.0);
        s.after_quiet(Duration::from_secs(5), |s| s.session += 1);
        assert!(!super::run(&mut s, 5.0).0, "nothing the view reads changed");
        assert_eq!(s.session, 1, "the timer ran");
    }
}
