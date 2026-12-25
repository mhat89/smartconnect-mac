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
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use serde_json::{Value, json};
use tokio::process::{Child, Command};
use tracing::{info, warn};

use crate::platform;
use crate::server::Daemon;

const FILES_BIN: &str = "smartconnect-files";
/// How long a stopped mount process gets to unmount cleanly before it is killed.
const STOP_GRACE: Duration = Duration::from_secs(5);
/// How long after spawning a mount we wait for the volume to appear on the mount
/// table before deciding the process is stuck and restarting it. Covers the
/// handshake plus the FUSE round trips that precede the first mounted volume.
const MOUNT_STARTUP_GRACE: Duration = Duration::from_secs(25);
/// How long the readability probe may take before a volume counts as not live. Opening the
/// directory is a light FUSE op, but a wedged mount can block it indefinitely, so it is bounded.
const LIVE_PROBE_TIMEOUT: Duration = Duration::from_secs(5);

/// The supervised `smartconnect-files mount` process and the user's latest intent.
#[derive(Default)]
pub struct FilesMount {
    child: Mutex<Option<Child>>,
    /// The user asked to unmount: the supervisor must not remount until the phone reconnects.
    user_unmounted: AtomicBool,
    /// When the current child was spawned, so a mount that never becomes a live
    /// volume is restarted instead of being trusted forever.
    started_at: Mutex<Option<Instant>>,
}

impl FilesMount {
    /// The binary to run: `$SMARTCONNECT_FILES_BIN`, else `smartconnect-files` next to the daemon
    /// (an install or the workspace target dir), else the bare name on `$PATH`.
    fn binary() -> PathBuf {
        if let Some(p) = std::env::var_os("SMARTCONNECT_FILES_BIN").filter(|p| !p.is_empty()) {
            return PathBuf::from(p);
        }
        platform::helper_binary(FILES_BIN)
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

    /// Whether our mount process is still running. Reaps it when it exited on its own.
    fn running(&self) -> bool {
        let mut slot = self.child.lock().unwrap();
        let exited = match slot.as_mut() {
            Some(child) => !matches!(child.try_wait(), Ok(None)),
            None => return false,
        };
        if exited {
            *slot = None;
            return false;
        }
        true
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
    /// A stuck process can keep running (and hold `/dev/macfuse0`) after its volume has gone:
    /// the path still statfs(2)s as `macfuse` — the mount table entry survives — yet every read
    /// fails with ENXIO. That phantom volume shows in Finder and in `files_status`, but nothing
    /// can be listed from it. Opening the directory is what tells a working mount apart from the
    /// phantom, so a live volume must both statfs as macFUSE *and* be openable. The probe can
    /// block on a wedged mount, so it runs off the async runtime under `LIVE_PROBE_TIMEOUT`.
    async fn volume_live(&self) -> bool {
        let volumes = self.volumes();
        let probe = tokio::task::spawn_blocking(move || {
            volumes.iter().any(|v| {
                let path = Path::new(v);
                is_macfuse_mount(path) && std::fs::read_dir(path).is_ok()
            })
        });
        matches!(tokio::time::timeout(LIVE_PROBE_TIMEOUT, probe).await, Ok(Ok(true)))
    }

    /// Kill a mount process that is running but not backing a readable volume, and wait for it to
    /// exit. SIGKILL because a process stuck on the macFUSE device often ignores SIGTERM. Waiting
    /// matters: mounting again before the kernel releases `/dev/macfuseN` just produces another
    /// phantom volume, which is why a quick SIGKILL-then-remount loop never recovered.
    async fn kill_stuck(&self) {
        *self.started_at.lock().unwrap() = None;
        let child = self.child.lock().unwrap().take();
        if let Some(mut child) = child {
            if let Some(pid) = child.id() {
                signal(pid, libc::SIGKILL);
            }
            if tokio::time::timeout(STOP_GRACE, child.wait()).await.is_err() {
                let _ = child.start_kill();
                let _ = child.wait().await;
            }
        }
    }

    /// Mount/Unmount state for the desktop UI.
    pub fn status(&self) -> Value {
        let running = self.running();
        json!({
            "mounted": running,
            "volumes": if running { self.volumes() } else { Vec::<String>::new() },
            "available": Self::available(),
        })
    }

    /// Start the mount process if it isn't running. `name` is the phone's display name, which the
    /// binary uses as the base volume name.
    fn spawn_mount(&self, name: &str) -> std::io::Result<()> {
        if self.running() {
            return Ok(());
        }
        // Drop the previous run's manifest first: `volume_live` reads it to decide
        // whether the volume is really mounted, so a stale copy must not mask a
        // fresh mount that has not produced a volume yet.
        let _ = std::fs::remove_file(platform::runtime_dir().join("files-mounts.json"));
        let bin = Self::binary();
        let log_path = platform::runtime_dir().join("smartconnect-files.log");
        let log = std::fs::OpenOptions::new().create(true).append(true).open(&log_path)?;
        let mut cmd = Command::new(&bin);
        cmd.arg("mount")
            .arg("--volname")
            .arg(name)
            .stdin(Stdio::null())
            .stdout(log.try_clone()?)
            .stderr(log)
            .kill_on_drop(true);
        let child = cmd.spawn().map_err(|e| {
            let hint = if e.kind() == std::io::ErrorKind::NotFound {
                format!(" (not next to smartconnectd or on PATH; set SMARTCONNECT_FILES_BIN)")
            } else {
                String::new()
            };
            std::io::Error::new(e.kind(), format!("{}: {e}{hint}", bin.display()))
        })?;
        info!(pid = child.id().unwrap_or_default(), bin = %bin.display(), volume = name, log = %log_path.display(), "files: mounting the phone's storage");
        *self.started_at.lock().unwrap() = Some(Instant::now());
        *self.child.lock().unwrap() = Some(child);
        Ok(())
    }

    /// Mount now (the app's Mount button). Clears any earlier manual unmount.
    pub fn mount(&self, name: &str) -> Value {
        self.user_unmounted.store(false, Ordering::SeqCst);
        let mut message = "mounting".to_owned();
        let mut ok = true;
        if !self.running()
            && let Err(e) = self.spawn_mount(name)
        {
            ok = false;
            message = format!("can't start {FILES_BIN}: {e}");
            warn!("files: {message}");
        }
        with_result(self.status(), ok, &message)
    }

    /// Unmount now (the app's Unmount button): stop the process and remember not to remount it
    /// until the phone reconnects.
    pub fn unmount(&self) -> Value {
        self.user_unmounted.store(true, Ordering::SeqCst);
        *self.started_at.lock().unwrap() = None;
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
        let _ = std::fs::remove_file(platform::runtime_dir().join("files-mounts.json"));
        with_result(self.status(), true, "unmounting")
    }

    /// Stops the mount process (daemon shutdown), waiting briefly for a clean unmount.
    pub async fn stop(&self) {
        *self.started_at.lock().unwrap() = None;
        let child = self.child.lock().unwrap().take();
        if let Some(mut child) = child {
            if let Some(pid) = child.id() {
                signal(pid, libc::SIGTERM);
            }
            if tokio::time::timeout(STOP_GRACE, child.wait()).await.is_err() {
                let _ = child.start_kill();
                let _ = child.wait().await;
            }
        }
        let _ = std::fs::remove_file(platform::runtime_dir().join("files-mounts.json"));
    }

    /// Mounts once a phone session is verified and takes the volumes away when it drops. An
    /// explicit Unmount from the desktop is honoured until the next connection.
    pub async fn supervise(self: std::sync::Arc<Self>, daemon: std::sync::Arc<Daemon>) {
        if std::env::var("SMARTCONNECT_FILES").is_ok_and(|v| v == "0") {
            info!("files: automatic mount disabled by SMARTCONNECT_FILES=0");
            return;
        }
        let mut was_connected = false;
        loop {
            let connected = daemon.is_connected();
            if connected && !was_connected {
                self.user_unmounted.store(false, Ordering::SeqCst);
                info!("files: phone connected; mounting its storage");
            }
            was_connected = connected;

            if connected && !self.user_unmounted.load(Ordering::SeqCst) {
                // Remount when the process is gone, or when it is still alive but no
                // longer backing a live volume (stuck on /dev/macfuse0). The latter
                // gets a grace period so a mount that is still starting up is not
                // mistaken for a stuck one.
                let mut restart = !self.running();
                if !restart && !self.volume_live().await {
                    let stuck = self
                        .started_at
                        .lock()
                        .unwrap()
                        .is_some_and(|t| t.elapsed() > MOUNT_STARTUP_GRACE);
                    if stuck {
                        warn!("files: mount is running but its volume is not readable; restarting it");
                        self.kill_stuck().await;
                        restart = true;
                    }
                }
                if restart {
                    let name = daemon.phone_name();
                    if let Err(e) = self.spawn_mount(&name) {
                        warn!("files: can't mount the phone's storage ({e})");
                        tokio::time::sleep(Duration::from_secs(30)).await;
                        continue;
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

fn signal(pid: u32, sig: libc::c_int) {
    if let Ok(pid) = libc::pid_t::try_from(pid) {
        // SAFETY: kill(2) on a child we spawned.
        unsafe { libc::kill(pid, sig) };
    }
}

/// Whether `path` is currently mounted as a macFUSE volume.
///
/// A directory that merely sits at the same path is not a mount: after a stuck
/// mount the process can still hold `/dev/macfuse0` while the volume is gone from
/// the mount table. `statfs(2)` reports the filesystem actually backing the path,
/// so its type tells a live mount (macfuse) apart from the underlying disk (apfs).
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
    fstype.to_bytes().starts_with(b"macfuse")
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
