# Webcam in-app live preview (macOS)

## What

Added an in-app live preview path for `smartconnect-webcam` on macOS: decoded H.264 frames from the phone's camera are re-encoded as JPEG and broadcast over a unix socket (`$TMPDIR/smartconnect/webcam-preview.sock`), which the Swift menu-bar app reads and displays in `WebcamLiveCanvas`. Previously the only macOS outputs were the OBS Virtual Camera (`Output::Camera`), a native window, or v4l2/PipeWire — none of which show frames inside SmartConnect.app itself.

## How

**`webcam/src/main.rs`**
- New `PreviewServer`: binds `webcam-preview.sock`, accepts unix-stream clients, and broadcasts length-prefixed JPEG frames (`[u32 be len][jpeg bytes]`) via a sync channel (capacity raised 2 → 8) so the GStreamer handoff thread never blocks on a slow reader. Keeps the latest frame so a late-joining client gets it immediately.
- New `preview_branch_desc()`: GStreamer branch `videoconvert → videoscale (≤1280×720) → videorate → I420 → jpegenc quality=76 → fakesink name=preview_sink`. The fakesink's `handoff` signal feeds `PreviewServer::send`.
- `output_chain()` returns the preview branch directly for `Output::Preview`, or tees it alongside the main output (v4l2/PipeWire/camera/window) when `--preview` is passed.
- `attach_preview_sink()` connects the fakesink's `handoff` signal and now logs a warning if `preview_sink` is not found in the bin.
- `LiveState`: atomically writes `$TMPDIR/smartconnect/webcam-state.json` (phase, cameraId, torchOn, zoom, zoomMax, fps, size, error) so the Swift app reflects real-time camera state.
- `parse_camera_state()` in `webcam/src/proto.rs`: extracts camera id/torch/zoom/zoomMax from the phone's `cmd 5` payload.

**`macapp/SmartConnectApp.swift`**
- `WebcamController` gains `available`, `maxZoom`, `cameraId`, `torchOn`, `phase`, `fps`, `decodedSize`, `frame`, `quality`, `outputMode`, `mirrored` published properties.
- `start()` always passes `--preview` for `preview`/`camera`/`window`/`auto` output modes so the preview server starts regardless of output mode.
- `ensurePreviewReader()` / `previewLoop()`: connects to `webcam-preview.sock`, reads length-prefixed JPEG frames, decodes with `NSImage(data:)`, and publishes `self.frame` on the main actor.
- `WebcamLiveCanvas` displays `cam.frame` with mirroring for the front camera.
- `binaryURL` resolves `smartconnect-webcam` from the app bundle first, then `$PATH`, with a `missingBinaryHint` when GStreamer wasn't built in.

## Why

The phone's Webcam tile and PC-initiated start both work (WebRTC session establishes, camera light turns on), but the in-app preview pane showed only a shimmer/connecting state — no frames reached Swift. The `--preview` flag was not passed when `outputMode == "preview"` (relying on Rust's `out == Output::Preview` fallback), and there was no diagnostics if the fakesink handoff was never wired. This change makes preview explicit, adds a log when `preview_sink` is missing, and increases the frame channel so slow UI readers don't cause drops.

## Diagram

```mermaid
flowchart LR
    Phone["Phone camera (H.264 1280x720)"] -->|"WebRTC DTLS-SRTP"| W["smartconnect-webcam"]
    W -->|"decode → scale → jpegenc"| PS[("PreviewServer<br/>webcam-preview.sock")]
    PS -->|"length-prefixed MJPEG"| SA["Swift app<br/>previewLoop()"]
    SA -->|"NSImage → WebcamLiveCanvas"| UI["In-app live preview"]
    W -->|"webcam-state.json"| SA
    W -->|"v4l2 / PipeWire / OBS Camera"| Other["Other outputs (optional tee)"]
```

## Verification

- `cargo check -p smartconnect-mac -p smartconnect-files`: clean
- `cargo build --release --workspace` with the GStreamer .pkg framework (`PKG_CONFIG_PATH` + `-Wl,-rpath,.../GStreamer.framework/.../lib`): clean, no warnings. Swift app recompiled with `swiftc -parse-as-library -O -swift-version 5`.
- **Live-preview socket bug (diagnosed from Console.app + webcam log):** the app connected to `webcam-preview.sock` but every read failed with `frames=0`. On macOS a socket accepted from the non-blocking listener inherits `O_NONBLOCK`, so `write_frame` failed part-way through each ~200 KB JPEG with `WouldBlock` and the client was dropped before the app could read a whole frame. Fixed by `stream.set_nonblocking(false)` on accepted preview clients in `PreviewServer`, plus `EAGAIN`/`EWOULDBLOCK` retry in the Swift `readExact` (5 s deadline).
- End-to-end on a real Motorola: with `--start --output preview --preview`, an external unix-socket client received complete JPEG frames (SOI `ffd8`, ~186 KB each) from `webcam-preview.sock`, and the in-app preview then displayed live video.
- Preview quality bump: `jpegenc quality` 76 → 90, preview cap 1280×720 → 1920×1080 (ceiling only; the phone sends 1280×720), and the default quality preset `high` → `max` (15 Mbit/s) in both `webcam/src/main.rs` and the Swift `WebcamController` default. Rebuilt release binaries installed into the app bundle and re-signed (`codesign --verify` OK); a stored `webcam.json`/defaults value of `max` overrides the new default.
