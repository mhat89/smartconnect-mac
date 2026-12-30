# Control socket API

`smartconnectd` serves a local Unix socket that every desktop front-end uses: the CLI, the GTK app,
the Noctalia plugin, the quick-reply window, and the helpers (`smartconnect-mirror`,
`smartconnect-crosscontrol`, `smartconnect-display`, `smartconnect-webcam`). This page is the
complete reference. It is written from `src/control.rs`, so update it in the same change whenever
that file changes.

- [Connecting](#connecting) · [Framing](#framing) · [Replies and errors](#replies-and-errors) · [Examples](#examples)
- [Command summary](#command-summary)
- Commands: [`status`](#status) · [`subscribe`](#subscribe) · [`connect`](#connect) · [`disconnect`](#disconnect) ·
  [`pair`](#pair) · [`set_receive_dir`](#set_receive_dir) · [`watch`](#watch) (with [local events](#local-events-service--1)) · [`send`](#send) ·
  [`reply`](#reply) · [`notif_mute`](#notif_mute) · [`notif_clear`](#notif_clear) · [SMS commands](#sms-commands) · [Gallery commands](#gallery-commands)
- Objects: [the status object](#the-status-object) · [SMS objects](#sms-objects)
- [Error messages](#error-messages)
- [The stream host socket](#the-stream-host-socket) (`smartconnect-mirror --host`)
- [Compatibility](#compatibility)

## Connecting

| | |
|---|---|
| Path | `$XDG_RUNTIME_DIR/smartconnectd.sock`, or the system temp directory (`/tmp`) if `XDG_RUNTIME_DIR` is unset |
| Type | Unix stream socket |
| Lifetime | Created when the daemon starts, after it removes any stale file. A daemon restart replaces it, so clients must reconnect. The GTK app retries every 2 s and the Noctalia plugin every 3 s. |
| Access | No authentication. Anyone who can connect gets full control, so access is governed by file permissions. `$XDG_RUNTIME_DIR` is private to your user (mode 0700), and the socket itself is created with the daemon's umask. See [Security](security.md#local-exposure). |

The CLI is a thin wrapper around the plain-word commands:

```sh
smartconnectd status        # sends "status\n", prints the reply line
smartconnectd subscribe     # prints lines until Ctrl+C
```

## Framing

- Every request is **one line of UTF-8 ending in `\n`**. Every reply is **one line of JSON** ending
  in `\n`.
- There are two request syntaxes:
  - a **plain word**: `status`, `subscribe`, `connect`, `disconnect`, `pair`. Surrounding whitespace
    is ignored.
  - a **JSON object** with a `cmd` field, such as `{"cmd":"reply","key":"…","text":"…"}`.
  The daemon first tries to parse each line as JSON. Any line that parses as JSON is treated as a
  JSON command, so `"status"` (with quotes) or `42` gives `unknown command ""`.
- **Empty lines** are ignored and get no reply.
- **One connection can carry many requests.** They are handled one after another, and each gets its
  reply before the next line is read. `connect` can take up to about a minute, and the next request
  waits for it.
- **Streaming commands take over the connection.** After `subscribe` or `watch` the daemon only
  writes; it doesn't read further requests on that connection. Open a second connection for
  commands, as the helpers do: one `watch` connection plus one connection for `send`.
- Invalid UTF-8 closes the connection.

## Replies and errors

- Action commands reply `{"message":"…","ok":true|false}`. Some add fields, for example `qr` or
  `requestId`.
- Data commands reply with their data: `status` with [the status object](#the-status-object),
  `sms_state` with a snapshot, `notif_mute` with `{"muted":[…],"ok":true}`.
- **Every error** has the form `{"message":"<reason>","ok":false}`. The connection stays open after
  an error. All reasons are listed in [Error messages](#error-messages).
- JSON object keys in replies mostly come out in alphabetical order. The status object, SMS messages
  and the `watch` acknowledgement keep a fixed field order instead. Never rely on key order.
- `"ok":true` on a command that talks to the phone means the message was **queued for the current
  session**, not that the phone acted on it. The phone's answers, if any, arrive through
  [`watch`](#watch), or are reflected in `status` or `sms_state`.

## Examples

With `socat`:

```sh
S=$XDG_RUNTIME_DIR/smartconnectd.sock
echo status | socat - UNIX-CONNECT:$S
echo '{"cmd":"notif_mute"}' | socat - UNIX-CONNECT:$S

# Slow commands: by default socat stops waiting 0.5 s after its input ends. Give it time.
echo connect | socat -t 90 - UNIX-CONNECT:$S

# Streams: keep the connection open for as long as you want output.
echo subscribe | socat -t 86400 - UNIX-CONNECT:$S
echo '{"cmd":"watch","services":[25]}' | socat -t 86400 - UNIX-CONNECT:$S
```

With OpenBSD netcat (`nc -U`; `-N` closes the sending side at end of input, so `nc` exits after
the reply):

```sh
echo status | nc -N -U "$XDG_RUNTIME_DIR/smartconnectd.sock"
echo '{"cmd":"watch","services":[5,37]}' | nc -U "$XDG_RUNTIME_DIR/smartconnectd.sock"   # streams until Ctrl+C
```

With Python, watching device status while sending a command on a second connection:

```python
import json, os, socket

path = os.path.join(os.environ["XDG_RUNTIME_DIR"], "smartconnectd.sock")

def connect():
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.connect(path)
    return s.makefile("rw", encoding="utf-8")

cmd = connect()
cmd.write("status\n"); cmd.flush()
print("connected:", json.loads(cmd.readline())["connected"])

watch = connect()
watch.write(json.dumps({"cmd": "watch", "services": [25]}) + "\n"); watch.flush()
print(watch.readline().strip())                # {"ok":true,"message":"watching"}
for line in watch:
    frame = json.loads(line)
    print(frame["service"], frame["data"].get("cmd"))
```

## Command summary

| Command | Syntax | Needs a connected phone | Reply |
|---|---|---|---|
| [`status`](#status) | plain | no | the status object |
| [`subscribe`](#subscribe) | plain | no | the status object, then one per change (stream) |
| [`connect`](#connect) | plain | no | `ok` + `message` |
| [`disconnect`](#disconnect) | plain | yes (`ok:false` otherwise) | `ok` + `message` |
| [`pair`](#pair) | plain | no | `ok` + `message` + `qr` |
| [`set_receive_dir`](#set_receive_dir) | JSON | no | `ok` + `message` + `receiveDir` |
| [`send_files`](#send_files) | JSON | yes | `ok` + `message` + `taskId` + `fileCount` + `totalBytes` |
| [`watch`](#watch) | JSON | no (frames flow while connected) | `{"ok":true,"message":"watching"}`, then frames and local events (stream) |
| [`send`](#send) | JSON | yes, except service 25 `cap` updates | `ok` + `message` |
| [`reply`](#reply) | JSON | yes | `ok` + `message` |
| [`notif_mute`](#notif_mute) | JSON | no | `ok` + `muted` |
| [`notif_clear`](#notif_clear) | JSON | no | `ok` + `removed` |
| [`sms_state`](#sms_state) | JSON | no | SMS snapshot |
| [`sms_threads`](#sms_threads) | JSON | no (sync needs phone) | `ok` + `enabled` + `threads` |
| [`sms_thread`](#sms_thread) | JSON | no (sync needs phone) | `ok` + `thread` + `messages` |
| [`sms_send`](#sms_send) | JSON | yes | `ok` + `message` + `requestId` + `to` |
| [`sms_mark_read`](#sms_mark_read) | JSON | yes | `ok` + `message` |
| [`gallery_list`](#gallery_list) | JSON | yes (stale cache works offline) | `ok` + `category` + `count` + `items` (+ `stale` + `message` when stale) |
| [`gallery_thumbnail`](#gallery_thumbnail) | JSON | yes (cached thumbnail works offline) | `ok` + `path` |
| [`gallery_file`](#gallery_file) | JSON | yes (cached full file works offline) | `ok` + `path` + `kind` + `name` + `size` |
| [`gallery_save`](#gallery_save) | JSON | yes | `ok` + `path` + `name` + `size` |
| [`gallery_clear`](#gallery_clear) | JSON | no | `ok` + `message` |
| `display_start` | JSON `{"cmd":"display_start","mode":"mirror"\|"extend"}` | no (the helper waits for the phone) | `ok` + `running` + `mode` (+ `pid` or `message`) |
| `display_stop` | JSON | no | `ok` + `running:false` |
| `display_status` | JSON | no | `ok` + `running` + `mode` + `available` |

---

### `status`

Returns the current [status object](#the-status-object) as one line.

```
→ status
← {"connected":true,"paired":true,"name":"Phone","model":"moto g","battery":76,"charging":false,"wifi":true,"wifiSignal":4,"cellSignal":3,"bluetooth":true,"unread":2,"wallpaper":"/run/user/1000/smartconnectd/phone-wallpaper.jpg?<md5>","pairingQr":"/home/user/.local/share/smartconnect-linux/pairing-qr.svg","pcAddress":"192.168.1.20","phoneAddress":"192.168.1.30","notifications":[{"key":"0|com.example.chat|42|null|10150","service":5,"app":"Chat","pkg":"com.example.chat","title":"Alex","body":"See you at 6","replyable":true}]}
```

### `subscribe`

Streams the status. The first line is the current status object, and after that **every change
produces a complete status object** (not a diff). Changes come from phone status pushes, connection
changes, notifications being posted or removed, and pairing QRs. If the client falls more than 32
changes behind, the skipped ones are replaced by one fresh snapshot. The stream ends when the client
disconnects or the daemon stops.

```
→ subscribe
← {"connected":false,"paired":true,…}
← {"connected":true,"paired":true,…}
← {"connected":true,"paired":true,…,"battery":75,…}
```

### `connect`

Connects to the paired phone now. This is the same as the Connect buttons in the front-ends.

1. Only one connect runs at a time; a second request waits for the running one (for example the
   auto-reconnect loop's). If a session is up by then, the reply is
   `{"message":"already connected","ok":true}`.
2. A previous user Disconnect is cleared, so automatic reconnects resume.
3. For each phone address remembered from its mDNS advert, the daemon opens the phone's discovery
   endpoint and pushes a sealed invite. On success the reply is
   `{"message":"invite sent over Wi-Fi; the phone should connect in a moment","ok":true}`.
4. Otherwise, unless the daemon runs with `--no-ble-wake` and only while the PC's Bluetooth is
   already on, it scans Bluetooth LE for up to 30 s, connects to the phone (2 attempts of 12 s; if
   both fail it rescans once), writes the invite, and waits up to 8 s for the phone to dial in. The
   reply is then
   `{"message":"connected (woke the phone over Bluetooth)","ok":true}` or
   `{"message":"invite sent over Bluetooth; the phone should connect in a moment","ok":true}`.
5. On failure it returns `{"message":"<reason>","ok":false}`, where the reason starts with what the
   Wi-Fi attempt showed (`the phone's Smart Connect app is in the background` when the phone refused
   the dial, else `the phone isn't reachable over Wi-Fi`) followed by the Bluetooth reason, listed in
   [Troubleshooting](troubleshooting.md#the-phone-isnt-found-over-bluetooth). The daemon then keeps
   retrying in the background (the auto-reconnect loop).

Allow at least 90 s for the reply. `ok:true` means the invite was delivered, and the phone then
connects by itself. Watch `connected` in `status` or `subscribe` to see it happen.

### `disconnect`

Closes the current session and records a user Disconnect: the daemon won't reconnect on its own
until the next `connect`, or until the phone itself connects.

```
→ disconnect
← {"message":"disconnected","ok":true}        or  {"message":"not connected","ok":false}
```

### `pair`

Creates a fresh pairing invite. It renders the QR to the daemon's stdout (the journal under systemd)
and to the SVG file, and returns the SVG path. The token is valid for `--token-ttl` seconds. The
status object's `pairingQr` is updated too.

```
→ pair
← {"message":"scan this QR in Smart Connect","ok":true,"qr":"/home/user/.local/share/smartconnect-linux/pairing-qr.svg"}
```

The daemon rewrites the same path whenever it makes a new token, so reload the file instead of
caching the image.

### `set_receive_dir`

Changes the folder phone→Mac files are saved into (regular "send files" transfers and clipboard
file clips). The daemon creates the folder if needed, remembers the choice in
`<state dir>/receive-dir`, and publishes it as `receiveDir` in [the status object](#the-status-object)
so `subscribe` clients update immediately.

```
→ {"cmd":"set_receive_dir","path":"/Users/me/Downloads/Smart Connect"}
← {"message":"receive folder updated","ok":true,"receiveDir":"/Users/me/Downloads/Smart Connect"}
```

| Request field | Type | Meaning |
|---|---|---|
| `path` | string, required | Absolute path of the folder to save received files into. Created when missing. |

The default is `~/Downloads/Smart Connect` (or the `--receive-dir` / `SMARTCONNECT_RECEIVE_DIR`
value given to `smartconnectd`). On failure the reply has `ok:false` and a message such as
`set_receive_dir needs path`, `receive folder must be an absolute path`,
`<path> is not a folder`, or `creating <path>: <error>`.

### `send_files`

Prepares an outgoing fex server for the listed absolute file and folder paths (256 MiB / 2,048 file
limit, symlinks skipped) and advertises a service 2 `FileExSendData` offer (inner `cmd: 1`) to the
connected phone. The server serves both `/download` (Store-only streaming zip, with `Range`
support) and `/downloadFile` (direct per-file download), and stops after the phone reports
completion/failure or after a 5-minute timeout. Selections over 256 MiB or 2,048 files are
rejected before an offer is sent (`selection is over the 256 MB transfer limit` / `too many files
in selection (limit 2048)`); the macOS app runs the same check locally and warns before calling
the daemon. Verified live: the phone connects over pinned TLS, pulls the zip and reports
`Complete`.

```
→ {"cmd":"send_files","paths":["/Users/you/Desktop/photo.jpg"]}
← {"fileCount":1,"message":"offering 1 file to phone","ok":true,"taskId":"TASK…","totalBytes":12345}
```

Progress outcomes arrive as service `-1` local events (`files_sent` and `file_send_failed`).

### `watch`

Streams frames received from the phone: the raw service traffic the helpers are built on.

```
→ {"cmd":"watch","services":[15,16]}
← {"ok":true,"message":"watching"}
← {"data":{"cmd":3,"data":{"sessionId":123,"webRTCData":"…"},"ver":"1"},"service":15}
← …
```

| Request field | Type | Meaning |
|---|---|---|
| `services` | array of integers, optional | Only relay these service ids. Missing or empty means every phone service. List the reserved id `-1` to also get the daemon's [local events](#local-events-service--1); an empty list never includes them. |

- Each line is `{"data":<payload>,"service":<id>}`. `data` is the phone message's `data` payload,
  unmodified. The envelope (`msgId`, `srcServiceId`, `deviceId`) isn't included. Only text frames
  that carry `data` are relayed.
- Frames from every connected phone go to every watcher, in the order received. A watcher more than
  256 frames behind silently loses the oldest ones.
- The connection becomes stream-only (see [Framing](#framing)). The stream ends when the client
  disconnects or the daemon stops. Frames only arrive while a phone is connected, but the stream
  survives phone reconnects.
- Payloads are **not redacted** on this socket. Notification text, clipboard text and SMS pass
  through as the phone sent them.

Service ids you are likely to see (the payloads are described in the protocol pages):

| Service | What | Protocol page |
|---|---|---|
| 0 | Connection manager: hello, key exchange, `cmd 6` = the phone is disconnecting | [pairing and discovery](protocol/pairing-and-discovery.md) |
| 1 | Screen mirroring control | [mirroring](protocol/mirroring.md) |
| 2 | File exchange (fex): transfer offers | [file-exchange](protocol/file-exchange.md) |
| 3 | Webcam | [webcam](protocol/webcam.md) |
| 5, 37 | Notifications (posted, updated, removed) | [notifications](protocol/notifications.md) |
| 9 | Clipboard | [clipboard](protocol/clipboard.md) |
| 13 | Hotspot | [hotspot](protocol/hotspot.md) |
| 15 | Stream signalling (mirror and app streaming, WebRTC offer/answer/ICE) | [app streaming](protocol/app-streaming.md) |
| 16 | Remote input | [mirroring](protocol/mirroring.md) |
| 17 | Phone app list | [app streaming](protocol/app-streaming.md) |
| 22 | PC lock | [PC lock](protocol/pc-lock.md) |
| 25 | Device status (battery, signal, wallpaper, capabilities) | [device status and tiles](protocol/device-status-and-tiles.md) |
| 26 | Cross Control | [Cross Control](protocol/cross-control.md) |
| 100 | Unread message counts and Messages availability (`cmd 1018`) | [SMS](protocol/sms.md) |
| 168 | File Station: `cmd=1001` NFS handshake and gallery browsing | [file exchange](protocol/file-exchange.md) |
| 202 | Phone as an external display | [phone as display](protocol/phone-as-display.md) |
| 204 | SMS | [SMS](protocol/sms.md) |
| -1 | Not a phone service: the daemon's [local events](#local-events-service--1) | |

#### Local events (service -1)

Service id `-1` carries events that the daemon itself produces for desktop helpers. They never go to
or come from the phone, and a watcher only receives them when it lists `-1` explicitly:

```
→ {"cmd":"watch","services":[15,-1]}
← {"ok":true,"message":"watching"}
← {"data":{"actionId":1,"event":"notification_action","key":"0|com.example.clock|7|null|10123","kind":"action","pkg":"com.example.clock","service":5},"service":-1}
```

Events currently produced:

**`notification_action`** is sent just before a click on a phone notification goes to the phone,
both for clicks on the daemon's own desktop notifications and for click messages sent through
[`send`](#send) (service 5 or 37, `cmd 0` with `event` 1 or 2). On the tested phone such a click
makes the phone ask the PC to stream that app (service 15 `cmd 2`), and the stream host uses this
event to recognise the request and run action buttons without a window. Replies (`event` 0) need no
stream and produce no event.

| Field | Meaning |
|---|---|
| `event` | `"notification_action"`. |
| `kind` | `"action"` for an action button (phone event 1), `"open"` for a click on the notification itself (event 2). |
| `pkg` | The app's package, taken from the notification key. |
| `key` | The phone's notification key. |
| `actionId` | The button's `action_id`, or `null` for `"open"`. |
| `service` | 5 or 37, the service the click goes out on. |

**`files_received`** is sent after a phone→Mac file transfer (regular share or clipboard clip) has
been saved and recorded in the status `recentFiles` list. Names and paths are the saved files, not
the phone's original paths.

```
← {"data":{"event":"files_received","kind":"files","count":1,"names":["<file>"],"paths":["<receive-dir>/<file>"],"totalBytes":1234,"receiveDir":"<receive-dir>"},"service":-1}
```

| Field | Meaning |
|---|---|
| `event` | `"files_received"`. |
| `kind` | `"files"` (regular share, saved to the receive folder), `"clipboard_files"` (saved to the receive folder and put on the clipboard as file URLs), `"clipboard_image"` (cached under `<cache dir>/clipboard/` and put on the clipboard), or `"gallery"` (saved from the phone gallery with `gallery_save`). |
| `count` | Number of files saved. |
| `names` | Saved names, relative to the target folder; a collision gets a ` (n)` suffix. |
| `paths` | Absolute paths of the saved files. |
| `totalBytes` | Sum of the saved file sizes. |
| `receiveDir` | The configured receive folder at completion (for `clipboard_image` the actual files are under the cache dir instead). |

**`file_receive_failed`** is sent when a service 2 offer cannot be pulled or saved:

| Field | Meaning |
|---|---|
| `event` | `"file_receive_failed"`. |
| `message` | Why the transfer failed (for example the size limit or a failed pull), without file paths or tokens. |

The macOS app opens a watcher on service `-1` for these events and shows a floating banner
with **Show in Finder** (or send status for outgoing transfers); other front-ends can use them too.
A `files_received` event also has the same information in the next [status](#the-status-object)
snapshot (`recentFiles`).

**`files_sent`** and **`file_send_failed`** are sent when a `send_files` transfer finishes, is
rejected by the phone, or times out:

| Event | Fields |
|---|---|
| `files_sent` | `event`, `taskId`, `count`, `names`, `totalBytes` |
| `file_send_failed` | `event`, `taskId`, `count`, `names`, `message` |

### `send`

Forwards one message to the phone on the given service.

```
→ {"cmd":"send","service":16,"data":{"cmd":4,"data":{"displayId":0,"x":100,"y":200},"messageId":0,"instanceId":0}}
← {"message":"sent","ok":true}
```

| Request field | Type | Meaning |
|---|---|---|
| `service` | integer, required | Target service id. Also used as the envelope's `srcServiceId`. |
| `data` | any JSON, required | Becomes the envelope's `data` exactly as given. |

- The daemon wraps `data` in the phone's envelope (`deviceId` = this PC's per-run id, `serviceId`,
  `srcServiceId`, and a fresh `msgId`) and sends it on the current session. With `--session-log`,
  each message is also written to the [session log](security.md#session-logs).
- **Exception, service 25 with a `cap` object:** each device-status message replaces the phone's
  whole tile map, so forwarding a helper's partial map would hide every other tile. The daemon
  therefore doesn't forward it. It merges the `cap` entries into its own overrides, key by key (a
  later value for the same service replaces the earlier one), and if a phone is connected it sends
  the complete map: the daemon's own tiles, plus `--extra-tiles`, plus all overrides, together with
  the battery level and PC name. The reply is `{"message":"merged into the device status map","ok":true}`,
  even when no phone is connected. Other fields in `data` are ignored. Overrides stay in effect,
  including on later connections, until a helper sends a new value for that service or the daemon
  restarts. Cross Control uses this to flag its tile as in use (`{"26":9}`) and to clear the flag
  again (`{"26":1}`); if it crashes in between, the flag stays until the daemon restarts.
- **Notification clicks** (service 5 or 37, `cmd 0` with `event` 1 or 2) also produce a
  [local event](#local-events-service--1) before they are sent.
- **No validation.** The phone receives exactly what you send. Some messages have lasting effects:
  clipboard `msgId` 101, for instance, disables the clipboard for this PC on the phone persistently.
  Read the [protocol pages](protocol/README.md) first, and copy payload shapes from the helpers'
  source.
- Replies from the phone arrive on a [`watch`](#watch) connection. Open it **before** sending, so
  the answer isn't missed.
- Messages queued faster than the session can send them (more than 32 waiting) can be dropped.

### `reply`

Replies to a phone notification through the app's own reply action on the phone.

```
→ {"cmd":"reply","key":"0|com.example.chat|42|null|10150","text":"See you at 6"}
← {"message":"reply sent","ok":true}
```

| Request field | Type | Meaning |
|---|---|---|
| `key` | string, required | A notification `key` from the status object's `notifications`. |
| `text` | string, required, not blank | The reply text. Line breaks are allowed. |

The daemon sends the reply on the service the notification came from (5 or 37, defaulting to 5 for
unknown keys). Only notifications with `"replyable":true` can be answered.

### `notif_mute`

Lists, adds or removes apps whose notifications don't pop up on the desktop. They still appear in
the status object's `notifications`.

```
→ {"cmd":"notif_mute"}                                          list
← {"muted":["com.example.game"],"ok":true}
→ {"cmd":"notif_mute","pkg":"com.example.chat","mute":true}     mute (mute defaults to true)
← {"muted":["com.example.chat","com.example.game"],"ok":true}
→ {"cmd":"notif_mute","pkg":"com.example.chat","mute":false}    unmute
← {"muted":["com.example.game"],"ok":true}
```

| Request field | Type | Meaning |
|---|---|---|
| `pkg` | string, optional | Android package name. Without it the command only lists. |
| `mute` | boolean, optional, default `true` | `false` unmutes. |

The list is saved to `~/.local/share/smartconnect-linux/notif-mute.json` (always under
`$XDG_DATA_HOME`, even with `--state-dir`) and takes effect immediately. If saving fails, the reply
is `{"message":"saving <path>: <error>","ok":false}`. The in-memory list has already changed by
then.

Every successful reply carries the whole list in `muted`. The GTK app and the Noctalia plugin keep
no list of their own: they show the latest `muted` they received, and take the package to mute from
each notification's `pkg` in the [status object](#the-status-object).

### `notif_clear`

Forgets recent notifications the user cleared in the desktop UI, from both the status object's
`notifications` and the persisted cache, so they do not reappear after a restart. (Dismissing a
notification on the phone needs no command: its removal frame already drops the entry.)

```
→ {"cmd":"notif_clear","keys":["0|com.example.chat|7|null|10123"]}
← {"ok":true,"removed":1}
→ {"cmd":"notif_clear","key":"0|com.example.chat|7|null|10123"}    single key also accepted
← {"ok":true,"removed":1}
```

### SMS commands

The phone's Messages service (service 204). Requests to the phone are fire-and-forget: each command
returns what the daemon **has cached right now**, and the phone's answers fill the cache a moment
later. Poll `sms_state` or repeat the command to see new data. The cache is mirrored to
`<state dir>/sms-cache.json` (messages and contact names, mode 0600) and loaded when the daemon
starts, so the first reply after a restart already has the saved conversations. Live status flags
are refreshed by the phone on connect. Status 🟡: implemented, untested. See [Usage](usage.md#sms).

#### `sms_state`

The whole cache. Works without a connected phone. This reply has no `ok` field.

```
→ {"cmd":"sms_state"}
← {"enabled":true,"message_count":120,"send_availability":{…},"send_results":[…],"sims":{…},"threads":[…],"usable":{…}}
```

| Field | Meaning |
|---|---|
| `usable` | The phone's latest Messages availability object as it sent it, for example `{"enabled":true,"granted":true,…}`, or `null`. |
| `enabled` | `usable.enabled`: whether the phone answers Messages requests from this PC. |
| `message_count` | Number of cached messages (SMS and MMS). |
| `threads` | [Thread objects](#sms-objects), newest first. |
| `sims` | The phone's own number and SIM info as it sent it, or `null`. |
| `send_availability` | The phone's "can send" answer as it sent it, or `null`. |
| `send_results` | Up to 20 recent send acknowledgements, newest first: `{"cmd":5,"data":{"requestId":…}}` (accepted) and `{"cmd":6,"data":{"requestId":…,"status":…,…}}` (result). |

#### `sms_threads`

Returns the cached conversations, newest first, and — unless `"sync": false` — starts a sync when
the phone is connected. The sync asks for the phone number, contacts, and all SMS from about the
last 10 days. If Messages isn't enabled for this PC yet, the daemon first sends the "PC ready"
message that enables it, and syncs again once the phone reports `enabled:true`. Works without a
connected phone, returning the local backup.

```
→ {"cmd":"sms_threads","sync":false}
← {"enabled":true,"ok":true,"threads":[{"address":"+15555550123","count":12,"last_body":"See you at 6","last_date":1761000000000,"name":"Alex","thread":"5555550123","unread":1}]}
```

| Request field | Type | Meaning |
|---|---|---|
| `sync` | boolean, optional, default `true` | `false` reads the local cache only and sends nothing to the phone. |

#### `sms_thread`

Returns one conversation's cached messages, oldest first, and — unless `"sync": false` and the
phone is connected — asks the phone to re-send its SMS list. Works without a connected phone,
returning the local backup.

```
→ {"cmd":"sms_thread","thread":"5555550123","sync":false}
← {"messages":[{"id":1201,"kind":1,"message_type":1,"from":"+15555550123","to":["<own number>"],"body":"See you at 6","date":1761000000000,"read":false,"sub_id":1}],"ok":true,"thread":"5555550123"}
```

| Request field | Type | Meaning |
|---|---|---|
| `thread` or `number` | string, one required | A thread key from `sms_threads`, or a phone number or sender name. Normalised to a thread key; the reply's `thread` shows the result. |
| `sync` | boolean, optional, default `true` | `false` reads the local cache only and sends nothing to the phone. |

#### `sms_send`

Sends an SMS from the phone's default SIM.

```
→ {"cmd":"sms_send","number":"+15555550123","text":"On my way"}
← {"message":"sms handed to phone","ok":true,"requestId":42300001,"to":"+15555550123"}
```

| Request field | Type | Meaning |
|---|---|---|
| `number` | string | Recipient. Takes precedence over `thread`. |
| `thread` | string | Alternatively, a thread key. The message goes to that conversation's counterpart. |
| `text` | string, required, not blank | Message body. |

The outcome arrives later in `sms_state.send_results` under the same `requestId`.

#### `sms_mark_read`

Marks one SMS as read on the phone.

```
→ {"cmd":"sms_mark_read","id":1201}
← {"message":"sent","ok":true}
```

| Request field | Type | Meaning |
|---|---|---|
| `id` | integer, required | A message `id` from `sms_thread` (SMS only, not MMS). |

### Gallery commands

The phone's photo gallery, read through File Station (service 168 `cmd=1001` handshake, then NFSv3
plus the phone's custom `READCATEGORYDIR` / `READTHUMBNAIL` procedures over pinned mutual TLS). The
daemon sends the handshake automatically after a session starts and reuses the connection. These
five commands are handled asynchronously, so slow downloads don't block the control socket.

Item ids are opaque strings from `gallery_list`; keep them and pass them back to the other gallery
commands. The daemon never logs phone filenames or paths. The list is cached for 30 s; thumbnails
and full files are cached under `$XDG_CACHE_HOME/smartconnect-linux/gallery/` (macOS:
`~/Library/Caches/SmartConnect/gallery/`) as owner-only files with hashed names.

#### `gallery_list`

Lists one media category. Without a cached copy the phone must be connected; if a refresh fails
while an earlier list is cached, the reply is `ok:true` with `stale:true` and a `message`.

```
→ {"cmd":"gallery_list","category":7,"refresh":true}
← {"ok":true,"category":7,"count":2,"items":[{"id":"<opaque-id>","name":"<display-name>","kind":"image","size":22294,"modifiedMs":1761000000000,"createdMs":1761000000000,"live":false,"icloud":false,"snapshot":false}]}
```

| Request field | Type | Meaning |
|---|---|---|
| `category` | integer, optional, default `7` | Gallery category; the daemon accepts `0`–`8`, and `7` is the whole gallery (photos and videos, newest first). |
| `refresh` | boolean, optional, default `false` | Bypass the 30-second in-memory list cache. |

| Item field | Meaning |
|---|---|
| `id` | Opaque item id used by the other gallery commands. |
| `name` | The phone's display filename (used for saving and Finder drags; not logged). |
| `kind` | `"image"` or `"video"`. |
| `size` | File size in bytes (may be `0` if the phone didn't report it). |
| `modifiedMs`, `createdMs` | Timestamps in milliseconds (`0` if unknown). |
| `live`, `icloud`, `snapshot` | Phone-reported flags (Live Photo, iCloud item, snapshot). |

#### `gallery_thumbnail`

Returns the local path of a JPEG thumbnail (quality 80), downloading and caching it on first use.

```
→ {"cmd":"gallery_thumbnail","id":"<opaque-id>"}
← {"ok":true,"path":"<cache-dir>/gallery/thumbs/<hash>.jpg"}
```

#### `gallery_file`

Returns the local path of the full-resolution photo or video, downloading it through NFS `LOOKUP` +
`READ` and caching it on first use. The cache filename gets a safe extension derived from the
display name so Finder and media players can open it.

```
→ {"cmd":"gallery_file","id":"<opaque-id>"}
← {"ok":true,"path":"<cache-dir>/gallery/full/<hash>.jpg","kind":"image","name":"<display-name>","size":22294}
```

#### `gallery_save`

Copies the full file into the configured [receive folder](#set_receive_dir) with a sanitised,
collision-free name, records it in `recentFiles`, and sends a [`files_received`](#local-events-service--1)
local event with `kind:"gallery"`.

```
→ {"cmd":"gallery_save","id":"<opaque-id>"}
← {"ok":true,"path":"<receive-dir>/<name>.jpg","name":"<name>.jpg","size":22294}
```

#### `gallery_clear`

Deletes the local gallery cache folder and its in-memory list cache. Does not affect files already
saved to the receive folder or anything on the phone.

```
→ {"cmd":"gallery_clear"}
← {"ok":true,"message":"gallery cache cleared"}
```

## The status object

Returned by `status` and streamed by `subscribe`. Fields keep this order. Optional values are `null`
when unknown.

| Field | Type | Meaning |
|---|---|---|
| `connected` | bool | A phone session is up. |
| `paired` | bool | At least one phone is paired with this PC. |
| `name` | string or null | Phone name, from its hello or status. |
| `model` | string or null | Phone model, from its status. |
| `battery` | int or null | Battery percentage. |
| `charging` | bool | |
| `wifi` | bool | The phone's Wi-Fi is on. |
| `wifiSignal` | int or null | Wi-Fi signal level as the phone reports it (the front-ends map 0–5 to None … Excellent). |
| `cellSignal` | int or null | Mobile signal level, same scale. |
| `bluetooth` | bool | The phone's Bluetooth is on. |
| `unread` | int or null | Unread SMS/MMS count reported by the phone. |
| `wallpaper` | string or null | Path of the phone's wallpaper image, with `?<md5>` appended so image widgets reload when it changes. Strip the suffix to open the file. |
| `pairingQr` | string or null | Path of the current pairing QR (SVG). Rewritten in place with every new token. |
| `pcAddress` | string or null | This PC's address on the phone's network: the local address of the last verified phone connection. `null` until the first one; kept after a disconnect. The stream host and the phone display offer the phone WebRTC candidates on this address only (unless `SMARTCONNECT_ICE_ADDRESSES` is set). |
| `phoneAddress` | string or null | The phone's IP address on the last verified connection (the WebSocket peer). `null` until the first one; kept after a disconnect. `smartconnect-fex fetch-app-icons` pulls the app icons from this address. |
| `notifications` | array | Up to 30 recent phone notifications, newest first (see below). Persisted to `<state dir>/notifications-cache.json` (owner-only) and restored at startup, so the list survives a restart; entries the user cleared with [`notif_clear`](#notif_clear) stay gone. |
| `receiveDir` | string or null | Folder where file shares and clipboard file clips from the phone are saved. Default `~/Downloads/Smart Connect`; changed with [`set_receive_dir`](#set_receive_dir), `--receive-dir` or `SMARTCONNECT_RECEIVE_DIR`. Persisted in `<state dir>/receive-dir`. |
| `recentFiles` | array | Up to 40 recently received files, newest first, across regular shares and clipboard clips (see below). Kept in memory only. |

Each entry of `notifications`:

| Field | Type | Meaning |
|---|---|---|
| `key` | string | The phone's notification key. Pass it to [`reply`](#reply). |
| `service` | int | 5 or 37, the service it arrived on. |
| `app` | string | App name. |
| `pkg` | string | Android package name. Pass it to [`notif_mute`](#notif_mute). |
| `title` | string | Conversation title or notification title. |
| `body` | string | Readable body. Chat notifications show the last messages, one per line, with senders in group chats. |
| `replyable` | bool | The app accepts free-text replies. |

Notifications from muted apps are included. Custom-layout notifications aren't.

Each entry of `recentFiles`:

| Field | Type | Meaning |
|---|---|---|
| `name` | string | Saved name inside the target folder (relative; a collision gets a ` (n)` suffix). |
| `path` | string | Absolute path of the saved file. |
| `size` | int | File size in bytes. |
| `kind` | string | `"files"`, `"clipboard_files"` or `"clipboard_image"` (same values as the `files_received` event). |
| `receivedAt` | int | Unix time in milliseconds when it was saved. |

## SMS objects

Thread (in `threads`):

| Field | Meaning |
|---|---|
| `thread` | Thread key. Phone numbers are reduced to their last 10 digits, so local and international forms match; alphanumeric senders are lowercased. |
| `address` | The other party's address, as in the newest message. |
| `name` | Contact name if the phone sent one, else `null`. |
| `count` | Number of cached messages. |
| `unread` | Unread received messages. |
| `last_body`, `last_date` | Newest message text and time (Unix ms). |

Message (in `messages`):

| Field | Meaning |
|---|---|
| `id` | Phone message id (use it with `sms_mark_read`). |
| `kind` | 1 = SMS, 2 = MMS. |
| `message_type` | 1 = received, 2 = sent. |
| `from`, `to` | Sender address; recipient addresses. |
| `body` | Text. |
| `date` | Unix ms. |
| `read` | bool. |
| `sub_id` | SIM subscription id (-1 = default). |

## Error messages

| `message` | Commands | Cause |
|---|---|---|
| `unknown command "<x>"` | any | Unknown word, unknown `cmd`, or a JSON line without `cmd` (`<x>` is empty then). |
| `phone not connected` | `send`, `reply`, `sms_send`, `sms_mark_read` | No phone session. |
| `not connected` | `disconnect` | No phone session. |
| `send needs service and data` | `send` | `service` missing or not an integer, or `data` missing. |
| `empty reply` | `reply` | `key` missing or `text` blank. |
| `saving <path>: <error>` | `notif_mute` | The mute list couldn't be written. |
| `set_receive_dir needs path` | `set_receive_dir` | `path` missing or empty. |
| *(error chain)* | `set_receive_dir` | The path isn't absolute, isn't a folder, or the folder couldn't be created. |
| `sms_thread needs thread` | `sms_thread` | Neither `thread` nor `number` given. |
| `sms_send needs number (or known thread) and text` | `sms_send` | No recipient, an unknown thread, or blank text. |
| `sms_mark_read needs id` | `sms_mark_read` | `id` missing or not an integer. |
| *(error chain)* | `connect`, `pair` | Connect or QR rendering failed. The text explains why. |

## The stream host socket

`smartconnect-mirror --host` serves a second socket for front-ends that manage streams (the GTK
app's *Apps* page and Mirror button use it).

| | |
|---|---|
| Path | `$XDG_RUNTIME_DIR/smartconnect-mirror.sock`. It exists only while a host runs, and a second host refuses to start while it answers. |
| Framing | One JSON request per line, one JSON reply per line, several requests per connection. Plain words are not accepted. |
| Timeout | If the host doesn't handle a request within 5 s, the reply is `{"ok":false}`. |

| Request | Reply | Effect |
|---|---|---|
| `{"cmd":"app","pkg":"<package>","cmp":"<component>"}` | `{"message":"requested","ok":true}` | Queues a PC-initiated stream of that app (`cmp` is optional). If the app already has a window, it is raised first (niri only). Missing `pkg` gives `{"message":"app needs pkg","ok":false}`. |
| `{"cmd":"mirror"}` | `{"message":"requested","ok":true}` | Asks the phone for a whole-screen mirror. |
| `{"cmd":"desktop"}` | `{"message":"requested","ok":true}` | Asks the phone for Ready For's Mobile desktop view (experimental, not verified on a device). |
| `{"cmd":"sessions"}` | `{"ok":true,"sessions":[{"displayId":67,"headless":false,"pkg":"com.example.calculator","sessionId":123,"title":"Calculator — Phone"}]}` | Lists open streams. `pkg` is `"mirror"` for the whole-screen mirror, and `"desktop"` or `"mobile"` for the Mobile desktop and virtual-phone views. `displayId` is `null` until the phone reports it. `headless` is `true` for the windowless sessions that run notification action buttons; they last a few seconds, and a UI listing windows should skip them. |
| `{"cmd":"close","sessionId":123}` | `{"ok":true}` or `{"message":"no such session","ok":false}` | Closes that window and tells the phone to end the stream. |
| `{"cmd":"apps"}` | `{"apps":[{"cmp":"…","iconName":"…","name":"…","pkg":"…","userId":0,"work":false}],"ok":true}` | The host's cached app list (`work` marks work-profile apps; `iconName` is the icon's file name in `~/.cache/smartconnect-linux/app-icons/`). Run `smartconnect-mirror --list-apps` to refresh it from the phone. |
| anything else | `{"message":"commands: app {pkg,cmp?}, sessions, close {sessionId}, apps, mirror, desktop","ok":false}` | |
| invalid JSON | `{"message":"<parse error>","ok":false}` | |

The host starts streams one at a time. It waits up to 20 s for the phone to answer each start, so
`requested` doesn't mean the window is open yet. Poll `sessions` to see it appear. A request for an
app that is already queued or being started is ignored.

## Compatibility

The API isn't versioned yet and may change between releases. To stay compatible:

- ignore fields you don't know (the GTK app gives every status field a default value);
- don't depend on key order or on exact `message` texts, except for checking `ok`;
- reconnect when the socket closes, because the daemon may have restarted.
