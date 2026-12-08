//! The config file: which Orbis this device signs in to and its device key, at
//! `$XDG_CONFIG_HOME/orbis-rune/config.json`, readable by this user alone. `ORBIS_URL` and
//! `ORBIS_KEY` stand in for it.

#[cfg(test)]
use std::cell::RefCell;
use std::path::PathBuf;

use super::Server;

#[cfg(test)]
thread_local! {
    static CONFIG_HERE: RefCell<Option<PathBuf>> = const { RefCell::new(None) };
}

/// Points this test thread's config file at `path`, so tests never touch a real one.
#[cfg(test)]
pub fn config_here(path: PathBuf) {
    CONFIG_HERE.set(Some(path));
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

    /// `$XDG_CONFIG_HOME/orbis-rune/config.json`, else under `~/.config`. A test's own file when
    /// it set one ([`config_here`]).
    pub fn config_path() -> PathBuf {
        #[cfg(test)]
        if let Some(path) = CONFIG_HERE.with_borrow(Clone::clone) {
            return path;
        }
        let base = std::env::var_os("XDG_CONFIG_HOME").map(PathBuf::from).or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".config")));
        base.unwrap_or_default().join("orbis-rune").join("config.json")
    }

    /// Writes this server and key to the config file, readable by this user alone.
    pub fn save(&self) -> Result<(), String> {
        let path = Self::config_path();
        let fail = |e: std::io::Error| format!("Couldn't save the key to {}: {e}", path.display());
        if let Some(dir) = path.parent() {
            std::fs::create_dir_all(dir).map_err(fail)?;
        }
        let body = serde_json::to_string_pretty(self).unwrap_or_default();
        write_private(&path, body.as_bytes()).map_err(fail)
    }

    /// Forgets the saved key.
    pub fn forget() {
        let _ = std::fs::remove_file(Self::config_path());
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
    file.write_all(bytes)
}

#[cfg(not(unix))]
fn write_private(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    std::fs::write(path, bytes)
}
