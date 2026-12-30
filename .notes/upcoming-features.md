# Upcoming features (researched, not yet implemented)

Researched 2026-12-30 from `jitunayak/smart-connect-mac` (MIT, macOS) and
`Lalitmukesh69/smartconnect-Linux` (GPL-3.0 — concepts only, do not copy code).
Most of those repos' feature lists already exist in this fork (same upstream roots);
the gaps below are the candidates worth adding, roughly in priority order.

## 1. USB connection mode (CDC-NCM/ECM or RNDIS)

Connect the phone by USB cable instead of Wi-Fi: Smart Connect's USB mode exposes a
USB-Ethernet gadget (private subnet, stock defaults PC `192.168.201.162` / phone
`192.168.201.161`); the daemon advertises `_readyfor._tcp` and serves `/readyfor/rdp`
on the same port, includes `"usb"` before `"wifi"` in invite policies, prefers USB when
reconnecting, fails over to Wi-Fi/BLE on unplug, and exposes `connect`/`switch_transport`
plus status `transport`/`usbInterface`/addresses over the control socket. USB endpoints
stay transient (never persisted into `phone-endpoints.json`); stale persisted USB-subnet
endpoints are dropped.

**macOS caveat (the blocker):** stock Motorola phones expose an **RNDIS-only** gadget in
USB mode and stock macOS has no RNDIS driver, so no interface appears out of the box.
A userspace RNDIS driver (e.g. TetherKitNext, one admin authorization, no kext/SIP/adb)
creates a `fethN` interface the daemon can detect; CDC-NCM/ECM adapters work with the
built-in drivers. The driver would not be bundled — documented as a prerequisite, like
MirrorCast for Cast to TV. Needs a live phone + cable test session before shipping.

## 2. Gallery viewer improvements

Ours already has the svc-168 gallery with thumbnails and a single-item preview.
Worth adding (concepts from Lalit v0.6.0's viewer):
- Prev/next navigation with ←/→ and Esc-to-close in the preview.
- Inline video playback in the preview (AVPlayer) with the external player as fallback.
- Copy / Save / Open actions in the preview chrome (Save/Open exist; Copy photo to
  clipboard does not).

Folder-first browsing of the mounted storage (their approach) is **not** wanted here:
the mount is already browsable in Finder, and the category gallery is faster to scan.

## 3. Small macOS polish

- Phone wallpaper thumbnail in the Home header / device card / Phone pane (we only show
  it inside the lock-screen mock today).
- GitHub release notes rendered in the update prompt.
- Call banner open/close animation + trimming the black padding phone contact photos
  carry before the circular avatar mask (their dismiss button shipped in
  per-app-notification-sync.md's change; animation/avatar are still open).

## Deliberately not applicable

- Lalit/GPL Linux items: GNOME Network Displays cast, Flatpak/Arch packaging, GTK
  themes/command palette, Wayland clipboard, RAM/CPU micro-optimizations of the GTK
  shell — macOS has its own equivalents or no need.
- Their per-app sync / SMS-notification / call-dismiss work landed here directly
  (see per-app-notification-sync.md and sms-notifications.md).
