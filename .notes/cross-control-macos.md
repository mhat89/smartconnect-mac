# Cross Control on macOS (edge-triggered pointer/keyboard sharing)

## What

Cross Control is implemented on macOS: pushing the pointer into the right screen edge
(default) moves control to the phone (svc 26 session, absolute pointer over svc 16),
and pushing back past the shared edge — or Ctrl+Alt+Esc — returns it. Started from the
phone's Cross Control tile (now advertised in the macOS svc 25 cap map).

## How

- **Daemon** (`src/helpers_macos.rs`): on phone svc 26 `cmd 0`, if no session holds
  `$TMPDIR/smartconnect/smartconnect-crosscontrol.lock`, spawn
  `smartconnect-mac-helper cross-control --accept` (same spawn/log/pid-tracking pattern
  as the webcam answerer). `src/proto.rs`: macOS cap map gains `"26": 1`.
- **Helper** (`macapp/SmartConnectHelper.swift`, new `cross-control` subcommand): a port
  of the Linux client's backend-independent core (svc 26 session state machine, virtual
  cursor with overshoot exit, release-before-leave, in-use cap bit) with a CGEventTap
  backend in place of Wayland pointer-lock:
  - session: `cmd 1 {trigger:1}` → phone `cmd 2` geometry; `cmd 4` show/hide pointer;
    `cmd 5/6` teardown; `cmd 7` rotation rescale; 4 s request timeout; svc 25 in-use bit
    via the daemon's merged cap map (`{26: 9}` on accept, `{26: 1}` on stop).
  - capture: session event tap on the main run loop. Relative motion from the events'
    delta fields (gain 1.6), cursor warped to an anchor point and hidden while captured;
    entry/exit overshoot 12 phone px, 350 ms re-entry cooldown, Ctrl+Alt+Esc escape.
  - input forwarding over svc 16 (`displayId: 0`): absolute moves (8 ms coalescing),
    buttons (1/2/3), wheel (key 4), keys via a macOS-virtual-keycode (HID usage) →
    set-1 scancode table with E0 flags, media keys as Android keycodes (`0x1000`).
  - requires Accessibility trust (`AXIsProcessTrustedWithOptions` with prompt); without
    it the helper exits with a message naming the setting to change.

```mermaid
sequenceDiagram
    participant U as Mac pointer
    participant H as smartconnect-mac-helper (CGEventTap)
    participant D as smartconnectd
    participant P as Phone
    P->>D: svc 26 cmd 0 (tile tap)
    D->>H: spawn cross-control --accept
    H->>D: svc 26 cmd 1 (trigger 1)
    D->>P: forward
    P-->>H: svc 26 cmd 2 (width/height, code 1)
    U->>H: pointer pushed into right edge
    H->>P: svc 26 cmd 4 show:true; svc 16 absolute moves/keys
    U->>H: pushed back past shared edge (or Ctrl+Alt+Esc)
    H->>P: release all; svc 26 cmd 4 show:false
    P->>H: svc 26 cmd 5 (feature off)
    H->>P: svc 26 cmd 6 ack; helper exits
```

## Why

Cross Control was the remaining ❌ in the macOS feature matrix. The session/input
protocol is identical to Linux (documented in `docs/protocol/cross-control.md`); only
the capture backend differs, so the Linux core's rules (overshoot exit, release before
leave, re-entry cooldown, cap in-use value 9) were kept as-is. The daemon's merged-cap
handling avoids the Linux client's known wart of replacing the whole tile map.

Cast to TV (Miracast) was deliberately not part of this change: the Linux project's
implementation launches GNOME Network Displays, and macOS has no Miracast sender API
or equivalent tool to launch.

## Verification

- Swift helper and daemon build warning-free; helper smoke test exits cleanly with the
  Accessibility requirement when untrusted.
- Status: 🟡 implemented, awaiting end-to-end verification on a device (tile tap →
  prompt → grant → edge entry/exit).
