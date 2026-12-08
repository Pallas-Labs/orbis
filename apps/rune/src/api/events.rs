//! Orbis's live events (`GET /events?changes=1`, ADR 0014 and 0019): the Listening Queue when any
//! of the Person's devices changes it, who in the Group is listening, and which lists changed.
//! One thread reads the stream for a signed-in window and lands each event in the app; it
//! reconnects on its own and says so, so every screen can reload what it missed.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use serde::Deserialize;

use crate::model::{Presence, Queue};

/// What changed, by name, for the screens that show it.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "kebab-case")]
pub enum Topic {
    Library,
    Playlist,
    ListenHistory,
    Set,
}

/// One event from the stream.
#[derive(Clone, Debug, PartialEq, Deserialize)]
#[serde(tag = "kind", rename_all = "camelCase")]
pub enum Event {
    Queue {
        queue: Queue,
    },
    Presence {
        presence: Vec<Presence>,
    },
    Heartbeat,
    Changed {
        topic: Topic,
    },
    /// A playlist import's progress. The app reloads Playlists when one ends.
    PlaylistImport {
        #[serde(rename = "playlistImport")]
        import: serde_json::Value,
    },
    /// Not from Orbis: the stream opened (true), or dropped and is trying again (false).
    #[serde(skip)]
    Connected(bool),
    /// Not from Orbis: Orbis refused this device's key ([`refused`]), so the stream ended.
    #[serde(skip)]
    Refused,
}

/// Whether `failure` ends the stream as a refused key, for a stream not yet stopped. Only 401
/// says the key is gone; Orbis answers 403 for a key of the wrong kind or a request from a
/// browser, neither of which signing in again mends. A stopped stream says nothing more: its
/// account may be signed out already, and the next one signed in.
pub fn refused(failure: &super::Failure, stop: &AtomicBool) -> bool {
    failure.status == Some(401) && !stop.load(Ordering::SeqCst)
}

/// A running stream. Dropping it ends the stream: its thread stops at the next line or retry.
pub struct Stream {
    stop: Arc<AtomicBool>,
}

impl Drop for Stream {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
    }
}

/// Reads the stream as `server` on a thread, handing each event to `deliver`, until the
/// returned [`Stream`] drops. It speaks as `server` through any later sign-in.
#[cfg(not(test))]
pub fn start(server: Option<super::Server>, deliver: impl Fn(Event) + Send + 'static) -> Stream {
    let stop = Arc::new(AtomicBool::new(false));
    let stopped = Arc::clone(&stop);
    std::thread::spawn(move || {
        super::with_server(server, || read(&stopped, &deliver));
    });
    Stream { stop }
}

#[cfg(not(test))]
fn read(stop: &AtomicBool, deliver: &impl Fn(Event)) {
    use std::io::{BufRead, BufReader};
    use std::time::Duration;

    let mut wait = 1;
    while !stop.load(Ordering::SeqCst) {
        // Orbis sends a heartbeat every 30 s, so 75 s of quiet means the link is gone.
        match super::http::stream("/events?changes=1", Duration::from_secs(75)) {
            Ok(body) => {
                deliver(Event::Connected(true));
                wait = 1;
                let mut data = String::new();
                for line in BufReader::new(body).lines() {
                    let Ok(line) = line else { break };
                    if stop.load(Ordering::SeqCst) {
                        return;
                    }
                    if let Some(rest) = line.strip_prefix("data:") {
                        data.push_str(rest.trim_start());
                    } else if line.is_empty() && !data.is_empty() {
                        if let Ok(event) = serde_json::from_str::<Event>(&data) {
                            deliver(event);
                        }
                        data.clear();
                    }
                }
                deliver(Event::Connected(false));
            }
            Err(failure) if refused(&failure, stop) => {
                deliver(Event::Refused);
                return;
            }
            Err(_) => {}
        }
        std::thread::sleep(Duration::from_secs(wait));
        wait = (wait * 2).min(30);
    }
}
