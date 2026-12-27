# Phone media audio to Mac speakers (external mini-speakers launch)

## What

The Phone page gains a **Phone Audio** toggle (next to Cast to TV) that launches/stops
the external `bt_a2dp_sink` daemon from
[mini-speakers](https://github.com/nathanblatter/mini-speakers) (MIT), turning this Mac
into a Bluetooth A2DP sink speaker so the phone's media sound plays on the Mac's
speakers. Verified end-to-end on a Motorola phone + this Mac: AVDTP completes,
`48/44.1 kHz stereo` streams, AVRCP volume/now-playing works.

## Why external

- Smart Connect streams are video-only here; the phone-audio forwarding handshake
  (what a PC sends to make the phone send media audio) was never captured on the wire
  (even the mod fork's toggle is pre-wired only), so audio cannot ride the Smart
  Connect stream yet.
- macOS has no A2DP sink API; mini-speakers implements one with private-API swizzling
  after disabling `bluetoothd`'s A2DP source via an undocumented debug preference
  (`enable-bt-sink.sh`, sudo, persists across reboots). It needs that one-time,
  privileged step plus a user-built binary (links system/Homebrew ffmpeg) — launching
  the user's own build keeps this MIT app out of the sudo/private-API business, same
  pattern as Cast to TV (MirrorCast).

## How

`SpeakerLauncher` in `macapp/SmartConnectApp.swift`:

- Resolve: `$SMARTCONNECT_SPEAKER_BIN` → `~/mini-speakers/bt_a2dp_sink` →
  `/usr/local/bin/bt_a2dp_sink` → `/opt/homebrew/bin/bt_a2dp_sink` → `bt_a2dp_sink` on
  `$PATH`.
- Running state via `pgrep -f <resolved path>`; toggle launches the binary with
  stdout/stderr appended to `~/Library/Logs/SmartConnect/bt-a2dp-sink.log` (in a
  detached task, checking it stayed up) or `pkill -f <path>` to stop.
- Status line tells the user to select the Mac as media output on the phone, and warns
  that this Mac's own Bluetooth audio output stays disabled while the sink is enabled
  (restore with mini-speakers' `disable-bt-sink.sh`).

On the phone, a previously paired Mac may need **Forget + re-pair** while the sink is
running so Android re-reads the SDP records and shows the Media audio toggle
(cached services from before the sink existed hide it).

## Bundled build (later addition)

The sink binary now also ships inside the app bundle when the build machine has ffmpeg:

- Sources vendored under `vendor/mini-speakers/` (MIT, upstream commit `763947f`),
  with a `README.vendor.md` provenance note.
- `macapp/build.sh` compiles `bt_a2dp_sink` per architecture only when that arch's
  Homebrew ffmpeg libraries exist (`/opt/homebrew` for arm64, `/usr/local` for x86_64)
  — same optional pattern as the GStreamer webcam helper — copies it to
  `Contents/MacOS/bt_a2dp_sink`, signs it nested, and bundles the enable/disable
  scripts + LICENSE under `Contents/Resources/mini-speakers/`.
- `SpeakerLauncher.resolve()` prefers `$SMARTCONNECT_SPEAKER_BIN`, then the bundled
  binary, then a user clone on disk / `$PATH`. The binary still links ffmpeg's
  libavcodec/libavutil/libswresample dynamically, so the receiving Mac needs
  `brew install ffmpeg` at runtime; the toggle's failure message says so.
- The one-time `enable-bt-sink.sh` (sudo) is still a manual user step — the bundled
  copy in Resources is there for convenience, the app does not run it.

## Single-instance guarantee

Two sink processes can never publish usefully at once (the second fails or steals the
media channel), and a manually started terminal sink is invisible to a path-based
running check. The toggle therefore tracks **its own** launched PID: ON with a foreign
instance running stops that instance first (SIGTERM, so it removes its SDP records;
SIGKILL only if it ignores SIGTERM — which risks the orphaned-record wedge described
above), waits for it to exit, then launches ours; OFF stops everything sink-shaped.
The status line says when a manual instance was replaced.

## Verification

- mini-speakers builds on this Intel Mac (macOS 15.8.5; its Makefile's Homebrew paths
  are Apple-Silicon-flavoured but clang finds ffmpeg in /usr/local), sink publishes
  A2DP/AVRCP, and a Motorola phone streams media audio to it (AVDTP START, RTP packets,
  AVRCP now-playing) — author-verified set was iPhone/Switch on macOS 27, Android now
  also confirmed working here.
- `macapp/build.sh --arch x86_64 --install` builds `bt_a2dp_sink`, bundles and signs
  it (verified in `/Applications/SmartConnect.app`), app launches clean.
- SmartConnect button: **verified on device** — toggling Phone Audio on publishes the
  sink, the Motorola connects media audio and streams (44.1 kHz stereo, `START
  accepted`), toggling off exits cleanly, and the next on publishes again (three
  consecutive cycles in the log). One operational caveat found the hard way: if the
  sink is ever SIGKILLed, its SDP record stays claimed in `bluetoothd` and every
  later publish fails with result 402 until `bluetoothd` restarts (re-run
  `enable-bt-sink.sh`); the app toggle stops it with SIGTERM, which removes the
  records cleanly.
- Status: ✅ integrated as external launch (bundled when built with ffmpeg),
  verified with a real phone.
