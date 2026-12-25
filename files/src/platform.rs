//! Platform paths and small OS helpers.
//!
//! macOS uses the standard Library locations:
//! - state:   `~/Library/Application Support/SmartConnect`
//! - cache:   `~/Library/Caches/SmartConnect`
//! - runtime: `$TMPDIR/smartconnect`
//! - logs:    `~/Library/Logs/SmartConnect`
//!
//! Linux keeps the XDG layout the upstream project uses.

use std::path::PathBuf;

pub const APP_DIR_NAME: &str = "SmartConnect";

#[cfg(target_os = "macos")]
pub fn state_dir() -> PathBuf {
    home().join("Library/Application Support").join(APP_DIR_NAME)
}

#[cfg(target_os = "linux")]
pub fn state_dir() -> PathBuf {
    std::env::var_os("XDG_DATA_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".local/share")))
        .unwrap_or_else(|| PathBuf::from("."))
        .join("smartconnect-linux")
}

#[cfg(target_os = "macos")]
pub fn cache_dir() -> PathBuf {
    home().join("Library/Caches").join(APP_DIR_NAME)
}

#[cfg(target_os = "linux")]
pub fn cache_dir() -> PathBuf {
    std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("HOME").map(|h| PathBuf::from(h).join(".cache")))
        .unwrap_or_else(|| std::env::temp_dir())
        .join("smartconnect-linux")
}

#[cfg(target_os = "macos")]
pub fn runtime_dir() -> PathBuf {
    // `$TMPDIR` is already private to the user on macOS. Keep our own subdirectory so a stale
    // socket from a crashed daemon is easy to identify and remove.
    let base = std::env::var_os("TMPDIR").map(PathBuf::from).unwrap_or_else(std::env::temp_dir);
    let dir = base.join("smartconnect");
    let _ = std::fs::create_dir_all(&dir);
    dir
}

#[cfg(target_os = "linux")]
pub fn runtime_dir() -> PathBuf {
    std::env::var_os("XDG_RUNTIME_DIR").map(PathBuf::from).unwrap_or_else(std::env::temp_dir)
}

#[cfg(target_os = "macos")]
pub fn log_dir() -> PathBuf {
    home().join("Library/Logs").join(APP_DIR_NAME)
}

#[cfg(target_os = "linux")]
pub fn log_dir() -> PathBuf {
    state_dir().join("logs")
}

/// The daemon's local control socket (newline-delimited JSON commands).
pub fn control_socket() -> PathBuf {
    #[cfg(target_os = "macos")]
    {
        state_dir().join("control.sock")
    }
    #[cfg(target_os = "linux")]
    {
        runtime_dir().join("smartconnectd.sock")
    }
}

fn home() -> PathBuf {
    std::env::var_os("HOME").map(PathBuf::from).unwrap_or_else(|| PathBuf::from("."))
}