//! The config file: which Orbis this device signs in to and its device key, at
//! `$XDG_CONFIG_HOME/orbis-rune/config.json`, readable by this user alone. `ORBIS_URL` and
//! `ORBIS_KEY` stand in for it. The app keeps and forgets the key through [`Keys`], which each
//! [`super::Service`] names, so only a live window touches the file.

#[cfg(test)]
use std::cell::RefCell;
use std::path::{Path, PathBuf};
use std::sync::Mutex;

use super::Server;

#[cfg(test)]
thread_local! {
    static CONFIG_HERE: RefCell<Option<PathBuf>> = const { RefCell::new(None) };
}

/// Points this test thread's config file at `path`. A test that reads the file's path without
/// it panics, so no test reaches the person's own key.
#[cfg(test)]
pub fn config_here(path: PathBuf) {
    CONFIG_HERE.set(Some(path));
}

/// Held while the key file is written or deleted, so a slow sign-out's delete and the next
/// sign-in's save never interleave.
static KEY_FILE: Mutex<()> = Mutex::new(());

/// Where the device key is kept.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Keys {
    /// The config file: a live window.
    File,
    /// Nowhere: the demo, whose made-up data never reads, writes or deletes a key.
    Nowhere,
    /// The fixture's memory: a test.
    #[cfg(test)]
    Memory,
}

impl Keys {
    /// Keeps `server` and its key. Off the UI thread: call it through `App::spawn`.
    pub fn save(self, server: &Server) -> Result<(), String> {
        match self {
            Keys::File => server.save(),
            Keys::Nowhere => Ok(()),
            #[cfg(test)]
            Keys::Memory => super::fixture::keys(|kept| {
                *kept = Some(server.clone());
                Ok(())
            }),
        }
    }

    /// Forgets the kept key when it is still `key`: a sign-out that runs late never deletes the
    /// key of an account signed in since. Off the UI thread: call it through `App::spawn`.
    pub fn forget(self, key: &str) -> Result<(), String> {
        match self {
            Keys::File => Server::forget(key),
            Keys::Nowhere => Ok(()),
            #[cfg(test)]
            Keys::Memory => super::fixture::keys(|kept| {
                if kept.as_ref().is_some_and(|k| k.key == key) {
                    *kept = None;
                }
                Ok(())
            }),
        }
    }
}

impl Server {
    /// `ORBIS_URL` and `ORBIS_KEY`, else the file at [`Server::config_path`]. `None` when neither
    /// names both.
    pub fn from_env_or_file() -> Option<Server> {
        let env = |name| std::env::var(name).ok().filter(|v: &String| !v.trim().is_empty());
        if let (Some(url), Some(key)) = (env("ORBIS_URL"), env("ORBIS_KEY")) {
            return Some(Server { url: trim_url(&url), key });
        }
        let file: Server = serde_json::from_str(&std::fs::read_to_string(Self::config_path()).ok()?).ok()?;
        (!file.key.is_empty()).then(|| Server { url: trim_url(&file.url), ..file })
    }

    /// `$XDG_CONFIG_HOME/orbis-rune/config.json`, else under `~/.config`. In a test, the file it
    /// set ([`config_here`]); a test that set none panics here.
    pub fn config_path() -> PathBuf {
        #[cfg(test)]
        let path = CONFIG_HERE.with_borrow(Clone::clone).expect("a test reached the real key file: keep keys in the fixture, or call config_here first");
        #[cfg(not(test))]
        let path = {
            let base = std::env::var_os("XDG_CONFIG_HOME").map(PathBuf::from).or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config")));
            base.unwrap_or_default().join("orbis-rune").join("config.json")
        };
        path
    }

    /// Writes this server and key to the config file, readable by this user alone. It writes a
    /// new file of its own name beside the old, syncs it, renames it over and syncs the folder,
    /// so a crash leaves the old key or the new, never an empty file.
    fn save(&self) -> Result<(), String> {
        let _held = KEY_FILE.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let path = Self::config_path();
        let fail = |e: std::io::Error| format!("Couldn't save the key to {}: {e}", path.display());
        let dir = path.parent().unwrap_or(Path::new("."));
        std::fs::create_dir_all(dir).map_err(fail)?;
        let body = serde_json::to_string_pretty(self).unwrap_or_default();
        let next = dir.join(format!(".config.json.{}.{}", std::process::id(), crate::presence::new_id()));
        let written = write_private(&next, body.as_bytes()).and_then(|()| std::fs::rename(&next, &path)).and_then(|()| sync_dir(dir));
        if written.is_err() {
            let _ = std::fs::remove_file(&next);
        }
        written.map_err(fail)
    }

    /// Deletes the config file when it holds `key`.
    fn forget(key: &str) -> Result<(), String> {
        let _held = KEY_FILE.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let path = Self::config_path();
        let failed = |e: std::io::Error| format!("Signed out, but this computer still holds the key in {}: {e}. Delete that file.", path.display());
        let kept = match std::fs::read_to_string(&path) {
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            got => got.map_err(failed)?,
        };
        // Another account's key, saved since: not this sign-out's to delete.
        if serde_json::from_str::<Server>(&kept).is_ok_and(|k| k.key != key) {
            return Ok(());
        }
        match std::fs::remove_file(&path) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(failed(e)),
            _ => Ok(()),
        }
    }
}

fn trim_url(url: &str) -> String {
    url.trim().trim_end_matches('/').to_owned()
}

#[cfg(unix)]
fn write_private(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let mut file = std::fs::OpenOptions::new().write(true).create(true).truncate(true).mode(0o600).open(path)?;
    file.write_all(bytes)?;
    file.sync_all()
}

/// Syncs `dir`, so a rename in it outlives a crash.
#[cfg(unix)]
fn sync_dir(dir: &Path) -> std::io::Result<()> {
    std::fs::File::open(dir)?.sync_all()
}

#[cfg(not(unix))]
fn sync_dir(_: &Path) -> std::io::Result<()> {
    Ok(())
}

#[cfg(not(unix))]
fn write_private(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    std::fs::write(path, bytes)
}
