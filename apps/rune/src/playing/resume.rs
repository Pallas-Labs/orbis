//! Play on a paused, failed or stopped Set. Another device may have played the Set further since,
//! so the player reads it from Orbis first, as the web and Apple apps do (PAL-4645).

use std::time::Duration;

use super::{Player, Status, Write};
use crate::App;
use crate::model::Set;

/// How long Play waits for Orbis's place before it goes on from the one here.
const READ_WAIT: Duration = Duration::from_secs(3);

impl App {
    /// Asks Orbis for the loaded Set's place, then plays. The read goes through the write queue,
    /// so it answers after the pause's save. A pause, a seek or another choice drops it.
    pub(super) fn resume(&mut self) {
        let p = &mut self.playing;
        if p.status != Status::Paused || !p.activated {
            // A restart is a new choice: a Playlist's answer still out no longer takes over.
            p.intend();
        }
        let loaded = p.set.as_ref().map(|x| x.id.clone());
        let Some(id) = loaded.filter(|_| self.online()) else { return self.go_on() };
        let p = &mut self.playing;
        p.reads += 1;
        let read = p.reads;
        p.resuming = Some(read);
        self.write(Write::Read(id, read));
        self.after(READ_WAIT, move |s| {
            if s.playing.resuming == Some(read) {
                s.go_on();
            }
        });
    }

    /// Orbis answered `read`: the player moves to a place another device saved, then plays.
    /// Without an answer it plays from here.
    pub(super) fn resume_read(&mut self, read: u64, got: Result<Set, String>) {
        let p = &mut self.playing;
        if p.resuming != Some(read) {
            return;
        }
        if let Some(place) = got.ok().map(|x| x.playback_position_seconds).filter(|place| *place != p.confirmed) {
            (p.position, p.saved, p.confirmed) = (place, place, place);
            if let Player::Live(mpv) = &p.player {
                mpv.seek(place);
            }
        }
        self.go_on();
    }

    /// Plays the loaded Set from the place here, or the queue's active Set when none is loaded.
    pub(super) fn go_on(&mut self) {
        let p = &mut self.playing;
        p.resuming = None;
        if p.status == Status::Paused && p.activated {
            if let Player::Live(mpv) = &p.player {
                mpv.pause(false);
            }
            self.set_status(Status::Playing);
            return;
        }
        // Idle, failed, or paused on a Set Orbis no longer has active. Trying the loaded Set again
        // resumes where the person was in it, not where it opened.
        let here = p.set.clone().map(|mut x| {
            x.playback_position_seconds = p.position;
            x
        });
        // Orbis never confirmed it as the active Set (its Play failed): ask again first.
        let confirmed = p.activated;
        let next = here.or_else(|| self.queue.items.data.as_ref().and_then(|q| q.active().cloned()));
        if let Some(set) = next.filter(|set| self.can("play", set)) {
            if confirmed || self.playing.set.is_none() {
                self.start_set(set);
            } else {
                self.activate(set);
            }
        }
    }
}
