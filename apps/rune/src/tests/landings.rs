//! Landings and timers: work that comes back and live events land through `App::landed`, which
//! starts the timers they set on Rune's clock as it is now and asks for a wake for them.

use std::time::Duration;

use super::*;

/// A frame interval, for clocks compared after one frame.
const FRAME: f64 = 1.0 / 60.0;

/// A window that idled: Rune's clock moved on 100 s with no `poll`, as a live window that
/// draws nothing doesn't poll.
fn idled() -> Runtime<App> {
    let mut rt = live(Screen::Library);
    rt.poll = None;
    rt.frame(100.0);
    rt.poll = Some(crate::poll);
    rt
}

#[test]
fn a_toast_said_in_a_landing_after_an_idle_spell_stays_its_full_time() {
    let mut rt = idled();
    rt.update(|s, tx| {
        s.landed(tx, |s| {
            s.say("Saved".to_owned());
            true
        });
    });
    rt.frame(FRAME);
    assert!(rt.state.toast.is_some(), "the toast's four seconds start now, not at the last poll");
    rt.frame(3.5);
    assert!(rt.state.toast.is_some(), "and run their full time");
    rt.frame(1.0);
    assert!(rt.state.toast.is_none(), "then it leaves");
}

#[test]
fn a_fixture_landing_after_an_idle_spell_starts_its_timers_now() {
    let mut rt = idled();
    rt.update(|s, _| s.spawn(|| (), |s, ()| s.say("Not saved".to_owned())));
    land(&mut rt);
    rt.frame(3.5);
    assert!(rt.state.toast.is_some(), "settle lands through App::landed, as the window does");
}

#[test]
fn a_landing_that_changes_nothing_but_sets_a_timer_asks_for_a_wake_at_once() {
    let mut rt = live(Screen::Library);
    rt.frame(5.0);
    let changed = rt.update_if(|s, tx| {
        s.landed(tx, |s| {
            // A Presence retry, say: work the view doesn't read.
            s.after_quiet(Duration::from_secs(15), |s| s.session += 0);
            false
        })
    });
    assert!(!changed, "nothing the view reads changed, so Rune neither polls nor draws");
    // A headless frame polls each time, so the wake the landing asked for shows on the next.
    rt.frame(FRAME);
    let wake = rt.wake_deadline().expect("a wake is set");
    assert!(wake <= 5.0 + FRAME + 1e-9, "the landing asked for a wake at once, so the next poll asks for the timer's own; not at {wake}");
}

#[test]
fn a_queue_event_that_changes_nothing_but_retries_presence_asks_for_a_wake() {
    let mut rt = live(Screen::Library);
    // Orbis refuses the play while its queue names another Set, so the session waits for the
    // queue to catch up; its renewal lapses, so the retry starts a new one.
    crate::api::fixture::refuse_with("POST /presence/actions", 409, "queue-changed");
    rt.key(space());
    rt.frame(FRAME);
    land(&mut rt);
    rt.frame(16.0);
    rt.frame(FRAME);
    let queue = rt.state.queue.items.data.clone().expect("the demo's queue");
    let session = rt.state.session;
    let mut at = 0.0;
    let changed = rt.update_if(|s, tx| {
        at = tx.clock();
        s.hear_live(tx, session, api::events::Event::Queue { queue })
    });
    assert!(!changed, "the queue is as it was, so the view reads nothing new");
    assert!(crate::api::fixture::bodies("POST /presence/actions").len() >= 2, "the retry went out");
    rt.frame(FRAME);
    let wake = rt.wake_deadline().expect("a wake is set");
    assert!(wake <= at + FRAME + 1e-9, "the retry's renewal timer asked for a wake at once, at {at}; not at {wake}");
}

#[test]
fn a_queue_that_lands_a_set_with_only_small_artwork_decodes_it_for_now_playing() {
    let mut s = crate::demo_app();
    s.service = api::Service::Fixture;
    s.playing = Default::default();
    let mut rt = crate::goldens::runtime(s);
    rt.update(|s, _| s.artwork.start(std::sync::Arc::new(|| {})));
    rt.frame(0.0);
    let mut set = set_json("s-small", "Small Art");
    set["artworkUrl"] = serde_json::json!("https://art/small");
    crate::api::fixture::picture("https://art/small", super::artwork::png(1600));
    let queue: crate::model::Queue = serde_json::from_value(serde_json::json!({ "activeSetId": "s-small", "entries": [set] })).unwrap();
    rt.update(|s, _| {
        s.queue.items.land(Ok(queue));
        s.queue_landed();
    });
    land(&mut rt);
    let [w, h] = rt.state.artwork.decoded("https://art/small").expect("the picture decodes");
    assert_eq!(w.max(h), 2 * crate::playing::ART as u32, "Now Playing draws it at 300 pt");
}
