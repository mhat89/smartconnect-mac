# Notes index

Design log for this repository: one line per note. See [CLAUDE.md](../CLAUDE.md) for the doc rules.

- [file-transfer.md](file-transfer.md) — service 2 fex send/receive: phone→PC receive and clipboard clips, PC→phone sender server, the inner `cmd: 1` fix that made Finder Share / `send_files` work on a phone, and the 256 MB selection preflight warning.
- [update-prompt-and-panel.md](update-prompt-and-panel.md) — macOS update prompt as a non-blocking floating window (fresh GitHub check on launch/open/hourly, Download and Install, retry/cancel) and the menu-bar quick-action icon contrast fix.
- [sms-local-cache.md](sms-local-cache.md) — persistent SMS/contact backup (`sms-cache.json`), offline/cache-only SMS reads and lighter Messages polling.
- [menu-bar-icon.md](menu-bar-icon.md) — monochrome template menu-bar icon derived from the real app mark (`MenuBarIcon.png`).
- [gallery.md](gallery.md) — phone photo gallery over service 168/NFS: pinned mutual TLS, gallery procedures, cache/privacy, macOS grid with multi-select and Finder drag promises.
- [ui-home-glass.md](ui-home-glass.md) — macOS bento Home dashboard with expandable App streaming / Gallery / Send files / Notifications tiles, Liquid Glass on macOS 26+ with material fallback, responsive narrow layout.
- [macos-arch-builds.md](macos-arch-builds.md) — separate Apple Silicon and Intel macOS builds, per-architecture DMGs, and the updater selecting the matching release asset.
- [notifications-glass.md](notifications-glass.md) — macOS Notifications pane redesigned as roomy Liquid Glass cards with 42 pt source icons, readable title/body hierarchy, glass action pills and roomier Home/menu previews.
- [call-card-shadow.md](call-card-shadow.md) — floating call card uses the native panel shadow, Liquid Glass on macOS 26+, and a clear border with no green/secondary outline.
- [webcam-preview.md](webcam-preview.md) — in-app live preview for the phone camera on macOS: decoded H.264 frames are re-encoded as JPEG and broadcast over `webcam-preview.sock`, which `WebcamLiveCanvas` displays. Adds `PreviewServer`, `LiveState`, `parse_camera_state`, `--preview` flag, and `webcam-state.json`.
- [files-launchd-mount.md](files-launchd-mount.md) — phone-storage mount on macOS is submitted to launchd (`launchctl submit`) instead of spawned by the bundled daemon, whose responsible process made macFUSE's FSKit launch service reject the mount ("File system extension not enabled").
- [notifications-persistence.md](notifications-persistence.md) — the recent-notifications list is persisted to `notifications-cache.json` (owner-only, capped at 30) and restored at daemon startup, so the widget survives restarts; UI clears go through the new `notif_clear` control command.
- [cross-control-macos.md](cross-control-macos.md) — Cross Control on macOS: daemon spawns `smartconnect-mac-helper cross-control` on the phone's svc 26 tile tap; CGEventTap edge capture (right edge default, Ctrl+Alt+Esc to leave) drives the svc 26 session and svc 16 input. Needs Accessibility permission.
- [cast-to-tv.md](cast-to-tv.md) — Cast to TV on macOS launches the external MirrorCast app (DLNA) instead of implementing Miracast (no sender API on macOS; its Noncommercial license keeps it unbundled). Other candidates checked: Hylarana (own protocol), AirShow (receiver/GPL), MirrorBridge (adb/scrcpy).
- [mobile-desktop-fullscreen.md](mobile-desktop-fullscreen.md) — Mobile Desktop opens in native AppKit fullscreen (Dock/menu bar hidden via kiosk presentation options, `.fullScreenPrimary` so toggleFullScreen lands on this accessory app); a floating page button exits/re-enters. Ported from smart-connect-mac-mod.
- [phone-audio-speaker.md](phone-audio-speaker.md) — phone media audio to Mac speakers via the external mini-speakers A2DP sink (launched by the Phone page toggle; one-time sudo enable script, un-bundled). Smart Connect's own audio-forwarding handshake is still uncaptured.
