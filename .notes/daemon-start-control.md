# Daemon start control (macOS)

**What:** when `smartconnectd` stops, the app now offers a way to start it again from the
UI instead of relaunching the app. Every daemon-status surface becomes clickable while
offline: the menu-bar panel title row ("Daemon offline — Start") plus a "Start daemon"
menu row, the Home header status ("Daemon stopped — Start") and its prominent button, the
Phone page "Daemon not running — Start" label, and Settings → Data ("stopped — Start").
All controls exist only while `DaemonClient.online` is false and disappear on their own
once the daemon answers.

**How:** `DaemonClient.startDaemon()` guards on `!online`, sets `lastMessage`, and calls
`AppDelegate.startDaemonFromUI()`, which runs the existing `ensureDaemonRunning()` launch
path (stale-build cleanup, control-socket check, bundled-daemon spawn with the settings
derived arguments, log file handling) off the main thread. No new launch logic: the button
is a thin trigger over the exact code path used at app start. The existing subscribe loop
flips `online` back to true when the new daemon's status stream arrives (~2 s retry).

**Why:** the daemon occasionally stops (crashes, manual kills during debugging) while the
app keeps running; until now the only recovery was quitting and relaunching the app, which
also drops stream/call UI state. Reusing `ensureDaemonRunning()` keeps one launch path to
maintain — a hand-rolled second spawner would drift on log rotation, stale-process cleanup
and argument derivation.
