<p align="center">
  <img src="docs/img/app-icon.png" width="96" alt="">
</p>

<a name="smart-connect-mac"></a>
<h1 align="center">Smart Connect for Mac</h1>

<p align="center">
  Mirror your Motorola phone, open Android apps in separate windows and drag photos straight into Finder.
</p>

<p align="center">
  <a name="contents"></a>
  <a href="#install"><strong>Download v2.2.1</strong></a> ·
  <a href="#connect">Pair your phone</a> ·
  <a href="#interface-tour">Interface tour</a> ·
  <a href="#feature-status">Feature status</a> ·
  <a href="#build-from-source">Build from source</a> ·
  <a href="#documentation">Docs</a>
</p>

![Home with a connected phone, battery and Wi-Fi status, streaming shortcuts and four live tiles](docs/img/home.webp)

**smart-connect-mac** is a native Swift menu-bar app. Your Mac appears as a Windows PC in
Motorola’s Smart Connect app. Pair once with a QR code. You can keep the stock phone app without
root access, developer options or additional software on the phone.

*Screenshots show v2.2.1 in dark mode with personal information blurred.
The [development build](CHANGELOG.md#unreleased) also labels the Phone, Messages and Settings icons.*

> This is an [unofficial project](#disclaimer), independent of Motorola and Lenovo.

## Requirements

You’ll need **macOS 13 or later**, a Motorola phone with **Smart Connect** and a shared Wi-Fi
network. Both devices must be on the same subnet for discovery.

## Install

Choose the [v2.2.1 disk image](https://github.com/jitunayak/smart-connect-mac/releases/tag/v2.2.1)
that matches **Apple menu → About This Mac**.

| Your Mac | Download |
| --- | --- |
| Apple silicon (M-series chip) | [SmartConnect-2.2.1-arm64.dmg](https://github.com/jitunayak/smart-connect-mac/releases/download/v2.2.1/SmartConnect-2.2.1-arm64.dmg) |
| Intel processor | [SmartConnect-2.2.1-x86_64.dmg](https://github.com/jitunayak/smart-connect-mac/releases/download/v2.2.1/SmartConnect-2.2.1-x86_64.dmg) |

1. Open the disk image and drag **SmartConnect** into **Applications**.
2. Launch **SmartConnect** from Applications. Look for its icon in the menu bar. The Dock icon is off by default.
3. Allow **Local Network** for discovery and pairing. **Bluetooth** is optional and lets the Mac try to wake the phone app in the background.

The app is ad-hoc signed and hasn’t been notarised by Apple. If macOS blocks the first launch,
verify the download source before using **System Settings → Privacy & Security → Open Anyway**.

## Connect

1. **On your Mac**, click the Smart Connect menu-bar icon and choose **Pair** to display a QR code.
   If you’re switching phones, disconnect the current phone first and choose **Pair new phone…**.
2. **On your phone**, open **Smart Connect → + → Scan QR code** and scan the code on your Mac.
3. **Check the connection.** Home shows the phone’s name, battery level and connection status.
   Try copying text on your phone and pasting it on your Mac.

The app reconnects automatically after restarts and network drops. To reconnect manually,
choose **Connect** in the menu-bar panel or on the Mac’s tile in the phone app.
If the Mac stays offline, check Local Network access and make sure your network allows mDNS
(UDP 5353) and inbound TCP 52020 on the Mac.

## Interface tour

**Home** puts four live previews in one window. Click a tile to expand it, then click **Home**
or press **Esc** to return. In a narrow window the tiles stack vertically.
The header keeps **DND**, **Mirror** and **Desktop** within reach alongside **Phone**,
**Messages** and **Settings**. The app uses Liquid Glass on macOS 26 and later
and translucent material on earlier supported versions.

### Move photos and files

| Gallery | Send files |
| --- | --- |
| ![Dark Gallery grid with photo and video filters and a Select All button](docs/img/gallery.webp) | ![Send files drop area with Choose files and the 256 MB transfer limit](docs/img/send.webp) |
| Double-click to preview a photo. Use ⌘-click or Shift-click to select several items, then drag them into Finder. Full files download when Finder accepts the drop. | Drop files or folders onto the tile, or use **Share → Smart Connect** in Finder. Split transfers larger than **256 MB** or **2,048 files**. |

### Run apps and control your phone

| App streaming | Phone |
| --- | --- |
| ![Searchable launcher grouped into Games, TV apps and Apps](docs/img/apps.webp) | ![Phone status with battery, Wi-Fi, Bluetooth and shortcuts for Mirror screen and Mobile desktop](docs/img/phone.webp) |
| Search for an app and click its icon to open it in a separate Mac window. [Change the stream size](#streams) if an app works better in portrait. | Check battery and connection details, manage a [call](#calling) or choose **Mirror screen** to control the phone with your mouse and keyboard. |

### Read and reply

| Notifications | Messages |
| --- | --- |
| ![New and earlier notifications with Open and Clear handled controls](docs/img/notifications.webp) | ![Messages with unread counts and a prompt to choose a conversation](docs/img/messages.webp) |
| Reply where the app supports it, [copy a one-time code](#copy-otp) or choose **Clear handled** to tidy the list. | Open a thread to mark it read and send an SMS through your phone. Cached conversations stay available offline. |

### Quick actions and preferences

| Menu bar | Settings |
| --- | --- |
| <img src="docs/img/menu-bar.webp" width="222" alt="Connected phone in the menu bar with six shortcuts, Webcam and Open Smart Connect"> | <img src="docs/img/settings.webp" width="410" alt="Settings showing launch at login, version 2.2.1, update checks and notification preferences"> |
| Jump straight to **Send**, **SMS** or **Alerts**, and toggle **Phone Audio** (media sound from the phone on this Mac), **Cross Control** and storage **Mount** (once mounted it opens the volume in Finder) from the row under DND/Mirror. **Open Smart Connect** brings back the main window. | [Choose a theme](#settings), change where shared files land or check for a new release. |

## Feature status

✅ Verified on a real phone · 🟡 Implemented, awaiting device verification · ❌ Unsupported on macOS

The project’s device tests used a **motorola edge 70** with the stock Smart Connect app over LAN
on an Apple silicon Mac. Releases also include native Intel builds. Other phones and versions
of the phone app may behave differently. See [known limitations](#known-limitations).

<details>
<summary><strong>See the full feature matrix</strong> — connection, gallery, notifications, transfers, calls, streaming and phone tiles</summary>

**Connection**

| Feature | Status | Notes |
|---|---|---|
| Pairing by QR code | ✅ | Scan a QR from the Smart Connect app. The Mac then appears in the phone's device list. |
| Reconnect over Wi-Fi (mDNS) | ✅ | The phone's Connect button, and the daemon dialing the phone back. |
| Automatic reconnect | ✅ | After drops, at startup and after a failed Connect, with the phone's app in the background or open. |
| Bluetooth LE wake | 🟡 | A native helper advertises the ReadyFor GATT service and writes the wake frame, so a desktop Connect reaches a backgrounded Smart Connect app. |
| Feature tiles for this Mac on the phone | ✅ | Screen share / Mobile desktop, App streaming, Clipboard sync, PC lock and Hotspot are advertised by default. |

**macOS app**

| Feature | Status | Notes |
|---|---|---|
| Bento Home dashboard | ✅ | The four [Home tiles](docs/usage.md#macos-app-home) show live previews and expand in place. Use the header for quick actions and the Phone, Messages and Settings panes. |
| Liquid Glass interface | ✅ | Native SwiftUI `.glassEffect` and `GlassEffectContainer` on macOS 26 and newer, with `.ultraThinMaterial` fallback cards for the macOS 13 deployment target. |

**Phone gallery**

| Feature | Status | Notes |
|---|---|---|
| Photo & video gallery | ✅ | Open **Gallery** from Home or the menu bar. Filter by **All**, **Photos** or **Videos**, check Live, iCloud and video badges, preview photos or download and open videos. See the [gallery guide](docs/usage.md#phone-photo-gallery). |
| Save, multi-select and drag to Finder | ✅ | Click, ⌘-click, Shift-click or use **Select All**. Choose **Save to Mac** for the receive folder or drag the selection into Finder to download on drop. |
| Private gallery cache | ✅ | Thumbnails and opened files have hashed names and owner-only permissions. Remove them in **Settings → Data → Clear gallery cache**. |

**Notifications, clipboard and messages**

| Feature | Status | Notes |
|---|---|---|
| Phone notifications with quick reply | ✅ | Reply directly from a floating banner, the menu-bar panel or the Notifications pane. Cards show the source app’s icon and the actions it supports. The recent list is stored locally (`notifications-cache.json`) and survives app restarts. |
| Copy OTP | ✅ | Smart Connect automatically copies recognised codes to the Mac clipboard and masks them in floating banners. See [Copy OTP](#copy-otp) for manual controls. |
| Per-app notification sync | 🟡 | Turn individual apps off from the Notifications **Apps** sheet, Settings, or the bell-slash button on a card; muted apps raise no banner and are hidden from the Mac lists (stored in the daemon `notif-mute.json`). |
| Notification action buttons ("Mark as read", ...) | 🟡 | Sent to the phone through a short, windowless app-streaming session, as the Windows app does. |
| Open a notification | 🟡 | **Open on Mac** launches a matching local app when available. Otherwise **Open on phone** forwards the request to the phone. |
| Clipboard text, both ways | ✅ | Password-manager copies (concealed pasteboard types) are never sent to the phone. |
| Clipboard images and files copied on the phone | 🟡 | The Mac requests the clip over service 9 and receives it via file exchange. It caches images and saves files to the receive folder, placing the image or file URLs on the clipboard. Covered by unit tests. |
| Files sent from the phone | 🟡 | The Mac downloads incoming offers in the background to `~/Downloads/Smart Connect` by default. Click **Show in Finder** on the banner or see **Settings → Files from phone**. Covered by unit tests. |
| Sending files to the phone | ✅ | Use **Send files** on Home, **Send** in the panel or the Smart Connect Finder Share extension. The Mac checks the **256 MB / 2,048-file** limits before offering a transfer. The phone pulls the archive and reports completion. See [file exchange](docs/protocol/file-exchange.md). |
| SMS (threads, conversation, send, mark read) | 🟡 | Opening a conversation marks it read. New incoming texts also arrive as notifications (banner, inline Reply, Copy OTP; sync starts automatically on connect). Messages and contact names are stored locally in `sms-cache.json` so you can browse them offline. |
| Calling UI | 🟡 | The floating call card has a ✕ Dismiss (controls stay in the menu-bar pill) and disappears with the pill if the phone disconnects during a call. See [Calling](#calling) for audio and controls. |

**Mirroring and app streaming**

| Feature | Status | Notes |
|---|---|---|
| Screen mirroring with mouse and keyboard input | ✅ | Choose **Mirror** on Home or in the panel, or **Mirror screen** in Phone. Video, mouse, scroll wheel and keyboard input have been verified. |
| App streaming started from the Mac | ✅ | Each phone app opens in its own window. |
| Tablet-sized app streams (1600×900) | ✅ | The phone reported landscape 1600×900 displays for Calendar, Gmail and Instagram. See [Streams](#streams). |
| Games / TV apps / Apps sections | ✅ | The app grid is grouped like the phone's own app-stream picker. See [Streams](#streams). |
| Real app icons | ✅ | Downloaded from the phone and cached under `~/Library/Caches/SmartConnect/app-icons`. |
| Running streams list with Close | ✅ | Streams started from the phone (tile taps) and from the Mac appear in the same list. |
| Mobile desktop (Ready For) | ✅ | Choose **Desktop** on Home or in the menu-bar panel. Opens straight into fullscreen (Dock and menu bar hidden); the floating button at the top-right corner exits/re-enters fullscreen. If the phone streams below 1920×1080, the app asks it for a 1920×1080 desktop (svc 1 cmd 33). |

**Phone feature tiles**

| Feature | Status | Notes |
|---|---|---|
| PC lock tile | ✅ | Locks the session through the helper (screen-lock state is streamed so the phone's tile updates). |
| Hotspot tile | 🟡 | The phone starts a hotspot with PC-chosen credentials. |
| Webcam tile (phone camera as a Mac camera) | ✅ | Start **Webcam** from the phone tile or menu-bar panel. Choose **OBS Virtual Camera** in FaceTime, Zoom or your browser, or use the in-app live preview (no OBS needed; JPEG preview defaults to the max encoder quality). The panel controls the lens, light and zoom. Video runs at 1280×720 at 30 fps, scaled to 1920×1080. Requires GStreamer, which can stay closed. See [webcam setup](docs/usage.md#phone-as-a-webcam). |
| Cross Control (mouse/keyboard sharing) | ✅ | Push the mouse past the right screen edge to control the phone; push back (or Ctrl+Alt+Esc) to return. Toggle it from the Phone page (or the phone's Cross Control tile). Needs Accessibility permission for SmartConnect (System Settings → Privacy & Security). Verified on a real phone. |
| Cast to TV | 🟡 | The Phone page's **Cast to TV** button launches the external MirrorCast app (DLNA mirroring to smart TVs; install it separately) — macOS has no Miracast sender API. |
| Phone media audio to Mac speakers | ✅ | The Phone page's **Phone Audio** button launches the external mini-speakers A2DP sink so media sound plays on this Mac (one-time setup from that project; Smart Connect audio forwarding itself is not yet reverse-engineered). Verified with a Motorola phone, including toggle off/on cycles. |
| Phone as a display | 🟡 | The panel's **Main**/**Extend** buttons (or the phone's tile) show this Mac's screen on the phone; Main display and touch input from the phone (tap/drag/long-press/scroll on this Mac) are verified live. Extend creates a virtual display at the phone's size as this Mac's second screen (full-screen on the phone, verified live); no PC audio is sent. See [Phone as an external display](docs/usage.md#phone-as-an-external-display). |

</details>

## Using Smart Connect

[Streams](#streams) · [Cross Control, Cast and phone audio](#cross-control-cast-and-phone-audio) ·
[Copy OTP](#copy-otp) · [Calling](#calling) · [Settings](#settings) ·
[Known limitations](#known-limitations) · [Documentation](#documentation)

### Streams

Choose **Mirror** to see the phone’s own screen or **Desktop** to start Mobile desktop (Ready For).
Both shortcuts are available on Home and in the menu bar. The **Phone** pane lists running streams
started from either device. **Close** releases the corresponding virtual display.

**App streaming** opens each app on a separate **1600 × 900** landscape display at 160 dpi.
For apps designed for a narrow screen, choose **Settings → Experimental → Stream apps in →
Portrait (phone shape)** and reopen the stream. Existing streams and screen mirroring keep their size.

The launcher gets names and icons from the phone. **Refresh** requests a new list.
Since the phone supplies no categories, the Mac groups games by studio and keywords such as
“puzzle” and “chess”, and TV apps by streaming service or “tv” in the name. Everything else
appears under **Apps**. Empty groups disappear and search covers all groups.

**Desktop** opens in true fullscreen (the Dock and menu bar are hidden). A small floating
button at the top-right corner — it fades out while the pointer rests and reappears on movement —
exits and re-enters fullscreen. If the phone streams the desktop below 1920×1080, the app
asks it for a 1920×1080 desktop resolution (`cmd 33`); you can also raise the phone's own
desktop-resolution setting in Smart Connect on the phone.

### Cross Control, Cast and phone audio

- **Cross Control** — turn it on with the **Cross Control** toggle on the Phone page (or tap
  the Cross Control tile on the phone). The first time, macOS asks for the Accessibility
  permission for SmartConnect (the Phone page links to the setting). Then push the pointer
  into the **right edge** of the screen: the phone's pointer appears, and your mouse and
  keyboard drive the phone. Push back past the shared edge (nothing held down) or press
  **Ctrl+Alt+Esc** to return to the Mac.
- **Cast to TV** — the Phone page's **Cast to TV** button launches the external
  [MirrorCast](https://github.com/greensteindesign/mirrorcast-macos) app if installed
  (`$SMARTCONNECT_CAST_BIN`, `/Applications`, `~/Applications`, or `$PATH`) and quits it when
  clicked again. macOS has no Miracast sender API, so MirrorCast mirrors to DLNA/UPnP smart
  TVs instead; pick your TV in MirrorCast's own menu.
- **Phone audio on this Mac** — the Phone page's **Phone Audio** button launches/stops the
  bundled-or-installed mini-speakers A2DP sink, making this Mac a Bluetooth speaker for the
  phone's media sound. One-time setup (from that project, scripts also ship inside the app
  bundle under `Contents/Resources/mini-speakers/`): build it, run `./enable-bt-sink.sh` once
  with `sudo`, and have ffmpeg installed. Then toggle **Phone Audio** on, connect the phone to
  this Mac in its Bluetooth settings, and select the Mac as media output. If the Media audio
  toggle does not appear on the phone, forget the Mac there and re-pair while the sink runs.
  While the sink is enabled, this Mac's own Bluetooth audio output (AirPods etc.) is disabled;
  `disable-bt-sink.sh` restores it. Always stop the sink via the toggle (**Ctrl+C** in a
  terminal) — killing it forcibly can wedge the next publish until `bluetoothd` restarts.

### Copy OTP

When a notification contains a one-time code, Smart Connect copies it to the Mac clipboard.
Paste it with **⌘V**. The floating banner masks the digits and an **OTP copied** confirmation
appears. **Notifications** and **Messages** can still display the code, so check those panes
before sharing your screen.

If the automatic copy misses a code, use **Copy OTP** on the banner, in the panel or in
**Notifications**. In **Messages**, use **Copy code** above the conversation or click the
code on the message. Copying leaves the phone notification unopened and unhandled.

<details>
<summary>How codes are recognised</summary>

Smart Connect looks for 4–8 digits within 40 characters of `otp`, `passcode`, `password`,
`pin` or `code`, or a message containing only the digits. It checks the sender’s SMS
conversation first, then looks for a thread whose latest message contains the same code.
It only uses an SMS code that matches the notification, falling back to the notification text.

</details>

### Calling

<img src="docs/img/call.webp" width="380" alt="Ongoing call card with elapsed time and the red End button">

Use **Accept** or **Decline** on the floating card. **Silence** appears when the phone offers it.
During a call, the card shows a timer and **End**. The menu-bar indicator changes from red to
green and opens controls for **Mute**, **Speaker** and **End**. Both disappear if the phone disconnects.

Call audio requires a separate **Bluetooth HFP** pairing. Smart Connect carries call state over
the network. **Mute** affects the Mac’s default microphone. **Speaker** sets the Mac’s output
to maximum volume and restores the previous level when switched off.

### Settings

| Preference | What it changes |
| --- | --- |
| General | Turn on **Start SmartConnect at login** to keep the menu-bar app available. |
| Notifications | Choose **Banner and sound** (default), **Banner only** or **Off**. Off keeps notifications in the app and calls still get a floating card. |
| Files from phone | **Change…** sets the receive folder. **Show in Finder** locates a recent file. The daemon also accepts `--receive-dir` or `SMARTCONNECT_RECEIVE_DIR`. |
| Appearance | Choose **System** (default), **Light** or **Dark** across windows, sheets and the panel. Enable **Show SmartConnect in the Dock** for a Dock icon. |
| Experimental | Change [stream orientation](#streams) or enable **Advertise every phone feature tile**. Unsupported tiles time out after about 20 seconds. |
| Data | Check daemon status, open the state folder and logs in Finder or **Clear gallery cache**. |

#### Updates

**Check for Updates** requests the latest GitHub release immediately. Version 2.2.1 also checks
shortly after launch, when the app becomes active or you open the window or menu-bar panel,
and once an hour while running. Automatic checks are at least five minutes apart.

- **Download and Install** selects the correct disk image for your Mac. You can cancel the download.
  The updater replaces the app and relaunches it, preserving settings and pairing. It asks for
  administrator access only if the installation folder requires it.
- **View Release** opens the release notes and downloads in your browser.
- **Later** dismisses that release until the next launch or manual check.

<details>
<summary>Update troubleshooting and local data locations</summary>

Checks bypass the HTTP cache. If a check fails, look for a network error, GitHub rate limit or
missing release. Use **Try Again** in the prompt. The `--self-test-update` option also opens
the prompt. After the app exits, `update.sh` mounts the image, stages the replacement beside the
old bundle and swaps them. Later failures appear as notifications. Check `update.log` in the
state folder for details.

| Path | What |
|---|---|
| `~/Library/Application Support/SmartConnect/` | keys, pairing state, saved wallpaper, session logs, saved receive folder (`receive-dir`), local SMS backup (`sms-cache.json`) |
| `~/Library/Caches/SmartConnect/app-icons/` | the phone's launcher icons |
| `~/Library/Caches/SmartConnect/apps-cache.json` | the cached app list |
| `~/Library/Caches/SmartConnect/clipboard/` | cached copies of images copied on the phone before going on the pasteboard |
| `~/Library/Caches/SmartConnect/gallery/` | cached gallery thumbnails and opened full-resolution photos/videos (owner-only, hashed filenames). Clear it in Settings or with `gallery_clear` |
| `~/Downloads/Smart Connect/` | default receive folder for files shared from the phone, clipboard file clips and gallery saves |

</details>

## Known limitations

- **Only one phone at a time.** The daemon pairs and connects a single phone. Disconnect it before
  pairing another.
- **Phone-as-a-display is not implemented on macOS.** That feature lives in the Linux project.
  The tile can still be advertised (it times out on the phone). Cross Control *is* implemented
  on macOS (see the feature matrix) but needs the Accessibility permission.
- **The webcam appears as "OBS Virtual Camera".** A camera with its own name needs our own
  CoreMediaIO camera extension, which macOS only loads when signed by a paid Apple Developer
  account. The OBS extension is already signed, so this port feeds that one. For the same reason
  the stream isn't paused while no app uses the camera (only the extension itself can see that).
- **Receiving files and clipboard images or files** still needs testing on a real phone.
  Sending files to the phone and syncing clipboard text both ways have been verified.
- **Media audio does not ride the Smart Connect stream.** The phone-audio forwarding handshake
  has never been captured on the wire, so streams are video-only here. Media sound can still
  play on this Mac via the **Phone Audio** button (external mini-speakers A2DP sink, one-time
  `sudo` setup — see above), and call audio rides Bluetooth HFP.
- **Cast to TV is DLNA, not Miracast.** macOS has no Miracast sender API; the button launches
  the external MirrorCast app, which pushes the screen to DLNA/UPnP TVs. TVs without an
  AirPlay receiver and without DLNA media-player support will not appear.
- **Messaging notifications show the app icon, not the sender's picture**, because the phone sends
  only its owner's picture for a chat.
- **The Bluetooth LE wake can take a few retries** while the phone is far from the Mac, and the
  daemon never switches Bluetooth on or off.
- **A future phone app update may break the protocol**, which was worked out through clean-room
  analysis.

## Build from source

- macOS 13.0 or newer, on Apple Silicon or Intel. Separate builds target
  `arm64-apple-macosx13.0` and `x86_64-apple-macosx13.0`.
- Xcode **Command Line Tools** (for `swiftc`).
- A **Rust** toolchain (from <https://rustup.rs>) with `cargo` on `PATH` and the
  `aarch64-apple-darwin` and/or `x86_64-apple-darwin` targets (`build.sh` adds missing targets with
  `rustup` when available).
- Optional webcam support requires **GStreamer** (`brew install gstreamer libnice-gstreamer`) and **OBS Studio**
  (`brew install --cask obs`). Start the virtual camera once to enable the macOS camera extension.
  Without GStreamer, `build.sh` builds the app without the webcam helper. Tapping Webcam on the
  phone then shows the phone's "install the PC camera driver" message. Each architecture's build
  includes the webcam helper when GStreamer development libraries for that architecture are
  available. Otherwise that build omits it.
- The Phone Audio A2DP sink (`bt_a2dp_sink`, vendored from
  [mini-speakers](https://github.com/nathanblatter/mini-speakers) under `vendor/mini-speakers/`)
  is likewise built and bundled only when that architecture's Homebrew ffmpeg libraries are
  present (`brew install ffmpeg`); it needs ffmpeg at runtime on the receiving Mac too.

```sh
git clone https://github.com/mhat89/smartconnect-mac.git
cd smart-connect-mac
./macapp/build.sh --install     # builds the daemon + helper + app, copies to /Applications, launches
```

`build.sh` builds separate native apps for Apple Silicon and Intel into
`build/arm64/SmartConnect.app` and `build/x86_64/SmartConnect.app`. The Rust daemon is built for
`aarch64-apple-darwin` / `x86_64-apple-darwin`, the Swift helper, menu-bar app and Share extension
are compiled for `arm64-apple-macosx13.0` / `x86_64-apple-macosx13.0`, and each bundle is ad-hoc
signed. `--arch arm64` or `--arch x86_64` builds one architecture, `--dmg` packages
`dist/SmartConnect-<version>-<arch>.dmg`, and `--run` / `--install` build and use this Mac's
architecture (with `--install` copying it to `/Applications`).

## How it works

The Swift menu-bar app wraps the Rust daemon shared with the [Linux project](#credits).
The phone connects to `smartconnectd` over a TLS WebSocket, exactly as it would to the Windows app.
The daemon handles pairing, notifications, clipboard, SMS and phone status itself, and drives the
feature tiles. The menu-bar app talks to the daemon over a local control socket and hosts the
WebRTC streams in `WKWebView`s. A Swift helper handles the pasteboard, Bluetooth LE and screen locking.

```mermaid
flowchart LR
  Phone["Phone<br/>Smart Connect app"] <-->|"TLS WebSocket, TCP 52020"| D["smartconnectd<br/>(Rust)"]
  Phone <-.->|"WebRTC video, UDP"| App["SmartConnect.app<br/>WKWebView streams"]
  App <-->|"control socket"| D
  App --> Helper["smartconnect-mac-helper<br/>pasteboard, Bluetooth LE, lock"]
  D --> Helper
  D --> Desk["notifications, clipboard,<br/>screen lock"]
```

More in [Architecture](docs/architecture.md) and the [protocol notes](docs/protocol/README.md).

## Documentation

The macOS app wraps the same daemon and protocol as the Linux project, so most of the design notes
apply to both. Some troubleshooting commands and front ends are Linux-specific.

- [Documentation index](docs/index.md)
- [Protocol notes](docs/protocol/README.md) by service
- [Usage and command-line reference](docs/usage.md)
- [Architecture](docs/architecture.md)
- [Control socket API](docs/control-socket-api.md)
- [Security](docs/security.md)
- [Troubleshooting](docs/troubleshooting.md)
- [Changelog](CHANGELOG.md)

**Protocol by service**

[app streaming](docs/protocol/app-streaming.md) ·
[notifications](docs/protocol/notifications.md) ·
[SMS](docs/protocol/sms.md) ·
[mirroring](docs/protocol/mirroring.md) ·
[device status and tiles](docs/protocol/device-status-and-tiles.md) ·
[pairing and discovery](docs/protocol/pairing-and-discovery.md) ·
[clipboard](docs/protocol/clipboard.md) ·
[PC lock](docs/protocol/pc-lock.md).

## Disclaimer

smart-connect-mac is an independent, unofficial project. It is not affiliated with, endorsed by or
sponsored by Motorola or Lenovo. Motorola, Smart Connect, Ready For and related names and logos are
trademarks of their respective owners. They are used here only to say what this software works with.

The project exists for interoperability. It lets Macs talk to the Smart Connect app that is already
on your phone. The protocol was worked out through clean-room protocol analysis. This repository
contains no Motorola code or binaries. Using this software is at your own risk, and a future phone
app update may break it.

## Credits

The daemon and the protocol work come from the upstream Linux project,
[rudrahnpatel/smartconnect-linux](https://github.com/rudrahnpatel/smartconnect-linux), which makes a
Linux desktop look like a Windows PC to the same phone app. This repository adds a native macOS
menu-bar app, the macOS helper and the app-side features described above.

## License

MIT. See [LICENSE](LICENSE).
