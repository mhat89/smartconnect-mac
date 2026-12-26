# Vendored mini-speakers sink (Phone Audio)

Sources of the external Bluetooth A2DP sink daemon used by the Phone page's
**Phone Audio** button, vendored from
<https://github.com/nathanblatter/mini-speakers> at commit
`763947f330c38ee4ed0cfa68fc500b100d316ec7`, MIT licensed (see `LICENSE` in this
directory, © 2026 Nathan Blatter).

Only the single-Mac sink is built (`bt_a2dp_sink.m` + `direct_audio.h` +
`web_ui.h`); the dual-Mac UDP receiver (`bt_udp_rx.c`) and menu-bar companions are
not included. `macapp/build.sh` compiles it per architecture when Homebrew ffmpeg
libraries are present for that architecture (like the GStreamer webcam helper) and
bundles the binary plus the one-time `enable-bt-sink.sh` / `disable-bt-sink.sh`
scripts under `Contents/Resources/mini-speakers/`. The binary links ffmpeg's
libavcodec/libavutil/libswresample dynamically, so a machine without ffmpeg needs
`brew install ffmpeg` for the Phone Audio button to launch it.

Local patch: `bt_a2dp_sink.m` retries publishing the A2DP SDP record for up to
~15 s (30 × 500 ms) instead of exiting on the first failure.

Operational note (verified on macOS 15.8.5): if the sink is ever SIGKILLed, its SDP
record stays claimed inside `bluetoothd` and every later publish fails with
"Failed to publish A2DP Sink SDP record on PSM 0x0019" until `bluetoothd` restarts
(re-run upstream `enable-bt-sink.sh`). Stop the sink gracefully instead — SIGTERM
(the app toggle, Ctrl+C in a terminal) removes its records cleanly.

To update: copy the new upstream files over this directory (keep `LICENSE` and this
note), re-apply the publish-retry patch, rebuild, and re-verify on a device.
