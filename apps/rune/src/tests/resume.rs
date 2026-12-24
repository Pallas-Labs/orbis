//! Play on a paused, failed or stopped Set, which another device may have played further since.

use super::*;
use crate::playing::Status;

const READ: &str = "GET /sets/s-sunrise";

/// Sunrise on the Pier as Orbis has it, at `place`.
fn sunrise(place: u32) -> Value {
    let mut set = set_json("s-sunrise", "Sunrise on the Pier");
    (set["playbackPositionSeconds"], set["durationSeconds"]) = (json!(place), json!(3_492));
    set
}

/// Sunrise on the Pier, played and paused here at 600 s, which Orbis confirmed.
fn paused_at_600() -> Runtime<App> {
    let mut rt = live(Screen::Playing);
    rt.update(|s, _| s.toggle());
    land(&mut rt);
    fixture::reply("PUT /sets/s-sunrise/position", sunrise(600));
    rt.update(|s, _| {
        s.playing.position = 600.4;
        s.toggle();
    });
    land(&mut rt);
    assert_eq!(rt.state.playing.status, Status::Paused);
    rt
}

/// It plays, from about `place`, and the last place Orbis heard is that one.
fn plays_from(rt: &Runtime<App>, place: f64) {
    assert_eq!(rt.state.playing.status, Status::Playing);
    assert!((rt.state.playing.position - place).abs() < 1.0, "from {place}, not {}", rt.state.playing.position);
    let saved = fixture::bodies("PUT /sets/s-sunrise/position").last().and_then(|b| b["seconds"].as_f64());
    assert_eq!(saved, Some(place), "{:?}", calls());
}

#[test]
fn play_goes_to_the_place_another_device_reached_since_the_pause() {
    let mut rt = paused_at_600();
    fixture::reply(READ, sunrise(1_500));
    rt.update(|s, _| s.toggle());
    land(&mut rt);
    plays_from(&rt, 1_500.0);
}

#[test]
fn play_goes_to_the_newer_place_of_a_set_that_left_the_queue() {
    let mut rt = paused_at_600();
    let queue = serde_json::from_value(json!({ "activeSetId": "s-ferry", "entries": [set_json("s-ferry", "Night Ferry")] })).unwrap();
    rt.update_if(|s, _| s.heard_live(api::events::Event::Queue { queue }));
    fixture::reply(READ, sunrise(1_500));
    fixture::reply("PUT /queue/active", json!({ "queue": { "activeSetId": "s-sunrise", "entries": [sunrise(1_500)] } }));
    rt.update(|s, _| s.toggle());
    land(&mut rt);
    plays_from(&rt, 1_500.0);
}

#[test]
fn play_on_a_failed_set_goes_to_a_newer_place_but_keeps_its_own_over_an_old_one() {
    for (orbis, place) in [(1_500, 1_500.0), (600, 640.0)] {
        let mut rt = paused_at_600();
        rt.update(|s, _| {
            s.playing.position = 640.0;
            s.playing.status = Status::Failed("The stream wouldn't play".to_owned());
        });
        fixture::reply(READ, sunrise(orbis));
        rt.update(|s, _| s.toggle());
        land(&mut rt);
        plays_from(&rt, place);
    }
}

#[test]
fn play_reads_the_set_only_after_the_pauses_save() {
    let mut rt = paused_at_600();
    rt.update(|s, _| s.toggle());
    land(&mut rt);
    let before = calls().len();
    fixture::reply("PUT /sets/s-sunrise/position", sunrise(700));
    fixture::reply(READ, sunrise(700));
    rt.update(|s, _| {
        s.playing.position = 700.6;
        s.toggle();
        s.toggle();
    });
    assert_eq!(calls()[before..], ["PUT /sets/s-sunrise/position {\"seconds\":700.0}"], "the read waits for the save");
    land(&mut rt);
    assert_eq!(calls()[before + 1], READ);
    assert!(rt.state.playing.position >= 700.6, "this app's own save, cut to whole seconds, moves nothing: {}", rt.state.playing.position);
    plays_from(&rt, 700.0);
}

#[test]
fn a_failed_read_plays_from_here() {
    let mut rt = paused_at_600();
    fixture::refuse(READ, "Orbis answered 500");
    rt.update(|s, _| s.toggle());
    land(&mut rt);
    assert!(calls().iter().any(|c| c == READ), "Orbis is asked: {:?}", calls());
    plays_from(&rt, 600.0);
}

#[test]
fn a_slow_read_plays_from_here_and_its_late_answer_moves_nothing() {
    let mut rt = paused_at_600();
    fixture::reply(READ, sunrise(1_500));
    rt.update(|s, _| s.toggle());
    rt.frame(2.9);
    assert_eq!(rt.state.playing.status, Status::Paused, "it waits for Orbis");
    rt.frame(0.2);
    plays_from(&rt, 600.0);
    land(&mut rt);
    plays_from(&rt, 600.0);
}

#[test]
fn a_pause_during_the_read_drops_its_answer() {
    let mut rt = paused_at_600();
    fixture::reply(READ, sunrise(1_500));
    rt.update(|s, _| s.toggle());
    rt.update(|s, _| s.toggle());
    land(&mut rt);
    rt.frame(4.0);
    assert_eq!((&rt.state.playing.status, rt.state.playing.position), (&Status::Paused, 600.4));
    // Play once more reads again, and the other device's place still wins.
    rt.update(|s, _| s.toggle());
    land(&mut rt);
    plays_from(&rt, 1_500.0);
}

#[test]
fn a_seek_or_another_set_during_the_read_drops_its_answer() {
    let mut rt = paused_at_600();
    fixture::reply(READ, sunrise(1_500));
    rt.update(|s, _| {
        s.toggle();
        s.seek(900.0);
    });
    land(&mut rt);
    plays_from(&rt, 900.0);

    let mut rt = paused_at_600();
    fixture::reply("PUT /queue/active", json!({ "queue": { "activeSetId": "s-ferry", "entries": [set_json("s-ferry", "Night Ferry")] } }));
    let place = rt.state.find_set("s-ferry").unwrap().playback_position_seconds;
    rt.update(|s, _| {
        s.toggle();
        s.play("s-ferry");
    });
    land(&mut rt);
    let p = &rt.state.playing;
    assert_eq!((p.set.as_ref().map(|x| x.id.as_str()), &p.status), (Some("s-ferry"), &Status::Playing));
    assert!((p.position - place).abs() < 1.0, "{}", p.position);
}
