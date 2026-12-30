//! Local control socket (`$XDG_RUNTIME_DIR/smartconnectd.sock`) for desktop UIs and the CLI.
//! One command per line; replies are JSON lines:
//! - `status`     → the current `PhoneStatus`
//! - `subscribe`  → the current status, then one line per change, until the client hangs up
//! - `connect`    → `{"ok":bool,"message":…}` (dial the phone's `/readyfor/mdns`)
//! - `disconnect` → `{"ok":bool,"message":…}`
//! - `pair`       → `{"ok":bool,"message":…,"qr":"<svg path>"}` (fresh invite for a new phone)
//! - `files_status` / `files_mount` / `files_unmount` → the phone-storage macFUSE mount state
//!   (volumes under `/Volumes`, shown in the Finder sidebar); `files_mount` mounts, `files_unmount`
//!   stops the helper (see `files_mount.rs`)
//! - `{"cmd":"dnd","on":bool}` → asks the phone to stop pushing notifications to this PC (svc 25 `cmd 6`)
//! - `{"cmd":"send_files","paths":["/abs/path",…]}` → starts a fex server and offers the files on svc 2
//! - `{"cmd":"watch","services":[…]}` → `{"service":N,"data":…}` per phone frame of those services;
//!   an empty list means every phone service. Daemon-local events use the reserved id
//!   [`crate::proto::SERVICE_LOCAL_EVENTS`] (-1) and are only sent when that id is listed, e.g.
//!   `{"service":-1,"data":{"event":"notification_action","kind":"action",…}}`
//!   (`notifications::click_event`) or `{"event":"files_received",…}` (`file_transfer`).

use std::path::PathBuf;
use std::sync::Arc;

use anyhow::{Context, Result};
use serde_json::json;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::{UnixListener, UnixStream};
use tokio::sync::broadcast::error::RecvError;
use tracing::warn;

use crate::discovery;
use crate::server::Daemon;

pub fn socket_path() -> PathBuf {
    crate::platform::control_socket()
}

pub async fn serve(daemon: Arc<Daemon>) -> Result<()> {
    crate::sms::spawn_collector(daemon.clone());
    let path = socket_path();
    let _ = std::fs::remove_file(&path);
    let listener = UnixListener::bind(&path).with_context(|| format!("binding {}", path.display()))?;
    loop {
        let (stream, _) = listener.accept().await?;
        let daemon = daemon.clone();
        tokio::spawn(async move {
            if let Err(e) = handle(daemon, stream).await {
                warn!("control: {e:#}");
            }
        });
    }
}

async fn handle(daemon: Arc<Daemon>, stream: UnixStream) -> Result<()> {
    let (rd, mut wr) = stream.into_split();
    let mut lines = BufReader::new(rd).lines();
    while let Some(line) = lines.next_line().await? {
        // JSON commands carry arguments: {"cmd":"reply","key":…,"text":…}
        if let Ok(v) = serde_json::from_str::<serde_json::Value>(&line) {
            // {"cmd":"watch","services":[1,15]}: stream {"service":N,"data":…} for those phone services.
            if v.get("cmd").and_then(serde_json::Value::as_str) == Some("watch") {
                let services: Vec<i64> = v
                    .get("services")
                    .and_then(serde_json::Value::as_array)
                    .map(|a| a.iter().filter_map(serde_json::Value::as_i64).collect())
                    .unwrap_or_default();
                let mut frames = daemon.from_phone.subscribe();
                wr.write_all(b"{\"ok\":true,\"message\":\"watching\"}\n").await?;
                loop {
                    match frames.recv().await {
                        Ok((svc, data)) if watched(&services, svc) => {
                            let line = json!({ "service": svc, "data": data });
                            wr.write_all(format!("{line}\n").as_bytes()).await?;
                        }
                        Ok(_) | Err(RecvError::Lagged(_)) => {}
                        Err(RecvError::Closed) => return Ok(()),
                    }
                }
            }
            if let Some(cmd) = v.get("cmd").and_then(serde_json::Value::as_str)
                && cmd.starts_with("gallery_")
            {
                let reply = crate::gallery::command(&daemon, &v).await;
                wr.write_all(format!("{reply}\n").as_bytes()).await?;
                continue;
            }
            if v.get("cmd").and_then(serde_json::Value::as_str) == Some("send_files") {
                let paths: Vec<String> = v
                    .get("paths")
                    .and_then(serde_json::Value::as_array)
                    .map(|a| a.iter().filter_map(serde_json::Value::as_str).map(str::to_owned).collect())
                    .unwrap_or_default();
                let reply = match crate::file_transfer::send_files(daemon.clone(), &paths).await {
                    Ok(val) => val.to_string(),
                    Err(e) => json!({ "ok": false, "message": format!("{e:#}") }).to_string(),
                };
                wr.write_all(format!("{reply}\n").as_bytes()).await?;
                continue;
            }
            let reply = json_command(daemon.clone(), &v);
            wr.write_all(format!("{reply}\n").as_bytes()).await?;
            continue;
        }
        let reply = match line.trim() {
            "" => continue,
            "status" => daemon.status.snapshot(),
            "subscribe" => {
                let mut changes = daemon.status.subscribe();
                wr.write_all(format!("{}\n", daemon.status.snapshot()).as_bytes()).await?;
                loop {
                    match changes.recv().await {
                        Ok(json) => wr.write_all(format!("{json}\n").as_bytes()).await?,
                        Err(RecvError::Lagged(_)) => {
                            wr.write_all(format!("{}\n", daemon.status.snapshot()).as_bytes()).await?
                        }
                        Err(RecvError::Closed) => return Ok(()),
                    }
                }
            }
            "connect" => {
                let (ok, message) = discovery::connect_now(&daemon).await;
                if !ok {
                    // The user wants to be connected: keep trying in the background (backoff,
                    // presence probes, Bluetooth-on / network-up nudges).
                    daemon.spawn_auto_reconnect("Connect didn't get through yet");
                }
                json!({ "ok": ok, "message": message }).to_string()
            }
            "disconnect" => {
                let ok = daemon.disconnect();
                let message = if ok { "disconnected" } else { "not connected" };
                json!({ "ok": ok, "message": message }).to_string()
            }
            "pair" => match daemon.new_pairing_qr() {
                Ok(qr) => json!({ "ok": true, "message": "scan this QR in Smart Connect", "qr": qr }).to_string(),
                Err(e) => json!({ "ok": false, "message": format!("{e:#}") }).to_string(),
            },
            // File Station / macFUSE mounts (see files_mount.rs): the phone's exports mounted
            // under /Volumes so Finder lists them in the sidebar. The Send files pane polls the
            // first and drives the other two.
            "files_status" => daemon.files.status().to_string(),
            "files_mount" => daemon.files.mount(&daemon.phone_name()).to_string(),
            "files_unmount" => daemon.files.unmount().to_string(),
            other => json!({ "ok": false, "message": format!("unknown command {other:?}") }).to_string(),
        };
        wr.write_all(format!("{reply}\n").as_bytes()).await?;
    }
    Ok(())
}

/// `watch` filter: the listed services, or every phone service for an empty list. Daemon-local
/// event ids (negative) are only delivered when listed explicitly.
fn watched(services: &[i64], svc: i64) -> bool {
    services.contains(&svc) || (services.is_empty() && svc >= 0)
}

/// SMS `requestId`s: the phone echoes them in its send acks, so they must be
/// unique per send (shared by `sms_send` and notification replies to SMS).
fn next_sms_request_id() -> i64 {
    static NEXT_REQ: std::sync::atomic::AtomicI64 = std::sync::atomic::AtomicI64::new(1);
    (std::process::id() as i64 % 1000) * 100_000 + NEXT_REQ.fetch_add(1, std::sync::atomic::Ordering::SeqCst)
}

fn json_command(daemon: std::sync::Arc<Daemon>, v: &serde_json::Value) -> String {
    let s = |k: &str| v.get(k).and_then(serde_json::Value::as_str).unwrap_or_default();
    let wants_sync = |v: &serde_json::Value| v.get("sync").and_then(serde_json::Value::as_bool).unwrap_or(true);
    match s("cmd") {
        "reply" => {
            let (key, text) = (s("key"), s("text"));
            if !daemon.is_connected() {
                return json!({ "ok": false, "message": "phone not connected" }).to_string();
            }
            if key.is_empty() || text.trim().is_empty() {
                return json!({ "ok": false, "message": "empty reply" }).to_string();
            }
            // Synthetic SMS notifications (`sms|<kind>|<id>|<thread>`, see
            // sms.rs): reply through the Messages service, not a phone
            // notification RemoteInput action.
            if let Some(thread) = key.strip_prefix("sms|").and_then(|r| r.rsplit('|').next()) {
                let to = {
                    let st = crate::sms::store().lock().unwrap();
                    st.thread(thread).last().map(|m| m.counterpart().to_owned()).unwrap_or_default()
                };
                if to.is_empty() {
                    return json!({ "ok": false, "message": "unknown SMS thread for this notification" }).to_string();
                }
                let req = next_sms_request_id();
                let _ = daemon.to_phone.send((crate::sms::SERVICE_MESSAGE, crate::sms::send_sms(req, &[to.clone()], text, -1)));
                return json!({ "ok": true, "message": "sms reply handed to phone", "requestId": req, "to": to }).to_string();
            }
            let svc = daemon.status.notification_service(key).unwrap_or(crate::notifications::SERVICE_NOTIFY);
            let _ = daemon.to_phone.send((svc, crate::notifications::reply_command(key, text)));
            json!({ "ok": true, "message": "reply sent" }).to_string()
        }
        // {"cmd":"notif_mute","pkg":"com.example","mute":true|false}: per-app mute list (no pkg: list it).
        "notif_mute" => crate::notifications::mute_command(v).to_string(),
        // {"cmd":"notif_clear","keys":[...]} (or a single "key"): forget notifications the user
        // cleared in the desktop UI, so they stay gone after a restart.
        "notif_clear" => {
            let mut keys: Vec<String> = v
                .get("keys")
                .and_then(serde_json::Value::as_array)
                .into_iter()
                .flatten()
                .filter_map(|item| item.as_str())
                .map(str::to_owned)
                .collect();
            if keys.is_empty() {
                if let Some(key) = v.get("key").and_then(serde_json::Value::as_str) {
                    keys.push(key.to_owned());
                }
            }
            let removed = daemon.status.clear_notifications(&keys);
            json!({ "ok": true, "removed": removed }).to_string()
        }
        // {"cmd":"dnd","on":true|false}: ask the phone to stop sending notifications to this PC.
        "dnd" => {
            let Some(on) = v.get("on").and_then(serde_json::Value::as_bool) else {
                return json!({ "ok": false, "message": "dnd needs on (true or false)" }).to_string();
            };
            daemon.set_dnd(on);
            json!({
                "ok": true,
                "message": if on { "do not disturb on" } else { "do not disturb off" },
                "dnd": on
            })
            .to_string()
        }
        // {"cmd":"set_receive_dir","path":"/absolute/folder"}: where phone→Mac files are saved.
        "set_receive_dir" => {
            let path = s("path");
            if path.is_empty() {
                return json!({ "ok": false, "message": "set_receive_dir needs path" }).to_string();
            }
            match daemon.set_receive_dir(std::path::PathBuf::from(path)) {
                Ok(dir) => json!({
                    "ok": true,
                    "message": "receive folder updated",
                    "receiveDir": dir.display().to_string()
                })
                .to_string(),
                Err(e) => json!({ "ok": false, "message": format!("{e:#}") }).to_string(),
            }
        }
        // {"cmd":"send","service":N,"data":{…}}: forward a service message to the phone.
        "send" => {
            let (Some(svc), Some(data)) = (v.get("service").and_then(serde_json::Value::as_i64), v.get("data")) else {
                return json!({ "ok": false, "message": "send needs service and data" }).to_string();
            };
            // A helper's svc 25 `cap` (e.g. cross control's in-use bit for "26") would replace the
            // phone's whole tile map: merge it into the daemon's map and send the full map instead.
            if svc == crate::proto::SERVICE_DEVICE_STATUS {
                if let Some(cap) = data.get("cap").and_then(serde_json::Value::as_object) {
                    daemon.cap_overrides.lock().unwrap().extend(cap.iter().map(|(k, v)| (k.clone(), v.clone())));
                    if daemon.is_connected() {
                        let _ = daemon.to_phone.send((svc, daemon.device_status()));
                    }
                    return json!({ "ok": true, "message": "merged into the device status map" }).to_string();
                }
            }
            if !daemon.is_connected() {
                return json!({ "ok": false, "message": "phone not connected" }).to_string();
            }
            // A notification click sent by a desktop client: announce it like the daemon's own clicks.
            if let Some(ev) = crate::notifications::click_event(svc, data) {
                let _ = daemon.from_phone.send((crate::proto::SERVICE_LOCAL_EVENTS, ev));
            }
            let _ = daemon.to_phone.send((svc, data.clone()));
            json!({ "ok": true, "message": "sent" }).to_string()
        }
        // {"cmd":"serve_start","dir":"/absolute/folder","label":"/Name","readOnly":false}:
        // export a Mac folder to the phone (smartconnect-files serve; see files_serve.rs).
        "serve_start" => {
            let dir = s("dir");
            if dir.is_empty() {
                return json!({ "ok": false, "message": "serve_start needs dir" }).to_string();
            }
            let read_only = v.get("readOnly").and_then(serde_json::Value::as_bool).unwrap_or(false);
            daemon
                .files_serve
                .start(std::path::Path::new(&dir), s("label"), read_only)
                .to_string()
        }
        // {"cmd":"serve_stop"}: stop exporting the folder to the phone.
        "serve_stop" => daemon.files_serve.stop().to_string(),
        // Clipboard history (texts copied on the phone) for the Share Hub picker.
        "clipboard_history" => {
            let items: Vec<serde_json::Value> = daemon
                .clipboard
                .history()
                .iter()
                .map(|(id, text)| json!({ "id": id, "text": text }))
                .collect();
            json!({ "ok": true, "items": items }).to_string()
        }
        // {"cmd":"clipboard_apply","id":N}: put a history entry back on the Mac clipboard.
        "clipboard_apply" => {
            let id = v.get("id").and_then(serde_json::Value::as_i64).unwrap_or(0);
            let ok = daemon.clipboard.apply_history(id);
            json!({ "ok": ok, "message": if ok { "copied to the Mac clipboard" } else { "no such clipboard entry" } }).to_string()
        }
        // {"cmd":"clipboard_send","text":"…"}: send text to the phone's clipboard.
        "clipboard_send" => {
            let text = s("text");
            if text.is_empty() {
                return json!({ "ok": false, "message": "clipboard_send needs text" }).to_string();
            }
            daemon.clipboard.send_local_text(text.to_owned());
            json!({ "ok": true, "message": "sent to the phone clipboard" }).to_string()
        }
        // Phone-as-display (svc 202): start/stop/query the display sender helper.
        "display_start" => {
            let mode = s("mode");
            let mode = if mode == "extend" { "extend" } else { "mirror" };
            daemon.helpers.start_display(mode).to_string()
        }
        "display_stop" => daemon.helpers.stop_display().to_string(),
        "display_status" => daemon.helpers.display_status().to_string(),
        // Share Hub pending list (phone→Mac offers awaiting the user's download choice)
        // plus the phone's staged Share Hub list (svc 168 cmd 2001/2002 sync).
        "sharehub_list" => {
            let mut out = crate::file_transfer::pending_list_json();
            if let serde_json::Value::Object(ref mut map) = out {
                if let serde_json::Value::Object(staged) = crate::file_transfer::staged_list_json() {
                    map.extend(staged);
                }
            }
            out.to_string()
        }
        // {"cmd":"sharehub_unstage","ids":[...]}: remove staged entries (and tell the phone).
        "sharehub_unstage" => {
            let ids: Vec<String> = v
                .get("ids")
                .and_then(serde_json::Value::as_array)
                .map(|a| a.iter().filter_map(|x| x.as_str().map(str::to_owned)).collect())
                .unwrap_or_default();
            let removed = crate::file_transfer::staged_unstage(&daemon, &ids);
            json!({ "ok": true, "removed": removed }).to_string()
        }
        // Smart-share catalog (recent + documents on the phone) for the Share Hub list;
        // refresh:true re-queries the phone (throttled in the daemon), reply lands async.
        "sharehub_catalog" => {
            let refresh = v.get("refresh").and_then(serde_json::Value::as_bool).unwrap_or(false);
            crate::file_transfer::share_catalog_json(&daemon, refresh).to_string()
        }
        "sharehub_download" => {
            let ids: Vec<String> = v
                .get("ids")
                .and_then(serde_json::Value::as_array)
                .map(|a| a.iter().filter_map(|x| x.as_str().map(str::to_owned)).collect())
                .unwrap_or_default();
            let (accepted, missing) = crate::file_transfer::pending_download(daemon.clone(), &ids);
            json!({ "ok": accepted > 0 || missing == 0, "accepted": accepted, "missing": missing }).to_string()
        }
        "sharehub_dismiss" => {
            let ids: Vec<String> = v
                .get("ids")
                .and_then(serde_json::Value::as_array)
                .map(|a| a.iter().filter_map(|x| x.as_str().map(str::to_owned)).collect())
                .unwrap_or_default();
            let removed = crate::file_transfer::pending_dismiss(&ids);
            json!({ "ok": true, "removed": removed }).to_string()
        }
        // {"cmd":"serve_status"}: is a folder currently being served to the phone?
        "serve_status" => daemon.files_serve.status().to_string(),
        // SMS (svc 204, see sms.rs). Requests are fire-and-forget; data lands in `sms_state`.
        "sms_state" => crate::sms::store().lock().unwrap().snapshot().to_string(),
        "sms_send" | "sms_mark_read" if !daemon.is_connected() => {
            json!({ "ok": false, "message": "phone not connected" }).to_string()
        }
        // {"cmd":"sms_threads"}: returns the cached conversation list. Unless `"sync":false`,
        // also starts a phone sync when connected (the local backup answers immediately).
        "sms_threads" => {
            if wants_sync(&v) && daemon.is_connected() {
                crate::sms::request_sync(&daemon);
            }
            let st = crate::sms::store().lock().unwrap();
            json!({ "ok": true, "enabled": st.enabled(), "threads": st.threads() }).to_string()
        }
        // {"cmd":"sms_thread","thread":"<address or thread key>"}: cached messages, oldest first.
        // Unless `"sync":false` and the phone is connected, also asks it to re-send its SMS list.
        "sms_thread" => {
            let key = [s("thread"), s("number")].into_iter().find(|k| !k.is_empty()).unwrap_or_default();
            if key.is_empty() {
                return json!({ "ok": false, "message": "sms_thread needs thread" }).to_string();
            }
            if wants_sync(&v) && daemon.is_connected() {
                let _ = daemon.to_phone.send((crate::sms::SERVICE_MESSAGE, crate::sms::request_messages(crate::sms::KIND_SMS)));
            }
            let st = crate::sms::store().lock().unwrap();
            json!({ "ok": true, "thread": crate::sms::thread_key(key), "messages": st.thread(key) }).to_string()
        }
        // {"cmd":"sms_send","number":"+91…"|"thread":"<key>","text":"…"}
        "sms_send" => {
            let text = s("text");
            let to = if !s("number").is_empty() {
                s("number").to_owned()
            } else {
                let st = crate::sms::store().lock().unwrap();
                st.thread(s("thread")).last().map(|m| m.counterpart().to_owned()).unwrap_or_default()
            };
            if to.is_empty() || text.trim().is_empty() {
                return json!({ "ok": false, "message": "sms_send needs number (or known thread) and text" }).to_string();
            }
            let req = next_sms_request_id();
            let _ = daemon.to_phone.send((crate::sms::SERVICE_MESSAGE, crate::sms::send_sms(req, &[to.clone()], text, -1)));
            json!({ "ok": true, "message": "sms handed to phone", "requestId": req, "to": to }).to_string()
        }
        // {"cmd":"sms_mark_read","id":N} (SMS id from sms_thread)
        "sms_mark_read" => {
            let Some(id) = v.get("id").and_then(serde_json::Value::as_i64) else {
                return json!({ "ok": false, "message": "sms_mark_read needs id" }).to_string();
            };
            let _ = daemon.to_phone.send((crate::sms::SERVICE_MESSAGE, crate::sms::mark_read(id, crate::sms::KIND_SMS, true)));
            json!({ "ok": true, "message": "sent" }).to_string()
        }
        other => json!({ "ok": false, "message": format!("unknown command {other:?}") }).to_string(),
    }
}

/// Client side: send one command to the running daemon and print its JSON answer
/// (`subscribe` keeps printing until interrupted).
pub async fn request(cmd: &str) -> Result<()> {
    let path = socket_path();
    let stream = UnixStream::connect(&path)
        .await
        .with_context(|| format!("is smartconnectd running? ({})", path.display()))?;
    let (rd, mut wr) = stream.into_split();
    wr.write_all(format!("{cmd}\n").as_bytes()).await?;
    let mut lines = BufReader::new(rd).lines();
    while let Some(line) = lines.next_line().await? {
        println!("{line}");
        if cmd != "subscribe" {
            break;
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::watched;
    use crate::proto::SERVICE_LOCAL_EVENTS;

    #[test]
    fn local_events_only_when_listed() {
        assert!(watched(&[], 15), "empty list = every phone service");
        assert!(!watched(&[], SERVICE_LOCAL_EVENTS), "local events are opt-in");
        assert!(watched(&[15, SERVICE_LOCAL_EVENTS], SERVICE_LOCAL_EVENTS));
        assert!(watched(&[1, 15], 15));
        assert!(!watched(&[1, 15], 5));
    }
}
