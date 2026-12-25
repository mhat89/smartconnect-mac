use anyhow::{Context, Result};
use serde::Deserialize;
use std::path::Path;
use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::net::UnixStream;
use tokio::time::{timeout, Duration};

use crate::cert::NfsIdentity;
use crate::platform::control_socket;

const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(15);

/// Perform the cmd=1001 handshake via the daemon's control socket.
///
/// Wire flow (confirmed from live capture):
/// 1. Send the `cmd:"send"` frame to service 168 — this tells the daemon to forward the
///    handshake request to the phone.
/// 2. Send `cmd:"watch"` for service 168 — subscribe to the phone's reply on this connection.
///    The daemon sends `{"ok":true}` ack, then one `{"service":168,"data":{...}}` per reply.
/// 3. Wait for the watch line whose `data.cmd == 1001` and whose inner `data.data` has
///    `type == 1` (the phone's response to our type-0 "browse phone" request).
///
/// Returns `(phone_ip, mount_port, nfs_port, phone_fingerprint, export_path)`.
pub async fn do_handshake(
    identity: &NfsIdentity,
    handshake_type: u8, // 0 = browse phone, 1 = serve to phone
    nfs_dependency: u32,
    _state_dir: &Path,
) -> Result<(String, u16, u16, String, String)> {
    let socket_path = control_socket();

    let mut stream = timeout(HANDSHAKE_TIMEOUT, UnixStream::connect(&socket_path))
        .await
        .context("connect to daemon control socket timed out")?
        .with_context(|| format!("connect to daemon control socket at {}", socket_path.display()))?;

    // The inner request is double-encoded: the daemon forwards `data.data` as a raw string
    // to the phone, so it must be a JSON string, not an object.
    let req_data_str = serde_json::to_string(&serde_json::json!({
        "type": handshake_type,
        "dt2type": 2,            // SOCKET_SSL
        "nfs_dependency": nfs_dependency,
        "fp": identity.fingerprint,
    })).context("serialize inner request")?;

    let send_frame = serde_json::json!({
        "cmd": "send",
        "service": 168,
        "data": {
            "ver": "1.0",
            "cmd": 1001,
            "data": req_data_str,   // must be a JSON string, not an object
        }
    });

    // Order matters: send FIRST so the daemon forwards the request to the phone, THEN subscribe
    // to watch. The phone replies within milliseconds; both frames travel over the same TCP
    // connection so the daemon buffers the reply until we subscribe.
    let send_str = serde_json::to_string(&send_frame).context("serialize send frame")?;
    stream.write_all(send_str.as_bytes()).await.context("write send frame")?;
    stream.write_all(b"\n").await.context("write newline")?;

    // Now subscribe to service 168 replies.
    let watch_frame = r#"{"cmd":"watch","services":[168]}"#;
    stream.write_all(watch_frame.as_bytes()).await.context("write watch request")?;
    stream.write_all(b"\n").await.context("write newline")?;

    // Read lines until we get the phone's reply to cmd=1001.
    let mut reader = BufReader::new(stream);
    let mut line = String::new();

    loop {
        line.clear();
        let n = timeout(HANDSHAKE_TIMEOUT, reader.read_line(&mut line))
            .await
            .context("read response timeout")?
            .context("read response")?;

        if n == 0 {
            anyhow::bail!("daemon closed the connection during handshake");
        }

        let trimmed = line.trim();
        if trimmed.is_empty() {
            continue;
        }

        // The watch-ack line {"ok":true,"message":"watching"} — skip it.
        // The send-ack line {"ok":true,"message":"sent"} — skip it.
        // The frame we want: {"service":168,"data":{"cmd":1001,"ver":"1.0","data":"<json>"}}
        let v: serde_json::Value = match serde_json::from_str(trimmed) {
            Ok(v) => v,
            Err(e) => {
                tracing::debug!("handshake: ignoring unparseable line: {e}");
                continue;
            }
        };

        // Check it is a service-168 watch event.
        if v.get("service").and_then(|s| s.as_i64()) != Some(168) {
            continue;
        }

        let data = match v.get("data") {
            Some(d) => d,
            None => continue,
        };

        // data.cmd must be 1001.
        if data.get("cmd").and_then(|c| c.as_i64()) != Some(1001) {
            continue;
        }

        // data.data is a JSON-encoded string containing the phone's HandshakeResponse.
        let inner_str = match data.get("data").and_then(|d| d.as_str()) {
            Some(s) => s,
            None => {
                tracing::debug!("handshake: data.data is not a string; skipping");
                continue;
            }
        };

        let resp: HandshakeResponse = match serde_json::from_str(inner_str) {
            Ok(r) => r,
            Err(e) => {
                tracing::debug!("handshake: could not parse inner response: {e}");
                continue;
            }
        };

        tracing::debug!(
            inner_type = resp.handshake_type,
            ip = %resp.ip,
            port = resp.port,
            nfsport = resp.nfsport,
            "handshake: received phone response"
        );

        // The phone replies with type=1 regardless of which direction we requested.
        // Accept any type here — the important field is the connection info.
        return Ok((
            resp.ip,
            resp.port,
            resp.nfsport,
            resp.fp,
            resp.path,
        ));
    }
}

/// Phone's response to the cmd=1001 handshake (the inner double-encoded JSON string).
#[derive(Deserialize, Debug)]
#[allow(non_snake_case)]
struct HandshakeResponse {
    #[serde(rename = "type")]
    handshake_type: u8,
    path: String,
    port: u16,
    nfsport: u16,
    fp: String,
    ip: String,
}
