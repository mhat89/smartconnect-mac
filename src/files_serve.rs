//! Supervises `smartconnect-files serve`: the PC→phone direction, where this Mac exports
//! a folder over NFSv3 (mutual TLS) and the phone browses/downloads it (Smart Connect
//! Files tab / Share Hub). The daemon only spawns and watches the process; the phone's
//! `cmd=1001 type:0` handshakes are answered by the serve process's responder over the
//! control socket (see `files/src/responder.rs` and `docs/protocol/file-exchange.md`).
//!
//! `$SMARTCONNECT_FILES_BIN` overrides the binary (same convention as the mount helper).

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Mutex;
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use tracing::{info, warn};

use crate::platform;

const FILES_BIN: &str = "smartconnect-files";
/// How long a stopped serve process gets to exit cleanly before SIGKILL.
const STOP_GRACE: Duration = Duration::from_secs(6);
/// Minimum gap between auto-restarts of an unexpectedly exited serve process.
const RETRY_DELAY: Duration = Duration::from_secs(3);

#[derive(Clone)]
struct ServeConfig {
    dir: PathBuf,
    label: String,
    read_only: bool,
}

/// The supervised `smartconnect-files serve` process and its current configuration.
#[derive(Default)]
pub struct FilesServe {
    child: Mutex<Option<std::process::Child>>,
    /// Set while sharing is enabled; cleared by `stop`.
    config: Mutex<Option<ServeConfig>>,
    /// Last spawn/exit error line, surfaced to the desktop UI.
    last_error: Mutex<Option<String>>,
    /// When the last spawn attempt happened (auto-restart throttle).
    last_spawn: Mutex<Option<Instant>>,
}

impl FilesServe {
    fn binary() -> PathBuf {
        if let Some(p) = std::env::var_os("SMARTCONNECT_FILES_BIN").filter(|p| !p.is_empty()) {
            return PathBuf::from(p);
        }
        std::env::current_exe()
            .ok()
            .and_then(|exe| exe.parent().map(|dir| dir.join(FILES_BIN)))
            .filter(|p| p.is_file())
            .unwrap_or_else(|| PathBuf::from(FILES_BIN))
    }

    fn log_path() -> PathBuf {
        let dir = platform::log_dir();
        let _ = std::fs::create_dir_all(&dir);
        dir.join("smartconnect-serve.log")
    }

    /// Whether the serve process is currently running (reaps it if it exited).
    fn running(&self) -> bool {
        let mut slot = self.child.lock().unwrap();
        match slot.as_mut() {
            Some(child) => match child.try_wait() {
                Ok(None) => true,
                other => {
                    if let Ok(Some(status)) = other {
                        let msg = format!("serve exited ({status})");
                        *self.last_error.lock().unwrap() = Some(msg.clone());
                        warn!("files-serve: {msg}");
                    }
                    *slot = None;
                    false
                }
            },
            None => false,
        }
    }

    /// Spawn (or keep) the serve process for `cfg`. Synchronous, like the mount spawner.
    fn spawn(&self, cfg: &ServeConfig) -> std::io::Result<()> {
        if self.running() {
            return Ok(());
        }
        let bin = Self::binary();
        let log_path = Self::log_path();
        let log = std::fs::OpenOptions::new().create(true).append(true).open(&log_path)?;
        let mut cmd = std::process::Command::new(&bin);
        cmd.arg("serve")
            .arg("--sharedir")
            .arg(&cfg.dir)
            .arg("--label")
            .arg(&cfg.label)
            .arg("--port")
            .arg("0")
            .stdin(Stdio::null())
            .stdout(log.try_clone()?)
            .stderr(log);
        if cfg.read_only {
            cmd.arg("--read-only");
        }
        let child = cmd.spawn().map_err(|e| {
            std::io::Error::new(e.kind(), format!("{}: {e}", bin.display()))
        })?;
        info!(
            pid = child.id(),
            dir = %cfg.dir.display(),
            label = %cfg.label,
            read_only = cfg.read_only,
            "files-serve: sharing folder to the phone"
        );
        *self.last_spawn.lock().unwrap() = Some(Instant::now());
        *self.child.lock().unwrap() = Some(child);
        Ok(())
    }

    fn stop_child(&self) {
        let child = self.child.lock().unwrap().take();
        if let Some(mut child) = child {
            let pid = child.id() as libc::pid_t;
            // SAFETY: pid of our own spawned child.
            unsafe { libc::kill(pid, libc::SIGTERM) };
            let deadline = Instant::now() + STOP_GRACE;
            loop {
                match child.try_wait() {
                    Ok(Some(_)) => break,
                    Ok(None) if Instant::now() < deadline => std::thread::sleep(Duration::from_millis(100)),
                    _ => {
                        let _ = child.kill();
                        let _ = child.wait();
                        break;
                    }
                }
            }
        }
    }

    /// Enable sharing `dir` under `label` (defaults to the folder name, `/`-prefixed).
    pub fn start(&self, dir: &Path, label: &str, read_only: bool) -> Value {
        if !dir.is_dir() {
            return json!({ "ok": false, "message": format!("share folder does not exist: {}", dir.display()) });
        }
        let label = label.trim();
        let label = if label.is_empty() {
            format!("/{}", dir.file_name().map_or("share".into(), |n| n.to_string_lossy()))
        } else if label.starts_with('/') {
            label.to_owned()
        } else {
            format!("/{label}")
        };
        let cfg = ServeConfig { dir: dir.to_path_buf(), label, read_only };
        *self.config.lock().unwrap() = Some(cfg.clone());
        match self.spawn(&cfg) {
            Ok(()) => {
                let mut st = self.status();
                st["ok"] = json!(true);
                st["message"] = json!("sharing folder to the phone");
                st
            }
            Err(e) => {
                let msg = format!("can't start {FILES_BIN} serve: {e}");
                *self.last_error.lock().unwrap() = Some(msg.clone());
                json!({ "ok": false, "message": msg })
            }
        }
    }

    /// Stop sharing (the phone loses the mount until serve is started again).
    pub fn stop(&self) -> Value {
        *self.config.lock().unwrap() = None;
        self.stop_child();
        let mut st = self.status();
        st["ok"] = json!(true);
        st["message"] = json!("sharing stopped");
        st
    }

    /// Current state for the desktop UI / control socket.
    pub fn status(&self) -> Value {
        let cfg = self.config.lock().unwrap().clone();
        let running = cfg.is_some() && self.running();
        json!({
            "ok": true,
            "enabled": cfg.is_some(),
            "running": running,
            "available": Self::binary().exists() || Path::new(FILES_BIN).exists(),
            "dir": cfg.as_ref().map(|c| c.dir.display().to_string()),
            "label": cfg.as_ref().map(|c| c.label.clone()),
            "readOnly": cfg.map(|c| c.read_only),
            "lastError": self.last_error.lock().unwrap().clone(),
        })
    }

    /// Whether a `smartconnect-files` binary can be found (same rule as the mount helper).
    pub fn available() -> bool {
        let bin = Self::binary();
        if bin.is_absolute() {
            return bin.is_file();
        }
        std::env::var_os("PATH").is_some_and(|paths| {
            std::env::split_paths(&paths).any(|dir| dir.join(&bin).is_file())
        })
    }

    /// Keep the serve process alive while enabled: respawn it after an unexpected exit
    /// (e.g. its responder lost the daemon control connection during a daemon restart
    /// in the same process tree is impossible — this runs inside the daemon, so an exit
    /// here means the helper itself failed; the throttle keeps a broken binary from
    /// crash-looping).
    pub async fn supervise(self: std::sync::Arc<Self>) {
        loop {
            let cfg = self.config.lock().unwrap().clone();
            if let Some(cfg) = cfg {
                let throttled = self.last_spawn.lock().unwrap().is_some_and(|t| t.elapsed() < RETRY_DELAY);
                if !self.running() && !throttled {
                    if let Err(e) = self.spawn(&cfg) {
                        let msg = format!("can't start {FILES_BIN} serve: {e}");
                        *self.last_error.lock().unwrap() = Some(msg);
                        *self.last_spawn.lock().unwrap() = Some(Instant::now());
                    }
                }
            }
            tokio::time::sleep(Duration::from_secs(2)).await;
        }
    }
}
