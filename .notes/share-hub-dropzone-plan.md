# Plan: Share Hub drop zone (Windows-style floating drop panel)

Status: **Phase 1 implemented** (pill + drop area + Settings position/disable); phases 2–3
remain future work. Discussion basis: the Windows companion shows a
Share Hub pill at the top-center of the screen; clicking it opens a drop area; files dragged
onto it are sent to the phone over fex (service 2). This plan recreates that UX on macOS
using machinery the fork already has, plus an optional second phase for the phone-initiated
Share Hub control plane (service 30).

## Existing machinery this builds on (no new transfer code)

- **fex sender is implemented and verified on a phone**: `src/file_transfer.rs::send_files`
  (offer via service 2 `FileExSendData`, zip served by `fex/src/server.rs`), already wired
  to the menu-bar **Send** quick action and the Finder Share extension. Completion/failure
  arrive as local events (`files_sent` / `file_send_failed`); there is no byte progress yet.
- **Floating panels**: `CallPanelController` and `NotificationBannerPanel` already prove the
  pattern — non-activating `NSPanel`, level between floating and statusBar,
  `canJoinAllSpaces` + `fullScreenAuxiliary`, positioned at the top of the screen with
  `hidesOnDeactivate = false`. A drop-zone panel is the same shape.
- **Drag acceptance**: standard AppKit `registerForDraggedTypes([.fileURL])` with
  `draggingEntered/Exited` highlight and `performDragOperation` path extraction — works on
  non-activating panels.
- **Share Hub control plane is documented**: `docs/protocol/file-exchange.md` §2 (service 30,
  `cmd "5001"` MOUNT, base64 NO_WRAP paths, `sid` echo, equal-length reply arrays, strict
  phone-side path-safety check). Bytes then flow over the NFS `serve` path that already
  exists; no new byte transport.

## Phase 1 — Floating drop zone (macapp only, no daemon changes)

Files: `macapp/SmartConnectApp.swift` (new controller + view, Settings toggles).

1. `ShareHubPanelController` (mirrors `CallPanelController`): owns a non-activating
   `NSPanel`, top-center below the menu bar (offset below the notch on notched screens),
   follows the main/active display.
2. Two visual states in one panel:
   - **Handle**: small pill ("Share Hub" + icon) — the click target, ~28 pt tall.
   - **Drop area**: expanded panel with dashed border + "Drop files to send to <phone>"
     caption, shown while the handle is clicked-and-open or while a drag hovers anywhere
     (auto-expand on `draggingEntered` of the handle).
3. Drop handling: collect file URLs from the pasteboard dragging item; reject empty drops;
   call the existing `DaemonClient.sendFiles(paths:)` (control `send_files`). Folders ride
   the existing zip path. After a drop: collapse to handle, show the sending state.
4. Sending state: indeterminate spinner + file count while the transfer runs; listen for the
   existing `files_sent` / `file_send_failed` local events (via the same bridge the Send
   button already surfaces `lastMessage` through); on success show a check, on failure show
   the error text; auto-collapse after ~3 s idle.
5. Toggles: menu-bar panel row button "Share Hub" (show/hide), Settings page switches:
   *Show Share Hub handle* (default on), *Open Share Hub while dragging files over the
   screen top* (default on), and it must be fully hideable. Keyboard shortcut optional
   (⌘⌥S) — decide during review; AppKit global shortcuts in a menu-bar app need care
   not to collide with system ones.
6. Multi-display: panel attaches to the display containing the mouse at show time;
   reposition on display change (`NSApplication.didChangeScreenParametersNotification`).

Acceptance: drag a 1.5 GB file from Finder onto the handle/area → phone receives it
(same fex path the Send button uses, already verified); panel never steals focus from the
app the user is dragging from; panel usable over a fullscreen app's Space.

## Phase 2 — Live byte progress (small daemon + app change, optional but recommended)

- `fex/src/server.rs`: surface bytes-served progress from the download handler (the phone
  already drives `status` frames; count bytes written to the socket) as a local event,
  e.g. `files_progress {taskId, sentBytes, totalBytes}`, throttled to ~4/s.
- App: drop-zone ring/bar shows real percent; the menu-bar panel Send row can reuse it.
- Audit first: confirm what the server's run loop already tracks (zip bytes served vs
  stored-file bytes) so the percentage denominator matches `sendRequest.totalSize`.

## Phase 3 — Share Hub control plane, service 30 (daemon, optional)

Goal: the phone's own Share Hub flow lists our Mac as a share target.

- New daemon module (e.g. `src/share_hub.rs`) subscribed to service 30 on the from-phone
  channel; handle **only** `cmd "5001"`: decode base64(NO_WRAP) `paths`, validate our side
  too, reply equal-length `paths`/`sharePaths`/`retCodes` with `sid` echoed.
- `sharePaths` point at the existing `serve` export (phone mounts it via the svc-168
  handshake it already knows). Emitted paths must pass the phone's strict safety check
  (no traversal/NUL, character allowlist, no Windows reserved names) — pick a simple
  dedicated folder (e.g. `~/Downloads/SmartConnectShare`) as the default share root.
- Gate it behind the existing `serve` being enabled; default off until live-verified,
  since upstream has the wire format OBSERVED but the full phone-side flow unverified
  — treat the first live test as a protocol experiment with logging on both sides.
- Unknown `cmd` values (5002/5003/5004 are declared-but-dead in the phone build): drop.

## Phase 4 — Docs & verification

- `.notes/share-hub-dropzone.md` (as-built log, superseding this plan), CHANGELOG entry,
  README feature-matrix row, `docs/protocol/file-exchange.md` status table updates,
  usage + troubleshooting pages (panel not appearing: screen-recording/accessibility not
  needed, but Local Network permission for the daemon's listener is).
- Manual test matrix: small file, 1.5 GB file, folder, multiple files, drop while phone
  disconnected (must fail gracefully with the existing message), drop over fullscreen app,
  second display, handle hidden in Settings, phone-side Share Hub flow (phase 3).

## Risks / open questions

- **Annoyance**: an always-visible pill is the Windows behaviour, but macOS users may hate
  it — hence the Settings kill-switch and auto-collapse; default decided at review.
- **Notch/menu-bar collision** on notched Macs: offset the panel below the notch height;
  on this Hackintosh (no notch) it sits directly under the menu bar.
- **Drag source quirks**: some apps drag promised-file URLs (`.promise` items) instead of
  real paths — `prepareForDragOperation` materialisation can be slow; accept what
  `NSPasteboardItem` resolves synchronously, skip promised items with a hint message.
- **Phase 3 unknowns**: the phone's strict path-safety allowlist characters are not fully
  enumerated upstream; first live test may need path tweaks (spaces in usernames!).

## Effort estimate

Phase 1: 1–2 days (UI only). Phase 2: ~1 day. Phase 3: 2–3 days including one live
protocol test cycle. Docs ride along per the repo rules in each commit.
