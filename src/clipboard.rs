//! Clipboard service (serviceId 9) and the Linux clipboard behind it.
//!
//! Payloads are `ClipboardData{msgId, data}` — the clipboard message type is `data.msgId`, not
//! `cmd`. The phone opens with NEGO once the PC advertises `serviceVersions["9"] >= 2`, and only
//! pushes its copies after the PC's CONFIRM. Text travels inline in UPDATE_NOTIFY in both
//! directions; neither side acks or PULLs text. Spec: `evidence-2026-10-20/clipboard-spec.md`.
//! Never send PULL for text, msgIds 13–17, or `shareHubMountInfo` — the phone mishandles them.
//! Image/file clips arrive as an UPDATE_NOTIFY with a `filelist` (no `text`); the daemon answers a
//! valid non-text clip with PULL (msgId 4, `data: {"clipId": …}`) and remembers the clip's hint.
//! The bytes then come over "fex" (service 2, see [`crate::file_transfer`]). Text clips, msgIds
//! 13–17 and clips without a usable file list are still never PULLed. See
//! `docs/protocol/file-exchange.md` and `docs/protocol/clipboard.md`.

use std::process::Stdio;
use std::sync::atomic::{AtomicI64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result};
use serde_json::{Value, json};
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::Command;
use tokio::sync::broadcast;
use tracing::{debug, info, warn};

pub const SERVICE_CLIPBOARD: i64 = 9;

const CLIP_NEGO: i64 = 1;
const CLIP_CONFIRM: i64 = 2;
const CLIP_UPDATE_NOTIFY: i64 = 3;
const CLIP_PULL: i64 = 4;
const CLIP_PULL_RESPONSE: i64 = 5;
const CLIP_CLOSE: i64 = 7;
/// Version the CONFIRM agrees to; the phone only checks that it is non-zero.
const CLIP_VERSION: i64 = 1;
/// The phone truncates longer text, so don't send more.
const MAX_TEXT_CHARS: usize = 100_000;

/// A copy made on Linux, numbered once so every session sends the same `clipId`.
#[derive(Clone, Debug)]
pub struct LocalClip {
    pub id: i64,
    pub text: String,
}

/// What we remember about a file/image clip after sending PULL, until the fex service 2 advert
/// arrives or the clip is superseded/closed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ClipHint {
    pub clip_id: i64,
    /// A single image file (the common phone screenshot/copied-image case).
    pub is_image: bool,
    /// The non-directory file names from the phone's file list (kept in memory only).
    pub names: Vec<String>,
}

/// Per-connection state: after a CLOSE the phone ignores us until it negotiates again.
#[derive(Default)]
pub struct Session {
    negotiated: bool,
    pending_file_clip: Option<ClipHint>,
}

impl Session {
    /// Handles one clipboard message from the phone and returns the reply, if it needs one.
    pub fn handle(&mut self, data: &Value, local: &LocalClipboard) -> Option<Value> {
        match data.get("msgId").and_then(Value::as_i64)? {
            CLIP_NEGO => {
                let version = data.pointer("/data/version").and_then(Value::as_i64).unwrap_or(CLIP_VERSION);
                let version = version.min(CLIP_VERSION);
                self.negotiated = version > 0;
                Some(json!({ "msgId": CLIP_CONFIRM, "data": { "version": version } }))
            }
            CLIP_UPDATE_NOTIFY => {
                match data.pointer("/data/text").and_then(Value::as_str) {
                    Some(text) => {
                        self.pending_file_clip = None;
                        local.set_from_phone(text);
                        None
                    }
                    // An image or file clip. The bytes travel over "fex" (service 2): ask the
                    // phone for them with PULL (msgId 4) only when the clip has a usable file
                    // list. Pulling a text clip (which has no file list) crashes the phone.
                    None => {
                        let inner = data.pointer("/data").cloned().unwrap_or(Value::Null);
                        match file_clip_hint(&inner) {
                            Some(hint) => {
                                log_file_clip(&hint, &inner);
                                let clip_id = hint.clip_id;
                                self.pending_file_clip = Some(hint);
                                Some(json!({ "msgId": CLIP_PULL, "data": { "clipId": clip_id } }))
                            }
                            None => {
                                self.pending_file_clip = None;
                                info!("phone sent a non-text clip without a usable file list; ignoring");
                                None
                            }
                        }
                    }
                }
            }
            CLIP_PULL_RESPONSE => {
                let error = data.pointer("/data/error").and_then(Value::as_i64).unwrap_or(0);
                if error != 0 {
                    warn!(error, "clipboard: phone rejected the file/image clip PULL");
                }
                self.pending_file_clip = None;
                None
            }
            CLIP_CLOSE => {
                self.negotiated = false;
                self.pending_file_clip = None;
                None
            }
            _ => None,
        }
    }

    pub fn pending_file_clip(&self) -> Option<ClipHint> {
        self.pending_file_clip.clone()
    }

    pub fn take_pending_file_clip(&mut self) -> Option<ClipHint> {
        self.pending_file_clip.take()
    }

    /// The UPDATE_NOTIFY that carries a Linux copy to the phone, once the phone is listening.
    pub fn outgoing(&self, clip: &LocalClip) -> Option<Value> {
        self.negotiated.then(|| {
            let text: String = clip.text.chars().take(MAX_TEXT_CHARS).collect();
            json!({ "msgId": CLIP_UPDATE_NOTIFY, "data": { "clipId": clip.id, "text": text } })
        })
    }
}

/// The Linux clipboard, through wl-clipboard (Wayland, compositor with data-control).
pub struct LocalClipboard {
    /// Last text that crossed the link in either direction; a watcher event with the same text
    /// is our own `wl-copy` (or a clipboard manager re-owning it) and must not go back out.
    last_synced: Mutex<Option<String>>,
    changes: broadcast::Sender<LocalClip>,
    next_id: AtomicI64,
    /// Recent texts copied on the phone (newest first, deduped), for the Share Hub
    /// clipboard picker's history list. In-memory only.
    history: Mutex<Vec<(i64, String)>>,
}

/// How many recent phone text clips the Share Hub picker retains.
const HISTORY_MAX: usize = 20;

impl LocalClipboard {
    pub fn new() -> Arc<Self> {
        // The phone keeps the clipId as a Java int; seed from the clock so ids keep rising across
        // daemon restarts without overflowing 31 bits.
        let seed = SystemTime::now().duration_since(UNIX_EPOCH).map(|d| d.as_secs() as i64 & 0x3fff_ffff).unwrap_or(1);
        Arc::new(Self { last_synced: Mutex::new(None), changes: broadcast::channel(16).0, next_id: AtomicI64::new(seed), history: Mutex::new(Vec::new()) })
    }

    pub fn subscribe(&self) -> broadcast::Receiver<LocalClip> {
        self.changes.subscribe()
    }

    fn set_from_phone(&self, text: &str) {
        *self.last_synced.lock().unwrap() = Some(text.to_owned());
        if !text.is_empty() {
            let mut history = self.history.lock().unwrap();
            history.retain(|(_, t)| t != text);
            let id = self.next_id.fetch_add(1, Ordering::Relaxed);
            history.insert(0, (id, text.to_owned()));
            history.truncate(HISTORY_MAX);
        }
        let text = text.to_owned();
        tokio::spawn(async move {
            match platform_copy(&text).await {
                Ok(()) => info!(chars = text.chars().count(), "clipboard: phone → PC"),
                Err(e) => warn!("clipboard: writing the local clipboard failed: {e:#}"),
            }
        });
    }

    /// Recent texts copied on the phone, newest first (the Share Hub clipboard picker).
    pub fn history(&self) -> Vec<(i64, String)> {
        self.history.lock().unwrap().clone()
    }

    /// Put a history entry back on the Mac clipboard (and mark it most-recent).
    /// Goes through `set_from_phone` so the watcher suppresses the echo to the phone.
    pub fn apply_history(&self, id: i64) -> bool {
        let Some((_, text)) = self.history.lock().unwrap().iter().find(|(i, _)| *i == id).cloned() else {
            return false;
        };
        self.set_from_phone(&text);
        true
    }

    /// Send text to the phone as a local copy (Share Hub drag-text / picker send).
    pub fn send_local_text(&self, text: String) {
        self.local_changed(text);
    }

    /// Records a Linux copy and hands it to the sessions, unless it is the text we just synced.
    fn local_changed(&self, text: String) {
        {
            let mut last = self.last_synced.lock().unwrap();
            if last.as_deref() == Some(text.as_str()) {
                return;
            }
            *last = Some(text.clone());
        }
        let clip = LocalClip { id: self.next_id.fetch_add(1, Ordering::Relaxed), text };
        info!(clip_id = clip.id, chars = clip.text.chars().count(), "clipboard: desktop → phone");
        let _ = self.changes.send(clip); // no session connected = nothing to do
    }

    /// Follows the desktop clipboard and reports local copies.
    #[cfg(target_os = "linux")]
    pub async fn watch(self: Arc<Self>) -> Result<()> {
        let mut child = Command::new("wl-paste")
            .args(["--type", "text", "--watch", "sh", "-c", r#"printf '%s\n' "$CLIPBOARD_STATE"; cat; printf '\0'"#])
            .stdin(Stdio::null())
            .stdout(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .context("starting wl-paste --watch (is wl-clipboard installed?)")?;
        let mut events = BufReader::new(child.stdout.take().context("wl-paste stdout")?);
        let mut buf = Vec::new();
        loop {
            buf.clear();
            if events.read_until(b'\0', &mut buf).await? == 0 {
                anyhow::bail!("wl-paste --watch exited: {:?}", child.wait().await?);
            }
            if buf.last() == Some(&b'\0') {
                buf.pop();
            }
            let event = String::from_utf8_lossy(&buf);
            let (state, text) = event.split_once('\n').unwrap_or((event.as_ref(), ""));
            match state {
                "sensitive" => debug!("clipboard: skipping a sensitive (password manager) copy"),
                "nil" | "clear" => {}
                _ if text.is_empty() => {}
                _ => self.local_changed(text.to_owned()),
            }
        }
    }

    /// macOS: the bundled helper watches `NSPasteboard` (and knows about concealed/transient
    /// types). Without it, fall back to polling `pbpaste`.
    #[cfg(target_os = "macos")]
    pub async fn watch(self: Arc<Self>) -> Result<()> {
        let helper = crate::platform::helper_binary("smartconnect-mac-helper");
        if helper.is_file() {
            let mut child = Command::new(&helper)
                .arg("pasteboard-watch")
                .stdin(Stdio::null())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .kill_on_drop(true)
                .spawn()
                .with_context(|| format!("starting {}", helper.display()))?;
            let mut lines = BufReader::new(child.stdout.take().context("helper stdout")?).lines();
            while let Some(line) = lines.next_line().await? {
                let Ok(v) = serde_json::from_str::<Value>(&line) else { continue };
                if v.get("concealed").and_then(Value::as_bool).unwrap_or(false) {
                    debug!("clipboard: skipping a concealed (password manager) copy");
                    continue;
                }
                if let Some(text) = v.get("text").and_then(Value::as_str)
                    && !text.is_empty()
                {
                    self.local_changed(text.to_owned());
                }
            }
            anyhow::bail!("{} exited", helper.display());
        }
        warn!("clipboard: smartconnect-mac-helper not found; polling pbpaste (concealed copies may be forwarded)");
        let mut last = String::new();
        loop {
            if let Ok(out) = Command::new("pbpaste").output().await {
                let text = String::from_utf8_lossy(&out.stdout).into_owned();
                if text != last {
                    last = text.clone();
                    if !text.is_empty() {
                        self.local_changed(text);
                    }
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(500)).await;
        }
    }
}

/// Extracts a usable file clip hint: a positive clipId plus at least one non-directory entry.
fn file_clip_hint(data: &Value) -> Option<ClipHint> {
    let clip_id = data.get("clipId").and_then(Value::as_i64).filter(|id| *id > 0)?;
    // Casing is seen as both `filelist` and `fileList` on the wire.
    let list = data.get("filelist").or_else(|| data.get("fileList")).and_then(Value::as_array)?;
    if list.is_empty() {
        return None;
    }
    let mut names = Vec::new();
    for entry in list {
        // attr: 16 = directory, 128 = normal file.
        if entry.get("attr").and_then(Value::as_i64) == Some(16) {
            continue;
        }
        let name = entry.get("name").and_then(Value::as_str).unwrap_or_default();
        if !name.is_empty() {
            names.push(name.to_owned());
        }
    }
    if names.is_empty() {
        return None;
    }
    let is_image = names.len() == 1 && is_image_name(&names[0]);
    Some(ClipHint { clip_id, is_image, names })
}

fn log_file_clip(hint: &ClipHint, data: &Value) {
    let list = data.get("filelist").or_else(|| data.get("fileList")).and_then(Value::as_array);
    let bytes: i64 = list
        .map(|l| l.iter().filter_map(|f| f.get("size").and_then(Value::as_i64)).sum())
        .unwrap_or(0);
    let kind = if hint.is_image {
        "an image"
    } else if hint.names.len() == 1 {
        "a file"
    } else {
        "files"
    };
    info!(files = hint.names.len(), bytes, "phone copied {kind} to its clipboard; requesting the fex transfer");
}

/// Whether a file name looks like an image, by extension.
pub(crate) fn is_image_name(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    [
        ".jpg", ".jpeg", ".png", ".gif", ".webp", ".bmp", ".heic", ".heif", ".tif", ".tiff",
    ]
    .iter()
    .any(|ext| lower.ends_with(ext))
}

#[cfg(target_os = "linux")]
async fn platform_copy(text: &str) -> Result<()> {
    let mut child = Command::new("wl-copy")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .context("starting wl-copy")?;
    let mut stdin = child.stdin.take().context("wl-copy stdin")?;
    stdin.write_all(text.as_bytes()).await?;
    drop(stdin);
    // wl-copy forks a child that serves the selection; this waits only for the parent.
    let status = child.wait().await?;
    anyhow::ensure!(status.success(), "wl-copy exited with {status}");
    Ok(())
}

#[cfg(target_os = "macos")]
async fn platform_copy(text: &str) -> Result<()> {
    let helper = crate::platform::helper_binary("smartconnect-mac-helper");
    if helper.is_file() {
        let mut child = Command::new(helper)
            .arg("pasteboard-copy")
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .context("starting smartconnect-mac-helper pasteboard-copy")?;
        let mut stdin = child.stdin.take().context("helper stdin")?;
        stdin.write_all(text.as_bytes()).await?;
        drop(stdin);
        let status = child.wait().await?;
        anyhow::ensure!(status.success(), "pasteboard-copy exited with {status}");
        return Ok(());
    }
    let mut child = Command::new("pbcopy")
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .context("starting pbcopy")?;
    let mut stdin = child.stdin.take().context("pbcopy stdin")?;
    stdin.write_all(text.as_bytes()).await?;
    drop(stdin);
    let status = child.wait().await?;
    anyhow::ensure!(status.success(), "pbcopy exited with {status}");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn nego_is_confirmed_and_enables_sending() {
        let local = LocalClipboard::new();
        let mut s = Session::default();
        let clip = LocalClip { id: 5, text: "hi".into() };
        assert!(s.outgoing(&clip).is_none(), "nothing goes out before the phone negotiates");

        let confirm = s.handle(&json!({ "msgId": 1, "data": { "version": 1 } }), &local).unwrap();
        assert_eq!(confirm, json!({ "msgId": 2, "data": { "version": 1 } }));
        assert_eq!(s.outgoing(&clip).unwrap(), json!({ "msgId": 3, "data": { "clipId": 5, "text": "hi" } }));

        assert!(s.handle(&json!({ "msgId": 7, "data": { "code": 0, "reason": "" } }), &local).is_none());
        assert!(s.outgoing(&clip).is_none(), "CLOSE stops sending until the next NEGO");
    }

    #[test]
    fn own_copies_are_not_echoed() {
        let local = LocalClipboard::new();
        let mut rx = local.subscribe();
        *local.last_synced.lock().unwrap() = Some("from phone".into());
        local.local_changed("from phone".into());
        assert!(rx.try_recv().is_err());
        local.local_changed("typed on linux".into());
        assert_eq!(rx.try_recv().unwrap().text, "typed on linux");
    }

    #[test]
    fn image_clip_is_pulled_and_remembered() {
        let local = LocalClipboard::new();
        let mut s = Session::default();
        s.negotiated = true;
        let img = json!({
            "msgId": 3,
            "data": {
                "clipId": 9,
                "filelist": [ { "attr": 128, "name": "a.jpg", "path": "/storage/emulated/0/a.jpg", "size": 1234 } ],
                "storage": "/storage/emulated/0"
            }
        });
        let pull = s.handle(&img, &local).expect("valid file/image clip must be PULLed");
        assert_eq!(pull, json!({ "msgId": 4, "data": { "clipId": 9 } }));
        let hint = s.pending_file_clip().unwrap();
        assert_eq!((hint.clip_id, hint.is_image, hint.names.len()), (9, true, 1));
        assert!(local.last_synced.lock().unwrap().is_none());

        // PULL_RESPONSE error clears the pending clip.
        assert!(s.handle(&json!({ "msgId": 5, "data": { "clipId": 9, "error": 2 } }), &local).is_none());
        assert!(s.pending_file_clip().is_none());

        // CLOSE also drops any pending clip.
        let _ = s.handle(&img, &local).unwrap();
        assert!(s.pending_file_clip().is_some());
        assert!(s.handle(&json!({ "msgId": 7, "data": { "code": 0, "reason": "" } }), &local).is_none());
        assert!(s.pending_file_clip().is_none());
    }

    #[tokio::test]
    async fn text_and_invalid_clips_are_never_pulled() {
        let local = LocalClipboard::new();
        let mut s = Session::default();
        s.negotiated = true;
        // Text clips never get a PULL.
        assert!(s
            .handle(&json!({ "msgId": 3, "data": { "clipId": 3, "text": "hello" } }), &local)
            .is_none());
        // File list casing `fileList` is accepted; directory-only lists are not PULLed.
        let files = json!({
            "msgId": 3,
            "data": {
                "clipId": 4,
                "fileList": [ { "attr": 128, "name": "notes.txt", "path": "/x/notes.txt", "size": 5 } ],
                "storage": "/x"
            }
        });
        assert_eq!(s.handle(&files, &local).unwrap()["msgId"], 4);
        assert_eq!(s.pending_file_clip().unwrap().is_image, false);
        let dirs = json!({
            "msgId": 3,
            "data": { "clipId": 5, "filelist": [ { "attr": 16, "name": "DCIM", "path": "/x/DCIM", "size": 0 } ] }
        });
        assert!(s.handle(&dirs, &local).is_none());
        assert!(s.pending_file_clip().is_none());
        let no_id = json!({
            "msgId": 3,
            "data": { "clipId": 0, "filelist": [ { "attr": 128, "name": "a.txt", "size": 1 } ] }
        });
        assert!(s.handle(&no_id, &local).is_none());
        // Phone-internal msgIds 13-17 are ignored and never answered.
        for id in 13..=17 {
            assert!(s.handle(&json!({ "msgId": id, "data": {} }), &local).is_none());
        }
    }

    #[test]
    fn image_names_are_detected() {
        assert!(is_image_name("photo.JPG"));
        assert!(is_image_name("x.heic"));
        assert!(!is_image_name("notes.txt"));
        assert!(!is_image_name("archive.zip"));
    }

    #[test]
    fn long_text_is_truncated_to_the_phone_limit() {
        let mut s = Session::default();
        s.negotiated = true;
        let clip = LocalClip { id: 1, text: "é".repeat(MAX_TEXT_CHARS + 10) };
        let out = s.outgoing(&clip).unwrap();
        assert_eq!(out["data"]["text"].as_str().unwrap().chars().count(), MAX_TEXT_CHARS);
    }
}
