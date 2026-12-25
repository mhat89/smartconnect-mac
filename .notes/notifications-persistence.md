# Persisted recent-notifications list

## What

The daemon's recent-notifications list (status object, shown in the app's Notifications
widget/pane) is now persisted to `<state dir>/notifications-cache.json` and restored at
startup, so it survives an app/daemon restart. Previously it was memory-only and the
phone never resends old entries, so the widget came back empty after every restart.

## How

- `src/status.rs`: `PhoneNotification` gained `Deserialize`. `StatusHub` carries an
  optional `cache_path`; `restore_notifications()` (called once from `Daemon::new` in
  `server.rs`, not from `StatusHub::new`, so unit tests neither read nor write the real
  cache) enables it and loads the saved list (capped at `MAX_NOTIFICATIONS` = 30).
  `apply_notification` persists after every post/update/removal via an atomic
  tmp+rename write with owner-only (`0600`) permissions, like the SMS cache.
  `clear_notifications(keys)` forgets entries and persists.
- `src/control.rs`: new `{"cmd":"notif_clear","keys":[...]}` (or a single `"key"`).
- `macapp/SmartConnectApp.swift`: `DaemonClient.removeNote` and `removeAllHandled`
  now also send `notif_clear`, so entries cleared in the UI stay gone after a restart
  instead of being resurrected from the persisted list. Dismissals on the phone need
  no command: their removal frames already drop (and now un-persist) the entry.

```mermaid
flowchart LR
    P["Phone svc 5/37 frame"] --> S["StatusHub.apply_notification"]
    S --> M[("in-memory list ≤30")]
    M -->|"apply / clear"| F[("notifications-cache.json 0600")]
    F -->|"Daemon::new restore"| M
    UI["Swift clear (removeNote/Clear handled)"] -->|"notif_clear"| S
```

## Why

The widget list is the only place earlier notifications remain readable after their
banner is gone; losing it on every app restart (which also restarts the daemon) made
it look broken. Persisting mirrors the existing SMS-cache approach
(`sms-cache.json`) and its owner-only atomic-write pattern. Trade-off: notification
bodies now rest at disk (state dir, `0600`); the cap of 30 and phone-side removals
bound what accumulates.

## Verification

- `cargo test --release -p smartconnect-mac --lib status`: 4 passed.
- Release daemon + Swift app rebuilt, installed into the bundle, re-signed.
- Live check: after a restart with the new daemon, the status object's
  `notifications` still holds the entries received before the restart (and an entry
  cleared via `notif_clear` stays gone).
