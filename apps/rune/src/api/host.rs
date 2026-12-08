//! What the app reads about the computer it runs on: the kernel release for the playback report,
//! and the time zone the system keeps.

/// The system's version, at most 64 characters: the kernel release on Linux.
pub fn os_release() -> String {
    let release = std::fs::read_to_string("/proc/sys/kernel/osrelease").unwrap_or_default();
    let release = release.trim();
    if release.is_empty() { "unknown".to_owned() } else { release.chars().take(64).collect() }
}

/// `$TZ` when it is set, else where `/etc/localtime` links, as `(tz, link)` for
/// [`crate::clock`] to read an IANA name from.
pub fn system_zone() -> (Option<String>, Option<std::path::PathBuf>) {
    (std::env::var("TZ").ok(), std::fs::read_link("/etc/localtime").ok())
}
