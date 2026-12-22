//! The one door to the outside: where work goes ([`Service`]), how it runs off the UI thread
//! and lands back in the app ([`App::spawn`]), which Orbis the app talks to ([`Server`]), and the
//! calls themselves ([`calls`]). It is also the only code that touches anything else outside the
//! process: the config file ([`config`]), mpv ([`audio`]) and the host's own facts ([`host`]). Views and handlers never touch the network; they call
//! `s.spawn(work, land)`.
//!
//! Every call goes through [`request`]. In a test it answers from [`fixture`] and records what
//! the app sent, so a test covers a press, the call it makes and what the person then sees. The
//! live event stream is [`events`], one thread for a signed-in window.

// The one door: clippy.toml keeps files, processes, sockets and the network to this module.
#![allow(clippy::disallowed_types, clippy::disallowed_methods, reason = "src/api/ is the one door to files, processes, sockets and the network")]

use std::cell::RefCell;

use rune::AppHandle;
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::Value;

use crate::App;

pub mod audio;
mod calls;
mod config;
pub mod events;
#[cfg(test)]
pub mod fixture;
mod host;
#[cfg(not(test))]
mod http;

// Tests answer from `fixture` and never build `http`, so the linked test binary has no use for the
// live client's crate; naming it here keeps `cargo::unused_dependencies` honest in test builds.
#[cfg(test)]
use ureq as _;

pub use calls::*;
pub use config::Keys;
#[cfg(test)]
pub use config::config_here;
pub use host::{os_release, system_zone};

/// Where the app's work goes, and where it keeps the device key ([`Service::keys`]).
#[derive(Default)]
pub enum Service {
    /// The live service: work runs on a thread and lands through the handle.
    Live(AppHandle<App>),
    /// Made-up data for headless renders, the demo and goldens. Nothing goes out.
    #[default]
    Demo,
    /// A test's stand-in: work runs at once on the test's thread, and lands at [`settle`].
    #[cfg(test)]
    Fixture,
}

impl Service {
    /// Where this service keeps the device key: the config file only for a live window.
    pub fn keys(&self) -> Keys {
        match self {
            Service::Live(_) => Keys::File,
            Service::Demo => Keys::Nowhere,
            #[cfg(test)]
            Service::Fixture => Keys::Memory,
        }
    }
}

#[cfg(test)]
type Landing = Box<dyn FnOnce(&mut App)>;

#[cfg(test)]
thread_local! {
    /// What fixture work handed back, waiting for [`settle`], as the UI thread would wait.
    static WAITING: RefCell<Vec<Landing>> = const { RefCell::new(Vec::new()) };
}

impl App {
    /// Runs `work` off the UI thread, then `land`s what it returns in the app.
    pub fn spawn<T: Send + 'static>(&self, work: impl FnOnce() -> T + Send + 'static, land: impl FnOnce(&mut App, T) + Send + 'static) {
        let session = self.session;
        // The work keeps the key that was current when it was scheduled (see `with_server`).
        let server = self.server.clone();
        let work = move || with_server(server, work);
        let land = move |s: &mut App, out: T| {
            if s.session == session {
                land(s, out);
            }
        };
        match &self.service {
            Service::Live(handle) => {
                let handle = handle.clone();
                std::thread::spawn(move || {
                    let out = work();
                    handle.update(move |s: &mut App, tx| {
                        s.landed(tx, |s| {
                            land(s, out);
                            true
                        });
                    });
                });
            }
            Service::Demo => {}
            #[cfg(test)]
            Service::Fixture => {
                let out = work();
                WAITING.with_borrow_mut(|w| w.push(Box::new(move |s| land(s, out))));
            }
        }
    }

    /// Whether calls go anywhere: a live window or a test's fixture, not the demo.
    pub fn online(&self) -> bool {
        !matches!(self.service, Service::Demo)
    }
}

/// Lands everything fixture work handed back, and what landing that starts, oldest first.
#[cfg(test)]
pub fn settle(rt: &mut rune::Runtime<App>) {
    while settle_one(rt) {}
}

/// Lands the oldest landing fixture work handed back, as a live window lands it
/// ([`App::landed`]). False when none waits.
#[cfg(test)]
pub fn settle_one(rt: &mut rune::Runtime<App>) -> bool {
    let Some(landing) = WAITING.with_borrow_mut(|w| (!w.is_empty()).then(|| w.remove(0))) else { return false };
    rt.update(|s, tx| {
        s.landed(tx, |s| {
            landing(s);
            true
        });
    });
    true
}

/// The Orbis this app talks to: the API's address and the device key it signs in with.
#[derive(Clone, Debug, Default, Deserialize, Serialize, PartialEq, Eq)]
pub struct Server {
    pub url: String,
    pub key: String,
}

/// Orbis's own API, which a new device signs in to unless the person names another.
pub const DEFAULT_URL: &str = "https://orbis.p11a.xyz/api";

thread_local! {
    /// The server a piece of work speaks to: the one current when it was scheduled.
    static BOUND: RefCell<Option<Server>> = const { RefCell::new(None) };
}

impl Server {
    /// The server this call speaks to: the one its work was bound to ([`with_server`]).
    pub fn for_call() -> Option<Server> {
        BOUND.with_borrow(Clone::clone)
    }
}

/// Runs `work` with `server` as every call's server on this thread, so work scheduled under
/// one account keeps speaking as it through a sign-out and a sign-in as another.
pub fn with_server<T>(server: Option<Server>, work: impl FnOnce() -> T) -> T {
    let before = BOUND.replace(server);
    let out = work();
    BOUND.set(before);
    out
}

/// A refused or failed call: Orbis's status when it answered, and words the person can act on.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Failure {
    pub status: Option<u16>,
    pub message: String,
}

impl Failure {
    pub fn new(status: Option<u16>, message: impl Into<String>) -> Failure {
        Failure { status, message: message.into() }
    }
}

impl std::fmt::Display for Failure {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.message)
    }
}

impl From<Failure> for String {
    fn from(f: Failure) -> String {
        f.message
    }
}

/// Who a call speaks as: the saved device key, or no one (signing in).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum As {
    Device,
    /// No key, to this address.
    Nobody,
}

/// One call to the API: `method` and `path` (from the API's root), and a JSON body. Answers the
/// decoded reply.
fn request<T: DeserializeOwned>(method: &str, path: &str, body: Option<Value>) -> Result<T, String> {
    exchange(As::Device, None, method, path, body).map_err(String::from)
}

/// [`request`] with the whole failure, to `url` when given, as `who`.
fn exchange<T: DeserializeOwned>(who: As, url: Option<&str>, method: &str, path: &str, body: Option<Value>) -> Result<T, Failure> {
    #[cfg(test)]
    let reply = {
        let _ = (who, url);
        fixture::answer(method, path, body.as_ref())
    };
    #[cfg(not(test))]
    let reply = http::send(who, url, method, path, body);
    let reply = reply?;
    serde_json::from_value(reply).map_err(|e| Failure::new(None, format!("Orbis answered in a shape this app doesn't read ({e})")))
}

/// `id` as one segment of a path.
pub fn segment(id: &str) -> String {
    id.bytes().map(|b| if b.is_ascii_alphanumeric() || b"-_.~".contains(&b) { (b as char).to_string() } else { format!("%{b:02X}") }).collect()
}
