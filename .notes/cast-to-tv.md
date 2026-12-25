# Cast to TV on macOS (external MirrorCast launch)

## What

The Phone page gains a **Cast to TV** button (next to Mirror screen / Mobile desktop,
i.e. where the Linux app puts it in its Display tab). Clicking it launches the external
**MirrorCast** app (DLNA/UPnP mirroring to smart TVs) if installed, or quits it if
already running, with a status line explaining what happened.

## Why external, and why MirrorCast

Four candidate projects were checked (2026-12-26):

- **mycrl/hylarana** — its own cast protocol (SRT/UDP), not Miracast; TVs would need a
  Hylarana receiver app. Heavy deps (dynamic ffmpeg 7.1, CEF). MIT, but no interop win.
- **greensteindesign/mirrorcast-macos** — native macOS menu-bar app that mirrors the
  Mac screen to DLNA/UPnP smart TVs (the practical macOS answer to Miracast; macOS has
  no Miracast sender API). Its PolyForm **Noncommercial** license forbids bundling it
  into this MIT app, so it is launched as an external tool — the same pattern the Linux
  project uses for `gnome-network-displays`.
- **zitlem/AirShow** — a *receiver* (phone → Mac), GPLv3. Wrong direction.
- **jihtsan/MirrorBridge** — Android → Mac via adb/scrcpy. Different feature; congruent
  mirroring already exists here over the Smart Connect protocol.

## How

`CastLauncher` in `macapp/SmartConnectApp.swift`:

- Resolve order: `$SMARTCONNECT_CAST_BIN` → `MirrorCast.app` in `/Applications` or
  `~/Applications` → `MirrorCast` executable on `$PATH`.
- Running state via `NSWorkspace.runningApplications` matching bundle id
  `design.greenstein.mirrorcast`; toggle launches (via `openApplication` for bundles,
  `Process` with null stdio for binaries) or terminates it.
- When nothing is found, the Phone page status line shows the download URL
  (github.com/greensteindesign/mirrorcast-macos/releases). MirrorCast itself handles
  TV discovery, screen capture (Screen Recording permission), profiles per TV, and
  optional BlackHole audio routing.

## Verification

- App builds warning-free; button state reflects MirrorCast's running state.
- Status: 🟡 launched-on-demand integration; actual TV playback depends on the
  externally installed MirrorCast app and the user's TV (untested here — no MirrorCast
  install or DLNA TV in the dev environment).
