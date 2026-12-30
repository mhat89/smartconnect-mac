# Phone as a display on macOS (service 202)

## What

The Mac's screen can be shown on the phone in Smart Connect's full-screen display view
(mirror + extend verified live on 2026-12-30; extend creates its own virtual display).
Started from the macOS app's **Main**/**Extend** buttons (menu-bar panel and Phone page,
mode stored in `phoneDisplayMode`) or from the phone (`cmd 50`); stopped by the same
buttons or from the phone (`cmd 52`). Touch on the phone injects into the Mac.

## How

- New `display/` crate (`smartconnect-display`): AVFoundation screen capture →
  H.264 (`x264enc`, constrained-baseline) → `rtph264pay` → `webrtcbin` answerer.
  The phone stays the WebRTC offerer (receive-only A/V + `touchDataChannel`).
- Signalling rides the daemon control socket like the other helpers: `watch` 202 in,
  one fresh one-shot connection per `send` out (see the watch-connection gotcha below).
- Daemon wiring: `Helpers::start_display/stop_display/display_status` in
  `src/helpers_macos.rs` (Linux twin kept in parity), `display_start/stop/status`
  control commands in `src/control.rs`, `answer_display` spawns the helper on the
  phone's `cmd 50`. The single-instance flock lives in the runtime dir.
- App: Main/Extend quick actions + Phone-page buttons via `DaemonClient`
  (`toggleDisplay(mode:)` — same mode stops, other mode restarts in that mode);
  the Settings picker (`phoneDisplayMode`) stays as the stored default.
  `macapp/build.sh` builds/bundles the helper behind the same GStreamer gate as the webcam.
- Input: `display/src/input.rs` decodes the phone's touch/mouse/keyboard/pen packets,
  translates gestures (tap/drag/long-press/scroll), and posts CGEvents into the
  captured display's bounds. Daemon spawns the helper with `--display-index 0|1`
  matching mirror/extend.
- Extend virtual display: at offer time the helper creates a `CGVirtualDisplay`
  (`display/src/virtual_display.rs` + `.m`, private CoreGraphics API) at the phone
  panel's landscape size, waits for its bounds to settle (a fresh one reports 1×1),
  and captures that display (found by CG display ID) stretched to the same size —
  the phone fills the screen with no letterbox bars. Released when the session ends.
  Creation failure falls back to a second physical display, then the main one.

```mermaid
sequenceDiagram
    participant App
    participant D as smartconnectd
    participant H as smartconnect-display
    participant P as Phone
    App->>D: display_start {mode}
    D->>H: spawn --mode mirror
    H->>P: svc 202 cmd 0 (shareType, sessionId)
    P->>H: cmd 5 offer + cmd 7 orientation
    H->>P: cmd 1 answer + cmd 2 candidates
    P-->>H: H.264/SRTP session, touch data channel
```

## Why / gotchas found live

- **Sends must not use the `watch` connection.** The daemon's watch handler streams
  frames and never reads further commands from that socket, so the first version's
  `cmd 0` was silently dropped (only the fresh-connection `cmd 26` stop ever arrived).
- **`cmd 0` is sent once.** Repeating it while the phone is still connecting gets
  `cmd 66 "pc ss is already started"`. A locked phone answers
  `cmd 68 "device lock rejected"` — the phone must be unlocked for a start.
- **Capture is a mode, not a device.** `avfvideosrc capture-screen=true` +
  `device-index=N`; a DeviceMonitor search for "Capture screen N" finds nothing.
  Extend therefore needs a real second display on this Mac (no vkms equivalent).
- **webrtcbin ordering:** pipeline to READY before `set-remote-description`
  (NULL answers "webrtcbin is closed"), PLAYING only after the answer; request the
  send pad *unnamed* with H.264 RTP caps and pin its transceiver to sendonly with
  those codec preferences (an explicit `sink_0` name locked the transceiver to
  m-line 0, the phone's audio section).
- Only the phone's chosen H.264 payload type (constrained-baseline,
  packetization-mode 1) is kept in the trimmed offer; the answer goes back as a
  nested JSON string `{"type":"answer","sdp":…}`.
- Screen Recording permission applies to the app/helper identity: capture from the
  bundled helper was verified working; if it ever returns black frames, grant
  SmartConnect under System Settings → Privacy & Security → Screen Recording.

## Not yet

Touch input **is** injected (`display/src/input.rs`): the raw SCTP payloads are
tapped off `sctpdec`'s source pads (data-channel string messages arrive truncated
at the first NUL), translated against the captured display's bounds, and posted as
CGEvents — tap = left click, move past a threshold = left drag, hold ≥ 600 ms =
right click, two fingers = scroll; mouse/pen/keyboard packets are translated too.
Verified live on a real phone (671 touch packets → 650 actions in one session).
Resolution picks (`cmd 70`) and landscape rotation resize the stream in place;
portrait rotation keeps the landscape stream (letterboxed by the phone — start
Extend while holding the phone landscape so its view is created landscape); no PC
audio is sent (`setAudio:false`).
Protocol details: `docs/protocol/phone-as-display.md`.
