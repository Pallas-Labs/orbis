//! A Set's end: it leaves the Listening Queue, the next one plays, and Orbis hears the completion
//! in order with the place saves, tried again when it got no answer (ADR 0001).

use super::{COMPLETION_WAITS, Write, writes};
use crate::App;
use crate::api;

impl App {
    /// The Set played out: it leaves the queue and the next one plays at once (ADR 0001). Orbis
    /// resets the Set's place and names the next too; when it names another, that one plays.
    pub(super) fn finish(&mut self) {
        let Some(id) = self.playing.set.as_ref().map(|x| x.id.clone()) else { return };
        // The last place goes before the reset to 0, so the last step counts.
        self.save_place();
        self.playing.position = 0.0;
        self.playing.saved = 0.0;
        let next = self.queue.items.data.as_mut().and_then(|q| q.advance(&id));
        // A Set the person starts before Orbis answers wins: an answer for an older generation
        // changes nothing, queue included. The event stream brings the queue back in step.
        let generation = self.start(next);
        // A Set whose activation is still out isn't active on Orbis yet, and Orbis ignores the
        // completion of a Set that isn't: hold it until the activation answers.
        if self.playing.activating.as_deref() == Some(id.as_str()) {
            self.playing.held = Some((id, generation));
            return;
        }
        self.complete(id, generation);
    }

    /// Whether `asked`'s activation answered with a completion held for it: that completion goes
    /// out now, and the activation's answer is out of date.
    pub(super) fn release_completion(&mut self, asked: &str) -> bool {
        if self.playing.activating.as_deref() == Some(asked) {
            self.playing.activating = None;
        }
        let Some((id, generation)) = self.playing.held.take_if(|(id, _)| id == asked) else { return false };
        self.complete(id, generation);
        true
    }

    /// Tells Orbis `id` played out, and follows what it names next.
    pub(super) fn complete(&mut self, id: String, generation: u64) {
        self.write(Write::Complete(id, generation));
    }

    /// Sends the completion, with the place reset first. A completion that got no answer, a 429
    /// or a 5xx goes again after each of [`COMPLETION_WAITS`], as the web player's does: Orbis
    /// counts it once, by whether the Set is still active, so a repeat is safe. The write lane
    /// stays held through the waits, so no later write overtakes it.
    pub(super) fn send_completion(&mut self, id: String, generation: u64) {
        let reset = id.clone();
        self.spawn(
            move || (api::save_position(&reset, 0.0), api::complete(&reset)),
            move |s, (reset, got)| {
                // The Set starts over next time, wherever the app shows it.
                if let Ok(set) = reset {
                    s.playing.confirm(&set);
                    s.replace_set(&set);
                }
                s.complete_tried(id, generation, got, 0);
            },
        );
    }

    /// What try `tried` (from 0) of a completion met: done, or wait and send it again.
    pub(super) fn complete_tried(&mut self, id: String, generation: u64, got: Result<crate::model::Queue, api::Failure>, tried: usize) {
        let outlast = matches!(&got, Err(f) if writes::may_outlast(f));
        if let Some(wait) = COMPLETION_WAITS.get(tried).filter(|_| outlast && self.playing.generation == generation) {
            let session = self.session;
            self.after_quiet(*wait, move |s| {
                if s.session != session {
                    return;
                }
                s.spawn(move || (api::complete(&id), id), move |s, (got, id)| s.complete_tried(id, generation, got, tried + 1));
            });
            return;
        }
        self.playing.writing = false;
        self.completed(got.map_err(String::from), generation);
        self.next_write();
    }

    /// What Orbis answered a completion: the queue, and the Set it names next.
    pub(super) fn completed(&mut self, got: Result<crate::model::Queue, String>, generation: u64) {
        let s = self;
        match got {
            Ok(_) if s.playing.generation != generation => {}
            Ok(queue) => {
                let active = queue.active().cloned();
                s.queue.items.land(Ok(queue));
                if active.as_ref().map(|a| &a.id) != s.playing.set.as_ref().map(|p| &p.id) {
                    s.start(active);
                } else {
                    s.presence_retry();
                }
                s.playing.activated = s.playing.set.is_some();
            }
            Err(why) => s.say(format!("Orbis didn't hear that the Set ended: {why}")),
        }
    }
}
