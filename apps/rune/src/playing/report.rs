//! What the player tells the playback report ([`crate::diagnostics`]): its state now, and each
//! command the person gave.

use serde_json::{Value, json};

use super::{Origin, State, Status};
use crate::App;

/// The report's word for `status`.
pub(super) fn word(status: &Status) -> &'static str {
    match status {
        Status::Idle => "idle",
        Status::Loading => "loading",
        Status::Playing => "playing",
        Status::Paused => "paused",
        Status::Failed(_) => "failed",
    }
}

impl State {
    /// The player's state now, for the playback report: numbers, fixed words and the Set's id.
    pub fn snapshot(&self) -> Value {
        let state = word(&self.status);
        let item = match (&self.status, &self.player) {
            (Status::Failed(_), _) => "failed",
            (Status::Idle, _) => "none",
            (Status::Loading, _) => "unknown",
            _ => "ready",
        };
        let mut snapshot = json!({
            "actualTime": self.position, "displayedTime": self.position, "duration": self.duration,
            "bufferEmpty": false, "bufferFull": false, "bufferRanges": [],
            "itemState": item, "likelyToKeepUp": self.status == Status::Playing, "pendingSeek": null,
            "playbackGeneration": self.generation, "rate": if self.status == Status::Playing { 1.0 } else { 0.0 },
            "seekID": self.seeks, "seekInFlight": false, "sessionReady": true, "state": state,
            "waitingReason": if self.status == Status::Loading { "other" } else { "none" },
        });
        if let Some(set) = &self.set {
            snapshot["setId"] = json!(set.id);
        }
        snapshot
    }
}

impl App {
    /// Records `event` in the playback report with the player's state now.
    pub(super) fn report(&mut self, event: Value) {
        let snapshot = self.playing.snapshot();
        self.record_playback(event, snapshot);
    }

    /// Records a command.
    pub fn command(&mut self, kind: &str, origin: Origin, target: Option<f64>) {
        let origin = if origin == Origin::App { "app" } else { "internalOperation" };
        self.report(json!({ "command": { "_0": { "kind": kind, "origin": origin, "target": target } } }));
    }
}
