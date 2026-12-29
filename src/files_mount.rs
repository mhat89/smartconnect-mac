//! Keeps the phone's storage mounted under `/Volumes` so Finder lists it in the sidebar, and lets
//! the desktop (the menu-bar app or the CLI) toggle it.
//!
//! The mount itself is the `smartconnect-files` binary: it does the File Station `cmd=1001`
//! handshake through the control socket, probes the phone's NFS exports (built-in storage and, on
//! a phone with one, the SD card) and FUSE-mounts each of them. This module only supervises that
//! process — one child mounts every export — so a verified phone session means the volumes appear
//! on their own, and a dropped session (or an explicit Unmount) takes them away again.
//!
//! `$SMARTCONNECT_FILES_BIN` overrides the binary's path; `SMARTCONNECT_FILES=0` disables the
//! automatic mount.

use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, AtomicU32, Ordering};
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use tokio::process::{Child, Command};
use tracing::{info, warn};

use crate::platform;
use crate::server::Daemon;

const FILES_BIN: &str = "smartconnect-files";
/// How long a stopped mount process gets to unmount cleanly before it is killed.
const STOP_GRACE: Duration = Duration::from_secs(6);
/// How long after spawning a mount we wait for the volume to become live before deciding
/// the process is stuck and restarting it. Matches `fuser`'s own 60 s wait for macFUSE's
/// FSKit extension to start up, plus headroom for the phone handshake.
const MOUNT_STARTUP_GRACE: Duration = Duration::from_secs(65);
/// How long the readability probe may take before a volume counts as not live. Opening the
/// directory is a light FUSE op, but a wedged mount can block it indefinitely, so it is bounded.
const LIVE_PROBE_TIMEOUT: Duration = Duration::from_secs(5);
/// Exponential backoff steps after repeated fast failures / stuck mounts.
const RETRY_BACKOFF_SECS: &[u64] = &[4, 8, 16, 30, 60];
/// launchd label for the macOS mount job. On macOS the mount is submitted to launchd
/// instead of being spawned directly: a process spawned by this daemon inherits
/// SmartConnect.app as its responsible process, and macFUSE's FSKit launch service
/// rejects such bundled clients ("File system extension not enabled") even though
/// the same binary mounts fine from a terminal. A launchd-submitted job has
/// launchd as its responsible process and mounts normally.
#[cfg_attr(not(target_os = "macos"), allow(dead_code))]
const LAUNCHD_LABEL: &str = "app.smartconnect.mac.files-mount";

/// The supervised `smartconnect-files mount` process and the user's latest intent.
#[derive(Default)]
pub struct FilesMount {
    child: Mutex<Option<Child>>,
    /// The user asked to unmount: the supervisor must not remount until the phone reconnects.
    user_unmounted: AtomicBool,
    /// Cached result of the latest `volume_live()` probe so `status()` stays instant.
    live: AtomicBool,
    /// Consecutive supervisor polls whose readability probe failed. A force-restart
    /// needs several in a row: during a heavy copy the probe's directory open can
    /// stall behind the mount's serialized NFS work for longer than the probe timeout
    /// even though the mount is healthy — one failed probe must not kill it mid-copy.
    not_live_polls: AtomicU32,
    /// Consecutive mount attempts that exited fast or never became readable.
    fast_failures: AtomicU32,
    /// Last spawn/exit error line, surfaced to the desktop UI.
    last_error: Mutex<Option<String>>,
    /// When the current child was spawned, so a mount that never becomes a live
    /// volume is restarted instead of being trusted forever.
    started_at: Mutex<Option<Instant>>,
    /// Earliest instant the supervisor may respawn after a failed attempt.
    next_retry_at: Mutex<Option<Instant>>,
    /// macOS only: whether the launchd job was running at the previous poll, so an
    /// exit between polls is reported once (mirrors the `Child` slot on Linux).
    #[cfg(target_os = "macos")]
    launchd_was_running: AtomicBool,
}

impl FilesMount {
    /// The binary to run: `$SMARTCONNECT_FILES_BIN`, else `smartconnect-files` next to the daemon
    /// (an install or the workspace target dir), else the bare name on `$PATH`.
    ///
    /// Deliberately does *not* go through `platform::helper_binary()`, which checks
    /// `$SMARTCONNECT_HELPER_BIN` (meant for `smartconnect-mac-helper`).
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

    /// Persistent log file alongside `smartconnectd.log` and `smartconnect-webcam.log`.
    fn log_path() -> PathBuf {
        let dir = platform::log_dir();
        let _ = std::fs::create_dir_all(&dir);
        dir.join("smartconnect-files.log")
    }

    /// Whether a `smartconnect-files` binary can actually be found (so the UI can explain a
    /// missing install instead of showing an empty volume).
    pub fn available() -> bool {
        let bin = Self::binary();
        if bin.is_absolute() {
            return bin.is_file();
        }
        std::env::var_os("PATH").is_some_and(|paths| std::env::split_paths(&paths).any(|dir| dir.join(&bin).is_file()))
    }

    /// Whether our mount process is still running. Reaps it when it exited on its own and
    /// returns `true` if a previously tracked child just died.
    fn poll_running(&self) -> (bool, bool) {
        #[cfg(target_os = "macos")]
        {
            let pid = launchd_pid();
            let was = self.launchd_was_running.swap(pid.is_some(), Ordering::SeqCst);
            if pid.is_none() {
                let just_exited = was;
                if just_exited {
                    self.live.store(false, Ordering::SeqCst);
                }
                return (false, just_exited);
            }
            return (true, false);
        }
        #[allow(unreachable_code)]
        {
            let mut slot = self.child.lock().unwrap();
        let exited = match slot.as_mut() {
            Some(child) => !matches!(child.try_wait(), Ok(None)),
            None => return (false, false),
        };
            if exited {
                *slot = None;
                self.live.store(false, Ordering::SeqCst);
                return (false, true);
            }
            (true, false)
        }
    }

    fn running(&self) -> bool {
        self.poll_running().0
    }

    /// Async variant of `poll_running` for the supervisor loop: the launchd PID
    /// lookup runs as a timed tokio subprocess, so a hung `launchctl` can no
    /// longer wedge the loop (the sync version blocks the async runtime thread
    /// inside `output()` indefinitely — observed: phantom mounts that never
    /// got restarted). Returns the mount PID when running.
    async fn poll_running_async(&self) -> (Option<u32>, bool) {
        #[cfg(target_os = "macos")]
        {
            let pid = launchd_pid_async().await;
            let was = self.launchd_was_running.swap(pid.is_some(), Ordering::SeqCst);
            if pid.is_none() {
                let just_exited = was;
                if just_exited {
                    self.live.store(false, Ordering::SeqCst);
                }
                return (None, just_exited);
            }
            return (pid, false);
        }
        #[allow(unreachable_code)]
        {
            let mut slot = self.child.lock().unwrap();
            match slot.as_mut() {
                Some(child) => {
                    let pid = child.id();
                    match child.try_wait() {
                        Ok(None) => (pid, false),
                        _ => {
                            *slot = None;
                            self.live.store(false, Ordering::SeqCst);
                            (None, true)
                        }
                    }
                }
                None => (None, false),
            }
        }
    }

    /// The volume paths the running mount recorded for us (`$TMPDIR/smartconnect/files-mounts.json`).
    fn volumes(&self) -> Vec<String> {
        let path = platform::runtime_dir().join("files-mounts.json");
        std::fs::read(&path)
            .ok()
            .and_then(|b| serde_json::from_slice::<Value>(&b).ok())
            .and_then(|v| {
                v.get("volumes")
                    .and_then(Value::as_array)
                    .map(|a| a.iter().filter_map(Value::as_str).map(str::to_owned).collect())
            })
            .unwrap_or_default()
    }

    /// Whether at least one of the volumes the mount recorded is a live, actually readable
    /// macFUSE mount.
    ///
    /// A stuck process can keep running (and hold `/dev/macfuse0` or an FSKit channel) after its
    /// volume has gone: the path still statfs(2)s as `macfuse`, yet every read fails with ENXIO.
    /// Opening the directory tells a working mount apart from the phantom, so a live volume must
    /// both statfs as macFUSE *and* be openable. The probe runs off the async runtime under
    /// `LIVE_PROBE_TIMEOUT`.
    async fn volume_live(&self) -> bool {
        let volumes = self.volumes();
        if volumes.is_empty() {
            return false;
        }
        let probe = tokio::task::spawn_blocking(move || {
            volumes.iter().any(|v| {
                let path = Path::new(v);
                is_macfuse_mount(path) && std::fs::read_dir(path).is_ok()
            })
        });
        matches!(tokio::time::timeout(LIVE_PROBE_TIMEOUT, probe).await, Ok(Ok(true)))
    }

    /// Ask the mount process to unmount cleanly (SIGTERM so its signal handler runs
    /// `diskutil unmount force`), falling back to SIGKILL + explicit `diskutil unmount force`
    /// so macFUSE FSKit never leaves a dead ENXIO phantom mount under `/Volumes`.
    #[allow(unreachable_code)]
    async fn stop_child(&self, force: bool) {
        *self.started_at.lock().unwrap() = None;
        self.live.store(false, Ordering::SeqCst);
        #[cfg(target_os = "macos")]
        {
            let _ = force; // graceful-then-kill on both paths; see below
            let volumes = self.volumes();
            // Graceful first even when `force` is set: SIGKILLing the mount process
            // leaves its FSKit registration wedged (the volume stays in the mount
            // table answering ENXIO, and later mounts at the same path phantom the
            // same way), whereas the SIGTERM handler unmounts cleanly. SIGKILL only
            // if the process ignores the graceful stop past STOP_GRACE below.
            let mut forced_kill = false;
            launchctl_remove();
            let deadline = Instant::now() + STOP_GRACE;
            while launchd_pid().is_some() && Instant::now() < deadline {
                tokio::time::sleep(Duration::from_millis(100)).await;
            }
            if launchd_pid().is_some() {
                forced_kill = true;
                if let Some(pid) = launchd_pid() {
                    signal(pid, libc::SIGKILL);
                }
                launchctl_remove();
                tokio::time::sleep(Duration::from_millis(500)).await;
            }
            self.launchd_was_running.store(false, Ordering::SeqCst);
            if forced_kill {
                for vol in volumes {
                    let mut cmd = Command::new("diskutil");
                    cmd.args(["unmount", "force", &vol])
                        .stdin(Stdio::null())
                        .stdout(Stdio::null())
                        .stderr(Stdio::null());
                    let _ = tokio::time::timeout(Duration::from_secs(5), cmd.status()).await;
                }
            }
            let _ = std::fs::remove_file(platform::runtime_dir().join("files-mounts.json"));
            return;
        }
        let volumes = self.volumes();
        let mut forced_kill = force;
        let child = self.child.lock().unwrap().take();
        if let Some(mut child) = child {
            if let Some(pid) = child.id() {
                signal(pid, if force { libc::SIGKILL } else { libc::SIGTERM });
            }
            if tokio::time::timeout(STOP_GRACE, child.wait()).await.is_err() {
                forced_kill = true;
                let _ = child.start_kill();
                let _ = child.wait().await;
            }
        }
        if forced_kill {
            for vol in volumes {
                let mut cmd = Command::new("diskutil");
                cmd.args(["unmount", "force", &vol])
                    .stdin(Stdio::null())
                    .stdout(Stdio::null())
                    .stderr(Stdio::null());
                let _ = tokio::time::timeout(Duration::from_secs(5), cmd.status()).await;
            }
        }
        let _ = std::fs::remove_file(platform::runtime_dir().join("files-mounts.json"));
    }

    /// Record a failed attempt and schedule the next retry using exponential backoff.
    fn record_failure(&self, reason: Option<String>) {
        let count = self.fast_failures.fetch_add(1, Ordering::SeqCst) + 1;
        let idx = (count as usize).saturating_sub(1).min(RETRY_BACKOFF_SECS.len() - 1);
        let delay = Duration::from_secs(RETRY_BACKOFF_SECS[idx]);
        *self.next_retry_at.lock().unwrap() = Some(Instant::now() + delay);
        *self.started_at.lock().unwrap() = None;
        let err = reason.or_else(last_log_line);
        if let Some(ref msg) = err {
            warn!(attempt = count, retry_in_s = delay.as_secs(), "files: mount failed ({msg})");
        } else {
            warn!(attempt = count, retry_in_s = delay.as_secs(), "files: mount exited before becoming readable");
        }
        *self.last_error.lock().unwrap() = err;
    }

    fn reset_backoff(&self) {
        self.fast_failures.store(0, Ordering::SeqCst);
        *self.next_retry_at.lock().unwrap() = None;
        *self.last_error.lock().unwrap() = None;
    }

    /// Mount/Unmount state for the desktop UI.
    pub fn status(&self) -> Value {
        let running = self.running();
        let volumes = if running { self.volumes() } else { Vec::<String>::new() };
        let live = running && self.live.load(Ordering::SeqCst);
        let mounting = running && !live;
        let last_error = self.last_error.lock().unwrap().clone();
        json!({
            "mounted": running,
            "live": live,
            "mounting": mounting,
            "volumes": volumes,
            "available": Self::available(),
            "userUnmounted": self.user_unmounted.load(Ordering::SeqCst),
            "fastFailures": self.fast_failures.load(Ordering::SeqCst),
            "lastError": last_error,
        })
    }

    /// Start the mount process if it isn't running. `name` is the phone's display name, which the
    /// binary uses as the base volume name.
    #[allow(unreachable_code)]
    fn spawn_mount(&self, name: &str) -> std::io::Result<()> {
        if self.running() {
            return Ok(());
        }
        // Drop the previous run's manifest first: `volume_live` reads it to decide
        // whether the volume is really mounted, so a stale copy must not mask a
        // fresh mount that has not produced a volume yet.
        let _ = std::fs::remove_file(platform::runtime_dir().join("files-mounts.json"));
        #[cfg(target_os = "macos")]
        {
            // Submit to launchd so the mount process is not a descendant of this
            // bundled daemon (see LAUNCHD_LABEL). A stale job record from a previous
            // daemon run is removed first.
            let bin = Self::binary();
            let log_path = Self::log_path();
            launchctl_remove();
            // `SMARTCONNECT_FILES_DEBUG=1` on the daemon turns on the mount helper's
            // debug logging (per-FUSE-op traces in smartconnect-files.log) — the only
            // way to see which operation a failing client (e.g. Finder) issued.
            let debug_args: &[&str] = if std::env::var("SMARTCONNECT_FILES_DEBUG").is_ok_and(|v| v == "1") {
                &["--debug"]
            } else {
                &[]
            };
            let out = std::process::Command::new("launchctl")
                .args(["submit", "-l", LAUNCHD_LABEL, "-o"])
                .arg(&log_path)
                .arg("-e")
                .arg(&log_path)
                .arg("--")
                .arg(&bin)
                .args(debug_args)
                .args(["mount", "--volname", name])
                .stdin(Stdio::null())
                .output()
                .map_err(|e| {
                    std::io::Error::new(e.kind(), format!("launchctl submit {}: {e}", bin.display()))
                })?;
            if !out.status.success() {
                return Err(std::io::Error::new(
                    std::io::ErrorKind::Other,
                    format!(
                        "launchctl submit failed: {}",
                        String::from_utf8_lossy(&out.stderr).trim()
                    ),
                ));
            }
            info!(
                pid = launchd_pid().unwrap_or_default(),
                bin = %bin.display(),
                volume = name,
                log = %log_path.display(),
                "files: mounting the phone's storage (launchd job)"
            );
            self.live.store(false, Ordering::SeqCst);
            *self.started_at.lock().unwrap() = Some(Instant::now());
            // So an instantly-failing job is seen as an exit by the next poll.
            self.launchd_was_running.store(true, Ordering::SeqCst);
            return Ok(());
        }
        let bin = Self::binary();
        let log_path = Self::log_path();
        let log = std::fs::OpenOptions::new().create(true).append(true).open(&log_path)?;
        let mut cmd = Command::new(&bin);
        if std::env::var("SMARTCONNECT_FILES_DEBUG").is_ok_and(|v| v == "1") {
            cmd.arg("--debug");
        }
        cmd.arg("mount")
            .arg("--volname")
            .arg(name)
            .stdin(Stdio::null())
            .stdout(log.try_clone()?)
            .stderr(log)
            .kill_on_drop(true);
        let child = cmd.spawn().map_err(|e| {
            let hint = if e.kind() == std::io::ErrorKind::NotFound {
                " (not next to smartconnectd or on PATH; set SMARTCONNECT_FILES_BIN)".to_owned()
            } else {
                String::new()
            };
            std::io::Error::new(e.kind(), format!("{}: {e}{hint}", bin.display()))
        })?;
        info!(
            pid = child.id().unwrap_or_default(),
            bin = %bin.display(),
            volume = name,
            log = %log_path.display(),
            "files: mounting the phone's storage"
        );
        self.live.store(false, Ordering::SeqCst);
        *self.started_at.lock().unwrap() = Some(Instant::now());
        *self.child.lock().unwrap() = Some(child);
        Ok(())
    }

    /// Mount now (the app's Mount button). Clears any earlier manual unmount and backoff.
    pub fn mount(&self, name: &str) -> Value {
        self.user_unmounted.store(false, Ordering::SeqCst);
        self.reset_backoff();
        let mut message = "mounting".to_owned();
        let mut ok = true;
        if !self.running()
            && let Err(e) = self.spawn_mount(name)
        {
            ok = false;
            message = format!("can't start {FILES_BIN}: {e}");
            self.record_failure(Some(message.clone()));
        }
        with_result(self.status(), ok, &message)
    }

    /// Unmount now (the app's Unmount button): stop the process and remember not to remount it
    /// until the phone reconnects.
    pub fn unmount(&self) -> Value {
        self.user_unmounted.store(true, Ordering::SeqCst);
        self.reset_backoff();
        *self.started_at.lock().unwrap() = None;
        self.live.store(false, Ordering::SeqCst);
        if let Some(mut child) = self.child.lock().unwrap().take() {
            // SIGTERM first: the mount session unmounts its volumes and exits on its own.
            if let Some(pid) = child.id() {
                signal(pid, libc::SIGTERM);
            }
            tokio::spawn(async move {
                if tokio::time::timeout(STOP_GRACE, child.wait()).await.is_err() {
                    let _ = child.start_kill();
                    let _ = child.wait().await;
                }
            });
        }
        #[cfg(target_os = "macos")]
        {
            // No Child handle in launchd mode: removing the job SIGTERMs the mount,
            // whose handler unmounts cleanly.
            launchctl_remove();
            self.launchd_was_running.store(false, Ordering::SeqCst);
        }
        let _ = std::fs::remove_file(platform::runtime_dir().join("files-mounts.json"));
        with_result(self.status(), true, "unmounting")
    }

    /// Stops the mount process (daemon shutdown or phone disconnect), waiting briefly for a clean
    /// unmount.
    pub async fn stop(&self) {
        self.stop_child(false).await;
    }

    /// Mounts once a phone session is verified and takes the volumes away when it drops. An
    /// explicit Unmount from the desktop is honoured until the next connection.
    pub async fn supervise(self: std::sync::Arc<Self>, daemon: std::sync::Arc<Daemon>) {
        if std::env::var("SMARTCONNECT_FILES").is_ok_and(|v| v == "0") {
            info!("files: automatic mount disabled by SMARTCONNECT_FILES=0");
            return;
        }
        let mut was_connected = false;
        // (sampled_at, cpu_seconds) for the spin watchdog below.
        let mut cpu_sample: Option<(Instant, f64)> = None;
        loop {
            let connected = daemon.is_connected();
            if connected && !was_connected {
                self.user_unmounted.store(false, Ordering::SeqCst);
                self.reset_backoff();
                info!("files: phone connected; mounting its storage");
            } else if !connected && was_connected {
                self.reset_backoff();
                if self.running() {
                    info!("files: phone disconnected; unmounting its storage");
                    self.stop().await;
                } else {
                    self.live.store(false, Ordering::SeqCst);
                }
            }
            was_connected = connected;

            if connected && !self.user_unmounted.load(Ordering::SeqCst) {
                let (mount_pid, just_exited) = self.poll_running_async().await;
                let running = mount_pid.is_some();
                if just_exited {
                    cpu_sample = None;
                    let lived_long = self
                        .started_at
                        .lock()
                        .unwrap()
                        .is_some_and(|t| t.elapsed() > MOUNT_STARTUP_GRACE);
                    if lived_long {
                        // A healthy mount that exited late gets a quick clean restart.
                        self.reset_backoff();
                    } else {
                        self.record_failure(None);
                    }
                }

                let mut restart = !running;
                if running {
                    let is_live = self.volume_live().await;
                    self.live.store(is_live, Ordering::SeqCst);
                    if is_live {
                        self.not_live_polls.store(0, Ordering::SeqCst);
                        cpu_sample = None;
                        // Reset backoff once a mount is confirmed readable.
                        if self.fast_failures.load(Ordering::SeqCst) > 0
                            || self.last_error.lock().unwrap().is_some()
                        {
                            self.reset_backoff();
                        }
                    } else {
                        let fails = self.not_live_polls.fetch_add(1, Ordering::SeqCst) + 1;
                        // Spin watchdog: a phantom mount burns a full core in its
                        // dead-channel retry loop while every probe fails. Detect
                        // CPU time advancing at ~real-time over a >=10 s window and
                        // restart immediately instead of waiting out the grace.
                        let mut spinning = false;
                        if let Some(pid) = mount_pid {
                            if let Some(cpu) = process_cpu_seconds(pid) {
                                let now = Instant::now();
                                match cpu_sample {
                                    Some((t0, c0)) if now.duration_since(t0) >= Duration::from_secs(10) => {
                                        let wall = now.duration_since(t0).as_secs_f64();
                                        spinning = wall > 0.0 && (cpu - c0) / wall > 0.75;
                                        cpu_sample = Some((now, cpu));
                                    }
                                    Some(_) => {}
                                    None => cpu_sample = Some((now, cpu)),
                                }
                            }
                        }
                        let started_elapsed = self
                            .started_at
                            .lock()
                            .unwrap()
                            .map(|t| t.elapsed())
                            .unwrap_or_default();
                        let stuck = (started_elapsed > MOUNT_STARTUP_GRACE && fails >= 3)
                            || (spinning && started_elapsed > Duration::from_secs(20));
                        if stuck {
                            self.not_live_polls.store(0, Ordering::SeqCst);
                            cpu_sample = None;
                            if spinning {
                                warn!("files: mount process is spinning (unreadable volume, burning CPU); restarting it");
                            } else {
                                warn!("files: mount is running but its volume is not readable; restarting it");
                            }
                            self.stop_child(true).await;
                            self.record_failure(Some(
                                "mount started but its volume was not readable (check macFUSE extension)".to_owned(),
                            ));
                            restart = true;
                        }
                    }
                }

                if restart {
                    let waiting = self
                        .next_retry_at
                        .lock()
                        .unwrap()
                        .is_some_and(|until| Instant::now() < until);
                    if !waiting {
                        let name = daemon.phone_name();
                        if let Err(e) = self.spawn_mount(&name) {
                            self.record_failure(Some(format!("can't start {FILES_BIN}: {e}")));
                        }
                    }
                }
            }
            tokio::time::sleep(Duration::from_secs(2)).await;
        }
    }
}

/// Add `ok`/`message` to a status object for the control socket's replies.
fn with_result(mut status: Value, ok: bool, message: &str) -> Value {
    if let Value::Object(ref mut map) = status {
        map.insert("ok".into(), json!(ok));
        map.insert("message".into(), json!(message));
    }
    status
}

/// Read the last meaningful line from `smartconnect-files.log` for UI error hints.
fn last_log_line() -> Option<String> {
    let text = std::fs::read_to_string(FilesMount::log_path()).ok()?;
    text.lines()
        .rev()
        .map(str::trim)
        .find(|line| !line.is_empty())
        .map(|line| {
            let max = 220;
            if line.chars().count() > max {
                line.chars().take(max).collect::<String>() + "…"
            } else {
                line.to_owned()
            }
        })
}

/// PID of the launchd mount job (`app.smartconnect.mac.files-mount`), if it is running.
#[cfg(target_os = "macos")]
fn launchd_pid() -> Option<u32> {
    let out = std::process::Command::new("launchctl")
        .args(["list", LAUNCHD_LABEL])
        .stdin(Stdio::null())
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&out.stdout);
    for line in text.lines() {
        if let Some(rest) = line.trim().strip_prefix("\"PID\"") {
            let digits: String = rest.chars().filter(|c| c.is_ascii_digit()).collect();
            return digits.parse().ok();
        }
    }
    None
}

/// Async `launchd_pid` with a 2 s bound (kills the subprocess on timeout).
#[cfg(target_os = "macos")]
async fn launchd_pid_async() -> Option<u32> {
    let mut cmd = tokio::process::Command::new("launchctl");
    cmd.args(["list", LAUNCHD_LABEL])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    let out = tokio::time::timeout(Duration::from_secs(2), cmd.output()).await.ok()?.ok()?;
    if !out.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&out.stdout);
    for line in text.lines() {
        if let Some(rest) = line.trim().strip_prefix("\"PID\"") {
            let digits: String = rest.chars().filter(|c| c.is_ascii_digit()).collect();
            return digits.parse().ok();
        }
    }
    None
}

/// Total CPU seconds for `pid` from `ps -o time=` (`[[dd-]hh:]mm:ss.cc`), if running.
fn process_cpu_seconds(pid: u32) -> Option<f64> {
    let out = std::process::Command::new("/bin/ps")
        .args(["-o", "time=", "-p", &pid.to_string()])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    parse_ps_time(&String::from_utf8_lossy(&out.stdout))
}

/// Parses ps(1) TIME output (`mm:ss.cc`, `hh:mm:ss`, or `dd-hh:mm:ss.cc`) into seconds.
fn parse_ps_time(text: &str) -> Option<f64> {
    let text = text.trim();
    if text.is_empty() {
        return None;
    }
    let (days, rest) = match text.split_once('-') {
        Some((d, r)) => (d.parse::<f64>().ok()?, r),
        None => (0.0, text),
    };
    let mut parts = rest.split(':');
    let (h, m, s) = match (parts.next(), parts.next(), parts.next(), parts.next()) {
        (Some(a), Some(b), Some(c), None) => (a.parse::<f64>().ok()?, b.parse::<f64>().ok()?, c.parse::<f64>().ok()?),
        (Some(a), Some(b), None, None) => (0.0, a.parse::<f64>().ok()?, b.parse::<f64>().ok()?),
        _ => return None,
    };
    Some(days * 86400.0 + h * 3600.0 + m * 60.0 + s)
}

/// Remove the launchd mount job (SIGTERM to the mount process), ignoring errors.
#[cfg(target_os = "macos")]
fn launchctl_remove() {
    let _ = std::process::Command::new("launchctl")
        .args(["remove", LAUNCHD_LABEL])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .status();
}

fn signal(pid: u32, sig: libc::c_int) {
    if let Ok(pid) = libc::pid_t::try_from(pid) {
        // SAFETY: kill(2) on a child we spawned.
        unsafe { libc::kill(pid, sig) };
    }
}

/// Whether `path` is currently mounted as a macFUSE volume.
///
/// A directory that merely sits at the same path is not a mount: after a stuck
/// mount the process can still hold `/dev/macfuse0` or an FSKit channel while the
/// volume is gone from the mount table. `statfs(2)` reports the filesystem
/// actually backing the path, so its type tells a live mount (macfuse) apart from
/// the underlying disk (apfs).
#[cfg(target_os = "macos")]
fn is_macfuse_mount(path: &Path) -> bool {
    use std::os::unix::ffi::OsStrExt;
    let Ok(cpath) = std::ffi::CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    // SAFETY: statfs(2) fills `st` from a valid NUL-terminated path.
    let mut st: libc::statfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statfs(cpath.as_ptr(), &mut st) } != 0 {
        return false;
    }
    // SAFETY: f_fstypename is a NUL-terminated C string inside `st`.
    let fstype = unsafe { std::ffi::CStr::from_ptr(st.f_fstypename.as_ptr()) };
    let bytes = fstype.to_bytes();
    bytes.starts_with(b"macfuse") || bytes.starts_with(b"osxfuse")
}

/// Linux has no `f_fstypename`; the FUSE superblock magic tells a live `fuser` mount
/// apart from the underlying filesystem.
#[cfg(not(target_os = "macos"))]
fn is_macfuse_mount(path: &Path) -> bool {
    use std::os::unix::ffi::OsStrExt;
    const FUSE_SUPER_MAGIC: libc::c_long = 0x6573_5546;
    let Ok(cpath) = std::ffi::CString::new(path.as_os_str().as_bytes()) else {
        return false;
    };
    // SAFETY: statfs(2) fills `st` from a valid NUL-terminated path.
    let mut st: libc::statfs = unsafe { std::mem::zeroed() };
    if unsafe { libc::statfs(cpath.as_ptr(), &mut st) } != 0 {
        return false;
    }
    st.f_type == FUSE_SUPER_MAGIC
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn backoff_resets_and_grows() {
        let fm = FilesMount::default();
        assert_eq!(fm.fast_failures.load(Ordering::SeqCst), 0);
        fm.record_failure(Some("boom".into()));
        assert_eq!(fm.fast_failures.load(Ordering::SeqCst), 1);
        assert!(fm.next_retry_at.lock().unwrap().is_some());
        assert_eq!(fm.last_error.lock().unwrap().as_deref(), Some("boom"));
        fm.reset_backoff();
        assert_eq!(fm.fast_failures.load(Ordering::SeqCst), 0);
        assert!(fm.next_retry_at.lock().unwrap().is_none());
        assert!(fm.last_error.lock().unwrap().is_none());
    }

    #[test]
    fn ps_time_parses_all_shapes() {
        assert_eq!(parse_ps_time("0:00.00"), Some(0.0));
        assert_eq!(parse_ps_time("5:10.49"), Some(310.49));
        assert_eq!(parse_ps_time("01:41:31"), Some(6091.0));
        assert_eq!(parse_ps_time("2-03:04:05.25"), Some(2.0 * 86400.0 + 3.0 * 3600.0 + 4.0 * 60.0 + 5.25));
        assert_eq!(parse_ps_time(""), None);
        assert_eq!(parse_ps_time("garbage"), None);
    }
}
