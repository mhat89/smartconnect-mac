# Per-app notification sync (macOS UI) + call banner dismiss

## What

- The macOS app can turn phone notifications from individual apps on/off. Muted apps raise
  no banner/sound (the daemon already drops them) and are hidden from every list in the
  app. Backed by the existing daemon `notif_mute` list (`<state dir>/notif-mute.json`) —
  no protocol change.
- Entry points: **Apps** button in the Notifications header, **Settings → Notifications →
  Notification sync per app → Manage…**, and a bell-slash button on each notification card
  (turns that app off in one tap). The sheet has search, per-app switches, and
  **Turn all off** / **Turn all on**.
- The floating call banner gained a ✕ **Dismiss** button: it hides the banner for the
  rest of that call (ringing → ongoing included) while the menu-bar call pill keeps the
  controls. A new call shows the banner again.

## How

- `macapp/SmartConnectApp.swift`:
  - `DaemonClient.mutedApps` (published), loaded with `{"cmd":"notif_mute"}` on daemon
    (re)connect and when the sheet opens. `setAppMuted(_:_:)` is optimistic and rolls
    back on an error reply.
  - `recentNotifications` now filters `allRecentNotifications` by `mutedApps`; the
    unfiltered list still feeds the sync sheet's app names.
  - `NotificationAppsView` merges `StreamHost` apps, apps seen in notifications, and
    already-muted packages into searchable switch rows.
  - `CallPanelController.dismissedKey` scopes the dismiss to one call key; cleared when
    no call is active or a different call arrives. `CallPanelContent.onDismiss` wires
    the ✕ in both ringing and ongoing cards.

## Why

The daemon-side filtering and persistence already existed for the control socket; only
the macOS UI was missing. Hiding muted entries in the app (not just suppressing banners)
keeps the Notifications page, Home preview and panel consistent with what the user asked
for; the phone's own show-list remains a phone-side setting.
