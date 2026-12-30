# Incoming SMS as notifications (+ auto sync on connect)

## What

- New inbound SMS/MMS now also appear as phone-style notifications: floating banner,
  Notifications page/panel entry, inline **Reply**, and the existing Copy OTP handling
  for codes in the body.
- SMS sync starts automatically on every verified session (after key exchange), which
  also sends the one-time PC-ready message enabling Messages for this PC — no need to
  open the Messages page first.
- No history spam: only live `cmd 7` adds of received messages notify. Full sync
  replies (`cmd 11`/`29`), sent echoes, repeats and updates never do. DND suppresses the
  notification (status list + banner) while the local SMS cache still updates.

## How

- `src/sms.rs`: `SmsState.new_inbound` collects received messages first seen in a live
  `cmd 7` add (`action: 1`, or action-less for older phones); `take_new_inbound` drains
  them in `spawn_collector`, which builds a service-5-shaped frame
  (`notification_frame`: key `sms|<kind>|<id>|<thread>`, app "Messages", package
  `com.google.android.apps.messaging`, contact-name title, `content` body, remote-input
  Reply action) and feeds it to `daemon.status.apply` + the notifier unless DND is on.
- `src/server.rs`: `request_sync` fires when the key exchange completes (both the
  phone-initiated and our unprompted path), queued on `to_phone` so EXCHANGE_KEY still
  goes first on the wire.
- `src/control.rs`: notification `reply` recognizes `sms|…` keys and sends through
  `sms_send` (shared `next_sms_request_id`); unknown threads error cleanly.
- `src/notifications_macos.rs`: forwarded frames carry `isSMS` (from the key prefix).
- `macapp/SmartConnectApp.swift`: bridge passes `isSMS` through; counterpart suppression
  skips SMS frames; **Open** on an SMS notification opens the Messages pane on that
  conversation (`WindowActionBridge.openMessages(thread:)` → `requestedThread`).

## Why

Users expect a text message to behave like any other phone notification on the Mac.
Gating collection to live `cmd 7` adds (never sync replies) is what keeps reconnects
quiet; doing the notification synthesis in the daemon keeps banners, the status list
and Reply routing identical for the app, panel and control socket.
