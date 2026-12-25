# Mobile Desktop fullscreen (one full screen, floating exit button)

## What

Mobile Desktop (`desktop` stream) now opens straight into **AppKit fullscreen**: the
Dock and menu bar are hidden, the video fills the screen edge to edge, and a small
floating button in the page's top-right corner (⤢/⤡) exits and re-enters fullscreen.
It fades out after 2.5 s idle and reappears on any pointer movement — it is the only
way out once the menu bar is hidden. The same button works in any stream window
(mirror/app streaming); only Mobile Desktop auto-enters.

Ported from the `smart-connect-mac-mod` fork's implementation, adapted to this tree.

## How

- `StreamWindow` (macapp/SmartConnectApp.swift): native `toggleFullScreen` via
  `setFullscreen(_:)`, tracked through the `windowWillEnter/DidExitFullScreen`
  delegate callbacks (`inFullScreen`), with `.fullScreenPrimary` inserted into
  `collectionBehavior` at creation — without it, this `.accessory` app's
  `toggleFullScreen` calls are silently ignored. Kiosk presentation options
  (`.fullScreen + .hideDock + .hideMenuBar`, restored on exit/close) are supplied
  via `willUseFullScreenPresentationOptions` and applied in the delegate callbacks;
  `applyVideoSize` no longer refits the window while fullscreen.
- Stream page (`StreamPage.html`): `object-fit: cover` (was `contain` — in a
  fullscreen window the desktop now fills the screen instead of letterboxing,
  cropping the overflow), the floating `#fs` button (hidden until the host confirms
  a real window backs it — the webcam preview loads the same page), and the matching
  cover math in the input `framed()` mapping. Fullscreen state is pushed host → page
  (`kind: "fullscreen"`) so the glyph/title never invert.
- Host (`StreamHost`): `openSession` calls `setFullscreen(true)` for the `desktop`
  package; the page's `{kind:"fullscreen", on}` posts toggle it.

## Why native fullscreen, not a borderless window

A borderless window pinned over the screen looks right but does nothing about the
Dock and menu bar: `.hideDock`/`.hideMenuBar` are only honoured while the app is in
AppKit fullscreen. (Reference implementation reached the same conclusion.)

## Pointer-move coalescing (stream page)

Desktop/mirror input felt laggy: the page posted a bridge message for *every*
`pointermove` (trackpads fire >100/s), each becoming a MainActor task + socket write
+ daemon forward + WebSocket frame, so the phone pointer trailed further and further
behind the real cursor. CPU sampling during a session showed no saturation
(WebContent ~28% of one core at peak), confirming queueing rather than rendering.

The page now coalesces motion per `requestAnimationFrame`: the latest framed position
is kept and posted at most once per display frame. Buttons/wheel/keys stay immediate.
(Inherent WebRTC encode/network latency of the phone stream itself is unchanged.)

## Desktop resolution escalation (svc 1 cmd 33)

Fullscreen upscaling made the desktop stream look like 540p: the phone streams at its own
desktop-resolution setting (which can be well below the advertised 1920×1080 bound), and the
fullscreen window magnifies that. Service 1 `cmd 33` (version 6+, we advertise 10) lets the PC
request a desktop-mode resolution at runtime. `sendAnswer` now sends it once for a `desktop`
session whose learned stream size is below 1920×1080, asking for 1920×1080; a resulting repeat
`cmd 3` with the new size is handled by the existing learn/refit path (cover adapts). Only
escalates, never shrinks. Whether the phone honours it over its own setting is unverified —
the phone-side desktop resolution setting remains the fallback lever. The host also logs the
learned stream size (`stream size WxH`) for diagnosis.

## Verification

- App builds warning-free, installed and re-signed into the bundle.
- Status: 🟡 implemented (ported from the mod fork where it was used daily);
  awaiting a quick on-device check here (Desktop → fullscreen, floating button
  exit/re-enter, rotation while fullscreen, pointer feel after coalescing).
