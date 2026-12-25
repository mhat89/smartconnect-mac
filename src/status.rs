//! Live phone status for desktop UIs (the Noctalia plugin), built from what the phone already
//! pushes over the control socket: svc 25 device status (`cmd 1` battery/signal/…, `cmd 2`
//! wallpaper) and svc 100 `cmd 1018` unread counts. Published as JSON over `control.rs`.

use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use base64::Engine;
use base64::engine::general_purpose::STANDARD as B64;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use tokio::sync::broadcast;
use tracing::{debug, info, warn};

#[derive(Clone, Default, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PhoneStatus {
    pub connected: bool,
    pub paired: bool,
    pub name: Option<String>,
    pub model: Option<String>,
    pub battery: Option<i64>,
    pub charging: bool,
    pub wifi: bool,
    pub wifi_signal: Option<i64>,
    pub cell_signal: Option<i64>,
    pub bluetooth: bool,
    pub unread: Option<i64>,
    /// Path of the phone's wallpaper image, saved under the runtime dir.
    pub wallpaper: Option<String>,
    /// Path of the current pairing QR (SVG).
    pub pairing_qr: Option<String>,
    /// The raw QR payload, so a native UI can draw the code itself.
    pub pairing_payload: Option<String>,
    /// This PC's address on the phone's network (the one the phone connected to). Helpers offer
    /// WebRTC candidates on it only.
    pub pc_address: Option<String>,
    /// The phone's address for this session (the WebSocket peer). Helpers that pull from servers
    /// the phone advertises (the fex transfer behind `smartconnect-fex`) connect to it.
    pub phone_address: Option<String>,
    /// Recent phone notifications, newest first. Persisted to
    /// `<state dir>/notifications-cache.json` (see `StatusHub::restore_notifications`)
    /// so the list survives a daemon/app restart; the phone never resends old entries.
    pub notifications: Vec<PhoneNotification>,
    /// Folder where files sent from the phone are saved.
    pub receive_dir: Option<String>,
    /// Recently received files, newest first (memory only, never written to disk).
    pub recent_files: Vec<ReceivedFile>,
    /// Do Not Disturb: the phone is asked to stop pushing notifications to this PC.
    pub dnd: bool,
}

/// One file received from the phone.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ReceivedFile {
    pub name: String,
    pub path: String,
    pub size: u64,
    /// `files`, `clipboard_files` or `clipboard_image`.
    pub kind: String,
    pub received_at: u64,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PhoneNotification {
    pub key: String,
    pub service: i64,
    pub app: String,
    /// Android package name, e.g. for the per-app mute (`notif_mute`).
    pub pkg: String,
    pub title: String,
    pub body: String,
    /// The app offers a free-text reply action.
    pub replyable: bool,
}

const MAX_NOTIFICATIONS: usize = 30;
const MAX_RECENT_FILES: usize = 40;

/// File name of the persisted recent-notifications list (`<state dir>/notifications-cache.json`).
const NOTIF_CACHE_FILE: &str = "notifications-cache.json";

pub struct StatusHub {
    state: Mutex<PhoneStatus>,
    wallpaper_md5: Mutex<Option<String>>,
    changes: broadcast::Sender<String>,
    /// Set by `restore_notifications` (daemon startup only, so unit tests neither read
    /// nor write the user's real cache); `None` disables persistence.
    cache_path: Mutex<Option<PathBuf>>,
}

impl StatusHub {
    pub fn new(paired: bool, pairing_qr: Option<String>, pairing_payload: Option<String>) -> Self {
        let state = PhoneStatus { paired, pairing_qr, pairing_payload, ..Default::default() };
        Self {
            state: Mutex::new(state),
            wallpaper_md5: Mutex::new(None),
            changes: broadcast::channel(32).0,
            cache_path: Mutex::new(None),
        }
    }

    /// Enables persistence and loads the saved recent-notifications list, if any.
    /// Called once at daemon startup; a missing or unreadable cache starts empty.
    pub fn restore_notifications(&self) {
        let path = crate::platform::state_dir().join(NOTIF_CACHE_FILE);
        *self.cache_path.lock().unwrap() = Some(path.clone());
        let entries: Vec<PhoneNotification> = match std::fs::read(&path) {
            Ok(bytes) => match serde_json::from_slice(&bytes) {
                Ok(entries) => entries,
                Err(e) => {
                    warn!("notifications: ignoring unreadable cache {}: {e}", path.display());
                    return;
                }
            },
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => return,
            Err(e) => {
                warn!("notifications: cannot read cache {}: {e}", path.display());
                return;
            }
        };
        let mut state = self.state.lock().unwrap();
        state.notifications = entries;
        state.notifications.truncate(MAX_NOTIFICATIONS);
        let count = state.notifications.len();
        drop(state);
        if count > 0 {
            info!("notifications: restored {count} saved notification(s) from {}", path.display());
        }
    }

    /// Atomically writes the current notifications list (owner-only: bodies are personal data).
    fn persist_notifications(&self) {
        use std::io::Write;
        let Some(path) = self.cache_path.lock().unwrap().clone() else { return };
        let entries = self.state.lock().unwrap().notifications.clone();
        let Ok(data) = serde_json::to_vec(&entries) else { return };
        if let Some(parent) = path.parent() {
            let _ = std::fs::create_dir_all(parent);
        }
        let tmp = path.with_extension("json.tmp");
        let write = (|| -> std::io::Result<()> {
            #[cfg(unix)]
            {
                use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
                let mut f = std::fs::OpenOptions::new()
                    .write(true)
                    .create(true)
                    .truncate(true)
                    .mode(0o600)
                    .open(&tmp)?;
                let _ = f.set_permissions(std::fs::Permissions::from_mode(0o600));
                f.write_all(&data)?;
            }
            #[cfg(not(unix))]
            {
                std::fs::write(&tmp, &data)?;
            }
            std::fs::rename(&tmp, &path)
        })();
        if let Err(e) = write {
            let _ = std::fs::remove_file(&tmp);
            warn!("notifications: cannot persist cache {}: {e}", path.display());
        }
    }

    /// Forgets notifications the user cleared in the desktop UI, and persists the result
    /// so they do not reappear after a restart. Returns how many were removed.
    pub fn clear_notifications(&self, keys: &[String]) -> usize {
        if keys.is_empty() {
            return 0;
        }
        let before = self.state.lock().unwrap().notifications.len();
        self.update(|st| st.notifications.retain(|n| !keys.contains(&n.key)));
        let removed = before.saturating_sub(self.state.lock().unwrap().notifications.len());
        self.persist_notifications();
        removed
    }

    pub fn snapshot(&self) -> String {
        serde_json::to_string(&*self.state.lock().unwrap()).unwrap_or_default()
    }

    pub fn subscribe(&self) -> broadcast::Receiver<String> {
        self.changes.subscribe()
    }

    /// The phone's display name, once the phone has reported one (svc 25 `cmd 1`).
    pub fn name(&self) -> Option<String> {
        self.state.lock().unwrap().name.clone()
    }

    pub fn update(&self, f: impl FnOnce(&mut PhoneStatus)) {
        let json = {
            let mut s = self.state.lock().unwrap();
            f(&mut s);
            serde_json::to_string(&*s).unwrap_or_default()
        };
        let _ = self.changes.send(json);
    }

    /// Folds one phone message into the status, if it carries any.
    pub fn apply(&self, service_id: i64, data: &Value) {
        let cmd = data.get("cmd").and_then(Value::as_i64);
        let int = |k: &str| data.get(k).and_then(Value::as_i64);
        let flag = |k: &str| data.get(k).and_then(Value::as_bool).unwrap_or(false);
        let text = |k: &str| data.get(k).and_then(Value::as_str).filter(|s| !s.is_empty()).map(str::to_owned);
        // Phone svc 25 `cap["5"]` bit 16 means it will not sync notifications to this PC
        // (sync off for this PC, global switch off, or listener permission missing).
        if service_id == 25
            && cmd == Some(1)
            && data.pointer("/cap/5").and_then(Value::as_i64).is_some_and(|c| c & 16 != 0)
        {
            warn!("notifications: phone reports notification sync OFF for this PC (svc 25 cap[5] bit 16) — enable it in Smart Connect on the phone");
        }
        match (service_id, cmd) {
            (25, Some(1)) => self.update(|s| {
                s.battery = int("battery").or(s.battery);
                s.charging = flag("isCharging");
                s.wifi = flag("wifi");
                s.wifi_signal = int("wifiSignal");
                s.cell_signal = int("dataSignal");
                s.bluetooth = flag("bluetooth");
                s.name = text("deviceName").or(s.name.take());
                s.model = text("model").or(s.model.take());
            }),
            (25, Some(2)) => self.save_wallpaper(data),
            (100, Some(1018)) => self.update(|s| s.unread = int("unreadCnt")),
            (crate::notifications::SERVICE_NOTIFY | crate::notifications::SERVICE_NOTIFY_WIDGET, _) => {
                self.apply_notification(service_id, data)
            }
            _ => {}
        }
    }

    fn apply_notification(&self, service_id: i64, n: &Value) {
        let key = n.get("key").and_then(Value::as_str);
        debug!(
            service = service_id,
            event = ?n.get("event"),
            ty = ?n.get("type"),
            key = ?key,
            pkg = ?n.pointer("/data/package_name"),
            "status: notification frame"
        );
        let Some(key) = key else { return };
        match n.get("event").and_then(Value::as_i64) {
            Some(0 | 1) if n.get("type").and_then(Value::as_i64) != Some(7) => {
                let d = n.get("data").cloned().unwrap_or(Value::Null);
                let s = |k: &str| d.get(k).and_then(Value::as_str).unwrap_or_default().to_owned();
                let replyable = n
                    .get("actions")
                    .and_then(Value::as_array)
                    .is_some_and(|a| a.iter().any(|a| a.get("remote_input").and_then(Value::as_bool) == Some(true)));
                let title = [s("conversation_title"), s("title")].into_iter().find(|t| !t.is_empty()).unwrap_or_default();
                let entry = PhoneNotification {
                    key: key.to_owned(),
                    service: service_id,
                    app: s("apk_name"),
                    pkg: s("package_name"),
                    title,
                    body: crate::notifications::body_text(&d),
                    replyable,
                };
                self.update(|st| {
                    st.notifications.retain(|x| x.key != key);
                    st.notifications.insert(0, entry);
                    st.notifications.truncate(MAX_NOTIFICATIONS);
                });
                self.persist_notifications();
            }
            Some(2) => {
                self.update(|st| st.notifications.retain(|x| x.key != key));
                self.persist_notifications();
            }
            _ => {}
        }
    }

    pub fn notification_service(&self, key: &str) -> Option<i64> {
        self.state.lock().unwrap().notifications.iter().find(|n| n.key == key).map(|n| n.service)
    }

    pub fn set_receive_dir(&self, path: &Path) {
        let dir = path.display().to_string();
        self.update(|s| s.receive_dir = Some(dir));
    }

    pub fn set_dnd(&self, on: bool) {
        self.update(|s| s.dnd = on);
    }

    /// Prepends received files to the recent list. `rows` are `(name, path, size)`.
    pub fn record_received(&self, kind: &str, rows: Vec<(String, String, u64)>) {
        let received_at = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_millis() as u64).unwrap_or(0);
        self.update(|s| {
            for (name, path, size) in rows.into_iter().rev() {
                s.recent_files.insert(
                    0,
                    ReceivedFile { name, path, size, kind: kind.to_owned(), received_at },
                );
            }
            s.recent_files.truncate(MAX_RECENT_FILES);
        });
    }

    fn save_wallpaper(&self, data: &Value) {
        let (Some(b64), md5) = (data.get("wallpaper").and_then(Value::as_str), data.get("md5").and_then(Value::as_str))
        else {
            return;
        };
        if md5.is_some() && self.wallpaper_md5.lock().unwrap().as_deref() == md5 {
            return;
        }
        let Ok(bytes) = B64.decode(b64.trim()) else {
            warn!("status: wallpaper is not base64");
            return;
        };
        let ext = if bytes.starts_with(&[0x89, b'P', b'N', b'G']) { "png" } else { "jpg" };
        let path = runtime_dir().join(format!("phone-wallpaper.{ext}"));
        if let Err(e) = std::fs::write(&path, &bytes) {
            warn!("status: saving wallpaper: {e}");
            return;
        }
        *self.wallpaper_md5.lock().unwrap() = md5.map(str::to_owned);
        info!(bytes = bytes.len(), path = %path.display(), "status: phone wallpaper saved");
        // A changing query string makes QML Image reload the same path.
        let url = format!("{}?{}", path.display(), md5.unwrap_or("x"));
        self.update(|s| s.wallpaper = Some(url));
    }
}

/// Private per-user runtime directory (`$TMPDIR/smartconnect` on macOS).
pub fn runtime_dir() -> PathBuf {
    crate::platform::runtime_dir()
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn notification_frames_fill_the_recent_list() {
        let hub = StatusHub::new(false, None, None);
        hub.apply(
            5,
            &json!({
                "key": "0|com.example.chat|1|tag|10",
                "event": 0,
                "type": 3,
                "actions": [{ "action_id": 0, "action_name": "Reply", "remote_input": true }],
                "data": {
                    "package_name": "com.example.chat",
                    "apk_name": "Example Chat",
                    "title": "Alice",
                    "content": "Hello",
                }
            }),
        );
        {
            let st = hub.state.lock().unwrap();
            assert_eq!(st.notifications.len(), 1);
            assert_eq!(st.notifications[0].title, "Alice");
            assert_eq!(st.notifications[0].app, "Example Chat");
            assert!(st.notifications[0].replyable);
        }

        hub.apply(
            5,
            &json!({ "key": "0|com.example.chat|1|tag|10", "event": 2, "data": {} }),
        );
        assert!(hub.state.lock().unwrap().notifications.is_empty());
    }

    #[test]
    fn dnd_flag_is_published_in_status() {
        let hub = StatusHub::new(false, None, None);
        assert!(!hub.state.lock().unwrap().dnd);
        hub.set_dnd(true);
        let st = hub.state.lock().unwrap();
        assert!(st.dnd);
        assert!(serde_json::to_value(&*st).unwrap()["dnd"].as_bool().unwrap());
    }

    #[test]
    fn received_files_and_receive_dir_are_in_status() {
        let hub = StatusHub::new(false, None, None);
        hub.set_receive_dir(std::path::Path::new("/tmp/received"));
        hub.record_received("files", vec![("a.txt".into(), "/tmp/received/a.txt".into(), 3)]);
        hub.record_received("clipboard_image", vec![("b.png".into(), "/cache/b.png".into(), 9)]);
        let st = hub.state.lock().unwrap();
        assert_eq!(st.receive_dir.as_deref(), Some("/tmp/received"));
        assert_eq!(st.recent_files.len(), 2);
        assert_eq!(st.recent_files[0].kind, "clipboard_image");
        assert_eq!(st.recent_files[1].name, "a.txt");
    }
}
