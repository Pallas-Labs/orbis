//! The config file: which Orbis this device signs in to and its device key, at
//! `$XDG_CONFIG_HOME/orbis-rune/config.json`, readable by this user alone. `ORBIS_URL` and
//! `ORBIS_KEY` stand in for it. The app keeps and forgets the key through [`Keys`], which each
//! [`super::Service`] names, so only a live window touches the file.

#[cfg(test)]
use std::cell::RefCell;
use std::path::PathBuf;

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
            Keys::Memory => {
                super::fixture::keep_key(Some(server.clone()));
                Ok(())
            }
        }
    }

    /// Forgets the kept key. Off the UI thread: call it through `App::spawn`.
    pub fn forget(self) -> Result<(), String> {
        match self {
            Keys::File => Server::forget(),
            Keys::Nowhere => Ok(()),
            #[cfg(test)]
            Keys::Memory => {
                super::fixture::keep_key(None);
                Ok(())
            }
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
    /// new file beside the old and renames it over, so a crash leaves the old key or the new,
    /// never an empty file.
    fn save(&self) -> Result<(), String> {
        let path = Self::config_path();
        let fail = |e: std::io::Error| format!("Couldn't save the key to {}: {e}", path.display());
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir).map_err(fail)?;
        }
        let body = serde_json::to_string_pretty(self).unwrap_or_default();
        let next = path.with_extension("json.new");
        write_private(&next, body.as_bytes()).and_then(|()| std::fs::rename(&next, &path)).map_err(fail)
    }

    /// Deletes the config file.
    fn forget() -> Result<(), String> {
        let path = Self::config_path();
        match std::fs::remove_file(&path) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => Err(format!("Signed out, but this computer still holds the key in {}: {e}. Delete that file.", path.display())),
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

#[cfg(not(unix))]
fn write_private(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    std::fs::write(path, bytes)
}
