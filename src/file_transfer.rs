//! Receiving files the phone sends over fex (service 2), including clipboard image/file clips.
//!
//! The phone advertises a fex offer in a service 2 `FileExSendData` frame:
//! `{requestId, serviceId, port, fingerprint, token, text, autoDownload, specifiedPath, filePath,
//! errorcode}`. For a clipboard clip (`serviceId == 9`, or `requestId == "5"` while a service 9
//! PULL is pending) the bytes are an image or set of files the user copied on the phone; other
//! adverts are regular "send files to PC" transfers. In both cases we pull from the phone's fex
//! server in the background ([`smartconnect_fex::client::pull_files`] handles both zip `/download`
//! and direct `/downloadFile` mode) and:
//!
//! * regular files and clipboard file clips are written into the receive folder (default
//!   `~/Downloads/Smart Connect`), with sanitised relative names, unique collision-free names and
//!   atomic temp-file writes;
//! * a clipboard image is cached under the app cache dir and placed on the Mac pasteboard;
//! * a clipboard file clip's saved file URLs are placed on the pasteboard.
//!
//! Every completed transfer updates the status snapshot (`recentFiles`) and emits a
//! `files_received` daemon-local event on service -1 for the macOS app's banner/reveal UI. Failures
//! emit `file_receive_failed`. Filenames, paths and tokens never go to the daemon log.

use std::collections::HashMap;
use std::fs::File;
use std::io::Write;
use std::net::IpAddr;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};

use anyhow::{Context, Result, bail};
use serde::Deserialize;
use serde_json::{Value, json};
use tokio::io::AsyncWriteExt;
use tokio::process::Command;
use tracing::{debug, info, warn};

use smartconnect_fex::client::{self, Offer, PulledFile};
use smartconnect_fex::server::{self, OutgoingFile, Outcome};
use smartconnect_fex::zip;

use crate::clipboard::{self, ClipHint};
use crate::proto::SERVICE_LOCAL_EVENTS;
use crate::server::Daemon;

/// Control-WS service id that carries fex adverts.
pub const SERVICE_FILE_EX: i64 = 2;

/// Largest transfer we accept, compressed (matches the fex client default).
const MAX_TRANSFER_BYTES: usize = client::DEFAULT_MAX_BYTES;
/// Largest total uncompressed size written from one zip transfer.
const MAX_EXTRACTED_BYTES: u64 = 512 * 1024 * 1024;
/// Largest number of files stored from one transfer.
const MAX_FILES: usize = 5_000;
/// Deepest relative path accepted inside a zip.
const MAX_DEPTH: usize = 16;
/// Serialises choosing a collision-free name and writing a file.
static SAVE_LOCK: Mutex<()> = Mutex::new(());
/// Recently accepted offer keys, so a repeated advert does not pull the same transfer twice.
static SEEN_OFFERS: LazyLock<Mutex<HashMap<String, Instant>>> = LazyLock::new(|| Mutex::new(HashMap::new()));

/// The service 2 `FileExSendData` advert. Unknown fields are ignored; all fields are optional on
/// the wire, but an offer needs a port and fingerprint.
#[derive(Debug, Clone, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct FileExSendData {
    #[serde(default)]
    pub request_id: Option<Value>,
    #[serde(default)]
    pub service_id: Option<i64>,
    #[serde(default)]
    pub port: u16,
    #[serde(default)]
    pub fingerprint: String,
    #[serde(default)]
    pub token: String,
    #[serde(default)]
    pub text: String,
    #[serde(default)]
    pub auto_download: bool,
    #[serde(default)]
    pub specified_path: bool,
    #[serde(default)]
    pub file_path: String,
    #[serde(default)]
    pub errorcode: Option<i64>,
}

impl FileExSendData {
    /// Parses a valid offer from the frame's `data`, or `None` when it is not an offer.
    pub fn from_data(data: &Value) -> Option<Self> {
        let a: Self = serde_json::from_value(data.clone()).ok()?;
        if a.port == 0 || a.fingerprint.is_empty() || a.errorcode.unwrap_or(0) != 0 {
            return None;
        }
        Some(a)
    }

    pub fn request_id_string(&self) -> String {
        match &self.request_id {
            Some(Value::String(s)) => s.clone(),
            Some(Value::Number(n)) => n.to_string(),
            _ => String::new(),
        }
    }

    /// Whether the advert belongs to a clipboard clip (origin service 9, or requestId 5 while a
    /// clipboard PULL is pending). Regular file-sharing offers have no pending clipboard hint.
    pub fn is_clipboard(&self, pending: Option<&ClipHint>) -> bool {
        self.service_id == Some(clipboard::SERVICE_CLIPBOARD)
            || (self.request_id_string() == "5" && pending.is_some())
    }

    pub fn offer(&self, host: IpAddr) -> Offer {
        Offer { host, port: self.port, fingerprint: self.fingerprint.clone(), token: self.token.clone() }
    }

    fn dedupe_key(&self) -> String {
        format!("{}:{}:{}", self.request_id_string(), self.port, self.service_id.unwrap_or_default())
    }
}

/// One file saved by [`store_files`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredFile {
    /// Relative name inside the transfer (after sanitisation).
    pub name: String,
    pub path: PathBuf,
    pub size: u64,
}

/// Handles a service 2 frame in the session loop. Parses the advert and starts a background pull;
/// consumes the pending clipboard hint only when the advert is a clipboard offer.
pub fn on_service2(daemon: Arc<Daemon>, host: IpAddr, data: &Value, clip: &mut clipboard::Session) {
    let Some(advert) = FileExSendData::from_data(data) else {
        debug!("files: ignoring service 2 frame that is not a fex offer");
        return;
    };
    let pending = clip.pending_file_clip();
    let is_clipboard = advert.is_clipboard(pending.as_ref());
    let hint = if is_clipboard { clip.take_pending_file_clip() } else { None };
    let key = advert.dedupe_key();
    {
        let mut seen = SEEN_OFFERS.lock().unwrap();
        let now = Instant::now();
        seen.retain(|_, at| now.duration_since(*at) < Duration::from_secs(300));
        if seen.contains_key(&key) {
            debug!("files: ignoring a repeated fex offer");
            return;
        }
        seen.insert(key.clone(), now);
    }
    debug!(
        token_len = advert.token.len(),
        request_id = %advert.request_id_string(),
        keys = ?data.as_object().map(|m| m.keys().cloned().collect::<Vec<_>>()),
        "files: fex advert fields"
    );
    if !is_clipboard {
        // Share Hub flow (Windows parity): park the offer in the pending list instead
        // of pulling immediately. The user reviews the list in the Mac Share Hub panel
        // and downloads the checked items; entries can also be dismissed unpulled.
        let name = pending_name(&advert);
        {
            let mut pending = PENDING_OFFERS.lock().unwrap();
            // A re-offer of the same named file (new port/token on retry) replaces the
            // stale entry instead of duplicating it in the list.
            if name != "Shared file" {
                pending.retain(|_, e| pending_name(&e.advert) != name);
            }
            pending.insert(key.clone(), PendingOffer { host, advert: advert.clone(), received_at: Instant::now() });
        }
        info!(port = advert.port, name = %name, "files: shared offer parked in the Share Hub list");
        return;
    }
    info!(clipboard = is_clipboard, port = advert.port, "files: fex offer received; pulling in the background");
    tokio::spawn(async move {
        if let Err(e) = receive(&daemon, host, &advert, is_clipboard, hint).await {
            warn!("files: receive failed: {e:#}");
            let event = json!({ "event": "file_receive_failed", "message": format!("{e:#}") });
            let _ = daemon.from_phone.send((SERVICE_LOCAL_EVENTS, event));
        }
    });
}

/// One entry of a smart-share category reply (svc 100, answering our svc 168
/// cmd 104-110 queries): a file on the phone with its share-relative path.
#[derive(Clone)]
struct ShareCatalogItem {
    name: String,
    path: String,
    size: u64,
    modified: u64,
    kind: u32,
}

/// Latest merged smart-share catalog (cmds 105 recent + 108 documents), by path.
static SHARE_CATALOG: LazyLock<Mutex<(Option<Instant>, Vec<ShareCatalogItem>)>> =
    LazyLock::new(|| Mutex::new((None, Vec::new())));

/// How long a catalog refresh is reused before re-querying the phone.
const CATALOG_REFRESH_TTL: Duration = Duration::from_secs(30);
/// Cap on catalog entries kept/returned (newest first).
const CATALOG_MAX: usize = 200;

/// Handles a service 100 smart-share category reply: parses the `items` array out of
/// the double-encoded `data` payload and merges it into the catalog by path.
pub fn on_share_catalog(data: &Value) {
    let Some(cmd) = data.get("cmd").and_then(Value::as_i64) else { return };
    if !(104..=110).contains(&cmd) {
        return;
    }
    let Some(payload) = data.get("data").and_then(Value::as_str) else { return };
    let Ok(payload) = serde_json::from_str::<Value>(payload) else { return };
    let Some(items) = payload.get("items").and_then(Value::as_array) else { return };
    let mut fresh: Vec<ShareCatalogItem> = Vec::new();
    for item in items {
        let (Some(name), Some(path)) = (
            item.get("name").and_then(Value::as_str),
            item.get("path").and_then(Value::as_str),
        ) else {
            continue;
        };
        fresh.push(ShareCatalogItem {
            name: name.to_owned(),
            path: path.to_owned(),
            size: item.get("fileSize").and_then(Value::as_u64).unwrap_or(0),
            modified: item.get("modifyDate").and_then(Value::as_u64).unwrap_or(0),
            kind: item.get("type").and_then(Value::as_u64).unwrap_or(0) as u32,
        });
    }
    if fresh.is_empty() {
        return;
    }
    let mut guard = SHARE_CATALOG.lock().unwrap();
    let mut by_path: std::collections::HashMap<String, ShareCatalogItem> = guard
        .1
        .iter()
        .map(|e| (e.path.clone(), e.clone()))
        .collect();
    for e in fresh {
        by_path.insert(e.path.clone(), e);
    }
    let mut merged: Vec<ShareCatalogItem> = by_path.into_values().collect();
    merged.sort_by(|a, b| b.modified.cmp(&a.modified).then_with(|| a.path.cmp(&b.path)));
    merged.truncate(CATALOG_MAX);
    *guard = (Some(Instant::now()), merged);
}

/// Sends the smart-share category queries (105 = recent files, 108 = documents) unless
/// the catalog is still fresh, then returns the cached catalog as JSON.
pub fn share_catalog_json(daemon: &Daemon, refresh: bool) -> Value {
    let fresh = SHARE_CATALOG
        .lock()
        .unwrap()
        .0
        .is_some_and(|at| at.elapsed() < CATALOG_REFRESH_TTL);
    if refresh && !fresh && daemon.is_connected() {
        for cmd in [105_i64, 108] {
            let frame = json!({ "ver": "1.0", "cmd": cmd, "data": "{}" });
            let _ = daemon.to_phone.send((168, frame));
        }
        SHARE_CATALOG.lock().unwrap().0 = Some(Instant::now());
    }
    let guard = SHARE_CATALOG.lock().unwrap();
    let age = guard.0.map_or(0, |at| at.elapsed().as_secs());
    let items: Vec<Value> = guard
        .1
        .iter()
        .map(|e| {
            json!({
                "name": e.name, "path": e.path, "size": e.size,
                "modified": e.modified, "kind": e.kind,
            })
        })
        .collect();
    json!({ "ok": true, "items": items, "ageSec": age })
}

/// One file in the phone's Share Hub staging list, as pushed in svc 168 `cmd=2001`
/// sync frames (removed again by `cmd=2002` delete frames). `path` is the phone's
/// absolute `/sdcard/...` path, decoded from the base64 `filePath` field.
#[derive(Clone)]
struct StagedItem {
    file_id: String,
    name: String,
    path: String,
    size: u64,
    kind: u32,
    created: u64,
}

/// The phone-side Share Hub staging list as last synced (fileId -> item, insert order
/// is by creation time at read-out).
static SHARE_STAGED: LazyLock<Mutex<std::collections::HashMap<String, StagedItem>>> =
    LazyLock::new(|| Mutex::new(std::collections::HashMap::new()));

fn b64_decode_loose(s: &str) -> Option<String> {
    use base64::{Engine as _, engine::general_purpose::STANDARD};
    let cleaned: String = s.chars().filter(|c| !c.is_whitespace()).collect();
    STANDARD.decode(cleaned).ok().map(|b| String::from_utf8_lossy(&b).into_owned())
}

/// Handles svc 168 smart-share staging frames: `cmd=2001` carries `syncFileItems`
/// (a full snapshot when `size` equals the item count and is > 1, else incremental
/// adds); `cmd=2002` carries `deleteFileIds` removals (the user cleared/removed
/// entries in the phone's Share Hub panel).
pub fn on_share_staged(data: &Value) {
    let Some(cmd) = data.get("cmd").and_then(Value::as_i64) else { return };
    let Some(inner) = data.get("data").and_then(Value::as_str) else { return };
    let Ok(payload) = serde_json::from_str::<Value>(inner) else { return };
    match cmd {
        2001 => {
            let Some(items) = payload.get("syncFileItems").and_then(Value::as_array) else { return };
            let mut fresh: Vec<StagedItem> = Vec::new();
            for item in items {
                let Some(file_id) = item.get("fileId").and_then(Value::as_str) else { continue };
                let path = item
                    .get("filePath")
                    .and_then(Value::as_str)
                    .and_then(b64_decode_loose)
                    .unwrap_or_default();
                let name = item
                    .get("fileName")
                    .and_then(Value::as_str)
                    .and_then(b64_decode_loose)
                    .filter(|s| !s.is_empty())
                    .unwrap_or_else(|| path.rsplit('/').next().unwrap_or("Shared file").to_owned());
                fresh.push(StagedItem {
                    file_id: file_id.to_owned(),
                    name,
                    path,
                    size: item.get("fileSize").and_then(Value::as_u64).unwrap_or(0),
                    kind: item.get("fileType").and_then(Value::as_u64).unwrap_or(0) as u32,
                    created: item.get("createTime").and_then(Value::as_u64).unwrap_or(0),
                });
            }
            if fresh.is_empty() {
                return;
            }
            let snapshot = payload.get("size").and_then(Value::as_u64).unwrap_or(0) > 1
                && payload.get("size").and_then(Value::as_u64).unwrap_or(0) == fresh.len() as u64;
            let mut staged = SHARE_STAGED.lock().unwrap();
            if snapshot {
                staged.clear();
            }
            let added = fresh.len();
            for item in fresh {
                staged.insert(item.file_id.clone(), item);
            }
            info!(count = staged.len(), added, snapshot, "files: phone Share Hub list synced");
        }
        2002 => {
            let Some(ids) = payload.get("deleteFileIds").and_then(Value::as_array) else { return };
            let mut staged = SHARE_STAGED.lock().unwrap();
            let mut removed = 0;
            for id in ids {
                if let Some(file_id) = id.as_str() {
                    if staged.remove(file_id).is_some() {
                        removed += 1;
                    }
                }
            }
            if removed > 0 {
                info!(remaining = staged.len(), removed, "files: phone Share Hub entries removed");
            }
        }
        _ => {}
    }
}

/// The staged list as JSON (`sharehub_list`'s `staged` field), oldest first.
pub fn staged_list_json() -> Value {
    let mut items: Vec<StagedItem> = SHARE_STAGED.lock().unwrap().values().cloned().collect();
    items.sort_by_key(|e| e.created);
    json!({
        "staged": items.iter().map(|e| json!({
            "fileId": e.file_id, "name": e.name, "path": e.path,
            "size": e.size, "kind": e.kind, "created": e.created,
        })).collect::<Vec<_>>()
    })
}

/// `sharehub_unstage`: remove entries from the staged list locally and tell the phone
/// with a `cmd=2002` frame (mirrors deleting the entry in the phone's Share Hub panel).
pub fn staged_unstage(daemon: &Daemon, ids: &[String]) -> usize {
    let mut staged = SHARE_STAGED.lock().unwrap();
    let mut removed: Vec<String> = Vec::new();
    for id in ids {
        if staged.remove(id).is_some() {
            removed.push(id.clone());
        }
    }
    drop(staged);
    if !removed.is_empty() && daemon.is_connected() {
        let payload = json!({ "deleteFileIds": removed, "size": removed.len() });
        let frame = json!({ "ver": "1.0", "cmd": 2002, "data": payload.to_string() });
        let _ = daemon.to_phone.send((168, frame));
    }
    removed.len()
}

/// A send-files offer parked for the user to review/download from the Share Hub list.
#[derive(Clone)]
struct PendingOffer {
    host: IpAddr,
    advert: FileExSendData,
    received_at: Instant,
}

/// Parked Share Hub offers by dedupe key. Entries expire after 10 minutes (the phone's
/// per-transfer server does not outlive that either).
static PENDING_OFFERS: LazyLock<Mutex<std::collections::HashMap<String, PendingOffer>>> =
    LazyLock::new(|| Mutex::new(std::collections::HashMap::new()));

/// Display name for a pending offer: the advert's file path basename, else its text,
/// else a generic label.
fn pending_name(advert: &FileExSendData) -> String {
    let from_path = advert.file_path.rsplit('/').next().unwrap_or_default();
    if !from_path.is_empty() {
        return from_path.to_owned();
    }
    if !advert.text.trim().is_empty() {
        return advert.text.trim().to_owned();
    }
    "Shared file".to_owned()
}

/// Prune expired pending offers and return the live ones sorted oldest first.
fn pending_pruned() -> Vec<(String, PendingOffer)> {
    let mut pending = PENDING_OFFERS.lock().unwrap();
    pending.retain(|_, e| e.received_at.elapsed() < Duration::from_secs(600));
    let mut list: Vec<(String, PendingOffer)> = pending
        .iter()
        .map(|(id, e)| (id.clone(), e.clone()))
        .collect();
    list.sort_by_key(|(_, e)| e.received_at);
    list
}

/// `sharehub_list` reply: the pending offers the Mac Share Hub panel shows.
pub fn pending_list_json() -> Value {
    let now = Instant::now();
    let rows: Vec<Value> = pending_pruned()
        .into_iter()
        .map(|(id, e)| {
            let mut row = json!({ "id": id, "name": pending_name(&e.advert) });
            row["ageSec"] = json!(now.duration_since(e.received_at).as_secs());
            row
        })
        .collect();
    json!({ "ok": true, "pending": rows })
}

/// `sharehub_dismiss`: drop entries from the Share Hub list without downloading.
pub fn pending_dismiss(ids: &[String]) -> usize {
    let mut pending = PENDING_OFFERS.lock().unwrap();
    let mut removed = 0;
    for id in ids {
        if pending.remove(id).is_some() {
            removed += 1;
        }
    }
    removed
}

/// `sharehub_download`: pull the checked offers in the background (one spawn per
/// entry; success removes the entry, failure puts it back and emits the usual
/// `file_receive_failed` local event through `receive`'s caller pattern below).
pub fn pending_download(daemon: std::sync::Arc<Daemon>, ids: &[String]) -> (usize, usize) {
    let mut taken: Vec<(String, PendingOffer)> = Vec::new();
    {
        let mut pending = PENDING_OFFERS.lock().unwrap();
        for id in ids {
            if let Some(e) = pending.remove(id) {
                taken.push((id.clone(), e));
            }
        }
    }
    let missing = ids.len().saturating_sub(taken.len());
    let accepted = taken.len();
    for (id, entry) in taken {
        let daemon = daemon.clone();
        tokio::spawn(async move {
            let PendingOffer { host, advert, .. } = entry;
            match receive(&daemon, host, &advert, false, None).await {
                Ok(()) => {}
                Err(e) => {
                    warn!("files: Share Hub download failed: {e:#}");
                    let event = json!({ "event": "file_receive_failed", "message": format!("{e:#}") });
                    let _ = daemon.from_phone.send((SERVICE_LOCAL_EVENTS, event));
                    // Back on the list so the user can retry or dismiss it.
                    PENDING_OFFERS
                        .lock()
                        .unwrap()
                        .insert(id, PendingOffer { host, advert, received_at: Instant::now() });
                }
            }
        });
    }
    (accepted, missing)
}

async fn receive(
    daemon: &Daemon,
    host: IpAddr,
    advert: &FileExSendData,
    is_clipboard: bool,
    hint: Option<ClipHint>,
) -> Result<()> {
    let pulled = client::pull_files(&advert.offer(host), MAX_TRANSFER_BYTES).await?;
    let entries: Vec<PulledFile> = match pulled.archive {
        Some(archive) => {
            let entries = tokio::task::spawn_blocking(move || zip::read_all(&archive))
                .await
                .context("zip reader task")??;
            entries.into_iter().map(|e| PulledFile { name: e.name, data: e.data }).collect()
        }
        None => pulled.files,
    };
    if entries.is_empty() {
        bail!("the transfer contained no files");
    }

    if is_clipboard && is_image_clip(&entries, hint.as_ref()) {
        let dir = clipboard_cache_dir();
        let stored = tokio::task::spawn_blocking(move || store_files(&entries, &dir))
            .await
            .context("clipboard image writer task")??;
        if let Some(file) = stored.first()
            && let Err(e) = set_clipboard_image(&file.path).await
        {
            warn!("files: writing the image to the clipboard failed: {e:#}");
        }
        publish(daemon, "clipboard_image", stored);
        return Ok(());
    }

    if is_clipboard {
        let dir = daemon.receive_dir();
        let stored = tokio::task::spawn_blocking(move || store_files(&entries, &dir))
            .await
            .context("clipboard file writer task")??;
        let paths: Vec<PathBuf> = stored.iter().map(|f| f.path.clone()).collect();
        if let Err(e) = set_clipboard_files(&paths).await {
            warn!("files: putting the received files on the clipboard failed: {e:#}");
        }
        publish(daemon, "clipboard_files", stored);
        return Ok(());
    }

    let dir = daemon.receive_dir();
    let stored = tokio::task::spawn_blocking(move || store_files(&entries, &dir))
        .await
        .context("file writer task")??;
    publish(daemon, "files", stored);
    Ok(())
}

/// Whether a clipboard clip is a single image that should go straight onto the pasteboard.
fn is_image_clip(entries: &[PulledFile], hint: Option<&ClipHint>) -> bool {
    if entries.len() != 1 {
        return false;
    }
    hint.is_some_and(|h| h.is_image) || clipboard::is_image_name(&entries[0].name)
}

/// Records the stored files in the status snapshot and emits the local `files_received` event.
fn publish(daemon: &Daemon, kind: &str, stored: Vec<StoredFile>) {
    if stored.is_empty() {
        return;
    }
    let bytes: u64 = stored.iter().map(|f| f.size).sum();
    let names: Vec<String> = stored.iter().map(|f| f.name.clone()).collect();
    let paths: Vec<String> = stored.iter().map(|f| f.path.display().to_string()).collect();
    let rows: Vec<(String, String, u64)> = stored
        .iter()
        .map(|f| (f.name.clone(), f.path.display().to_string(), f.size))
        .collect();
    daemon.status.record_received(kind, rows);
    info!(kind, files = stored.len(), bytes, "files: received from phone");
    let event = json!({
        "event": "files_received",
        "kind": kind,
        "count": stored.len(),
        "names": names,
        "paths": paths,
        "totalBytes": bytes,
        "receiveDir": daemon.receive_dir().display().to_string(),
    });
    let _ = daemon.from_phone.send((SERVICE_LOCAL_EVENTS, event));
}

/// Builds the service 2 `FileExSendData` offer for a PC→phone transfer.
///
/// Shape based on the phone's own service 2 offers: `ver: "1.0.0"`, inner `serviceId: 0`,
/// `autoDownload: false`, 44-char base64 token. The inner `cmd` is `1` for a PC→phone offer:
/// the phone's receiver ignores an offer with `cmd: 2` (the value the phone itself sends when
/// *it* is the sender) and only connects when `cmd` is `1` (OBSERVED on a device).
fn outgoing_offer_advert(port: u16, fingerprint: &str, token: &str) -> Value {
    json!({
        "ver": "1.0.0",
        "cmd": 1,
        "serviceId": 0,
        "port": port,
        "fingerprint": fingerprint,
        "token": token,
        "autoDownload": false,
        "specifiedPath": false,
        "errorcode": 0,
    })
}

/// Starts a fex server for the selected local paths, advertises a service 2 `FileExSendData`
/// offer to the connected phone, and reports completion or failure as local `-1` events
/// (`files_sent` / `file_send_failed`). Filenames, paths and tokens never go to the daemon log.
pub async fn send_files(daemon: Arc<Daemon>, raw_paths: &[String]) -> Result<Value> {
    if !daemon.is_connected() {
        bail!("phone not connected");
    }
    if raw_paths.is_empty() {
        bail!("no files selected");
    }
    let paths: Vec<PathBuf> = raw_paths.iter().filter(|p| !p.is_empty()).map(PathBuf::from).collect();
    if paths.is_empty() {
        bail!("no files selected");
    }
    let files = tokio::task::spawn_blocking(move || collect_outgoing_files(&paths))
        .await
        .context("file scan task")??;

    let bind_ip = IpAddr::V4(std::net::Ipv4Addr::UNSPECIFIED);
    let prepared = server::prepare(
        files,
        daemon.identity.device_id.clone(),
        daemon.identity.device_name.clone(),
        bind_ip,
        true,
    )
    .await?;
    let info = prepared.info.clone();

    let advert = outgoing_offer_advert(info.port, &info.fingerprint, &info.token);
    daemon
        .to_phone
        .send((SERVICE_FILE_EX, advert))
        .context("queueing file offer to phone")?;

    info!(
        files = info.file_count,
        bytes = info.total_bytes,
        zip_bytes = info.zip_size,
        port = info.port,
        "files: offered transfer to phone"
    );

    let names = info.file_names.clone();
    let count = info.file_count;
    let total_bytes = info.total_bytes;
    let task_id = info.task_id.clone();
    tokio::spawn(async move {
        match prepared.run(server::DEFAULT_TIMEOUT).await {
            Outcome::Complete => {
                let event = json!({
                    "event": "files_sent",
                    "taskId": task_id,
                    "count": count,
                    "names": names,
                    "totalBytes": total_bytes,
                });
                let _ = daemon.from_phone.send((SERVICE_LOCAL_EVENTS, event));
            }
            Outcome::Failed(reason) => {
                warn!("files: send failed: {reason}");
                let event = json!({
                    "event": "file_send_failed",
                    "taskId": task_id,
                    "count": count,
                    "names": names,
                    "message": reason,
                });
                let _ = daemon.from_phone.send((SERVICE_LOCAL_EVENTS, event));
            }
            Outcome::TimedOut => {
                warn!("files: send timed out waiting for the phone");
                let event = json!({
                    "event": "file_send_failed",
                    "taskId": task_id,
                    "count": count,
                    "names": names,
                    "message": "The phone did not accept the transfer in time.",
                });
                let _ = daemon.from_phone.send((SERVICE_LOCAL_EVENTS, event));
            }
        }
    });

    Ok(json!({
        "ok": true,
        "message": format!("offering {} file{} to phone", info.file_count, if info.file_count == 1 { "" } else { "s" }),
        "taskId": info.task_id,
        "fileCount": info.file_count,
        "totalBytes": info.total_bytes,
    }))
}

/// Resolves user-selected files and directories into flat outgoing entries with unique archive
/// names. Skips symlinks and enforces the file-count and total-byte caps.
pub fn collect_outgoing_files(roots: &[PathBuf]) -> Result<Vec<OutgoingFile>> {
    let mut out = Vec::new();
    let mut used_names = std::collections::HashSet::new();
    let mut total_bytes: u64 = 0;

    for root in roots {
        if !root.is_absolute() {
            bail!("send_files requires absolute paths");
        }
        let meta = std::fs::symlink_metadata(root).with_context(|| "reading selected item")?;
        if meta.file_type().is_symlink() {
            continue;
        }
        if meta.is_file() {
            let base = root
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("file")
                .to_owned();
            push_outgoing_file(root, &base, meta.len(), &mut used_names, &mut total_bytes, &mut out)?;
        } else if meta.is_dir() {
            let dir_name = root
                .file_name()
                .and_then(|s| s.to_str())
                .unwrap_or("folder");
            collect_dir(root, root, dir_name, 0, &mut used_names, &mut total_bytes, &mut out)?;
        }
    }

    if out.is_empty() {
        bail!("no regular files found in the selection");
    }
    Ok(out)
}

fn collect_dir(
    root: &Path,
    dir: &Path,
    root_name: &str,
    depth: usize,
    used_names: &mut std::collections::HashSet<String>,
    total_bytes: &mut u64,
    out: &mut Vec<OutgoingFile>,
) -> Result<()> {
    if depth > MAX_DEPTH {
        return Ok(());
    }
    let mut entries: Vec<PathBuf> = std::fs::read_dir(dir)
        .context("reading selected folder")?
        .filter_map(|e| e.ok().map(|e| e.path()))
        .collect();
    entries.sort();
    for path in entries {
        let meta = match std::fs::symlink_metadata(&path) {
            Ok(m) => m,
            Err(_) => continue,
        };
        if meta.file_type().is_symlink() {
            continue;
        }
        if meta.is_dir() {
            collect_dir(root, &path, root_name, depth + 1, used_names, total_bytes, out)?;
        } else if meta.is_file() {
            let rel = path.strip_prefix(root).unwrap_or(&path);
            let rel_str = rel
                .components()
                .filter_map(|c| c.as_os_str().to_str())
                .collect::<Vec<_>>()
                .join("/");
            let name = format!("{root_name}/{rel_str}");
            push_outgoing_file(&path, &name, meta.len(), used_names, total_bytes, out)?;
        }
    }
    Ok(())
}

fn push_outgoing_file(
    path: &Path,
    desired_name: &str,
    size: u64,
    used_names: &mut std::collections::HashSet<String>,
    total_bytes: &mut u64,
    out: &mut Vec<OutgoingFile>,
) -> Result<()> {
    if out.len() >= server::MAX_FILES {
        bail!("too many files in selection (limit {})", server::MAX_FILES);
    }
    *total_bytes = total_bytes.saturating_add(size);
    let limit_mb = server::DEFAULT_MAX_BYTES / (1024 * 1024);
    if *total_bytes > server::DEFAULT_MAX_BYTES {
        bail!("selection is over the {limit_mb} MB transfer limit (split it into smaller transfers)");
    }
    let name = unique_archive_name(desired_name, used_names);
    let mime_type = server::guess_mime(path).to_owned();
    out.push(OutgoingFile { name, path: path.to_path_buf(), size, mime_type });
    Ok(())
}

fn unique_archive_name(desired: &str, used: &mut std::collections::HashSet<String>) -> String {
    if used.insert(desired.to_owned()) {
        return desired.to_owned();
    }
    let p = Path::new(desired);
    let parent = p.parent().and_then(|x| x.to_str()).unwrap_or("");
    let stem = p.file_stem().and_then(|x| x.to_str()).unwrap_or("file");
    let ext = p.extension().and_then(|x| x.to_str());
    for n in 1..=100_000u32 {
        let base = match ext {
            Some(ext) => format!("{stem} ({n}).{ext}"),
            None => format!("{stem} ({n})"),
        };
        let candidate = if parent.is_empty() { base } else { format!("{parent}/{base}") };
        if used.insert(candidate.clone()) {
            return candidate;
        }
    }
    desired.to_owned()
}

/// Sanitises one path component: never empty/`.`/`..`, no separators/NUL/control chars/colons,
/// capped in length. Returns `None` when nothing usable remains.
fn sanitize_component(raw: &str) -> Option<String> {
    if raw.is_empty() || raw == "." || raw == ".." {
        return None;
    }
    let mut out = String::with_capacity(raw.len());
    for ch in raw.chars() {
        if ch == '\0' || ch == '/' || ch == '\\' || ch == ':' || ch.is_control() {
            out.push('_');
        } else {
            out.push(ch);
        }
    }
    let trimmed = out.trim_end_matches([' ', '.']);
    if trimmed.is_empty() {
        return None;
    }
    Some(truncate_bytes(trimmed, 200))
}

fn truncate_bytes(s: &str, max: usize) -> String {
    if s.len() <= max {
        return s.to_owned();
    }
    let mut end = max;
    while end > 0 && !s.is_char_boundary(end) {
        end -= 1;
    }
    s[..end].to_owned()
}

/// A safe relative path inside a destination directory. Rejects absolute paths and any `..`
/// component; sanitises each remaining component.
pub fn safe_relative_path(name: &str) -> Option<PathBuf> {
    if name.is_empty() || name.len() > 4096 {
        return None;
    }
    if name.starts_with('/') || name.starts_with('\\') {
        return None;
    }
    let mut out = PathBuf::new();
    let mut depth = 0usize;
    for raw in name.split(['/', '\\']) {
        if raw.is_empty() || raw == "." {
            continue;
        }
        if raw == ".." {
            return None;
        }
        let comp = sanitize_component(raw)?;
        out.push(comp);
        depth += 1;
        if depth > MAX_DEPTH {
            return None;
        }
    }
    (!out.as_os_str().is_empty()).then_some(out)
}

/// A collision-free path for `rel` under `dir` (`name (1).ext`, `name (2).ext`, …).
fn unique_path(dir: &Path, rel: &Path) -> PathBuf {
    let parent = rel.parent().unwrap_or_else(|| Path::new(""));
    let file = rel.file_name().and_then(|s| s.to_str()).unwrap_or("file");
    let mut candidate = dir.join(rel);
    if !candidate.exists() {
        return candidate;
    }
    let base = Path::new(file);
    let stem = base.file_stem().and_then(|s| s.to_str()).unwrap_or("file");
    let ext = base.extension().and_then(|s| s.to_str());
    for n in 1..=100_000u32 {
        let name = match ext {
            Some(ext) => format!("{stem} ({n}).{ext}"),
            None => format!("{stem} ({n})"),
        };
        candidate = dir.join(parent).join(name);
        if !candidate.exists() {
            return candidate;
        }
    }
    dir.join(rel)
}

fn write_atomic(path: &Path, data: &[u8]) -> Result<()> {
    if let Some(parent) = path.parent() {
        std::fs::create_dir_all(parent).context("creating a destination subfolder")?;
    }
    let file_name = path.file_name().and_then(|s| s.to_str()).unwrap_or("file");
    let parent = path.parent().unwrap_or_else(|| Path::new("."));
    let tmp = parent.join(format!(".{file_name}.{}.part", std::process::id()));
    let result = (|| {
        let mut f = File::create(&tmp)?;
        f.write_all(data)?;
        f.sync_all()?;
        std::fs::rename(&tmp, path)
    })();
    if let Err(e) = result {
        let _ = std::fs::remove_file(&tmp);
        return Err(e).context("writing the saved file");
    }
    Ok(())
}

/// Writes the pulled entries into `dir`, returning what was saved. Unsafe names are skipped, as
/// are transfers over the file-count or total-uncompressed-size limits. Existing files are never
/// overwritten: a collision gets a ` (n)` suffix.
pub fn store_files(entries: &[PulledFile], dir: &Path) -> Result<Vec<StoredFile>> {
    if entries.len() > MAX_FILES {
        bail!("the transfer lists {} files (limit {MAX_FILES})", entries.len());
    }
    let total: u64 = entries.iter().map(|e| e.data.len() as u64).sum();
    if total > MAX_EXTRACTED_BYTES {
        bail!("the transfer is {total} bytes uncompressed (limit {MAX_EXTRACTED_BYTES})");
    }
    std::fs::create_dir_all(dir).context("creating the receive folder")?;
    let _guard = SAVE_LOCK.lock().unwrap();
    let mut out = Vec::new();
    for entry in entries {
        let Some(rel) = safe_relative_path(&entry.name) else {
            warn!("files: skipping an entry with an unsafe name");
            continue;
        };
        let path = unique_path(dir, &rel);
        write_atomic(&path, &entry.data)?;
        let saved_name = path
            .strip_prefix(dir)
            .ok()
            .and_then(|p| p.to_str())
            .unwrap_or_else(|| rel.to_str().unwrap_or("file"))
            .to_owned();
        out.push(StoredFile { name: saved_name, path, size: entry.data.len() as u64 });
    }
    Ok(out)
}

/// Where clipboard images are cached before being put on the pasteboard.
pub fn clipboard_cache_dir() -> PathBuf {
    crate::platform::cache_dir().join("clipboard")
}

/// Puts an image file on the local clipboard.
#[cfg(target_os = "macos")]
async fn set_clipboard_image(path: &Path) -> Result<()> {
    let helper = crate::platform::helper_binary("smartconnect-mac-helper");
    if helper.is_file() {
        let status = Command::new(&helper)
            .arg("pasteboard-copy-image")
            .arg(path)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .await
            .context("starting smartconnect-mac-helper pasteboard-copy-image")?;
        anyhow::ensure!(status.success(), "pasteboard-copy-image exited with {status}");
        return Ok(());
    }
    warn!("files: smartconnect-mac-helper not found; clipboard image not placed on the pasteboard");
    Ok(())
}

/// Puts a file clip's saved files on the local clipboard as file URLs.
#[cfg(target_os = "macos")]
async fn set_clipboard_files(paths: &[PathBuf]) -> Result<()> {
    let helper = crate::platform::helper_binary("smartconnect-mac-helper");
    if helper.is_file() {
        let list: Vec<String> = paths.iter().map(|p| p.display().to_string()).collect();
        let payload = serde_json::to_vec(&list)?;
        let mut child = Command::new(&helper)
            .arg("pasteboard-copy-files")
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .context("starting smartconnect-mac-helper pasteboard-copy-files")?;
        if let Some(mut stdin) = child.stdin.take() {
            stdin.write_all(&payload).await?;
            drop(stdin);
        }
        let status = child.wait().await?;
        anyhow::ensure!(status.success(), "pasteboard-copy-files exited with {status}");
        return Ok(());
    }
    warn!("files: smartconnect-mac-helper not found; clipboard files not placed on the pasteboard");
    Ok(())
}

#[cfg(target_os = "linux")]
async fn set_clipboard_image(path: &Path) -> Result<()> {
    let data = tokio::fs::read(path).await?;
    let mime = if path.extension().and_then(|e| e.to_str()).is_some_and(|e| e.eq_ignore_ascii_case("png")) {
        "image/png"
    } else {
        "application/octet-stream"
    };
    let mut child = Command::new("wl-copy")
        .args(["--type", mime])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .context("starting wl-copy")?;
    let mut stdin = child.stdin.take().context("wl-copy stdin")?;
    stdin.write_all(&data).await?;
    drop(stdin);
    let status = child.wait().await?;
    anyhow::ensure!(status.success(), "wl-copy exited with {status}");
    Ok(())
}

#[cfg(target_os = "linux")]
async fn set_clipboard_files(paths: &[PathBuf]) -> Result<()> {
    let mut list = String::new();
    for path in paths {
        list.push_str(&path_to_file_url(path));
        list.push_str("\r\n");
    }
    let mut child = Command::new("wl-copy")
        .args(["--type", "text/uri-list"])
        .stdin(Stdio::piped())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .context("starting wl-copy")?;
    let mut stdin = child.stdin.take().context("wl-copy stdin")?;
    stdin.write_all(list.as_bytes()).await?;
    drop(stdin);
    let status = child.wait().await?;
    anyhow::ensure!(status.success(), "wl-copy exited with {status}");
    Ok(())
}

#[cfg(target_os = "linux")]
fn path_to_file_url(path: &Path) -> String {
    let mut out = String::from("file://");
    for b in path.to_string_lossy().bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'/' | b'-' | b'.' | b'_' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn scratch(tag: &str) -> PathBuf {
        let d = std::env::temp_dir().join(format!("smartconnect-files-test-{tag}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&d);
        d
    }

    #[test]
    fn outgoing_offer_uses_cmd_one_for_the_phone_receiver() {
        let advert = outgoing_offer_advert(54321, "ab", "tok");
        assert_eq!(advert["cmd"], json!(1));
        assert_eq!(advert["ver"], json!("1.0.0"));
        assert_eq!(advert["serviceId"], json!(0));
        assert_eq!(advert["port"], json!(54321));
        assert_eq!(advert["fingerprint"], json!("ab"));
        assert_eq!(advert["token"], json!("tok"));
        assert_eq!(advert["autoDownload"], json!(false));
        assert_eq!(advert["specifiedPath"], json!(false));
        assert_eq!(advert["errorcode"], json!(0));
    }

    #[test]
    fn parses_clipboard_and_regular_offers() {
        let clip = json!({
            "requestId": "5", "serviceId": 9, "port": 50000, "fingerprint": "ab", "token": "",
            "text": "", "autoDownload": false, "specifiedPath": false, "filePath": "", "errorcode": 0
        });
        let a = FileExSendData::from_data(&clip).unwrap();
        assert!(a.is_clipboard(None));
        assert_eq!(a.port, 50000);
        assert_eq!(a.offer(std::net::IpAddr::V4(std::net::Ipv4Addr::LOCALHOST)).fingerprint, "ab");

        // A historical shape with requestId 5 but inner serviceId 0 is still clipboard when a
        // service 9 PULL is pending.
        let mut old = clip.clone();
        old["serviceId"] = json!(0);
        let a = FileExSendData::from_data(&old).unwrap();
        assert!(!a.is_clipboard(None));
        let hint = ClipHint { clip_id: 7, is_image: true, names: vec!["a.jpg".into()] };
        assert!(a.is_clipboard(Some(&hint)));

        let regular = json!({ "requestId": "r1", "serviceId": 2, "port": 50111, "fingerprint": "cd", "errorcode": 0 });
        let a = FileExSendData::from_data(&regular).unwrap();
        assert!(!a.is_clipboard(Some(&hint)));

        assert!(FileExSendData::from_data(&json!({ "port": 0, "fingerprint": "x" })).is_none());
        assert!(FileExSendData::from_data(&json!({ "port": 123, "fingerprint": "" })).is_none());
        assert!(FileExSendData::from_data(&json!({ "port": 123, "fingerprint": "x", "errorcode": 3 })).is_none());
    }

    #[test]
    fn safe_paths_block_traversal_and_unsafe_characters() {
        assert_eq!(safe_relative_path("photo.jpg"), Some(PathBuf::from("photo.jpg")));
        assert_eq!(safe_relative_path("dir/sub/a.txt"), Some(PathBuf::from("dir/sub/a.txt")));
        assert_eq!(safe_relative_path("a\\b.txt"), Some(PathBuf::from("a/b.txt")));
        assert_eq!(safe_relative_path("a:b?.txt"), Some(PathBuf::from("a_b?.txt")));
        for bad in ["", "/etc/passwd", "\\windows", "../evil", "a/../../evil", "a/..", "..."] {
            assert!(safe_relative_path(bad).is_none(), "{bad:?}");
        }
    }

    #[test]
    fn stores_atomically_with_unique_names_and_skips_unsafe_entries() {
        let dir = scratch("store");
        let entries = vec![
            PulledFile { name: "a.txt".into(), data: b"one".to_vec() },
            PulledFile { name: "a.txt".into(), data: b"two".to_vec() },
            PulledFile { name: "../evil.txt".into(), data: b"bad".to_vec() },
            PulledFile { name: "sub/b.txt".into(), data: b"three".to_vec() },
        ];
        let first = store_files(&entries, &dir).unwrap();
        assert_eq!(first.len(), 3);
        assert_eq!(first[0].name, "a.txt");
        assert_eq!(first[1].name, "a (1).txt");
        assert_eq!(first[2].name, "sub/b.txt");
        assert_eq!(std::fs::read(dir.join("a.txt")).unwrap(), b"one");
        assert_eq!(std::fs::read(dir.join("a (1).txt")).unwrap(), b"two");
        assert_eq!(std::fs::read(dir.join("sub/b.txt")).unwrap(), b"three");
        assert!(!dir.parent().unwrap().join("evil.txt").exists());

        // A second transfer gets another suffix instead of overwriting.
        let again = store_files(&entries[..1], &dir).unwrap();
        assert_eq!(again[0].name, "a (2).txt");
        assert_eq!(std::fs::read(dir.join("a.txt")).unwrap(), b"one");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn caps_file_count() {
        let dir = scratch("caps");
        let too_many: Vec<PulledFile> = (0..=MAX_FILES)
            .map(|i| PulledFile { name: format!("{i}.txt"), data: vec![] })
            .collect();
        let err = store_files(&too_many, &dir).unwrap_err();
        assert!(format!("{err:#}").contains("limit"), "{err:#}");
        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn collects_outgoing_files_and_folders_with_unique_names() {
        let dir = scratch("outgoing");
        let a = dir.join("a");
        let b = dir.join("b");
        std::fs::create_dir_all(a.join("sub")).unwrap();
        std::fs::create_dir_all(&b).unwrap();
        let f1 = a.join("photo.jpg");
        let f2 = b.join("photo.jpg");
        let f3 = a.join("sub/note.txt");
        std::fs::write(&f1, b"111").unwrap();
        std::fs::write(&f2, b"2222").unwrap();
        std::fs::write(&f3, b"hi").unwrap();

        let files = collect_outgoing_files(&[f1, f2]).unwrap();
        assert_eq!(files.len(), 2);
        assert_eq!(files[0].name, "photo.jpg");
        assert_eq!(files[0].mime_type, "image/jpeg");
        assert_eq!(files[1].name, "photo (1).jpg");

        let folder = collect_outgoing_files(&[a]).unwrap();
        assert_eq!(folder.len(), 2);
        assert_eq!(folder[0].name, "a/photo.jpg");
        assert_eq!(folder[1].name, "a/sub/note.txt");
        assert!(collect_outgoing_files(&[PathBuf::from("relative.txt")]).is_err());

        // One byte over the 256 MB transfer cap is rejected before a zip or offer is prepared.
        let big = dir.join("big.bin");
        let f = std::fs::File::create(&big).unwrap();
        f.set_len(server::DEFAULT_MAX_BYTES + 1).unwrap();
        drop(f);
        let err = collect_outgoing_files(&[big]).unwrap_err();
        assert!(format!("{err:#}").contains("256 MB"), "{err:#}");
        let _ = std::fs::remove_dir_all(&dir);
    }
}
