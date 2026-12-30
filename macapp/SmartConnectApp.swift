// SmartConnect.app: a native menu-bar app for the macOS Smart Connect port.
//
// It is deliberately thin: `smartconnectd` owns pairing, the phone session, notifications and the
// control socket. The app subscribes to the daemon's status stream, shows notifications through
// UNUserNotificationCenter, renders the pairing QR, and forwards replies/clicks back over the
// control socket.

import AppKit
import Combine
import CoreAudio
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import QuickLookThumbnailing
import QuickLookUI
import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers
import UserNotifications
import WebKit

// MARK: - Shared paths (must match src/platform.rs)

enum Paths {
    static let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SmartConnect", isDirectory: true)
    static let controlSocket = appSupport.appendingPathComponent("control.sock").path
    static let iconCache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SmartConnect", isDirectory: true)
        .appendingPathComponent("app-icons", isDirectory: true)
    static let notificationsSocket = FileManager.default.temporaryDirectory
        .appendingPathComponent("smartconnect", isDirectory: true)
        .appendingPathComponent("notifications.sock").path
    static let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("SmartConnect", isDirectory: true)
    static let logs = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Logs/SmartConnect", isDirectory: true)
    static let daemonLog = logs.appendingPathComponent("smartconnectd.log")
    /// Cached phone app list (service 17 `cmd 1`), so the app grid (Streams on the Phone page
    /// and the panel) opens instantly even before the phone answers the fresh request.
    static let appsCache = cache.appendingPathComponent("apps-cache.json")
    /// Cached gallery list, so the Gallery tile shows the last photos the instant the app opens
    /// or the phone reconnects, before the fresh `gallery_list` answers over the phone link.
    static let galleryItemsCache = cache.appendingPathComponent("gallery-items.json")
    /// Cached phone-storage preview, so the Files tile shows the last folders/files while the
    /// macFUSE volume is still re-mounting after a reconnect.
    static let filesPreviewCache = cache.appendingPathComponent("files-preview.json")
    /// Monochrome template of the real app mark (from `AppIconSource.png`) for the menu-bar
    /// status item. Bundled as `MenuBarIcon.png` / `MenuBarIcon@2x.png`.
    static let menuBarIcon: NSImage = {
        let image = (NSImage(named: "MenuBarIcon")
            ?? Bundle.main.url(forResource: "MenuBarIcon", withExtension: "png")
                .flatMap { NSImage(contentsOf: $0) }
            ?? NSImage(systemSymbolName: "link", accessibilityDescription: "Smart Connect")
            ?? NSImage())
        image.isTemplate = true
        image.size = NSSize(width: 18, height: 18)
        return image
    }()
}

// MARK: - UNIX socket line I/O

enum UnixSocket {
    static func connect(path: String, timeout: TimeInterval = 4) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        // A closed daemon end would otherwise raise SIGPIPE from the write loop.
        var val: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &val, socklen_t(MemoryLayout<Int32>.size))
        if timeout > 0 {
            var tv = timeval(tv_sec: Int(timeout), tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: addr.sun_path) else {
            close(fd)
            return nil
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: bytes.count) { dst in
                for (i, b) in bytes.enumerated() { dst[i] = CChar(bitPattern: b) }
            }
        }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let ok = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, size) }
        }
        if ok != 0 {
            close(fd)
            return nil
        }
        return fd
    }

    /// Writes one whole `\n`-terminated line and reports failure. The old version dropped
    /// partial writes and every error sign — a full `SO_SNDTIMEO` read buffer (the daemon
    /// stopped draining us) made each send vanish silently and permanently. (Wire report:
    /// `cmd 9` beats and the `svc 1` accept never reached the daemon after a link stall.)
    @discardableResult
    static func writeLine(_ line: String, to fd: Int32) -> Bool {
        var data = Data(line.utf8)
        data.append(0x0A)
        var off = 0
        var ok = true
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: off), raw.count - off)
                if n > 0 {
                    off += n
                } else if n < 0 && errno == EINTR {
                    continue
                } else {
                    ok = false // buffer full past the send timeout, EPIPE, or the peer is gone
                    return
                }
            }
        }
        return ok
    }

    /// Reads one `\n`-terminated line. `tolerateTimeout` keeps waiting across `SO_RCVTIMEO`
    /// expirations instead of reporting EOF (the reply drain shares the control socket, where
    /// a 2 s data gap is normal — the drain used to die on the first quiet gap and never return).
    static func readLine(from fd: Int32, tolerateTimeout: Bool = false) -> String? {
        var buffer = [UInt8]()
        var byte: UInt8 = 0
        while true {
            let n = Darwin.read(fd, &byte, 1)
            if n < 0 {
                if errno == EINTR { continue }
                if tolerateTimeout && (errno == EAGAIN || errno == EWOULDBLOCK) { continue }
                return nil
            }
            if n <= 0 { return nil }
            if byte == 0x0A {
                return String(decoding: buffer, as: UTF8.self)
            }
            buffer.append(byte)
        }
    }
}

// MARK: - Daemon client

struct PhoneNotification: Codable, Identifiable, Hashable {
    var key: String
    var service: Int
    var app: String
    var pkg: String
    var title: String
    var body: String
    var replyable: Bool
    /// True when the phone sent a call-style (type 6) frame: no Open, call action pills instead.
    /// Optional because the daemon's status snapshot has no such field.
    var isCall: Bool?
    /// True for synthetic SMS notifications created by the daemon from Messages
    /// service traffic (`sms|…` keys): never suppressed as a Mac-app counterpart.
    var isSMS: Bool?
    /// The phone's own action buttons (bridged with the frame): accept/decline/silence match by
    /// name. Optional for the same reason.
    var actions: [NotificationAction]?
    /// Saved caller photo / app icon file from the daemon (CallData's `person_icon` is the caller).
    var picture: String?
    var icon: String?
    var id: String { key }
}

/// Call-notification helpers: the dialer's action labels are matched to the user-facing roles
/// (Accept / Decline / Silence / End). Unknown labels are shown verbatim.
enum CallUX {
    static func role(_ action: NotificationAction) -> String {
        let n = action.name.lowercased()
        if ["answer", "accept", "respond"].contains(where: n.contains) { return "accept" }
        if ["decline", "reject", "refuse"].contains(where: n.contains) { return "decline" }
        if n.contains("silence") { return "silence" }
        if ["hang up", "hangup", "end call", "end"].contains(where: n.contains) { return "hang" }
        return action.name
    }

    static func first(_ note: PhoneNotification, _ role: String) -> NotificationAction? {
        (note.actions ?? []).filter { !$0.reply && Self.role($0) == role }.first
    }

    /// A ringing call carries an Answer action; Android turns the same key into an ongoing-call
    /// notification (Answer gone, Hang-up present) once the call is picked up.
    static func isRinging(_ note: PhoneNotification) -> Bool {
        first(note, "accept") != nil
    }

    /// The pill label for one action: our wording for known roles, the dialer's otherwise.
    static func display(_ action: NotificationAction) -> String {
        switch role(action) {
        case "accept": return "Accept"
        case "decline": return "Decline"
        case "silence": return "Silence"
        case "hang": return "End"
        default: return action.name
        }
    }
}

/// Call presentation in the iPhone-calling style (Notifications rows, and the panel/Phone page
/// headers): caller avatar in a circle, name, status line, and round Answer/Decline (or End)
/// buttons — the red and green phone circles. The banner click does nothing here: only actions
/// run, and the streamed dialer app is never opened. When the dialer's action labels don't
/// match the known roles, plain labelled buttons list what the phone offers.
private struct CallCardView: View {
    var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }
    let note: PhoneNotification
    /// Compact: used inside notification rows. Full: the header cards.
    var compact = true

    var body: some View {
        let accept = CallUX.first(note, "accept")
        let decline = CallUX.first(note, "decline")
        let silence = CallUX.first(note, "silence")
        let hang = CallUX.first(note, "hang")
        let ringing = accept != nil
        let avatarSize: CGFloat = compact ? 46 : 64
        return HStack(spacing: compact ? 10 : 14) {
            CallAvatar(note: note, size: avatarSize)
            VStack(alignment: .leading, spacing: 2) {
                Text(note.title)
                    .font(.system(size: compact ? 14 : 17, weight: .semibold))
                    .lineLimit(1)
                Text(ringing ? "Incoming call" : "Ongoing call")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let silence, ringing, !compact, decline != nil {
                    Button("Silence") { run(silence) }
                        .buttonStyle(.link)
                        .controlSize(.small)
                        .padding(.top, 2)
                }
            }
            Spacer()
            if ringing, let accept, let decline {
                if compact {
                    HStack(spacing: 10) {
                        roundAction(decline, color: .red, icon: "phone.down.fill", label: nil, size: 38)
                        roundAction(accept, color: .green, icon: "phone.fill", label: nil, size: 38)
                    }
                } else {
                    HStack(alignment: .bottom, spacing: 40) {
                        roundAction(decline, color: .red, icon: "phone.down.fill", label: "Decline", size: 54)
                        roundAction(accept, color: .green, icon: "phone.fill", label: "Accept", size: 54)
                    }
                }
            } else if !ringing, let hang {
                // Ongoing: one red End circle at the right, iPhone-calling style.
                if compact {
                    roundAction(hang, color: .red, icon: "phone.down.fill", label: nil, size: 38)
                } else {
                    roundAction(hang, color: .red, icon: "phone.down.fill", label: "End", size: 54)
                        .padding(.trailing, 20)
                }
            } else {
                // Dialer labels we can't map: the phone's own wording as plain buttons.
                HStack(spacing: 6) {
                    ForEach((note.actions ?? []).filter { !$0.reply }, id: \.id) { action in
                        Button(CallUX.display(action)) { run(action) }
                            .buttonStyle(.link)
                            .controlSize(.small)
                    }
                }
            }
        }
        .padding(.vertical, compact ? 2 : 4)
        .contentShape(Rectangle())
    }

    private func run(_ action: NotificationAction) {
        // No handled-mark: the phone's own notification lifecycle (Answer gone / removed)
        // settles the row's section, the ongoing marker and the indicators.
        daemon.runAction(key: note.key, service: note.service, actionID: action.id, mark: false)
    }

    /// The iPhone-calling round button: colored circle, phone glyph, optional small label.
    private func roundAction(_ action: NotificationAction, color: Color, icon: String,
                             label: String?, size: CGFloat) -> some View {
        VStack(spacing: 3) {
            Button {
                run(action)
            } label: {
                Image(systemName: icon)
                    .font(.system(size: size * 0.42, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(Circle().fill(color))
                    .shadow(color: color.opacity(0.35), radius: 3, y: 1)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            if let label {
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// Avatar circle for a call: the caller's photo when the daemon saved one (CallData's
/// `person_icon` is the caller), else the app's launcher icon, else a person glyph — the
/// caller tiles on iOS.
private struct CallAvatar: View {
    let note: PhoneNotification
    let size: CGFloat

    var body: some View {
        let photo = note.picture.flatMap {
            FileManager.default.fileExists(atPath: $0) ? NSImage(contentsOfFile: $0) : nil
        }
        let appIcon = note.icon.flatMap {
            FileManager.default.fileExists(atPath: $0) ? NSImage(contentsOfFile: $0) : nil
        }
        return ZStack(alignment: .center) {
            Circle().fill(Color.secondary.opacity(0.15))
                .frame(width: size, height: size)
            if let photo {
                Image(nsImage: photo)
                    .resizable()
                    .scaledToFill()
                    .frame(width: size, height: size)
                    .clipShape(Circle())
            } else if let appIcon {
                Image(nsImage: appIcon)
                    .resizable()
                    .frame(width: size * 0.62, height: size * 0.62)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.14, style: .continuous))
            } else {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: size * 0.7))
                    .foregroundStyle(.secondary)
            }
        }
    }
}

/// The persistent call bar — the iPhone-calling equivalent of "the notification stays while the
/// call runs", for the Mac: a floating always-on-top panel at the top of the screen with the
/// caller's avatar, name, live duration and a red End circle. It appears when a call becomes
/// ongoing (however it was picked up) and disappears when the phone clears the notification
/// (call over). A UN banner cannot do this: macOS banners auto-dismiss within seconds.
@MainActor
final class CallPanelController: NSObject {
    static let shared = CallPanelController()
    private var panel: NSPanel?
    private var shownKey: String?
    private var lastShown: PhoneNotification?
    /// Key of the call whose banner the user dismissed with ✕: hidden for the
    /// rest of that call (ringing → ongoing included); the menu-bar call pill
    /// keeps the controls. Cleared when no call is active or a new call arrives.
    private var dismissedKey: String?
    private var timer: Timer?

    func start() {
        guard timer == nil else { return }
        // Half a second of polling is nothing (the daemon work all lives elsewhere) and makes
        // the panel immune to missed Combine events between objectWillChange and the value.
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { @MainActor in self?.refresh() }
        }
    }

    func refresh() {
        // The call banner only exists while the phone is connected: a dropped session has no
        // live call to show, so hide the panel instead of leaving a stale in-progress card.
        let daemon = DaemonClient.shared
        guard daemon.status?.connected == true,
              let call = daemon.ringingCall ?? daemon.ongoingCall else {
            dismissedKey = nil
            dismiss()
            return
        }
        if dismissedKey != nil && dismissedKey != call.key {
            dismissedKey = nil // a different call: show its banner again
        }
        if dismissedKey == call.key {
            if panel != nil {
                panel?.orderOut(nil)
                panel = nil
            }
            shownKey = call.key
            lastShown = call
            return
        }
        // Reinstall only on real changes (new key, or the same key's frame gained content), so
        // the timer-driven tick does not churn the hosting view.
        if shownKey == call.key && lastShown == call { return }
        installAnyways(call: call)
    }

    private func installAnyways(call: PhoneNotification) {
        shownKey = call.key
        lastShown = call
        if panel == nil {
            let frame = NSRect(x: 0, y: 0, width: 372, height: 78)
            let p = NSPanel(contentRect: frame,
                            styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            p.isMovableByWindowBackground = true
            p.isReleasedWhenClosed = false
            panel = p
        }
        let hosting = NSHostingView(rootView:
            CallPanelContent(onDismiss: { [weak self] in self?.dismissPanel() })
                .environmentObject(DaemonClient.shared)
        )
        panel?.contentView = hosting
        placeAndShow()
        NSLog("SmartConnect: call: call card shown for \(call.key) (\(CallUX.isRinging(call) ? "ringing" : "ongoing"))")
    }

    private func placeAndShow() {
        guard let panel else { return }
        let screen = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        panel.setFrame(NSRect(x: screen.midX - panel.frame.width / 2,
                              y: screen.maxY - panel.frame.height - 6,
                              width: panel.frame.width, height: panel.frame.height),
                       display: true)
        panel.orderFront(nil)
    }

    /// ✕ on the banner: hide it for the rest of this call (see `dismissedKey`).
    func dismissPanel() {
        dismissedKey = shownKey ?? lastShown?.key
        guard panel != nil else { return }
        panel?.orderOut(nil)
        panel = nil
        NSLog("SmartConnect: call: call card dismissed by user (pill keeps the controls)")
    }

    private func dismiss() {
        guard panel != nil else { return }
        panel?.orderOut(nil)
        panel = nil
        shownKey = nil
        lastShown = nil
        NSLog("SmartConnect: call: call card hidden (no ringing or ongoing call)")
    }
}

private struct CallPanelContent: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }
    /// ✕ button: hide this banner for the rest of the call (pill keeps controls).
    var onDismiss: () -> Void = {}

    private var dismissButton: some View {
        Button(action: onDismiss) {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .background(Circle().fill(Color.primary.opacity(0.10)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Dismiss — call controls stay in the menu bar")
        .accessibilityLabel("Dismiss call banner")
    }

    var body: some View {
        if let ringing = daemon.ringingCall {
            ringingCard(ringing)
        } else if let call = daemon.ongoingCall {
            ongoingCard(call)
        }
    }

    /// The iPhone incoming-call banner: avatar, name, and the red Decline / green Accept round
    /// buttons at the right.
    private func ringingCard(_ call: PhoneNotification) -> some View {
        HStack(spacing: 12) {
            dismissButton
            CallAvatar(note: call, size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(call.title)
                    .font(.system(.body, design: .default, weight: .semibold))
                    .lineLimit(1)
                HStack(spacing: 4) {
                    Image(systemName: "phone.badge.waveform")
                        .font(.caption2)
                    Text("Incoming call")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            callButton(call, CallUX.first(call, "decline"), color: .red, icon: "phone.down.fill")
            callButton(call, CallUX.first(call, "accept"), color: .green, icon: "phone.fill")
            if let silence = CallUX.first(call, "silence") {
                Button("Silence") {
                    daemon.runAction(key: call.key, service: call.service, actionID: silence.id, mark: false)
                }
                .font(.caption2)
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .background(CallCardBackground())
    }

    /// The ongoing bar: avatar, name, live duration, red End circle.
    private func ongoingCard(_ call: PhoneNotification) -> some View {
        let start = daemon.ongoingCallSince ?? Date()
        return HStack(spacing: 12) {
            dismissButton
            CallAvatar(note: call, size: 42)
            VStack(alignment: .leading, spacing: 1) {
                Text(call.title)
                    .font(.system(.body, design: .default, weight: .semibold))
                    .lineLimit(1)
                TimelineView(.periodic(from: start, by: 1)) { _ in
                    let elapsed = max(0, Int(Date().timeIntervalSince(start)))
                    Text("Ongoing call · \(elapsed / 60):\(String(format: "%02d", elapsed % 60))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            callButton(call, CallUX.first(call, "hang"), color: .red, icon: "phone.down.fill")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .background(CallCardBackground())
    }

    /// The round phone button (nil action → no button; unknown dialer labels fall back in rows).
    @ViewBuilder
    private func callButton(_ call: PhoneNotification, _ action: NotificationAction?,
                            color: Color, icon: String) -> some View {
        if let action {
            Button {
                daemon.runAction(key: call.key, service: call.service, actionID: action.id, mark: false)
            } label: {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(Circle().fill(color))
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
        }
    }
}

/// Settings presets for where the Share Hub pill docks. The pill only ever sits flush
/// against the top, left or right screen edge (never floating mid-screen); dragging it
/// slides it along edges and it snaps to the nearest edge on release. `edgeCustom`
/// means the stored edge+offset does not match any preset (the user dragged it there).
enum ShareHubAnchor: String, CaseIterable {
    case topLeft
    case topCenter
    case topRight
    case middleLeft
    case middleRight
    case edgeCustom

    var label: String {
        switch self {
        case .topLeft: return "Top left"
        case .topCenter: return "Top center"
        case .topRight: return "Top right"
        case .middleLeft: return "Left (middle)"
        case .middleRight: return "Right (middle)"
        case .edgeCustom: return "Custom (dragged along edge)"
        }
    }
}

/// Which screen edge the Share Hub pill sticks to.
enum ShareHubEdge: String {
    case top
    case left
    case right
}

/// Windows-style Share Hub: a small floating pill at the screen edge. Click it to open a
/// drop area; drag files onto the area (or the pill) and they are sent to the phone over
/// the existing fex sender (`FileSender`). The pill can be dragged anywhere and remembers
/// where it was put; Settings also offers edge presets. See `.notes/share-hub-dropzone-plan.md`.
@MainActor
final class ShareHubController: NSObject {
    static let shared = ShareHubController()

    enum Mode {
        case handle
        case expanded
        case sending
        var size: NSSize {
            switch self {
            case .handle: return NSSize(width: 176, height: 34)
            case .expanded, .sending: return NSSize(width: 356, height: 178)
            }
        }
    }

    private var panel: NSPanel?
    private(set) var mode: Mode = .handle
    private(set) var dropTargeted = false
    private var started = false
    private var mouseUpMonitor: Any?

    /// Panel size for the current mode and dock edge: the collapsed pill is
    /// vertical (34×176) on the left/right edges, horizontal elsewhere. The
    /// expanded panel grows with the pending-offer list (capped, scrollable).
    var currentSize: NSSize {
        switch mode {
        case .handle:
            let base = Mode.handle.size
            return Self.dockEdge == .top ? base : NSSize(width: base.height, height: base.width)
        case .expanded:
            if tab == .clipboard {
                return NSSize(width: Mode.expanded.size.width, height: 330)
            }
            if pending.isEmpty && staged.isEmpty {
                return Mode.expanded.size
            }
            var height = 150
            if !pending.isEmpty { height += min(pending.count, 5) * 36 + 40 }
            if !staged.isEmpty { height += min(staged.count, 4) * 36 + 64 }
            return NSSize(width: Mode.expanded.size.width, height: CGFloat(min(640, max(240, height))))
        case .sending:
            return Mode.sending.size
        }
    }

    /// Files the phone has offered (Share Hub staging), awaiting download choice.
    private(set) var pending: [(id: String, name: String, ageSec: Int)] = []
    private(set) var checked: Set<String> = []
    /// Smart-share catalog from the phone (recent files + documents), newest first.
    private(set) var catalog: [(path: String, name: String, size: UInt64)] = []
    private(set) var catalogChecked: Set<String> = []
    private(set) var catalogHidden: Set<String> = []
    private var pollTimer: Timer?

    var catalogVisibleCount: Int {
        catalog.filter { !catalogHidden.contains($0.path) }.count
    }

    /// Files staged in the phone's Share Hub list (svc 168 cmd 2001/2002 sync),
    /// with absolute `/sdcard/...` paths.
    private(set) var staged: [(fileId: String, name: String, path: String, size: UInt64)] = []
    private(set) var stagedChecked: Set<String> = []

    /// Expanded-panel tab (Share Hub lists vs Clipboard history), Windows-style.
    enum Tab {
        case share
        case clipboard
    }
    private(set) var tab: Tab = .share
    /// Texts copied on the phone (newest first) for the Clipboard tab picker.
    private(set) var clipHistory: [(id: Int64, text: String)] = []
    private(set) var clipAppliedId: Int64?

    func switchTab(_ newTab: Tab) {
        guard newTab != tab else { return }
        tab = newTab
        if mode == .expanded, let panel {
            let newSize = currentSize
            panel.setFrame(NSRect(origin: Self.dockOrigin(size: newSize), size: newSize), display: true)
            clampToScreen(panel)
        }
        reinstall()
    }

    /// Put a history entry on this Mac's clipboard (daemon writes the pasteboard).
    func applyClip(id: Int64) {
        Task {
            _ = await DaemonClient.shared.clipboardApply(id: id)
            clipAppliedId = id
            reinstall()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) { [weak self] in
                guard let self, self.clipAppliedId == id else { return }
                self.clipAppliedId = nil
                self.reinstall()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) { [weak self] in
                guard let self, self.mode == .expanded, self.tab == .clipboard else { return }
                self.setMode(.handle)
            }
        }
    }

    /// Text dropped onto the panel: send it to the phone's clipboard.
    func handleDropText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        setMode(.sending)
        Task {
            _ = await DaemonClient.shared.clipboardSend(text: trimmed)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.mode == .sending else { return }
            self.setMode(.handle)
        }
    }

    func toggleStagedChecked(_ fileId: String) {
        if stagedChecked.contains(fileId) { stagedChecked.remove(fileId) } else { stagedChecked.insert(fileId) }
        reinstall()
    }

    /// Remove an entry from the staged list locally and on the phone (cmd 2002).
    func unstage(_ fileId: String) {
        stagedChecked.remove(fileId)
        Task {
            _ = await DaemonClient.shared.sharehubUnstage(ids: [fileId])
            await refreshPending()
        }
    }

    /// Download checked staged items from the mounted phone storage.
    func downloadStagedChecked() {
        let relPaths = staged.filter { stagedChecked.contains($0.fileId) }.map { item -> String in
            item.path.hasPrefix("/sdcard/") ? String(item.path.dropFirst("/sdcard".count)) : item.path
        }
        downloadFromMount(relativePaths: relPaths) { [weak self] in
            self?.stagedChecked.removeAll()
        }
    }

    func toggleCatalogChecked(_ path: String) {
        if catalogChecked.contains(path) { catalogChecked.remove(path) } else { catalogChecked.insert(path) }
        reinstall()
    }

    func hideCatalogItem(_ path: String) {
        catalogHidden.insert(path)
        catalogChecked.remove(path)
        if mode == .expanded, let panel {
            let newSize = currentSize
            if newSize != panel.frame.size {
                panel.setFrame(NSRect(origin: Self.dockOrigin(size: newSize), size: newSize), display: true)
                clampToScreen(panel)
            }
        }
        reinstall()
    }

    /// Download the checked catalog items from the phone's mounted storage to this
    /// Mac's receive folder (the mount is the reliable byte path here).
    func downloadCatalogChecked() {
        downloadFromMount(relativePaths: Array(catalogChecked)) { [weak self] in
            self?.catalogChecked.removeAll()
        }
    }

    /// Copy volume-relative paths (`/Download/x` style) from the mounted phone
    /// storage into the receive folder, showing the sending state meanwhile.
    func downloadFromMount(relativePaths: [String], onDone: @escaping () -> Void) {
        guard !relativePaths.isEmpty else { return }
        setMode(.sending)
        Task {
            let reply = await DaemonClient.shared.request("files_status")
            let vol = (reply["volumes"] as? [String])?.first ?? ""
            let destDir = DaemonClient.shared.status?.receiveDir
                ?? ("~/Downloads/Smart Connect" as NSString).expandingTildeInPath
            await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                try? fm.createDirectory(atPath: destDir, withIntermediateDirectories: true)
                for path in relativePaths {
                    let src = (vol as NSString).appendingPathComponent(path)
                    let name = (path as NSString).lastPathComponent
                    var dst = (destDir as NSString).appendingPathComponent(name)
                    var n = 2
                    while fm.fileExists(atPath: dst) {
                        let stem = (name as NSString).deletingPathExtension
                        let ext = (name as NSString).pathExtension
                        let renamed = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
                        dst = (destDir as NSString).appendingPathComponent(renamed)
                        n += 1
                    }
                    try? fm.copyItem(atPath: src, toPath: dst)
                }
            }.value
            onDone()
            setMode(.handle)
            await refreshPending()
        }
    }

    func toggleChecked(_ id: String) {
        if checked.contains(id) { checked.remove(id) } else { checked.insert(id) }
        reinstall()
    }

    func dismissPending(_ id: String) {
        checked.remove(id)
        Task {
            _ = await DaemonClient.shared.sharehubDismiss(ids: [id])
            await refreshPending()
        }
    }

    func downloadChecked() {
        let ids = Array(checked)
        guard !ids.isEmpty else { return }
        setMode(.sending)
        Task {
            _ = await DaemonClient.shared.sharehubDownload(ids: ids)
            await refreshPending()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.mode == .sending else { return }
            self.setMode(.handle)
        }
    }

    /// Poll the daemon's pending Share Hub list; reinstalls the content (and
    /// resizes when expanded) only when the list actually changed.
    func refreshPending() async {
        let reply = await DaemonClient.shared.sharehubList()
        guard let rows = reply["pending"] as? [[String: Any]] else { return }
        let newPending: [(id: String, name: String, ageSec: Int)] = rows.compactMap { row in
            guard let id = row["id"] as? String else { return nil }
            return (id: id, name: row["name"] as? String ?? "Shared file", ageSec: row["ageSec"] as? Int ?? 0)
        }
        let histReply = await DaemonClient.shared.clipboardHistory()
        let newHistory: [(id: Int64, text: String)] =
            (histReply["items"] as? [[String: Any]] ?? []).compactMap { row in
                guard let id = (row["id"] as? NSNumber)?.int64Value, let text = row["text"] as? String else { return nil }
                return (id: id, text: text)
            }
        let newStaged: [(fileId: String, name: String, path: String, size: UInt64)] =
            (reply["staged"] as? [[String: Any]] ?? []).compactMap { row in
                guard let fileId = row["fileId"] as? String, let path = row["path"] as? String else { return nil }
                let size = (row["size"] as? NSNumber)?.uint64Value ?? 0
                let name = row["name"] as? String ?? (path as NSString).lastPathComponent
                return (fileId: fileId, name: name, path: path, size: size)
            }
        let signature = (newPending.map { "\($0.id)\($0.name)" } + newStaged.map { "\($0.fileId)\($0.size)" } + newHistory.map { "\($0.id):\($0.text.count)" })
            .joined(separator: "|")
        let oldSignature = (pending.map { "\($0.id)\($0.name)" } + staged.map { "\($0.fileId)\($0.size)" } + clipHistory.map { "\($0.id):\($0.text.count)" })
            .joined(separator: "|")
        let ids = Set(newPending.map(\.id))
        let prunedChecked = checked.intersection(ids)
        let stagedIds = Set(newStaged.map(\.fileId))
        let prunedStagedChecked = stagedChecked.intersection(stagedIds)
        guard signature != oldSignature || prunedChecked != checked || prunedStagedChecked != stagedChecked else { return }
        pending = newPending
        checked = prunedChecked
        staged = newStaged
        stagedChecked = prunedStagedChecked
        clipHistory = newHistory
        if mode == .expanded, let panel {
            let newSize = currentSize
            if newSize != panel.frame.size {
                panel.setFrame(NSRect(origin: Self.dockOrigin(size: newSize), size: newSize), display: true)
                clampToScreen(panel)
            }
        }
        reinstall()
    }

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: "shareHubEnabled") as? Bool ?? true
    }

    /// The edge the pill sticks to (top by default) and its offset along that edge,
    /// measured from the edge's start (left for top, bottom for left/right), in points.
    static var dockEdge: ShareHubEdge {
        let raw = UserDefaults.standard.string(forKey: "shareHubDockEdge") ?? ShareHubEdge.top.rawValue
        return ShareHubEdge(rawValue: raw) ?? .top
    }

    static var dockOffset: Double {
        UserDefaults.standard.object(forKey: "shareHubDockOffset") as? Double ?? -1
    }

    private static func setDock(edge: ShareHubEdge, offset: Double) {
        UserDefaults.standard.set(edge.rawValue, forKey: "shareHubDockEdge")
        UserDefaults.standard.set(offset, forKey: "shareHubDockOffset")
        NotificationCenter.default.post(name: Notification.Name("shareHubAnchorChanged"), object: nil)
    }

    /// Which Settings preset the current dock matches (or `.edgeCustom` after a drag).
    static func currentPreset(size: NSSize = Mode.handle.size) -> ShareHubAnchor {
        let vf = visibleFrame
        let span: Double = dockEdge == .top ? Double(vf.width - size.width) : Double(vf.height - size.height)
        let offset = dockOffset < 0 ? span / 2 : dockOffset
        let tol: Double = 24
        switch dockEdge {
        case .top:
            if abs(offset - Double(ShareHubController.edgeMargin)) <= tol { return .topLeft }
            if abs(offset - Double(vf.width / 2 - size.width / 2)) <= tol { return .topCenter }
            if abs(offset - Double(vf.width - size.width - ShareHubController.edgeMargin)) <= tol { return .topRight }
        case .left:
            if abs(offset - Double(vf.height / 2 - size.height / 2)) <= tol { return .middleLeft }
        case .right:
            if abs(offset - Double(vf.height / 2 - size.height / 2)) <= tol { return .middleRight }
        }
        return .edgeCustom
    }

    func start() {
        guard !started else { return }
        started = true
        NotificationCenter.default.addObserver(
            self, selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        applySettings()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.refreshPending() }
        }
        Task { @MainActor in await refreshPending() }
    }

    /// Re-read Settings and show/hide/reposition the pill. Called on app start and
    /// whenever the Settings toggles change.
    func applySettings() {
        guard Self.isEnabled else {
            panel?.orderOut(nil)
            return
        }
        let p = ensurePanel()
        let size = currentSize
        let origin = Self.dockOrigin(size: size)
        p.setFrame(NSRect(origin: origin, size: size), display: true)
        clampToScreen(p)
        reinstall()
        p.orderFront(nil)
    }

    /// Move the pill to a preset dock position (Settings picker) and remember it.
    func setAnchor(_ anchor: ShareHubAnchor) {
        let size = Mode.handle.size
        let vf = Self.visibleFrame
        let m = Double(Self.edgeMargin)
        switch anchor {
        case .topLeft: Self.setDock(edge: .top, offset: m)
        case .topCenter: Self.setDock(edge: .top, offset: Double(vf.width / 2 - size.width / 2))
        case .topRight: Self.setDock(edge: .top, offset: Double(vf.width - size.width) - m)
        case .middleLeft: Self.setDock(edge: .left, offset: Double(vf.height / 2 - size.height / 2))
        case .middleRight: Self.setDock(edge: .right, offset: Double(vf.height / 2 - size.height / 2))
        case .edgeCustom: break
        }
        applySettings()
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: Mode.handle.size.width, height: Mode.handle.size.height),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .floating
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        p.isReleasedWhenClosed = false
        panel = p
        return p
    }

    private func reinstall() {
        guard let panel else { return }
        let hosting = NSHostingView(rootView: ShareHubContent(controller: self, mode: mode, targeted: dropTargeted, edge: Self.dockEdge, pending: pending, checked: checked, staged: staged, stagedChecked: stagedChecked, tab: tab, clipHistory: clipHistory, clipAppliedId: clipAppliedId, catalog: catalog.filter { !catalogHidden.contains($0.path) }, catalogChecked: catalogChecked, size: currentSize))
        // NSHostingView's default sizingOptions resize the window to the
        // content's ideal size (176pt wide for the rotated pill capsule),
        // which left the visual pill floating ~71pt from the docked edge
        // inside a square panel. Opt out and drive the frame ourselves.
        hosting.sizingOptions = []
        panel.contentView = hosting
        panel.contentMinSize = currentSize
        panel.contentMaxSize = currentSize
        if panel.frame.size != currentSize {
            panel.setFrame(NSRect(origin: panel.frame.origin, size: currentSize), display: true)
        }
        hosting.frame = NSRect(origin: .zero, size: currentSize)
        // SwiftUI's first layout pass in the full app can still resize the
        // window to the content's ideal size after the synchronous pin above
        // (observed: width grows 34 -> 176 within a second of launch, leaving
        // the rotated pill floating inside a square panel). Re-assert the
        // computed size once layout has settled; it sticks after that.
        for delay in [0.15, 0.6] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak panel] in
                guard let self, let panel, panel.frame.size != self.currentSize else { return }
                panel.setFrame(NSRect(origin: Self.dockOrigin(size: self.currentSize), size: self.currentSize), display: true)
            }
        }
    }

    private func setMode(_ newMode: Mode) {
        mode = newMode
        guard let panel else { return }
        let newSize = currentSize
        if newSize != panel.frame.size {
            // Grow/shrink from the docked edge: the stored edge+offset (clamped
            // for the new size) decides the origin, so the panel stays flush.
            panel.setFrame(NSRect(origin: Self.dockOrigin(size: newSize), size: newSize), display: true)
            clampToScreen(panel)
        }
        reinstall()
    }

    func toggleExpanded() {
        setMode(mode == .handle ? .expanded : .handle)
    }

    func setDropTargeted(_ targeted: Bool) {
        guard targeted != dropTargeted else { return }
        dropTargeted = targeted
        reinstall()
    }

    private var manageWindow: NSWindow?

    /// Opens (or raises) the Share Hub management window: the files this Mac shares
    /// to the phone (checklist = included in the share, trash = delete) and the files
    /// on the phone's mounted storage (checklist = download to this Mac).
    func showManageWindow() {
        if let manageWindow {
            manageWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let root = ShareHubManageView()
            .environmentObject(DaemonClient.shared)
            .frame(minWidth: 520, minHeight: 460)
        let hosting = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: hosting)
        window.title = "Share Hub"
        window.styleMask = [.titled, .closable, .resizable]
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 560, height: 600))
        window.center()
        manageWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Files dropped onto the pill/area: hand them to the existing fex sender (which
    /// does the size/count preflight and banners), show a sending state, then collapse.
    func handleDrop(urls: [URL]) {
        let paths = urls.map(\.path).filter { !$0.isEmpty }
        guard !paths.isEmpty else { return }
        dropTargeted = false
        setMode(.sending)
        FileSender.shared.send(paths: paths)
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            guard let self, self.mode == .sending else { return }
            self.setMode(.handle)
        }
    }

    // MARK: - Pill dragging (moved by the content's DragGesture)
    //
    // The panel is positioned from the global mouse location, not the gesture's
    // translation: the content view moves with the panel, so view-relative
    // translation drifts and the pill lags/leads the cursor. `grabOffset` is the
    // distance from the panel origin to the mouse when the drag started.

    private var grabOffset: NSPoint?
    private var dragStartMouse: NSPoint?

    func dragBegan() {
        guard grabOffset == nil, let panel else { return }
        let mouse = NSEvent.mouseLocation
        grabOffset = NSPoint(x: mouse.x - panel.frame.origin.x, y: mouse.y - panel.frame.origin.y)
        dragStartMouse = mouse
        // The SwiftUI DragGesture is cancelled when the panel moves under it, so
        // its onEnded never fires — detect the release with a local mouse-up
        // monitor instead (finishDrag is idempotent if both ever fire).
        if mouseUpMonitor == nil {
            mouseUpMonitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseUp) { [weak self] event in
                self?.finishDrag()
                return event
            }
        }
    }

    func dragMoved() {
        guard let panel, let grab = grabOffset else { return }
        let mouse = NSEvent.mouseLocation
        panel.setFrameOrigin(NSPoint(x: mouse.x - grab.x, y: mouse.y - grab.y))
        clampToScreen(panel)
    }

    func dragEnded() {
        finishDrag()
    }

    /// End-of-drag handling shared by the gesture and the mouse-up monitor:
    /// a sub-threshold press is a click (toggle the drop area); anything else
    /// snaps the pill flush to its nearest edge.
    private func finishDrag() {
        guard let panel, grabOffset != nil else { return }
        if let monitor = mouseUpMonitor {
            NSEvent.removeMonitor(monitor)
            mouseUpMonitor = nil
        }
        let startMouse = dragStartMouse
        grabOffset = nil
        dragStartMouse = nil
        let mouse = NSEvent.mouseLocation
        let moved: CGFloat = startMouse.map { hypot(mouse.x - $0.x, mouse.y - $0.y) } ?? 0
        if moved < 6 {
            toggleExpanded()
            return
        }
        snapToNearestEdge(panel)
    }

    /// Dock the pill flush against whichever edge (top/left/right) its center is
    /// closest to, keeping its position along that edge, and remember the dock.
    private func snapToNearestEdge(_ panel: NSPanel) {
        let vf = Self.visibleFrame
        let center = NSPoint(x: panel.frame.midX, y: panel.frame.midY)
        let dTop = vf.maxY - center.y
        let dLeft = center.x - vf.minX
        let dRight = vf.maxX - center.x
        let edge: ShareHubEdge
        let offset: Double
        if dTop <= dLeft && dTop <= dRight {
            edge = .top
            offset = Double(center.x - vf.minX - panel.frame.width / 2)
        } else if dLeft <= dRight {
            edge = .left
            offset = Double(center.y - vf.minY - panel.frame.height / 2)
        } else {
            edge = .right
            offset = Double(center.y - vf.minY - panel.frame.height / 2)
        }
        Self.setDock(edge: edge, offset: offset)
        // The pill also changes shape when the edge changes (vertical on the
        // sides), so resize to the new currentSize while moving to the dock.
        let targetSize = currentSize
        let target = Self.dockOrigin(size: targetSize)
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrame(NSRect(origin: target, size: targetSize), display: true)
        }
        reinstall()
    }

    @objc private func screenParametersChanged() {
        guard Self.isEnabled, let panel, panel.isVisible else { return }
        panel.setFrameOrigin(Self.dockOrigin(size: panel.frame.size))
        clampToScreen(panel)
    }

    private func clampToScreen(_ p: NSPanel) {
        let screen = Self.visibleFrame
        var origin = p.frame.origin
        origin.x = min(max(origin.x, screen.minX + 4), max(screen.minX + 4, screen.maxX - p.frame.width - 4))
        origin.y = min(max(origin.y, screen.minY + 4), max(screen.minY + 4, screen.maxY - p.frame.height - 4))
        if origin != p.frame.origin { p.setFrameOrigin(origin) }
    }

    /// Inset from the docked screen edge (keeps the pill's shadow visible).
    static let edgeMargin: CGFloat = 8

    /// Visible frame of the screen the pill belongs to. `NSScreen.main` is nil
    /// whenever this accessory app has no key window (the common case while the
    /// user interacts with other apps), which sent every position computation to
    /// the 1280×800 fallback rect — the pill jumped mid-screen on expand. Prefer
    /// the panel's own screen, then the screen containing the mouse.
    static var visibleFrame: NSRect {
        if let panel = shared.panel, let screen = panel.screen {
            return screen.visibleFrame
        }
        let mouse = NSEvent.mouseLocation
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) }) {
            return screen.visibleFrame
        }
        return NSScreen.main?.visibleFrame ?? NSScreen.screens.first?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
    }

    /// Origin for the stored dock (edge + offset along it), clamped to the screen.
    /// An unset offset (-1) means centered along the edge.
    private static func dockOrigin(size: NSSize) -> NSPoint {
        let vf = visibleFrame
        let m = edgeMargin
        switch dockEdge {
        case .top:
            let span = max(0, vf.width - size.width)
            let off = dockOffset < 0 ? span / 2 : min(max(CGFloat(dockOffset), m), max(m, span - m))
            return NSPoint(x: vf.minX + off, y: vf.maxY - size.height - m)
        case .left:
            let span = max(0, vf.height - size.height)
            let off = dockOffset < 0 ? span / 2 : min(max(CGFloat(dockOffset), m), max(m, span - m))
            return NSPoint(x: vf.minX + m, y: vf.minY + off)
        case .right:
            let span = max(0, vf.height - size.height)
            let off = dockOffset < 0 ? span / 2 : min(max(CGFloat(dockOffset), m), max(m, span - m))
            return NSPoint(x: vf.maxX - size.width - m, y: vf.minY + off)
        }
    }
}

/// Share Hub management window: what this Mac shares to the phone (top-level items of
/// the serve folder; checked = included in the share via the `.smartconnect-share`
/// manifest the serve VFS honours, trash = delete the file) and what is on the phone's
/// mounted storage (checked = download to this Mac's receive folder, × = remove the
/// entry from this list only).
private struct ShareHubManageView: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }

    @State private var macItems: [(name: String, isDir: Bool)] = []
    @State private var included: Set<String> = []
    @State private var phoneItems: [(name: String, isDir: Bool)] = []
    @State private var phoneChecked: Set<String> = []
    @State private var phoneHidden: Set<String> = []
    @State private var statusLine: String?
    @State private var phoneVolume: String?

    private var shareDir: String {
        UserDefaults.standard.string(forKey: "shareServeDir")
            ?? ("~/Downloads/SmartConnectShare" as NSString).expandingTildeInPath
    }

    private var manifestPath: String { (shareDir as NSString).appendingPathComponent(".smartconnect-share") }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Shared from this Mac")
                .font(.headline)
            Text(shareDir)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            if macItems.isEmpty {
                Text("No files in the shared folder yet. Anything you put in this folder shows up here.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                List {
                    ForEach(macItems, id: \.name) { item in
                        HStack(spacing: 8) {
                            Toggle("", isOn: Binding(
                                get: { included.contains(item.name) },
                                set: { toggleIncluded(item.name, $0) }))
                            .labelsHidden()
                            Image(systemName: item.isDir ? "folder.fill" : "doc.fill")
                                .foregroundStyle(.secondary)
                            Text(item.name).lineLimit(1)
                            Spacer()
                            Button(role: .destructive) {
                                trashMacItem(item.name)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.borderless)
                            .help("Move to Trash (the phone will no longer see it)")
                        }
                    }
                }
                .frame(minHeight: 150)
            }
            Text("Checked items are visible to the phone in Smart Connect's Files tab; unchecked items stay on this Mac only. Deleting here moves the file to the Trash.")
                .font(.caption)
                .foregroundStyle(.secondary)

            Divider()

            HStack {
                Text("On this phone")
                    .font(.headline)
                Spacer()
                Button("Refresh") { reloadPhone() }
                    .controlSize(.small)
            }
            if let phoneVolume {
                Text(phoneVolume)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            let visiblePhone = phoneItems.filter { !phoneHidden.contains($0.name) }
            if visiblePhone.isEmpty {
                Text(phoneVolume == nil
                     ? "Phone storage is not mounted right now (connect the phone; it mounts in the Finder sidebar)."
                     : "Nothing listed from the phone storage root.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            } else {
                List {
                    ForEach(visiblePhone, id: \.name) { item in
                        HStack(spacing: 8) {
                            Toggle("", isOn: Binding(
                                get: { phoneChecked.contains(item.name) },
                                set: { on in
                                    if on { phoneChecked.insert(item.name) } else { phoneChecked.remove(item.name) }
                                }))
                            .labelsHidden()
                            Image(systemName: item.isDir ? "folder.fill" : "doc.fill")
                                .foregroundStyle(.secondary)
                            Text(item.name).lineLimit(1)
                            Spacer()
                            Button {
                                phoneHidden.insert(item.name)
                                phoneChecked.remove(item.name)
                            } label: {
                                Image(systemName: "xmark.circle")
                            }
                            .buttonStyle(.borderless)
                            .help("Remove from this list (does not delete the file on the phone)")
                        }
                    }
                }
                .frame(minHeight: 120)
                HStack {
                    Text("\(phoneChecked.count) selected")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Download checked to this Mac") { downloadChecked() }
                        .buttonStyle(.borderedProminent)
                        .disabled(phoneChecked.isEmpty)
                }
            }
            if let statusLine {
                Text(statusLine)
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .onAppear {
            reloadMac()
            reloadPhone()
        }
    }

    private func reloadMac() {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: shareDir)) ?? []
        macItems = names
            .filter { !$0.hasPrefix(".") }
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
            .map { name in
                let isDir = (try? fm.attributesOfItem(atPath: (shareDir as NSString).appendingPathComponent(name)))?[.type] as? FileAttributeType == .typeDirectory
                return (name: name, isDir: isDir)
            }
        if let text = try? String(contentsOfFile: manifestPath, encoding: .utf8) {
            included = Set(text.split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        } else {
            included = Set(macItems.map(\.name))
        }
    }

    private func toggleIncluded(_ name: String, _ on: Bool) {
        if on { included.insert(name) } else { included.remove(name) }
        let text = included.sorted().joined(separator: "\n") + "\n"
        try? text.write(toFile: manifestPath, atomically: true, encoding: .utf8)
    }

    private func trashMacItem(_ name: String) {
        let path = (shareDir as NSString).appendingPathComponent(name)
        let alert = NSAlert()
        alert.messageText = "Move “\(name)” to the Trash?"
        alert.informativeText = "The phone will no longer see this item. You can recover it from the Trash."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Move to Trash")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        do {
            try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: nil)
            statusLine = "Moved \(name) to the Trash."
        } catch {
            statusLine = "Couldn't trash \(name): \(error.localizedDescription)"
        }
        reloadMac()
    }

    private func reloadPhone() {
        Task {
            let reply = await daemon.request("files_status")
            let vols = reply["volumes"] as? [String] ?? []
            // The phone's Share Hub staging area is its Download folder (the staged
            // files live there; the queue itself is app-local state on the phone).
            let root = vols.first
            let vol = root.flatMap { r in
                let download = (r as NSString).appendingPathComponent("Download")
                return FileManager.default.fileExists(atPath: download) ? download : r
            }
            phoneVolume = vol
            guard let vol else {
                phoneItems = []
                return
            }
            let fm = FileManager.default
            let names = (try? fm.contentsOfDirectory(atPath: vol)) ?? []
            phoneItems = names
                .filter { !$0.hasPrefix(".") }
                .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
                .map { name in
                    let isDir = (try? fm.attributesOfItem(atPath: (vol as NSString).appendingPathComponent(name)))?[.type] as? FileAttributeType == .typeDirectory
                    return (name: name, isDir: isDir)
                }
        }
    }

    private func downloadChecked() {
        guard let vol = phoneVolume, !phoneChecked.isEmpty else { return }
        let destDir = daemon.status?.receiveDir ?? ("~/Downloads/Smart Connect" as NSString).expandingTildeInPath
        let fm = FileManager.default
        try? fm.createDirectory(atPath: destDir, withIntermediateDirectories: true)
        var ok = 0
        var failed = 0
        for name in phoneChecked.sorted() {
            let src = (vol as NSString).appendingPathComponent(name)
            var dst = (destDir as NSString).appendingPathComponent(name)
            var n = 2
            while fm.fileExists(atPath: dst) {
                let stem = (name as NSString).deletingPathExtension
                let ext = (name as NSString).pathExtension
                let renamed = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
                dst = (destDir as NSString).appendingPathComponent(renamed)
                n += 1
            }
            do {
                try fm.copyItem(atPath: src, toPath: dst)
                ok += 1
            } catch {
                failed += 1
            }
        }
        statusLine = failed == 0
            ? "Downloaded \(ok) item(s) to \(destDir)."
            : "Downloaded \(ok) item(s); \(failed) failed."
        phoneChecked.removeAll()
    }
}

private struct ShareHubContent: View {
    let controller: ShareHubController
    let mode: ShareHubController.Mode
    let targeted: Bool
    let edge: ShareHubEdge
    let pending: [(id: String, name: String, ageSec: Int)]
    let checked: Set<String>
    let staged: [(fileId: String, name: String, path: String, size: UInt64)]
    let stagedChecked: Set<String>
    let tab: ShareHubController.Tab
    let clipHistory: [(id: Int64, text: String)]
    let clipAppliedId: Int64?
    let catalog: [(path: String, name: String, size: UInt64)]
    let catalogChecked: Set<String>
    /// The panel size for this mode/edge. Pinning the root to it keeps the
    /// hosting view's ideal size equal to the panel size — otherwise the
    /// rotated pill capsule's 176pt layout width becomes the window's
    /// minimum width and the panel grows to a 176×176 square.
    let size: NSSize

    var body: some View {
        Group {
            switch mode {
            case .handle:
                pill
            case .expanded:
                expandedBody
            case .sending:
                sendingCard
            }
        }
        .frame(width: size.width, height: size.height)
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { _ in
                controller.dragBegan()
                controller.dragMoved()
            }
            .onEnded { _ in controller.dragEnded() }
    }

    /// On the left/right edges the collapsed pill stands vertical (rotated 90°,
    /// reading upward on the left edge and downward on the right); the expanded
    /// drop area always stays horizontal and grows inward from the docked pill.
    private var pillVertical: Bool { edge != .top }

    private var pill: some View {
        let capsule = HStack(spacing: 7) {
            Image(systemName: "square.and.arrow.up")
                .font(.system(size: 13, weight: .semibold))
            Text("Share Hub")
                .font(.system(size: 13, weight: .semibold))
            Image(systemName: "chevron.up")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
        }
        .foregroundStyle(.primary)
        .padding(.horizontal, 14)
        .frame(width: 176, height: 34)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.primary.opacity(0.12)))
        .contentShape(Capsule())
        .rotationEffect(pillVertical ? .degrees(edge == .left ? -90 : 90) : .degrees(0))
        return capsule
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .gesture(dragGesture)
            .onDrop(of: [UTType.fileURL], delegate: ShareHubDropDelegate(controller: controller))
            .help("Click to open the drop area — drag the pill along a screen edge to move it, drop files on it to send them to your phone")
    }

    @ViewBuilder
    private var expandedBody: some View {
        if tab == .clipboard {
            clipboardBody
        } else if pending.isEmpty && staged.isEmpty {
            dropArea
        } else {
            listDropArea
        }
    }

    /// Windows-style tabs under the header: Share Hub lists vs Clipboard history.
    private var tabsRow: some View {
        HStack(spacing: 18) {
            tabButton("Share Hub", .share)
            tabButton("Clipboard", .clipboard)
            Spacer()
        }
    }

    private func tabButton(_ title: String, _ value: ShareHubController.Tab) -> some View {
        Button { controller.switchTab(value) } label: {
            Text(title)
                .font(.system(size: 13, weight: tab == value ? .bold : .regular))
                .foregroundStyle(tab == value ? Color.primary : Color.secondary)
        }
        .buttonStyle(.plain)
    }

    /// Clipboard tab: texts copied on the phone (newest first); tap one to put it
    /// on this Mac's clipboard, ready to paste anywhere.
    private var clipboardBody: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "doc.on.clipboard")
                    .font(.system(size: 13, weight: .semibold))
                Text("Clipboard")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { controller.toggleExpanded() } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .bold))
                }
                .buttonStyle(.plain)
                .help("Close the drop area (or drag this header to move the pill)")
            }
            .gesture(dragGesture)
            tabsRow
            if clipHistory.isEmpty {
                Text("Copy text on your phone and it will appear here. Tap an entry to put it on this Mac's clipboard, ready to paste.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(clipHistory, id: \.id) { item in
                            Button { controller.applyClip(id: item.id) } label: {
                                HStack(alignment: .top, spacing: 8) {
                                    Text(item.text)
                                        .font(.system(size: 12))
                                        .lineLimit(3)
                                        .multilineTextAlignment(.leading)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    if clipAppliedId == item.id {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(.green)
                                    }
                                }
                                .padding(8)
                                .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help("Copy this text to this Mac's clipboard")
                        }
                    }
                }
                .frame(maxHeight: .infinity)
                Text("Tap an entry to copy it on this Mac, then paste anywhere (⌘V).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
    }

    /// Expanded state with phone-shared files waiting: checklist to download the
    /// checked ones to this Mac, × removes an entry from the list. The compact
    /// drop strip at the bottom keeps the Mac→phone direction one drag away.
    private var listDropArea: some View {
        VStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 13, weight: .semibold))
                Text("Share Hub")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { controller.toggleExpanded() } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .bold))
                }
                .buttonStyle(.plain)
                .help("Close the drop area (or drag this header to move the pill)")
            }
            .gesture(dragGesture)
            tabsRow
            if !staged.isEmpty {
                Text("Shared on your phone")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(staged, id: \.fileId) { item in
                            HStack(spacing: 8) {
                                Toggle("", isOn: Binding(
                                    get: { stagedChecked.contains(item.fileId) },
                                    set: { _ in controller.toggleStagedChecked(item.fileId) }))
                                .labelsHidden()
                                Text(item.name)
                                    .font(.system(size: 12))
                                    .lineLimit(1)
                                Spacer()
                                Text(TransferSelection.formatted(item.size))
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Button { controller.unstage(item.fileId) } label: {
                                    Image(systemName: "xmark.circle")
                                        .foregroundStyle(.secondary)
                                }
                                .buttonStyle(.plain)
                                .help("Remove from the phone's Share Hub list too")
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
                .frame(maxHeight: 144)
                HStack {
                    Text("\(stagedChecked.count) selected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Download") { controller.downloadStagedChecked() }
                        .controlSize(.small)
                        .disabled(stagedChecked.isEmpty)
                }
            }
            if !pending.isEmpty {
            Text("Shared from your phone — check items to download to this Mac")
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            ScrollView {
                VStack(spacing: 2) {
                    ForEach(pending, id: \.id) { item in
                        HStack(spacing: 8) {
                            Toggle("", isOn: Binding(
                                get: { checked.contains(item.id) },
                                set: { _ in controller.toggleChecked(item.id) }))
                            .labelsHidden()
                            Text(item.name)
                                .font(.system(size: 12))
                                .lineLimit(1)
                            Spacer()
                            Text(item.ageSec < 60 ? "\(item.ageSec)s" : "\(item.ageSec / 60)m")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                            Button { controller.dismissPending(item.id) } label: {
                                Image(systemName: "xmark.circle")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove from this list (does not delete the file on the phone)")
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
            .frame(maxHeight: 180)
            HStack {
                Text("\(checked.count) selected")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Download") { controller.downloadChecked() }
                    .controlSize(.small)
                    .disabled(checked.isEmpty)
            }
            }
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(targeted ? Color.accentColor : Color.secondary.opacity(0.5),
                                  style: StrokeStyle(lineWidth: targeted ? 2.5 : 1.5, dash: [7, 5]))
                HStack(spacing: 6) {
                    Image(systemName: "tray.and.arrow.down")
                        .foregroundStyle(targeted ? Color.accentColor : Color.secondary)
                    Text("Drop files to send to your phone")
                        .font(.system(size: 12, weight: .medium))
                }
            }
            .frame(height: 42)
            .background(targeted ? Color.accentColor.opacity(0.10) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .onDrop(of: [UTType.fileURL], delegate: ShareHubDropDelegate(controller: controller))
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
    }

    private var dropArea: some View {
        VStack(spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 13, weight: .semibold))
                Text("Share Hub")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Button { controller.toggleExpanded() } label: {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .bold))
                }
                .buttonStyle(.plain)
                .help("Close the drop area (or drag this header to move the pill)")
            }
            .gesture(dragGesture)
            tabsRow
            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(targeted ? Color.accentColor : Color.secondary.opacity(0.5),
                                  style: StrokeStyle(lineWidth: targeted ? 2.5 : 1.5, dash: [7, 5]))
                VStack(spacing: 6) {
                    Image(systemName: "tray.and.arrow.down")
                        .font(.system(size: 26, weight: .medium))
                        .foregroundStyle(targeted ? Color.accentColor : Color.secondary)
                    Text("Drop files to send to your phone")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(.primary)
                    Text("Same limits as the Send button (256 MB, 2,048 files per transfer)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(12)
            }
            .frame(maxHeight: .infinity)
            .background(targeted ? Color.accentColor.opacity(0.10) : Color.clear,
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .onDrop(of: [UTType.fileURL], delegate: ShareHubDropDelegate(controller: controller))
        }
        .padding(12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
    }

    private var sendingCard: some View {
        VStack(spacing: 8) {
            ProgressView().controlSize(.regular)
            Text("Sending to phone…")
                .font(.system(size: 13, weight: .medium))
            Text("The phone confirms receipt; watch for the banner.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Color.primary.opacity(0.12)))
    }
}

/// Loads dropped file URLs off item providers and forwards them to the controller.
@MainActor
private final class ShareHubDropDelegate: NSObject, DropDelegate {
    weak var controller: ShareHubController?

    init(controller: ShareHubController) {
        self.controller = controller
    }

    func validateDrop(info: DropInfo) -> DropProposal? {
        (info.hasItemsConforming(to: [UTType.fileURL]) || info.hasItemsConforming(to: [UTType.plainText]))
            ? DropProposal(operation: .copy) : nil
    }

    func dropEntered(info: DropInfo) -> Bool {
        controller?.setDropTargeted(true)
        // Dragging over the collapsed pill should open the area to drop onto.
        if controller?.mode == .handle { controller?.toggleExpanded() }
        return true
    }

    func dropExited(info: DropInfo) {
        controller?.setDropTargeted(false)
    }

    func performDrop(info: DropInfo) -> Bool {
        let providers = info.itemProviders(for: [UTType.fileURL])
        if providers.isEmpty {
            // Plain-text drags go straight to the phone's clipboard.
            let textProviders = info.itemProviders(for: [UTType.plainText])
            guard !textProviders.isEmpty else { return false }
            var pieces: [String] = []
            let lock = NSLock()
            let group = DispatchGroup()
            for provider in textProviders {
                group.enter()
                _ = provider.loadObject(ofClass: NSString.self) { object, _ in
                    if let text = object as? String {
                        lock.lock()
                        pieces.append(text)
                        lock.unlock()
                    }
                    group.leave()
                }
            }
            group.notify(queue: .main) { [weak self] in
                let joined = pieces.joined(separator: "\n")
                if !joined.isEmpty { self?.controller?.handleDropText(joined) }
            }
            return true
        }
        var urls: [URL] = []
        let lock = NSLock()
        let group = DispatchGroup()
        for provider in providers {
            group.enter()
            _ = provider.loadObject(ofClass: NSURL.self) { object, _ in
                if let url = object as? URL {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            self?.controller?.handleDrop(urls: urls)
        }
        return true
    }
}

/// Liquid Glass background for the call banners: native Liquid Glass on macOS 26+, vibrant
/// material on older releases, with a clear (invisible) edge instead of an opaque outline. The
/// shadow comes from the panel's own `hasShadow` (a system shadow); drawing a SwiftUI `.shadow`
/// on top of it makes the window-shadow mask include the semi-transparent shadow pixels, which
/// shows up as a hard black outline around the rounded card.
private struct CallCardBackground: View {
    private let shape = RoundedRectangle(cornerRadius: 26, style: .continuous)

    var body: some View {
        Group {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                Color.clear
                    .glassEffect(.regular, in: shape)
            } else {
                shape.fill(.ultraThinMaterial)
            }
            #else
            shape.fill(.ultraThinMaterial)
            #endif
        }
        .overlay(shape.strokeBorder(Color.clear, lineWidth: 1))
    }
}

/// Local call-audio knobs for the menu-bar call popover: the HFP call mic lives on the Mac, so
/// "Mute" is the default input device's mute; "Speaker" boosts the default output volume while
/// active (loudspeaker-equivalent for a desktop).
enum CallAudio {
    /// The default device id for the in/out scope, or nil.
    private static func defaultDevice(_ output: Bool) -> AudioDeviceID? {
        var device: AudioDeviceID = 0
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: output ? kAudioHardwarePropertyDefaultOutputDevice
                              : kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: 0)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                         &addr, 0, nil, &size, &device) == noErr,
              device != 0 else { return nil }
        return device
    }

    /// Reads the device mute with the scopes/elements real devices actually expose.
    private static func muteState(_ output: Bool) -> Bool? {
        guard let device = defaultDevice(output) else { return nil }
        for element in [UInt32(0), UInt32(1), UInt32(2)] {
            var muted: UInt32 = 0
            var size = UInt32(MemoryLayout<UInt32>.size)
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: output ? kAudioDevicePropertyScopeOutput : kAudioDevicePropertyScopeInput,
                mElement: element)
            if AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &muted) == noErr {
                return muted != 0
            }
        }
        return nil
    }

    static func inputMuted() -> Bool { muteState(false) ?? false }
    static func setInputMute(_ muted: Bool) -> Bool {
        guard let device = defaultDevice(false) else { return false }
        let value: UInt32 = muted ? 1 : 0
        for element in [UInt32(0), UInt32(1), UInt32(2)] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyMute,
                mScope: kAudioDevicePropertyScopeInput, mElement: element)
            var v = value
            if AudioObjectSetPropertyData(device, &addr, 0, nil,
                UInt32(MemoryLayout<UInt32>.size), &v) == noErr {
                return true
            }
        }
        return false
    }

    static func outputVolume() -> Float32? {
        guard let device = defaultDevice(true) else { return nil }
        for element in [UInt32(0), UInt32(1), UInt32(2)] {
            var volume: Float32 = 0
            var size = UInt32(MemoryLayout<Float32>.size)
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput, mElement: element)
            if AudioObjectGetPropertyData(device, &addr, 0, nil, &size, &volume) == noErr {
                return volume
            }
        }
        return nil
    }

    static func setOutputVolume(_ value: Float32) -> Bool {
        guard let device = defaultDevice(true) else { return false }
        var accepted = false
        for element in [UInt32(0), UInt32(1), UInt32(2)] {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyVolumeScalar,
                mScope: kAudioDevicePropertyScopeOutput, mElement: element)
            var v = value
            if AudioObjectSetPropertyData(device, &addr, 0, nil,
                UInt32(MemoryLayout<Float32>.size), &v) == noErr {
                accepted = true
            }
        }
        return accepted
    }
}

/// The in-call device pill: while a call is ringing or ongoing a phone glyph with a live timer
/// sits in the menu bar (iOS's green in-call pill). Clicking it opens the call popover with
/// caller ID, the timer and Mute / Speaker / End (or Decline/Accept while ringing).
@MainActor
final class CallMenuBarController: NSObject {
    static let shared = CallMenuBarController()
    private var item: NSStatusItem?
    private var popover: NSPopover?
    private var timer: Timer?

    enum CallMode { case ringing, ongoing }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { @MainActor in self?.refresh() }
        }
    }

    private var currentMode: CallMode? {
        let daemon = DaemonClient.shared
        guard daemon.status?.connected == true else { return nil }
        if daemon.ringingCall != nil { return .ringing }
        if daemon.ongoingCall != nil { return .ongoing }
        return nil
    }

    func refresh() {
        guard let mode = currentMode else {
            // Call over: close the popover and remove the pill.
            if popover?.isShown == true { popover?.performClose(nil) }
            popover = nil
            if let item { NSStatusBar.system.removeStatusItem(item) }
            item = nil
            return
        }
        if item == nil {
            let i = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            i.button?.title = ""
            i.button?.image = nil
            i.button?.target = self
            i.button?.action = #selector(togglePopover(_:))
            item = i
            updateSizingAndTint(mode)
        }
        updateSizingAndTint(mode)
        updateTitle(mode)
    }

    private func updateSizingAndTint(_ mode: CallMode) {
        guard let button = item?.button else { return }
        let symbol = mode == .ringing ? "phone.badge.waveform.fill" : "phone.fill"
        let tint = mode == .ringing ? NSColor.systemRed : NSColor.systemGreen
        let config = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
            .withSymbolConfiguration(config)
        button.image = image
        button.contentTintColor = tint
        button.imagePosition = .imageLeading
    }

    private func updateTitle(_ mode: CallMode) {
        guard let button = item?.button else { return }
        let daemon = DaemonClient.shared
        switch mode {
        case .ringing:
            button.title = "Incoming"
        case .ongoing:
            let since = daemon.ongoingCallSince ?? Date()
            let elapsed = max(0, Int(Date().timeIntervalSince(since)))
            button.title = "\(elapsed / 60):\(String(format: "%02d", elapsed % 60))"
        }
    }

    @objc private func togglePopover(_ sender: Any?) {
        guard let button = item?.button else { return }
        if let popover, popover.isShown {
            popover.performClose(nil)
            return
        }
        guard currentMode != nil else { return }
        let p = NSPopover()
        p.behavior = .transient
        p.contentViewController = NSHostingController(rootView:
            CallMenuContent().environmentObject(DaemonClient.shared))
        popover = p
        p.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }
}

/// Call popover content inside the menu-bar pill: caller ID (name + the dialer's detail line),
/// the running timer and Mute / Speaker / End — or Accept / Decline while it still rings.
private struct CallMenuContent: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }
    /// Local toggles reflect the Mac's audio devices when the call rides Bluetooth.
    fileprivate var _mute: State<Bool> = State(initialValue: CallAudio.inputMuted())
    private var mute: Bool {
        get { _mute.wrappedValue }
        nonmutating set { _mute.wrappedValue = newValue }
    }
    fileprivate var _loud: State<Bool> = State(initialValue: false)
    private var loud: Bool {
        get { _loud.wrappedValue }
        nonmutating set { _loud.wrappedValue = newValue }
    }
    /// The output volume to put back when "Speaker" is switched off.
    fileprivate var _restoreVolume: State<Float32?> = State(initialValue: nil)
    private var restoreVolume: Float32? {
        get { _restoreVolume.wrappedValue }
        nonmutating set { _restoreVolume.wrappedValue = newValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let ringing = daemon.ringingCall {
                header(ringing)
                if let accept = CallUX.first(ringing, "accept") {
                    HStack(spacing: 8) {
                        wideChip("Decline", color: .red) {
                            if let decline = CallUX.first(ringing, "decline") {
                                daemon.runAction(key: ringing.key, service: ringing.service,
                                                 actionID: decline.id, mark: false)
                            }
                        }
                        wideChip("Accept", color: .green) {
                            daemon.runAction(key: ringing.key, service: ringing.service,
                                             actionID: accept.id, mark: false)
                        }
                    }
                } else if let any = (ringing.actions ?? []).first(where: { !$0.reply }) {
                    wideChip(any.name, color: .green) {
                        daemon.runAction(key: ringing.key, service: ringing.service,
                                         actionID: any.id, mark: false)
                    }
                }
            } else if let call = daemon.ongoingCall {
                header(call)
                timerLine(call)
                HStack(spacing: 8) {
                    wideChip(mute ? "Muted" : "Mute",
                             color: mute ? Color.secondary : Color.green,
                             icon: mute ? "mic.slash.fill" : "mic.fill") {
                        _ = CallAudio.setInputMute(!mute)
                        mute = CallAudio.inputMuted()
                    }
                    wideChip(loud ? "Speaker ✓" : "Speaker", color: loud ? .secondary : .green,
                             icon: "hifispeaker.2.fill") {
                        if !loud {
                            restoreVolume = CallAudio.outputVolume()
                            _ = CallAudio.setOutputVolume(1.0)
                        } else if let v = restoreVolume {
                            _ = CallAudio.setOutputVolume(v)
                        }
                        loud.toggle()
                    }
                    if let end = CallUX.first(call, "hang") {
                        wideChip("End", color: .red, icon: "phone.down.fill") {
                            daemon.runAction(key: call.key, service: call.service,
                                             actionID: end.id, mark: false)
                        }
                    }
                }
                Text("Mute silences the Mac's mic; Speaker pushes the Mac's volume to max while on.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(width: 300)
    }

    private func header(_ call: PhoneNotification) -> some View {
        HStack(spacing: 10) {
            CallAvatar(note: call, size: 42)
            VStack(alignment: .leading, spacing: 1) {
                Text(call.title)
                    .font(.system(.body, design: .default, weight: .semibold))
                    .lineLimit(1)
                if !call.body.isEmpty {
                    Text(call.body)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Text(call.app)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
        }
    }

    private func timerLine(_ call: PhoneNotification) -> some View {
        let since = daemon.ongoingCallSince ?? Date()
        return TimelineView(.periodic(from: since, by: 1)) { _ in
            let elapsed = max(0, Int(Date().timeIntervalSince(since)))
            Text("Ongoing call · \(elapsed / 60):\(String(format: "%02d", elapsed % 60))")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func wideChip(_ label: String, color: Color, icon: String? = nil,
                          action: @escaping () -> Void) -> some View {
        Button {
            action()
        } label: {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon).font(.caption)
                }
                Text(label).font(.caption)
            }
            .foregroundStyle(color == .secondary ? Color.primary : .white)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity)
            .background(Capsule().fill(color))
        }
        .buttonStyle(.plain)
    }
}

/// Phone apps that also exist as Mac apps: clicking such a notification opens the local app
/// instead of streaming the phone's copy (WhatsApp being the one that matters most).
enum MacAppCounterpart {
    /// Phone package → macOS bundle identifier, for the pairs where guessing the bundle id
    /// from the name is unreliable (Telegram, Slack, Teams all have past/present variants).
    private static let pkgToMacBundleID: [String: String] = [
        "com.whatsapp": "net.whatsapp.WhatsApp",
        "org.telegram.messenger": "ru.keepcoder.Telegram",
        "org.telegram.messenger.web": "ru.keepcoder.Telegram",
        "com.discord": "com.hnc.Discord",
        "com.spotify.music": "com.spotify.client",
        "com.slack": "com.tinyspeck.slackmacgap",
        "com.microsoft.teams": "com.microsoft.teams2",
        "com.microsoft.office.outlook": "com.microsoft.Outlook",
        "us.zoom.videomeetings": "us.zoom.xos",
        "com.instagram.android": "com.burbn.instagram.mac",
    ]

    /// The installed Mac app that corresponds to this phone app, or nil when there is none.
    /// Known bundle ids are tried by package name; otherwise the app label from the phone
    /// ("WhatsApp") is matched against an installed `/Applications/<name>.app`.
    static func macAppURL(app: String?, pkg: String?) -> URL? {
        if let bid = pkg.flatMap({ pkgToMacBundleID[$0] }),
           let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
            return url
        }
        guard let name = app?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else {
            return nil
        }
        for dir in ["/Applications", ("~/Applications" as NSString).expandingTildeInPath] {
            let url = URL(fileURLWithPath: dir).appendingPathComponent("\(name).app")
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue {
                return url
            }
        }
        return nil
    }

    /// True when clicking this notification would open a local Mac app.
    static func hasCounterpart(app: String?, pkg: String?) -> Bool {
        macAppURL(app: app, pkg: pkg) != nil
    }

    /// True when the Mac counterpart is not merely installed but actually running — e.g. the
    /// user has WhatsApp desktop open. That is the signal to stop mirroring that app's phone
    /// notifications (quit the Mac app and the mirroring resumes).
    static func counterpartRunning(app: String?, pkg: String?) -> Bool {
        guard let url = macAppURL(app: app, pkg: pkg),
              let bundleID = Bundle(url: url)?.bundleIdentifier else { return false }
        return NSWorkspace.shared.runningApplications.contains {
            $0.bundleURL == url || $0.bundleIdentifier == bundleID
        }
    }
}

/// One file received from the phone (phone→Mac file share or clipboard clip). Mirrors the
/// daemon's status `recentFiles` entry (`ReceivedFile` in src/status.rs).
struct ReceivedFile: Codable, Hashable, Identifiable {
    var name: String
    var path: String
    var size: UInt64
    var kind: String
    var receivedAt: UInt64
    var id: String { path + ":" + String(receivedAt) }
}

struct PhoneStatus: Codable, DefaultConstructible {
    var connected = false
    var paired = false
    var name: String?
    var model: String?
    var battery: Int?
    var charging = false
    var wifi = false
    var wifiSignal: Int?
    var cellSignal: Int?
    var bluetooth = false
    var unread: Int?
    var wallpaper: String?
    var pairingQr: String?
    var pairingPayload: String?
    var pcAddress: String?
    var phoneAddress: String?
    var notifications: [PhoneNotification] = []
    var receiveDir: String?
    var recentFiles: [ReceivedFile] = []
    /// Do Not Disturb: the phone is asked to stop pushing notifications to this Mac.
    var dnd = false

    init() {}
}

protocol DefaultConstructible { init() }

@MainActor
final class DaemonClient: ObservableObject {
    static let shared = DaemonClient()
    @Published var status: PhoneStatus?
    @Published var online = false
    @Published var busy = false
    @Published var lastMessage: String?
    /// Notifications received over the bridge. They are merged with `status.notifications`, so the
    /// tab still works if the daemon's snapshot lags or filters an entry.
    @Published var bridgeNotifications: [PhoneNotification] = []
    /// Keys the user acted on (opened, answered or used an action button) or that arrived with a
    /// remove event (dismissed on the phone). They stay listed under the "Earlier" section.
    @Published var handledKeys: Set<String> = []
    /// Keys hidden on purpose via the per-row clear button, whatever list they came from.
    private var hiddenKeys: Set<String> = []
    /// Apps whose notifications the user turned off (daemon `notif_mute` list):
    /// no banners (the daemon drops those) and hidden from every list here.
    @Published var mutedApps: Set<String> = []
    /// The phone's ongoing call: a call notification that no longer carries an Answer action
    /// (Android re-shapes the same key after pick-up). Drives the ongoing-call indicators.
    @Published var ongoingCall: PhoneNotification?
    /// The most recent ringing call notification (carries an Answer action): cleared when the
    /// same key turns ongoing, when it is handled, or removed on the phone.
    @Published var ringingCall: PhoneNotification?
    /// When the ongoing call was detected (the pick-up reshape): drives the call bar's timer.
    @Published var ongoingCallSince: Date?
    /// Bridge retention: enough for several days of typical notifications.
    private static let bridgeCapacity = 200

    private var started = false

    /// All known notifications, newest first, de-duplicated by key, with the hidden ones filtered.
    var allRecentNotifications: [PhoneNotification] {
        var seen = Set<String>()
        var out: [PhoneNotification] = []
        for note in bridgeNotifications + (status?.notifications ?? [])
        where seen.insert(note.key).inserted && !hiddenKeys.contains(note.key) {
            out.append(note)
        }
        return Array(out.prefix(300))
    }

    /// The list every surface shows: muted apps are hidden (their banners are
    /// already dropped by the daemon; this hides the list entries too).
    var recentNotifications: [PhoneNotification] {
        allRecentNotifications.filter { $0.pkg.isEmpty || !mutedApps.contains($0.pkg) }
    }

    /// Loads the daemon's per-app mute list (`notif_mute` without a pkg lists it).
    func refreshMutedApps() async {
        let reply = await request("{\"cmd\":\"notif_mute\"}")
        if let list = reply["muted"] as? [String] {
            mutedApps = Set(list)
        }
    }

    /// Mutes or unmutes one app on the daemon, optimistically in the UI.
    func setAppMuted(_ pkg: String, _ mute: Bool) async {
        guard !pkg.isEmpty else { return }
        let before = mutedApps
        if mute { mutedApps.insert(pkg) } else { mutedApps.remove(pkg) }
        let obj: [String: Any] = ["cmd": "notif_mute", "pkg": pkg, "mute": mute]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else {
            mutedApps = before
            return
        }
        let reply = await request(line)
        if let list = reply["muted"] as? [String] {
            mutedApps = Set(list)
        } else if reply["ok"] as? Bool == false {
            mutedApps = before
            lastMessage = reply["message"] as? String ?? "Couldn't update notification sync for \(pkg)."
        }
    }

    func note(_ note: PhoneNotification) {
        // A repeated key is an update of the same notification: replace it in place, and when the
        // content actually changed, consider it fresh again.
        let existing = bridgeNotifications.first { $0.key == note.key }
        if let existing, existing != note {
            handledKeys.remove(note.key)
        }
        if existing == nil {
            bridgeNotifications.insert(note, at: 0)
        } else {
            bridgeNotifications.removeAll { $0.key == note.key }
            bridgeNotifications.insert(note, at: 0)
        }
        if bridgeNotifications.count > Self.bridgeCapacity {
            bridgeNotifications.removeLast(bridgeNotifications.count - Self.bridgeCapacity)
        }
        updateOngoingCall(note)
    }

    /// Tracks the call state off Android's own notification reshapes: while the key carries an
    /// Answer action it is ringing, and once Answer disappears (Hang-up only) it counts as
    /// ongoing — however the call was picked up (on the phone or from the Mac).
    private func updateOngoingCall(_ note: PhoneNotification) {
        guard note.isCall == true else { return }
        if CallUX.isRinging(note) {
            ringingCall = note
            if ongoingCall?.key == note.key {
                ongoingCall = nil // ended, and the same key started ringing again
            }
        } else {
            if ongoingCall?.key != note.key {
                ongoingCallSince = Date() // fresh pick-up: timer restarts
            }
            ongoingCall = note
            if ringingCall?.key == note.key {
                ringingCall = nil // the pick-up came through
            }
        }
    }

    /// The phone disconnected (or the daemon went away): drop the live call state so the floating
    /// call banner, menu-bar call pill, Phone page card and menu panel don't keep showing an
    /// in-progress call that can no longer be controlled or updated.
    func clearCalls() {
        if ringingCall != nil || ongoingCall != nil || ongoingCallSince != nil {
            ringingCall = nil
            ongoingCall = nil
            ongoingCallSince = nil
        }
    }

    /// The notification no longer exists on the phone (dismissed there): keep it listed,
    /// but move it into the "Earlier" (already handled) section.
    func markHandled(key: String) {
        handledKeys.insert(key)
        NotificationBannerController.shared.remove(key: key)
        if key == ongoingCall?.key {
            ongoingCall = nil // call over: its notification was removed on the phone
            ongoingCallSince = nil
        }
        if key == ringingCall?.key {
            ringingCall = nil
        }
    }

    /// Tell the daemon to forget cleared notifications too, so the persisted list
    /// does not bring them back after a restart.
    private func tellDaemonCleared(keys: [String]) {
        guard !keys.isEmpty else { return }
        Task {
            guard let data = try? JSONSerialization.data(withJSONObject: ["cmd": "notif_clear", "keys": keys]),
                  let line = String(data: data, encoding: .utf8) else { return }
            _ = await request(line)
        }
    }

    /// Per-row clear: forget the entry everywhere it is listed from.
    func removeNote(key: String) {
        bridgeNotifications.removeAll { $0.key == key }
        hiddenKeys.insert(key)
        NotificationBannerController.shared.remove(key: key)
        if key == ongoingCall?.key {
            ongoingCall = nil
            ongoingCallSince = nil
        }
        if key == ringingCall?.key {
            ringingCall = nil
        }
        UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [key])
        tellDaemonCleared(keys: [key])
    }

    /// Drop everything in the "Earlier" section.
    func removeAllHandled() {
        let cleared = Array(handledKeys)
        for key in handledKeys {
            hiddenKeys.insert(key)
            NotificationBannerController.shared.remove(key: key)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [key])
        }
        bridgeNotifications.removeAll { handledKeys.contains($0.key) }
        handledKeys.removeAll()
        tellDaemonCleared(keys: cleared)
    }

    func start() {
        guard !started else { return }
        started = true
        DispatchQueue.global(qos: .utility).async { [weak self] in
            self?.subscribeLoop()
        }
    }

    /// `subscribe` is a long-lived connection: the daemon prints the current status and then one
    /// JSON object per change. It also tells us when the daemon is not running.
    nonisolated private func subscribeLoop() {
        while true {
            // A subscription is intentionally long-lived and mostly idle, so it must not inherit
            // the one-shot request timeout.
            if let fd = UnixSocket.connect(path: Paths.controlSocket, timeout: 0) {
                UnixSocket.writeLine("subscribe", to: fd)
                while let line = UnixSocket.readLine(from: fd) {
                    if let data = line.data(using: .utf8),
                       let status = try? JSONDecoder().decode(PhoneStatus.self, from: data) {
                        Task { @MainActor in
                            self.status = status
                            let wasOnline = self.online
                            self.online = true
                            if !wasOnline {
                                Task { await self.refreshMutedApps() }
                            }
                            if !status.connected {
                                self.clearCalls()
                            }
                            // The daemon only reports the phone's name while it is connected; keep
                            // the last one so the menu-bar card can still name a paired phone that
                            // is offline instead of calling it "No phone paired".
                            if let name = status.name, !name.isEmpty {
                                UserDefaults.standard.set(name, forKey: "lastDeviceName")
                            }
                        }
                    }
                }
                close(fd)
            }
            Task { @MainActor in
                self.online = false
                self.clearCalls()
            }
            Thread.sleep(forTimeInterval: 2)
        }
    }

    /// One-shot command, returns the daemon's JSON reply.
    nonisolated func request(_ command: String) async -> [String: Any] {
        await withCheckedContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                guard let fd = UnixSocket.connect(path: Paths.controlSocket) else {
                    cont.resume(returning: ["ok": false, "message": "smartconnectd is not running"])
                    return
                }
                defer { close(fd) }
                UnixSocket.writeLine(command, to: fd)
                guard let line = UnixSocket.readLine(from: fd),
                      let data = line.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    cont.resume(returning: ["ok": false, "message": "no reply from smartconnectd"])
                    return
                }
                cont.resume(returning: obj)
            }
        }
    }

    /// Start the daemon when it is not running (the clickable "Daemon offline" controls).
    /// The subscribe loop notices the new daemon connection within a couple of seconds and
    /// flips `online` back to true on its own.
    func startDaemon() {
        guard !online else { return }
        lastMessage = "Starting daemon…"
        AppDelegate.shared?.startDaemonFromUI()
    }

    func connect() {
        Task {
            busy = true
            let r = await request("connect")
            lastMessage = r["message"] as? String
            busy = false
        }
    }

    func disconnect() {
        Task {
            busy = true
            let r = await request("disconnect")
            lastMessage = r["message"] as? String
            busy = false
        }
    }

    func pair() {
        Task {
            let r = await request("pair")
            lastMessage = r["message"] as? String
        }
    }

    /// Changes the folder phone→Mac files are saved into. The daemon creates it if needed,
    /// persists the choice under its state folder and broadcasts the updated status.
    func setReceiveDir(_ path: String) async -> [String: Any] {
        let obj: [String: Any] = ["cmd": "set_receive_dir", "path": path]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else {
            return ["ok": false, "message": "could not encode the request"]
        }
        let reply = await request(line)
        if reply["ok"] as? Bool == true, let dir = reply["receiveDir"] as? String, var st = status {
            st.receiveDir = dir
            status = st
        }
        return reply
    }

    /// Offers local files/folders to the connected phone over fex (service 2).
    func sendFiles(paths: [String]) async -> [String: Any] {
        let obj: [String: Any] = ["cmd": "send_files", "paths": paths]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else {
            return ["ok": false, "message": "could not encode the request"]
        }
        return await request(line)
    }

    /// Phone-as-display (svc 202): start/stop/query the display sender helper.
    func displayStart(mode: String) async -> [String: Any] {
        let obj: [String: Any] = ["cmd": "display_start", "mode": mode]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else {
            return ["ok": false, "message": "could not encode the request"]
        }
        return await request(line)
    }

    func displayStop() async -> [String: Any] {
        await request("{\"cmd\":\"display_stop\"}")
    }

    func displayStatus() async -> [String: Any] {
        await request("{\"cmd\":\"display_status\"}")
    }

    /// Toggle the phone-as-display session in `requested` ("mirror"/"extend"; nil =
    /// the saved mode). Running in the requested mode stops it; running in the other
    /// mode restarts it in the requested one. Returns the resulting running state.
    @discardableResult
    func toggleDisplay(mode requested: String? = nil) async -> Bool {
        let status = await displayStatus()
        if status["running"] as? Bool == true {
            let current = status["mode"] as? String
            if requested == nil || current == nil || current == requested {
                _ = await displayStop()
                return false
            }
            _ = await displayStop()
        }
        let mode = requested ?? UserDefaults.standard.string(forKey: "phoneDisplayMode") ?? "mirror"
        let reply = await displayStart(mode: mode)
        if reply["ok"] as? Bool == true {
            lastMessage = "Showing this Mac's screen on the phone (\(mode))…"
        } else {
            lastMessage = reply["message"] as? String ?? "Couldn't start the phone display."
        }
        return reply["running"] as? Bool == true
    }

    /// Start exporting a Mac folder to the phone (smartconnect-files serve supervised
    /// by the daemon; see files_serve.rs in the daemon).
    func serveStart(dir: String, readOnly: Bool) async -> [String: Any] {
        let obj: [String: Any] = ["cmd": "serve_start", "dir": dir, "readOnly": readOnly]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else {
            return ["ok": false, "message": "could not encode the request"]
        }
        return await request(line)
    }

    func serveStop() async -> [String: Any] {
        await request("{\"cmd\":\"serve_stop\"}")
    }

    func serveStatus() async -> [String: Any] {
        await request("{\"cmd\":\"serve_status\"}")
    }

    func clipboardHistory() async -> [String: Any] {
        await request("{\"cmd\":\"clipboard_history\"}")
    }

    func clipboardApply(id: Int64) async -> [String: Any] {
        let obj: [String: Any] = ["cmd": "clipboard_apply", "id": id]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else {
            return ["ok": false, "message": "could not encode the request"]
        }
        return await request(line)
    }

    func clipboardSend(text: String) async -> [String: Any] {
        let obj: [String: Any] = ["cmd": "clipboard_send", "text": text]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else {
            return ["ok": false, "message": "could not encode the request"]
        }
        return await request(line)
    }

    /// Share Hub pending list (files the phone offered that await the user's
    /// download choice in the Mac Share Hub panel).
    func sharehubList() async -> [String: Any] {
        await request("{\"cmd\":\"sharehub_list\"}")
    }

    func sharehubDownload(ids: [String]) async -> [String: Any] {
        let obj: [String: Any] = ["cmd": "sharehub_download", "ids": ids]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else {
            return ["ok": false, "message": "could not encode the request"]
        }
        return await request(line)
    }

    /// Smart-share catalog (recent + documents on the phone) for the Share Hub list.
    func sharehubCatalog(refresh: Bool) async -> [String: Any] {
        let obj: [String: Any] = ["cmd": "sharehub_catalog", "refresh": refresh]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else {
            return ["ok": false, "message": "could not encode the request"]
        }
        return await request(line)
    }

    /// Remove entries from the phone's Share Hub staging list (daemon also tells the phone).
    func sharehubUnstage(ids: [String]) async -> [String: Any] {
        let obj: [String: Any] = ["cmd": "sharehub_unstage", "ids": ids]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else {
            return ["ok": false, "message": "could not encode the request"]
        }
        return await request(line)
    }

    func sharehubDismiss(ids: [String]) async -> [String: Any] {
        let obj: [String: Any] = ["cmd": "sharehub_dismiss", "ids": ids]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else {
            return ["ok": false, "message": "could not encode the request"]
        }
        return await request(line)
    }

    /// Re-apply the Settings share toggle after launch (the daemon may need a few
    /// seconds to accept the control connection).
    func ensureServeFromSettings() {
        guard UserDefaults.standard.bool(forKey: "shareServeEnabled") else { return }
        let dir = UserDefaults.standard.string(forKey: "shareServeDir")
            ?? ("~/Downloads/SmartConnectShare" as NSString).expandingTildeInPath
        let readOnly = !(UserDefaults.standard.object(forKey: "shareServeAllowDelete") as? Bool ?? true)
        Task {
            for _ in 0..<15 {
                let reply = await DaemonClient.shared.serveStart(dir: dir, readOnly: readOnly)
                if reply["ok"] as? Bool == true { break }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }

    /// Turns Do Not Disturb on or off. The daemon persists it, publishes it in the status and
    /// sends service 25 `cmd 6` to the phone (so the phone stops pushing notifications here).
    func setDnd(_ on: Bool) async -> [String: Any] {
        let obj: [String: Any] = ["cmd": "dnd", "on": on]
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else {
            return ["ok": false, "message": "could not encode the request"]
        }
        let reply = await request(line)
        if reply["ok"] as? Bool == true, let dnd = reply["dnd"] as? Bool {
            if var st = status {
                st.dnd = dnd
                status = st
            }
            if dnd {
                NotificationBannerController.shared.dismissPhoneNotifications()
            }
        }
        return reply
    }

    func reply(key: String, text: String) {
        Task {
            let obj: [String: Any] = ["cmd": "reply", "key": key, "text": text]
            if let data = try? JSONSerialization.data(withJSONObject: obj),
               let line = String(data: data, encoding: .utf8) {
                _ = await request(line)
            }
            markHandled(key: key)
        }
    }

    /// Opens a notification on the phone — unless the same app also lives on this Mac
    /// (WhatsApp and friends), in which case the local app is launched and the phone stays
    /// untouched.
    func openOnPhone(key: String, service: Int, app: String? = nil, pkg: String? = nil) {
        markHandled(key: key)
        // Synthetic SMS notifications open their conversation in Messages.
        if key.hasPrefix("sms|"),
           let thread = key.split(separator: "|").last.map(String.init), !thread.isEmpty {
            WindowActionBridge.shared.openMessages(thread: thread)
            return
        }
        if let url = MacAppCounterpart.macAppURL(app: app, pkg: pkg) {
            NSLog("SmartConnect: notifications: opening Mac app \(url.lastPathComponent) for \(pkg ?? app ?? key)")
            NSWorkspace.shared.open(url)
            return
        }
        send(service: service, data: ["cmd": 0, "event": 2, "key": key, "version": "1.0"])
    }

    func runAction(key: String, service: Int, actionID: Int, mark: Bool = true) {
        if mark {
            markHandled(key: key)
        }
        send(service: service, data: ["cmd": 0, "event": 1, "key": key, "version": "1.0", "data": ["action_id": actionID]])
    }

    private func send(service: Int, data: [String: Any]) {
        Task {
            let obj: [String: Any] = ["cmd": "send", "service": service, "data": data]
            if let d = try? JSONSerialization.data(withJSONObject: obj),
               let line = String(data: d, encoding: .utf8) {
                _ = await request(line)
            }
        }
    }
}

// MARK: - Notification bridge

struct NotificationAction: Codable, Hashable {
    var id: Int
    var name: String
    var reply: Bool
}

struct NotificationFrame: Codable {
    var type: String
    var key: String?
    var service: Int?
    var app: String?
    var pkg: String?
    var title: String?
    var body: String?
    var replyable: Bool?
    var icon: String?
    var picture: String?
    var actions: [NotificationAction]?
    var isCall: Bool?
    var isSMS: Bool?
}

/// One phone notification shown in a custom floating banner. Unlike UNUserNotificationCenter,
/// which always draws SmartConnect's own app icon, this carries the source phone app's cached
/// launcher icon (`iconPath`) so each banner shows the app that actually posted it.
struct NotificationBannerItem: Equatable {
    let key: String
    let service: Int
    let app: String
    let pkg: String
    let title: String
    let body: String
    let iconPath: String?
    let replyable: Bool
    let actions: [NotificationAction]
    let otp: String?
    let isCall: Bool
    var codeCopied: Bool = false
    /// Files saved by a phone→Mac transfer: the banner offers "Show in Finder" and clicking it
    /// reveals them. Empty for ordinary phone notifications.
    var receivedPaths: [String] = []
}

/// The real Android source app icon (Gmail, Phone, Messages, WhatsApp, ...), clipped to the
/// rounded-square shape macOS uses for notification icons. Falls back to a coloured symbol tile
/// when the daemon has not cached a launcher icon yet — never SmartConnect's own app icon.
struct NotificationSourceIcon: View {
    let iconPath: String?
    let pkg: String
    let app: String
    var size: CGFloat = 38

    var body: some View {
        Group {
            if let path = iconPath, !path.isEmpty,
               let image = NSImage(contentsOfFile: path), image.size.width > 0, image.size.height > 0 {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fill)
                    .frame(width: size, height: size)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.23, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
            } else {
                let style = fallbackStyle
                ZStack {
                    RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
                        .fill(LinearGradient(colors: [style.top, style.bottom],
                                             startPoint: .top, endPoint: .bottom))
                    Image(systemName: style.symbol)
                        .font(.system(size: size * 0.46, weight: .semibold))
                        .foregroundStyle(.white)
                }
                .frame(width: size, height: size)
                .overlay(RoundedRectangle(cornerRadius: size * 0.23, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
            }
        }
        .accessibilityHidden(true)
    }

    private var fallbackStyle: (symbol: String, top: Color, bottom: Color) {
        let p = pkg.lowercased()
        let a = app.lowercased()
        if p.contains("dialer") || p.contains("telecom") || p.contains("incallui") || a == "phone" {
            return ("phone.fill", Color(red: 0.20, green: 0.78, blue: 0.35),
                    Color(red: 0.14, green: 0.54, blue: 0.24))
        }
        if p.contains("gm") || p.contains("mail") || p.contains("outlook") || a.contains("mail") {
            return ("envelope.fill", Color(red: 0.23, green: 0.62, blue: 1.0),
                    Color(red: 0.0, green: 0.40, blue: 0.80))
        }
        if p.contains("mms") || p.contains("messaging") || p.contains("sms")
            || p.contains("whatsapp") || a.contains("message") || a.contains("whatsapp") {
            return ("message.fill", Color(red: 0.20, green: 0.78, blue: 0.35),
                    Color(red: 0.12, green: 0.56, blue: 0.24))
        }
        if p == "files" || a == "files" {
            return ("folder.fill", Color(red: 0.36, green: 0.68, blue: 1.0),
                    Color(red: 0.12, green: 0.42, blue: 0.86))
        }
        return ("bell.fill", Color(red: 0.28, green: 0.75, blue: 1.0),
                Color(red: 0.04, green: 0.52, blue: 1.0))
    }
}

private struct NotificationBannerButton: Identifiable {
    enum Kind {
        case copyOTP
        case reply
        case open
        case reveal
        case action(Int)
    }
    let id: String
    let title: String
    let kind: Kind
}

/// Lays action pills out left to right and wraps onto another row instead of truncating long
/// labels or overflowing the 360 pt banner.
private struct NotificationBannerFlowLayout: Layout {
    var spacing: CGFloat = 6
    var rowSpacing: CGFloat = 6

    private struct Row {
        var indices: [Int] = []
        var widths: [CGFloat] = []
        var height: CGFloat = 0
    }

    private func rows(for subviews: Subviews, width: CGFloat) -> [Row] {
        var result: [Row] = []
        var current = Row()
        var used: CGFloat = 0
        for index in subviews.indices {
            let ideal = subviews[index].sizeThatFits(.unspecified)
            let itemWidth = width.isFinite ? min(ideal.width, width) : ideal.width
            let needed = current.indices.isEmpty ? itemWidth : used + spacing + itemWidth
            if !current.indices.isEmpty && needed > width {
                result.append(current)
                current = Row()
                used = 0
            }
            used = current.indices.isEmpty ? itemWidth : used + spacing + itemWidth
            current.indices.append(index)
            current.widths.append(itemWidth)
            current.height = max(current.height, ideal.height)
        }
        if !current.indices.isEmpty { result.append(current) }
        return result
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let proposed = proposal.width ?? .infinity
        let width = proposed.isFinite ? proposed : 10_000
        let laidOut = rows(for: subviews, width: width)
        let height = laidOut.reduce(0) { $0 + $1.height } + CGFloat(max(0, laidOut.count - 1)) * rowSpacing
        let natural = laidOut.map { row in
            row.widths.reduce(0, +) + CGFloat(max(0, row.widths.count - 1)) * spacing
        }.max() ?? 0
        return CGSize(width: proposed.isFinite ? proposed : natural, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(for: subviews, width: bounds.width) {
            var x = bounds.minX
            for (position, index) in row.indices.enumerated() {
                let itemWidth = row.widths[position]
                subviews[index].place(
                    at: CGPoint(x: x, y: y), anchor: .topLeading,
                    proposal: ProposedViewSize(width: itemWidth, height: row.height)
                )
                x += itemWidth + spacing
            }
            y += row.height + rowSpacing
        }
    }
}

private struct NotificationBannerBackground: View {
    var body: some View {
        RoundedRectangle(cornerRadius: 18, style: .continuous)
            .fill(.ultraThinMaterial)
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5))
    }
}

/// AppKit-backed reply field so it becomes first responder immediately when the banner's Reply
/// pill is clicked, and Return submits the reply.
private struct NotificationReplyField: NSViewRepresentable {
    let text: Binding<String>
    let onSubmit: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = "Reply…"
        field.font = .systemFont(ofSize: 12.5)
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.focusRingType = .none
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.submit(_:))
        DispatchQueue.main.async { [weak field] in
            guard let field, let window = field.window else { return }
            window.makeFirstResponder(field)
        }
        return field
    }

    func updateNSView(_ nsView: NSTextField, context: Context) {
        context.coordinator.parent = self
        if nsView.stringValue != text.wrappedValue {
            nsView.stringValue = text.wrappedValue
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: NotificationReplyField
        init(_ parent: NotificationReplyField) { self.parent = parent }

        func controlTextDidChange(_ obj: Notification) {
            guard let field = obj.object as? NSTextField else { return }
            parent.text.wrappedValue = field.stringValue
        }

        @objc func submit(_ sender: NSTextField) {
            parent.text.wrappedValue = sender.stringValue
            parent.onSubmit()
        }
    }
}

private struct NotificationBannerView: View {
    static let width: CGFloat = 360

    let item: NotificationBannerItem
    let onHover: (Bool) -> Void
    let onDismiss: () -> Void
    let onOpen: () -> Void
    let onReveal: () -> Void
    let onNamedAction: (Int) -> Void
    let onCopyOTP: () -> Void
    let onReplyStarted: () -> Void
    let onReplyCancelled: () -> Void
    let onReply: (String) -> Void

    // Manual State expansion: Command Line Tools ship SwiftUI without the macro plugin.
    var _replying: State<Bool> = State(initialValue: false)
    private var replying: Bool {
        get { _replying.wrappedValue }
        nonmutating set { _replying.wrappedValue = newValue }
    }
    var _replyText: State<String> = State(initialValue: "")
    private var replyText: String {
        get { _replyText.wrappedValue }
        nonmutating set { _replyText.wrappedValue = newValue }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Button {
                    if !replying { onOpen() }
                } label: {
                    HStack(alignment: .top, spacing: 11) {
                        NotificationSourceIcon(iconPath: item.iconPath, pkg: item.pkg,
                                               app: item.app, size: 38)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if !item.app.isEmpty && item.app != item.title {
                                Text(item.app)
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            if !item.body.isEmpty {
                                Text(item.body)
                                    .font(.system(size: 12))
                                    .foregroundStyle(.primary.opacity(0.86))
                                    .lineLimit(3)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            if item.codeCopied {
                                Label("OTP copied to clipboard", systemImage: "checkmark.circle.fill")
                                    .font(.system(size: 11.5, weight: .medium))
                                    .foregroundStyle(.green)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(Color.primary.opacity(0.08)))
                        .contentShape(Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }

            if replying {
                HStack(spacing: 8) {
                    NotificationReplyField(text: _replyText.projectedValue, onSubmit: submitReply)
                        .frame(height: 24)
                    Button("Send") { submitReply() }
                        .font(.system(size: 12, weight: .semibold))
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.accentColor))
                        .foregroundStyle(.white)
                        .buttonStyle(.plain)
                        .disabled(replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                        .opacity(replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? 0.5 : 1)
                    Button("Cancel") {
                        replying = false
                        replyText = ""
                        onReplyCancelled()
                    }
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .buttonStyle(.plain)
                }
            } else if !actions.isEmpty {
                NotificationBannerFlowLayout(spacing: 6, rowSpacing: 6) {
                    ForEach(actions) { action in
                        Button {
                            switch action.kind {
                            case .reply:
                                replying = true
                                onReplyStarted()
                            case .copyOTP:
                                onCopyOTP()
                            case .open:
                                onOpen()
                            case .reveal:
                                onReveal()
                            case .action(let id):
                                onNamedAction(id)
                            }
                        } label: {
                            Text(action.title)
                                .font(.system(size: 12, weight: .medium))
                                .lineLimit(1)
                                .padding(.horizontal, 11)
                                .padding(.vertical, 5)
                                .background(Capsule().fill(Color.primary.opacity(0.08)))
                                .contentShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(action.title)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 12)
        .frame(width: Self.width, alignment: .leading)
        .background(NotificationBannerBackground())
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .onHover { hovering in onHover(hovering) }
    }

    private var actions: [NotificationBannerButton] {
        var out: [NotificationBannerButton] = []
        if !item.receivedPaths.isEmpty {
            out.append(NotificationBannerButton(id: "reveal", title: "Show in Finder", kind: .reveal))
            return out
        }
        if let otp = item.otp, !otp.isEmpty {
            out.append(NotificationBannerButton(id: "copyotp", title: "Copy OTP", kind: .copyOTP))
        }
        if item.replyable {
            out.append(NotificationBannerButton(id: "reply", title: "Reply", kind: .reply))
            for action in item.actions where !action.reply {
                out.append(NotificationBannerButton(id: "a\(action.id)", title: action.name,
                                                    kind: .action(action.id)))
            }
        } else {
            let openTitle = MacAppCounterpart.hasCounterpart(app: item.app, pkg: item.pkg)
                ? "Open on Mac" : "Open on phone"
            out.append(NotificationBannerButton(id: "open", title: openTitle, kind: .open))
            for action in item.actions where !action.reply {
                out.append(NotificationBannerButton(id: "a\(action.id)", title: action.name,
                                                    kind: .action(action.id)))
            }
        }
        return out
    }

    private func submitReply() {
        let text = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        onReply(text)
    }
}

/// Sorts a nonactivating panel that can still take keyboard focus for inline replies.
private final class NotificationBannerPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// Floating notification banners in the top-right corner, shaped like Continoid's: the source
/// app's real icon, title/app/body, inline reply and action pills, up to three stacked at once.
/// Banners pause their auto-dismiss while hovered or while a reply is being typed.
@MainActor
final class NotificationBannerController: NSObject {
    static let shared = NotificationBannerController()

    private final class Entry {
        var item: NotificationBannerItem
        let panel: NotificationBannerPanel
        let host: NSHostingController<AnyView>
        let shownAt = Date()
        var dismissWork: DispatchWorkItem?
        var hovered = false

        init(item: NotificationBannerItem, panel: NotificationBannerPanel,
             host: NSHostingController<AnyView>) {
            self.item = item
            self.panel = panel
            self.host = host
        }
    }

    private var entries: [Entry] = []
    private let maxVisible = 3
    private let autoHideDelay: TimeInterval = 6.5
    /// The phone sends its remove event (svc 5 and 37) almost immediately after posting some
    /// notifications as part of its own sync cleanup (seen ~130–250 ms after event 0). Treating
    /// that as a real dismissal closed our banner before it could be read; an active banner is
    /// therefore kept on screen for at least this long before a remove event may clear it.
    private let minimumVisibleTime: TimeInterval = 1.5

    override init() {
        super.init()
        let workspace = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.screensDidSleepNotification, NSWorkspace.willSleepNotification,
                     NSWorkspace.sessionDidResignActiveNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.async { @MainActor in self?.hideAll() }
            }
        }
        DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main
        ) { [weak self] _ in
            DispatchQueue.main.async { @MainActor in self?.hideAll() }
        }
    }

    func show(_ item: NotificationBannerItem, sound: Bool) {
        if let idx = entries.firstIndex(where: { $0.item.key == item.key }) {
            let entry = entries.remove(at: idx)
            entry.item = item
            entry.host.rootView = makeRootView(for: item)
            entry.hovered = entry.panel.frame.contains(NSEvent.mouseLocation)
            entries.insert(entry, at: 0)
            scheduleAutoHide(for: item.key)
            layoutStack()
        } else {
            while entries.count >= maxVisible {
                if let oldest = entries.last {
                    closeEntry(key: oldest.item.key)
                }
            }
            let host = NSHostingController(rootView: makeRootView(for: item))
            host.sizingOptions = [.preferredContentSize]
            let panel = NotificationBannerPanel(
                contentRect: NSRect(x: 0, y: 0, width: NotificationBannerView.width, height: 62),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered, defer: true
            )
            panel.contentViewController = host
            panel.identifier = NSUserInterfaceItemIdentifier("app.smartconnect.notification.\(item.key)")
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = true
            panel.isFloatingPanel = true
            panel.becomesKeyOnlyIfNeeded = true
            panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue - 2)
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.animationBehavior = .none
            panel.alphaValue = 0
            entries.insert(Entry(item: item, panel: panel, host: host), at: 0)
            layoutStack()
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.16
                panel.animator().alphaValue = 1
            }
            scheduleAutoHide(for: item.key)
        }
        if sound, let sound = NSSound(named: NSSound.Name("Tink")) {
            sound.volume = 0.45
            sound.play()
        }
    }

    /// True while `key` has a banner that has only just appeared. The phone's own cleanup sends
    /// removals for these within a fraction of a second, which must not cancel the banner.
    func ignoresPrematureRemoval(key: String) -> Bool {
        guard let entry = entries.first(where: { $0.item.key == key }) else { return false }
        return Date().timeIntervalSince(entry.shownAt) < minimumVisibleTime
    }

    func remove(key: String) {
        closeEntry(key: key)
    }

    /// Closes banners for phone notifications (leaving local file-transfer banners alone) when
    /// Do Not Disturb is switched on.
    func dismissPhoneNotifications() {
        let keys = entries.map(\.item.key).filter { !$0.hasPrefix("files-") }
        for key in keys { closeEntry(key: key) }
    }

    func hideAll() {
        let keys = entries.map { $0.item.key }
        for key in keys { closeEntry(key: key) }
    }

    /// Marks the notification's OTP as already copied to the pasteboard (without ever showing
    /// the digits). If its banner is gone, a short confirmation banner takes its place using
    /// the same source app icon (`fallback`).
    func markCodeCopied(key: String, fallback: NotificationBannerItem) {
        guard let entry = entries.first(where: { $0.item.key == key }) else {
            show(fallback, sound: false)
            return
        }
        entry.item.codeCopied = true
        entry.host.rootView = makeRootView(for: entry.item)
        scheduleAutoHide(for: key)
        layoutStack()
    }

    private func makeRootView(for item: NotificationBannerItem) -> AnyView {
        AnyView(NotificationBannerView(
            item: item,
            onHover: { [weak self] hovering in self?.setHovered(hovering, key: item.key) },
            onDismiss: { [weak self] in self?.closeEntry(key: item.key) },
            onOpen: { [weak self] in
                if item.key.hasPrefix("otp-copy:") || item.key.hasPrefix("files-") {
                    self?.closeEntry(key: item.key)
                    return
                }
                if !item.receivedPaths.isEmpty {
                    ReceivedFileReveal.show(paths: item.receivedPaths)
                    self?.closeEntry(key: item.key)
                    return
                }
                guard !item.isCall else { return }
                DaemonClient.shared.openOnPhone(key: item.key, service: item.service,
                                                app: item.app, pkg: item.pkg)
                self?.closeEntry(key: item.key)
            },
            onReveal: { [weak self] in
                ReceivedFileReveal.show(paths: item.receivedPaths)
                self?.closeEntry(key: item.key)
            },
            onNamedAction: { [weak self] id in
                DaemonClient.shared.runAction(key: item.key, service: item.service, actionID: id)
                self?.closeEntry(key: item.key)
            },
            onCopyOTP: { [weak self] in
                if let otp = item.otp { OTPFinder.copyToPasteboard(otp) }
                self?.closeEntry(key: item.key)
            },
            onReplyStarted: { [weak self] in self?.beginReply(key: item.key) },
            onReplyCancelled: { [weak self] in self?.setHovered(false, key: item.key) },
            onReply: { [weak self] text in
                DaemonClient.shared.reply(key: item.key, text: text)
                self?.closeEntry(key: item.key)
            }
        ))
    }

    private func beginReply(key: String) {
        guard let entry = entries.first(where: { $0.item.key == key }) else { return }
        entry.hovered = true
        entry.dismissWork?.cancel()
        entry.dismissWork = nil
        entry.panel.makeKey()
    }

    private func setHovered(_ hovering: Bool, key: String) {
        guard let entry = entries.first(where: { $0.item.key == key }) else { return }
        entry.hovered = hovering
        if hovering {
            entry.dismissWork?.cancel()
            entry.dismissWork = nil
        } else {
            scheduleAutoHide(for: key)
        }
    }

    private func scheduleAutoHide(for key: String) {
        guard let entry = entries.first(where: { $0.item.key == key }) else { return }
        entry.dismissWork?.cancel()
        entry.dismissWork = nil
        guard !entry.hovered else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                self?.closeEntry(key: key)
            }
        }
        entry.dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + autoHideDelay, execute: work)
    }

    private func closeEntry(key: String) {
        guard let idx = entries.firstIndex(where: { $0.item.key == key }) else { return }
        let entry = entries.remove(at: idx)
        entry.dismissWork?.cancel()
        entry.panel.orderOut(nil)
        entry.panel.close()
        layoutStack()
    }

    private func layoutStack() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first(where: { $0.frame.contains(mouse) })
            ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return }
        let visible = screen.visibleFrame
        let margin: CGFloat = 16
        let gap: CGFloat = 10
        var topY = visible.maxY - margin
        for entry in entries {
            entry.host.view.layoutSubtreeIfNeeded()
            let size = entry.host.view.fittingSize
            let height = max(62, size.height)
            entry.panel.setContentSize(NSSize(width: NotificationBannerView.width, height: height))
            let x = visible.maxX - NotificationBannerView.width - margin
            let y = max(visible.minY + margin, topY - height)
            entry.panel.setFrameOrigin(NSPoint(x: x, y: y))
            topY = y - gap
        }
    }
}

final class NotificationBridge: NSObject {
    static let shared = NotificationBridge()
    private var started = false
    private var categories = Set<UNNotificationCategory>()
    /// Sensitive notifications that already put their code on the clipboard (key → code, when):
    /// an update (Android re-posts the same key) must not wrestle the clipboard back from the
    /// user's own copy right after they pasted it somewhere.
    private var autoCopied: [String: (code: String, at: Date)] = [:]

    func start() {
        guard !started else { return }
        started = true
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
            NSLog("SmartConnect: notification authorization granted=\(granted) error=\(String(describing: error))")
        }
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            NSLog("SmartConnect: notification settings authorization=\(settings.authorizationStatus.rawValue) alert=\(settings.alertSetting.rawValue)")
        }
        DispatchQueue.global(qos: .utility).async { [weak self] in self?.listen() }
    }

    private func listen() {
        while true {
            // Like the status subscription, this connection is long-lived and mostly idle.
            if let fd = UnixSocket.connect(path: Paths.notificationsSocket, timeout: 0) {
                NSLog("SmartConnect: notifications: connected to \(Paths.notificationsSocket)")
                while let line = UnixSocket.readLine(from: fd) {
                    guard let data = line.data(using: .utf8) else { continue }
                    do {
                        let frame = try JSONDecoder().decode(NotificationFrame.self, from: data)
                        DispatchQueue.main.async { @MainActor in self.present(frame) }
                    } catch {
                        NSLog("SmartConnect: notifications: failed to decode frame: \(error)")
                    }
                }
                close(fd)
                NSLog("SmartConnect: notifications: disconnected from daemon socket")
            }
            Thread.sleep(forTimeInterval: 1.5)
        }
    }

    @MainActor private func present(_ frame: NotificationFrame) {
        guard frame.type == "notification", let key = frame.key else {
            if frame.type == "remove", let key = frame.key {
                // The phone posts then removes some notifications almost immediately as part of
                // its sync cleanup; don't let that wipe the banner before the user can see it.
                if NotificationBannerController.shared.ignoresPrematureRemoval(key: key) {
                    NSLog("SmartConnect: notifications: keeping \(key) visible past a premature remove")
                    return
                }
                // Dismissed on the phone: keep it listed in the app, but as already handled.
                DaemonClient.shared.markHandled(key: key)
                NotificationBannerController.shared.remove(key: key)
                UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [key])
                UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [key])
            }
            return
        }
        // Do Not Disturb is enforced at the phone too, but drop anything that still arrives in the
        // race, so no banner, sound, call card or list entry is raised on the Mac.
        if DaemonClient.shared.status?.dnd == true {
            NSLog("SmartConnect: notifications: dropping phone notification while DND is on")
            NotificationBannerController.shared.remove(key: key)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [key])
            return
        }
        let app = frame.app ?? "Phone"
        // The same app open on the Mac makes mirrored phone notifications redundant noise
        // (WhatsApp desktop already shows its own): drop these before any banner or list.
        if frame.isSMS != true, MacAppCounterpart.counterpartRunning(app: frame.app, pkg: frame.pkg) {
            NSLog("SmartConnect: notifications: suppressing \(app) notification \(key) — its Mac app is open")
            DaemonClient.shared.markHandled(key: key)
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: [key])
            return
        }
        let title = (frame.title?.isEmpty == false ? frame.title! : app)
        let body = frame.body ?? ""
        // A one-time code in the text marks the notification sensitive (see below) and drives
        // the list rows' copy pill.
        let otp = OTPFinder.otp(in: body)
        DaemonClient.shared.note(PhoneNotification(
            key: key,
            service: frame.service ?? 5,
            app: app,
            pkg: frame.pkg ?? "",
            title: title,
            body: body,
            replyable: frame.replyable == true,
            isCall: frame.isCall,
            isSMS: frame.isSMS,
            actions: frame.actions,
            picture: frame.picture,
            icon: frame.icon
        ))
        // Calls skip the plain UN banner: their notification is the floating iPhone-style call
        // card (Avatar + round Accept/Decline circles) shown by the call panel, driven purely
        // by `ringingCall`/`ongoingCall` state above.
        if frame.isCall == true {
            NSLog("SmartConnect: notifications: \(key) is a call: the call card handles it (no UN banner)")
            return
        }
        // Silenced completely: the notification was still recorded above (the Notifications page
        // lists it), but no macOS banner, no sound and no auto-copy is raised. Calls keep their
        // floating card — that path returned above.
        if !NotificationDelivery.bannerEnabled {
            NSLog("SmartConnect: notifications: \(key) not shown (notifications are off)")
            return
        }
        // Sensitive: a code-bearing notification never shows its code. The banner carries the
        // message with the digits bulleted out; the code itself is read from the phone's
        // Messages and put on the clipboard (`autoCopyCode`), which then says only that it
        // happened. The "Copy OTP" action stays as a fallback and pulls the code out of the
        // bridged frame, never off the screen.
        let shownBody = otp == nil ? body : (OTPFinder.masked(body) ?? body)
        // A custom floating banner (not UNUserNotificationCenter) keeps the phone app's real
        // launcher icon instead of always drawing SmartConnect's icon. It also carries inline
        // reply and the phone's action buttons directly.
        let item = NotificationBannerItem(
            key: key,
            service: frame.service ?? 5,
            app: app,
            pkg: frame.pkg ?? "",
            title: title,
            body: shownBody,
            iconPath: frame.icon,
            replyable: frame.replyable == true,
            actions: frame.actions ?? [],
            otp: otp,
            isCall: frame.isCall == true
        )
        NotificationBannerController.shared.show(item, sound: NotificationDelivery.soundEnabled)
        // A sensitive notification copies itself: nothing to read off the screen, nothing to
        // tap. The message store answers first, the notification text is only the fallback.
        if otp != nil {
            Task { await self.autoCopyCode(key: key, sender: title, hint: otp, app: app, icon: frame.icon) }
        }
    }

    /// A sensitive notification's code, read from the phone's Messages and put on the
    /// pasteboard, followed by a notice that says *only* that it happened — the digits never
    /// reach a banner. The message store answers first so the code comes from the same SMS the
    /// notification mirrors; a code found there is used only when it agrees with the
    /// notification's own text (or the notification carried none), so this never copies a
    /// different code than the one belonging to this notification.
    @MainActor private func autoCopyCode(key: String, sender: String, hint: String?,
                                         app: String, icon: String?) async {
        let code = await Self.codeFromMessages(sender: sender, hint: hint) ?? hint
        guard let code else {
            NSLog("SmartConnect: notifications: \(key) carries no code: nothing to copy")
            return
        }
        let now = Date()
        autoCopied = autoCopied.filter { now.timeIntervalSince($0.value.at) < 300 }
        if autoCopied[key]?.code == code { return }
        autoCopied[key] = (code, now)
        OTPFinder.copyToPasteboard(code)
        // Confirm in the notification's own banner (never with the digits). If that banner is
        // already gone, post a short custom one with the same source app icon.
        let confirm = NotificationBannerItem(
            key: "otp-copy:\(key)",
            service: 5,
            app: app,
            pkg: "",
            title: "OTP copied",
            body: "The code from \(sender) is on your clipboard.",
            iconPath: icon,
            replyable: false,
            actions: [],
            otp: nil,
            isCall: false,
            codeCopied: true
        )
        NotificationBannerController.shared.markCodeCopied(key: key, fallback: confirm)
        NSLog("SmartConnect: notifications: auto-copied the code for \(key)")
    }

    /// The code behind a sensitive notification, read out of the phone's Messages: first the
    /// conversation named like the notification's sender, else the one whose last message
    /// carries exactly the code the notification showed, then that conversation's newest
    /// message when the row's preview has no code. It reads the daemon's own cache (`sms_state`,
    /// `sms_thread`), never a sync request, so a notification lookup costs the phone no traffic
    /// and can't open an allow prompt. Returns nil when Messages says nothing usable, so the
    /// caller falls back to the notification's own text.
    @MainActor private static func codeFromMessages(sender: String, hint: String?) async -> String? {
        guard let listed = await send(["cmd": "sms_state"]),
              let threads = listed["threads"] as? [[String: Any]] else {
            return nil
        }
        let want = sender.lowercased()
        let thread = threads.first { t in
            let names = [t["name"] as? String, t["address"] as? String, t["thread"] as? String]
                .compactMap { $0?.lowercased() }
            guard !want.isEmpty else { return false }
            return names.contains { !$0.isEmpty && ($0.contains(want) || want.contains($0)) }
        } ?? threads.first { t in
            guard let hint else { return false }
            return OTPFinder.otp(in: t["last_body"] as? String ?? "") == hint
        }
        guard let thread else { return nil }
        if let last = thread["last_body"] as? String, let code = OTPFinder.otp(in: last),
           hint == nil || code == hint {
            return code
        }
        // The thread row only carries a preview: read the conversation for its newest code.
        guard let key = thread["thread"] as? String,
              let loaded = await send(["cmd": "sms_thread", "thread": key, "sync": false]) else { return nil }
        let messages = (loaded["messages"] as? [[String: Any]] ?? []).compactMap(SMSMsg.init)
        for m in messages.reversed() {
            if let code = OTPFinder.otp(in: m.body), hint == nil || code == hint { return code }
        }
        return nil
    }

    /// One control-socket command for `codeFromMessages`: a plain read of the daemon's cache, with
    /// no side effect on the phone.
    @MainActor private static func send(_ obj: [String: Any]) async -> [String: Any]? {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else { return nil }
        return await DaemonClient.shared.request(line)
    }

    /// UN categories must exist before a notification is delivered. Build one per notification
    /// shape and register the union again; the set stays small because it is keyed by the action
    /// list, not by key.
    private func registerCategory(for frame: NotificationFrame) -> String {
        var actions: [UNNotificationAction] = []
        if frame.isCall == true {
            // Calls never get an "open": Accept/Decline/Silence only, relabelled to our wording.
            for a in frame.actions ?? [] where !a.reply {
                let title = a.reply ? a.name : CallUX.display(a)
                actions.append(UNNotificationAction(identifier: "a\(a.id)", title: title, options: []))
            }
        } else {
            // A one-time code copies itself when the notification arrives (`autoCopyCode`), so
            // "Copy OTP" only stays as the fallback for when that copy missed — the code in
            // it rides in `userInfo` and is never displayed anywhere.
            if let otp = OTPFinder.otp(in: frame.body ?? ""), !otp.isEmpty {
                actions.append(UNNotificationAction(identifier: "copyotp", title: "Copy OTP", options: []))
            }
            if frame.replyable == true {
                actions.append(UNTextInputNotificationAction(
                    identifier: "reply",
                    title: "Reply",
                    options: [],
                    textInputButtonTitle: "Send",
                    textInputPlaceholder: "Reply…"
                ))
            } else {
                actions.append(UNNotificationAction(
                    identifier: "open",
                    title: MacAppCounterpart.hasCounterpart(app: frame.app, pkg: frame.pkg)
                        ? "Open on Mac" // the Mac app takes the click, not the streamed phone app
                        : "Open on phone",
                    options: []
                ))
                for a in frame.actions ?? [] where !a.reply {
                    actions.append(UNNotificationAction(identifier: "a\(a.id)", title: a.name, options: []))
                }
            }
        }
        let signature = actions.map(\.identifier).joined(separator: ",")
        let identifier = "sc-" + signature.unicodeScalars.map { String(format: "%02x", $0.value) }.joined().prefix(60)
        let category = UNNotificationCategory(identifier: String(identifier), actions: actions, intentIdentifiers: [], options: [])
        if !categories.contains(category) {
            categories.insert(category)
            UNUserNotificationCenter.current().setNotificationCategories(categories)
        }
        return String(identifier)
    }
}

extension NotificationBridge: UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        // Foreground delivery: keep the banner and list, but only play the alert sound when the
        // setting asks for it (a silent mode also stays quiet while SmartConnect is frontmost).
        var options: UNNotificationPresentationOptions = [.banner, .list]
        if NotificationDelivery.soundEnabled { options.insert(.sound) }
        completionHandler(options)
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let info = response.notification.request.content.userInfo
        let key = info["key"] as? String ?? ""
        let service = info["service"] as? Int ?? 5
        let app = info["app"] as? String
        let pkg = info["pkg"] as? String
        let isCall = info["isCall"] as? Bool == true
        let action = response.actionIdentifier
        DispatchQueue.main.async {
            if let update = info["updateURL"] as? String, action == UNNotificationDefaultActionIdentifier,
               let url = URL(string: update) {
                // The update notice is this app's own (see `UpdateChecker`), not a mirrored phone
                // notification: a click opens the release page here and touches nothing on the
                // phone — it must be handled before the notification branches below.
                NSWorkspace.shared.open(url)
            } else if action == "reply", let text = (response as? UNTextInputNotificationResponse)?.userText, !text.isEmpty {
                DaemonClient.shared.reply(key: key, text: text)
                DaemonClient.shared.markHandled(key: key)
            } else if action == "copyotp", let otp = info["otp"] as? String, !otp.isEmpty {
                // Fallback for a notification whose automatic copy missed (the code comes out
                // of `userInfo`, never off the screen). Copying stays local: the notification
                // is not opened on the phone and is not marked handled — the user may still
                // want to reply to or open it. The notice says only that it happened; nothing
                // on screen ever shows a sensitive code.
                OTPFinder.copyToPasteboard(otp)
                let confirm = UNMutableNotificationContent()
                confirm.title = "OTP copied"
                confirm.body = "The code is on your clipboard."
                let request = UNNotificationRequest(identifier: "otp-copy:\(key)", content: confirm, trigger: nil)
                UNUserNotificationCenter.current().add(request, withCompletionHandler: nil)
                NSLog("SmartConnect: notifications: copied OTP for \(key)")
            } else if action == UNNotificationDefaultActionIdentifier {
                // Call banners are click-through-free: actions only, never the streamed app.
                if !isCall {
                    DaemonClient.shared.openOnPhone(key: key, service: service, app: app, pkg: pkg)
                    DaemonClient.shared.markHandled(key: key)
                }
            } else if action == "open" {
                DaemonClient.shared.openOnPhone(key: key, service: service, app: app, pkg: pkg)
                DaemonClient.shared.markHandled(key: key)
            } else if action.hasPrefix("a"), let id = Int(action.dropFirst()) {
                DaemonClient.shared.runAction(key: key, service: service, actionID: id)
                DaemonClient.shared.markHandled(key: key)
            }
        }
        completionHandler()
    }
}

// MARK: - Received files (phone -> Mac)

/// Reveals received files (or their folder) in Finder.
enum ReceivedFileReveal {
    static func show(paths: [String]) {
        let urls = paths.map { URL(fileURLWithPath: $0) }
        let existing = urls.filter { FileManager.default.fileExists(atPath: $0.path) }
        if !existing.isEmpty {
            NSWorkspace.shared.activateFileViewerSelecting(existing)
        } else if let first = urls.first {
            let parent = first.deletingLastPathComponent()
            if FileManager.default.fileExists(atPath: parent.path) {
                NSWorkspace.shared.open(parent)
            } else {
                NSWorkspace.shared.activateFileViewerSelecting([first])
            }
        }
    }

    static func openFolder(_ path: String) {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        if !FileManager.default.fileExists(atPath: path) {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        NSWorkspace.shared.open(url)
    }
}

/// Watches daemon-local events (service -1) for completed phone→Mac transfers and raises the
/// custom floating banner with "Show in Finder". The file list itself arrives over the normal
/// status subscription (`recentFiles`); this bridge only drives the transient banner. Event
/// shapes: `{"event":"files_received","kind","count","names","paths","totalBytes","receiveDir"}`
/// and `{"event":"file_receive_failed","message"}`.
@MainActor
final class ReceivedFilesBridge {
    static let shared = ReceivedFilesBridge()
    private var started = false

    func start() {
        guard !started else { return }
        started = true
        DispatchQueue.global(qos: .utility).async { [weak self] in self?.listen() }
    }

    nonisolated private func listen() {
        while true {
            if let fd = UnixSocket.connect(path: Paths.controlSocket, timeout: 0) {
                UnixSocket.writeLine("{\"cmd\":\"watch\",\"services\":[-1]}", to: fd)
                while let line = UnixSocket.readLine(from: fd) {
                    guard let d = line.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                          let svc = obj["service"] as? Int, svc == -1,
                          let body = obj["data"] as? [String: Any] else { continue }
                    let event = body["event"] as? String ?? ""
                    guard event == "files_received" || event == "file_receive_failed"
                        || event == "files_sent" || event == "file_send_failed"
                        || event == "notif_sync_stalled" else { continue }
                    DispatchQueue.main.async { @MainActor in
                        ReceivedFilesBridge.shared.present(event: event, body: body)
                    }
                }
                close(fd)
            }
            Thread.sleep(forTimeInterval: 2)
        }
    }

    @MainActor private func present(event: String, body: [String: Any]) {
        if event == "notif_sync_stalled" {
            NSLog("SmartConnect: notifications: sync stalled, watchdog banner")
            let item = NotificationBannerItem(
                key: "notif-stalled:\(UUID().uuidString)",
                service: 5,
                app: "Notifications",
                pkg: "notifications",
                title: "Notifications stopped syncing",
                body: "No notifications arrived for 12 hours. Open Smart Connect on your phone to resume — its notification listener seems to have stopped.",
                iconPath: nil,
                replyable: false,
                actions: [],
                otp: nil,
                isCall: false
            )
            NotificationBannerController.shared.show(item, sound: NotificationDelivery.soundEnabled)
            return
        }
        if event == "file_receive_failed" {
            let message = body["message"] as? String ?? "The transfer from the phone failed."
            NSLog("SmartConnect: files: transfer failed")
            let item = NotificationBannerItem(
                key: "files-failed:\(UUID().uuidString)",
                service: 2,
                app: "Files",
                pkg: "files",
                title: "Couldn't receive files",
                body: message,
                iconPath: nil,
                replyable: false,
                actions: [],
                otp: nil,
                isCall: false
            )
            NotificationBannerController.shared.show(item, sound: false)
            return
        }
        if event == "files_sent" {
            let names = body["names"] as? [String] ?? []
            let count = body["count"] as? Int ?? names.count
            let summary = Self.summary(names: names, count: count)
            NSLog("SmartConnect: files: sent count=\(count)")
            let item = NotificationBannerItem(
                key: "files-sent:\(UUID().uuidString)",
                service: 2,
                app: "Files",
                pkg: "files",
                title: count == 1 ? "File sent" : "\(count) files sent",
                body: "\(summary) sent to your phone",
                iconPath: nil,
                replyable: false,
                actions: [],
                otp: nil,
                isCall: false
            )
            NotificationBannerController.shared.show(item, sound: NotificationDelivery.soundEnabled)
            return
        }
        if event == "file_send_failed" {
            let message = body["message"] as? String ?? "The transfer to the phone failed."
            NSLog("SmartConnect: files: send failed")
            let item = NotificationBannerItem(
                key: "files-send-failed:\(UUID().uuidString)",
                service: 2,
                app: "Files",
                pkg: "files",
                title: "Couldn't send files",
                body: message,
                iconPath: nil,
                replyable: false,
                actions: [],
                otp: nil,
                isCall: false
            )
            NotificationBannerController.shared.show(item, sound: false)
            return
        }
        let kind = body["kind"] as? String ?? "files"
        let names = body["names"] as? [String] ?? []
        let paths = body["paths"] as? [String] ?? []
        let count = body["count"] as? Int ?? paths.count
        let receiveDir = body["receiveDir"] as? String ?? ""
        let summary = Self.summary(names: names, count: count)
        let title: String
        let caption: String
        switch kind {
        case "clipboard_image":
            title = "Image copied from phone"
            caption = "\(summary) put on your clipboard"
        case "clipboard_files":
            title = count == 1 ? "File copied from phone" : "Files copied from phone"
            caption = "\(summary) copied to your clipboard"
        default:
            title = count == 1 ? "File received" : "\(count) files received"
            let folder = receiveDir.isEmpty
                ? "your Downloads folder"
                : (receiveDir as NSString).abbreviatingWithTildeInPath
            caption = "\(summary) saved to \(folder)"
        }
        NSLog("SmartConnect: files: received kind=\(kind) count=\(count)")
        let item = NotificationBannerItem(
            key: "files-received:\(UUID().uuidString)",
            service: 2,
            app: "Files",
            pkg: "files",
            title: title,
            body: caption,
            iconPath: nil,
            replyable: false,
            actions: [],
            otp: nil,
            isCall: false,
            receivedPaths: paths
        )
        NotificationBannerController.shared.show(item, sound: NotificationDelivery.soundEnabled)
    }

    private static func summary(names: [String], count: Int) -> String {
        if names.isEmpty {
            return count == 1 ? "1 file" : "\(count) files"
        }
        let shown = names.prefix(2).joined(separator: ", ")
        if names.count > 2 {
            return "\(shown) and \(names.count - 2) more"
        }
        return shown
    }
}

/// Outgoing fex transfer limits, enforced in the macOS UI before a send starts and again by the
/// daemon/fex server (256 MiB / 2,048 files per offer). Mirrors `fex::server::DEFAULT_MAX_BYTES`
/// and `MAX_FILES`, skipping symlinks and folders deeper than 16 levels like `collect_outgoing_files`.
enum TransferSelection {
    static let maxBytes: UInt64 = 256 * 1024 * 1024
    static let maxFiles = 2048
    static let maxLabel = "256 MB"

    enum Check: Sendable {
        case ok
        case tooLarge(bytes: UInt64)
        case tooManyFiles
    }

    private struct State {
        var files = 0
        var bytes: UInt64 = 0
    }

    nonisolated static func check(paths: [String]) -> Check {
        let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey,
                                         .isRegularFileKey, .fileSizeKey]
        var state = State()
        for path in paths {
            scan(URL(fileURLWithPath: path), depth: 0, keys: keys, state: &state)
            if state.files > maxFiles { return .tooManyFiles }
        }
        if state.files > maxFiles { return .tooManyFiles }
        if state.bytes > maxBytes { return .tooLarge(bytes: state.bytes) }
        return .ok
    }

    private static func scan(_ url: URL, depth: Int, keys: Set<URLResourceKey>,
                             state: inout State) {
        if state.files > maxFiles || depth > 16 { return }
        guard let values = try? url.resourceValues(forKeys: keys) else { return }
        if values.isSymbolicLink == true { return }
        if values.isDirectory == true {
            let children = (try? FileManager.default.contentsOfDirectory(
                at: url, includingPropertiesForKeys: Array(keys), options: [])) ?? []
            for child in children {
                scan(child, depth: depth + 1, keys: keys, state: &state)
                if state.files > maxFiles { return }
            }
            return
        }
        guard values.isRegularFile == true else { return }
        state.files += 1
        if let size = values.fileSize, size > 0 {
            state.bytes += UInt64(size)
        }
    }

    nonisolated static func formatted(_ bytes: UInt64) -> String {
        let clamped = min(bytes, UInt64(Int64.max))
        return ByteCountFormatter.string(fromByteCount: Int64(clamped), countStyle: .binary)
    }
}

/// Sends files/folders from the Mac to the phone (via the daemon's `send_files` control command),
/// driving both the menu-bar quick action picker and the Finder Share extension URL handoff.
@MainActor
final class FileSender: ObservableObject {
    static let shared = FileSender()

    /// Last preflight limit warning, shown inline in the Send files pane (and as a banner).
    @Published var limitWarning: String?

    func pickAndSend() {
        let panel = NSOpenPanel()
        panel.title = "Send to Phone"
        panel.prompt = "Send"
        panel.message = "Choose files or folders to send to your connected phone. Up to \(TransferSelection.maxLabel) per transfer."
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        let paths = panel.urls.map(\.path)
        if !paths.isEmpty {
            send(paths: paths)
        }
    }

    func send(paths: [String]) {
        let clean = paths.filter { !$0.isEmpty }
        guard !clean.isEmpty else { return }
        Task {
            let check = await Task.detached(priority: .userInitiated) {
                TransferSelection.check(paths: clean)
            }.value
            switch check {
            case .tooLarge(let bytes):
                let size = TransferSelection.formatted(bytes)
                let message = "The selected files total \(size). Transfers are limited to \(TransferSelection.maxLabel) per transfer — choose fewer files or split the transfer."
                limitWarning = message
                showBanner(title: "Over 256 MB limit", body: message, sound: false)
                return
            case .tooManyFiles:
                let message = "The selection has more than 2,048 files. Transfers are limited to 2,048 files per transfer — choose fewer files or split the transfer."
                limitWarning = message
                showBanner(title: "Too many files", body: message, sound: false)
                return
            case .ok:
                limitWarning = nil
            }
            // If launched cold from the Finder Share menu, wait briefly for the daemon/phone link.
            if DaemonClient.shared.status?.connected != true {
                for _ in 0..<12 {
                    try? await Task.sleep(nanoseconds: 500_000_000)
                    if DaemonClient.shared.status?.connected == true { break }
                }
            }
            let reply = await DaemonClient.shared.sendFiles(paths: clean)
            let ok = reply["ok"] as? Bool == true
            if !ok {
                let message = reply["message"] as? String ?? "Connect your phone first to send files."
                showBanner(title: "Couldn't send files", body: message, sound: false)
                return
            }
            let count = reply["fileCount"] as? Int ?? clean.count
            let label = count == 1 ? "1 file" : "\(count) files"
            showBanner(title: "Sending to phone", body: "Offering \(label) over local Wi-Fi…", sound: false)
        }
    }

    func handleShareURL(_ url: URL) {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        var paths = (components.queryItems ?? [])
            .filter { $0.name == "path" }
            .compactMap { $0.value }
            .filter { !$0.isEmpty }
        if let listPath = (components.queryItems ?? []).first(where: { $0.name == "list" })?.value,
           !listPath.isEmpty {
            let listURL = URL(fileURLWithPath: listPath)
            if let data = try? Data(contentsOf: listURL),
               let decoded = try? JSONSerialization.jsonObject(with: data) as? [String] {
                paths.append(contentsOf: decoded.filter { !$0.isEmpty })
            }
            // Only remove handoff temp files inside our own Share Extension container tmp folder.
            if listPath.contains("/Library/Containers/app.smartconnect.mac.share/Data/tmp/") {
                try? FileManager.default.removeItem(at: listURL)
            }
        }
        guard !paths.isEmpty else {
            showBanner(title: "Nothing to send", body: "No readable files were shared with Smart Connect.", sound: false)
            return
        }
        send(paths: paths)
    }

    private func showBanner(title: String, body: String, sound: Bool) {
        let item = NotificationBannerItem(
            key: "files-send:\(UUID().uuidString)",
            service: 2,
            app: "Files",
            pkg: "files",
            title: title,
            body: body,
            iconPath: nil,
            replyable: false,
            actions: [],
            otp: nil,
            isCall: false
        )
        NotificationBannerController.shared.show(item, sound: sound)
    }
}

// MARK: - Window bridge

@MainActor
final class WindowActionBridge: ObservableObject {
    static let shared = WindowActionBridge()

    /// Section the main window should show the next time it comes forward (nil = leave it).
    @Published var requestedSection: Int?
    /// Ask the main window's Phone page to present the pairing QR sheet.
    @Published var requestedPairing = false
    /// SMS thread (thread key) the Messages pane should select next.
    @Published var requestedThread: String?

    func openMain() {
        AppDelegate.shared?.showMainWindow()
    }

    func openSection(_ section: Int) {
        requestedSection = section
        openMain()
    }

    /// Pair from the menu bar: generate the payload and make the window's Phone page show the QR.
    /// Open the Messages pane on one conversation (from an SMS notification).
    func openMessages(thread: String) {
        requestedThread = thread
        openSection(3)
    }

    func openPairing() {
        DaemonClient.shared.pair()
        requestedSection = 1
        requestedPairing = true
        openMain()
    }
}

// MARK: - App delegate

/// The app's theme preference. `system` (the default) follows macOS; `light` and `dark` force an
/// appearance on the whole app — main window, menu-bar popover and the sheets alike — so it is
/// independent of the system setting. Stored in defaults so it survives relaunches.
enum AppAppearance {
    static let key = "appearance"
    static let system = "system"
    static let light = "light"
    static let dark = "dark"

    static var current: String {
        UserDefaults.standard.string(forKey: key) ?? system
    }

    static func apply(_ value: String = current) {
        switch value {
        case light: NSApp.appearance = NSAppearance(named: .aqua)
        case dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        default: NSApp.appearance = nil
        }
    }
}

/// How the phone's notifications reach the Mac. `bannerSound` (the default) shows a macOS banner
/// with the system alert sound, `bannerOnly` shows the banner quietly, and `off` keeps the
/// notification in SmartConnect's own Notifications page but raises no banner and no sound at all.
/// Read fresh on every frame, so a change in Settings applies to the next notification.
enum NotificationDelivery {
    static let key = "notificationDelivery"
    static let bannerSound = "bannerSound"
    static let bannerOnly = "bannerOnly"
    static let off = "off"

    static var current: String {
        UserDefaults.standard.string(forKey: key) ?? bannerSound
    }
    /// False when banners are silenced completely (the notification still lands in the app's list).
    static var bannerEnabled: Bool { current != off }
    /// True only in the default mode: `bannerOnly` and `off` are silent.
    static var soundEnabled: Bool { current == bannerSound }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var shared: AppDelegate?

    /// The daemon's log file is kept open for as long as the child lives.
    nonisolated(unsafe) private static var daemonLogHandle: FileHandle?
    private var mainWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppDelegate.shared = self
        // Theme preference (Settings ✓ Appearance): System by default, or a forced Light/Dark.
        // Applied before any window is created so the first frame already uses it.
        AppAppearance.apply()
        if CommandLine.arguments.contains("--check-notifications") {
            UNUserNotificationCenter.current().getNotificationSettings { settings in
                let out: [String: Any] = [
                    "authorization": settings.authorizationStatus.rawValue,
                    "alert": settings.alertSetting.rawValue,
                    "sound": settings.soundSetting.rawValue,
                    "badge": settings.badgeSetting.rawValue,
                    "notificationCenter": settings.notificationCenterSetting.rawValue,
                ]
                try? JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted])
                    .write(to: URL(fileURLWithPath: "/tmp/smartconnect-notif-settings.json"))
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
            return
        }
        // Dock presence is a setting (Settings ✓ *Show SmartConnect in the Dock*): `.regular`
        // gives the tile, `.accessory` hides it again. Applied here so it also holds when macOS
        // re-launches the app at login.
        if UserDefaults.standard.bool(forKey: "showInDock") {
            NSApp.setActivationPolicy(.regular)
        } else {
            NSApp.setActivationPolicy(.accessory)
        }
        DaemonClient.shared.start()
        CrossControlController.shared.start()
        NotificationBridge.shared.start()
        ReceivedFilesBridge.shared.start()
        StreamHost.shared.start()
        // The persistent call bar watches the outgoing-call state; empty when no call, so it
        // can simply be started once at launch.
        CallPanelController.shared.start()
        // The menu-bar in-call pill owns the same states (it shows nothing in the menu bar
        // until a call is ringing or ongoing).
        CallMenuBarController.shared.start()
        // Share Hub pill: the floating drop handle (shown only while enabled in Settings).
        ShareHubController.shared.start()
        // Re-apply the PC→phone folder share if it was enabled in Settings.
        DaemonClient.shared.ensureServeFromSettings()
        // A fresh check against GitHub's releases runs shortly after launch; a newer release
        // opens the update prompt (same check the Updates page re-runs by hand).
        UpdateChecker.shared.checkOnLaunch()
        // Dev switch: `open -a SmartConnect --args --self-test-update` offers this very build as
        // a release (its own disk image), to exercise the download → replace → restart path
        // without publishing one.
        if CommandLine.arguments.contains("--self-test-update") {
            UpdateChecker.shared.runSelfTest()
        }
        _ = ensureDaemonRunning()

        // A menu-bar-only app with no window is confusing on first launch. Show the main window
        // once, then stay out of the way.
        let defaults = UserDefaults.standard
        if !defaults.bool(forKey: "hasLaunchedBefore") || CommandLine.arguments.contains("--show-window") {
            NSLog("SmartConnect: scheduling first window (args=\(CommandLine.arguments))")
            defaults.set(true, forKey: "hasLaunchedBefore")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                NSLog("SmartConnect: opening first window")
                WindowActionBridge.shared.openMain()
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        UpdateChecker.shared.checkIfDue()
        if !flag { showMainWindow() }
        return true
    }

    /// The app became active (clicked from Finder/Dock, menu-bar panel opened, or a window came
    /// forward): check for a release that may have been published since the last look. Throttled
    /// inside `checkIfDue`, so ordinary clicks while the app is already up to date stay cheap.
    func applicationDidBecomeActive(_ notification: Notification) {
        UpdateChecker.shared.checkIfDue()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        var handledSend = false
        for url in urls where url.scheme == "smartconnect" {
            if url.host == "send" {
                handledSend = true
                FileSender.shared.handleShareURL(url)
            }
        }
        if !handledSend && urls.contains(where: { $0.scheme == "smartconnect" }) {
            showMainWindow()
        }
    }

    /// A normal AppKit window hosting the SwiftUI tabs. Using a scene would work too, but a menu
    /// bar app also wants a reliable programmatic entry point (first run, Dock reopen, URL).
    func showMainWindow() {
        NSLog("SmartConnect: showMainWindow called, existing=\(mainWindow != nil)")
        UpdateChecker.shared.checkIfDue()
        if let mainWindow {
            mainWindow.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let root = MainWindow()
            .environmentObject(DaemonClient.shared)
            .frame(minWidth: 640, minHeight: 460)
        let hosting = NSHostingController(rootView: root)
        let window = NSWindow(contentViewController: hosting)
        window.title = "SmartConnect"
        // Glass look: the window is fully transparent and the SwiftUI content draws the
        // vibrancy material edge to edge, including under the title bar.
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView]
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.backgroundColor = .clear
        window.isOpaque = false
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 920, height: 610))
        window.contentMinSize = NSSize(width: 640, height: 460)
        window.center()
        window.setFrameAutosaveName("main")
        mainWindow = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        NSLog("SmartConnect: window visible=\(window.isVisible) frame=\(window.frame)")
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// The daemon's launch arguments, derived from the app's settings.
    nonisolated static func daemonArguments() -> [String] {
        var args = [String]()
        if UserDefaults.standard.bool(forKey: "allTiles") { args.append("--all-tiles") }
        if UserDefaults.standard.bool(forKey: "sessionLog") { args.append("--session-log") }
        return args
    }

    /// Stops the daemon and starts it again with the current settings. Used when a setting that
    /// only reaches the daemon through its command line changes; the phone reconnects on its own.
    func restartDaemon() {
        DispatchQueue.global(qos: .userInitiated).async {
            Self.stopDaemonAndHelpers(onlyStaleSince: nil)
            DispatchQueue.main.async {
                AppDelegate.shared?.ensureDaemonRunning()
            }
        }
    }

    /// Starts the daemon on demand, for the UI's Start controls (shown only while the daemon
    /// is offline). Same launch path as at app start; a no-op when the control socket already
    /// answers. Runs off the main thread because the launch settle-check sleeps briefly.
    func startDaemonFromUI() {
        DispatchQueue.global(qos: .userInitiated).async {
            _ = Self.launchDaemonIfNeeded()
        }
    }

    /// A daemon or helper process that may still be running from an older copy of the app.
    private struct DaemonProcess {
        let pid: pid_t
        let name: String
        let started: Date
    }

    nonisolated private static func runningDaemonProcesses() -> [DaemonProcess] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, u_int(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
        let stride = MemoryLayout<kinfo_proc>.stride
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: size / stride + 1)
        guard sysctl(&mib, u_int(mib.count), &procs, &size, nil, 0) == 0 else { return [] }

        let names: Set<String> = ["smartconnectd", "smartconnect-mac-helper"]
        return procs.prefix(size / stride).compactMap { kp in
            let pid = kp.kp_proc.p_pid
            guard pid > 0 else { return nil }
            let name = withUnsafeBytes(of: kp.kp_proc.p_comm) { raw in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }
            guard names.contains(name) else { return nil }
            var info = proc_bsdinfo()
            let infoSize = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, infoSize) == infoSize else { return nil }
            return DaemonProcess(pid: pid, name: name,
                                 started: Date(timeIntervalSince1970: TimeInterval(info.pbi_start_tvsec)))
        }
    }

    /// Stops the daemon and the helpers it spawns. `onlyStaleSince` limits this to processes that
    /// started before that date — i.e. ones left over from the copy of the app that an update just
    /// replaced. They would otherwise keep the BLE peripheral and the old binary alive, so the new
    /// copy would talk to a daemon it does not own and the phone would not come back without a new
    /// QR scan. With `nil`, every daemon/helper is stopped (used by restartDaemon).
    nonisolated private static func stopDaemonAndHelpers(onlyStaleSince buildDate: Date?) {
        var victims = runningDaemonProcesses()
        if let buildDate {
            victims = victims.filter { $0.started < buildDate.addingTimeInterval(-1) }
        }
        guard !victims.isEmpty else { return }
        NSLog("SmartConnect: stopping \(victims.map(\.name).joined(separator: ",")) left over from a previous build")
        for p in victims { kill(p.pid, SIGTERM) }
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline, victims.contains(where: { kill($0.pid, 0) == 0 }) {
            Thread.sleep(forTimeInterval: 0.1)
        }
        for p in victims where kill(p.pid, 0) == 0 { kill(p.pid, SIGKILL) }
    }

    @discardableResult
    private func ensureDaemonRunning() -> Bool {
        Self.launchDaemonIfNeeded()
    }

    /// The launch path behind `ensureDaemonRunning()`, callable from any thread (the
    /// Start-daemon UI control runs it on a background queue; it only touches Bundle,
    /// FileManager, the control socket and a spawned Process, all thread-safe).
    @discardableResult
    nonisolated static func launchDaemonIfNeeded() -> Bool {
        // After an update (in-app or `build.sh --install`) the old daemon and its helpers keep
        // running from the replaced bundle: same paths, older inodes, still holding the phone's
        // BLE advertisement. Restart them so this build's daemon re-advertises and its startup
        // auto-reconnect can bring the already-paired phone back without a QR scan.
        let bundledDaemon = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/smartconnectd").path
        if let attrs = try? FileManager.default.attributesOfItem(atPath: bundledDaemon),
           let built = attrs[.modificationDate] as? Date {
            Self.stopDaemonAndHelpers(onlyStaleSince: built)
        }
        // Short timeout: this may run on the main thread during launch.
        if UnixSocket.connect(path: Paths.controlSocket, timeout: 0.5) != nil { return true }
        // Prefer the daemon inside our own bundle, then PATH.
        let candidate = FileManager.default.isExecutableFile(atPath: bundledDaemon) ? bundledDaemon : "smartconnectd"
        let p = Process()
        p.executableURL = URL(fileURLWithPath: candidate)
        p.arguments = AppDelegate.daemonArguments()

        // Keep stdout/stderr in ~/Library/Logs/SmartConnect so a failed connection can be
        // diagnosed without relaunching from a terminal.
        try? FileManager.default.createDirectory(at: Paths.logs, withIntermediateDirectories: true)
        if let attrs = try? FileManager.default.attributesOfItem(atPath: Paths.daemonLog.path),
           let size = attrs[.size] as? NSNumber, size.intValue > 2_000_000 {
            let old = Paths.logs.appendingPathComponent("smartconnectd.log.1")
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: Paths.daemonLog, to: old)
        }
        if !FileManager.default.fileExists(atPath: Paths.daemonLog.path) {
            FileManager.default.createFile(atPath: Paths.daemonLog.path, contents: nil)
        }
        let log = try? FileHandle(forWritingTo: Paths.daemonLog)
        log?.seekToEndOfFile()
        Self.daemonLogHandle = log
        p.standardOutput = log ?? FileHandle.nullDevice
        p.standardError = log ?? FileHandle.nullDevice

        do {
            try p.run()
            Thread.sleep(forTimeInterval: 0.8)
            return true
        } catch {
            return false
        }
    }
}

// MARK: - SwiftUI

@main
struct SmartConnectApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    // NOTE: Command Line Tools ship SwiftUI without its macro plugin, so the @State /
    // @EnvironmentObject / @Environment sugar cannot be expanded here. These declarations are
    // the equivalent manual expansion; they can be switched back to attributes when built
    // with a full Xcode toolchain.
    fileprivate var _daemon: StateObject<DaemonClient> = StateObject(wrappedValue: DaemonClient.shared)
    private var daemon: DaemonClient { _daemon.wrappedValue }

    var body: some Scene {
        MenuBarExtra {
            MenuContent()
                .environmentObject(daemon)
        } label: {
            Image(nsImage: Paths.menuBarIcon)
                .renderingMode(.template)
                .opacity(daemon.status?.connected == true ? 1 : 0.55)
                .accessibilityLabel("Smart Connect")
        }
        .menuBarExtraStyle(.window)
    }
}

struct MenuContent: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }
    fileprivate var _host: ObservedObject<StreamHost> = ObservedObject(wrappedValue: StreamHost.shared)
    private var host: StreamHost { _host.wrappedValue }
    fileprivate var _cc: ObservedObject<CrossControlController> = ObservedObject(wrappedValue: CrossControlController.shared)
    private var cc: CrossControlController { _cc.wrappedValue }
    @State private var speakerRunning = false
    @State private var displayRunning = false
    @State private var displayMode = UserDefaults.standard.string(forKey: "phoneDisplayMode") ?? "mirror"
    @State private var filesLive = false
    @State private var filesVolumes: [String] = []
    // The panel hosts the Phone (with the streaming controls), Messages and Notifications
    // sections directly (they used to be reachable only through the main window); the
    // full-sized pages stay there too.
    fileprivate var _section: State<Int> = State(initialValue: 0)

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Title row, Tether-style: app name on the left, live connection state on the right.
            HStack(spacing: 6) {
                Text("Smart Connect")
                    .font(.system(.title3, design: .default, weight: .semibold))
                Spacer()
                if daemon.online {
                    Circle()
                        .fill(connectionColor)
                        .frame(width: 7, height: 7)
                    Text(connectionLabel)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    Button { daemon.startDaemon() } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "play.circle.fill")
                            Text("Daemon offline — Start")
                        }
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .help("The smartconnectd daemon is not running — click to start it")
                }
            }
            .padding(.horizontal, 2)

            deviceCard

            // Call banner in the iPhone-calling style: ringing (Accept/Decline circles) or
            // ongoing (End circle), however the call was picked up.
            if let call = daemon.ringingCall {
                CallCardView(note: call, compact: false)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 14)
                        .fill(Color.green.opacity(0.10)))
                    .overlay(RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(Color.green.opacity(0.35)))
            } else if let call = daemon.ongoingCall {
                CallCardView(note: call, compact: false)
                    .padding(10)
                    .background(RoundedRectangle(cornerRadius: 14)
                        .fill(Color.secondary.opacity(0.08)))
                    .overlay(RoundedRectangle(cornerRadius: 14)
                        .strokeBorder(Color.primary.opacity(0.07)))
            }

            Group {
                switch _section.wrappedValue {
                case 0: MenuPhoneSection()
                case 1: MenuMessagesSection()
                default: MenuNotificationsSection()
                }
            }
            .padding(12)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.05)))

            // Menu-style rows: Open, Settings, Quit.
            VStack(spacing: 1) {
                if !daemon.online {
                    MenuRowButton(title: "Start daemon", icon: "play.circle") {
                        daemon.startDaemon()
                    }
                }
                if ShareHubController.isEnabled {
                    MenuRowButton(title: "Share Hub", icon: "square.and.arrow.up") {
                        ShareHubController.shared.toggleExpanded()
                        ShareHubController.shared.applySettings()
                    }
                }
                MenuRowButton(title: "Open Smart Connect", icon: "macwindow") {
                    WindowActionBridge.shared.openMain()
                    NSApp.activate(ignoringOtherApps: true)
                }
                // The card's first action is Pair only while no phone is paired; keep pairing
                // reachable here once it is.
                if daemon.status?.paired == true {
                    MenuRowButton(title: "Pair new phone…", icon: "qrcode") {
                        WindowActionBridge.shared.openPairing()
                    }
                }
                MenuRowButton(title: "Gallery", icon: "photo.on.rectangle") {
                    WindowActionBridge.shared.openSection(4)
                    NSApp.activate(ignoringOtherApps: true)
                }
                MenuRowButton(title: "Settings…", icon: "gearshape") {
                    WindowActionBridge.shared.openSection(5)
                    NSApp.activate(ignoringOtherApps: true)
                }
                MenuRowButton(title: "Quit Smart Connect", icon: "power") {
                    NSApp.terminate(nil)
                }
            }
            .padding(.top, 2)
        }
        .padding(12)
        .frame(width: 364)
        .onAppear { UpdateChecker.shared.checkIfDue() }
    }

    /// The Tether-style device card: phone outline, bold name, status pills and three quick
    /// actions. Everything is live off `PhoneStatus`, so it doubles as the at-a-glance header.
    private var deviceCard: some View {
        let s = daemon.status
        let connected = s?.connected == true
        return VStack(spacing: 14) {
            HStack(spacing: 14) {
                PhoneOutlineGlyph(active: connected)
                VStack(alignment: .leading, spacing: 7) {
                    // Fixed size, not minimumScaleFactor: the panel's width can shift a little
                    // between the Messages and Notifications sections, and the name must not
                    // change size when it does. Long names truncate instead.
                    Text(deviceName(s))
                        .font(.system(.body, design: .default, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: 6) {
                        DeviceStatusPill(
                            icon: "wifi",
                            text: s?.wifi == true ? "Wi-Fi" : "Off",
                            tint: s?.wifi == true ? .green : .secondary)
                        DeviceStatusPill(
                            icon: batteryIcon(s),
                            text: s?.battery.map { "\($0)%" } ?? "—",
                            tint: .secondary)
                        DeviceStatusPill(
                            icon: "cellularbars",
                            text: signalWord(s?.cellSignal),
                            tint: .secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 6) {
                if connected {
                    let dndOn = s?.dnd == true
                    quickAction(icon: dndOn ? "moon.fill" : "moon", label: "DND",
                                enabled: true, selected: dndOn) {
                        Task { _ = await daemon.setDnd(!dndOn) }
                    }
                } else if s?.paired == true {
                    quickAction(icon: "link", label: "Connect", enabled: daemon.online && !daemon.busy) {
                        daemon.connect()
                    }
                } else {
                    quickAction(icon: "qrcode", label: "Pair", enabled: daemon.online) {
                        WindowActionBridge.shared.openPairing()
                    }
                }
                quickAction(icon: "play.rectangle", label: "Mirror", enabled: connected) {
                    host.startView(1)
                }
                quickAction(icon: "desktopcomputer", label: "Desktop", enabled: connected) {
                    host.startView(2)
                }
                quickAction(icon: "square.and.arrow.up", label: "Send", enabled: connected) {
                    FileSender.shared.pickAndSend()
                }
                // Messages and Notifications used to sit behind a segmented picker; they are
                // panel switches now, so the same icon row carries them. Tapping the selected
                // one again returns to the Phone panel.
                quickAction(icon: "ellipsis.message", label: "SMS",
                            enabled: true, selected: _section.wrappedValue == 1) {
                    _section.wrappedValue = _section.wrappedValue == 1 ? 0 : 1
                }
                quickAction(icon: "bell", label: "Alerts",
                            enabled: true, selected: _section.wrappedValue == 2) {
                    _section.wrappedValue = _section.wrappedValue == 2 ? 0 : 2
                }
            }

            // Second row, in the same columns as the row above (empty slots keep the
            // alignment): Phone Audio (mini-speakers sink), Cross Control, and storage
            // Mount/Open — mirroring the Phone page buttons.
            HStack(spacing: 6) {
                quickAction(icon: speakerRunning ? "speaker.wave.2.fill" : "speaker.wave.2",
                            label: "Audio", enabled: true, selected: speakerRunning) {
                    Task {
                        daemon.lastMessage = await Task.detached { SpeakerLauncher.toggle() }.value
                        speakerRunning = SpeakerLauncher.isRunning()
                    }
                }
                .help("Play the phone's media audio on this Mac (mini-speakers Bluetooth sink)")
                quickAction(icon: cc.enabled ? "cursorarrow.rays" : "cursorarrow",
                            label: "Cross", enabled: connected, selected: cc.enabled) {
                    cc.setEnabled(!cc.enabled)
                }
                .help("Cross Control: control the phone with this Mac's mouse/keyboard past the right screen edge (needs Accessibility permission)")
                quickAction(icon: filesLive ? "externaldrive.fill" : "externaldrive",
                            label: filesLive ? "Files" : "Mount", enabled: connected, selected: filesLive) {
                    Task { await mountOrOpenFiles() }
                }
                .help(filesLive ? "Open the mounted phone storage in Finder" : "Mount the phone's storage under /Volumes")
                quickAction(icon: displayRunning && displayMode == "mirror" ? "display.fill" : "display",
                            label: "Main", enabled: connected,
                            selected: displayRunning && displayMode == "mirror") {
                    displayMode = "mirror"
                    Task {
                        displayRunning = await daemon.toggleDisplay(mode: "mirror")
                        if displayRunning { displayMode = "mirror" }
                    }
                }
                .help("Main display: show this Mac's main screen on the phone (tap/drag there controls this Mac)")
                quickAction(icon: displayRunning && displayMode == "extend" ? "display.2.fill" : "display.2",
                            label: "Extend", enabled: connected,
                            selected: displayRunning && displayMode == "extend") {
                    displayMode = "extend"
                    Task {
                        displayRunning = await daemon.toggleDisplay(mode: "extend")
                        if displayRunning { displayMode = "extend" }
                    }
                }
                .help("Extend display: a virtual display at the phone's size becomes this Mac's second screen, shown on the phone")
                Color.clear.frame(maxWidth: .infinity)
            }
            .onAppear {
                speakerRunning = SpeakerLauncher.isRunning()
                Task {
                    await refreshFilesStatus()
                    let st = await daemon.displayStatus()
                    displayRunning = st["running"] as? Bool == true
                    if let m = st["mode"] as? String { displayMode = m }
                }
            }
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(.ultraThinMaterial))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous)
            .strokeBorder(Color.white.opacity(0.15)))
    }

    /// Refresh the phone-storage mount state from the daemon (`files_status`).
    @MainActor
    private func refreshFilesStatus() async {
        let r = await daemon.request("files_status")
        filesLive = r["live"] as? Bool == true
        filesVolumes = r["volumes"] as? [String] ?? []
    }

    /// Mount button (panel row 2): open the mounted volume in Finder when live,
    /// otherwise ask the daemon to mount and open it once readable.
    @MainActor
    private func mountOrOpenFiles() async {
        if filesLive, let vol = filesVolumes.first {
            NSWorkspace.shared.open(URL(fileURLWithPath: vol))
            return
        }
        _ = await daemon.request("files_mount")
        for _ in 0..<10 {
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            await refreshFilesStatus()
            if filesLive { break }
        }
        if filesLive, let vol = filesVolumes.first {
            NSWorkspace.shared.open(URL(fileURLWithPath: vol))
        }
    }

    private func quickAction(icon: String, label: String, enabled: Bool,
                             selected: Bool = false,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(selected ? Color.white
                                     : (enabled ? Color.primary : Color.secondary.opacity(0.6)))
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(selected ? Color.accentColor
                                                : Color.primary.opacity(enabled ? 0.08 : 0.04)))
                    .overlay(Circle().strokeBorder(selected ? Color.clear
                                                     : Color.primary.opacity(enabled ? 0.10 : 0.06)))
                Text(label)
                    .font(.caption2)
                    .foregroundStyle(selected ? Color.accentColor
                                     : (enabled ? Color.primary.opacity(0.85) : .secondary))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.45)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func deviceName(_ s: PhoneStatus?) -> String {
        if let name = s?.name, !name.isEmpty { return name }
        if let model = s?.model, !model.isEmpty { return model }
        // Disconnected but still paired: the daemon reports no name then, so fall back to the last
        // one it sent rather than claiming no phone is paired.
        if s?.paired == true,
           let last = UserDefaults.standard.string(forKey: "lastDeviceName"), !last.isEmpty {
            return last
        }
        return "No phone paired"
    }

    private func batteryIcon(_ s: PhoneStatus?) -> String {
        guard let battery = s?.battery else { return "battery.0" }
        if s?.charging == true { return "battery.100.bolt" }
        switch battery {
        case ..<13: return "battery.0"
        case ..<38: return "battery.25"
        case ..<63: return "battery.50"
        case ..<88: return "battery.75"
        default: return "battery.100"
        }
    }

    /// The phone reports 0–5 (None … Excellent); unknown stays "Unknown" like the reference.
    private func signalWord(_ level: Int?) -> String {
        guard let level else { return "Unknown" }
        let words = ["None", "Very weak", "Weak", "Fair", "Good", "Excellent"]
        return words[max(0, min(words.count - 1, level))]
    }

    private var connectionLabel: String {
        guard daemon.online else { return "Daemon offline" }
        guard let s = daemon.status else { return "Connecting…" }
        if s.connected { return "Connected" }
        if s.paired { return "Paired" }
        return "Not paired"
    }

    private var connectionColor: Color {
        if daemon.status?.connected == true { return .green }
        return daemon.online ? .orange : .secondary
    }
}

/// The reference UI's phone outline: a blue rounded rectangle with a notch and a home line.
private struct PhoneOutlineGlyph: View {
    let active: Bool

    var body: some View {
        let color = active ? Color.blue : Color.secondary
        return ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(color, lineWidth: 2.5)
            VStack {
                Capsule().fill(color).frame(width: 8, height: 2.5).padding(.top, 5)
                Spacer()
                Capsule().fill(color).frame(width: 10, height: 2).padding(.bottom, 5)
            }
        }
        .frame(width: 30, height: 50)
        .frame(width: 34, height: 54)
    }
}

/// A compact capsule badge for one device fact (Wi-Fi, battery, mobile signal).
private struct DeviceStatusPill: View {
    let icon: String
    let text: String
    let tint: Color

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(tint)
            Text(text)
                .font(.caption2)
                .fontWeight(.semibold)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Capsule().fill(Color.primary.opacity(0.07)))
    }
}

/// A menu row with the hover highlight the reference popover uses.
private struct MenuRowButton: View {
    let title: String
    let icon: String
    let action: () -> Void
    fileprivate var _hover: State<Bool> = State(initialValue: false)

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 20)
                Text(title)
                    .font(.system(.callout, design: .default, weight: .regular))
                    .foregroundStyle(.primary)
                Spacer()
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(_hover.wrappedValue ? Color.primary.opacity(0.06) : Color.clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { _hover.wrappedValue = $0 }
    }
}

/// The menu panel's Phone section: the running streams and the last action message. Connection
/// and mirror actions live in the device card above; the app list stays in the main window, so the
/// menu bar panel does not turn into a second app launcher.
struct MenuPhoneSection: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }
    fileprivate var _host: ObservedObject<StreamHost> = ObservedObject(wrappedValue: StreamHost.shared)
    private var host: StreamHost { _host.wrappedValue }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let message = daemon.lastMessage, !message.isEmpty {
                Text(message).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }

            if daemon.status?.connected == true {
                WebcamControls()
            }

            ForEach(host.streamList, id: \.sid) { s in
                HStack(spacing: 8) {
                    Image(systemName: "rectangle.inset.bottomleft.filled").foregroundStyle(.secondary)
                    Text(s.title).lineLimit(1)
                    Spacer()
                    Button("Close") { host.closeStream(s.sid) }
                }
                .font(.callout)
            }

            if host.streamList.isEmpty, (daemon.lastMessage ?? "").isEmpty {
                Text(daemon.status?.connected == true
                     ? "No active streams. Use Mirror or Desktop above."
                     : "Connect the phone to start mirroring.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

/// Drives the bundled `smartconnect-webcam` CLI: a session (started here or by the phone's Webcam
/// tile, which the daemon answers) feeds the phone camera into the OBS Virtual Camera; the camera
/// commands are relayed to the phone through the daemon.
final class WebcamController: ObservableObject {
    static let shared = WebcamController()

    @Published private(set) var running = false
    @Published private(set) var available = false
    @Published private(set) var zoom = 0
    @Published private(set) var maxZoom = 8
    /// Android cameraId: 0 = front, 1 = back (reported by `cmd 5` via `webcam-state.json`).
    @Published private(set) var cameraId = 0
    @Published private(set) var torchOn = false
    @Published private(set) var phase = "idle"
    @Published private(set) var fps: Double = 0
    @Published private(set) var decodedSize = ""
    @Published private(set) var frame: NSImage?
    @Published var quality: String = UserDefaults.standard.string(forKey: "webcamQuality") ?? "max" {
        didSet {
            UserDefaults.standard.set(quality, forKey: "webcamQuality")
            Self.saveQualityConfig(quality)
        }
    }
    /// Output mode: `preview` (in-app / pop-out, no OBS needed), `window` (native video window +
    /// in-app preview), or `camera` (OBS Virtual Camera + in-app preview).
    @Published var outputMode: String = UserDefaults.standard.string(forKey: "webcamOutputMode") ?? "preview" {
        didSet {
            UserDefaults.standard.set(outputMode, forKey: "webcamOutputMode")
        }
    }
    @Published var mirrored: Bool = UserDefaults.standard.object(forKey: "webcamMirrored") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(mirrored, forKey: "webcamMirrored")
        }
    }
    @Published var message: String?

    private var timer: Timer?
    private var previewActive = false
    private var previewThreadRunning = false

    private init() {
        if let saved = Self.loadQualityConfig() {
            quality = saved
        }
        refresh()
    }

    var facingLabel: String { cameraId == 1 ? "Back" : "Front" }

    /// Resolves `smartconnect-webcam` from the app bundle first, then `$PATH`.
    /// Returns `nil` when the optional helper was not built (GStreamer missing at build time).
    private var binaryURL: URL? {
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/smartconnect-webcam")
        if FileManager.default.isExecutableFile(atPath: bundled.path) {
            return bundled
        }
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin"
        for dir in pathEnv.split(separator: ":") {
            let candidate = URL(fileURLWithPath: String(dir)).appendingPathComponent("smartconnect-webcam")
            if FileManager.default.isExecutableFile(atPath: candidate.path) {
                return candidate
            }
        }
        return nil
    }

    static let missingBinaryHint =
        "smartconnect-webcam is not built. Install the GStreamer development .pkg (gstreamer-1.0-devel-*.pkg) or brew install gstreamer libnice-gstreamer, then rebuild."

    private static var runtimeDir: URL {
        let tmp = ProcessInfo.processInfo.environment["TMPDIR"] ?? NSTemporaryDirectory()
        return URL(fileURLWithPath: tmp).appendingPathComponent("smartconnect")
    }

    /// Same file the helper locks (`$TMPDIR/smartconnect/smartconnect-webcam.lock`).
    private var lockPath: String {
        Self.runtimeDir.appendingPathComponent("smartconnect-webcam.lock").path
    }

    private var statePath: URL {
        Self.runtimeDir.appendingPathComponent("webcam-state.json")
    }

    private static var previewSocketPath: String {
        runtimeDir.appendingPathComponent("webcam-preview.sock").path
    }

    private static var configPath: URL {
        Paths.appSupport.appendingPathComponent("webcam.json")
    }

    private static func loadQualityConfig() -> String? {
        guard let data = try? Data(contentsOf: configPath),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let q = obj["quality"] as? String else { return nil }
        return ["low", "medium", "high", "max"].contains(q) ? q : nil
    }

    private static func saveQualityConfig(_ q: String) {
        try? FileManager.default.createDirectory(at: Paths.appSupport, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: ["quality": q], options: [.prettyPrinted]) {
            try? data.write(to: configPath, options: .atomic)
        }
    }

    func startPolling() {
        refresh()
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    func stopPolling() {
        timer?.invalidate()
        timer = nil
    }

    /// Starts reading length-prefixed JPEG frames from `webcam-preview.sock` while a session runs.
    private func ensurePreviewReader() {
        previewActive = true
        guard !previewThreadRunning else { return }
        previewThreadRunning = true
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            self?.previewLoop()
        }
    }

    private func stopPreviewReader() {
        previewActive = false
    }

    private func previewLoop() {
        var framesReceived = 0
        defer {
            DispatchQueue.main.async {
                self.previewThreadRunning = false
            }
        }
        NSLog("SmartConnect: webcam preview loop starting, socket=%@", Self.previewSocketPath as NSString)
        while previewActive {
            guard let fd = UnixSocket.connect(path: Self.previewSocketPath, timeout: 0) else {
                Thread.sleep(forTimeInterval: 0.25)
                continue
            }
            NSLog("SmartConnect: webcam preview connected to socket")
            while previewActive {
                guard let lenBytes = Self.readExact(fd: fd, count: 4) else {
                    NSLog("SmartConnect: webcam preview read length failed (peer closed?)")
                    break
                }
                let len = lenBytes.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                guard len > 0 && len < 8_000_000,
                      let jpeg = Self.readExact(fd: fd, count: Int(len)) else {
                    if len == 0 || len >= 8_000_000 { break }
                    continue
                }
                framesReceived += 1
                if framesReceived % 30 == 1 {
                    NSLog("SmartConnect: webcam preview frame #%d, %d bytes", framesReceived, len)
                }
                guard let image = NSImage(data: Data(jpeg)) else {
                    NSLog("SmartConnect: webcam preview NSImage(data:) failed for %d-byte JPEG", len)
                    continue
                }
                DispatchQueue.main.async {
                    self.frame = image
                }
            }
            close(fd)
            NSLog("SmartConnect: webcam preview socket closed (frames=%d)", framesReceived)
            if previewActive {
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
        NSLog("SmartConnect: webcam preview loop exiting")
    }

    /// Reads exactly `count` bytes from `fd`. Retries on `EINTR` / `EAGAIN` / `EWOULDBLOCK`
    /// (the unix socket inherits non-blocking from the listener) with a bounded deadline so a
    /// genuinely closed peer still surfaces as `nil`.
    private static func readExact(fd: Int32, count: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: count)
        var off = 0
        // 5 s wall-clock deadline for the whole read; the phone sends ~30 fps so each
        // length+frame should arrive well within that.
        let deadline = DispatchTime.now() + .seconds(5)
        while off < count {
            let n = buf.withUnsafeMutableBytes { raw in
                Darwin.read(fd, raw.baseAddress!.advanced(by: off), count - off)
            }
            if n > 0 {
                off += n
                continue
            }
            if n < 0 {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK {
                    if DispatchTime.now() >= deadline { return nil }
                    Thread.sleep(forTimeInterval: 0.01)
                    continue
                }
                return nil
            }
            // n == 0: peer closed the socket.
            return nil
        }
        return buf
    }

    /// A running session holds an exclusive flock on the lock file.
    func refresh() {
        let hasBin = binaryURL != nil
        if hasBin != available {
            available = hasBin
        }
        if !hasBin {
            if message == nil { message = Self.missingBinaryHint }
            if running { resetStoppedState() }
            return
        } else if message == Self.missingBinaryHint {
            message = nil
        }

        let fd = open(lockPath, O_RDONLY)
        var held = false
        if fd >= 0 {
            held = flock(fd, LOCK_SH | LOCK_NB) != 0
            close(fd)
        }
        if held != running {
            running = held
            if held {
                phase = "starting"
                ensurePreviewReader()
            } else {
                resetStoppedState()
            }
        } else if held {
            ensurePreviewReader()
        }
        readStateFile(running: held)
    }

    private func resetStoppedState() {
        running = false
        zoom = 0
        torchOn = false
        fps = 0
        decodedSize = ""
        phase = "idle"
        frame = nil
        stopPreviewReader()
    }

    private func readStateFile(running: Bool) {
        guard let data = try? Data(contentsOf: statePath),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        if running {
            if let p = obj["phase"] as? String { phase = p }
            if let cid = (obj["cameraId"] as? NSNumber)?.intValue { cameraId = cid }
            if let t = obj["torchOn"] as? Bool { torchOn = t }
            if let z = (obj["zoom"] as? NSNumber)?.intValue { zoom = z }
            if let zm = (obj["zoomMax"] as? NSNumber)?.intValue, zm > 0 { maxZoom = zm }
            if let f = (obj["fps"] as? NSNumber)?.doubleValue { fps = f }
            if let sz = obj["size"] as? String { decodedSize = sz }
            if let err = obj["error"] as? String, !err.isEmpty {
                message = err
            }
        } else if let err = obj["error"] as? String, !err.isEmpty, phase == "idle" {
            // Keep last session error visible until the user retries.
            if message == nil || message == "Asking the phone to start its camera…" {
                message = err
            }
        }
    }

    @MainActor
    func start(output: String? = nil, quality: String? = nil) {
        guard binaryURL != nil else {
            available = false
            message = Self.missingBinaryHint
            return
        }
        if DaemonClient.shared.status?.connected != true {
            message = "Connect your phone first to start its camera."
            return
        }
        if let output { outputMode = output }
        if let quality { self.quality = quality }
        frame = nil
        phase = "requested"
        message = "Asking the phone to start its camera…"
        // --preview tells smartconnect-webcam to also stream MJPEG frames to the in-app
        // preview socket. Always pass it for any output mode that can show an in-app preview
        // (preview / camera / window / auto). "auto" may resolve to V4l2 or PipeWire, both of
        // which benefit from the tee'd preview branch.
        var args = ["--start", "--output", outputMode, "--quality", self.quality]
        if outputMode == "preview" || outputMode == "camera"
            || outputMode == "window" || outputMode == "auto"
        {
            args.append("--preview")
        }
        NSLog("SmartConnect: webcam start args=%@ binary=%@ previewSocket=%@", args.joined(separator: " ") as NSString, binaryURL?.path ?? "nil" as NSString, Self.previewSocketPath as NSString)
        ensurePreviewReader()
        run(args, wait: false)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.refresh() }
    }

    func stop() {
        stopPreviewReader()
        run(["--stop"]) { _ in
            self.message = nil
            self.resetStoppedState()
        }
    }

    func switchCamera() {
        run(["--switch-camera"])
        zoom = 0 // the phone resets zoom when it switches
        cameraId = cameraId == 0 ? 1 : 0
    }

    func setCamera(_ targetId: Int) {
        guard running else {
            cameraId = targetId
            return
        }
        if cameraId != targetId {
            switchCamera()
        }
    }

    func toggleTorch() {
        run(["--torch"])
        torchOn.toggle()
    }

    func setZoom(_ level: Int) {
        zoom = min(max(level, 0), maxZoom)
        run(["--zoom", String(zoom)])
    }

    private func run(_ args: [String], wait: Bool = true, done: ((Int32) -> Void)? = nil) {
        guard let url = binaryURL else {
            available = false
            message = Self.missingBinaryHint
            done?(1)
            return
        }
        let p = Process()
        p.executableURL = url
        p.arguments = args
        // Same log as sessions the daemon starts for the phone's tile.
        let logDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/SmartConnect")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let log = logDir.appendingPathComponent("smartconnect-webcam.log")
        if !FileManager.default.fileExists(atPath: log.path) {
            FileManager.default.createFile(atPath: log.path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: log) {
            handle.seekToEndOfFile()
            p.standardOutput = handle
            p.standardError = handle
        }
        p.terminationHandler = { proc in
            DispatchQueue.main.async {
                if wait && proc.terminationStatus != 0 { self.message = "Webcam command failed (\(args.joined(separator: " ")))" }
                if !wait && proc.terminationStatus != 0 {
                    self.readStateFile(running: false)
                    if self.message == "Asking the phone to start its camera…" || self.message == nil {
                        self.message = "Webcam failed to start — check smartconnect-webcam.log."
                    }
                }
                if !wait && proc.terminationStatus == 0 { self.message = nil }
                done?(proc.terminationStatus)
                self.refresh()
            }
        }
        do { try p.run() } catch { message = "Can't run smartconnect-webcam: \(error.localizedDescription)" }
    }
}

// MARK: - Cast to TV (external MirrorCast launch)

/// "Cast to TV": macOS has no Miracast sender API, so — like the Linux project's
/// gnome-network-displays launcher — this opens the external MirrorCast app
/// (DLNA/UPnP screen mirroring to smart TVs), which the user installs separately.
/// Its PolyForm Noncommercial license keeps it out of this MIT bundle, so it is
/// launched, never copied in. `$SMARTCONNECT_CAST_BIN` overrides the app/binary path.
enum CastLauncher {
    static let bundleID = "design.greenstein.mirrorcast"
    static let downloadURL = "https://github.com/greensteindesign/mirrorcast-macos/releases/latest"

    static var runningApp: NSRunningApplication? {
        NSWorkspace.shared.runningApplications.first { $0.bundleIdentifier == bundleID }
    }

    static var isRunning: Bool { runningApp != nil }

    /// `$SMARTCONNECT_CAST_BIN`, else MirrorCast.app in /Applications or
    /// ~/Applications, else a `MirrorCast` executable on `$PATH`.
    static func resolve() -> URL? {
        if let env = ProcessInfo.processInfo.environment["SMARTCONNECT_CAST_BIN"], !env.isEmpty {
            let url = URL(fileURLWithPath: env)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        for dir in ["/Applications", NSHomeDirectory() + "/Applications"] {
            let url = URL(fileURLWithPath: dir).appendingPathComponent("MirrorCast.app")
            if FileManager.default.isExecutableFile(atPath: url.appendingPathComponent("Contents/MacOS/MirrorCast").path) {
                return url
            }
        }
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin"
        for dir in pathEnv.split(separator: ":") {
            let url = URL(fileURLWithPath: String(dir)).appendingPathComponent("MirrorCast")
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    /// Launches MirrorCast if stopped, quits it if running. Returns a status line for the UI.
    @MainActor
    static func toggle() -> String {
        if let app = runningApp {
            app.terminate()
            return "MirrorCast stopped."
        }
        guard let url = resolve() else {
            return "MirrorCast is not installed. Install it from \(downloadURL) (or set SMARTCONNECT_CAST_BIN), then try again."
        }
        if url.pathExtension == "app" {
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                if let error {
                    NSLog("SmartConnect: Cast to TV: launch failed: %@", error.localizedDescription as NSString)
                }
            }
            return "MirrorCast launched — pick your TV in its menu-bar menu."
        }
        let p = Process()
        p.executableURL = url
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            return "MirrorCast launched — pick your TV in its menu-bar menu."
        } catch {
            return "Couldn't launch \(url.path): \(error.localizedDescription)"
        }
    }
}

// MARK: - Phone audio to this Mac (external mini-speakers launch)
//
// macOS cannot be a Bluetooth A2DP sink, and Smart Connect's phone-audio handshake
// was never captured, so media audio cannot ride the Smart Connect stream today.
// The external mini-speakers daemon (github.com/nathanblatter/mini-speakers, MIT)
// turns this Mac into an A2DP sink speaker instead: after its one-time
// `enable-bt-sink.sh` (sudo; disables this Mac's own Bluetooth audio output while
// active), Android can select the Mac as its media output. Like Cast to TV, the
// binary is launched, never copied in as source: `$SMARTCONNECT_SPEAKER_BIN`,
// else ~/mini-speakers/bt_a2dp_sink, else `bt_a2dp_sink` on `$PATH`.
enum SpeakerLauncher {
    /// `$SMARTCONNECT_SPEAKER_BIN`, else the copy bundled in this app (built when the
    /// build machine had ffmpeg), else the usual clone locations, else `$PATH`.
    static func resolve() -> URL? {
        if let env = ProcessInfo.processInfo.environment["SMARTCONNECT_SPEAKER_BIN"], !env.isEmpty {
            let url = URL(fileURLWithPath: env)
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/MacOS/bt_a2dp_sink")
        if FileManager.default.isExecutableFile(atPath: bundled.path) { return bundled }
        let home = NSHomeDirectory()
        for candidate in ["\(home)/mini-speakers/bt_a2dp_sink", "/usr/local/bin/bt_a2dp_sink", "/opt/homebrew/bin/bt_a2dp_sink"] {
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate)
            }
        }
        let pathEnv = ProcessInfo.processInfo.environment["PATH"] ?? "/usr/local/bin:/opt/homebrew/bin:/usr/bin:/bin"
        for dir in pathEnv.split(separator: ":") {
            let url = URL(fileURLWithPath: String(dir)).appendingPathComponent("bt_a2dp_sink")
            if FileManager.default.isExecutableFile(atPath: url.path) { return url }
        }
        return nil
    }

    /// PID of the sink instance this app launched (ours), or -1 when none.
    private static var ourPid: Int32 = -1
    private static let pidLock = NSLock()

    private static func setOurPid(_ pid: Int32) {
        pidLock.lock()
        ourPid = pid
        pidLock.unlock()
    }

    private static func getOurPid() -> Int32 {
        pidLock.lock()
        defer { pidLock.unlock() }
        return ourPid
    }

    /// PIDs of every running sink process (ours or manually started), matched by
    /// executable name, not full path: a sink started manually from a terminal
    /// (`./bt_a2dp_sink`) must count too — a second instance would fail to publish
    /// its SDP record (PSM 0x0019 already claimed) and exit.
    static func runningPids() -> [Int32] {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        p.arguments = ["-f", "bt_a2dp_sink"]
        let out = Pipe()
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        do {
            try p.run()
            p.waitUntilExit()
            let data = out.fileHandleForReading.readDataToEndOfFile()
            let text = String(data: data, encoding: .utf8) ?? ""
            return text.split(whereSeparator: { $0.isNewline }).compactMap { Int32($0) }
        } catch {
            return []
        }
    }

    static func isRunning() -> Bool { !runningPids().isEmpty }

    private static func pkillSink(sig: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = [sig, "-f", "bt_a2dp_sink"]
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try? p.run()
        p.waitUntilExit()
    }

    /// Toggles the sink with a single-instance guarantee: ON always ends with exactly
    /// our instance running (a manually-started instance is stopped first, gracefully
    /// with SIGTERM so it removes its SDP records; SIGKILL only as a last resort),
    /// OFF stops everything sink-shaped. Returns a status line for the UI.
    /// Synchronous (launches + a short settle check) — call off the main actor.
    static func toggle() -> String {
        let pids = runningPids()
        let ours = getOurPid()
        if ours > 0, pids.contains(ours) {
            pkillSink(sig: "-TERM")
            setOurPid(-1)
            return "Phone audio sink stopped (this Mac's Bluetooth audio output is still disabled until you run mini-speakers' disable-bt-sink.sh)."
        }
        var replacedForeign = false
        if !pids.isEmpty {
            replacedForeign = true
            pkillSink(sig: "-TERM")
            for _ in 0..<20 {
                if runningPids().isEmpty { break }
                Thread.sleep(forTimeInterval: 0.2)
            }
            if !runningPids().isEmpty {
                // Last resort only: SIGKILL can orphan the SDP record in bluetoothd
                // (the next publish then fails until enable-bt-sink.sh re-runs).
                pkillSink(sig: "-KILL")
                for _ in 0..<10 {
                    if runningPids().isEmpty { break }
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }
        }
        guard let bin = resolve() else {
            return "mini-speakers sink not found. Clone https://github.com/nathanblatter/mini-speakers, run `make`, run `./enable-bt-sink.sh` once (sudo), then try again — or set SMARTCONNECT_SPEAKER_BIN."
        }
        let logDir = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Logs/SmartConnect")
        try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
        let logURL = logDir.appendingPathComponent("bt-a2dp-sink.log")
        // `FileHandle(forWritingTo:)` does not create the file — first use would fail here.
        if !FileManager.default.fileExists(atPath: logURL.path) {
            FileManager.default.createFile(atPath: logURL.path, contents: nil, attributes: nil)
        }
        guard let log = try? FileHandle(forWritingTo: logURL) else {
            return "Couldn't open \(logURL.path) for the sink log."
        }
        log.seekToEndOfFile()
        let p = Process()
        p.executableURL = bin
        p.standardOutput = log
        p.standardError = log
        do {
            try p.run()
        } catch {
            return "Couldn't launch \(bin.path): \(error.localizedDescription)"
        }
        setOurPid(p.processIdentifier)
        Thread.sleep(forTimeInterval: 1.2)
        if isRunning() {
            let prefix = replacedForeign ? "Replaced the manually-started sink. " : ""
            return "\(prefix)Phone audio sink running — on the phone, connect to this Mac in Bluetooth settings and select it as media output. (This Mac's own Bluetooth audio output is disabled while the sink runs.)"
        }
        setOurPid(-1)
        return "The sink exited immediately — see ~/Library/Logs/SmartConnect/bt-a2dp-sink.log (did the one-time enable-bt-sink.sh run? is ffmpeg installed — brew install ffmpeg?)."
    }
}

// MARK: - Cross Control (in-app, edge-triggered pointer/keyboard sharing)
//
// Runs in this process (not the `smartconnect-mac-helper` binary): the Accessibility
// trust a CGEventTap needs is keyed to the signed identity that makes the tap, and a
// grant for SmartConnect.app does not cover the separately-signed helper binary —
// the helper-spawned version died instantly with "permission required" even after the
// user granted SmartConnect. Hosting the tap here makes the app's own grant apply.
//
// Session/input logic mirrors the Linux client's backend-independent core
// (svc 26 session, svc 16 absolute input, overshoot exit, release-before-leave);
// see docs/protocol/cross-control.md and .notes/cross-control-macos.md.

/// macOS virtual keycode (USB HID usage) → (set-1 scancode, svc 16 flags).
private let ccAppKeyMap: [UInt16: (Int64, Int64)] = [
    0: (0x1E, 0), 11: (0x30, 0), 8: (0x2E, 0), 2: (0x20, 0), 14: (0x12, 0), 3: (0x21, 0),
    5: (0x22, 0), 4: (0x23, 0), 38: (0x24, 0), 40: (0x25, 0), 37: (0x26, 0), 46: (0x32, 0),
    45: (0x31, 0), 31: (0x18, 0), 35: (0x19, 0), 12: (0x10, 0), 15: (0x13, 0), 1: (0x1F, 0),
    17: (0x14, 0), 32: (0x16, 0), 34: (0x17, 0), 9: (0x2F, 0), 13: (0x11, 0), 7: (0x2D, 0),
    16: (0x15, 0), 6: (0x2C, 0),
    18: (0x02, 0), 19: (0x03, 0), 20: (0x04, 0), 21: (0x05, 0), 23: (0x06, 0), 22: (0x07, 0),
    26: (0x08, 0), 28: (0x09, 0), 25: (0x0A, 0), 29: (0x0B, 0), 27: (0x0C, 0), 24: (0x0D, 0),
    33: (0x1A, 0), 30: (0x1B, 0), 41: (0x27, 0), 39: (0x28, 0), 50: (0x29, 0), 43: (0x33, 0),
    47: (0x34, 0), 44: (0x35, 0), 42: (0x2B, 0),
    51: (0x0E, 0), 53: (0x01, 0), 36: (0x1C, 0), 48: (0x0F, 0), 49: (0x39, 0), 57: (0x3A, 0),
    59: (0x1D, 0), 62: (0x1D, 0x100), 58: (0x38, 0), 61: (0x38, 0x100),
    56: (0x2A, 0), 60: (0x36, 0), 55: (0x5B, 0x100), 54: (0x5C, 0x100),
    122: (0x3B, 0), 120: (0x3C, 0), 99: (0x3D, 0), 118: (0x3E, 0), 96: (0x3F, 0), 97: (0x40, 0),
    98: (0x41, 0), 100: (0x42, 0), 101: (0x43, 0), 109: (0x44, 0), 103: (0x57, 0), 111: (0x58, 0),
    123: (0x4B, 0x100), 124: (0x4D, 0x100), 125: (0x50, 0x100), 126: (0x48, 0x100),
    115: (0x47, 0x100), 119: (0x4F, 0x100), 116: (0x49, 0x100), 121: (0x51, 0x100),
    117: (0x53, 0x100),
    76: (0x1C, 0x100), 75: (0x35, 0x100), 67: (0x37, 0), 78: (0x4A, 0), 69: (0x4E, 0),
    72: (24, 0x1000), 74: (25, 0x1000), 71: (164, 0x1000),
]

private enum CCAppSession {
    case idle
    case requesting(Date)
    case connected
}

final class CrossControlController: ObservableObject {
    static let shared = CrossControlController()

    /// The user's toggle (Phone page switch, or the phone's tile tap turning it on).
    @Published private(set) var enabled = false
    /// One-line state for the Phone page ("Waiting for the phone…", "On the phone", …).
    @Published private(set) var statusText = ""
    @Published private(set) var accessibilityTrusted = false

    private var started = false
    private var session: CCAppSession = .idle
    private var cid: Int64 = Int64(getpid() % 1000) * 100
    private var phoneW = 1080.0
    private var phoneH = 2400.0
    private var pendingEnter = false
    private var edgePos = 0.5
    private var captured = false
    private var vx = 0.0
    private var vy = 0.0
    private var overshoot = 0.0
    private var moveDirty = false
    private var lastMove = Date()
    private var heldKeys = Set<Int64>()
    private var heldMacCodes = Set<UInt16>()
    private var heldButtons = Set<Int64>()
    private var scrollAcc = 0.0
    private var cooldownUntil = Date()
    private var cursorHidden = false
    private var anchor = CGPoint.zero
    private var entryPoint = CGPoint.zero

    let edge = "right" // the phone sits past the main screen's right edge
    let gain = 1.6
    let exitPx = 12.0

    var tap: CFMachPort?
    var tickSource: DispatchSourceTimer?
    private var watchFd: Int32 = -1
    private var cmdFd: Int32 = -1
    private let writeLock = NSLock()

    private var screenW: Double { Double(CGDisplayBounds(CGMainDisplayID()).width) }
    private var screenH: Double { Double(CGDisplayBounds(CGMainDisplayID()).height) }

    private init() {}

    // MARK: lifecycle

    func start() {
        guard !started else { return }
        started = true
        _ = refreshTrust(prompt: false)
        connectWatch()
        let tick = DispatchSource.makeTimerSource(queue: .main)
        tick.schedule(deadline: .now() + 0.05, repeating: 0.05)
        tick.setEventHandler { [weak self] in self?.tick() }
        tick.resume()
        tickSource = tick
    }

    func setEnabled(_ on: Bool) {
        if on {
            guard refreshTrust(prompt: true) else {
                enabled = false
                statusText = "Accessibility permission needed — grant it in Settings, then turn Cross Control on again."
                return
            }
            enabled = true
            ensureTap()
            if case .idle = session {
                requestControl()
                statusText = "Asking the phone…"
            } else {
                statusText = statusText.isEmpty ? "Ready — push the pointer into the right screen edge." : statusText
            }
        } else {
            enabled = false
            stopSession()
            statusText = ""
        }
    }

    func refreshTrust(prompt: Bool) -> Bool {
        let trusted = AXIsProcessTrustedWithOptions(
            prompt ? [kAXTrustedCheckOptionPrompt.takeRetainedValue() as String: true] as CFDictionary : nil)
        DispatchQueue.main.async { self.accessibilityTrusted = trusted }
        return trusted
    }

    func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
        _ = refreshTrust(prompt: true)
    }

    private func stopSession() {
        if captured { leave(reason: "toggle off") }
        pendingEnter = false
        if case .idle = session {} else {
            sendSvc(26, ["ver": "1", "cmd": 5, "cid": cid])
            sendSvc(25, ["ver": "1", "cmd": 1, "cap": ["26": 1]])
            session = .idle
        }
    }

    // MARK: daemon socket (watch + send, like the webcam helper)

    private func connectWatch() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            while true {
                if let fd = UnixSocket.connect(path: Paths.controlSocket, timeout: 0) {
                    self.watchFd = fd
                    _ = UnixSocket.writeLine("{\"cmd\":\"watch\",\"services\":[26,16,25]}", to: fd)
                    if self.cmdFd < 0 {
                        self.cmdFd = UnixSocket.connect(path: Paths.controlSocket) ?? -1
                        if self.cmdFd >= 0 { self.drainCmdReplies(fd: self.cmdFd) }
                    }
                    NSLog("SmartConnect: cross control: watching svc 26")
                    while let line = UnixSocket.readLine(from: fd) {
                        guard let data = line.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { continue }
                        DispatchQueue.main.async { self.onDaemonLine(obj) }
                    }
                    close(fd)
                    self.watchFd = -1
                    DispatchQueue.main.async {
                        if case .connected = self.session { self.statusText = "Daemon disconnected." }
                        self.session = .idle
                        self.pendingEnter = false
                        if self.captured { self.leave(reason: "daemon gone") }
                    }
                }
                Thread.sleep(forTimeInterval: 1.5)
            }
        }
    }

    private func drainCmdReplies(fd: Int32) {
        Thread.detachNewThread {
            while let line = UnixSocket.readLine(from: fd) {
                if line.contains("\"ok\":false") {
                    NSLog("SmartConnect: cross control: daemon: %@", line as NSString)
                }
            }
        }
    }

    private func sendSvc(_ service: Int, _ data: [String: Any]) {
        guard let payload = try? JSONSerialization.data(withJSONObject: ["cmd": "send", "service": service, "data": data]),
              let line = String(data: payload, encoding: .utf8) else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        guard cmdFd >= 0 else { return }
        _ = UnixSocket.writeLine(line, to: cmdFd)
    }

    private func inputSvc16(cmd: Int, data: [String: Any]) {
        sendSvc(16, ["cmd": cmd, "data": data, "messageId": 0, "instanceId": 0])
    }

    // MARK: svc 26 session

    private func requestControl() {
        cid += 1
        session = .requesting(Date())
        NSLog("SmartConnect: cross control: svc26 -> cmd 1 cid %lld", cid)
        sendSvc(26, ["ver": "1", "cmd": 1, "cid": cid, "code": 0, "trigger": 1, "controller": true])
    }

    private func onDaemonLine(_ msg: [String: Any]) {
        guard (msg["service"] as? NSNumber)?.intValue == 26 else { return }
        var data = msg["data"] as? [String: Any] ?? [:]
        if let s = msg["data"] as? String, let d = s.data(using: .utf8),
           let parsed = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            data = parsed
        }
        let cmd = (data["cmd"] as? NSNumber)?.intValue ?? -1
        func int(_ k: String) -> Int { (data[k] as? NSNumber)?.intValue ?? 0 }
        switch cmd {
        case 0:
            // The phone's tile tap: turn on (like the Windows app toggle) and answer.
            if enabled {
                if case .idle = session { requestControl() }
            } else {
                setEnabled(true)
            }
        case 2:
            if int("code") == 1 {
                phoneW = Double(max(1, int("width")))
                phoneH = Double(max(1, int("height")))
                session = .connected
                statusText = "On the phone — push back past the left edge or press Ctrl+Alt+Esc to return."
                NSLog("SmartConnect: cross control: accepted %dx%d", int("width"), int("height"))
                sendSvc(25, ["ver": "1", "cmd": 1, "cap": ["26": 9]])
                if pendingEnter {
                    pendingEnter = false
                    enter()
                }
            } else {
                NSLog("SmartConnect: cross control: DENIED by phone (code %d)", int("code"))
                session = .idle
                pendingEnter = false
                enabled = false
                cooldownUntil = Date().addingTimeInterval(3)
                statusText = "The phone declined (code \(int("code"))). Allow Cross Control on the phone, then try again."
            }
        case 5:
            sendSvc(26, ["ver": "1", "cmd": 6, "cid": int("cid")])
            session = .idle
            pendingEnter = false
            if captured { leave(reason: "phone disconnect") }
            enabled = false
            statusText = "Ended by the phone."
        case 6:
            session = .idle
            pendingEnter = false
            if captured { leave(reason: "disconnect ack") }
            enabled = false
            statusText = ""
        case 7:
            let w = Double(max(1, int("width")))
            let h = Double(max(1, int("height")))
            vx = vx / phoneW * w
            vy = vy / phoneH * h
            phoneW = w
            phoneH = h
        default:
            break
        }
    }

    // MARK: capture state

    private func clampCursor() {
        vx = min(max(0, vx), max(0, phoneW - 1))
        vy = min(max(0, vy), max(0, phoneH - 1))
    }

    private func enter() {
        guard !captured else { return }
        switch edge {
        case "left": vx = phoneW - 1; vy = edgePos * phoneH
        case "bottom": vx = edgePos * phoneW; vy = 0
        case "top": vx = edgePos * phoneW; vy = phoneH - 1
        default: vx = 0; vy = edgePos * phoneH // right
        }
        clampCursor()
        overshoot = 0
        captured = true
        switch edge {
        case "left": anchor = CGPoint(x: 2, y: entryPoint.y)
        case "bottom": anchor = CGPoint(x: entryPoint.x, y: max(0, screenH - 3))
        case "top": anchor = CGPoint(x: entryPoint.x, y: 2)
        default: anchor = CGPoint(x: max(0, screenW - 3), y: entryPoint.y)
        }
        if !cursorHidden {
            CGDisplayHideCursor(CGMainDisplayID())
            cursorHidden = true
        }
        CGWarpMouseCursorPosition(anchor)
        statusText = "On the phone — push back past the left edge or press Ctrl+Alt+Esc to return."
        NSLog("SmartConnect: cross control: -> phone at (%lld,%lld)", Int64(vx), Int64(vy))
        sendSvc(26, ["ver": "1", "cmd": 4, "show": true])
        moveDirty = true
        flushMove(force: true)
    }

    @discardableResult
    private func leave(reason: String) -> Bool {
        guard captured else { return false }
        captured = false
        flushMove(force: true)
        releaseAll()
        sendSvc(26, ["ver": "1", "cmd": 4, "show": false])
        if cursorHidden {
            CGDisplayShowCursor(CGMainDisplayID())
            cursorHidden = false
        }
        let frac = vy / max(1, phoneH)
        let point: CGPoint
        switch edge {
        case "left": point = CGPoint(x: 2, y: min(max(0, frac * screenH), screenH - 1))
        case "bottom": point = CGPoint(x: min(max(0, vx / max(1, phoneW) * screenW), screenW - 1), y: max(0, screenH - 3))
        case "top": point = CGPoint(x: min(max(0, vx / max(1, phoneW) * screenW), screenW - 1), y: 2)
        default: point = CGPoint(x: max(0, screenW - 3), y: min(max(0, frac * screenH), screenH - 1))
        }
        CGWarpMouseCursorPosition(point)
        cooldownUntil = Date().addingTimeInterval(0.35)
        statusText = "Ready — push the pointer into the right screen edge."
        NSLog("SmartConnect: cross control: <- PC (%@)", reason as NSString)
        return true
    }

    private func releaseAll() {
        let x = Int64(vx), y = Int64(vy)
        for encoded in heldKeys {
            inputSvc16(cmd: 3, data: ["displayId": 0, "flags": encoded % 10000, "key": encoded / 10000, "down": false, "metaState": 0])
        }
        heldKeys.removeAll()
        heldMacCodes.removeAll()
        for b in heldButtons {
            inputSvc16(cmd: 5, data: ["displayId": 0, "key": b, "x": x, "y": y, "down": false])
        }
        heldButtons.removeAll()
    }

    private func onRelative(dx: Double, dy: Double) -> Bool {
        guard captured, dx != 0 || dy != 0 else { return false }
        let nx = vx + dx * gain, ny = vy + dy * gain
        let back: Double
        switch edge {
        case "left": back = nx - (phoneW - 1)
        case "bottom": back = -ny
        case "top": back = ny - (phoneH - 1)
        default: back = -nx // right
        }
        if back > 0 { overshoot += back } else { overshoot = 0 }
        vx = nx
        vy = ny
        clampCursor()
        moveDirty = true
        return overshoot > exitPx && heldButtons.isEmpty
    }

    private func flushMove(force: Bool) {
        guard moveDirty, force || Date().timeIntervalSince(lastMove) >= 0.008 else { return }
        moveDirty = false
        lastMove = Date()
        inputSvc16(cmd: 4, data: ["displayId": 0, "x": Int64(vx), "y": Int64(vy)])
    }

    private func onButton(svcKey: Int64, pressed: Bool) {
        guard captured else { return }
        flushMove(force: true)
        if pressed { heldButtons.insert(svcKey) } else { heldButtons.remove(svcKey) }
        inputSvc16(cmd: 5, data: ["displayId": 0, "key": svcKey, "x": Int64(vx), "y": Int64(vy), "down": pressed])
    }

    private func onScroll(notches: Double) {
        guard captured else { return }
        scrollAcc += notches
        let n = scrollAcc.rounded(.towardZero)
        scrollAcc -= n
        if n == 0 { return }
        for _ in 0..<Int(abs(n)) {
            inputSvc16(cmd: 5, data: ["displayId": 0, "key": 4, "x": Int64(vx), "y": Int64(vy), "down": n > 0])
        }
    }

    private func onKey(macCode: UInt16, pressed: Bool) -> Bool {
        guard captured else { return false }
        if pressed { heldMacCodes.insert(macCode) } else { heldMacCodes.remove(macCode) }
        let h = heldMacCodes
        if pressed && macCode == 53 && (h.contains(59) || h.contains(62)) && (h.contains(58) || h.contains(61)) {
            return true
        }
        guard let (key, flags) = ccAppKeyMap[macCode] else { return false }
        let encoded = key * 10000 + flags
        if pressed {
            heldKeys.insert(encoded)
        } else if heldKeys.remove(encoded) == nil {
            return false
        }
        inputSvc16(cmd: 3, data: ["displayId": 0, "flags": flags, "key": key, "down": pressed, "metaState": 0])
        return false
    }

    private func tick() {
        if case let .requesting(since) = session, Date().timeIntervalSince(since) > 4 {
            NSLog("SmartConnect: cross control: no svc26 cmd 2 reply within 4 s")
            session = .idle
            pendingEnter = false
            cooldownUntil = Date().addingTimeInterval(2)
            if enabled { statusText = "The phone did not answer — is it connected and unlocked?" }
        }
        flushMove(force: false)
    }

    // MARK: edge hit + event tap

    private func edgeHit(location: CGPoint, dx: Double, dy: Double) -> Bool {
        guard !captured, Date() >= cooldownUntil else { return false }
        let along: Double
        switch edge {
        case "left":
            guard location.x <= 1, dx < 0 else { return false }
            along = Double(location.y / max(1, screenH))
        case "bottom":
            guard location.y >= screenH - 2, dy > 0 else { return false }
            along = Double(location.x / max(1, screenW))
        case "top":
            guard location.y <= 1, dy < 0 else { return false }
            along = Double(location.x / max(1, screenW))
        default: // right
            guard location.x >= screenW - 2, dx > 0 else { return false }
            along = Double(location.y / max(1, screenH))
        }
        edgePos = min(1, max(0, along))
        entryPoint = location
        switch session {
        case .connected:
            enter()
        case .requesting:
            pendingEnter = true
        case .idle:
            pendingEnter = true
            requestControl()
        }
        return true
    }

    private func ensureTap() {
        guard tap == nil else {
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return
        }
        var mask: CGEventMask = 0
        for t in [CGEventType.mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                  .otherMouseDown, .otherMouseUp, .scrollWheel, .keyDown, .keyUp, .flagsChanged] {
            mask |= CGEventMask(1) << CGEventMask(t.rawValue)
        }
        guard let newTap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                             options: .defaultTap, eventsOfInterest: mask,
                                             callback: ccAppTapCallback,
                                             userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            statusText = "Couldn't create the input tap (Accessibility permission?)."
            return
        }
        tap = newTap
        if let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, newTap, 0) {
            CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        }
        CGEvent.tapEnable(tap: newTap, enable: true)
    }

    func handleTap(type: CGEventType, event: CGEvent) -> CGEvent? {
        switch type {
        case .tapDisabledByUserInput, .tapDisabledByTimeout:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return event
        case .mouseMoved:
            let dx = Double(event.getIntegerValueField(.mouseEventDeltaX))
            let dy = Double(event.getIntegerValueField(.mouseEventDeltaY))
            if captured {
                if onRelative(dx: dx, dy: dy) {
                    leave(reason: "edge")
                } else {
                    CGWarpMouseCursorPosition(anchor)
                }
                return nil
            }
            return (enabled && edgeHit(location: event.location, dx: dx, dy: dy)) ? nil : event
        case .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp, .otherMouseDown, .otherMouseUp:
            guard captured else { return event }
            let pressed = type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown
            let button = event.getIntegerValueField(.mouseEventButtonNumber)
            onButton(svcKey: button == 1 ? 2 : (button == 2 ? 3 : 1), pressed: pressed)
            return nil
        case .scrollWheel:
            guard captured else { return event }
            let continuous = event.getIntegerValueField(.scrollWheelEventIsContinuous) != 0
            let notches: Double = continuous
                ? -event.getDoubleValueField(CGEventField(rawValue: 97)!) / 3.0
                : -Double(event.getIntegerValueField(.scrollWheelEventDeltaAxis1))
            onScroll(notches: notches)
            return nil
        case .keyDown:
            guard captured else { return event }
            if onKey(macCode: UInt16(event.getIntegerValueField(.keyboardEventKeycode)), pressed: true) {
                leave(reason: "Ctrl+Alt+Esc")
            }
            return nil
        case .keyUp:
            guard captured else { return event }
            _ = onKey(macCode: UInt16(event.getIntegerValueField(.keyboardEventKeycode)), pressed: false)
            return nil
        case .flagsChanged:
            guard captured else { return event }
            let code = UInt16(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            let active: Bool
            switch code {
            case 56, 60: active = flags.contains(.maskShift)
            case 59, 62: active = flags.contains(.maskControl)
            case 58, 61: active = flags.contains(.maskAlternate)
            case 55, 54: active = flags.contains(.maskCommand)
            default: active = false
            }
            if ccAppKeyMap[code] != nil {
                _ = onKey(macCode: code, pressed: active)
            }
            return nil
        default:
            return event
        }
    }
}

private let ccAppTapCallback: CGEventTapCallBack = { _, type, event, refcon in
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let ctl = Unmanaged<CrossControlController>.fromOpaque(refcon).takeUnretainedValue()
    return ctl.handleTap(type: type, event: event).map { Unmanaged.passUnretained($0) }
}

/// Manages a standalone resizable pop-out window showing the live phone webcam feed.
@MainActor
final class WebcamPopoutController: NSObject, NSWindowDelegate {
    static let shared = WebcamPopoutController()
    private var window: NSWindow?
    private var alwaysOnTop = false

    var isOpen: Bool { window?.isVisible == true }

    func show() {
        if let w = window {
            w.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = WebcamPopoutView(
            onTogglePin: { [weak self] pinned in
                self?.alwaysOnTop = pinned
                self?.window?.level = pinned ? .floating : .normal
            }
        )
        .environmentObject(DaemonClient.shared)
        let host = NSHostingController(rootView: view)
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 480),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        w.title = "Phone Webcam"
        w.minSize = NSSize(width: 420, height: 280)
        w.contentViewController = host
        w.delegate = self
        w.isReleasedWhenClosed = false
        w.setFrameAutosaveName("SmartConnectWebcamPopout")
        if !w.setFrameUsingName("SmartConnectWebcamPopout") {
            w.center()
        }
        w.level = alwaysOnTop ? .floating : .normal
        window = w
        w.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
    }
}

/// Reusable live video surface used by the Home widget, expanded Full pane, and Pop-out window.
private struct WebcamLiveCanvas: View {
    fileprivate var _cam: ObservedObject<WebcamController> = ObservedObject(wrappedValue: WebcamController.shared)
    private var cam: WebcamController { _cam.wrappedValue }
    var compact: Bool = false

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: compact ? 12 : 16, style: .continuous)
                .fill(Color.black.opacity(cam.frame != nil ? 0.92 : 0.08))

            if let image = cam.frame {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: compact ? .fill : .fit)
                    .scaleEffect(x: (cam.mirrored && cam.cameraId == 0) ? -1 : 1, y: 1)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
            } else if cam.running {
                ShimmerBlock(cornerRadius: compact ? 12 : 16)
                    .overlay {
                        VStack(spacing: 8) {
                            ProgressView().controlSize(compact ? .small : .regular)
                            Text(cam.phase == "requested" ? "Accept on phone if locked…" : "Starting camera feed…")
                                .font(compact ? .caption2 : .callout)
                                .foregroundStyle(.secondary)
                        }
                    }
            } else {
                VStack(spacing: compact ? 6 : 10) {
                    Image(systemName: cam.available ? "web.camera.fill" : "exclamationmark.triangle.fill")
                        .font(.system(size: compact ? 26 : 42))
                        .foregroundStyle(cam.available ? HomeTile.webcam.tint.opacity(0.85) : Color.orange)
                    if !compact {
                        Text(cam.available ? "Live phone camera" : "Webcam helper missing")
                            .font(.headline)
                        Text(cam.message ?? "Tap Start to preview live video here or pop out a window.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 360)
                    } else {
                        Text(cam.available ? "Tap to open live view" : "Rebuild with GStreamer")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .padding(compact ? 10 : 24)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: compact ? 12 : 16, style: .continuous))
        .overlay(alignment: .topLeading) {
            if cam.running {
                HStack(spacing: 6) {
                    Circle()
                        .fill(cam.frame != nil ? Color.red : Color.orange)
                        .frame(width: 7, height: 7)
                    Text(cam.frame != nil ? "LIVE · \(cam.facingLabel)" : "CONNECTING")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.black.opacity(0.58)))
                .padding(compact ? 8 : 12)
            }
        }
        .overlay(alignment: .topTrailing) {
            if cam.running && !compact && !cam.decodedSize.isEmpty {
                Text("\(cam.decodedSize) · \(String(format: "%.0f", cam.fps)) fps")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Capsule().fill(Color.black.opacity(0.58)))
                    .padding(12)
            }
        }
    }
}

/// Shared camera & video control bar for the expanded Webcam pane and the Pop-out window.
private struct WebcamControlBar: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }
    fileprivate var _cam: ObservedObject<WebcamController> = ObservedObject(wrappedValue: WebcamController.shared)
    private var cam: WebcamController { _cam.wrappedValue }
    var showPopout: Bool = true
    var onTogglePin: ((Bool) -> Void)? = nil
    fileprivate var _pinned: State<Bool> = State(initialValue: false)

    private var connected: Bool { daemon.status?.connected == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    cam.running ? cam.stop() : cam.start()
                } label: {
                    Label(cam.running ? "Stop" : "Start",
                          systemImage: cam.running ? "stop.fill" : "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(cam.running ? .red : HomeTile.webcam.tint)
                .controlSize(.small)
                .disabled(!cam.available || (!cam.running && !connected))

                Picker("Camera", selection: Binding(
                    get: { cam.cameraId },
                    set: { cam.setCamera($0) }
                )) {
                    Text("Front").tag(0)
                    Text("Back").tag(1)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 132)
                .help("Choose front or back camera")

                Picker("Video quality", selection: Binding(
                    get: { cam.quality },
                    set: { q in
                        cam.quality = q
                    }
                )) {
                    Text("Low (1.5M)").tag("low")
                    Text("Medium (4M)").tag("medium")
                    Text("High (8M)").tag("high")
                    Text("Max (15M)").tag("max")
                }
                .pickerStyle(.menu)
                .frame(width: 122)
                .controlSize(.small)
                .help("Video bitrate quality (applies on next start)")

                Picker("Output", selection: Binding(
                    get: { cam.outputMode },
                    set: { mode in cam.outputMode = mode }
                )) {
                    Text("In-app").tag("preview")
                    Text("Native window").tag("window")
                    Text("OBS Virtual Cam").tag("camera")
                }
                .pickerStyle(.menu)
                .frame(width: 134)
                .controlSize(.small)
                .help("Where decoded video goes")

                Spacer(minLength: 4)

                if let onTogglePin {
                    Button {
                        let next = !_pinned.wrappedValue
                        _pinned.wrappedValue = next
                        onTogglePin(next)
                    } label: {
                        Image(systemName: _pinned.wrappedValue ? "pin.fill" : "pin")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Always on top")
                } else if showPopout {
                    Button {
                        WebcamPopoutController.shared.show()
                    } label: {
                        Label("Pop out", systemImage: "macwindow.on.rectangle")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Open live camera in a floating window")
                }
            }

            HStack(spacing: 8) {
                Button { cam.toggleTorch() } label: {
                    Label(cam.torchOn ? "Light on" : "Light",
                          systemImage: cam.torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!cam.running)

                Button { cam.mirrored.toggle() } label: {
                    Label("Mirror", systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right")
                }
                .buttonStyle(.bordered)
                .tint(cam.mirrored ? .accentColor : nil)
                .controlSize(.small)
                .help("Flip front camera horizontally")

                HStack(spacing: 4) {
                    Button { cam.setZoom(cam.zoom - 1) } label: { Image(systemName: "minus.magnifyingglass") }
                        .disabled(!cam.running || cam.zoom <= 0)
                    Text("\(cam.zoom)×")
                        .font(.caption.monospacedDigit())
                        .frame(minWidth: 22)
                    Button { cam.setZoom(cam.zoom + 1) } label: { Image(systemName: "plus.magnifyingglass") }
                        .disabled(!cam.running || cam.zoom >= cam.maxZoom)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer(minLength: 4)

                if let msg = cam.message, !msg.isEmpty {
                    Text(msg)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                } else if cam.running {
                    Text(cam.outputMode == "camera" ? "In-app + OBS Virtual Camera" : "720p · 30 fps live")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Full-pane Webcam view inside the main window (`HomeExpandedPane` `.tile(.webcam)`).
private struct WebcamPane: View {
    fileprivate var _cam: ObservedObject<WebcamController> = ObservedObject(wrappedValue: WebcamController.shared)
    private var cam: WebcamController { _cam.wrappedValue }

    var body: some View {
        VStack(spacing: 12) {
            WebcamLiveCanvas(compact: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            WebcamControlBar(showPopout: true)
                .padding(.horizontal, 4)
        }
        .onAppear { cam.startPolling() }
        .onDisappear {
            if !WebcamPopoutController.shared.isOpen {
                cam.stopPolling()
            }
        }
    }
}

/// Standalone floating pop-out window content.
private struct WebcamPopoutView: View {
    fileprivate var _cam: ObservedObject<WebcamController> = ObservedObject(wrappedValue: WebcamController.shared)
    private var cam: WebcamController { _cam.wrappedValue }
    let onTogglePin: (Bool) -> Void

    var body: some View {
        VStack(spacing: 10) {
            WebcamLiveCanvas(compact: false)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            WebcamControlBar(showPopout: false, onTogglePin: onTogglePin)
        }
        .padding(12)
        .frame(minWidth: 420, minHeight: 280)
        .onAppear { cam.startPolling() }
    }
}

/// The Webcam row of the menu panel's Phone card, like the Windows app's camera controls.
struct WebcamControls: View {
    fileprivate var _cam: ObservedObject<WebcamController> = ObservedObject(wrappedValue: WebcamController.shared)
    private var cam: WebcamController { _cam.wrappedValue }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Button {
                    cam.running ? cam.stop() : cam.start()
                } label: {
                    Label(cam.running ? "Stop webcam" : "Webcam",
                          systemImage: cam.running ? "video.slash" : "web.camera")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!cam.available && !cam.running)

                Button { WebcamPopoutController.shared.show() } label: {
                    Image(systemName: "macwindow.on.rectangle")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Open live camera window")

                if cam.running {
                    Button { cam.switchCamera() } label: { Image(systemName: "arrow.triangle.2.circlepath.camera") }
                        .help("Front / back camera (\(cam.facingLabel))")
                    Button { cam.toggleTorch() } label: { Image(systemName: "flashlight.on.fill") }
                        .help("Light")
                    Button { cam.setZoom(cam.zoom - 1) } label: { Image(systemName: "minus.magnifyingglass") }
                        .disabled(cam.zoom == 0)
                        .help("Zoom out")
                    Text("\(cam.zoom)×").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    Button { cam.setZoom(cam.zoom + 1) } label: { Image(systemName: "plus.magnifyingglass") }
                        .disabled(cam.zoom >= cam.maxZoom)
                        .help("Zoom in")
                }
            }
            .controlSize(.small)
            Text(cam.message ?? (cam.running
                ? "Live (\(cam.facingLabel)) · \(cam.outputMode == "camera" ? "In-app + OBS" : "In-app preview")."
                : "Use the phone camera live in-app or in a window."))
                .font(.caption).foregroundStyle(.secondary).lineLimit(2)
        }
        .onAppear { cam.startPolling() }
        .onDisappear { cam.stopPolling() }
    }
}

/// One icon cell of the phone-app grid (the Streams section of the window's Phone page): the
/// launcher icon with the app name under it; a click starts the app on the phone.
private struct StreamAppGridCell: View {
    let app: StreamHost.StreamApp
    let iconSize: CGFloat
    let twoLineName: Bool
    let start: (StreamHost.StreamApp) -> Void

    var body: some View {
        Button {
            start(app)
        } label: {
            VStack(spacing: 4) {
                if let img = StreamHost.iconImage(app.iconName) {
                    Image(nsImage: img)
                        .resizable()
                        .frame(width: iconSize, height: iconSize)
                        .clipShape(RoundedRectangle(cornerRadius: iconSize * 0.22, style: .continuous))
                        .shadow(color: .black.opacity(0.15), radius: 1.5, y: 1)
                } else {
                    Image(systemName: "app")
                        .font(.system(size: iconSize * 0.75))
                        .foregroundStyle(.secondary)
                        .frame(width: iconSize, height: iconSize)
                }
                Text(app.name)
                    .font(.caption2)
                    .multilineTextAlignment(.center)
                    .lineLimit(twoLineName ? 2 : 1)
                    .frame(height: twoLineName ? 26 : 13)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("\(app.name) — \(app.pkg)")
    }
}

/// The phone-app grid in the phone-picker's sections: Games, TV apps, then everything else
/// (the header is left off when no other section has content, so a plain list looks flat).
/// The window's Phone page takes this; the menu panel keeps only streams, not an app launcher.
private struct StreamAppSections: View {
    let apps: [StreamHost.StreamApp]
    let cellMin: CGFloat
    let twoLineName: Bool
    let start: (StreamHost.StreamApp) -> Void

    var body: some View {
        let games = apps.filter { StreamHost.classify($0) == .game }
        let tv = apps.filter { StreamHost.classify($0) == .tv }
        let rest = apps.filter { StreamHost.classify($0) == .other }
        let sectioned = !(games.isEmpty && tv.isEmpty)
        return VStack(alignment: .leading, spacing: 10) {
            section("Games", games)
            section("TV apps", tv)
            section(sectioned ? "Apps" : nil, rest)
        }
    }

    @ViewBuilder
    private func section(_ title: String?, _ apps: [StreamHost.StreamApp]) -> some View {
        if !apps.isEmpty {
            if let title {
                HStack(spacing: 4) {
                    Image(systemName: title == "Games" ? "gamecontroller"
                                    : (title == "TV apps" ? "appletv" : "square.grid.3x3"))
                        .font(.caption2)
                    Text(title).font(.caption).fontWeight(.semibold)
                }
                .foregroundStyle(.secondary)
            }
            LazyVGrid(columns: [GridItem(.adaptive(minimum: cellMin), spacing: 6)], spacing: 6) {
                ForEach(apps, id: \.key) { app in
                    StreamAppGridCell(app: app, iconSize: cellMin * 0.48, twoLineName: twoLineName, start: start)
                }
            }
        }
    }
}

/// The menu panel's Notifications section: the phone's notifications with inline reply and open.
/// The menu panel's Messages section: compact conversations; a selected thread becomes a
/// mini-conversation with a composer, mirroring the *Messages* page of the window.
struct MenuMessagesSection: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }

    fileprivate var _threads: State<[[String: Any]]> = State(initialValue: [])
    private var threads: [[String: Any]] { _threads.wrappedValue }
    fileprivate var _selected: State<String?> = State(initialValue: nil)
    private var selected: String? { _selected.wrappedValue }
    fileprivate var _messages: State<[SMSMsg]> = State(initialValue: [])
    private var messages: [SMSMsg] { _messages.wrappedValue }
    fileprivate var _draft: State<String> = State(initialValue: "")
    fileprivate var _copiedId: State<Int?> = State(initialValue: nil)
    private var copiedId: Int? { _copiedId.wrappedValue }

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.doesRelativeDateFormatting = true
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let key = selected {
                detail(key)
            } else {
                list
            }
        }
        .onAppear { Task { await refreshThreads(sync: true) } }
    }

    private var list: some View {
        VStack(alignment: .leading, spacing: 6) {
            if daemon.status?.connected != true, !threads.isEmpty {
                Text("Showing saved messages. Connect the phone to sync or send.")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if threads.isEmpty {
                Text(daemon.status?.connected == true
                     ? "No conversations yet — the first sync enables Messages for this PC (the phone may ask to allow it)."
                     : "Connect the phone to load its SMS.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                ForEach(threads.prefix(8).indices, id: \.self) { i in
                    let t = threads[i]
                    Button {
                        _selected.wrappedValue = t["thread"] as? String
                        Task { await refreshThread(sync: false) }
                    } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 1) {
                                HStack(spacing: 6) {
                                    Text(t["name"] as? String ?? t["address"] as? String ?? "")
                                        .font(.system(.callout, design: .default, weight: .medium))
                                        .lineLimit(1)
                                    if let unread = t["unread"] as? Int, unread > 0 {
                                        Text("\(unread)")
                                            .font(.caption2).fontWeight(.semibold)
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 5).padding(.vertical, 1)
                                            .background(Capsule().fill(Color.accentColor))
                                    }
                                }
                                Text(t["last_body"] as? String ?? "")
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                            }
                            Spacer(minLength: 8)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    if i < min(7, threads.count - 1) {
                        Divider().padding(.leading, 4)
                    }
                }
                if threads.count > 8 {
                    Text("\(threads.count - 8) more on the window's Messages page.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func detail(_ key: String) -> some View {
        let t = threads.first { ($0["thread"] as? String) == key }
        return VStack(alignment: .leading, spacing: 6) {
            // One-tap copy for the newest code, above the thread itself.
            if let last = messages.last, !last.sent, let code = OTPFinder.otp(in: last.body) {
                HStack(spacing: 6) {
                    Image(systemName: "lock_shield").foregroundStyle(Color.accentColor)
                    Text(code).font(.caption).fontWeight(.semibold)
                    Button {
                        OTPFinder.copyToPasteboard(code)
                        _copiedId.wrappedValue = last.id
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                            if _copiedId.wrappedValue == last.id { _copiedId.wrappedValue = nil }
                        }
                    } label: {
                        Label(copiedId == last.id ? "Copied" : "Copy",
                              systemImage: copiedId == last.id ? "checkmark" : "doc.on.doc")
                            .font(.caption2)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Spacer()
                }
                .padding(6)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.accentColor.opacity(0.10)))
            }
            HStack(spacing: 6) {
                Button {
                    _selected.wrappedValue = nil
                } label: {
                    Image(systemName: "chevron.left").font(.system(size: 11, weight: .semibold))
                }
                .buttonStyle(.plain)
                Text(t?["name"] as? String ?? t?["address"] as? String ?? key)
                    .font(.system(.callout, design: .default, weight: .medium))
                    .lineLimit(1)
                Spacer()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 3) {
                        if messages.isEmpty {
                            Text("No cached messages yet.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        ForEach(messages, id: \.self) { m in
                            HStack {
                                if m.sent { Spacer(minLength: 36) }
                                Text(LinkText.body(m.body, sent: m.sent))
                                    .font(.caption)
                                    .environment(\.openURL, OpenURLAction { url in
                                        NSWorkspace.shared.open(url)
                                        return .handled
                                    })
                                    .textSelection(.enabled)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 4)
                                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .fill(m.sent ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.08)))
                                    .foregroundStyle(m.sent ? Color.white : Color.primary)
                                if !m.sent { Spacer(minLength: 36) }
                            }
                            .id(m.id)
                        }
                    }
                }
                .id(key) // a new conversation starts with a fresh scroll position
                .onAppear { scrollToLatest(proxy) }
                .onChange(of: messages.last?.id) { _ in scrollToLatest(proxy, animated: true) }
            }
            // A fixed height, not maxHeight: inside the menu-bar popover the window sizes itself
            // to the content, and a flexible ScrollView has no ideal height — the conversation
            // collapsed to a few unreadable points. 230 pt keeps the bubbles readable.
            .frame(height: 230)
            HStack(spacing: 6) {
                TextField("Text message…", text: _draft.projectedValue)
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.small)
                    .onSubmit { Task { await sendDraft(key) } }
                Button {
                    Task { await sendDraft(key) }
                } label: {
                    Image(systemName: "paperplane.fill")
                }
                .controlSize(.small)
                .disabled(_draft.wrappedValue.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            .disabled(daemon.status?.connected != true)
        }
    }

    // MARK: actions

    /// Keep the newest message in view: on open (no animation) and when the thread grows.
    private func scrollToLatest(_ proxy: ScrollViewProxy, animated: Bool = false) {
        guard let last = messages.last else { return }
        DispatchQueue.main.async {
            if animated {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            } else {
                proxy.scrollTo(last.id, anchor: .bottom)
            }
        }
    }

    private func refreshThreads(sync: Bool = false) async {
        let r = await requestJSON(["cmd": "sms_threads", "sync": sync])
        if r["ok"] as? Bool == true {
            _threads.wrappedValue = r["threads"] as? [[String: Any]] ?? []
        }
    }

    private func refreshThread(sync: Bool = false) async {
        guard let key = selected else { return }
        let r = await requestJSON(["cmd": "sms_thread", "thread": key, "sync": sync])
        guard r["ok"] as? Bool == true else { return }
        let loaded = (r["messages"] as? [[String: Any]] ?? []).compactMap(SMSMsg.init)
        _messages.wrappedValue = loaded
        let unreadIds = loaded.filter { !$0.read && !$0.sent }.map(\.id)
        if daemon.status?.connected == true {
            for id in unreadIds {
                _ = await requestJSON(["cmd": "sms_mark_read", "id": id])
            }
        }
        if !unreadIds.isEmpty {
            _messages.wrappedValue = loaded.map { m in
                var v = m
                if !v.read && !v.sent { v.read = true }
                return v
            }
        }
    }

    private func sendDraft(_ key: String) async {
        let text = _draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let r = await requestJSON(["cmd": "sms_send", "thread": key, "text": text])
        if r["ok"] as? Bool == true {
            _draft.wrappedValue = ""
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await refreshThread(sync: true)
        }
    }

    private func requestJSON(_ obj: [String: Any]) async -> [String: Any] {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else {
            return ["ok": false, "message": "could not encode command"]
        }
        return await daemon.request(line)
    }
}

struct MenuNotificationsSection: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }
    fileprivate var _replying: State<PhoneNotification?> = State(initialValue: nil)
    private var replying: PhoneNotification? {
        get { _replying.wrappedValue }
        nonmutating set { _replying.wrappedValue = newValue }
    }
    fileprivate var _replyText: State<String> = State(initialValue: "")
    private var replyText: String {
        get { _replyText.wrappedValue }
        nonmutating set { _replyText.wrappedValue = newValue }
    }
    /// Keys whose "Copy OTP" pill just showed "Copied"; reset after 1.5 s (Messages-page style).
    fileprivate var _copied: State<Set<String>> = State(initialValue: [])
    private var copied: Set<String> { _copied.wrappedValue }

    var body: some View {
        let all = daemon.recentNotifications
        let fresh = all.filter { !daemon.handledKeys.contains($0.key) }
        let handled = all.filter { daemon.handledKeys.contains($0.key) }
        return VStack(alignment: .leading, spacing: 8) {
            if all.isEmpty {
                Text(daemon.status?.connected == true
                     ? "No notifications yet."
                     : "Notifications from the phone appear here while it is connected.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                HStack {
                    Text("New").font(.caption).fontWeight(.semibold)
                    Spacer()
                    if !handled.isEmpty {
                        Button("Clear handled") { daemon.removeAllHandled() }
                            .font(.caption2)
                    }
                }
                ForEach(fresh) { note in
                    noteRow(note, isHandled: false)
                }
                if fresh.isEmpty {
                    Text("Nothing new.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if !handled.isEmpty {
                    Divider().padding(.vertical, 2)
                    Text("Earlier (opened, replied to or dismissed)")
                        .font(.caption2).foregroundStyle(.secondary)
                    ForEach(handled) { note in
                        noteRow(note, isHandled: true)
                    }
                }
            }
        }
    }

    private func noteRow(_ note: PhoneNotification, isHandled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                NotificationSourceIcon(iconPath: note.icon, pkg: note.pkg, app: note.app, size: 24)
                Text(note.app).font(.caption.weight(.medium)).foregroundStyle(.secondary).lineLimit(1)
                Spacer()
                if isHandled {
                    Button {
                        daemon.removeNote(key: note.key)
                    } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold))
                            .frame(width: 20, height: 20)
                            .background(Circle().fill(Color.primary.opacity(0.07)))
                    }
                    .buttonStyle(.plain)
                    .help("Remove notification")
                } else {
                    if note.isCall == true {
                        // Calls: iPhone-calling card (avatar, name, round Accept/Decline/End)
                        // — the app itself is never opened or streamed for a call notification.
                        CallCardView(note: note, compact: true)
                    } else {
                        if let code = OTPFinder.otp(in: note.body) {
                            copyPill(note: note, code: code,
                                     copied: copied, markCopied: { key in
                                         _copied.wrappedValue.insert(key)
                                         DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                             _copied.wrappedValue.remove(key)
                                         }
                                     })
                        }
                        if note.replyable {
                            Button("Reply") {
                                replying = note
                                replyText = ""
                            }
                            .buttonStyle(.link).font(.caption)
                        }
                        Button("Open") { daemon.openOnPhone(key: note.key, service: note.service, app: note.app, pkg: note.pkg) }
                            .buttonStyle(.link).font(.caption)
                    }
                }
            }
            Text(note.title).font(.callout.weight(.medium)).lineLimit(2)
            Text(note.body).font(.caption).foregroundStyle(.secondary).lineLimit(3)
            if replying?.key == note.key {
                HStack(spacing: 6) {
                    TextField("Reply…", text: _replyText.projectedValue)
                        .textFieldStyle(.roundedBorder)
                        .controlSize(.small)
                    Button("Send") {
                        daemon.reply(key: note.key, text: replyText)
                        replying = nil
                    }
                    .controlSize(.small)
                    .disabled(replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.primary.opacity(0.05)))
        .opacity(isHandled ? 0.7 : 1)
    }
}

// MARK: - Liquid Glass helpers

/// A rounded glass card: native Liquid Glass on macOS 26+, vibrant material on older releases
/// (the app still builds for macOS 13).
struct GlassSurfaceModifier: ViewModifier {
    var cornerRadius: CGFloat = 24
    var interactive = false
    var tint: Color? = nil

    #if compiler(>=6.2)
    @available(macOS 26.0, *)
    private var glass: Glass {
        var g = Glass.regular
        if interactive { g = g.interactive() }
        if let tint { g = g.tint(tint) }
        return g
    }
    #endif

    func body(content: Content) -> some View {
        Group {
            #if compiler(>=6.2)
            if #available(macOS 26.0, *) {
                content.glassEffect(glass, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else {
                fallback(content)
            }
            #else
            fallback(content)
            #endif
        }
    }

    @ViewBuilder
    private func fallback(_ content: Content) -> some View {
        content
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(Color.white.opacity(0.16), lineWidth: 0.8))
            .shadow(color: .black.opacity(0.12), radius: 12, y: 5)
    }
}

extension View {
    func glassSurface(cornerRadius: CGFloat = 24, interactive: Bool = false, tint: Color? = nil) -> some View {
        modifier(GlassSurfaceModifier(cornerRadius: cornerRadius, interactive: interactive, tint: tint))
    }
}

/// Groups glass shapes into one Liquid Glass container on macOS 26+ so tapping a tile can morph
/// its glass surface into the expanded pane. Plain grouping on older macOS.
private struct GlassGroup<Content: View>: View {
    let spacing: CGFloat
    private let content: Content

    init(spacing: CGFloat = 16, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) { content }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

extension View {
    @ViewBuilder
    fileprivate func homeGlassID<ID: Hashable & Sendable>(_ id: ID, in namespace: Namespace.ID) -> some View {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            glassEffectID(id, in: namespace)
                .glassEffectTransition(.matchedGeometry)
        } else {
            self
        }
        #else
        self
        #endif
    }
}

// MARK: - Home (bento dashboard)

private enum HomeTile: String, CaseIterable, Hashable, Sendable {
    case apps, gallery, webcam, files, send, notifications

    var title: String {
        switch self {
        case .apps: return "App streaming"
        case .gallery: return "Gallery"
        case .webcam: return "Webcam"
        case .files: return "Files"
        case .send: return "Send files"
        case .notifications: return "Notifications"
        }
    }

    var icon: String {
        switch self {
        case .apps: return "play.rectangle.fill"
        case .gallery: return "photo.on.rectangle"
        case .webcam: return "web.camera.fill"
        case .files: return "folder.fill"
        case .send: return "paperplane.fill"
        case .notifications: return "bell.fill"
        }
    }

    var tint: Color {
        switch self {
        case .apps: return Color(red: 0.24, green: 0.50, blue: 0.96)
        case .gallery: return Color(red: 0.69, green: 0.36, blue: 0.92)
        case .webcam: return Color(red: 0.90, green: 0.28, blue: 0.40)
        case .files: return Color(red: 0.18, green: 0.62, blue: 0.85)
        case .send: return Color(red: 0.13, green: 0.69, blue: 0.51)
        case .notifications: return Color(red: 0.96, green: 0.54, blue: 0.18)
        }
    }
}

/// Soft colour wash behind the bento so the glass surfaces have something to refract. Adapts to
/// light and dark appearance.
private struct HomeBackdrop: View {
    fileprivate var _scheme: Environment<ColorScheme> = Environment(\.colorScheme)
    private var scheme: ColorScheme { _scheme.wrappedValue }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: scheme == .dark
                    ? [Color(red: 0.06, green: 0.07, blue: 0.11),
                       Color(red: 0.08, green: 0.06, blue: 0.15),
                       Color(red: 0.04, green: 0.09, blue: 0.13)]
                    : [Color(red: 0.93, green: 0.96, blue: 1.0),
                       Color(red: 0.97, green: 0.94, blue: 1.0),
                       Color(red: 0.90, green: 0.97, blue: 0.99)],
                startPoint: .topLeading, endPoint: .bottomTrailing)
            Circle()
                .fill(Color.blue.opacity(scheme == .dark ? 0.30 : 0.18))
                .frame(width: 360, height: 360).blur(radius: 90)
                .offset(x: -170, y: -180)
            Circle()
                .fill(Color.purple.opacity(scheme == .dark ? 0.26 : 0.14))
                .frame(width: 320, height: 320).blur(radius: 95)
                .offset(x: 190, y: 200)
            Circle()
                .fill(Color.cyan.opacity(scheme == .dark ? 0.18 : 0.12))
                .frame(width: 260, height: 260).blur(radius: 80)
                .offset(x: 140, y: -200)
        }
        .ignoresSafeArea()
    }
}

/// Non-tile destinations reachable from the Home header and the menu bar. They expand into the
/// same in-place glass pane as a bento tile, so the main window stays on one screen with no rail.
private enum HomeSection: Hashable, Sendable {
    case phone, messages, settings

    var title: String {
        switch self {
        case .phone: return "Phone"
        case .messages: return "Messages"
        case .settings: return "Settings"
        }
    }
}

private enum HomePane: Hashable, Sendable {
    case tile(HomeTile)
    case section(HomeSection)

    var title: String {
        switch self {
        case .tile(let tile): return tile.title
        case .section(let section): return section.title
        }
    }
}

/// Home page: the bento dashboard. Tapping a tile expands it in place; the back button returns to
/// the grid. Phone, Messages and Settings use the same pane, opened from the header or menu bar.
struct HomeView: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }
    fileprivate var _bridge: ObservedObject<WindowActionBridge> = ObservedObject(wrappedValue: WindowActionBridge.shared)
    fileprivate var _expanded: State<HomePane?> = State(initialValue: nil)
    fileprivate var _showPairing: State<Bool> = State(initialValue: false)
    fileprivate var _ns: Namespace = Namespace()
    private var expanded: HomePane? { _expanded.wrappedValue }

    var body: some View {
        let namespace = _ns.wrappedValue
        ZStack {
            HomeBackdrop()
            GlassGroup(spacing: 16) {
                if let pane = expanded {
                    HomeExpandedPane(pane: pane, namespace: namespace) {
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
                            _expanded.wrappedValue = nil
                        }
                    }
                    .padding(18)
                    .transition(.opacity.combined(with: .scale(scale: 0.985)))
                } else {
                    HomeDashboard(namespace: namespace) { tile in
                        withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
                            _expanded.wrappedValue = .tile(tile)
                        }
                    }
                    .padding(18)
                    .transition(.opacity)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .sheet(isPresented: _showPairing.projectedValue) {
            PairingView(payload: daemon.status?.pairingPayload)
                .frame(width: 460, height: 560)
        }
        .onAppear {
            consumeRequestedSection()
            consumePairingRequest()
        }
        .onChange(of: _bridge.wrappedValue.requestedSection) { _ in consumeRequestedSection() }
        .onChange(of: _bridge.wrappedValue.requestedPairing) { _ in consumePairingRequest() }
        .onChange(of: daemon.status?.connected) { connected in
            if connected == true, _showPairing.wrappedValue {
                _showPairing.wrappedValue = false
            }
        }
    }

    /// The menu-bar rows and header buttons route through the window bridge: map the old page
    /// indexes onto the Home panes (0 = back to the dashboard).
    private func consumeRequestedSection() {
        guard let requested = _bridge.wrappedValue.requestedSection else { return }
        _bridge.wrappedValue.requestedSection = nil
        let target: HomePane?
        switch requested {
        case 1: target = .section(.phone)
        case 2: target = .tile(.notifications)
        case 3: target = .section(.messages)
        case 4: target = .tile(.gallery)
        case 5: target = .section(.settings)
        default: target = nil
        }
        withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) {
            _expanded.wrappedValue = target
        }
    }

    /// Pairing requests from the menu bar open the QR sheet from the main screen, whatever pane is
    /// showing.
    private func consumePairingRequest() {
        guard _bridge.wrappedValue.requestedPairing else { return }
        _bridge.wrappedValue.requestedPairing = false
        _showPairing.wrappedValue = true
    }
}

private struct HomeDashboard: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }
    fileprivate var _host: ObservedObject<StreamHost> = ObservedObject(wrappedValue: StreamHost.shared)
    private var host: StreamHost { _host.wrappedValue }
    fileprivate var _store: ObservedObject<GalleryStore> = ObservedObject(wrappedValue: GalleryStore.shared)
    private var store: GalleryStore { _store.wrappedValue }
    fileprivate var _storage: ObservedObject<PhoneStorageStore> = ObservedObject(wrappedValue: PhoneStorageStore.shared)
    private var storage: PhoneStorageStore { _storage.wrappedValue }
    fileprivate var _cam: ObservedObject<WebcamController> = ObservedObject(wrappedValue: WebcamController.shared)
    private var cam: WebcamController { _cam.wrappedValue }

    let namespace: Namespace.ID
    let onOpen: (HomeTile) -> Void

    init(namespace: Namespace.ID, onOpen: @escaping (HomeTile) -> Void) {
        self.namespace = namespace
        self.onOpen = onOpen
    }

    private var connected: Bool { daemon.status?.connected == true }
    private var phoneName: String {
        let name = daemon.status?.name ?? ""
        if !name.isEmpty { return name }
        let model = daemon.status?.model ?? ""
        return model.isEmpty ? "your phone" : model
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HomeHeader()
            GeometryReader { geo in
                bento(width: geo.size.width, height: geo.size.height)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear {
            host.requestAppsIfStale()
            if daemon.status?.connected == true {
                store.load(refresh: false, daemonConnected: true)
                Task { await storage.refresh() }
            } else if store.items.isEmpty {
                store.load(refresh: false, daemonConnected: false)
            }
        }
        .onChange(of: daemon.status?.connected == true) { isConnected in
            if isConnected {
                host.requestAppsIfStale()
                store.load(refresh: false, daemonConnected: true)
                Task { await storage.refresh() }
            } else {
                Task { await storage.refresh() }
            }
        }
    }

    @ViewBuilder
    private func bento(width: CGFloat, height: CGFloat) -> some View {
        let gap: CGFloat = 14
        if width < 520 {
            // Narrow windows: stack the bento cards in one scrollable column so titles and
            // previews stay readable at the 640 px minimum window width.
            ScrollView {
                VStack(spacing: 12) {
                    HomeTileCard(tile: .apps, namespace: namespace, action: { onOpen(.apps) }) {
                        appsPreview
                    }
                    .frame(height: 236)
                    HomeTileCard(tile: .gallery, namespace: namespace, action: { onOpen(.gallery) }) {
                        galleryPreview
                    }
                    .frame(height: 210)
                    HomeTileCard(tile: .webcam, namespace: namespace, action: { onOpen(.webcam) }) {
                        webcamPreview
                    }
                    .frame(height: 200)
                    HomeTileCard(tile: .files, namespace: namespace, action: { onOpen(.files) }) {
                        filesPreview
                    }
                    .frame(height: 190)
                    HomeTileCard(tile: .send, namespace: namespace, action: { onOpen(.send) }) {
                        sendPreview
                    }
                    .frame(height: 190)
                    HomeTileCard(tile: .notifications, namespace: namespace, action: { onOpen(.notifications) }) {
                        notificationsPreview
                    }
                    .frame(height: 180)
                }
                .padding(.bottom, 4)
            }
        } else {
            let topHeight = max((height - gap) * 0.54, 150)
            let bottomHeight = max(height - gap - topHeight, 120)
            let leftWidth = max((width - gap) * 0.56, 1)
            let rightWidth = max((width - gap) * 0.44, 1)
            VStack(spacing: gap) {
                HStack(spacing: gap) {
                    HomeTileCard(tile: .apps, namespace: namespace, action: { onOpen(.apps) }) {
                        appsPreview
                    }
                    .frame(width: leftWidth, height: topHeight)

                    HomeTileCard(tile: .gallery, namespace: namespace, action: { onOpen(.gallery) }) {
                        galleryPreview
                    }
                    .frame(width: rightWidth, height: topHeight)
                }
                HStack(spacing: gap) {
                    let quarterWidth = max((width - gap * 3) / 4, 1)
                    HomeTileCard(tile: .webcam, namespace: namespace, action: { onOpen(.webcam) }) {
                        webcamPreview
                    }
                    .frame(width: quarterWidth, height: bottomHeight)

                    HomeTileCard(tile: .files, namespace: namespace, action: { onOpen(.files) }) {
                        filesPreview
                    }
                    .frame(width: quarterWidth, height: bottomHeight)

                    HomeTileCard(tile: .send, namespace: namespace, action: { onOpen(.send) }) {
                        sendPreview
                    }
                    .frame(width: quarterWidth, height: bottomHeight)

                    HomeTileCard(tile: .notifications, namespace: namespace, action: { onOpen(.notifications) }) {
                        notificationsPreview
                    }
                    .frame(width: quarterWidth, height: bottomHeight)
                }
            }
        }
    }

    // MARK: Tile previews

    private var appsPreview: some View {
        VStack(alignment: .leading, spacing: 10) {
            tileHeader(.apps, subtitle: {
                if !connected { return "Connect your phone to stream apps" }
                if host.apps.isEmpty { return "Loading apps from \(phoneName)…" }
                return "\(host.apps.count) apps on \(phoneName)"
            }())
            Group {
                if host.apps.isEmpty {
                    HStack(spacing: 12) {
                        Image(systemName: "play.rectangle.fill")
                            .font(.system(size: 26, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 56, height: 56)
                            .background(RoundedRectangle(cornerRadius: 15, style: .continuous)
                                .fill(HomeTile.apps.tint.gradient))
                            .shadow(color: HomeTile.apps.tint.opacity(0.35), radius: 8, y: 4)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Phone apps on your Mac").font(.callout.weight(.medium))
                            Text("Stream any installed app in its own window.")
                                .font(.caption).foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .opacity(connected ? 0.95 : 0.55)
                } else {
                    GeometryReader { geo in
                        let spacing: CGFloat = 10
                        let cols: CGFloat = 4
                        let fitW = (geo.size.width - spacing * (cols - 1)) / cols
                        let fitH = (geo.size.height - spacing * 2) / 3
                        let iconSize = max(min(fitW, fitH, 62), 1)
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: Int(cols)),
                                  spacing: spacing) {
                            ForEach(Array(host.apps.prefix(12)), id: \.key) { app in
                                StreamHostTileIcon(app: app, size: iconSize)
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }

    private var galleryPreview: some View {
        VStack(alignment: .leading, spacing: 10) {
            tileHeader(.gallery, subtitle: {
                if !connected { return "Connect your phone to browse" }
                if store.items.isEmpty {
                    return store.loading ? "Loading gallery…" : "Photos & videos from \(phoneName)"
                }
                return "\(store.items.count) items on \(phoneName)"
            }())
            Group {
                if store.items.isEmpty && connected && (store.loading || store.error == nil) {
                    ShimmerMosaicGrid()
                } else if store.items.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "photo.on.rectangle")
                            .font(.system(size: 28))
                            .foregroundStyle(HomeTile.gallery.tint.opacity(0.85))
                        Text(connected ? (store.error ?? "Your phone photos appear here") : "Connect to load photos")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                } else {
                    let picks = Array(store.items.prefix(4))
                    GeometryReader { geo in
                        let cellW = max((geo.size.width - 6) / 2, 1)
                        let cellH = max((geo.size.height - 6) / 2, 1)
                        VStack(spacing: 6) {
                            HStack(spacing: 6) {
                                galleryMosaicCell(picks, 0, width: cellW, height: cellH)
                                galleryMosaicCell(picks, 1, width: cellW, height: cellH)
                            }
                            HStack(spacing: 6) {
                                galleryMosaicCell(picks, 2, width: cellW, height: cellH)
                                galleryMosaicCell(picks, 3, width: cellW, height: cellH)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }

    @ViewBuilder
    private func galleryMosaicCell(_ picks: [GalleryItem], _ index: Int,
                                   width: CGFloat, height: CGFloat) -> some View {
        if index < picks.count {
            let item = picks[index]
            HomeThumbView(path: store.thumbPaths[item.id],
                          isVideo: item.isVideo,
                          loading: !store.thumbFailed.contains(item.id))
                .frame(width: width, height: height)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .onAppear { store.requestThumbnail(item.id) }
        } else {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.05))
                .frame(width: width, height: height)
        }
    }

    private var webcamPreview: some View {
        VStack(alignment: .leading, spacing: 10) {
            tileHeader(.webcam, subtitle: {
                if !cam.available { return "GStreamer helper missing" }
                if cam.running { return "Live · \(cam.facingLabel) camera" }
                return connected ? "Live preview & pop-out" : "Connect your phone for camera"
            }())
            WebcamLiveCanvas(compact: true)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { cam.startPolling() }
    }

    private var filesPreview: some View {
        let showShimmer = connected
            && storage.previewEntries.isEmpty
            && storage.readError == nil
            && storage.lastError == nil
            && !storage.userUnmounted
            && storage.available
        return VStack(alignment: .leading, spacing: 10) {
            tileHeader(.files, subtitle: {
                if !connected { return "Connect your phone to browse its files" }
                if !storage.available { return "smartconnect-files helper missing" }
                if storage.userUnmounted { return "Tap to mount & browse \(phoneName)" }
                if storage.readError != nil { return "Mounted but unreadable — tap for details" }
                if storage.lastError != nil && !storage.mounting && storage.previewEntries.isEmpty {
                    return "Mount failed — tap for details"
                }
                if storage.mounting || (storage.mounted && !storage.live) || storage.loadingPreview {
                    return "Mounting \(phoneName)…"
                }
                if !storage.mounted { return "Starting mount for \(phoneName)…" }
                return "Files & folders on \(phoneName)"
            }())
            Group {
                if storage.readError != nil || (storage.lastError != nil && !storage.mounting && storage.previewEntries.isEmpty) {
                    VStack(spacing: 6) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(.orange)
                        Text(storage.readError != nil ? "Mounted, but not readable" : "Can't mount phone storage")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                } else if showShimmer {
                    ShimmerMosaicGrid()
                } else if storage.previewEntries.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "folder.fill")
                            .font(.system(size: 26))
                            .foregroundStyle(HomeTile.files.tint.opacity(0.85))
                        Text(connected ? "Your phone's storage, browsable here" : "Connect to browse storage")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                } else {
                    let picks = Array(storage.previewEntries.prefix(4))
                    GeometryReader { geo in
                        let cellW = max((geo.size.width - 6) / 2, 1)
                        let cellH = max((geo.size.height - 6) / 2, 1)
                        VStack(spacing: 6) {
                            HStack(spacing: 6) {
                                fileMosaicCell(picks, 0, width: cellW, height: cellH)
                                fileMosaicCell(picks, 1, width: cellW, height: cellH)
                            }
                            HStack(spacing: 6) {
                                fileMosaicCell(picks, 2, width: cellW, height: cellH)
                                fileMosaicCell(picks, 3, width: cellW, height: cellH)
                            }
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
        .task {
            while !Task.isCancelled {
                await storage.refresh()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    @ViewBuilder
    private func fileMosaicCell(_ picks: [BrowserEntry], _ index: Int,
                                width: CGFloat, height: CGFloat) -> some View {
        if index < picks.count {
            PhoneFileMosaicCell(entry: picks[index])
                .frame(width: width, height: height)
                .clipped()
        } else {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.05))
                .frame(width: width, height: height)
        }
    }

    private var sendPreview: some View {
        VStack(alignment: .leading, spacing: 10) {
            tileHeader(.send, subtitle: connected
                ? "Drop files or folders to send to \(phoneName)"
                : "Connect the phone to send files")
            HStack(spacing: 10) {
                Image(systemName: "arrow.up.doc.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(HomeTile.send.tint)
                    .frame(width: 40, height: 40)
                    .background(Circle().fill(HomeTile.send.tint.opacity(0.14)))
                VStack(alignment: .leading, spacing: 1) {
                    Text("Choose files or drag & drop")
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text("Offered over local Wi-Fi · up to 256 MB")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(Color.primary.opacity(0.05)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                .foregroundStyle(Color.secondary.opacity(0.35)))
        }
    }

    private var notificationsPreview: some View {
        let notes = daemon.recentNotifications
        let fresh = notes.filter { !daemon.handledKeys.contains($0.key) }
        return VStack(alignment: .leading, spacing: 10) {
            tileHeader(.notifications, subtitle: {
                if !notes.isEmpty { return "\(notes.count) recent" + (fresh.isEmpty ? "" : " · \(fresh.count) new") }
                return connected ? "No notifications yet" : "Connect your phone for alerts"
            }())
            Group {
                if notes.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "bell.slash")
                            .font(.system(size: 24))
                            .foregroundStyle(HomeTile.notifications.tint.opacity(0.8))
                        Text("Phone alerts will show up here")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                } else {
                    VStack(spacing: 8) {
                        ForEach(Array(notes.prefix(3))) { note in
                            HStack(spacing: 10) {
                                NotificationSourceIcon(iconPath: note.icon, pkg: note.pkg, app: note.app, size: 28)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(note.title)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .lineLimit(1)
                                    Text(note.body)
                                        .font(.system(size: 11.5))
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.primary.opacity(0.055)))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity,
                   alignment: notes.isEmpty ? .center : .topLeading)
        }
    }

    private func tileHeader(_ tile: HomeTile, subtitle: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 11, style: .continuous)
                    .fill(tile.tint.gradient)
                    .frame(width: 38, height: 38)
                Image(systemName: tile.icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .shadow(color: tile.tint.opacity(0.35), radius: 6, y: 3)
            VStack(alignment: .leading, spacing: 2) {
                Text(tile.title).font(.system(.headline, design: .default, weight: .semibold))
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            Image(systemName: "arrow.up.right")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(.secondary.opacity(0.75))
        }
    }
}

/// One app icon in the App streaming tile's preview grid.
private struct StreamHostTileIcon: View {
    let app: StreamHost.StreamApp
    let size: CGFloat

    var body: some View {
        Group {
            if let img = StreamHost.iconImage(app.iconName) {
                Image(nsImage: img)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            } else {
                RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
                    .fill(Color.primary.opacity(0.08))
                    .overlay(Image(systemName: "app")
                        .font(.system(size: size * 0.34))
                        .foregroundStyle(.secondary))
            }
        }
        .frame(width: size, height: size)
        .shadow(color: .black.opacity(0.14), radius: 2, y: 1)
        .help(app.name)
    }
}

/// Animated shimmer placeholder used across the Files and Gallery widgets and grids.
private struct ShimmerBlock: View {
    var cornerRadius: CGFloat = 10
    fileprivate var _phase: State<CGFloat> = State(initialValue: -1.1)

    var body: some View {
        let phase = _phase.wrappedValue
        GeometryReader { geo in
            let w = max(geo.size.width, 1)
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(Color.primary.opacity(0.06))
                .overlay {
                    LinearGradient(
                        stops: [
                            .init(color: .clear, location: 0.0),
                            .init(color: Color.primary.opacity(0.10), location: 0.45),
                            .init(color: Color.primary.opacity(0.16), location: 0.5),
                            .init(color: Color.primary.opacity(0.10), location: 0.55),
                            .init(color: .clear, location: 1.0),
                        ],
                        startPoint: .leading,
                        endPoint: .trailing
                    )
                    .frame(width: w * 1.4)
                    .offset(x: phase * w * 1.4)
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .onAppear {
            withAnimation(.linear(duration: 1.25).repeatForever(autoreverses: false)) {
                _phase.wrappedValue = 1.1
            }
        }
    }
}

/// 2×2 shimmer skeleton matching the Home Gallery and Files tile mosaics.
private struct ShimmerMosaicGrid: View {
    var body: some View {
        GeometryReader { geo in
            let cellW = max((geo.size.width - 6) / 2, 1)
            let cellH = max((geo.size.height - 6) / 2, 1)
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    ShimmerBlock(cornerRadius: 10).frame(width: cellW, height: cellH)
                    ShimmerBlock(cornerRadius: 10).frame(width: cellW, height: cellH)
                }
                HStack(spacing: 6) {
                    ShimmerBlock(cornerRadius: 10).frame(width: cellW, height: cellH)
                    ShimmerBlock(cornerRadius: 10).frame(width: cellW, height: cellH)
                }
            }
        }
    }
}

/// Grid shimmer skeleton for the expanded Files browser while a folder loads.
private struct ShimmerFilesGrid: View {
    var count: Int = 12

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 132, maximum: 184), spacing: 12)], spacing: 12) {
                ForEach(0..<count, id: \.self) { _ in
                    VStack(spacing: 6) {
                        ShimmerBlock(cornerRadius: 10)
                            .frame(maxWidth: .infinity)
                            .frame(height: 96)
                        ShimmerBlock(cornerRadius: 4)
                            .frame(height: 10)
                            .padding(.horizontal, 14)
                        ShimmerBlock(cornerRadius: 3)
                            .frame(width: 48, height: 8)
                    }
                }
            }
            .padding(14)
        }
    }
}

/// Grid shimmer skeleton for the expanded Gallery view while items load.
private struct ShimmerGalleryGrid: View {
    var count: Int = 18

    var body: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 128, maximum: 176), spacing: 10)], spacing: 10) {
                ForEach(0..<count, id: \.self) { _ in
                    Color.clear
                        .aspectRatio(1, contentMode: .fit)
                        .overlay(ShimmerBlock(cornerRadius: 10))
                }
            }
            .padding(.bottom, 12)
        }
    }
}

/// Small square thumbnail for the Gallery tile preview.
private struct HomeThumbView: View {
    let path: String?
    let isVideo: Bool
    var loading: Bool = false

    var body: some View {
        GeometryReader { geo in
            ZStack {
                if let path, let image = NSImage(contentsOfFile: path) {
                    Color.primary.opacity(0.06)
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else if loading {
                    ShimmerBlock(cornerRadius: 10)
                        .overlay {
                            Image(systemName: isVideo ? "video" : "photo")
                                .font(.caption)
                                .foregroundStyle(.secondary.opacity(0.45))
                        }
                } else {
                    Color.primary.opacity(0.06)
                    Image(systemName: isVideo ? "video" : "photo")
                        .font(.caption)
                        .foregroundStyle(.secondary.opacity(0.7))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
    }
}

/// A tappable bento card: glass surface, hover scale, and a glass id so the tile can morph into the
/// expanded pane on macOS 26.
private struct HomeTileCard<Content: View>: View {
    let tile: HomeTile
    let namespace: Namespace.ID
    let action: () -> Void
    private let content: Content
    fileprivate var _hover: State<Bool> = State(initialValue: false)

    init(tile: HomeTile, namespace: Namespace.ID, action: @escaping () -> Void,
         @ViewBuilder content: () -> Content) {
        self.tile = tile
        self.namespace = namespace
        self.action = action
        self.content = content()
    }

    var body: some View {
        Button(action: action) {
            content
                .padding(16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .contentShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
        .buttonStyle(.plain)
        .glassSurface(cornerRadius: 26, interactive: true)
        .homeGlassID(tile, in: namespace)
        .scaleEffect(_hover.wrappedValue ? 1.012 : 1)
        .animation(.spring(response: 0.28, dampingFraction: 0.82), value: _hover.wrappedValue)
        .onHover { _hover.wrappedValue = $0 }
        .accessibilityLabel(tile.title)
    }
}

/// The top device strip on Home: name, live status pills, and the quick stream actions.
private struct HomeHeader: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }

    private var connected: Bool { daemon.status?.connected == true }

    private var deviceName: String {
        let name = daemon.status?.name ?? ""
        if !name.isEmpty { return name }
        let model = daemon.status?.model ?? ""
        if !model.isEmpty { return model }
        return "Smart Connect"
    }

    private var statusText: String {
        if !daemon.online { return "Daemon stopped" }
        if connected { return "Connected" }
        if daemon.status?.paired == true { return "Not connected" }
        return "No phone paired"
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                glyph
                deviceInfo
                Spacer(minLength: 8)
                actions
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 10) {
                    glyph
                    deviceInfo
                    Spacer(minLength: 0)
                }
                HStack(spacing: 8) {
                    actions
                    Spacer(minLength: 0)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .glassSurface(cornerRadius: 22)
    }

    private var glyph: some View {
        PhoneOutlineGlyph(active: connected)
            .scaleEffect(0.74)
            .frame(width: 28, height: 42)
    }

    private var deviceInfo: some View {
        let s = daemon.status
        return VStack(alignment: .leading, spacing: 5) {
            Text(deviceName)
                .font(.system(.title3, design: .default, weight: .bold))
                .lineLimit(1)
            HStack(spacing: 6) {
                if daemon.online {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(connected ? Color.green : Color.secondary.opacity(0.55))
                            .frame(width: 7, height: 7)
                        Text(statusText)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else {
                    Button { daemon.startDaemon() } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "play.circle.fill")
                            Text("Daemon stopped — Start")
                        }
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .help("The smartconnectd daemon is not running — click to start it")
                }
                if connected, let s {
                    DeviceStatusPill(icon: "battery.75",
                                     text: s.battery.map { "\($0)%" } ?? "—",
                                     tint: .secondary)
                    DeviceStatusPill(icon: "wifi",
                                     text: s.wifi ? "Wi-Fi" : "Off",
                                     tint: s.wifi ? .green : .secondary)
                }
            }
        }
    }

    @ViewBuilder
    private var actions: some View {
        let s = daemon.status
        if !daemon.online {
            Button("Start daemon") { daemon.startDaemon() }
                .buttonStyle(.borderedProminent)
                .help("Start the smartconnectd daemon")
        } else if connected {
            let dndOn = s?.dnd == true
            headerAction(icon: dndOn ? "moon.fill" : "moon", label: "DND", selected: dndOn) {
                Task { _ = await daemon.setDnd(!dndOn) }
            }
            headerAction(icon: "play.rectangle", label: "Mirror", selected: false) {
                StreamHost.shared.startView(1)
            }
            headerAction(icon: "desktopcomputer", label: "Desktop", selected: false) {
                StreamHost.shared.startView(2)
            }
        } else if daemon.status?.paired == true {
            Button("Connect") { daemon.connect() }
                .buttonStyle(.borderedProminent)
                .disabled(!daemon.online || daemon.busy)
        } else {
            Button("Pair phone…") { WindowActionBridge.shared.openPairing() }
                .buttonStyle(.borderedProminent)
                .disabled(!daemon.online)
        }
        headerAction(icon: "iphone", label: "Phone", selected: false) {
            WindowActionBridge.shared.openSection(1)
        }
        headerAction(icon: "ellipsis.message", label: "Messages", selected: false) {
            WindowActionBridge.shared.openSection(3)
        }
        headerAction(icon: "gearshape", label: "Settings", selected: false) {
            WindowActionBridge.shared.openSection(5)
        }
    }

    private func headerAction(icon: String, label: String, selected: Bool,
                              action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(selected ? Color.white : Color.primary)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill(selected ? Color.accentColor : Color.primary.opacity(0.08)))
                    .overlay(Circle().strokeBorder(selected ? Color.clear : Color.primary.opacity(0.10)))
                Text(label)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(selected ? Color.accentColor : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
            .frame(width: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label == "DND" ? "Do Not Disturb" : label)
    }
}

/// The expanded view for one Home tile or section, with a glass back button and the full content.
private struct HomeExpandedPane: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }

    let pane: HomePane
    let namespace: Namespace.ID
    let onBack: () -> Void

    init(pane: HomePane, namespace: Namespace.ID, onBack: @escaping () -> Void) {
        self.pane = pane
        self.namespace = namespace
        self.onBack = onBack
    }

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                HStack {
                    Button(action: onBack) {
                        Label("Home", systemImage: "chevron.left")
                            .font(.system(.callout, design: .default, weight: .semibold))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                    }
                    .buttonStyle(.plain)
                    .glassSurface(cornerRadius: 12, interactive: true)
                    .keyboardShortcut(.escape, modifiers: [])
                    Spacer()
                }
                Text(pane.title)
                    .font(.headline)
                    .lineLimit(1)
            }
            Group {
                switch pane {
                case .tile(.apps):
                    appsContent
                case .tile(.gallery):
                    GalleryView(embedded: true)
                case .tile(.webcam):
                    WebcamPane()
                case .tile(.files):
                    PhoneFilesPane()
                case .tile(.send):
                    SendFilesHomeView()
                case .tile(.notifications):
                    NotificationsView(embedded: true)
                case .section(.phone):
                    PhoneView()
                case .section(.messages):
                    MessagesView(embedded: true)
                case .section(.settings):
                    SettingsView(embedded: true)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .glassSurface(cornerRadius: 24)
            .homeGlassID(pane, in: namespace)
        }
    }

    private var appsContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                let connected = daemon.status?.connected == true
                Text(connected
                     ? "Tap an app to open it in its own window on this Mac."
                     : "Connect your phone to see and stream its apps.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                StreamsContent()
            }
            .padding(4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// The Send files expanded view: a drop target plus recently received files from the phone.
private struct SendFilesHomeView: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }
    fileprivate var _sender: ObservedObject<FileSender> = ObservedObject(wrappedValue: FileSender.shared)
    private var sender: FileSender { _sender.wrappedValue }
    fileprivate var _targeted: State<Bool> = State(initialValue: false)
    private var targeted: Bool { _targeted.wrappedValue }
    fileprivate var _storage: ObservedObject<PhoneStorageStore> = ObservedObject(wrappedValue: PhoneStorageStore.shared)
    private var storage: PhoneStorageStore { _storage.wrappedValue }
    fileprivate var _browseVolume: State<PhoneVolume?> = State(initialValue: nil)
    private var browseVolume: PhoneVolume? { _browseVolume.wrappedValue }

    private var connected: Bool { daemon.status?.connected == true }
    private var phoneName: String {
        let name = daemon.status?.name ?? ""
        if !name.isEmpty { return name }
        let model = daemon.status?.model ?? ""
        return model.isEmpty ? "your phone" : model
    }
    private var recentFiles: [ReceivedFile] { daemon.status?.recentFiles ?? [] }

    /// The phone's storage mounted under `/Volumes` (macFUSE): Finder lists it in the sidebar and
    /// the browser below reads the same volumes, so files and folders show up here too.
    private var storageMounted: Bool { storage.mounted }
    private var storageAvailable: Bool { storage.available }
    private var storageVolumes: [String] { storage.volumes }
    private var storageBusy: Bool { storage.busy }
    private var storageMessage: String { storage.message }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                VStack(spacing: 14) {
                    Image(systemName: targeted ? "arrow.down.doc.fill" : "arrow.up.doc.fill")
                        .font(.system(size: 42, weight: .medium))
                        .foregroundStyle(HomeTile.send.tint)
                        .scaleEffect(targeted ? 1.12 : 1)
                        .animation(.spring(response: 0.3, dampingFraction: 0.7), value: targeted)
                    Text(targeted ? "Release to send" : "Drop files or folders here")
                        .font(.system(.title3, design: .default, weight: .semibold))
                    Text(connected
                         ? "They'll be offered to \(phoneName) over local Wi-Fi."
                         : "Connect \(phoneName) first, then drop or choose files to send over local Wi-Fi.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    Label("Up to 256 MB per transfer", systemImage: "info.circle")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(Capsule().fill(Color.primary.opacity(0.06)))
                    Button {
                        FileSender.shared.pickAndSend()
                    } label: {
                        Label("Choose files…", systemImage: "folder")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .disabled(!connected)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 30)
                .padding(.horizontal, 20)
                .background(RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .fill(HomeTile.send.tint.opacity(targeted ? 0.14 : 0.05)))
                .overlay(RoundedRectangle(cornerRadius: 20, style: .continuous)
                    .strokeBorder(style: StrokeStyle(lineWidth: 1.4, dash: [7, 5]))
                    .foregroundStyle(targeted ? HomeTile.send.tint : Color.secondary.opacity(0.4)))
                .onDrop(of: [UTType.fileURL], isTargeted: _targeted.projectedValue) { providers in
                    handleDrop(providers)
                }

                if let warning = sender.limitWarning {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("Transfer limit")
                                .font(.callout.weight(.semibold))
                            Text(warning)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 8)
                        Button("Dismiss") {
                            FileSender.shared.limitWarning = nil
                        }
                        .controlSize(.small)
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color.orange.opacity(0.10)))
                    .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.orange.opacity(0.30), lineWidth: 1))
                }

                storageSection

                if !recentFiles.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Recently received").font(.headline)
                        ForEach(Array(recentFiles.prefix(8))) { file in
                            HStack(spacing: 10) {
                                Image(systemName: receivedFileIcon(file.kind))
                                    .font(.system(size: 13))
                                    .frame(width: 20)
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(file.name)
                                        .font(.callout)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                    Text("\(receivedFileKind(file.kind)) • \(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Button("Show in Finder") {
                                    ReceivedFileReveal.show(paths: [file.path])
                                }
                                .controlSize(.small)
                            }
                            .padding(10)
                            .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.primary.opacity(0.04)))
                        }
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task {
            while !Task.isCancelled {
                await refreshStorage()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
        .sheet(item: _browseVolume.projectedValue) { volume in
            PhoneFilesBrowser(volumeRoot: volume.root, showsDone: true)
                .frame(minWidth: 720, minHeight: 560)
        }
    }

    /// The phone's partitions: mounted under `/Volumes` so Finder shows them in the sidebar, and
    /// browsable right here like the gallery. The daemon supervises the macFUSE mount; this card
    /// reflects its state and drives the Mount/Unmount buttons.
    private var storageSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: storageMounted ? "externaldrive.fill.badge.checkmark" : "externaldrive")
                    .font(.system(size: 22))
                    .foregroundStyle(storageMounted ? Color.green : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Phone storage").font(.headline)
                    Text(storageMounted
                         ? (storageVolumes.isEmpty ? "Mounting…" : "In the Finder sidebar")
                         : "Mounted in the Finder sidebar when on")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 8)
                Button {
                    Task { await refreshStorage() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .disabled(storageBusy)
                Button {
                    toggleStorage()
                } label: {
                    Label(storageMounted ? "Unmount" : "Mount",
                          systemImage: storageMounted ? "eject" : "arrow.down.circle")
                }
                .buttonStyle(.bordered)
                .disabled(storageBusy || (!storageMounted && !connected))
            }

            if !storageAvailable {
                Label("The smartconnect-files helper was not found — reinstall the app to mount the phone's storage.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            ForEach(storageVolumes, id: \.self) { volume in
                PhoneStorageVolumeRow(root: volume) {
                    _browseVolume.wrappedValue = PhoneVolume(root: volume)
                }
            }
            if storageMounted && storageVolumes.isEmpty {
                Text("The volumes are still appearing — the mount may be starting.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if !storageMessage.isEmpty {
                Text(storageMessage).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 16, style: .continuous)
            .fill(Color.primary.opacity(0.04)))
    }

    @MainActor
    private func refreshStorage() async {
        await storage.refresh()
    }

    private func toggleStorage() {
        Task { await storage.toggle() }
    }

    private func handleDrop(_ providers: [NSItemProvider]) -> Bool {
        let group = DispatchGroup()
        let lock = NSLock()
        var paths: [String] = []
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                var url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let u = item as? URL {
                    url = u
                }
                if let url, url.isFileURL {
                    lock.lock()
                    paths.append(url.path)
                    lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            if !paths.isEmpty {
                FileSender.shared.send(paths: paths)
            }
        }
        return true
    }

    private func receivedFileIcon(_ kind: String) -> String {
        switch kind {
        case "clipboard_image": return "photo"
        case "clipboard_files": return "doc.on.doc"
        case "gallery": return "photo.on.rectangle"
        default: return "folder"
        }
    }

    private func receivedFileKind(_ kind: String) -> String {
        switch kind {
        case "clipboard_image": return "Clipboard image"
        case "clipboard_files": return "Clipboard files"
        case "gallery": return "Saved from gallery"
        default: return "Shared from phone"
        }
    }
}

/// A mounted phone volume (`/Volumes/<name>`), offered in the Send files pane: browse it in a
/// gallery-like window, or reveal the exact same volume in Finder.
private struct PhoneStorageVolumeRow: View {
    let root: String
    let onBrowse: () -> Void

    private var name: String { (root as NSString).lastPathComponent }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "internaldrive").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.callout.weight(.medium)).lineLimit(1)
                Text(root).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Button { onBrowse() } label: { Label("Browse", systemImage: "photo.on.rectangle") }
                .controlSize(.small)
            Button("Reveal in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: root)])
            }
            .controlSize(.small)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous)
            .fill(Color.primary.opacity(0.03)))
    }
}

/// Identifies a mounted volume for the browse sheet (`.sheet(item:)`).
private struct PhoneVolume: Identifiable {
    let root: String
    var id: String { root }
}

/// One entry inside a mounted phone volume, read through the Finder-visible macFUSE mount.
struct BrowserEntry: Identifiable, Sendable {
    let url: URL
    let name: String
    let isDir: Bool
    let size: Int64
    var id: String { url.path }
}

/// The outcome of reading one folder of a mounted phone volume off the main thread.
private struct BrowserLoad: Sendable {
    let entries: [BrowserEntry]
    let error: String?
}

/// Reads one folder of a mounted phone volume through the Finder-visible macFUSE mount. A single
/// batched `contentsOfDirectory` with pre-fetched resource values is far faster than `fileExists`
/// plus `attributesOfItem` per entry, which is what makes the Finder sidebar crawl on these
/// network mounts — the in-app grid reads the very same volume, just without that overhead.
private func readBrowserEntries(at path: String) -> BrowserLoad {
    let manager = FileManager.default
    let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
    do {
        let urls = try manager.contentsOfDirectory(at: URL(fileURLWithPath: path),
                                                   includingPropertiesForKeys: keys,
                                                   options: [.skipsHiddenFiles])
        var list: [BrowserEntry] = []
        list.reserveCapacity(urls.count)
        let keySet = Set(keys)
        for url in urls {
            let values = try? url.resourceValues(forKeys: keySet)
            list.append(BrowserEntry(url: url,
                                     name: url.lastPathComponent,
                                     isDir: values?.isDirectory ?? false,
                                     size: Int64(values?.fileSize ?? 0)))
        }
        list.sort {
            $0.isDir == $1.isDir
                ? $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending
                : $0.isDir
        }
        return BrowserLoad(entries: list, error: nil)
    } catch {
        return BrowserLoad(entries: [], error: error.localizedDescription)
    }
}

/// Mirrors the daemon's phone-storage mount state (`files_status`) and reads the mounted macFUSE
/// volumes directly, so the Home "Files" tile and its pane can show the phone's folders and files
/// as a gallery without waiting on the Finder sidebar. The daemon still owns the mount itself
/// (`src/files_mount.rs`); this store only reflects it and loads a small preview.
@MainActor
final class PhoneStorageStore: ObservableObject {
    static let shared = PhoneStorageStore()

    @Published private(set) var mounted = false
    @Published private(set) var live = false
    @Published private(set) var mounting = false
    @Published private(set) var available = true
    @Published private(set) var userUnmounted = false
    @Published private(set) var lastError: String?
    @Published private(set) var volumes: [String] = []
    /// A few leading entries of the first mounted volume, for the tile's gallery preview.
    @Published private(set) var previewEntries: [BrowserEntry] = []
    @Published private(set) var loadingPreview = false
    /// Set when a volume is listed as mounted but cannot actually be read — e.g. a macFUSE volume
    /// whose file system extension is not enabled, which shows in Finder yet returns ENXIO.
    @Published private(set) var readError: String?
    @Published private(set) var busy = false
    @Published var message = ""

    private var refreshing = false
    private var previewedVolume = ""
    private var previewLoading = false

    private var daemon: DaemonClient { .shared }

    private init() {
        // Show the last phone-storage preview instantly; a fresh read replaces it once the
        // macFUSE volume is readable again (which can lag a reconnect by a moment).
        if let data = try? Data(contentsOf: Paths.filesPreviewCache),
           let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            previewEntries = raw.compactMap { entry in
                guard let path = entry["path"] as? String, !path.isEmpty else { return nil }
                let url = URL(fileURLWithPath: path)
                return BrowserEntry(url: url,
                                    name: entry["name"] as? String ?? url.lastPathComponent,
                                    isDir: entry["isDir"] as? Bool ?? false,
                                    size: Int64((entry["size"] as? NSNumber)?.int64Value ?? 0))
            }
        }
    }

    /// Poll the mount state and refresh the tile preview. Safe to call repeatedly.
    func refresh() async {
        guard !refreshing else { return }
        refreshing = true
        defer { refreshing = false }
        let reply = await daemon.request("files_status")
        guard reply["mounted"] as? Bool != nil else {
            if daemon.status?.connected != true {
                mounted = false
                live = false
                mounting = false
                volumes = []
                readError = nil
            }
            return
        }
        applyStatus(reply)
        await refreshPreview()
    }

    /// Ask the daemon to start mounting if the phone is connected and the user didn't unmount.
    func mountIfNeeded() async {
        guard daemon.status?.connected == true, !mounted, !userUnmounted, available, !busy else { return }
        busy = true
        defer { busy = false }
        let reply = await daemon.request("files_mount")
        if reply["mounted"] as? Bool != nil {
            applyStatus(reply)
        }
        await refreshPreview()
    }

    /// Mount or unmount the phone's storage (the pane's Mount/Unmount button).
    func toggle() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        let reply = await daemon.request(mounted ? "files_unmount" : "files_mount")
        if let text = reply["message"] as? String, !text.isEmpty { message = text }
        if reply["mounted"] as? Bool != nil {
            applyStatus(reply)
        }
        await refresh()
    }

    private func applyStatus(_ reply: [String: Any]) {
        mounted = reply["mounted"] as? Bool ?? false
        live = reply["live"] as? Bool ?? false
        mounting = reply["mounting"] as? Bool ?? (mounted && !live)
        available = reply["available"] as? Bool ?? true
        userUnmounted = reply["userUnmounted"] as? Bool ?? false
        volumes = (reply["volumes"] as? [String]) ?? []
        if let err = reply["lastError"] as? String, !err.isEmpty {
            lastError = err
        } else {
            lastError = nil
        }
        if !mounted {
            previewedVolume = ""
            readError = nil
        }
    }

    /// Load a few entries of the first volume for the tile mosaic, once per volume. While a volume
    /// still cannot be read the hint is surfaced instead (so a broken mount is explained, not
    /// silently blank), and the read is retried on the next poll so a becoming-ready mount is
    /// picked up. A guard keeps a slow read from piling up behind the poll loop.
    private func refreshPreview() async {
        guard mounted, let root = volumes.first else {
            // Keep the cached preview on screen while the volume is down or re-mounting; the
            // next successful read replaces it.
            previewedVolume = ""
            readError = nil
            loadingPreview = false
            return
        }
        if !live && previewEntries.isEmpty {
            // Wait until the daemon's probe confirms the volume is readable so we don't flash
            // a premature ENXIO while macFUSE's FSKit extension is still starting up.
            loadingPreview = true
            return
        }
        guard root != previewedVolume, !previewLoading else { return }
        previewLoading = true
        loadingPreview = true
        defer {
            previewLoading = false
            loadingPreview = false
        }
        let result = await Task.detached(priority: .utility) { readBrowserEntries(at: root) }.value
        if let error = result.error {
            if live {
                readError = Self.unreadableHint(for: error, path: root)
            }
            return
        }
        previewedVolume = root
        readError = nil
        previewEntries = Array(result.entries.prefix(4))
        Self.saveCache(previewEntries)
    }

    /// Persists the tile's preview entries so the next launch has something to show immediately.
    private static func saveCache(_ entries: [BrowserEntry]) {
        let rows: [[String: Any]] = entries.map {
            ["path": $0.url.path, "name": $0.name, "isDir": $0.isDir, "size": $0.size]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: rows) else { return }
        try? FileManager.default.createDirectory(at: Paths.cache, withIntermediateDirectories: true)
        try? data.write(to: Paths.filesPreviewCache, options: .atomic)
    }

    /// Turn a raw POSIX read failure on a mounted volume into something the user can act on. A
    /// macFUSE volume that is listed but returns "Device not configured" (ENXIO) is either a stale
    /// mount (the daemon self-heals it) or the macFUSE file system extension not being enabled.
    private static func unreadableHint(for error: String, path: String) -> String {
        let lower = error.lowercased()
        if lower.contains("not configured") || lower.contains("no such device") {
            return "\(path) is listed as mounted but can't be read (\(error)). The daemon will try to "
                + "remount it; if it persists, enable macFUSE's file system extension in System "
                + "Settings → General → Login Items & Extensions → File System Extensions, then "
                + "Unmount and Mount again."
        }
        return "Can't read \(path): \(error)"
    }
}

/// QuickLook thumbnails for the browser grid, cached so scrolling does not regenerate them.
@MainActor
private enum BrowserThumbnails {
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 500
        return cache
    }()

    static func thumbnail(for url: URL, size: CGFloat) async -> NSImage? {
        if let hit = cache.object(forKey: url.path as NSString) { return hit }
        let scale = NSScreen.main?.backingScaleFactor ?? 2
        let request = QLThumbnailGenerator.Request(fileAt: url,
                                                   size: CGSize(width: size, height: size),
                                                   scale: scale,
                                                   representationTypes: .all)
        let image: NSImage? = await withCheckedContinuation { continuation in
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { representation, _ in
                continuation.resume(returning: representation?.nsImage)
            }
        }
        if let image { cache.setObject(image, forKey: url.path as NSString) }
        return image
    }
}

/// One tile in the browser grid: a QuickLook thumbnail for files, a folder glyph for directories.
private struct BrowserCell: View {
    let entry: BrowserEntry
    fileprivate var _image: State<NSImage?> = State(initialValue: nil)
    fileprivate var _thumbLoaded: State<Bool> = State(initialValue: false)

    var body: some View {
        VStack(spacing: 6) {
            ZStack {
                if entry.isDir {
                    Color.secondary.opacity(0.10)
                    Image(systemName: "folder.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(Color.accentColor)
                } else if let image = _image.wrappedValue {
                    Color.secondary.opacity(0.10)
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .padding(4)
                } else if !_thumbLoaded.wrappedValue {
                    ShimmerBlock(cornerRadius: 10)
                        .overlay {
                            Image(systemName: "doc")
                                .font(.system(size: 26))
                                .foregroundStyle(.secondary.opacity(0.4))
                        }
                } else {
                    Color.secondary.opacity(0.10)
                    Image(systemName: "doc")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary.opacity(0.7))
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 96)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))

            Text(entry.name)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            Text(entry.isDir ? " " : ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .contentShape(Rectangle())
        .help(entry.name)
        .task(id: entry.url) {
            guard !entry.isDir else { return }
            _thumbLoaded.wrappedValue = false
            _image.wrappedValue = await BrowserThumbnails.thumbnail(for: entry.url, size: 160)
            _thumbLoaded.wrappedValue = true
        }
    }
}

/// Compact square cell for the Files tile's gallery preview: a QuickLook thumbnail for files, a
/// folder glyph for directories. Fills whatever frame the preview mosaic gives it.
private struct PhoneFileMosaicCell: View {
    let entry: BrowserEntry
    fileprivate var _image: State<NSImage?> = State(initialValue: nil)
    fileprivate var _thumbLoaded: State<Bool> = State(initialValue: false)

    var body: some View {
        ZStack {
            if entry.isDir {
                Color.primary.opacity(0.06)
                Image(systemName: "folder.fill")
                    .font(.system(size: 22))
                    .foregroundStyle(HomeTile.files.tint.opacity(0.9))
            } else if let image = _image.wrappedValue {
                Color.primary.opacity(0.06)
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else if !_thumbLoaded.wrappedValue {
                ShimmerBlock(cornerRadius: 10)
                    .overlay {
                        Image(systemName: "doc")
                            .font(.system(size: 16))
                            .foregroundStyle(.secondary.opacity(0.4))
                    }
            } else {
                Color.primary.opacity(0.06)
                Image(systemName: "doc")
                    .font(.system(size: 18))
                    .foregroundStyle(.secondary.opacity(0.7))
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .help(entry.name)
        .task(id: entry.url) {
            guard !entry.isDir else { return }
            _thumbLoaded.wrappedValue = false
            _image.wrappedValue = await BrowserThumbnails.thumbnail(for: entry.url, size: 120)
            _thumbLoaded.wrappedValue = true
        }
    }
}

/// Inline QuickLook preview for a single file of the mounted phone volume.
private struct QuickLookFileView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal) ?? QLPreviewView()
        view.autostarts = true
        view.previewItem = url as NSURL
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {
        view.previewItem = url as NSURL
    }
}

/// Full-window preview of one file, backed by QuickLook so images, videos, PDFs and text all work.
private struct BrowserPreviewSheet: View {
    @Environment(\.dismiss) private var dismiss
    let entry: BrowserEntry

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: entry.isDir ? "folder" : "doc").foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    NSWorkspace.shared.open(entry.url)
                } label: { Label("Open", systemImage: "arrow.up.forward.app") }
                    .controlSize(.small)
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
            .padding(12)
            Divider()
            QuickLookFileView(url: entry.url)
                .frame(minWidth: 640, minHeight: 460)
        }
        .frame(minWidth: 640, minHeight: 520)
    }
}

/// Browses a mounted phone volume in-app like the gallery: a thumbnail grid you can view
/// directly, drag files out to Finder, and drop files in from Finder to copy onto the phone.
/// Used both inline on the Home "Files" tile and inside a sheet from the Send files pane.
private struct PhoneFilesBrowser: View {
    @Environment(\.dismiss) private var dismiss
    let volumeRoot: String
    var showsDone: Bool = false
    fileprivate var _path: State<String>
    fileprivate var _entries: State<[BrowserEntry]> = State(initialValue: [])
    fileprivate var _loading: State<Bool> = State(initialValue: false)
    fileprivate var _error: State<String> = State(initialValue: "")
    fileprivate var _targeted: State<Bool> = State(initialValue: false)
    fileprivate var _busy: State<Bool> = State(initialValue: false)
    fileprivate var _status: State<String> = State(initialValue: "")
    fileprivate var _preview: State<BrowserEntry?> = State(initialValue: nil)

    init(volumeRoot: String, showsDone: Bool = false) {
        self.volumeRoot = volumeRoot
        self.showsDone = showsDone
        _path = State(initialValue: volumeRoot)
    }

    private var volumeName: String { (volumeRoot as NSString).lastPathComponent }

    /// Clickable trail from the volume root down to the folder being shown.
    private var crumbs: [(name: String, path: String)] {
        var result: [(name: String, path: String)] = [(volumeName, volumeRoot)]
        let current = _path.wrappedValue
        guard current != volumeRoot, current.hasPrefix(volumeRoot) else { return result }
        let relative = current.dropFirst(volumeRoot.count)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !relative.isEmpty else { return result }
        var accumulated = volumeRoot
        for part in relative.split(separator: "/") {
            accumulated = (accumulated as NSString).appendingPathComponent(String(part))
            result.append((String(part), accumulated))
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            content
        }
        .task(id: _path.wrappedValue) { await load() }
        .sheet(item: _preview.projectedValue) { entry in
            BrowserPreviewSheet(entry: entry)
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "internaldrive").foregroundStyle(.secondary)
                Text(volumeName).font(.headline).lineLimit(1)
                Spacer()
                if _busy.wrappedValue {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Copying…").font(.caption).foregroundStyle(.secondary)
                    }
                } else if _loading.wrappedValue {
                    ProgressView().controlSize(.small)
                }
                Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                    .buttonStyle(.borderless)
                    .help("Reload this folder")
                Button {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: _path.wrappedValue)])
                } label: { Label("Reveal in Finder", systemImage: "arrow.up.forward.app") }
                    .controlSize(.small)
                if showsDone {
                    Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
                }
            }
            HStack(spacing: 4) {
                Button { _path.wrappedValue = volumeRoot } label: { Image(systemName: "house") }
                    .buttonStyle(.borderless)
                    .disabled(_path.wrappedValue == volumeRoot)
                ForEach(crumbs.indices, id: \.self) { index in
                    if index > 0 {
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                    Button {
                        _path.wrappedValue = crumbs[index].path
                    } label: {
                        Text(crumbs[index].name).font(.caption).lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(index == crumbs.count - 1 ? Color.primary : Color.accentColor)
                }
                Spacer(minLength: 8)
                if !_status.wrappedValue.isEmpty {
                    Text(_status.wrappedValue).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .padding(12)
    }

    @ViewBuilder
    private var content: some View {
        ZStack {
            if _loading.wrappedValue && _entries.wrappedValue.isEmpty {
                ShimmerFilesGrid()
            } else if !_error.wrappedValue.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle")
                        .font(.system(size: 30))
                        .foregroundStyle(.orange)
                    Text(_error.wrappedValue)
                        .font(.callout)
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.secondary)
                    Button("Try again") { Task { await load() } }
                }
                .padding(30)
            } else if _entries.wrappedValue.isEmpty {
                VStack(spacing: 10) {
                    Image(systemName: "folder")
                        .font(.system(size: 34))
                        .foregroundStyle(.secondary.opacity(0.7))
                    Text("This folder is empty").font(.callout).foregroundStyle(.secondary)
                    Text("Drop files here from Finder to copy them onto the phone.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                grid
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(_targeted.wrappedValue ? Color.accentColor.opacity(0.08) : Color.clear)
        .overlay {
            if _targeted.wrappedValue {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 2, dash: [7, 5]))
                    .padding(8)
            }
        }
        .onDrop(of: [UTType.fileURL], isTargeted: _targeted.projectedValue) { providers in
            importDrop(providers)
        }
    }

    private var grid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 132, maximum: 184), spacing: 12)], spacing: 12) {
                ForEach(_entries.wrappedValue) { entry in
                    BrowserCell(entry: entry)
                        .onTapGesture { open(entry) }
                        .onDrag { NSItemProvider(contentsOf: entry.url) ?? NSItemProvider() }
                        .contextMenu {
                            Button("Open") { open(entry) }
                            if !entry.isDir {
                                Button("Preview") { _preview.wrappedValue = entry }
                            }
                            Button("Reveal in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([entry.url])
                            }
                        }
                }
            }
            .padding(14)
        }
    }

    private func open(_ entry: BrowserEntry) {
        if entry.isDir {
            _path.wrappedValue = entry.url.path
        } else {
            _preview.wrappedValue = entry
        }
    }

    @MainActor
    private func load() async {
        _loading.wrappedValue = true
        _error.wrappedValue = ""
        let target = _path.wrappedValue
        let result = await Task.detached(priority: .userInitiated) { readBrowserEntries(at: target) }.value
        _entries.wrappedValue = result.entries
        _error.wrappedValue = result.error ?? ""
        _loading.wrappedValue = false
    }

    private func importDrop(_ providers: [NSItemProvider]) -> Bool {
        let target = _path.wrappedValue
        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                var url: URL?
                if let data = item as? Data {
                    url = URL(dataRepresentation: data, relativeTo: nil)
                } else if let u = item as? URL {
                    url = u
                }
                if let url, url.isFileURL {
                    lock.lock(); urls.append(url); lock.unlock()
                }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            guard !urls.isEmpty else { return }
            copyInto(urls, target: target)
        }
        return true
    }

    private func copyInto(_ urls: [URL], target: String) {
        _busy.wrappedValue = true
        _status.wrappedValue = "Copying \(urls.count) item\(urls.count == 1 ? "" : "s")…"
        Task {
            let summary = await Task.detached(priority: .userInitiated) { () -> String in
                let manager = FileManager.default
                let destination = URL(fileURLWithPath: target)
                var copied = 0
                var failed = 0
                for url in urls {
                    var destinationURL = destination.appendingPathComponent(url.lastPathComponent)
                    var suffix = 2
                    while manager.fileExists(atPath: destinationURL.path) {
                        let base = url.deletingPathExtension().lastPathComponent
                        let ext = url.pathExtension
                        let name = ext.isEmpty ? "\(base) \(suffix)" : "\(base) \(suffix).\(ext)"
                        destinationURL = destination.appendingPathComponent(name)
                        suffix += 1
                    }
                    do {
                        try manager.copyItem(at: url, to: destinationURL)
                        copied += 1
                    } catch {
                        failed += 1
                    }
                }
                if copied == 0 { return "Could not copy the dropped items onto the phone." }
                return failed == 0
                    ? "Copied \(copied) item\(copied == 1 ? "" : "s") to the phone."
                    : "Copied \(copied); \(failed) failed."
            }.value
            _status.wrappedValue = summary
            _busy.wrappedValue = false
            await load()
        }
    }
}

/// The Files expanded view: the phone's macFUSE volumes with an inline gallery-style browser.
/// The daemon supervises the mount (so the volumes appear in the Finder sidebar on their own);
/// this pane reflects that state, drives Mount/Unmount, and browses the same volumes here —
/// reading the mount directly instead of going through the slower Finder sidebar.
private struct PhoneFilesPane: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }
    fileprivate var _storage: ObservedObject<PhoneStorageStore> = ObservedObject(wrappedValue: PhoneStorageStore.shared)
    private var storage: PhoneStorageStore { _storage.wrappedValue }
    fileprivate var _selected: State<String?> = State(initialValue: nil)

    private var connected: Bool { daemon.status?.connected == true }

    private var currentVolume: String? {
        if let selected = _selected.wrappedValue, storage.volumes.contains(selected) { return selected }
        return storage.volumes.first
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Group {
                if !connected {
                    notice("Connect your phone to browse its files and folders.",
                           systemImage: "wifi.exclamationmark")
                } else if !storage.available {
                    notice("The smartconnect-files helper was not found — reinstall the app to mount the phone's storage.",
                           systemImage: "exclamationmark.triangle")
                } else if storage.userUnmounted {
                    notice("The phone's storage is not mounted. Mount it to browse it here and in the Finder sidebar.",
                           systemImage: "externaldrive")
                } else if let error = storage.readError {
                    notice(error, systemImage: "exclamationmark.triangle")
                } else if let error = storage.lastError, !storage.mounting, !storage.live {
                    notice("Could not mount phone storage: \(error)", systemImage: "exclamationmark.triangle")
                } else if !storage.mounted || storage.volumes.isEmpty || !storage.live {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("Mounting phone storage in Finder sidebar…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.horizontal, 14)
                        ShimmerFilesGrid()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                } else if let volume = currentVolume {
                    VStack(spacing: 8) {
                        if storage.volumes.count > 1 { volumePicker }
                        PhoneFilesBrowser(volumeRoot: volume, showsDone: false)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        }
        .task {
            await storage.refresh()
            await storage.mountIfNeeded()
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                await storage.refresh()
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            Image(systemName: storage.live ? "externaldrive.fill.badge.checkmark" : "externaldrive")
                .font(.system(size: 22))
                .foregroundStyle(storage.live ? Color.green : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text("Phone storage").font(.headline)
                Text(statusText).font(.caption).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if storage.busy || storage.mounting {
                ProgressView().controlSize(.small)
            }
            Button { Task { await storage.refresh() } } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .help("Refresh the mount status")
            Button { Task { await storage.toggle() } } label: {
                Label(storage.mounted ? "Unmount" : "Mount",
                      systemImage: storage.mounted ? "eject" : "arrow.down.circle")
            }
            .buttonStyle(.bordered)
            .disabled(storage.busy || (!storage.mounted && !connected))
        }
    }

    private var statusText: String {
        if !connected { return "Connect your phone to mount its storage" }
        if storage.userUnmounted { return "Mounted in the Finder sidebar when on" }
        if !storage.mounted { return "Starting auto-mount…" }
        if !storage.live || storage.volumes.isEmpty { return "Mounting…" }
        return "In the Finder sidebar"
    }

    private var volumePicker: some View {
        Picker("Volume", selection: Binding(
            get: { currentVolume ?? "" },
            set: { _selected.wrappedValue = $0 }
        )) {
            ForEach(storage.volumes, id: \.self) { volume in
                Text((volume as NSString).lastPathComponent).tag(volume)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
    }

    private func notice(_ text: String, systemImage: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 30))
                .foregroundStyle(.secondary)
            Text(text)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(30)
    }
}

struct MainWindow: View {
    var body: some View {
        // Single-screen layout: the glass bento Home fills the window; its header and panes carry
        // Phone, Messages and Settings, so there is no sidebar/rail.
        HomeView()
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(.ultraThinMaterial)
    }
}

struct StreamsContent: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }
    fileprivate var _host: ObservedObject<StreamHost> = ObservedObject(wrappedValue: StreamHost.shared)
    private var host: StreamHost { _host.wrappedValue }
    fileprivate var _search: State<String> = State(initialValue: "")
    private var search: String { _search.wrappedValue }

    private var filtered: [StreamHost.StreamApp] {
        host.apps.filter {
            search.isEmpty
                || $0.name.localizedCaseInsensitiveContains(search)
                || $0.pkg.localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // The section labels ("Streams", "Apps from the phone") stay off the page — the app
            // grid follows the connection info directly, with Refresh riding the search row.
            HStack(spacing: 8) {
                if !host.apps.isEmpty {
                    TextField("Search", text: _search.projectedValue)
                        .textFieldStyle(.roundedBorder)
                } else {
                    Spacer()
                }
                Button {
                    host.requestApps()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .labelStyle(.iconOnly)
                .disabled(daemon.status?.connected != true)
            }
            // One shared scroll (the page's outer ScrollView owns scrolling here; a nested
            // scroll pane with 100+ apps would trap the mouse wheel).
            LazyVStack(alignment: .leading, spacing: 6) {
                if !host.streamList.isEmpty {
                    ForEach(host.streamList, id: \.sid) { s in
                        HStack(spacing: 8) {
                            Image(systemName: "rectangle.inset.bottomleft.filled")
                                .foregroundStyle(.secondary)
                            Text(s.title).lineLimit(1)
                            Spacer()
                            Button("Close") { host.closeStream(s.sid) }
                        }
                        .font(.callout)
                    }
                    Divider().padding(.vertical, 8)
                }
                if host.apps.isEmpty {
                    Text(daemon.status?.connected == true
                         ? "No app list yet — the phone sends it shortly after connecting; Refresh asks again."
                         : "Connect the phone to load its apps.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    StreamAppSections(apps: filtered, cellMin: 112, twoLineName: true) { app in
                        host.startApp(app)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.bottom, 12)
        }
        .onAppear { host.requestAppsIfStale() }
    }
}

struct PhoneView: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }
    fileprivate var _host: ObservedObject<StreamHost> = ObservedObject(wrappedValue: StreamHost.shared)
    private var host: StreamHost { _host.wrappedValue }
    fileprivate var _cc: ObservedObject<CrossControlController> = ObservedObject(wrappedValue: CrossControlController.shared)
    private var cc: CrossControlController { _cc.wrappedValue }
    fileprivate var _showPairing: State<Bool> = State(initialValue: false)
    @State private var castRunning = false
    @State private var speakerRunning = false
    @State private var displayRunning = false
    @State private var displayMode = UserDefaults.standard.string(forKey: "phoneDisplayMode") ?? "mirror"

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(spacing: 14) {
                    Image(systemName: daemon.status?.connected == true ? "iphone.radiowaves.left.and.right" : "iphone.slash")
                        .font(.system(size: 28))
                        .foregroundStyle(daemon.status?.connected == true ? .green : .secondary)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(daemon.status?.name ?? "No phone paired").font(.title2.bold())
                        Text(daemon.status?.connected == true ? (daemon.status?.model ?? "Connected") : "Not connected")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }

                HStack(spacing: 24) {
                    if let s = daemon.status {
                        InfoTile(title: "Battery", value: s.battery.map { "\($0)%" } ?? "—", icon: "battery.75")
                        InfoTile(title: "Wi-Fi", value: s.wifi ? "On" : "Off", icon: "wifi")
                        InfoTile(title: "Bluetooth", value: s.bluetooth ? "On" : "Off", icon: "dot.radiowaves.left.and.right")
                    }
                    InfoTile(title: "PC IP", value: daemon.status?.pcAddress ?? "—", icon: "desktopcomputer")
                }

                // Call card: iPhone-calling style. Ringing first (Accept/Decline), then ongoing (End).
                if let call = daemon.ringingCall {
                    CallCardView(note: call, compact: false)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 12)
                            .fill(Color.green.opacity(0.10)))
                        .overlay(RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color.green.opacity(0.35)))
                } else if let call = daemon.ongoingCall {
                    CallCardView(note: call, compact: false)
                        .padding(12)
                        .background(RoundedRectangle(cornerRadius: 12)
                            .fill(Color.secondary.opacity(0.08)))
                        .overlay(RoundedRectangle(cornerRadius: 12)
                            .strokeBorder(Color.primary.opacity(0.07)))
                }

                HStack {
                    if daemon.status?.connected == true {
                        let dndOn = daemon.status?.dnd == true
                        Button {
                            Task { _ = await daemon.setDnd(!dndOn) }
                        } label: {
                            Label(dndOn ? "DND On" : "DND",
                                  systemImage: dndOn ? "moon.fill" : "moon")
                        }
                        .help("Do Not Disturb: stop phone notifications on this Mac")
                    } else {
                        Button("Connect") { daemon.connect() }
                            .keyboardShortcut(.defaultAction)
                    }
                    Button("Pair new phone…") {
                        _showPairing.wrappedValue = true
                        daemon.pair()
                    }
                    // The stream starts sit right here with them instead of further down the
                    // Streams section (disabled until the phone answers).
                    Button {
                        host.startView(1)
                    } label: {
                        Label("Mirror screen", systemImage: "play.rectangle")
                    }
                    .disabled(daemon.status?.connected != true)
                    Button {
                        host.startView(2)
                    } label: {
                        Label("Mobile desktop", systemImage: "desktopcomputer")
                    }
                    .disabled(daemon.status?.connected != true)
                    Button {
                        displayMode = "mirror"
                        Task {
                            displayRunning = await daemon.toggleDisplay(mode: "mirror")
                            if displayRunning { displayMode = "mirror" }
                        }
                    } label: {
                        Label(displayRunning && displayMode == "mirror" ? "Stop main display" : "Main display",
                              systemImage: "display")
                    }
                    .disabled(daemon.status?.connected != true)
                    .help("Show this Mac's main screen on the phone (tap/drag there controls this Mac)")
                    Button {
                        displayMode = "extend"
                        Task {
                            displayRunning = await daemon.toggleDisplay(mode: "extend")
                            if displayRunning { displayMode = "extend" }
                        }
                    } label: {
                        Label(displayRunning && displayMode == "extend" ? "Stop extend display" : "Extend display",
                              systemImage: "display.2")
                    }
                    .disabled(daemon.status?.connected != true)
                    .help("Create a virtual display at the phone's size as this Mac's second screen, shown on the phone")
                    .onAppear {
                        Task {
                            let st = await daemon.displayStatus()
                            displayRunning = st["running"] as? Bool == true
                            if let m = st["mode"] as? String { displayMode = m }
                        }
                    }
                    // Cast to TV: macOS has no Miracast sender, so this launches the
                    // external MirrorCast app (DLNA) when installed — see CastLauncher.
                    Button {
                        daemon.lastMessage = CastLauncher.toggle()
                        castRunning = CastLauncher.isRunning
                    } label: {
                        Label(castRunning ? "Stop Cast" : "Cast to TV", systemImage: "tv")
                    }
                    .help("Mirror this Mac's screen to a smart TV via MirrorCast (DLNA); installs separately")
                    .onAppear { castRunning = CastLauncher.isRunning }
                    // Phone audio: launches the external mini-speakers A2DP sink so the
                    // phone's media sound plays on this Mac (see SpeakerLauncher).
                    Button {
                        Task {
                            daemon.lastMessage = await Task.detached { SpeakerLauncher.toggle() }.value
                            speakerRunning = SpeakerLauncher.isRunning()
                        }
                    } label: {
                        Label(speakerRunning ? "Phone Audio On" : "Phone Audio",
                              systemImage: speakerRunning ? "speaker.wave.2.fill" : "speaker.wave.2")
                    }
                    .help("Play the phone's media audio on this Mac via the mini-speakers Bluetooth sink (one-time setup in its README)")
                    .onAppear { speakerRunning = SpeakerLauncher.isRunning() }
                    // Cross Control: same toggle the Windows app shows. Push the pointer
                    // into the right screen edge to take over the phone, push back (or
                    // Ctrl+Alt+Esc) to return. Needs Accessibility permission.
                    Button {
                        cc.setEnabled(!cc.enabled)
                    } label: {
                        Label(cc.enabled ? "Cross Control On" : "Cross Control",
                              systemImage: cc.enabled ? "mouse.fill" : "mouse")
                    }
                    .disabled(daemon.status?.connected != true)
                    .help("Control the phone with this Mac's mouse and keyboard: push the pointer into the right screen edge")
                    Spacer()
                    if daemon.online {
                        Label("Daemon running", systemImage: "checkmark.circle")
                            .font(.caption).foregroundStyle(.secondary)
                    } else {
                        Button { daemon.startDaemon() } label: {
                            Label("Daemon not running — Start", systemImage: "play.circle.fill")
                                .font(.caption).foregroundStyle(.orange)
                        }
                        .buttonStyle(.borderless)
                        .help("The smartconnectd daemon is not running — click to start it")
                    }
                }

                if let message = daemon.lastMessage, !message.isEmpty {
                    Text(message).font(.callout).foregroundStyle(.secondary)
                }

                if !cc.statusText.isEmpty || !cc.accessibilityTrusted {
                    HStack(spacing: 8) {
                        if !cc.accessibilityTrusted {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                        if !cc.statusText.isEmpty {
                            Text(cc.statusText).font(.callout).foregroundStyle(.secondary)
                        }
                        if !cc.accessibilityTrusted {
                            Button("Open Accessibility Settings") { cc.openAccessibilitySettings() }
                                .buttonStyle(.link)
                        }
                    }
                }

                Divider()
                StreamsContent()
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .top)
        }
        .sheet(isPresented: _showPairing.projectedValue) {
            PairingView(payload: daemon.status?.pairingPayload)
                .frame(width: 460, height: 560)
        }
        // Once the scanned phone connects, the QR has done its job: close the sheet instead of
        // leaving it up until the user finds Done.
        .onChange(of: daemon.status?.connected) { connected in
            if connected == true, _showPairing.wrappedValue {
                _showPairing.wrappedValue = false
            }
        }
    }
}

/// A dummy Motorola Edge 70 for the Phone tab: the phone's body shape, its punch-hole camera and
/// home indicator, and inside it the phone's own wallpaper (service 25 `cmd 2`; the daemon saves
/// it under the runtime dir and publishes the path as `wallpaper` in the status), a live clock and
/// the battery/Wi-Fi/unread bits the daemon tracks. Replaces the plain phone logo.
struct Edge70PhoneView: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }

    /// The edge 70's screen is 1220 x 2712 px (the mirror's native capture); the card keeps that
    /// aspect so the phone looks like the phone.
    private static let screenAspect: CGFloat = 2712.0 / 1220.0
    private static let width: CGFloat = 200
    private static let bezel: CGFloat = 7
    static let timeText: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .none
        f.timeStyle = .short
        return f
    }()

    private var wallpaper: NSImage? {
        guard let raw = daemon.status?.wallpaper else { return nil }
        // The daemon appends `?md5` for its own QML cache busting; load the real path.
        let path = raw.split(separator: "?").first.map(String.init) ?? raw
        return NSImage(contentsOfFile: path)
    }

    var body: some View {
        VStack(spacing: 6) {
            TimelineView(.periodic(from: Date.now, by: 5)) { context in
                screen(context.date)
                    .id(daemon.status?.wallpaper) // the daemon busts the cache with `?md5`
            }
            Text("Motorola edge 70").font(.caption2).foregroundStyle(.secondary)
        }
    }

    private func screen(_ date: Date) -> some View {
        // Keep the geometry honest: the screen is the inner size, the body is that plus the
        // bezel on every side. (The old code sized the screen as the body and then padded the
        // body outwards, which stretched the wallpaper and pushed the body past its layout box.)
        let inner = Self.width - Self.bezel * 2
        let innerHeight = inner * Self.screenAspect
        let bodyHeight = innerHeight + Self.bezel * 2
        return ZStack {
            if let img = wallpaper {
                Image(nsImage: img).resizable().scaledToFill()
            } else {
                LinearGradient(stops: [
                    .init(color: Color(white: 0.3), location: 0),
                    .init(color: .black, location: 1),
                ], startPoint: .top, endPoint: .bottom)
                VStack(spacing: 4) {
                    Image(systemName: daemon.status?.connected == true ? "iphone" : "iphone.slash")
                        .font(.system(size: 30))
                        .foregroundStyle(.white.opacity(0.65))
                    Text(daemon.status?.connected == true
                         ? "Wallpaper arrives from the phone"
                         : "Connect the phone to see its wallpaper")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.55))
                }
            }

            if daemon.status?.connected == true || wallpaper != nil {
                // Lock-screen clock (a modern Android screen with the time over the wallpaper).
                VStack(spacing: 2) {
                    Text(Self.timeText.string(from: date))
                        .font(.system(size: 40, weight: .medium, design: .default))
                        .foregroundStyle(.white)
                        .shadow(color: .black.opacity(0.55), radius: 3, y: 1)
                    VStack(spacing: 0) {
                        if let s = daemon.status, let unread = s.unread, unread > 0 {
                            Text("\(unread) unread").font(.caption2).foregroundStyle(.white.opacity(0.85))
                                .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                        }
                    }.padding(.top, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 46)

                // Status bar.
                HStack(spacing: 5) {
                    Text(String(Self.timeText.string(from: date).dropLast(3)))
                        .font(.system(size: 10, weight: .medium))
                    Spacer()
                    if daemon.status?.wifi == true {
                        Image(systemName: "wifi").font(.system(size: 9))
                    }
                    if let s = daemon.status, let b = s.battery {
                        Image(systemName: s.charging ? "bolt" : (b > 50 ? "battery.75" : "battery.25"))
                            .font(.system(size: 10))
                        Text("\(b)%").font(.system(size: 9, weight: .medium))
                    }
                }
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.55), radius: 2, y: 1)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .padding(.top, 14)

                // Home gesture bar.
                RoundedRectangle(cornerRadius: 2)
                    .fill(.white.opacity(0.85))
                    .frame(width: 56, height: 4)
                    .frame(maxHeight: .infinity, alignment: .bottom)
                    .padding(.bottom, 8)
            }

            // Punch-hole camera, top center like the edge 70.
            Circle()
                .fill(Color(white: 0.05))
                .overlay(Circle().strokeBorder(.white.opacity(0.25), lineWidth: 1))
                .frame(width: 14, height: 14)
                .frame(maxHeight: .infinity, alignment: .top)
                .padding(.top, 10)
        }
        .frame(width: inner, height: innerHeight)
        .clipShape(RoundedRectangle(cornerRadius: 26, style: .continuous))
        .frame(width: Self.width, height: bodyHeight)
        .background(
            RoundedRectangle(cornerRadius: 33, style: .continuous)
                .fill(LinearGradient(stops: [
                    .init(color: Color(white: 0.24), location: 0),
                    .init(color: Color(white: 0.12), location: 1),
                ], startPoint: .topLeading, endPoint: .bottomTrailing))
                .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 33, style: .continuous)
                .strokeBorder(.black.opacity(0.55), lineWidth: 1)
        )
    }
}

struct InfoTile: View {
    let title: String
    let value: String
    let icon: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(title, systemImage: icon).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.title3.monospacedDigit())
        }
        .frame(minWidth: 90, alignment: .leading)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
    }
}

struct PairingView: View {
    let payload: String?
    var _dismiss = Environment(\.dismiss)

    var body: some View {
        VStack(spacing: 14) {
            Text("Pair with Smart Connect").font(.title2.bold())
            if let payload, let image = QRCode.image(for: payload) {
                Image(nsImage: image)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 300, height: 300)
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 12).fill(.white))
            } else {
                ProgressView("Waiting for the daemon…").frame(width: 300, height: 300)
            }
            Text("The code refreshes every few minutes.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Button("Copy payload") {
                    if let payload {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(payload, forType: .string)
                    }
                }
                Button("Done") { _dismiss.wrappedValue() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
    }
}

enum QRCode {
    static func image(for payload: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}

/// Per-app notification sync: one switch per phone app, backed by the daemon's
/// `notif_mute` list (shared with the control socket). Muted apps raise no
/// banners (the daemon drops them) and are hidden from every list in the app.
private struct NotificationAppsView: View {
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }
    fileprivate var _host: ObservedObject<StreamHost> = ObservedObject(wrappedValue: StreamHost.shared)
    private var host: StreamHost { _host.wrappedValue }
    @State private var searchText = ""

    private struct Row: Identifiable {
        var pkg: String
        var name: String
        var id: String { pkg }
    }

    private var rows: [Row] {
        var byPkg: [String: String] = [:]
        for app in host.apps {
            byPkg[app.pkg] = app.name
        }
        for note in daemon.allRecentNotifications where !note.pkg.isEmpty {
            if byPkg[note.pkg] == nil {
                byPkg[note.pkg] = note.app.isEmpty ? note.pkg : note.app
            }
        }
        for pkg in daemon.mutedApps where byPkg[pkg] == nil {
            byPkg[pkg] = pkg
        }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return byPkg.map { Row(pkg: $0.key, name: $0.value) }
            .filter { q.isEmpty || $0.name.lowercased().contains(q) || $0.pkg.lowercased().contains(q) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Notification sync per app").font(.headline)
                Spacer()
                Button("Turn all off") {
                    let pkgs = rows.map(\.pkg)
                    Task { for pkg in pkgs { await daemon.setAppMuted(pkg, true) } }
                }
                .controlSize(.small)
                .disabled(rows.isEmpty)
                Button("Turn all on") {
                    let pkgs = Array(daemon.mutedApps)
                    Task { for pkg in pkgs { await daemon.setAppMuted(pkg, false) } }
                }
                .controlSize(.small)
                .disabled(daemon.mutedApps.isEmpty)
            }
            TextField("Search apps…", text: $searchText)
                .textFieldStyle(.roundedBorder)
            if rows.isEmpty {
                Text("No apps yet — connect the phone and wait for its app list or a first notification.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(rows) { row in
                            HStack(spacing: 10) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(row.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                                    Text(row.pkg).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { !daemon.mutedApps.contains(row.pkg) },
                                    set: { on in Task { await daemon.setAppMuted(row.pkg, !on) } }
                                ))
                                .labelsHidden()
                                .toggleStyle(.switch)
                                .controlSize(.small)
                            }
                            .padding(.vertical, 3)
                        }
                    }
                }
            }
            Text("Off hides that app's banners and list entries on this Mac. The phone keeps its own notification settings; this list is stored in the daemon (`notif-mute.json`).")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(20)
        .frame(width: 560, height: 520)
        .onAppear { Task { await daemon.refreshMutedApps() } }
    }
}

struct NotificationsView: View {
    let embedded: Bool
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }

    init(embedded: Bool = false) {
        self.embedded = embedded
    }
    fileprivate var _replying: State<PhoneNotification?> = State(initialValue: nil)
    private var replying: PhoneNotification? {
        get { _replying.wrappedValue }
        nonmutating set { _replying.wrappedValue = newValue }
    }
    fileprivate var _replyText: State<String> = State(initialValue: "")
    private var replyText: String {
        get { _replyText.wrappedValue }
        nonmutating set { _replyText.wrappedValue = newValue }
    }
    /// Keys whose "Copy OTP" pill just showed "Copied"; reset after 1.5 s (Messages-page style).
    fileprivate var _copied: State<Set<String>> = State(initialValue: [])
    private var copied: Set<String> { _copied.wrappedValue }
    fileprivate var _showApps: State<Bool> = State(initialValue: false)
    private var showApps: Bool {
        get { _showApps.wrappedValue }
        nonmutating set { _showApps.wrappedValue = newValue }
    }

    var body: some View {
        let all = daemon.recentNotifications
        let fresh = all.filter { !daemon.handledKeys.contains($0.key) }
        let handled = all.filter { daemon.handledKeys.contains($0.key) }
        return VStack(alignment: .leading, spacing: 14) {
            notificationHeader(fresh: fresh, handled: handled, all: all)
            if all.isEmpty {
                emptyState
            } else {
                // Untouched notifications stay on top; the opened/replied/dismissed ones move to
                // an "Earlier" section and stay listed until cleared.
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        if !fresh.isEmpty {
                            sectionLabel("New", detail: "\(fresh.count)")
                            ForEach(fresh) { note in
                                noteCard(note, isHandled: false)
                            }
                        }
                        if !handled.isEmpty {
                            sectionLabel("Earlier", detail: "opened, replied to or dismissed")
                                .padding(.top, fresh.isEmpty ? 0 : 6)
                            ForEach(handled) { note in
                                noteCard(note, isHandled: true)
                            }
                        }
                    }
                    .padding(.horizontal, 2)
                    .padding(.vertical, 4)
                }
            }
        }
        .padding(embedded ? 4 : 12)
        .sheet(item: _replying.projectedValue) { note in
            VStack(alignment: .leading, spacing: 12) {
                Text(note.title).font(.headline)
                Text(note.body).font(.callout).foregroundStyle(.secondary).lineLimit(6)
                TextField("Reply…", text: _replyText.projectedValue, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(3...6)
                HStack {
                    Spacer()
                    Button("Cancel") { replying = nil }
                    Button("Send") {
                        daemon.reply(key: note.key, text: replyText)
                        replying = nil
                    }
                    .keyboardShortcut(.defaultAction)
                    .disabled(replyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding(20)
            .frame(width: 420)
        }
        .sheet(isPresented: _showApps.projectedValue) {
            NotificationAppsView()
                .environmentObject(daemon)
        }
        .onAppear { Task { await daemon.refreshMutedApps() } }
    }

    /// A roomy header: page title when standalone, or a quiet summary when a Home pane already
    /// shows the title, plus the glass Clear handled pill.
    private func notificationHeader(fresh: [PhoneNotification], handled: [PhoneNotification],
                                    all: [PhoneNotification]) -> some View {
        HStack(alignment: .center, spacing: 10) {
            if !embedded {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Phone notifications").font(.title2.bold())
                    if !all.isEmpty {
                        Text(all.count == 1 ? "1 notification" : "\(all.count) notifications")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                }
            } else if !all.isEmpty {
                HStack(spacing: 6) {
                    Circle()
                        .fill(fresh.isEmpty ? Color.secondary.opacity(0.5) : Color.accentColor)
                        .frame(width: 8, height: 8)
                    Text(fresh.isEmpty ? "All caught up" : "\(fresh.count) new")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(fresh.isEmpty ? .secondary : .primary)
                    if !handled.isEmpty {
                        Text("· \(handled.count) earlier")
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Spacer(minLength: 0)
            Button {
                showApps = true
            } label: {
                Label("Apps", systemImage: "bell.slash")
                    .font(.system(size: 12.5, weight: .medium))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
            }
            .buttonStyle(.plain)
            .glassSurface(cornerRadius: 12, interactive: true)
            .help("Notification sync per app — turn individual apps off")
            if !handled.isEmpty {
                Button {
                    daemon.removeAllHandled()
                } label: {
                    Label("Clear handled", systemImage: "checkmark.circle")
                        .font(.system(size: 12.5, weight: .medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                }
                .buttonStyle(.plain)
                .glassSurface(cornerRadius: 12, interactive: true)
                .help("Remove opened, replied to or dismissed notifications")
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "bell.slash")
                .font(.system(size: 28, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 68, height: 68)
                .glassSurface(cornerRadius: 34)
            VStack(spacing: 5) {
                Text("No notifications").font(.title3.weight(.semibold))
                Text("Notifications from the phone appear here while it is connected.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.bottom, 24)
    }

    private func sectionLabel(_ title: String, detail: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
            Text(detail)
                .font(.system(size: 11.5))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 4)
    }

    /// A single notification card: generous padding, a 42 pt source icon, readable title/body
    /// hierarchy, and glass action pills in a footer row.
    private func noteCard(_ note: PhoneNotification, isHandled: Bool) -> some View {
        Group {
            if note.isCall == true {
                callCard(note, isHandled: isHandled)
            } else {
                standardCard(note, isHandled: isHandled)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassSurface(cornerRadius: 20, tint: isHandled ? nil : Color.accentColor.opacity(0.05))
        .opacity(isHandled ? 0.72 : 1)
    }

    private func standardCard(_ note: PhoneNotification, isHandled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                NotificationSourceIcon(iconPath: note.icon, pkg: note.pkg, app: note.app, size: 42)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(alignment: .center, spacing: 8) {
                        Text(note.app.isEmpty ? "Notification" : note.app)
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if isHandled {
                            Text("Handled")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 2)
                                .background(Capsule().fill(Color.primary.opacity(0.07)))
                        }
                        Spacer(minLength: 4)
                        if !note.pkg.isEmpty {
                            Button {
                                Task { await daemon.setAppMuted(note.pkg, true) }
                            } label: {
                                Image(systemName: "bell.slash")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.secondary)
                                    .frame(width: 24, height: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .help("Turn off notifications from \(note.app.isEmpty ? note.pkg : note.app)")
                            .accessibilityLabel("Turn off notifications from this app")
                        }
                        if isHandled {
                            removeButton(note)
                        }
                    }
                    if !note.title.isEmpty {
                        Text(note.title)
                            .font(.system(size: 15.5, weight: .semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if !note.body.isEmpty {
                        Text(note.body)
                            .font(.system(size: 13.5))
                            .foregroundStyle(.primary.opacity(0.8))
                            .lineLimit(6)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                }
            }
            if !isHandled {
                actionRow(note)
                    .padding(.leading, 56)
            }
        }
    }

    private func callCard(_ note: PhoneNotification, isHandled: Bool) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 10) {
                CallCardView(note: note, compact: true)
                if isHandled {
                    removeButton(note)
                }
            }
            if !note.body.isEmpty && note.body != note.title {
                Text(note.body)
                    .font(.system(size: 13.5))
                    .foregroundStyle(.primary.opacity(0.8))
                    .lineLimit(4)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.leading, 56)
            }
        }
    }

    private func actionRow(_ note: PhoneNotification) -> some View {
        HStack(spacing: 8) {
            if let code = OTPFinder.otp(in: note.body) {
                copyPill(note: note, code: code,
                         copied: copied, markCopied: { key in
                             _copied.wrappedValue.insert(key)
                             DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                 _copied.wrappedValue.remove(key)
                             }
                         })
            }
            Spacer(minLength: 0)
            if note.replyable {
                actionPill("Reply", icon: "arrowshape.turn.up.left.fill") {
                    replying = note
                    replyText = ""
                }
            }
            actionPill("Open", icon: "arrow.up.right.square") {
                daemon.openOnPhone(key: note.key, service: note.service, app: note.app, pkg: note.pkg)
            }
        }
    }

    private func actionPill(_ title: String, icon: String,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.system(size: 12.5, weight: .medium))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
        }
        .buttonStyle(.plain)
        .glassSurface(cornerRadius: 12, interactive: true)
    }

    private func removeButton(_ note: PhoneNotification) -> some View {
        Button {
            daemon.removeNote(key: note.key)
        } label: {
            Image(systemName: "xmark")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Color.primary.opacity(0.07)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Remove notification")
        .accessibilityLabel("Remove notification")
    }
}

// NOTE: The manual State / EnvironmentObject wrappers below are required by the Command Line
// Tools toolchain, which has no SwiftUI attribute macros.

/// One-time-code extraction for Messages: the keyword (otp/passcode/password/pin/code) has to
/// appear within 40 characters before the first 4-8 digit group (spaces and single dashes inside
/// are tolerated), or the whole body is just the code. Transaction ids and dates don't match
/// because they lack the keyword. Verified patterns: "verification code is 123456", "OTP 9724",
/// a bare "123456", "123 456", "code expires in 10 min: 7-8-1-2", "otp: 482-913", "PIN 9911";
/// rejected: "txn 998877", "meet at 5 near gate 4", "555-77 is reserved for help".
enum OTPFinder {
    static func otp(in text: String) -> String? { match(in: text)?.code }

    /// The same text with its code hidden: digits become bullets (separators stay, so
    /// "pin 123-456" reads as "pin •••-•••"). A sensitive banner shows this instead of the
    /// message, so no code is ever on screen while the code itself goes to the clipboard.
    static func masked(_ text: String) -> String? {
        guard let (range, _) = match(in: text) else { return nil }
        let hit = String(text[range])
        return text.replacingCharacters(in: range, with: String(hit.map { $0.isNumber ? "•" : $0 }))
    }

    /// The digit group the keyword points at (or a body that is only digits), with its place in
    /// the text so `masked` can hide exactly that group.
    private static func match(in text: String) -> (range: Range<String.Index>, code: String)? {
        guard text.count < 600 else { return nil }
        func normalize(_ raw: String) -> String? {
            let digits = raw.filter(\.isNumber)
            return (4...8).contains(digits.count) ? digits : nil
        }
        guard let keyword = try? NSRegularExpression(pattern: "(?i)(otp|passcode|password|pin|code)"),
              let group = try? NSRegularExpression(pattern: "[0-9][0-9 -]{2,9}[0-9]") else { return nil }
        let full = NSRange(text.startIndex..., in: text)
        var kwEnds: [Int] = []
        keyword.enumerateMatches(in: text, options: [], range: full) { m, _, _ in
            if let m { kwEnds.append(m.range.upperBound) }
        }
        var hit: NSRange?
        var hitCode: String?
        group.enumerateMatches(in: text, options: [], range: full) { m, _, stop in
            guard let m, let range = Range(m.range, in: text) else { return }
            let start = m.range.location
            guard kwEnds.contains(where: { start - $0 <= 40 && start >= $0 - 2 }) else { return }
            if let code = normalize(String(text[range])) {
                hit = m.range
                hitCode = code
                stop.pointee = true
            }
        }
        if let hit, let code = hitCode, let range = Range(hit, in: text) {
            return (range, code)
        }
        if let bare = try? NSRegularExpression(pattern: "^[0-9][0-9 -]{2,9}[0-9]$"),
           let m = bare.firstMatch(in: text, options: [], range: full),
           let range = Range(m.range, in: text),
           let code = normalize(String(text[range])) {
            return (range, code)
        }
        return nil
    }

    static func copyToPasteboard(_ code: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code, forType: .string)
    }
}

/// The one-tap copy pill for a notification row that carries a one-time code: shows
/// "Copy OTP" with the code beside it (same look as the Messages page), flips to
/// "Copied ✓" for a moment, and copies with `OTPFinder`. It never opens the phone.
private func copyPill(note: PhoneNotification, code: String, copied: Set<String>,
                      markCopied: @escaping (String) -> Void) -> some View {
    let done = copied.contains(note.key)
    return HStack(spacing: 6) {
        Image(systemName: done ? "checkmark" : "lock_shield")
            .foregroundStyle(done ? Color.green : Color.accentColor)
        Text(code).font(.caption).fontWeight(.semibold)
        Button {
            OTPFinder.copyToPasteboard(code)
            markCopied(note.key)
        } label: {
            Label(done ? "Copied" : "Copy OTP",
                  systemImage: done ? "checkmark" : "doc.on.doc")
                .font(.caption2)
        }
        .buttonStyle(.bordered)
        .tint(done ? .green : .accentColor)
    }
}

/// Renders a message body as an `AttributedString` with tappable links (blue + underlined, the
/// hyperlink convention). Sent bubbles keep white text on the accent background, so their links
/// stay white with an underline instead of blue-on-blue.
enum LinkText {
    static let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.link.rawValue)

    static func body(_ text: String, sent: Bool) -> AttributedString {
        let color = NSColor(sent ? Color.white : Color.blue)
        let attr = NSMutableAttributedString(string: text)
        if let detector,
           text.count < 2000 {
            let full = NSRange(text.startIndex..., in: text)
            for m in detector.matches(in: text, range: full) {
                guard let url = m.url,
                      url.scheme == "http" || url.scheme == "https" || url.scheme == "mailto" else { continue }
                attr.addAttribute(.link, value: url, range: m.range)
                attr.addAttribute(.foregroundColor, value: color, range: m.range)
                attr.addAttribute(.underlineStyle, value: NSUnderlineStyle.single.rawValue, range: m.range)
            }
        }
        return (try? AttributedString(attr, including: \.appKit)) ?? AttributedString(text)
    }
}

struct SMSThreadsReply: Codable {
    var ok: Bool?
    var enabled: Bool?
    var message: String?
}

/// One message in a conversation, as kept by the daemon (`Msg` in `src/sms.rs`).
struct SMSMsg: Hashable {
    var id: Int
    var kind: Int
    var sent: Bool
    var body: String
    var date: Int
    var read: Bool

    /// `messageType`: 1 = received, 2 = sent (the phone's own encoding).
    init?(_ d: [String: Any]) {
        guard let id = d["id"] as? Int, let body = d["body"] as? String else { return nil }
        self.id = id
        self.kind = (d["kind"] as? Int) ?? 1
        self.sent = (d["message_type"] as? Int) == 2
        self.body = body
        self.date = (d["date"] as? Int) ?? Int((d["date"] as? Double) ?? 0)
        self.read = (d["read"] as? Int).map { $0 != 0 } ?? (d["read"] as? Bool) ?? true
    }
}

/// The Messages page (the Windows app's Messages): the phone's SMS grouped in conversations.
/// The daemon folds the flat wire beans into `sms_state`; the page talks to it through the
/// `sms_threads` / `sms_thread` / `sms_send` / `sms_mark_read` control commands. MMS bodies are
/// included; media parts are not shown yet.
struct MessagesView: View {
    let embedded: Bool
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }

    init(embedded: Bool = false) {
        self.embedded = embedded
    }

    fileprivate var _threads: State<[[String: Any]]> = State(initialValue: [])
    private var threads: [[String: Any]] { _threads.wrappedValue }
    fileprivate var _selected: State<String?> = State(initialValue: nil)
    private var selected: String? { _selected.wrappedValue }
    fileprivate var _messages: State<[SMSMsg]> = State(initialValue: [])
    private var messages: [SMSMsg] { _messages.wrappedValue }
    fileprivate var _draft: State<String> = State(initialValue: "")
    private var draft: String { _draft.wrappedValue }
    fileprivate var _error: State<String?> = State(initialValue: nil)
    private var error: String? {
        get { _error.wrappedValue }
        nonmutating set { _error.wrappedValue = newValue }
    }
    fileprivate var _copiedId: State<Int?> = State(initialValue: nil)
    private var copiedId: Int? { _copiedId.wrappedValue }
    fileprivate var _bridge: ObservedObject<WindowActionBridge> = ObservedObject(wrappedValue: WindowActionBridge.shared)
    private var bridge: WindowActionBridge { _bridge.wrappedValue }

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.doesRelativeDateFormatting = true
        f.dateStyle = .short
        f.timeStyle = .short
        return f
    }()

    private var bodyLayout: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if !embedded {
                    Text("Messages").font(.title2.bold())
                }
                Spacer()
                if let message = error, !message.isEmpty {
                    Text(message).font(.caption).foregroundStyle(.orange)
                }
                Button {
                    Task { await refreshThreads(sync: true); await refreshThread(sync: false) }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .controlSize(.small)
                .disabled(daemon.status?.connected != true)
            }

            if daemon.status?.connected != true, !threads.isEmpty {
                Text("Showing saved messages. Connect the phone to sync or send.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack(alignment: .top, spacing: 0) {
                threadList
                    .frame(width: 252)
                Divider()
                chatPane
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
            .frame(minHeight: 340)
            .frame(maxHeight: .infinity)
        }
        .padding(embedded ? 0 : 8)
        .onAppear { Task { await refreshThreads(sync: true); await refreshThread(sync: false) } }
        .onAppear {
            if let thread = bridge.requestedThread, !thread.isEmpty {
                bridge.requestedThread = nil
                _selected.wrappedValue = thread
                Task { await refreshThread(sync: false) }
            }
        }
        .onChange(of: bridge.requestedThread) { thread in
            guard let thread, !thread.isEmpty else { return }
            bridge.requestedThread = nil
            _selected.wrappedValue = thread
            Task { await refreshThread(sync: false) }
        }
        .onChange(of: daemon.status?.connected == true) { connected in
            guard connected else { return }
            Task { await refreshThreads(sync: true); await refreshThread(sync: false) }
        }
        .onReceive(Timer.publish(every: 5, on: .main, in: .common).autoconnect()) { _ in
            guard daemon.status?.connected == true else { return }
            Task { await refreshThreads(sync: false); await refreshThread(sync: false) }
        }
    }

    var body: some View {
        bodyLayout
    }

    // MARK: conversations

    private var threadList: some View {
        ScrollView {
            if threads.isEmpty {
                Text(enabledText)
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.top, 12)
            } else {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(threads.indices, id: \.self) { i in
                        threadRow(threads[i])
                            .id(i)
                    }
                }
            }
        }
    }

    private var enabledText: String {
        // The daemon sends `cmd 18` (PC ready) on the first sync, which enables Messages for this
        // PC if the phone has the permission; then the beans flow in.
        "No conversations yet. Refresh asks the phone for its SMS the first time, which also enables Messages for this PC (the phone may show an allow prompt)."
    }

    private func threadRow(_ t: [String: Any]) -> some View {
        let key = (t["thread"] as? String) ?? ""
        let selectedRow = selected == key
        let unread = (t["unread"] as? Int) ?? 0
        return Button {
            _selected.wrappedValue = key
            Task { await refreshThread(sync: false) }
        } label: {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(t["name"] as? String ?? t["address"] as? String ?? key)
                            .font(.system(.callout, design: .default, weight: .medium))
                            .lineLimit(1)
                        if unread > 0 {
                            Text("\(unread)")
                                .font(.caption2).fontWeight(.semibold)
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 1)
                                .background(Capsule().fill(Color.accentColor))
                        }
                        Spacer(minLength: 0)
                        Text(lastDate(t))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    Text(t["last_body"] as? String ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(selectedRow ? Color.accentColor.opacity(0.16) : Color.primary.opacity(0.03))
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 4)
    }

    private func lastDate(_ t: [String: Any]) -> String {
        if let d = t["last_date"] as? Int, d > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(d) / 1000)
            return Self.dateFmt.string(from: date)
        }
        return ""
    }

    // MARK: conversation

    private var chatPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let key = selected {
                chatHeader(key)
                Divider()
                bubbleList(key)
                Divider()
                composer(key)
            } else if threads.isEmpty {
                Text(pickFirstHint)
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 8)
            } else {
                Text("Choose a conversation on the left or press New to text a number.")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 8)
            }
        }
    }

    private var pickFirstHint: String {
        "Waiting for the phone's SMS (the first sync may take a few seconds)."
    }

    private func chatHeader(_ key: String) -> some View {
        let t = threads.first { ($0["thread"] as? String) == key }
        return HStack(spacing: 10) {
            Image(systemName: "person.crop.circle")
                .font(.system(size: 18))
                .foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 1) {
                Text(t?["name"] as? String ?? (t?["address"] as? String) ?? key)
                    .font(.system(.callout, design: .default, weight: .medium))
                if t?["name"] == nil, let addr = t?["address"] as? String, !addr.isEmpty {
                    Text(addr).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private func bubbleList(_ key: String) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                if messages.isEmpty {
                    Text("No cached messages for this conversation yet (Refresh re-syncs the phone).")
                        .font(.caption).foregroundStyle(.secondary).padding(.top, 12)
                } else {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        // Copy the newest code with one tap (it is usually what you came for).
                        if let last = messages.last, !last.sent, let code = OTPFinder.otp(in: last.body) {
                            HStack(spacing: 8) {
                                Image(systemName: "lock_shield")
                                    .foregroundStyle(Color.accentColor)
                                Text("Code from this number: \(code)")
                                    .font(.callout).fontWeight(.medium)
                                Spacer()
                                Button {
                                    OTPFinder.copyToPasteboard(code)
                                    _copiedId.wrappedValue = last.id
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                        if _copiedId.wrappedValue == last.id { _copiedId.wrappedValue = nil }
                                    }
                                } label: {
                                    Label(copiedId == last.id ? "Copied" : "Copy code",
                                          systemImage: copiedId == last.id ? "checkmark" : "doc.on.doc")
                                        .font(.caption)
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.accentColor.opacity(0.10)))
                        }
                        ForEach(messages, id: \.self) { m in
                            bubble(m)
                                .id(m.id)
                        }
                    }
                    .padding(10)
                }
            }
            .id(key) // a new conversation starts with a fresh scroll position
            .onAppear { scrollToLatest(proxy) }
            .onChange(of: messages.last?.id) { _ in scrollToLatest(proxy, animated: true) }
        }
    }

    /// Keep the newest message in view: on open (no animation) and when the thread grows.
    private func scrollToLatest(_ proxy: ScrollViewProxy, animated: Bool = false) {
        guard let last = messages.last else { return }
        DispatchQueue.main.async {
            if animated {
                withAnimation(.easeOut(duration: 0.2)) {
                    proxy.scrollTo(last.id, anchor: .bottom)
                }
            } else {
                proxy.scrollTo(last.id, anchor: .bottom)
            }
        }
    }

    private func bubble(_ m: SMSMsg) -> some View {
        HStack {
            if m.sent { Spacer(minLength: 60) }
            VStack(alignment: m.sent ? .trailing : .leading, spacing: 2) {
                Text(LinkText.body(m.body, sent: m.sent))
                    .font(.callout)
                    .environment(\.openURL, OpenURLAction { url in
                        NSWorkspace.shared.open(url)
                        return .handled
                    })
                    .textSelection(.enabled)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(
                        m.sent ? Color.accentColor.opacity(0.85) : Color.primary.opacity(0.08)))
                    .foregroundStyle(m.sent ? Color.white : Color.primary)
                HStack(spacing: 6) {
                    Text(Self.dateFmt.string(from: Date(timeIntervalSince1970: TimeInterval(m.date) / 1000)))
                        .font(.caption2).foregroundStyle(.secondary)
                    if let code = OTPFinder.otp(in: m.body) {
                        Button {
                            OTPFinder.copyToPasteboard(code)
                            _copiedId.wrappedValue = m.id
                            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                if _copiedId.wrappedValue == m.id { _copiedId.wrappedValue = nil }
                            }
                        } label: {
                            Label(copiedId == m.id ? "Copied" : code,
                                  systemImage: copiedId == m.id ? "checkmark" : "doc.on.doc")
                                .font(.caption2).fontWeight(.medium)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                        .tint(copiedId == m.id ? .green : .accentColor)
                    }
                }
            }
            if !m.sent { Spacer(minLength: 60) }
        }
    }

    private func composer(_ key: String) -> some View {
        HStack(alignment: .bottom, spacing: 8) {
            TextField("Text message…", text: _draft.projectedValue, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...5)
                .onSubmit { Task { await sendDraft(key) } }
            Button {
                Task { await sendDraft(key) }
            } label: {
                Image(systemName: "paperplane.fill")
            }
            .keyboardShortcut(.defaultAction)
            .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(10)
        .disabled(daemon.status?.connected != true)
    }

    // MARK: actions

    private func refreshThreads(sync: Bool = false) async {
        let r = await requestJSON(["cmd": "sms_threads", "sync": sync])
        if r["ok"] as? Bool == true {
            _threads.wrappedValue = r["threads"] as? [[String: Any]] ?? []
        } else {
            error = r["message"] as? String
        }
    }

    private func refreshThread(sync: Bool = false) async {
        guard let key = selected else { return }
        let r = await requestJSON(["cmd": "sms_thread", "thread": key, "sync": sync])
        guard r["ok"] as? Bool == true else {
            error = r["message"] as? String
            return
        }
        _error.wrappedValue = nil
        let loaded = (r["messages"] as? [[String: Any]] ?? []).compactMap(SMSMsg.init)
        _messages.wrappedValue = loaded
        // Opening a conversation marks its received messages as read on the phone.
        let unreadIds = loaded.filter { !$0.read && !$0.sent }.map(\.id)
        if daemon.status?.connected == true, !unreadIds.isEmpty {
            for id in unreadIds {
                _ = await requestJSON(["cmd": "sms_mark_read", "id": id])
            }
            _messages.wrappedValue = loaded.map { m in
                var v = m
                if !v.read && !v.sent { v.read = true }
                return v
            }
        }
    }

    private func sendDraft(_ key: String) async {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let r = await requestJSON(["cmd": "sms_send", "thread": key, "text": text])
        if r["ok"] as? Bool == true {
            _draft.wrappedValue = ""
            // The phone acks (cmd 5), stores and sends; give it a moment, then re-read the thread.
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await refreshThread(sync: true)
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            await refreshThread(sync: false)
        } else {
            error = r["message"] as? String
        }
    }

    private func requestJSON(_ obj: [String: Any]) async -> [String: Any] {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let line = String(data: data, encoding: .utf8) else {
            return ["ok": false, "message": "could not encode command"]
        }
        return await daemon.request(line)
    }
}


// MARK: - Gallery

/// One gallery entry returned by the daemon (`gallery_list`): enough to draw the grid and request
/// its thumbnail/full file by `id`. The phone's filesystem path and filenames stay inside the
/// daemon's control commands; only the display name crosses the socket.
struct GalleryItem: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var kind: String
    var size: Int64
    var modifiedMs: Int64
    var createdMs: Int64
    var live: Bool
    var icloud: Bool
    var snapshot: Bool

    var isVideo: Bool { kind == "video" }
}

@MainActor
final class GalleryStore: ObservableObject {
    static let shared = GalleryStore()

    @Published var items: [GalleryItem] = []
    @Published var loading = false
    @Published var refreshing = false
    @Published var stale = false
    @Published var error: String?
    @Published var thumbPaths: [String: String] = [:]
    @Published var thumbFailed: Set<String> = []

    private var queue: [String] = []
    private var active: Set<String> = []
    private let maxConcurrent = 5
    private var loaded = false
    private var wantsRefresh = false

    private init() {
        // Show the last gallery instantly; `loaded` stays false so the next `load` still fetches
        // the fresh list from the phone and replaces this.
        if let data = try? Data(contentsOf: Paths.galleryItemsCache),
           let cached = try? JSONDecoder().decode([GalleryItem].self, from: data) {
            items = cached
        }
    }

    func load(refresh: Bool = false, daemonConnected: Bool) {
        if loading {
            if refresh { wantsRefresh = true }
            return
        }
        wantsRefresh = false
        if loaded && !refresh && !stale && !items.isEmpty && daemonConnected { return }
        loading = true
        if refresh { refreshing = true }
        if refresh || items.isEmpty { error = nil }
        Task { [weak self] in
            guard let self else { return }
            let reply = await self.requestJSON(["cmd": "gallery_list", "category": 7, "refresh": refresh])
            let ok = reply["ok"] as? Bool == true
            if ok {
                if let raw = reply["items"] as? [[String: Any]],
                   let data = try? JSONSerialization.data(withJSONObject: raw),
                   let decoded = try? JSONDecoder().decode([GalleryItem].self, from: data) {
                    let ids = Set(decoded.map(\.id))
                    let retry = self.thumbFailed.filter { ids.contains($0) }
                    self.items = decoded
                    self.thumbPaths = self.thumbPaths.filter { ids.contains($0.key) }
                    self.thumbFailed.removeAll()
                    self.stale = reply["stale"] as? Bool ?? false
                    self.error = self.stale ? (reply["message"] as? String) : nil
                    self.loaded = true
                    Self.saveCache(decoded)
                    for id in retry { self.requestThumbnail(id) }
                } else {
                    self.error = "The gallery reply was not readable."
                    if self.items.isEmpty { self.items = [] }
                }
            } else {
                let message = reply["message"] as? String ?? "Could not load the gallery."
                if self.items.isEmpty { self.error = message }
            }
            self.loading = false
            self.refreshing = false
            let again = self.wantsRefresh
            self.wantsRefresh = false
            if again {
                self.load(refresh: true, daemonConnected: true)
            } else {
                self.pumpThumbs()
            }
        }
    }

    /// Queues a thumbnail fetch for a visible cell; concurrency is capped so scrolling stays
    /// responsive and the daemon's NFS connection isn't flooded.
    func requestThumbnail(_ id: String) {
        if let path = thumbPaths[id], FileManager.default.fileExists(atPath: path) { return }
        if thumbFailed.contains(id) || active.contains(id) || queue.contains(id) { return }
        queue.append(id)
        pumpThumbs()
    }

    private func pumpThumbs() {
        while active.count < maxConcurrent, !queue.isEmpty {
            let id = queue.removeFirst()
            if let path = thumbPaths[id], FileManager.default.fileExists(atPath: path) { continue }
            if thumbFailed.contains(id) { continue }
            active.insert(id)
            Task { [weak self] in
                guard let self else { return }
                let reply = await self.requestJSON(["cmd": "gallery_thumbnail", "id": id])
                if reply["ok"] as? Bool == true, let path = reply["path"] as? String {
                    self.thumbPaths[id] = path
                    self.thumbFailed.remove(id)
                } else {
                    self.thumbFailed.insert(id)
                }
                self.active.remove(id)
                self.pumpThumbs()
            }
        }
    }

    func clearPending() {
        queue.removeAll()
        thumbFailed.removeAll()
    }

    func clearLocalState() {
        items = []
        thumbPaths = [:]
        thumbFailed = []
        queue = []
        active = []
        stale = false
        error = nil
        loaded = false
        wantsRefresh = false
        try? FileManager.default.removeItem(at: Paths.galleryItemsCache)
    }

    /// Persists the list so the Gallery tile has something to show before the next fetch.
    private static func saveCache(_ items: [GalleryItem]) {
        guard let data = try? JSONEncoder().encode(items) else { return }
        try? FileManager.default.createDirectory(at: Paths.cache, withIntermediateDirectories: true)
        try? data.write(to: Paths.galleryItemsCache, options: .atomic)
    }

    private func requestJSON(_ obj: [String: Any]) async -> [String: Any] {
        await galleryRequest(obj)
    }
}

func galleryRequest(_ obj: [String: Any]) async -> [String: Any] {
    guard let data = try? JSONSerialization.data(withJSONObject: obj),
          let line = String(data: data, encoding: .utf8) else {
        return ["ok": false, "message": "could not encode command"]
    }
    return await DaemonClient.shared.request(line)
}

func sanitizeGalleryFileName(_ raw: String, fallback: String) -> String {
    let base = raw.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? raw
    var cleaned = ""
    for ch in base {
        let bad = ch == "\0" || ch == "/" || ch == "\\" || ch == ":"
            || ch.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
        cleaned.append(bad ? "_" : ch)
    }
    while let last = cleaned.last, last == " " || last == "." { cleaned.removeLast() }
    if cleaned.isEmpty || cleaned == "." || cleaned == ".." { return fallback }
    if cleaned.count > 200 { cleaned = String(cleaned.prefix(200)) }
    return cleaned
}

@MainActor
final class GallerySelectionModel: ObservableObject {
    @Published var ids: Set<String> = []
    var anchor: String?

    func setSingle(_ id: String) {
        ids = [id]
        anchor = id
    }

    func clear() {
        ids = []
        anchor = nil
    }

    func selectAll(_ items: [GalleryItem]) {
        ids = Set(items.map(\.id))
        anchor = items.first?.id
    }

    func retain(_ valid: Set<String>) {
        ids.formIntersection(valid)
        if let anchor, !valid.contains(anchor) { self.anchor = nil }
    }
}

/// Handles the drag-to-Finder promise for one gallery item. The provider's delegate is weak, so
/// `GalleryDragSourceView` keeps delegates alive past the drag session while Finder copies files.
final class GalleryFilePromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
    let item: GalleryItem

    init(item: GalleryItem) {
        self.item = item
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        sanitizeGalleryFileName(item.name, fallback: item.isVideo ? "video" : "photo")
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, writePromiseTo url: URL, completionHandler: @escaping (Error?) -> Void) {
        let item = self.item
        Task {
            let reply = await galleryRequest(["cmd": "gallery_file", "id": item.id])
            guard reply["ok"] as? Bool == true, let path = reply["path"] as? String else {
                let message = reply["message"] as? String ?? "Could not download this item from the phone."
                completionHandler(NSError(domain: "app.smartconnect.gallery", code: 1,
                                          userInfo: [NSLocalizedDescriptionKey: message]))
                return
            }
            let src = URL(fileURLWithPath: path)
            do {
                let fm = FileManager.default
                if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
                try fm.copyItem(at: src, to: url)
                completionHandler(nil)
            } catch {
                completionHandler(error)
            }
        }
    }
}

/// Per-cell AppKit hit area: turns clicks into selection actions (plain, ⌘, Shift, double-click)
/// and starts a multi-item `NSDraggingSession` of file promises for Finder.
final class GalleryDragSourceView: NSView, NSDraggingSource {
    private var item: GalleryItem?
    private var isSelected = false
    private var thumbPath: String?
    private var onClick: ((String, NSEvent.ModifierFlags, Int) -> Bool)?
    private var onDoubleClick: ((String) -> Void)?
    private var onCollapse: ((String) -> Void)?
    private var dragItems: ((String) -> [GalleryItem])?
    private var mouseDownEvent: NSEvent?
    private var didStartDrag = false
    private var pendingCollapse = false
    private var promiseDelegates: [GalleryFilePromiseDelegate] = []

    override var isOpaque: Bool { false }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    func configure(item: GalleryItem,
                   isSelected: Bool,
                   thumbPath: String?,
                   onClick: @escaping (String, NSEvent.ModifierFlags, Int) -> Bool,
                   onDoubleClick: @escaping (String) -> Void,
                   onCollapse: @escaping (String) -> Void,
                   dragItems: @escaping (String) -> [GalleryItem]) {
        self.item = item
        self.isSelected = isSelected
        self.thumbPath = thumbPath
        self.onClick = onClick
        self.onDoubleClick = onDoubleClick
        self.onCollapse = onCollapse
        self.dragItems = dragItems
        toolTip = item.name
    }

    override func mouseDown(with event: NSEvent) {
        guard let item else { return }
        mouseDownEvent = event
        didStartDrag = false
        pendingCollapse = false
        let mods = event.modifierFlags.intersection([.command, .shift])
        if event.clickCount >= 2 {
            _ = onClick?(item.id, [], 2)
            return
        }
        pendingCollapse = onClick?(item.id, mods, 1) ?? false
    }

    override func mouseDragged(with event: NSEvent) {
        guard !didStartDrag, let down = mouseDownEvent, let item else { return }
        let dx = event.locationInWindow.x - down.locationInWindow.x
        let dy = event.locationInWindow.y - down.locationInWindow.y
        guard dx * dx + dy * dy >= 16 else { return }
        didStartDrag = true
        pendingCollapse = false
        let items = dragItems?(item.id) ?? [item]
        guard !items.isEmpty else { return }
        startDrag(with: event, items: items)
    }

    override func mouseUp(with event: NSEvent) {
        defer {
            mouseDownEvent = nil
            didStartDrag = false
            pendingCollapse = false
        }
        guard let item else { return }
        if didStartDrag { return }
        if event.clickCount >= 2 {
            onDoubleClick?(item.id)
        } else if pendingCollapse {
            onCollapse?(item.id)
        }
    }

    override func scrollWheel(with event: NSEvent) {
        if let next = nextResponder {
            next.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }

    private func startDrag(with event: NSEvent, items: [GalleryItem]) {
        var draggingItems: [NSDraggingItem] = []
        for (index, item) in items.enumerated() {
            let ext = (item.name as NSString).pathExtension
            let fileType = UTType(filenameExtension: ext)?.identifier ?? UTType.data.identifier
            let delegate = GalleryFilePromiseDelegate(item: item)
            let provider = NSFilePromiseProvider(fileType: fileType, delegate: delegate)
            let draggingItem = NSDraggingItem(pasteboardWriter: provider)
            let offset = CGFloat(min(index, 6)) * 6
            draggingItem.setDraggingFrame(bounds.offsetBy(dx: offset, dy: -offset),
                                          contents: dragPreview(for: item))
            draggingItems.append(draggingItem)
            promiseDelegates.append(delegate)
        }
        guard !draggingItems.isEmpty else { return }
        let session = beginDraggingSession(with: draggingItems, event: event, source: self)
        if items.count > 1 { session.draggingFormation = .stack }
        session.animatesToStartingPositionsOnCancelOrFail = true
    }

    private func dragPreview(for item: GalleryItem) -> NSImage {
        let size = NSSize(width: 96, height: 96)
        let thumb = thumbPath.flatMap { NSImage(contentsOfFile: $0) }
        return NSImage(size: size, flipped: false) { rect in
            NSColor.secondaryLabelColor.withAlphaComponent(0.18).setFill()
            NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10).fill()
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(roundedRect: rect, xRadius: 10, yRadius: 10).addClip()
            if let thumb {
                let scale = max(rect.width / max(thumb.size.width, 1), rect.height / max(thumb.size.height, 1))
                let drawSize = NSSize(width: thumb.size.width * scale, height: thumb.size.height * scale)
                let drawRect = NSRect(x: rect.midX - drawSize.width / 2, y: rect.midY - drawSize.height / 2,
                                      width: drawSize.width, height: drawSize.height)
                thumb.draw(in: drawRect)
            } else if let symbol = NSImage(systemSymbolName: item.isVideo ? "video" : "photo", accessibilityDescription: nil) {
                let side = rect.width * 0.42
                symbol.draw(in: NSRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side))
            }
            NSGraphicsContext.restoreGraphicsState()
            return true
        }
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        let keep = promiseDelegates
        promiseDelegates.removeAll()
        // Finder may request promise writes after the drag session ends; keep delegates (weak on
        // the provider) alive for a while so writes can finish.
        DispatchQueue.main.asyncAfter(deadline: .now() + 600) { _ = keep }
    }
}

private struct GalleryCellInteraction: NSViewRepresentable {
    let item: GalleryItem
    let isSelected: Bool
    let thumbPath: String?
    let onClick: (String, NSEvent.ModifierFlags, Int) -> Bool
    let onDoubleClick: (String) -> Void
    let onCollapse: (String) -> Void
    let dragItems: (String) -> [GalleryItem]

    func makeNSView(context: Context) -> GalleryDragSourceView {
        GalleryDragSourceView()
    }

    func updateNSView(_ view: GalleryDragSourceView, context: Context) {
        view.configure(item: item, isSelected: isSelected, thumbPath: thumbPath,
                       onClick: onClick, onDoubleClick: onDoubleClick,
                       onCollapse: onCollapse, dragItems: dragItems)
    }
}

struct GalleryView: View {
    let embedded: Bool
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }

    init(embedded: Bool = false) {
        self.embedded = embedded
    }
    fileprivate var _store: ObservedObject<GalleryStore> = ObservedObject(wrappedValue: GalleryStore.shared)
    private var store: GalleryStore { _store.wrappedValue }
    fileprivate var _filter: State<String> = State(initialValue: "all")
    private var filter: String { _filter.wrappedValue }
    fileprivate var _selected: State<GalleryItem?> = State(initialValue: nil)
    private var selected: GalleryItem? { _selected.wrappedValue }
    fileprivate var _selection: StateObject<GallerySelectionModel> = StateObject(wrappedValue: GallerySelectionModel())
    private var selection: GallerySelectionModel { _selection.wrappedValue }
    fileprivate var _savingSelection: State<Bool> = State(initialValue: false)
    private var savingSelection: Bool {
        get { _savingSelection.wrappedValue }
        nonmutating set { _savingSelection.wrappedValue = newValue }
    }
    fileprivate var _batchStatus: State<String?> = State(initialValue: nil)
    private var batchStatus: String? {
        get { _batchStatus.wrappedValue }
        nonmutating set { _batchStatus.wrappedValue = newValue }
    }
    fileprivate var _savedBatchPaths: State<[String]> = State(initialValue: [])
    private var savedBatchPaths: [String] {
        get { _savedBatchPaths.wrappedValue }
        nonmutating set { _savedBatchPaths.wrappedValue = newValue }
    }

    private var connected: Bool { daemon.status?.connected == true }

    private var filtered: [GalleryItem] {
        switch filter {
        case "photos": return store.items.filter { !$0.isVideo }
        case "videos": return store.items.filter(\.isVideo)
        default: return store.items
        }
    }

    private var selectedItems: [GalleryItem] {
        store.items.filter { selection.ids.contains($0.id) }
    }

    private var photosCount: Int { store.items.filter { !$0.isVideo }.count }
    private var videosCount: Int { store.items.filter(\.isVideo).count }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            galleryHeader
            selectionRow
            galleryNotices
            galleryContent
        }
        .padding(14)
        .onAppear {
            if connected {
                store.load(refresh: false, daemonConnected: true)
            } else if store.items.isEmpty {
                store.load(refresh: false, daemonConnected: false)
            }
        }
        .onChange(of: daemon.status?.connected == true) { isConnected in
            if isConnected {
                store.clearPending()
                store.load(refresh: true, daemonConnected: true)
            } else {
                store.clearPending()
            }
        }
        .onChange(of: filter) { _ in
            selection.clear()
            batchStatus = nil
            savedBatchPaths = []
        }
        .onChange(of: store.items) { items in
            selection.retain(Set(items.map(\.id)))
            if selected != nil && !items.contains(where: { $0.id == selected?.id }) {
                _selected.wrappedValue = nil
            }
        }
        .sheet(item: _selected.projectedValue) { item in
            GalleryPreviewView(item: item, thumbPath: store.thumbPaths[item.id])
                .environmentObject(daemon)
        }
    }

    @ViewBuilder
    private var galleryHeader: some View {
        HStack(alignment: .center, spacing: 10) {
            if !embedded {
                Text("Gallery").font(.title2.bold())
                if !store.items.isEmpty {
                    Text("\(store.items.count) items · \(photosCount) photos · \(videosCount) videos")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if store.stale {
                Label("Cached", systemImage: "wifi.slash")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .help("Showing the last gallery list; connect the phone to refresh.")
            }
            Picker("Filter", selection: _filter.projectedValue) {
                Text("All").tag("all")
                Text("Photos").tag("photos")
                Text("Videos").tag("videos")
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 210)
            Button {
                store.clearPending()
                store.load(refresh: true, daemonConnected: connected)
            } label: {
                if store.refreshing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "arrow.clockwise")
                }
            }
            .controlSize(.small)
            .help("Refresh gallery from phone")
            .disabled(!connected || store.loading)
        }
    }

    @ViewBuilder
    private var galleryNotices: some View {
        if !connected {
            Text(store.items.isEmpty
                 ? "Connect your phone to browse its photos and videos."
                 : "Phone disconnected — showing the last gallery list. Cached thumbnails stay available.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if let error = store.error, !store.items.isEmpty {
            Text(error).font(.caption).foregroundStyle(.orange).lineLimit(2)
        }
    }

    @ViewBuilder
    private var galleryContent: some View {
        ZStack {
            if store.loading && store.items.isEmpty {
                galleryLoading
            } else if filtered.isEmpty {
                galleryEmptyState
            } else {
                galleryGrid
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var galleryLoading: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                ProgressView().controlSize(.small)
                Text("Loading gallery from phone…").font(.caption).foregroundStyle(.secondary)
            }
            ShimmerGalleryGrid()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder
    private var galleryEmptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: filter == "videos" ? "video.slash" : "photo.on.rectangle")
                .font(.system(size: 34))
                .foregroundStyle(.secondary.opacity(0.7))
            Text(emptyMessage)
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if connected {
                Button("Refresh") {
                    store.clearPending()
                    store.load(refresh: true, daemonConnected: connected)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var galleryGrid: some View {
        ScrollView {
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 128, maximum: 176), spacing: 10)], spacing: 10) {
                ForEach(filtered) { item in
                    galleryCell(item)
                }
            }
            .padding(.bottom, 12)
        }
    }

    @ViewBuilder
    private func galleryCell(_ item: GalleryItem) -> some View {
        let isSelected = selection.ids.contains(item.id)
        GalleryCell(item: item,
                    thumbPath: store.thumbPaths[item.id],
                    failed: store.thumbFailed.contains(item.id),
                    isSelected: isSelected)
            .overlay(GalleryCellInteraction(
                item: item,
                isSelected: isSelected,
                thumbPath: store.thumbPaths[item.id],
                onClick: { id, mods, count in
                    handleCellClick(id, mods, count)
                },
                onDoubleClick: { id in openPreview(id) },
                onCollapse: { id in collapseSelection(to: id) },
                dragItems: { id in dragItems(for: id) }))
            .onAppear { store.requestThumbnail(item.id) }
    }

    @ViewBuilder
    private var selectionRow: some View {
        HStack(spacing: 10) {
            if selection.ids.isEmpty {
                Text("Click to select · ⌘-click or Shift-click for more · double-click to preview · drag to Finder")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Button("Select All") {
                    selection.selectAll(filtered)
                }
                .controlSize(.small)
                .disabled(filtered.isEmpty)
                .keyboardShortcut("a", modifiers: .command)
            } else {
                Text("\(selection.ids.count) selected")
                    .font(.callout.weight(.medium))
                if selection.ids.count == 1, let only = selectedItems.first {
                    Button("Open") {
                        _selected.wrappedValue = only
                    }
                    .controlSize(.small)
                }
                Button(savingSelection ? "Saving…" : "Save \(selection.ids.count) to Mac") {
                    saveSelected()
                }
                .controlSize(.small)
                .disabled(savingSelection)
                Button("Clear") {
                    selection.clear()
                    batchStatus = nil
                    savedBatchPaths = []
                }
                .controlSize(.small)
                .keyboardShortcut(.escape, modifiers: [])
                .disabled(savingSelection)
                if let batchStatus {
                    Text(batchStatus)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if !savedBatchPaths.isEmpty {
                    Button("Show in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting(savedBatchPaths.map { URL(fileURLWithPath: $0) })
                    }
                    .controlSize(.small)
                }
                Spacer()
            }
        }
        .frame(minHeight: 22)
    }

    private func handleCellClick(_ id: String, _ mods: NSEvent.ModifierFlags, _ clickCount: Int) -> Bool {
        if clickCount >= 2 {
            if !selection.ids.contains(id) { selection.setSingle(id) }
            return false
        }
        let items = filtered
        if mods.contains(.shift), let anchor = selection.anchor,
           let a = items.firstIndex(where: { $0.id == anchor }),
           let b = items.firstIndex(where: { $0.id == id }) {
            let lo = min(a, b), hi = max(a, b)
            selection.ids = Set(items[lo...hi].map(\.id))
            return false
        }
        if mods.contains(.command) {
            if selection.ids.contains(id) { selection.ids.remove(id) } else { selection.ids.insert(id) }
            selection.anchor = id
            return false
        }
        if selection.ids.contains(id) && selection.ids.count > 1 {
            return true
        }
        selection.setSingle(id)
        return false
    }

    private func collapseSelection(to id: String) {
        selection.setSingle(id)
    }

    private func openPreview(_ id: String) {
        if let item = store.items.first(where: { $0.id == id }) {
            _selected.wrappedValue = item
        }
    }

    private func dragItems(for id: String) -> [GalleryItem] {
        if selection.ids.contains(id) {
            return store.items.filter { selection.ids.contains($0.id) }
        }
        return store.items.filter { $0.id == id }
    }

    private func saveSelected() {
        let ids = selectedItems.map(\.id)
        guard !ids.isEmpty, !savingSelection else { return }
        savingSelection = true
        savedBatchPaths = []
        batchStatus = "Saving 0 of \(ids.count)…"
        Task {
            var saved: [String] = []
            var failed = 0
            var lastMessage: String?
            for (index, id) in ids.enumerated() {
                batchStatus = "Saving \(index + 1) of \(ids.count)…"
                let reply = await galleryRequest(["cmd": "gallery_save", "id": id])
                if reply["ok"] as? Bool == true, let path = reply["path"] as? String {
                    saved.append(path)
                } else {
                    failed += 1
                    lastMessage = reply["message"] as? String
                }
            }
            savingSelection = false
            savedBatchPaths = saved
            if saved.isEmpty {
                batchStatus = lastMessage.map { "Could not save: \($0)" } ?? "Could not save the selected items."
            } else if failed > 0 {
                batchStatus = "Saved \(saved.count) of \(ids.count); \(failed) failed."
            } else {
                batchStatus = "Saved \(saved.count) item\(saved.count == 1 ? "" : "s") to the receive folder."
            }
        }
    }

    private var emptyMessage: String {
        if !connected && store.items.isEmpty {
            return "Connect your phone to load its photos and videos."
        }
        switch filter {
        case "photos": return "No photos on the phone yet."
        case "videos": return "No videos on the phone yet."
        default: return store.error ?? "No photos or videos on the phone yet."
        }
    }
}

private struct GalleryCell: View {
    let item: GalleryItem
    let thumbPath: String?
    let failed: Bool
    let isSelected: Bool
    fileprivate var _image: State<NSImage?> = State(initialValue: nil)
    private var image: NSImage? { _image.wrappedValue }

    var body: some View {
        Color.clear
            .aspectRatio(1, contentMode: .fit)
            .overlay {
                GeometryReader { geo in
                    ZStack(alignment: .bottomLeading) {
                        Color.secondary.opacity(0.12)
                        if let image {
                            Image(nsImage: image)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                                .frame(width: geo.size.width, height: geo.size.height)
                                .clipped()
                        } else if failed {
                            Image(systemName: item.isVideo ? "video.slash" : "photo")
                                .font(.title3)
                                .foregroundStyle(.secondary.opacity(0.7))
                                .frame(width: geo.size.width, height: geo.size.height)
                        } else {
                            ShimmerBlock(cornerRadius: 10)
                                .frame(width: geo.size.width, height: geo.size.height)
                        }

                        LinearGradient(colors: [.clear, .black.opacity(0.45)], startPoint: .center, endPoint: .bottom)
                            .opacity(image == nil ? 0 : 1)

                        HStack(spacing: 4) {
                            if item.isVideo {
                                Label("Video", systemImage: "play.fill")
                            } else if item.live {
                                Label("Live", systemImage: "livephoto")
                            }
                            if item.icloud {
                                Image(systemName: "icloud")
                            }
                        }
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(.black.opacity(0.48)))
                        .padding(6)
                        .opacity(image == nil ? 0 : 1)
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                    .clipped()
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(isSelected ? Color.accentColor : Color.primary.opacity(0.08),
                          lineWidth: isSelected ? 3 : 1))
        .overlay(alignment: .topTrailing) {
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 20, weight: .semibold))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color.accentColor)
                    .padding(7)
            }
        }
        .contentShape(Rectangle())
        .help(item.name)
        .task(id: thumbPath) {
            if let path = thumbPath, let loaded = NSImage(contentsOfFile: path) {
                _image.wrappedValue = loaded
            } else {
                _image.wrappedValue = nil
            }
        }
    }
}

private struct GalleryPreviewView: View {
    let item: GalleryItem
    let thumbPath: String?
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }
    fileprivate var _dismiss = Environment(\.dismiss)

    fileprivate var _image: State<NSImage?> = State(initialValue: nil)
    private var image: NSImage? {
        get { _image.wrappedValue }
        nonmutating set { _image.wrappedValue = newValue }
    }
    fileprivate var _fullPath: State<String?> = State(initialValue: nil)
    private var fullPath: String? {
        get { _fullPath.wrappedValue }
        nonmutating set { _fullPath.wrappedValue = newValue }
    }
    fileprivate var _loading: State<Bool> = State(initialValue: false)
    private var loading: Bool {
        get { _loading.wrappedValue }
        nonmutating set { _loading.wrappedValue = newValue }
    }
    fileprivate var _error: State<String?> = State(initialValue: nil)
    private var error: String? {
        get { _error.wrappedValue }
        nonmutating set { _error.wrappedValue = newValue }
    }
    fileprivate var _saving: State<Bool> = State(initialValue: false)
    private var saving: Bool {
        get { _saving.wrappedValue }
        nonmutating set { _saving.wrappedValue = newValue }
    }
    fileprivate var _savedPath: State<String?> = State(initialValue: nil)
    private var savedPath: String? {
        get { _savedPath.wrappedValue }
        nonmutating set { _savedPath.wrappedValue = newValue }
    }
    fileprivate var _savedError: State<String?> = State(initialValue: nil)
    private var savedError: String? {
        get { _savedError.wrappedValue }
        nonmutating set { _savedError.wrappedValue = newValue }
    }

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    private var meta: String {
        var parts: [String] = [item.isVideo ? "Video" : "Photo"]
        if item.size > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
        }
        if item.modifiedMs > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(item.modifiedMs) / 1000)
            parts.append(Self.dateFmt.string(from: date))
        }
        if item.live { parts.append("Live") }
        if item.icloud { parts.append("iCloud") }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(item.name).font(.headline).lineLimit(1).truncationMode(.middle)
                    Text(meta).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button {
                    _dismiss.wrappedValue()
                } label: {
                    Image(systemName: "xmark")
                }
                .buttonStyle(.borderless)
                .keyboardShortcut(.cancelAction)
                .help("Close")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            ZStack {
                Color.black.opacity(0.88)
                if item.isVideo {
                    if let path = thumbPath, let thumb = NSImage(contentsOfFile: path) {
                        Image(nsImage: thumb)
                            .resizable()
                            .scaledToFit()
                            .padding(16)
                    } else {
                        Image(systemName: "video")
                            .font(.system(size: 44))
                            .foregroundStyle(.white.opacity(0.5))
                    }
                    Button {
                        Task { await playVideo() }
                    } label: {
                        VStack(spacing: 8) {
                            Image(systemName: loading ? "arrow.down.circle" : "play.circle.fill")
                                .font(.system(size: 54))
                                .symbolRenderingMode(.hierarchical)
                            if loading {
                                Text("Downloading video…").font(.callout)
                            }
                        }
                        .foregroundStyle(.white)
                    }
                    .buttonStyle(.plain)
                    .disabled(loading || saving)
                    .help("Download the video from the phone and open it in your default player")
                } else if let image {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFit()
                        .padding(12)
                } else if let error {
                    VStack(spacing: 10) {
                        Text(error).font(.callout).foregroundStyle(.white.opacity(0.85))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 30)
                        Button("Retry") { Task { await loadFull() } }
                    }
                } else {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Loading full photo…").font(.callout).foregroundStyle(.white.opacity(0.8))
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack(spacing: 10) {
                if !item.isVideo {
                    if loading {
                        ProgressView().controlSize(.small)
                    }
                } else if loading {
                    ProgressView().controlSize(.small)
                }
                Button {
                    Task { await save() }
                } label: {
                    Label(saving ? "Saving…" : "Save to Mac", systemImage: "square.and.arrow.down")
                }
                .disabled(loading || saving)
                .help("Save a copy to your receive folder (~/Downloads/Smart Connect by default)")

                if let savedPath {
                    Button {
                        NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: savedPath)])
                    } label: {
                        Label("Show in Finder", systemImage: "folder")
                    }
                    Text((savedPath as NSString).abbreviatingWithTildeInPath)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                if let savedError {
                    Text(savedError).font(.caption).foregroundStyle(.red).lineLimit(2)
                }
                if let error, !item.isVideo {
                    Text(error).font(.caption).foregroundStyle(.orange).lineLimit(2)
                }
                Spacer()
                if daemon.status?.connected != true {
                    Label("Phone disconnected", systemImage: "wifi.slash")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(width: 860, height: 660)
        .task(id: item.id) {
            savedPath = nil
            savedError = nil
            error = nil
            fullPath = nil
            image = nil
            if !item.isVideo { await loadFull() }
        }
    }

    private func request(_ obj: [String: Any]) async -> [String: Any] {
        await galleryRequest(obj)
    }

    private func loadFull() async {
        if loading { return }
        loading = true
        error = nil
        let reply = await request(["cmd": "gallery_file", "id": item.id])
        if reply["ok"] as? Bool == true, let path = reply["path"] as? String {
            fullPath = path
            if item.isVideo {
                image = nil
            } else if let loaded = NSImage(contentsOfFile: path) {
                image = loaded
            } else {
                error = "Could not open this photo."
            }
        } else {
            error = reply["message"] as? String ?? "Could not load this item from the phone."
        }
        loading = false
    }

    private func playVideo() async {
        if fullPath == nil {
            await loadFull()
        }
        guard let path = fullPath else { return }
        NSWorkspace.shared.open(URL(fileURLWithPath: path))
    }

    private func save() async {
        if saving { return }
        saving = true
        savedError = nil
        let reply = await request(["cmd": "gallery_save", "id": item.id])
        if reply["ok"] as? Bool == true, let path = reply["path"] as? String {
            savedPath = path
        } else {
            savedError = reply["message"] as? String ?? "Could not save this item."
        }
        saving = false
    }
}

// MARK: - Update checker

/// Looks for a newer build of this project among its GitHub releases. One fresh check runs a
/// few seconds after launch, again whenever the app is opened/activated (the menu-bar panel or
/// main window comes up) and every hour while it keeps running; automatic checks are throttled
/// so opening the app repeatedly does not hammer GitHub. Every check bypasses URL caching, so a
/// just-published release is seen immediately. A newer release opens a floating prompt window
/// with **Download and Install** (fetch the release's disk image, replace this bundle and
/// restart), **View Release** and **Later**; Settings ✓ *Updates* shows the same state and can
/// also update in place — see `install` below.
@MainActor
final class UpdateChecker: ObservableObject {
    static let shared = UpdateChecker()

    /// `releases/latest` never returns drafts or pre-releases, so a noisy pre-release is not
    /// announced as an update.
    private static let api = "https://api.github.com/repos/mhat89/smartconnect-mac/releases/latest"
    /// What the browser opens when there is no release to point at (or the tag's own page when
    /// GitHub gives us one, which is what `Release.url` carries).
    static let releasePage = "https://github.com/mhat89/smartconnect-mac/releases/latest"
    private static let updateDirName = "smartconnect-update"

    /// The disk image the release ships to install from: releases carry one image per
    /// architecture (`SmartConnect-<tag>-arm64.dmg`, `SmartConnect-<tag>-x86_64.dmg`), and this
    /// copy picks the one matching the architecture it was built for.
    struct Asset: Equatable {
        var url: String
        var name: String
        var size: Int64
    }

    struct Release {
        var tag: String
        var name: String?
        var url: String
        var published: String?
        var asset: Asset?
    }

    enum Phase: Equatable {
        case idle
        case checking
        case current
        case available
        case failed(String)
    }

    /// The in-app install, from the button press until this copy hands itself over. The steps
    /// after `.installing` happen in `update.sh`, which waits for this process to exit before it
    /// swaps the bundle and starts the new copy — so `.installing` is the last state the window
    /// ever shows.
    enum Install: Equatable {
        case idle
        case downloading
        case installing
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var release: Release?
    @Published private(set) var checkedAt: Date?
    @Published private(set) var install: Install = .idle
    private var launchScheduled = false
    private var installTask: Task<Void, Never>?
    /// When the last automatic/manual check started, used to throttle checks triggered by
    /// opening the app (menu-bar panel, main window, activation) to one per few minutes.
    private var lastAttempt: Date?
    /// Automatic checks wait until shortly after launch (the delayed launch check owns the first
    /// request) and then run at most once per `autoCheckInterval`.
    private var autoCheckDelayUntil: Date?
    private let autoCheckInterval: TimeInterval = 5 * 60
    /// The release tag whose prompt was already offered in this session, so dismissing it with
    /// **Later** does not pop it back up on the next automatic check.
    private var promptedTag: String?
    private var periodicTimer: Timer?
    /// Set by `--self-test-update`: the made-up release stands in for a real one, so the launch
    /// check and the button on the Updates page leave it alone instead of overwriting it.
    private var selfTest = false

    /// From the bundle the build stamps (`Info.plist`, `CFBundleShortVersionString`).
    static var version: String { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0" }

    /// The architecture of this copy. Release assets are named with the same suffix; a universal
    /// build (or an old generic image) falls back to the first non-architecture-specific image.
    static let updateArchitecture: String = {
        #if arch(arm64)
        return "arm64"
        #elseif arch(x86_64)
        return "x86_64"
        #else
        return "universal"
        #endif
    }()

    /// Is a newer release known? `phase` is only `.available` after a tag compared newer.
    var available: Bool { phase == .available }

    /// The install failed somewhere the window is still alive (the steps after `.installing`
    /// report through the updater's own notification instead).
    var installFailed: Bool {
        if case .failed = install { return true }
        return false
    }

    var status: String {
        switch phase {
        case .idle:
            return "Not checked yet."
        case .checking:
            return "Checking the project's releases on GitHub …"
        case .current:
            let when = checkedAt.map { " (checked \(Self.dateFmt.string(from: $0)))" } ?? ""
            return "Version \(Self.version) is up to date\(when)."
        case .available:
            guard let release else { return "A newer release is available." }
            var parts = [release.tag]
            if let name = release.name, !name.isEmpty { parts.append("— \(name)") }
            parts.append("your copy is \(Self.version)")
            if let at = release.published.flatMap({ Self.iso.date(from: $0) }) {
                parts.append("published \(Self.dateFmt.string(from: at))")
            }
            return parts.joined(separator: " ") + "."
        case .failed(let why):
            return "Could not check for updates: \(why)."
        }
    }

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .short
        return f
    }()

    /// GitHub stamps releases with RFC 3339 (`2025-11-02T09:12:34Z`).
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    /// The launch-time check: scheduled once, a few seconds in. Also starts an hourly timer so a
    /// menu-bar copy that was launched at login and never quit still discovers releases published
    /// later. Both this and the Settings button run a fresh check; a newer release opens the
    /// update prompt.
    func checkOnLaunch() {
        guard !launchScheduled else { return }
        launchScheduled = true
        autoCheckDelayUntil = Date().addingTimeInterval(6)
        Task {
            try? await Task.sleep(nanoseconds: 6_000_000_000)
            self.autoCheckDelayUntil = nil
            self.checkIfDue()
        }
        let timer = Timer(timeInterval: 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkIfDue() }
        }
        RunLoop.main.add(timer, forMode: .common)
        periodicTimer = timer
    }

    /// Called whenever the app is opened — app activation, the main window coming forward, or the
    /// menu-bar panel opening — and by the hourly timer. Automatic checks are throttled to one per
    /// `autoCheckInterval`, so opening the app is enough to pick up a release published since the
    /// last check without issuing a request on every click.
    func checkIfDue() {
        guard launchScheduled, !selfTest, phase != .checking else { return }
        if let until = autoCheckDelayUntil, Date() < until { return }
        if let lastAttempt, Date().timeIntervalSince(lastAttempt) < autoCheckInterval { return }
        Task { await run(auto: true) }
    }

    /// What Settings calls: a fresh check on demand (and a newer release opens the same prompt).
    func check() async {
        promptedTag = nil
        await run(auto: false)
    }

    private func run(auto: Bool) async {
        guard phase != .checking, !selfTest else { return } // one request at a time against GitHub's rate limit
        phase = .checking
        lastAttempt = Date()
        if auto {
            NSLog("SmartConnect: updates: checking (current \(Self.version))")
        }
        do {
            let release = try await Self.fetch()
            self.release = release
            checkedAt = Date()
            if Self.isNewer(release.tag, than: Self.version) {
                phase = .available
                if promptedTag != release.tag {
                    promptedTag = release.tag
                    UpdatePromptController.shared.present()
                }
            } else {
                phase = .current
            }
            NSLog("SmartConnect: updates: \(auto ? "auto " : "")checked: latest \(release.tag), current \(Self.version)")
        } catch let e as UpdateError {
            phase = .failed(e.message)
            NSLog("SmartConnect: updates: check failed: \(e.message)")
        } catch {
            let message = (error as? URLError)?.code == .notConnectedToInternet
                ? "this Mac is offline" : error.localizedDescription
            phase = .failed(message)
            NSLog("SmartConnect: updates: check failed: \(message)")
        }
    }

    /// Published date for the prompt, in the same format as `status`.
    var publishedText: String? {
        guard let release, let at = release.published.flatMap({ Self.iso.date(from: $0) }) else {
            return nil
        }
        return Self.dateFmt.string(from: at)
    }

    private struct UpdateError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private struct Payload: Decodable {
        var tag_name: String
        var html_url: String?
        var name: String?
        var published_at: String?
        var assets: [AssetPayload]?
    }

    private struct AssetPayload: Decodable {
        var name: String
        var browser_download_url: String
        var size: Int64?
        var content_type: String?
    }

    /// The disk image to install from. Architecture-specific releases are preferred over a
    /// universal image and over a generic `.dmg`; an image built for the other architecture is
    /// never selected. An asset-less release (a source-only tag) leaves `asset` nil: the download
    /// button disappears and only the release page is offered.
    private static func asset(from assets: [AssetPayload]?) -> Asset? {
        let list = assets ?? []
        let images = list.filter {
            $0.name.lowercased().hasSuffix(".dmg")
                || $0.content_type == "application/x-apple-diskimage"
        }
        let suffix = "-\(updateArchitecture).dmg"
        let generic = images.first { image in
            let name = image.name.lowercased()
            return !name.contains("-arm64") && !name.contains("-x86_64")
        }
        let image = images.first { $0.name.lowercased().hasSuffix(suffix) }
            ?? images.first { $0.name.lowercased().contains("-universal") }
            ?? generic
        guard let image else { return nil }
        return Asset(url: image.browser_download_url, name: image.name, size: image.size ?? 0)
    }

    private static func fetch() async throws -> Release {
        var req = URLRequest(url: URL(string: api)!)
        req.timeoutInterval = 15
        // "releases/latest" answers with a short max-age; every check must ask GitHub itself
        // (a freshly published tag must not be hidden by a cached response).
        req.cachePolicy = .reloadIgnoringLocalCacheData
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.setValue("SmartConnect/\(version) (macOS)", forHTTPHeaderField: "User-Agent")
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw UpdateError(message: "GitHub sent no reply")
        }
        switch http.statusCode {
        case 200: break
        case 404: throw UpdateError(message: "the project has no published release yet")
        case 403, 429: throw UpdateError(message: "GitHub is rate-limiting update checks, try later")
        default: throw UpdateError(message: "GitHub answered HTTP \(http.statusCode)")
        }
        let p = try JSONDecoder().decode(Payload.self, from: data)
        return Release(tag: p.tag_name, name: p.name, url: p.html_url ?? releasePage,
                       published: p.published_at, asset: asset(from: p.assets))
    }

    // MARK: install

    /// The step to show under the button (nil while nothing is in flight): downloads report
    /// progress by name, and any later failure — including one the installer script runs *after*
    /// the window is gone — comes back as text, not silently.
    var installStatus: String? {
        switch install {
        case .idle: return nil
        case .downloading:
            return "Downloading \(release?.asset?.name ?? "the update") …"
        case .installing:
            return "Replacing this copy — SmartConnect restarts when it is done."
        case .failed(let why):
            return why
        }
    }

    /// Downloads the release's disk image, then hands the replacing to `update.sh`, which waits
    /// for this process to exit before it touches the bundle (a running app can't be swapped
    /// under itself). The replacement and the restart happen outside the app, so nothing in the
    /// window after `.installing` matters — the next launch is the update.
    func downloadAndInstall() {
        guard install == .idle, phase == .available else { return }
        guard let asset = release?.asset else {
            install = .failed("this release ships no disk image — open the release page instead")
            return
        }
        if Bundle.main.bundlePath.hasPrefix("/Volumes/") {
            install = .failed("this copy runs from a mounted image: copy it somewhere you can write first, then update there")
            return
        }
        install = .downloading
        installTask = Task { await self.perform(asset) }
    }

    /// Gives up on a download that is still in flight; nothing has been touched on disk yet.
    func cancelInstall() {
        guard case .downloading = install else { return }
        installTask?.cancel()
        install = .idle
    }

    /// After a failure: back to the button, so the download can be tried again.
    func retryInstall() {
        guard case .failed = install else { return }
        install = .idle
    }

    private func perform(_ asset: Asset) async {
        defer { installTask = nil }
        do {
            let dmg = try await self.fetch(asset)
            guard !Task.isCancelled else { install = .idle; return }
            install = .installing
            try Self.handOff(dmg: dmg)
            NSLog("SmartConnect: updates: installer started for \(release?.tag ?? "the update")")
            // One beat so the child is well on its way before this process — and its control
            // sockets, which the script's wait is really about — are gone.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { NSApp.terminate(nil) }
        } catch is CancellationError {
            install = .idle
        } catch let e as UpdateError {
            install = .failed(e.message)
        } catch {
            install = .failed((error as? URLError)?.code == .notConnectedToInternet
                              ? "this Mac went offline mid-download"
                              : error.localizedDescription)
        }
    }

    /// The release asset as a local disk image in the update folder. A `file://` asset (the
    /// self-test below) is copied rather than fetched; both paths end with the byte count the
    /// release promised, so a truncated download never reaches the installer.
    private func fetch(_ asset: Asset) async throws -> URL {
        guard let url = URL(string: asset.url) else {
            throw UpdateError(message: "the release's download link is invalid")
        }
        if url.isFileURL {
            let folder = try Self.updateFolder()
            let dest = folder.appendingPathComponent((asset.name as NSString).lastPathComponent)
            try? FileManager.default.removeItem(at: dest)
            do { try FileManager.default.copyItem(at: url, to: dest) }
            catch { throw UpdateError(message: "could not copy \(asset.name) — \(error.localizedDescription)") }
            return try Self.check(dest, asset)
        }
        let (temp, response) = try await URLSession.shared.download(from: url)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            throw UpdateError(message: "the download server answered HTTP \(http.statusCode)")
        }
        let folder = try Self.updateFolder()
        let dest = folder.appendingPathComponent((asset.name as NSString).lastPathComponent)
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: temp, to: dest)
        } catch {
            // Temp and cache can sit on different volumes (FileVault/container joining).
            do {
                try FileManager.default.copyItem(at: temp, to: dest)
                try? FileManager.default.removeItem(at: temp)
            } catch {
                throw UpdateError(message: "could not keep the download — \(error.localizedDescription)")
            }
        }
        return try Self.check(dest, asset)
    }

    private static func updateFolder() throws -> URL {
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent(updateDirName, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    /// Keep only a download of exactly the size the release advertised (0 = unchecked).
    private static func check(_ file: URL, _ asset: Asset) throws -> URL {
        let bytes = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int64
        guard let bytes, bytes > 0 else { throw UpdateError(message: "the download came back empty") }
        if asset.size > 0, bytes != asset.size {
            throw UpdateError(message: "the download is \(bytes) bytes where the release says \(asset.size) — it is truncated, try again")
        }
        return file
    }

    /// Runs the installer next to the app's own state and log files. It waits for us, mounts the
    /// image, stages the new bundle beside the old one, swaps, drops the quarantine the download
    /// carries and starts the new copy. Where this user can't write the folder the app lives in,
    /// the same script runs through one administrator prompt (its uid argument makes it start the
    /// new copy back in this login session, not as root).
    private static func handOff(dmg: URL) throws {
        let support = Paths.appSupport
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let script = support.appendingPathComponent("update.sh")
        try installScript.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)

        let destination = Bundle.main.bundleURL
        let arguments = [
            String(ProcessInfo.processInfo.processIdentifier),
            destination.lastPathComponent,
            destination.path,
            dmg.path,
            String(getuid())
        ]
        let log = support.appendingPathComponent("update.log")
        if FileManager.default.isWritableFile(atPath: destination.deletingLastPathComponent().path) {
            try spawn(executable: "/bin/bash", arguments: [script.path] + arguments, log: log)
        } else {
            let command = (["/bin/bash", script.path] + arguments)
                .map(quote).joined(separator: " ")
            try spawn(executable: "/usr/bin/osascript",
                      arguments: ["-e", "on run argv",
                                  "-e", "do shell script (item 1 of argv) with administrator privileges",
                                  "-e", "end run", command],
                      log: log)
        }
    }

    private static func spawn(executable: String, arguments: [String], log: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        var handle: FileHandle?
        if FileManager.default.createFile(atPath: log.path, contents: nil),
           let opened = try? FileHandle(forWritingTo: log) {
            opened.seekToEndOfFile()
            handle = opened
        }
        process.standardOutput = handle
        process.standardError = handle
        try process.run()
        try? handle?.close() // the child keeps its own descriptor; the pipe to it stays open
    }

    /// Single-quote wrapping that survives spaces, quotes and `$` in every path involved.
    private static func quote(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// The installer. It is a file rather than a Swift call on purpose: everything after the
    /// handover must keep working with this process gone (and possibly running as root). Failures
    /// are written to `<state folder>/update.log` **and** pushed as a macOS notification, since no
    /// window is left to show them.
    private static let installScript = """
    #!/bin/bash
    # SmartConnect's updater; started by the app (UpdateChecker.handOff).
    #   $1 pid of the app that started us     $2 name of the bundle inside the image
    #   $3 path of the installed bundle        $4 path of the release's disk image
    #   $5 uid of the user who ran the app
    set -u
    pid="$1"; name="$2"; dest="$3"; img="$4"; uid="$5"
    TAG="SmartConnect updater"

    # No window of ours is running when something here goes wrong, so a failure is logged *and*
    # pushed as a notification in the login session (this script may be running as root).
    notify() {
        if [ "$(id -u)" -eq 0 ]; then
            launchctl asuser "$uid" osascript -e 'on run argv' -e 'display notification (item 2 of argv) with title (item 1 of argv)' -e 'end run' "$1" "$2" >/dev/null 2>&1 || true
        else
            osascript -e 'on run argv' -e 'display notification (item 2 of argv) with title (item 1 of argv)' -e 'end run' "$1" "$2" >/dev/null 2>&1 || true
        fi
    }

    fail() {
        echo "$TAG: failed: $1"
        notify "$TAG" "Update failed: $1"
        exit 1
    }

    echo "$TAG: waiting for the running copy (pid $pid) to exit"
    for _ in $(seq 1 240); do kill -0 "$pid" 2>/dev/null || break; sleep 0.25; done
    kill -0 "$pid" 2>/dev/null && fail "gave up waiting for the running copy to exit"

    mnt="$(mktemp -d /tmp/smartconnect-update.XXXXXX)" || fail "no temporary folder for the image"
    hdiutil attach "$img" -nobrowse -readonly -mountpoint "$mnt" -quiet || fail "could not open $img"
    trap 'hdiutil detach "$mnt" -quiet 2>/dev/null || true' EXIT

    src="$mnt/$name"
    [ -d "$src" ] || fail "the image holds no $name"

    stage="$dest.updating.$$"
    rm -rf "$stage"
    ditto "$src" "$stage" || { rm -rf "$stage"; fail "could not copy the new version aside"; }
    rm -rf "$dest" || { rm -rf "$stage"; fail "$dest is not writable"; }
    mv "$stage" "$dest" || { rm -rf "$stage"; fail "could not swap the new version in"; }
    xattr -dr com.apple.quarantine "$dest" 2>/dev/null || true

    ver="$(defaults read "$dest/Contents/Info.plist" CFBundleShortVersionString 2>/dev/null || echo '?')"
    echo "$TAG: installed $ver at $dest"
    if [ "$(id -u)" -eq 0 ]; then
        launchctl asuser "$uid" open -n "$dest" 2>/dev/null || fail "installed as root, but could not start it in your session"
    else
        open -n "$dest" || fail "installed, but could not start it"
    fi
    echo "$TAG: done"
    """

    /// `--self-test-update`: puts the copy that is running through a disk image of itself and
    /// offers it as a release, so download → replace → restart can be exercised end to end
    /// without publishing anything (it installs exactly the bits already running). The image is
    /// built outside the bundle, so it can't be staged over itself.
    func runSelfTest() {
        selfTest = true
        Task {
            let dmg = FileManager.default.temporaryDirectory
                .appendingPathComponent("SmartConnect-\(Self.version)-\(Self.updateArchitecture)-selftest.dmg")
            do { try? FileManager.default.removeItem(at: dmg) } // hdiutil refuses to overwrite
            guard await Self.run("/usr/bin/hdiutil",
                                 ["create", "-volname", "SmartConnect",
                                  "-srcfolder", Bundle.main.bundlePath, "-ov", "-format", "UDZO",
                                  dmg.path]) else {
                phase = .failed("self-test: could not build a disk image of this copy")
                return
            }
            let size = (try? FileManager.default.attributesOfItem(atPath: dmg.path))?[.size] as? Int64 ?? 0
            release = Release(tag: "v\(Self.version)+selftest", name: "Self-test image",
                              url: Self.releasePage, published: nil,
                              asset: Asset(url: dmg.absoluteString, name: dmg.lastPathComponent,
                                           size: size))
            phase = .available
            checkedAt = Date()
            install = .idle
            NSLog("SmartConnect: updates: self-test ready (\(dmg.path), \(size) bytes)")
            UpdatePromptController.shared.present()
        }
    }

    /// One detached command, answered when it exits; output goes nowhere (hdiutil, that is fine).
    private static func run(_ executable: String, _ arguments: [String]) async -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        return await withCheckedContinuation { continuation in
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus == 0) }
            do { try process.run() }
            catch {
                NSLog("SmartConnect: updates: could not start \(executable): \(error)")
                continuation.resume(returning: false)
            }
        }
    }

    /// "v0.2.0" > "0.1.0", "0.10.0" > "0.9.0", "v1" > "0.1.0": numeric per dot-separated part,
    /// missing parts count as 0, and a tag suffix ("-beta", as on a hand-cut release) drops. A
    /// tag that compares equal (or below) is the version we already run.
    static func isNewer(_ tag: String, than version: String) -> Bool {
        func numbers(_ s: String) -> [Int] {
            s.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
                .split(separator: ".")
                .map { part in Int(part.prefix(while: { $0.isNumber })) ?? 0 }
        }
        let a = numbers(tag)
        let b = numbers(version)
        for i in 0..<max(a.count, b.count) {
            let left = i < a.count ? a[i] : 0
            let right = i < b.count ? b[i] : 0
            if left != right { return left > right }
        }
        return false
    }
}

/// Owns the app-level dialog that announces a newer GitHub release. The dialog lives in its own
/// small window so it appears even when the main window is closed (SmartConnect is a menu-bar
/// app), floats above the main window, and keeps showing download progress / failures until the
/// app hands itself over to `update.sh` and quits. It is deliberately non-blocking: a nested
/// `NSApp.runModal` loop stops Swift concurrency MainActor work, so the download task would never
/// start while the prompt is open.
@MainActor
final class UpdatePromptController: NSObject, NSWindowDelegate {
    static let shared = UpdatePromptController()
    private var window: NSWindow?

    func present() {
        if let window, window.isVisible {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }
        let host = NSHostingController(rootView: UpdatePromptView())
        let window = NSWindow(contentViewController: host)
        window.title = "SmartConnect Update"
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.isMovableByWindowBackground = true
        window.level = .modalPanel
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        window.delegate = self
        window.center()
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    /// The prompt's Later / View Release path, and the red close button.
    func dismiss() {
        window?.close()
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        switch UpdateChecker.shared.install {
        case .installing:
            // The process is about to terminate for the swap; keep the prompt up.
            return false
        case .downloading:
            UpdateChecker.shared.cancelInstall()
            return true
        case .idle, .failed:
            return true
        }
    }

    func windowWillClose(_ notification: Notification) {
        if UpdateChecker.shared.installFailed { UpdateChecker.shared.retryInstall() }
        window = nil
    }
}

/// Content of the update prompt window: release name, version comparison, disk-image size,
/// download/install progress with Cancel, or the failure with Try Again / View Release.
struct UpdatePromptView: View {
    @ObservedObject private var updates = UpdateChecker.shared

    private var isDownloading: Bool { updates.install == .downloading }
    private var isInstalling: Bool { updates.install == .installing }

    private var title: String {
        guard let release = updates.release else { return "Update Available" }
        return "SmartConnect \(release.tag) is available"
    }

    private var detail: String {
        var parts = ["You have version \(UpdateChecker.version)."]
        if let at = updates.publishedText { parts.append("Published \(at).") }
        return parts.joined(separator: " ")
    }

    private var message: String {
        if updates.installFailed {
            return "The update could not be completed. Try again, or open the release page."
        }
        if isInstalling {
            return "SmartConnect is replacing this copy and will restart when it is done. Your settings and pairing state are kept."
        }
        if isDownloading {
            return "Downloading the release disk image; the installer starts as soon as it is complete."
        }
        guard updates.release?.asset != nil else {
            return "This release has no disk image to install from. Open the release page to update by hand."
        }
        return "Download the update and SmartConnect will replace this copy and restart. Your settings and pairing state are kept."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 14) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.system(size: 38))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.title2.bold())
                        .lineLimit(2)
                    Text(detail)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            if let name = updates.release?.name, !name.isEmpty {
                Text(name)
                    .font(.headline)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Text(message)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let asset = updates.release?.asset, updates.available {
                Text(asset.size > 0
                     ? "\(asset.name) — \(ByteCountFormatter.string(fromByteCount: asset.size, countStyle: .file))"
                     : asset.name)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let step = updates.installStatus {
                HStack(alignment: .top, spacing: 8) {
                    if isDownloading || isInstalling {
                        ProgressView().controlSize(.small)
                    }
                    Text(step)
                        .font(.callout)
                        .foregroundStyle(updates.installFailed ? Color.red : Color.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 0)
            HStack(spacing: 10) {
                Button("Later") { UpdatePromptController.shared.dismiss() }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isDownloading || isInstalling)
                Spacer(minLength: 8)
                if isDownloading {
                    Button("Cancel") { updates.cancelInstall() }
                } else if isInstalling {
                    EmptyView()
                } else if updates.installFailed {
                    Button("View Release") { openRelease() }
                    Button("Try Again") {
                        updates.retryInstall()
                        updates.downloadAndInstall()
                    }
                    .keyboardShortcut(.defaultAction)
                } else {
                    Button("View Release") { openRelease() }
                    if updates.release?.asset != nil {
                        Button("Download and Install") { updates.downloadAndInstall() }
                            .keyboardShortcut(.defaultAction)
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 500, height: 330, alignment: .topLeading)
    }

    private func openRelease() {
        if let url = URL(string: updates.release?.url ?? UpdateChecker.releasePage) {
            NSWorkspace.shared.open(url)
        }
        UpdatePromptController.shared.dismiss()
    }
}

struct SettingsView: View {
    let embedded: Bool
    @ObservedObject private var updates = UpdateChecker.shared
    fileprivate var _daemon: EnvironmentObject<DaemonClient> = EnvironmentObject()
    private var daemon: DaemonClient { _daemon.wrappedValue }

    init(embedded: Bool = false) {
        self.embedded = embedded
    }
    fileprivate var _showNotifApps: State<Bool> = State(initialValue: false)
    private var showNotifApps: Bool {
        get { _showNotifApps.wrappedValue }
        nonmutating set { _showNotifApps.wrappedValue = newValue }
    }
    fileprivate var _launchAtLogin: State<Bool> = State(initialValue: SMAppService.mainApp.status == .enabled)
    private var launchAtLogin: Bool {
        get { _launchAtLogin.wrappedValue }
        nonmutating set { _launchAtLogin.wrappedValue = newValue }
    }
    fileprivate var _showInDock: State<Bool> = State(initialValue: UserDefaults.standard.bool(forKey: "showInDock"))
    private var showInDock: Bool {
        get { _showInDock.wrappedValue }
        nonmutating set {
            _showInDock.wrappedValue = newValue
            UserDefaults.standard.set(newValue, forKey: "showInDock")
        }
    }
    fileprivate var _shareHubEnabled: State<Bool> = State(
        initialValue: UserDefaults.standard.object(forKey: "shareHubEnabled") as? Bool ?? true)
    private var shareHubEnabled: Bool {
        get { _shareHubEnabled.wrappedValue }
        nonmutating set {
            _shareHubEnabled.wrappedValue = newValue
            UserDefaults.standard.set(newValue, forKey: "shareHubEnabled")
            ShareHubController.shared.applySettings()
        }
    }
    fileprivate var _shareHubAnchor: State<String> = State(
        initialValue: ShareHubController.currentPreset().rawValue)
    private var shareHubAnchor: String {
        get { _shareHubAnchor.wrappedValue }
        nonmutating set {
            _shareHubAnchor.wrappedValue = newValue
            if let anchor = ShareHubAnchor(rawValue: newValue) {
                ShareHubController.shared.setAnchor(anchor)
            }
        }
    }
    fileprivate var _shareServeEnabled: State<Bool> = State(
        initialValue: UserDefaults.standard.bool(forKey: "shareServeEnabled"))
    private var shareServeEnabled: Bool {
        get { _shareServeEnabled.wrappedValue }
        nonmutating set {
            _shareServeEnabled.wrappedValue = newValue
            UserDefaults.standard.set(newValue, forKey: "shareServeEnabled")
            Task { await applyShareServe() }
        }
    }
    fileprivate var _shareServeAllowDelete: State<Bool> = State(
        initialValue: UserDefaults.standard.object(forKey: "shareServeAllowDelete") as? Bool ?? true)
    private var shareServeAllowDelete: Bool {
        get { _shareServeAllowDelete.wrappedValue }
        nonmutating set {
            _shareServeAllowDelete.wrappedValue = newValue
            UserDefaults.standard.set(newValue, forKey: "shareServeAllowDelete")
            if shareServeEnabled {
                Task { await applyShareServe() }
            }
        }
    }
    fileprivate var _shareServeDir: State<String> = State(
        initialValue: UserDefaults.standard.string(forKey: "shareServeDir")
            ?? ("~/Downloads/SmartConnectShare" as NSString).expandingTildeInPath)
    private var shareServeDir: String {
        get { _shareServeDir.wrappedValue }
        nonmutating set {
            _shareServeDir.wrappedValue = newValue
            UserDefaults.standard.set(newValue, forKey: "shareServeDir")
        }
    }
    fileprivate var _shareServeStatus: State<String?> = State(initialValue: nil)
    private var shareServeStatus: String? {
        get { _shareServeStatus.wrappedValue }
        nonmutating set { _shareServeStatus.wrappedValue = newValue }
    }

    /// Push the Settings share state to the daemon (start/stop the serve helper).
    private func applyShareServe() async {
        if shareServeEnabled {
            try? FileManager.default.createDirectory(atPath: shareServeDir, withIntermediateDirectories: true)
            let reply = await daemon.serveStart(dir: shareServeDir, readOnly: !shareServeAllowDelete)
            shareServeStatus = reply["ok"] as? Bool == true
                ? "Sharing \(shareServeDir) — the phone can browse it in Smart Connect's Files tab."
                : (reply["message"] as? String ?? "Couldn't start sharing.")
        } else {
            _ = await daemon.serveStop()
            shareServeStatus = "Not sharing."
        }
    }
    fileprivate var _phoneDisplayMode: State<String> = State(
        initialValue: UserDefaults.standard.string(forKey: "phoneDisplayMode") ?? "mirror")
    private var phoneDisplayMode: String {
        get { _phoneDisplayMode.wrappedValue }
        nonmutating set {
            _phoneDisplayMode.wrappedValue = newValue
            UserDefaults.standard.set(newValue, forKey: "phoneDisplayMode")
        }
    }
    fileprivate var _appearance: State<String> = State(initialValue: AppAppearance.current)
    private var appearance: String {
        get { _appearance.wrappedValue }
        nonmutating set { _appearance.wrappedValue = newValue }
    }
    fileprivate var _allTiles: State<Bool> = State(initialValue: UserDefaults.standard.bool(forKey: "allTiles"))
    private var allTiles: Bool {
        get { _allTiles.wrappedValue }
        nonmutating set { _allTiles.wrappedValue = newValue }
    }
    fileprivate var _appStreamOrientation: State<String> = State(initialValue: StreamHost.appStreamOrientation)
    private var appStreamOrientation: String {
        get { _appStreamOrientation.wrappedValue }
        nonmutating set { _appStreamOrientation.wrappedValue = newValue }
    }
    fileprivate var _notificationDelivery: State<String> = State(initialValue: NotificationDelivery.current)
    private var notificationDelivery: String {
        get { _notificationDelivery.wrappedValue }
        nonmutating set { _notificationDelivery.wrappedValue = newValue }
    }
    fileprivate var _filesError: State<String?> = State(initialValue: nil)
    private var filesError: String? {
        get { _filesError.wrappedValue }
        nonmutating set { _filesError.wrappedValue = newValue }
    }
    private var receiveDir: String {
        daemon.status?.receiveDir ?? "~/Downloads/Smart Connect"
    }
    private var receiveDirDisplay: String {
        (receiveDir as NSString).abbreviatingWithTildeInPath
    }
    private var recentFiles: [ReceivedFile] {
        daemon.status?.recentFiles ?? []
    }
    fileprivate var _error: State<String?> = State(initialValue: nil)
    private var error: String? {
        get { _error.wrappedValue }
        nonmutating set { _error.wrappedValue = newValue }
    }

    private func chooseReceiveFolder() {
        let panel = NSOpenPanel()
        panel.title = "Choose where files from the phone are saved"
        panel.prompt = "Choose"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        if FileManager.default.fileExists(atPath: receiveDir) {
            panel.directoryURL = URL(fileURLWithPath: receiveDir, isDirectory: true)
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            let reply = await daemon.setReceiveDir(url.path)
            if reply["ok"] as? Bool == true {
                _filesError.wrappedValue = nil
            } else {
                _filesError.wrappedValue = reply["message"] as? String ?? "Could not change the folder"
            }
        }
    }

    private func fileIcon(_ kind: String) -> String {
        switch kind {
        case "clipboard_image": return "photo"
        case "clipboard_files": return "doc.on.doc"
        case "gallery": return "photo.on.rectangle"
        default: return "folder"
        }
    }

    private func fileKindLabel(_ kind: String) -> String {
        switch kind {
        case "clipboard_image": return "Clipboard image"
        case "clipboard_files": return "Clipboard files"
        case "gallery": return "Saved from gallery"
        default: return "Shared from phone"
        }
    }

    var body: some View {
        Form {
            Section("General") {
                Toggle("Start SmartConnect at login", isOn: _launchAtLogin.projectedValue)
                    .onChange(of: launchAtLogin) { enabled in
                        do {
                            if enabled { try SMAppService.mainApp.register() }
                            else { try SMAppService.mainApp.unregister() }
                        } catch {
                            self.error = error.localizedDescription
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }
                    }
                if let error { Text(error).font(.caption).foregroundStyle(.red) }
            }
            Section("Updates") {
                LabeledContent("This copy") { Text(UpdateChecker.version) }
                Text(updates.status)
                    .font(.caption)
                    .foregroundStyle(updates.available ? Color.accentColor : Color.secondary)
                HStack(spacing: 8) {
                    Button {
                        Task { await updates.check() }
                    } label: {
                        Label(updates.phase == .checking ? "Checking…" : "Check for Updates",
                              systemImage: updates.phase == .checking ? "hourglass" : "arrow.clockwise")
                    }
                    .controlSize(.small)
                    .disabled(updates.phase == .checking)
                    Spacer(minLength: 8)
                    Button {
                        if let url = URL(string: updates.release?.url ?? UpdateChecker.releasePage) {
                            NSWorkspace.shared.open(url)
                        }
                    } label: {
                        Label(updates.available ? "View release" : "Releases on GitHub",
                              systemImage: "safari")
                    }
                    .controlSize(.small)
                }
                if updates.available && updates.install == .idle {
                    HStack(spacing: 8) {
                        Button {
                            updates.downloadAndInstall()
                        } label: {
                            Label("Download and Install", systemImage: "arrow.down.circle")
                        }
                        .controlSize(.small)
                        if let asset = updates.release?.asset {
                            Text("(\(asset.name), \(ByteCountFormatter.string(fromByteCount: asset.size, countStyle: .file)))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                if let step = updates.installStatus {
                    HStack(spacing: 8) {
                        if updates.install == .downloading || updates.install == .installing {
                            ProgressView().controlSize(.small)
                        }
                        Text(step)
                            .font(.caption)
                            .foregroundStyle(updates.installFailed ? Color.red : Color.secondary)
                        Spacer(minLength: 8)
                        if updates.install == .downloading {
                            Button("Cancel") { updates.cancelInstall() }
                                .controlSize(.small)
                        }
                        if updates.installFailed {
                            Button("Try again") { updates.retryInstall() }
                                .controlSize(.small)
                        }
                    }
                }
                Text("Checks the project's GitHub releases fresh (bypassing cached responses) a few seconds after launch, whenever you open the app (activation, main window or menu-bar panel), hourly while it runs, and whenever you press the button; a newer version opens an update prompt with **Download and Install**, **View Release** and **Later**. *Download and Install* fetches the release's disk image, replaces this copy with it and starts the new one — the app restarts, your settings and pairing state stay in the state folder. A release ships without an image (or you prefer your own way), *View release* opens the page in your browser.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Notifications") {
                Picker("Phone notifications", selection: _notificationDelivery.projectedValue) {
                    Text("Banner and sound").tag(NotificationDelivery.bannerSound)
                    Text("Banner only (no sound)").tag(NotificationDelivery.bannerOnly)
                    Text("Off (no banner or sound)").tag(NotificationDelivery.off)
                }
                .onChange(of: notificationDelivery) { value in
                    // Read fresh on every notification, so this applies from the next one on.
                    UserDefaults.standard.set(value, forKey: NotificationDelivery.key)
                }
                Text("How the phone's notifications reach the Mac. **Banner and sound** (the default) shows a floating banner with the source app's icon and plays the alert sound; **Banner only** shows the banner quietly; **Off** raises no banner and no sound — the notification still appears in SmartConnect's own Notifications page. Calls keep their floating card in every mode. For a blanket silence, use the **DND** button in the menu-bar panel or on the Phone page: it turns the phone's do-not-disturb on for this Mac so the phone stops sending notifications entirely (including calls) until DND is turned off.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LabeledContent("Notification sync per app") {
                    Button("Manage…") { showNotifApps = true }
                        .controlSize(.small)
                }
                .sheet(isPresented: _showNotifApps.projectedValue) {
                    NotificationAppsView()
                        .environmentObject(daemon)
                }
                Text("Turn individual apps off: muted apps raise no banner or sound and are hidden from the Notifications lists. Stored in the daemon (`notif-mute.json`), shared with the control socket.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Files from phone") {
                LabeledContent("Save shared files to") {
                    HStack(spacing: 8) {
                        Text(receiveDirDisplay)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .help(receiveDir)
                        Button("Change…") { chooseReceiveFolder() }
                            .controlSize(.small)
                    }
                }
                HStack(spacing: 8) {
                    Button {
                        ReceivedFileReveal.openFolder(receiveDir)
                    } label: {
                        Label("Show folder in Finder", systemImage: "folder")
                    }
                    .controlSize(.small)
                    Spacer(minLength: 8)
                }
                if let filesError {
                    Text(filesError).font(.caption).foregroundStyle(.red)
                }
                if recentFiles.isEmpty {
                    Text("Files sent from the phone and images or files copied on the phone arrive here. Clipboard images also go straight onto the Mac clipboard; clipboard files are saved here and put on the clipboard.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Text("Recent")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    ForEach(Array(recentFiles.prefix(12))) { file in
                        HStack(spacing: 8) {
                            Image(systemName: fileIcon(file.kind))
                                .font(.system(size: 13))
                                .frame(width: 18)
                                .foregroundStyle(Color.accentColor)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(file.name)
                                    .font(.callout)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Text("\(fileKindLabel(file.kind)) • \(ByteCountFormatter.string(fromByteCount: Int64(file.size), countStyle: .file))")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Button("Show in Finder") {
                                ReceivedFileReveal.show(paths: [file.path])
                            }
                            .controlSize(.small)
                        }
                    }
                }
            }
            Section("Appearance") {
                Picker("Theme", selection: _appearance.projectedValue) {
                    Text("System").tag(AppAppearance.system)
                    Text("Light").tag(AppAppearance.light)
                    Text("Dark").tag(AppAppearance.dark)
                }
                .onChange(of: appearance) { value in
                    // Saved for the next launch and applied now, so the window, the menu-bar
                    // panel and any open sheet switch together.
                    UserDefaults.standard.set(value, forKey: AppAppearance.key)
                    AppAppearance.apply(value)
                }
                Text("System follows the Mac's Light/Dark setting. Light and Dark force the app's own theme — useful when the phone's UI or a screen recording should stay readable either way. Applies immediately and is remembered across launches.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Show SmartConnect in the Dock", isOn: _showInDock.projectedValue)
                    .onChange(of: showInDock) { on in
                        // Takes effect immediately; also saved for the next launch. The toggle
                        // writes the State directly (its binding is `_showInDock.projectedValue`),
                        // so this is where the value has to be persisted for launch to see it.
                        UserDefaults.standard.set(on, forKey: "showInDock")
                        NSApp.setActivationPolicy(on ? .regular : .accessory)
                    }
                Text("When off, SmartConnect lives in the menu bar only (its current behaviour). When on, it also gets a Dock tile — closing the window then hides to the Dock instead of only the menu bar. The Dock icon also gives it a second way to reopen the window: clicking the tile.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Experimental") {
                Picker("Stream apps in", selection: _appStreamOrientation.projectedValue) {
                    Text("Landscape (tablet size)").tag("landscape")
                    Text("Portrait (phone shape)").tag("portrait")
                }
                .onChange(of: appStreamOrientation) { value in
                    UserDefaults.standard.set(value, forKey: "appStreamOrientation")
                }
                Text("Shape of the virtual display new app streams run on. Landscape opens apps on a wide 1600×900 display (tablet proportions); portrait keeps the phone's own screen shape, so portrait-only apps stream tall. Applies to the next app you open — already-open stream windows keep their display. Screen share keeps its own resolution. Turn to portrait if an app shows nothing or misrenders on the wide display.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Advertise every phone feature tile", isOn: _allTiles.projectedValue)
                    .onChange(of: allTiles) { on in
                        UserDefaults.standard.set(on, forKey: "allTiles")
                        // The tile map is fixed at daemon start, so the daemon has to restart
                        // for this to show up; the phone reconnects on its own.
                        AppDelegate.shared?.restartDaemon()
                    }
                Text("Shows every tile the phone can draw — Screen share, Mobile desktop, Webcam, App streaming, Clipboard sync, Cross Control, PC lock and Hotspot. Taps of features this port can't answer wait about 20 s on the phone and time out; the mobile-desktop tile may trigger a screen-capture consent prompt. Takes effect when the daemon restarts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Share Hub") {
                Toggle("Show Share Hub pill", isOn: Binding(
                    get: { shareHubEnabled }, set: { shareHubEnabled = $0 }))
                Picker("Pill position", selection: Binding(
                    get: { shareHubAnchor }, set: { shareHubAnchor = $0 })) {
                    ForEach(ShareHubAnchor.allCases, id: \.self) { anchor in
                        Text(anchor.label).tag(anchor.rawValue)
                    }
                }
                .disabled(!shareHubEnabled)
                Text("The pill always sticks to a screen edge (top, left or right — never mid-screen): click it to open the drop area, drag files onto it to send them to your phone, or drag the pill along an edge to reposition it; it snaps flush to the nearest edge when you let go.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("Phone display mode", selection: Binding(
                    get: { phoneDisplayMode }, set: { phoneDisplayMode = $0 })) {
                    Text("Main display").tag("mirror")
                    Text("Extend display").tag("extend")
                }
                .pickerStyle(.segmented)
                Text("2nd display (the panel's Main/Extend buttons toggle it directly): Main display shows this Mac's main screen on the phone; Extend display creates a virtual display at the phone's size as this Mac's second screen (like an HDMI dummy plug; falls back to a second attached display, then the main one) and shows it on the phone — drag windows there and they appear on the phone. Tapping or dragging on the phone controls this Mac (tap = click, hold = right-click, two fingers = scroll; needs Accessibility permission, as for Cross Control).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Divider()
                Toggle("Share a folder with the phone", isOn: Binding(
                    get: { shareServeEnabled }, set: { shareServeEnabled = $0 }))
                HStack {
                    Text(shareServeDir)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Choose…") {
                        let panel = NSOpenPanel()
                        panel.title = "Folder to share with the phone"
                        panel.canChooseDirectories = true
                        panel.canChooseFiles = false
                        panel.allowsMultipleSelection = false
                        panel.directoryURL = URL(fileURLWithPath: shareServeDir)
                        if panel.runModal() == .OK, let url = panel.url {
                            shareServeDir = url.path
                            if shareServeEnabled {
                                Task { await applyShareServe() }
                            }
                        }
                    }
                    .controlSize(.small)
                    .disabled(!shareServeEnabled)
                }
                Toggle("Allow the phone to delete files (moves them to Trash)", isOn: Binding(
                    get: { shareServeAllowDelete }, set: { shareServeAllowDelete = $0 }))
                .disabled(!shareServeEnabled)
                HStack {
                    Button("Manage shared files…") {
                        ShareHubController.shared.showManageWindow()
                    }
                    .controlSize(.small)
                    if let shareServeStatus {
                        Text(shareServeStatus)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                Text("While sharing, this folder appears on the phone under Smart Connect → Files; checked items in the manager are the ones the phone can download, the rest stay Mac-only.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Data") {
                LabeledContent("State folder") {
                    Button(Paths.appSupport.path) {
                        NSWorkspace.shared.open(Paths.appSupport)
                    }
                    .buttonStyle(.link)
                }
                LabeledContent("Daemon") {
                    if daemon.online {
                        Text("running")
                            .foregroundStyle(.green)
                    } else {
                        Button("stopped — Start") { daemon.startDaemon() }
                            .buttonStyle(.link)
                            .foregroundStyle(.orange)
                            .help("The smartconnectd daemon is not running — click to start it")
                    }
                }
                LabeledContent("Logs") {
                    Button("Show in Finder") {
                        try? FileManager.default.createDirectory(at: Paths.logs, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([Paths.daemonLog])
                    }
                    .buttonStyle(.link)
                }
                LabeledContent("Gallery cache") {
                    Button("Clear gallery cache") {
                        Task {
                            let reply = await daemon.request("{\"cmd\":\"gallery_clear\"}")
                            if reply["ok"] as? Bool == true { GalleryStore.shared.clearLocalState() }
                        }
                    }
                    .controlSize(.small)
                }
                Text("Gallery thumbnails and full-resolution photos or videos you open are cached under \(Paths.cache.appendingPathComponent("gallery").path). Clearing removes them from this Mac; the phone keeps its originals.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("This port") {
                Text("Pairing, connection, notifications, clipboard, SMS, PC lock and hotspot are implemented. The phone shows tiles for PC lock, Hotspot, Clipboard sync, App streaming and Screen share / Mobile desktop; the *Streams* section of the Phone page can start and close streams from the PC. Cross Control, phone-as-display and the virtual webcam are not part of this release; show their tiles with the switch above (their taps time out). Screen share streams with video and input verified on a device through the *Screen share* tile.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                Text("Bluetooth: desktop-side wake works. macOS cannot put custom service data in a BLE advertisement, so first-time pairing may need the phone's app in the foreground.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .padding(embedded ? 0 : 8)
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("shareHubAnchorChanged"))) { _ in
            _shareHubAnchor.wrappedValue = ShareHubController.currentPreset().rawValue
        }
    }
}

// MARK: - Stream host (App streaming + Screen share / Mobile desktop)

// Port of the `smartconnect-mirror --host` control plane (`upstream-linux/mirror`) into the
// menu-bar app: the phone offers H.264 over standard WebRTC, a WKWebView window answers it, and
// all signalling travels the daemon's control socket (`watch` in, `send` out; one JSON line per
// frame). Screen share / Mobile desktop first answers service 1 `cmd 0`, then both flows use
// service 15 for the stream and service 16 for input. References: docs/protocol/mirroring.md and
// docs/protocol/app-streaming.md. Status: implemented, **not yet verified on a device**.

/// The only candidates usable with the phone are UDP host candidates on our LAN. Same precedence
/// as upstream `mirror/src/ice.rs`: `SMARTCONNECT_ICE_ADDRESSES` overrides everything, then the
/// daemon's `pcAddress` (the address the phone reached us on), then private IPv4 addresses.
struct StreamIceFilter {
    private enum Mode {
        case any               // env "all" / "*" → every UDP candidate
        case list([String])    // exact IPv4s and CIDRs, e.g. "192.168.1.0/24,10.0.0.0/8"
        case address(String)
        case privateLan
    }
    private let mode: Mode

    static func current(pcAddress: String?) -> StreamIceFilter {
        let env = ProcessInfo.processInfo.environment["SMARTCONNECT_ICE_ADDRESSES"]?
            .trimmingCharacters(in: .whitespaces) ?? ""
        if !env.isEmpty {
            let entries = env.split(whereSeparator: { $0 == "," || $0 == " " }).map(String.init)
            if let first = entries.first, first.lowercased() == "all" || first == "*" {
                return StreamIceFilter(mode: .any)
            }
            return StreamIceFilter(mode: .list(entries.filter { !$0.isEmpty }))
        }
        let pc = (pcAddress ?? "").trimmingCharacters(in: .whitespaces)
        return StreamIceFilter(mode: pc.isEmpty ? .privateLan : .address(pc))
    }

    /// Candidate line: `candidate:<foundation> <component> <transport> <priority> <address> <port> typ …`
    func allows(_ candidate: String) -> Bool {
        let trimmed = candidate.hasPrefix("a=") ? String(candidate.dropFirst(2)) : candidate
        let fields = trimmed.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard fields.count >= 5, fields[0].hasPrefix("candidate:"),
              fields[2].lowercased() == "udp" else { return false }
        let address = fields[4]
        switch mode {
        case .any: return true
        case .address(let pc): return address == pc
        case .privateLan: return StreamIceFilter.isPrivateIPv4(address)
        case .list(let entries): return entries.contains { StreamIceFilter.entryMatches($0, address) }
        }
    }

    private static func entryMatches(_ entry: String, _ address: String) -> Bool {
        guard entry.contains("/") else { return entry == address }
        let bits = Int(entry.split(separator: "/").last ?? "") ?? 0
        guard bits >= 0, bits <= 32,
              let base = entry.split(separator: "/").first.map(String.init),
              let a = ipv4(base), let c = ipv4(address) else { return false }
        let mask: UInt32 = bits == 0 ? 0 : (~UInt32(0) << (32 - UInt32(bits)))
        return (c & mask) == (a & mask)
    }

    private static func ipv4(_ s: String) -> UInt32? {
        let parts = s.split(separator: ".")
        guard parts.count == 4 else { return nil }
        var out: UInt32 = 0
        for p in parts {
            guard let o = UInt32(p), o <= 255 else { return nil }
            out = (out << 8) | o
        }
        return out
    }

    private static func isPrivateIPv4(_ s: String) -> Bool {
        guard let addr = ipv4(s) else { return false }
        let o1 = addr >> 24, o2 = (addr >> 16) & 0xFF
        return o1 == 10 || (o1 == 172 && (16...31).contains(o2)) || (o1 == 192 && o2 == 168)
    }

    var label: String {
        switch mode {
        case .any: return "all (env)"
        case .address: return "pcAddress"
        case .privateLan: return "private LAN"
        case .list: return "explicit list (env)"
        }
    }
}

/// One streamed view or app, keyed by its `sessionId`.
@MainActor
final class StreamSession {
    let sid: Int64
    let pkg: String
    /// Echoed back in `cmd 4`, `cmd 20` and the close; may be a JSON null as received.
    let userId: Any
    let cmp: Any?
    let shortcutId: Any?
    var name: String?
    let isView: Bool
    private(set) var mid = ""
    private(set) var answered = false
    private(set) var displayId: Int64?
    private(set) var capRequested: Set<Int> = []
    private(set) var stream: (Int, Int)?
    private(set) var closing = false
    /// Modifier keys the webview reports as held (with the flags they were pressed with);
    /// released before the closing `cmd 7` so the phone is not left with stuck keys.
    private(set) var heldMods: [(key: Int, flags: Int)] = []
    /// Local candidates that arrived before the answer went out; flushed right after `cmd 4`.
    private(set) var pendingLocal: [(mLine: Int, candidate: String)] = []
    /// Offer awaiting the page's ready signal.
    var pendingOffer: String?
    /// Set once a headless close is scheduled, so the cmd 13 and safety timers don't double-book.
    var headlessClosed = false
    private(set) var window: StreamWindow?
    /// True for notification "background actions": answered with no window, released right
    /// after the phone fires the intent (svc 15 cmd 13 for the virtual display).
    let headless: Bool

    init(sid: Int64, pkg: String, userId: Any, cmp: Any?, shortcutId: Any?, name: String?,
         isView: Bool, headless: Bool = false) {
        self.sid = sid
        self.pkg = pkg
        self.userId = userId
        self.cmp = cmp
        self.shortcutId = shortcutId
        self.name = name
        self.isView = isView
        self.headless = headless
    }

    var windowTitle: String {
        if headless {
            return "\(name ?? pkg) — headless"
        }
        if isView {
            return ["mirror": "Phone — Smart Connect", "desktop": "Mobile desktop — Smart Connect",
                    "mobile": "Virtual phone — Smart Connect"][pkg] ?? "\(pkg) — Phone"
        }
        return "\(name ?? pkg) — Phone"
    }

    /// Records the display id and asks the phone, once per display, for a virtual
    /// keyboard + mouse (svc 16 REQUEST_CAP, caps bit0 keyboard | bit1 mouse).
    func learnDisplay(_ body: [String: Any]) {
        guard let d = StreamValue.int(body["displayId"]), d >= 0 else { return }
        displayId = Int64(d)
        // Headless sessions never receive input, so they skip the capability request entirely
        // (the Linux host does the same).
        if headless {
            return
        }
        let first = !capRequested.contains(d)
        capRequested.insert(d)
        if first {
            NSLog("SmartConnect: stream \(sid) (\(pkg)): input: requesting keyboard+mouse on display \(d)")
            StreamHost.shared.input16(1, ["ver": 1, "displayId": d, "caps": 3])
        }
        StreamHost.shared.pushDisplay(self)
    }

    func learnStreamSize(_ body: [String: Any]) {
        if let w = StreamValue.int(body["width"]), let h = StreamValue.int(body["height"]),
           w > 0, h > 0 {
            stream = (w, h)
        }
    }

    func noteAnswer(mid: String) {
        self.mid = mid
        answered = true
    }

    func noteMods(_ held: [[String: Any]]) {
        heldMods = held.compactMap { entry in
            guard let key = StreamValue.int(entry["key"]) else { return nil }
            return (key, StreamValue.int(entry["flags"]) ?? 0)
        }
    }

    func noteLocalCandidate(mLine: Int, candidate: String) {
        pendingLocal.append((mLine, candidate))
    }

    /// Closes the window. When we initiated the close, release held phone keys and send cmd 7
    /// first (the phone releases the virtual display on cmd 7; a phone-initiated close must not
    /// be answered with one).
    func close(why: String, tellPhone: Bool) {
        guard !closing else { return }
        closing = true
        NSLog("SmartConnect: stream \(sid) (\(pkg)) closing: \(why)")
        if tellPhone {
            for mod in heldMods {
                StreamHost.shared.input16(3, ["displayId": Int(displayId ?? 0), "flags": mod.flags,
                                              "key": mod.key, "down": false, "metaState": 0])
            }
            heldMods = []
            StreamHost.shared.send15(7, ["sessionId": Int(sid), "error": 0])
        }
        window?.closeWindowOnly()
    }

    func attach(window: StreamWindow, offer: String) {
        self.window = window
        pendingOffer = offer
    }

    func raise() {
        window?.makeKeyAndOrderFront()
    }
}

enum StreamValue {
    static func int(_ v: Any?) -> Int? {
        if let i = v as? Int { return i }
        if let n = v as? NSNumber { return n.intValue }
        return nil
    }
}

@MainActor
final class StreamHost: NSObject, WKScriptMessageHandler, ObservableObject {
    static let shared = StreamHost()
    nonisolated let objectWillChange = ObservableObjectPublisher()

    /// One launchable app from the service 17 app list (docs/protocol/app-streaming.md#service-17).
    struct StreamApp {
        let pkg: String
        let name: String
        let userId: Int64
        let cmp: String
        let iconName: String
        let work: Bool
        var key: String { "\(userId)|\(pkg)" }
    }

    /// Streams-grid sections. The phone's own app-stream picker shows Apps / Games / TV, but the
    /// wire list carries no category (`pkg, name, userId, cmp, iconName` only), so sections are
    /// matched client-side: Games via common game studios and game words, TV via the
    /// video-streaming packages and a "tv" in the name, everything else under Apps.
    enum AppKind { case game, tv, other }

    static func classify(_ app: StreamApp) -> AppKind {
        let n = app.name.lowercased()
        let p = app.pkg.lowercased()
        // TV / video-streaming apps (Google TV = com.google.android.videos, Prime Video = …avod…).
        let tvPkgs = ["netflix", "in.startv.hotstar", "hotstar", "amazon.avod", "google.android.videos",
                      "android.videos", "stremio", "sonyliv", "zee5", "jiocinema", "mxplayer",
                      "mx.player", "voot", "tubi", "pluto", "disney", "hbo", "peacock", "airtel.xstream",
                      "youtube.kids", "rabbittv"]
        if tvPkgs.contains(where: p.contains) || n.contains("tv") { return .tv }
        // Games: common studios plus the words that game titles and packages carry (any match),
        // and only there — words a productivity app could share ("play", "go", "war") stay out.
        let gameWords = ["game", "puzzle", "quiz", "brain", "sudoku", "chess", "ludo", "arcade",
                         "wordle", "solitaire", "2048", "minesweeper", "crossword", "trivia",
                         "stickman", "carrom", "checkers"]
        let gamePkgs = ["easybrain", "supercell", "moonton", "playrix", "king.com", "miniclip",
                        "roblox", "epicgames", "garena", "plarium", "voodoo.io", "nistgame",
                        "zynga", "urn.globetrotter.games"]
        if gamePkgs.contains(where: p.contains) || gameWords.contains(where: n.contains)
            || gameWords.contains(where: p.contains) { return .game }
        return .other
    }

    private var started = false
    /// The phone's apps, shown on the Phone page's Streams section.
    private(set) var apps: [StreamApp] = []
    /// Last time the PC asked the phone for the app list; the surfaces auto-request at most
    /// every 5 minutes so opening the panel is instant from the cache, not a refresh ritual.
    private(set) var lastAppsRequest: Date?
    private var sessions: [Int64: StreamSession] = [:]
    /// Notification actions the phone is about to run through app streaming (svc 15 `cmd 2`
    /// invites): pkg → deadline. The invite is answered headlessly so no window opens.
    private var pendingActions: [String: Date] = [:]
    private var lastHb: Date?
    /// The phone's desktop resolution, sent in its Screen-share/Mobile-desktop cmd 0 (view 2).
    private var viewResolution: (Int, Int)?
    /// The phone keeps a single pending start per PC: one cmd 1 at a time, 20 s timeout.
    private var inflight: (pkg: String, cmp: Any?, userId: Any, shortcutId: Any?, at: Date, headless: Bool)?
    private var instanceId: Int64 = 0
    private var senderRef: StreamSender?

    /// The newest phone offer, exposed to the WebRTC SDP harness (`/offer.sdp` on the page
    /// server). Temporary debugging aid; removed once the media path is verified.
    // nonisolated(unsafe): written on the main actor, read from the page-server thread; a torn
    // read of a String reference is worse-case benign (either nil or a whole SDP string).
    nonisolated(unsafe) static var lastOfferSDP: String?
    private var harnessView: WKWebView?

    /// App streams' display shape (Settings). "portrait" = the pre-tablet behavior: the phone
    /// builds each app display from its own screen size rotated to the app's declared
    /// orientation, so portrait-only apps stream as a tall phone (610x1356 OBSERVED). Any
    /// other value (default "landscape") asks via `supportCustomDisplay` for a wide 1600×900
    /// display at 160 dpi instead, so the app runs on tablet-shaped virtual display. Never
    /// applied to Screen share / Mobile desktop. Docs: app-streaming.md.
    static var appStreamOrientation: String {
        UserDefaults.standard.string(forKey: "appStreamOrientation") ?? "landscape"
    }

    /// The tablet-sized branch from the docs' `supportCustomDisplay` note (`requestStart`).
    static var appStreamLandscape: Bool { appStreamOrientation != "portrait" }

    func start() {
        guard !started else { return }
        started = true
        instanceId = StreamHost.loadInstanceId()
        // Show the cached app list immediately; the fresh list replaces it when the phone answers.
        apps = StreamHost.loadAppsCache()
        if !apps.isEmpty {
            NSLog("SmartConnect: stream: showing \(apps.count) cached apps before the fresh list arrives")
        }
        watchLoop()
        heartbeatLoop()
        if CommandLine.arguments.contains("--webrtc-sdp-harness") {
            loadWebRTCHarness()
        }
    }

    /// WebRTC SDP debugging tool (`--webrtc-sdp-harness`): opens a visible test page that
    /// runs every phone offer through SDP-plan variants (plain / transceiver / unfiltered /
    /// self-offer) and reports `m=video` lines, ICE states and candidate counts. It answers
    /// why a given offer produces rejected or healthy answers — built while fixing the
    /// black-stream window; see docs/protocol/app-streaming.md#debug-tools.
    private func loadWebRTCHarness() {
        NSLog("SmartConnect: stream: SDP harness launching, pageServer=\(StreamPage.server != nil)")
        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "bridge")
        config.mediaTypesRequiringUserActionForPlayback = []
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 640, height: 400),
                             configuration: config)
        // The page MUST live in a real on-screen window: with no window WebKit treats the
        // content as invisible and suspends the web process (timers stop mid-harness).
        let win = NSWindow(contentRect: NSRect(x: 40, y: 40, width: 640, height: 400),
                           styleMask: [.titled, .closable], backing: .buffered, defer: false)
        win.title = "SmartConnect WebRTC test"
        win.contentView = view
        win.makeKeyAndOrderFront(nil)
        harnessView = view
        if let url = StreamPage.server?.testURL {
            view.load(URLRequest(url: url))
        } else {
            // Same fallback as a stream window; the offer is injected from the host below
            // (no `fetch` on a non-HTTP page).
            view.loadHTMLString(StreamPage.testHtml(), baseURL: nil)
        }
    }

    /// Hands the newest phone offer to the harness page (JSON string literal is fully escaped).
    private func pushOfferToHarness(_ offer: String) {
        guard let view = harnessView else { return }
        guard let data = try? JSONSerialization.data(withJSONObject: [offer]),
              let text = String(data: data, encoding: .utf8) else { return }
        view.evaluateJavaScript("window.__setOffer && window.__setOffer(\(text)[0])")
    }

    // MARK: control-socket side

    nonisolated private func watchLoop() {
        DispatchQueue.global(qos: .utility).async {
            while true {
                if let fd = UnixSocket.connect(path: Paths.controlSocket, timeout: 0) {
                    UnixSocket.writeLine("{\"cmd\":\"watch\",\"services\":[1,15,16,17,-1]}", to: fd)
                    while let line = UnixSocket.readLine(from: fd) {
                        guard let d = line.data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                              let svc = obj["service"] as? Int, obj["data"] != nil else { continue }
                        let data = obj["data"]!
                        DispatchQueue.main.async { @MainActor in
                            StreamHost.shared.onFrame(service: svc, data: data)
                        }
                    }
                    close(fd)
                }
                // The daemon dropped us (restart or exit): tear everything down and reconnect.
                DispatchQueue.main.async { @MainActor in
                    StreamHost.shared.daemonWentAway()
                }
                Thread.sleep(forTimeInterval: 2)
            }
        }
    }

    /// One heartbeat covers every session: send cmd 9 every 30 s while sessions exist
    /// (the phone releases all sessions 35 s after the first answer's cmd 9, then re-arms
    /// a 65 s watchdog on every cmd 9; docs/protocol/mirroring.md#important-bookkeeping).
    private var heartbeatTimer: DispatchSourceTimer?
    private func heartbeatLoop() {
        guard heartbeatTimer == nil else { return }
        // A DispatchSourceTimer on the main queue, not an actor-inherited `Task.sleep` loop:
        // in practice the task-loop only fired the first beat per session and then went silent
        // (wire: one cmd 9 per session, then the phone's watchdog dropped the stream and the
        // video froze). The timer ticks every second; only the state below decides to send.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler { [weak self] in self?.heartbeatTick() }
        timer.resume()
        heartbeatTimer = timer
    }

    @MainActor private func heartbeatTick() {
        guard started else { return }
        if !sessions.isEmpty, lastHb == nil
                || Date().timeIntervalSince(lastHb!) >= 30 {
            send15(9, nil)
            lastHb = Date()
        }
        if !sessions.isEmpty && DaemonClient.shared.status?.connected != true {
            // The phone left (daemon disconnected it): drop the windows like on Linux.
            for s in Array(sessions.values) {
                sessions[s.sid] = nil
                s.close(why: "phone disconnected", tellPhone: false)
            }
            notify()
        }
    }

    /// The phone releases all sessions whenever a cmd 1 carries a different instanceId, so the
    /// id is persisted across app restarts (upstream: `smartconnect-mirror.instance`).
    static func loadInstanceId() -> Int64 {
        let dir = Paths.appSupport
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let path = dir.appendingPathComponent("smartconnect-mirror.instance")
        if let s = try? String(contentsOf: path, encoding: .utf8),
           let id = Int64(s.trimmingCharacters(in: .whitespacesAndNewlines)), id > 0 {
            return id
        }
        let id = max(1, Int64(Date().timeIntervalSince1970 * 1000))
        try? id.description.write(to: path, atomically: true, encoding: .utf8)
        return id
    }

    private func daemonWentAway() {
        for s in Array(sessions.values) {
            sessions[s.sid] = nil
            s.close(why: "daemon went away", tellPhone: false)
        }
        sessions.removeAll()
        inflight = nil
        lastHb = nil
    }

    // MARK: outbound (long-lived `send` connection with its reply drain)

    private func sender() -> StreamSender {
        if let senderRef { return senderRef }
        let s = StreamSender()
        senderRef = s
        return s
    }

    func send15(_ cmd: Int, _ data: Any?) {
        var msg: [String: Any] = ["ver": "1", "cmd": cmd]
        if let data { msg["data"] = data }
        sender().send(service: 15, payload: ["cmd": "send", "service": 15, "data": msg])
    }

    func input16(_ cmd: Int, _ data: [String: Any]) {
        sender().send(service: 16, payload: [
            "cmd": "send", "service": 16,
            "data": ["cmd": cmd, "data": data, "messageId": 0, "instanceId": 0],
        ])
    }

    // MARK: inbound frames

    private func onFrame(service: Int, data: Any) {
        guard let body = data as? [String: Any] else { return }
        switch service {
        case 1: onService1(body)
        case 15: onService15(body)
        case 17: onService17(body)
        case -1: onLocalEvent(body)
        default: break // 16: capability replies and pointer images are informational
        }
    }

    /// Daemon-local events (svc -1): the notification action the App (or its UI) just pressed.
    /// `{"event":"notification_action","kind":"action"|"open","pkg","key","actionId","service"}`
    /// arrives before the click goes to the phone, so the app-stream invite the phone answers
    /// with (svc 15 `cmd 2` for that pkg) can be recognized: actions are answered headlessly
    /// (no window), "open" keeps the visible stream.
    private func onLocalEvent(_ body: [String: Any]) {
        guard body["event"] as? String == "notification_action" else { return }
        let pkg = body["pkg"] as? String ?? ""
        let kind = body["kind"] as? String ?? ""
        guard !pkg.isEmpty, kind == "action" || kind == "open" else { return }
        if kind == "open" {
            pendingActions.removeValue(forKey: pkg)
            NSLog("SmartConnect: notifications: open click for \(pkg): the invite will open a window")
        } else {
            pendingActions[pkg] = Date().addingTimeInterval(6)
            NSLog("SmartConnect: notifications: action click for \(pkg): answering the invite headlessly")
        }
    }

    // MARK: service 1 — session control (docs/protocol/mirroring.md)

    private func onService1(_ body: [String: Any]) {
        let cmd = StreamValue.int(body["cmd"]) ?? -1
        if cmd == 0 {
            // The user started a view on the phone (Screen share → 1 or 3, Mobile desktop → 2);
            // the phone waits 20 s for our cmd 1, then invites the stream on svc 15.
            guard let view = StreamValue.int(body["view"]), [1, 2, 3].contains(view) else { return }
            if view == 2, let res = body["resolution"] as? [String: Any],
               let w = StreamValue.int(res["width"]), let h = StreamValue.int(res["height"]),
               w > 0, h > 0 {
                viewResolution = (w, h)
            }
            NSLog("SmartConnect: phone asks to start view \(view): accepting")
            sender().send(service: 1, payload: [
                "cmd": "send", "service": 1,
                "data": ["ver": "1.0.0", "cmd": 1, "view": view, "reply": 1, "drawerMode": false],
            ])
            return
        }
        // 5 = stop/cancel, 11 = error: the phone ended (or refused) the view. Close the view
        // windows locally; the phone already knows.
        if cmd == 5 || cmd == 11 {
            for s in Array(sessions.values) where StreamHost.isViewPkg(s.pkg) {
                closeSession(s.sid, why: "phone ended the view", tellPhone: false)
            }
        }
    }

    static func isViewPkg(_ pkg: String) -> Bool { pkg == "mirror" || pkg == "desktop" || pkg == "mobile" }

    private func notify() {
        objectWillChange.send()
    }

    // MARK: PC-initiated streams (the Streams section of the Phone page)

    private func onService17(_ body: [String: Any]) {
        let cmd = StreamValue.int(body["cmd"]) ?? -1
        guard cmd == 1 else { return }
        var out: [StreamApp] = []
        for (list, work) in [(body["apps"], true), (body["wpApps"], false)] {
            guard let apps = list as? [[String: Any]] else { continue }
            for a in apps {
                guard let pkg = a["pkg"] as? String, !pkg.isEmpty else { continue }
                out.append(StreamApp(pkg: pkg,
                                     name: a["name"] as? String ?? pkg,
                                     userId: Int64(StreamValue.int(a["userId"]) ?? 0),
                                     cmp: a["cmp"] as? String ?? "",
                                     iconName: a["iconName"] as? String ?? "",
                                     work: work))
            }
        }
        apps = out.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        StreamHost.saveAppsCache(apps)
        notify()
    }

    /// The phone sends its app list on every connection; `cmd 2` asks for it again.
    func requestApps() {
        guard DaemonClient.shared.status?.connected == true else { return }
        lastAppsRequest = Date.now
        NSLog("SmartConnect: stream: asking the phone for its app list again (svc 17 cmd 2)")
        sender().send(service: 17, payload: ["cmd": "send", "service": 17, "data": ["ver": "1", "cmd": 2]])
    }

    /// Auto-request for the Streams grid (Phone page / panel): visible on open, but no more
    /// often than every
    /// 5 minutes (the cached list is displayed immediately in between).
    func requestAppsIfStale() {
        guard DaemonClient.shared.status?.connected == true else { return }
        if apps.isEmpty || Date.now.timeIntervalSince(lastAppsRequest ?? .distantPast) > 300 {
            requestApps()
        }
    }

    /// The apps cache lives in the user cache dir, keyed the same way the rows render
    /// (`pkg`, `name`, `userId`, `cmp`, `iconName`, `work`); icons resolve from the daemon's
    /// icon cache so nothing binary goes in here.
    private static func saveAppsCache(_ apps: [StreamApp]) {
        let entries: [[String: Any]] = apps.map {
            ["pkg": $0.pkg, "name": $0.name, "userId": $0.userId, "cmp": $0.cmp, "iconName": $0.iconName, "work": $0.work]
        }
        guard let data = try? JSONSerialization.data(withJSONObject: entries) else { return }
        try? data.write(to: Paths.appsCache, options: .atomic)
    }

    private static func loadAppsCache() -> [StreamApp] {
        guard let data = try? Data(contentsOf: Paths.appsCache),
              let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return []
        }
        return raw.compactMap { entry in
            guard let pkg = entry["pkg"] as? String, !pkg.isEmpty else { return nil }
            return StreamApp(pkg: pkg,
                             name: entry["name"] as? String ?? pkg,
                             userId: Int64((entry["userId"] as? Int) ?? 0),
                             cmp: entry["cmp"] as? String ?? "",
                             iconName: entry["iconName"] as? String ?? "",
                             work: (entry["work"] as? Bool) ?? false)
        }
    }

    /// Starts a whole-phone view from the PC: both the svc 1 `cmd 1` (ping `reply: 0` — an idle
    /// phone would read `reply: 1` as "cancelled") and the svc 15 peer start data
    /// (`source: 0`; the phone then sends the cmd 3 offer like for any other start).
    func startView(_ view: Int) {
        guard view >= 1, view <= 3 else { return }
        let pkg = ["mirror", "desktop", "mobile"][view - 1]
        if let existing = sessions.values.first(where: { $0.pkg == pkg }) { existing.raise(); return }
        guard DaemonClient.shared.status?.connected == true else { return }
        NSLog("SmartConnect: stream: PC starts view \(view) (\(pkg))")
        sender().send(service: 1, payload: [
            "cmd": "send", "service": 1,
            "data": ["ver": "1.0.0", "cmd": 1, "view": view, "reply": 0, "drawerMode": false],
        ])
        requestStart(pkg: pkg, cmp: nil, userId: 0, shortcutId: nil, source: 0, name: nil)
    }

    /// Opens one of the phone's apps in its own window (svc 15 `cmd 1`, `source: 0`,
    /// `cmp` from the app list). A tap on an already-streamed app just raises the window.
    func startApp(_ app: StreamApp) {
        if let existing = sessions.values.first(where: {
            $0.pkg == app.pkg && ($0.userId as? NSNumber)?.int64Value == app.userId
        }) {
            existing.raise()
            return
        }
        guard DaemonClient.shared.status?.connected == true else { return }
        NSLog("SmartConnect: stream: PC starts app \(app.pkg) (userId \(app.userId))")
        requestStart(pkg: app.pkg, cmp: app.cmp, userId: app.userId, shortcutId: nil, source: 0, name: app.name)
    }

    /// Closed from the Streams grid; like a user-closed window this owes the phone a cmd 7.
    func closeStream(_ sid: Int64) {
        closeSession(sid, why: "closed from the Streams grid", tellPhone: true)
    }

    var streamList: [(sid: Int64, title: String)] {
        sessions.values.filter { !$0.headless }
            .sorted { $0.sid < $1.sid }.map { ($0.sid, $0.windowTitle) }
    }

    /// The daemon's icon cache; icon names are `<pkg>_<cmp>.png` (fex default on macOS:
    /// `~/Library/Caches/SmartConnect/app-icons`).
    static func iconImage(_ iconName: String) -> NSImage? {
        guard !iconName.isEmpty else { return nil }
        return NSImage(contentsOfFile: Paths.iconCache.appendingPathComponent(iconName).path)
    }

    // MARK: service 15 — stream setup (docs/protocol/app-streaming.md#commands)

    private func onService15(_ raw: [String: Any]) {
        // The phone's svc 15 envelope is `{ver, cmd, data: {…}}`: `cmd` rides at the outer level
        // and every payload field sits one level deeper (docs/protocol/mirroring.md "Payload";
        // upstream reads `cmd` off the frame and unwraps `data` the same way). `cmd 20` may carry
        // its candidate JSON string in `data` directly — when `data` is not a dict, the flat
        // fields are used and `cmd` above still rules.
        let cmd = StreamValue.int(raw["cmd"]) ?? -1
        let body = (raw["data"] as? [String: Any]) ?? raw
        let pkg = body["pkg"] as? String ?? ""
        let sid = StreamValue.int(body["sessionId"]).map(Int64.init)
        let mine = sid.flatMap { sessions[$0] }
        switch cmd {
        case 2:
            // Phone invite (app picker, notification "Open", or a view's stream request).
            if !pkg.isEmpty && StreamHost.isViewPkg(pkg) && sessions.values.contains(where: { $0.pkg == pkg }) {
                NSLog("SmartConnect: stream: ignoring a new \(pkg) setup: already open")
                return
            }
            requestStart(pkg: pkg,
                         cmp: body["cmp"],
                         userId: body["userId"] ?? 0,
                         shortcutId: body["shortcutId"],
                         source: StreamValue.int(body["source"]) ?? 1,
                         name: body["pkgName"] as? String)
        case 3:
            if let sid { handleOffer(sid: sid, body: body, pkg: pkg) }
        case 7:
            if let sid { closeSession(sid, why: "phone closed the session", tellPhone: false) }
        case 8:
            let state = StreamValue.int(body["state"]) ?? -1
            let target = mine ?? {
                guard sid == nil, let d = StreamValue.int(body["displayId"]), d >= 0 else { return nil }
                return byDisplay(Int64(d))
            }()
            if state == 1, let t = target {
                NSLog("SmartConnect: stream \(t.sid) connected: display \(body["displayId"] ?? "-") supportTouch \(body["supportTouch"] ?? "-")")
                t.learnDisplay(body)
            } else if state == 0, let t = target {
                closeSession(t.sid, why: "phone stopped it (reason \(body["reason"] ?? "-"))",
                             tellPhone: false)
            } else if state == 0 {
                finishInflight(pkg, ok: false, why: "reason \(body["reason"] ?? "-")")
            }
        case 12:
            finishInflight(pkg, ok: true, why: "merged")
            if let d = StreamValue.int(body["displayId"]), let s = byDisplay(Int64(d)) { s.raise() }
        case 14:
            if let d = StreamValue.int(body["displayId"]), let s = byDisplay(Int64(d)) { s.raise() }
        case 13:
            if let d = StreamValue.int(body["displayId"]), let s = byDisplay(Int64(d)) {
                if s.headless {
                    // AppTopData: the app gained focus on its virtual display, so the phone has
                    // fired the intent. Give the PendingIntent a beat, then release the stream
                    // (matches the Linux host: 2.5 s, 12 s cap after cmd 4, max 30 s).
                    scheduleHeadlessClose(s, after: 2.5)
                    return
                }
                let appName = body["appName"] as? String ?? ""
                if !appName.isEmpty && !StreamHost.isViewPkg(s.pkg) {
                    s.name = appName
                    s.window?.setTitle(s.windowTitle)
                }
            }
        case 16, 23:
            mine?.learnDisplay(body)
        case 20:
            if let mine { cmd20FromPhone(session: mine, body: body) }
        case 21:
            // The phone's phone-audio feature (docs/protocol/app-streaming.md "cmd 21": apps
            // playing audio). Windows streams media audio for this; call audio there rides
            // Bluetooth HFP. No forwarding handshake was ever captured on the wire, so the PC
            // cannot request it yet — log what the phone announces and keep watching.
            if let list = body["audioAppList"] as? [[String: Any]], !list.isEmpty {
                let pkgs = list.compactMap { $0["pkgName"] as? String ?? $0["pkg"] as? String }
                NSLog("SmartConnect: stream: phone-audio: apps playing audio: \(pkgs)")
            } else if body["audioAppList"] != nil {
                NSLog("SmartConnect: stream: phone-audio: empty audio-app list (nothing playing)")
            }
        case 9, 10, 26:
            break // heartbeat, heartbeat ack, resize result: informational
        default:
            break // 5/6 pause/resume and 17/26 resize are not part of this port yet
        }
    }

    func byDisplay(_ d: Int64) -> StreamSession? {
        sessions.values.first { $0.displayId == d }
    }

    /// Sends the svc 15 `cmd 1` peer start data for one invite (docs/protocol/mirroring.md, exact
    /// field set). Repeats of the same pkg while one is out are dropped: the phone re-sends
    /// unanswered invites, and one cmd 1 is enough.
    private func requestStart(pkg: String, cmp: Any?, userId: Any, shortcutId: Any?, source: Int, name: String?) {
        if let current = inflight, current.pkg == pkg, Date().timeIntervalSince(current.at) < 20 {
            NSLog("SmartConnect: stream: already starting \(pkg); ignoring the repeated invitation")
            return
        }
        if let current = inflight, !current.pkg.isEmpty, Date().timeIntervalSince(current.at) >= 20 {
            NSLog("SmartConnect: stream: start of \(current.pkg) timed out")
        }
        // A pending notification action means this invite belongs to a click the app (or its UI)
        // just made: answer it without a window, run the phone's intent headlessly.
        let headless = (pendingActions[pkg].map { $0 > Date() } ?? false) && !StreamHost.isViewPkg(pkg)
        // The bound the phone fits the stream into; "desktop" uses the phone's own desktop
        // resolution when the cmd 0 carried one, 1920x1080 otherwise (the phone's default).
        let (w, h) = pkg == "desktop" ? (viewResolution ?? (1920, 1080)) : (1920, 1080)
        let mm: (Int) -> Int = { Int((Double($0) * 344.0 / 1920.0).rounded()) }
        var data: [String: Any] = [
            "pkg": pkg, "userId": userId,
            "width": w, "height": h, "phyWidth": mm(w), "phyHeight": mm(h),
            "displayWidth": w, "displayHeight": h, "displayDensity": 160, "displayScale": 1.0,
            "align": 0, "instanceId": instanceId, "port": 0, "source": source,
            "supportedMediaFormat": 1, "supportWebRTC": 1,
            // JSON booleans, never 0/1: the phone's Gson would throw and the start dies silently.
            "supportCustomDisplay": false, "vrSupportUnfolded": false,
        ]
    /// Tablet-sized streams (Settings): a portrait app would otherwise get the phone's own
    /// portrait screen shape. `supportCustomDisplay` makes the phone use
    /// `displayWidth`/`displayHeight` as given, so the app runs on a wide 16:9 virtual
    /// display (~10 in wide at 160 dpi — tablet proportions) and the already-landscape
    /// bound fits without scaling steps. Portrait is the old behavior (`supportCustomDisplay`
    /// false), where the phone rotates its own screen size to the app's declared orientation.
    /// Screen share always keeps its mirror geometry.
        if !StreamHost.isViewPkg(pkg) && StreamHost.appStreamLandscape {
            data["displayWidth"] = 1600
            data["displayHeight"] = 900
            data["supportCustomDisplay"] = true
        }
        // `cmp` and `shortcutId` are echoed when the phone invited an app (docs: app streams
        // carry `cmp` when the PC's service 15 version is 10+; PC-initiated starts leave both out).
        if let cmp { data["cmp"] = cmp }
        if let shortcutId { data["shortcutId"] = shortcutId }
        send15(1, data)
        if headless {
            pendingActions.removeValue(forKey: pkg) // consumed by this invite
        }
        inflight = (pkg, cmp, userId, shortcutId, Date(), headless)
        _ = name // app titles come from svc 15 cmd 13 once the display is up
    }

    private func finishInflight(_ pkg: String, ok: Bool, why: String) {
        guard let current = inflight, current.pkg == pkg else { return }
        inflight = nil
        NSLog("SmartConnect: stream: start of \(pkg) \(ok ? "done" : "failed") (\(why))")
    }

    private func handleOffer(sid: Int64, body: [String: Any], pkg: String) {
        if let existing = sessions[sid] {
            // Second and later cmd 3 (rotation, resize): only display id / capture size refresh.
            existing.learnDisplay(body)
            existing.learnStreamSize(body)
            return
        }
        // `webRTCData` is a JSON string that itself wraps the offer: `{"sdp":"v=0…
        // (double-encoded); parse it and hand the inner SDP to the page (upstream parses the
        // string and reads the `sdp` field too).
        guard let wrapped = body["webRTCData"] as? String,
              let raw = wrapped.data(using: .utf8),
              let parsed = (try? JSONSerialization.jsonObject(with: raw)) as? [String: Any],
              let offer = parsed["sdp"] as? String else {
            NSLog("SmartConnect: stream: a \(pkg) offer arrived without a parsable webRTCData")
            return
        }
        // The WebRTC SDP harness (`/test.html`) experiments on the newest real offer.
        StreamHost.lastOfferSDP = offer
        pushOfferToHarness(offer)
        let s = StreamSession(sid: sid, pkg: pkg,
                              userId: body["userId"] ?? inflight?.userId ?? 0,
                              cmp: body["cmp"] ?? inflight?.cmp,
                              shortcutId: body["shortcutId"] ?? inflight?.shortcutId,
                              name: body["pkgName"] as? String,
                              isView: StreamHost.isViewPkg(pkg),
                              headless: inflight?.headless == true)
        sessions[sid] = s
        notify()
        finishInflight(pkg, ok: true, why: "offer")
        s.learnDisplay(body)
        s.learnStreamSize(body)
        if let (w, h) = s.stream {
            NSLog("SmartConnect: stream \(s.sid) (\(pkg)): stream size \(w)x\(h)")
        }
        // The ICE filter prefers the daemon's pcAddress, so resolve it before the window opens.
        StreamHost.pcAddress { [weak self] addr in
            guard let self, self.sessions[sid] === s else { return }
            self.openSession(s, offer: offer, filter: StreamIceFilter.current(pcAddress: addr))
        }
    }

    nonisolated static func pcAddress(then: @escaping @MainActor (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var addr: String?
            if let fd = UnixSocket.connect(path: Paths.controlSocket, timeout: 2) {
                UnixSocket.writeLine("status", to: fd)
                if let line = UnixSocket.readLine(from: fd),
                   let d = line.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                   let a = obj["pcAddress"] as? String, !a.isEmpty {
                    addr = a
                }
                close(fd)
            }
            DispatchQueue.main.async { @MainActor in then(addr) }
        }
    }

    // MARK: window + webview

    private func openSession(_ s: StreamSession, offer: String, filter: StreamIceFilter) {
        guard s.window == nil else { return }
        iceFilter = filter
        if s.headless {
            // Notification background action: an off-screen page answers the offer; nothing
            // shows and the session is released once the phone reports the app up (cmd 13).
            let view = StreamWindow(session: s, headless: true)
            s.attach(window: view, offer: offer)
            NSLog("SmartConnect: stream \(s.sid) (\(s.pkg)): headless session, ICE filter \(filter.label)")
            return
        }
        let (frameW, frameH) = s.stream ?? (1920, 1080)
        let aspect = Double(frameH) / Double(max(1, frameW))
        let screen = NSScreen.screens.count > 1 ? NSScreen.screens[1] : (NSScreen.main ?? NSScreen.screens.first)
        let avail = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        var width = min(1280.0, avail.width - 40)
        var height = width * aspect
        let maxHeight = avail.height - 90 // title bar and a margin; portrait app streams are tall
        if height > maxHeight {
            height = maxHeight
            width = height / max(aspect, 0.05)
        }
        let frame = NSRect(x: avail.midX - width / 2, y: avail.midY - height / 2,
                           width: width, height: height)
        let window = StreamWindow(session: s, frame: frame)
        s.attach(window: window, offer: offer)
        window.makeKeyAndOrderFront()
        // Mobile desktop opens straight into fullscreen: the mirror is a whole other desktop, and
        // the floating button in the page is the way back to a window.
        if s.pkg == "desktop" { window.setFullscreen(true) }
        NSLog("SmartConnect: stream \(s.sid) (\(s.pkg)): new session, ICE filter \(filter.label)")
    }

    func pushDisplay(_ s: StreamSession) {
        if let d = s.displayId { windowJs(s, ["kind": "display", "displayId": Int(d)]) }
    }

    private func windowJs(_ s: StreamSession, _ payload: [String: Any]) {
        guard let view = s.window?.webView,
              let data = try? JSONSerialization.data(withJSONObject: payload),
              let text = String(data: data, encoding: .utf8) else { return }
        view.evaluateJavaScript("window.fromHost && window.fromHost(\(text))")
    }

    /// The phone's candidates are relayed untouched: `data` holds a JSON string
    /// `{"type":"candidate","label":<m-line int>,"id":"<mid>","candidate":"candidate:…"}`.
    private func cmd20FromPhone(session: StreamSession, body: [String: Any]) {
        guard let dataStr = body["data"] as? String,
              let d = dataStr.data(using: .utf8),
              let inner = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let candidate = inner["candidate"] as? String else { return }
        let label = StreamValue.int(inner["label"]) ?? 0
        windowJs(session, ["kind": "candidate", "label": label, "candidate": candidate])
    }

    // MARK: page → host

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any], let kind = body["kind"] as? String else { return }
        // The SDP harness page posts with a `test` marker (it has no session object).
        if body["test"] as? Bool == true {
            NSLog("SmartConnect: stream: SDP harness: \(body["msg"] ?? "-")")
            return
        }
        guard let session = currentSession(message) else { return }
        switch kind {
        case "ready":
            // The page has its machinery: hand over the offer now.
            if let offer = session.pendingOffer {
                session.pendingOffer = nil
                windowJs(session, ["kind": "offer", "sdp": offer])
            }
            pushDisplay(session)
            // Tells the page its floating Fullscreen button is live: a real stream window backs it,
            // unlike the webcam preview which loads this same page.
            windowJs(session, ["kind": "fullscreen", "on": false, "supported": true])
        case "answer":
            if let sdp = body["sdp"] as? String { sendAnswer(session, sdp: sdp) }
        case "dbg":
            NSLog("SmartConnect: stream \(session.sid): page debug: \(body["msg"] ?? "-")")
        case "candidate":
            if let candidate = body["candidate"] as? String {
                let label = StreamValue.int(body["sdpMLineIndex"]) ?? 0
                relayLocalCandidate(session, mLine: label, candidate: candidate)
            }
        case "input":
            if let payload = body["data"] as? [String: Any] { forwardInput(payload, session: session) }
        case "videosize":
            // The page reports the real decoded frame size; fit the window's aspect to it.
            if let w = StreamValue.int(body["w"]), let h = StreamValue.int(body["h"]) {
                session.window?.applyVideoSize(w: w, h: h)
            }
        case "mods":
            if let held = body["held"] as? [[String: Any]] { session.noteMods(held) }
        case "fullscreen":
            // The floating button in the page asked to enter/leave desktop fullscreen.
            NSLog("SmartConnect: stream \(session.sid): page asked fullscreen \(body["on"] ?? "-")")
            session.window?.setFullscreen(body["on"] as? Bool ?? false)
        case "gone":
            // ICE failed or the page could not answer the offer: end the session with the phone.
            NSLog("SmartConnect: stream \(session.sid): page reported failure: \(body["err"] ?? "-")")
            closeSession(session.sid, why: "page reported the link is dead", tellPhone: true)
        default:
            break
        }
    }

    private var iceFilter = StreamIceFilter.current(pcAddress: nil)

    /// Relays a page local candidate to the phone after rewriting any mDNS `.local` host.
    /// On this WebKit build the page gathers exactly one SDP blob with `.local` host
    /// candidates (verified by the SDP harness); the phone cannot resolve mDNS names, so
    /// the host resolves them here (macOS routes `.local` through Bonjour/mDNSResponder)
    /// and rewrites the candidate to the real LAN address. Resolution runs off the main
    /// thread because a first-time Bonjour lookup can take several seconds.
    nonisolated private func relayLocalCandidate(_ session: StreamSession, mLine: Int, candidate: String) {
        DispatchQueue.global(qos: .userInitiated).async {
            let resolved = StreamHost.resolveMDNSCandidate(candidate)
            DispatchQueue.main.async { @MainActor in
                guard !session.closing else { return }
                guard let final = resolved else {
                    NSLog("SmartConnect: stream \(session.sid): local candidate unresolvable \(candidate.prefix(70))")
                    return
                }
                let allowed = self.iceFilter.allows(final)
                NSLog("SmartConnect: stream \(session.sid): local candidate \(allowed ? "relayed" : "filtered") \(final.prefix(80))")
                guard allowed else { return }
                if session.answered {
                    self.sendCandidate(session, mLine: mLine, candidate: final)
                } else {
                    session.noteLocalCandidate(mLine: mLine, candidate: final)
                }
            }
        }
    }

    /// Rewrites the address field of an mDNS `.local` candidate to its real IP. Returns the
    /// input unchanged without a `.local` host, and nil when the name cannot be resolved.
    nonisolated static func resolveMDNSCandidate(_ candidate: String) -> String? {
        var parts = candidate.split(separator: " ", omittingEmptySubsequences: false).map(String.init)
        guard parts.count >= 6, parts[4].hasSuffix(".local") else { return candidate }
        let name = parts[4]
        guard let ip = resolveIPv4(name) else { return nil }
        NSLog("SmartConnect: stream: mdns \(name.prefix(20)) resolved to \(ip)")
        parts[4] = ip
        return parts.joined(separator: " ")
    }

    /// Blocking IPv4 `getaddrinfo` for one name (Bonjour answers `.local` system-wide).
    nonisolated private static func resolveIPv4(_ name: String) -> String? {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_DGRAM
        var result: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(name, nil, &hints, &result) == 0, let first = result else { return nil }
        defer { freeaddrinfo(result) }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(first.pointee.ai_addr, socklen_t(first.pointee.ai_addrlen),
                          &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        return String(cString: host)
    }

    private func currentSession(_ message: WKScriptMessage) -> StreamSession? {
        sessions.values.first { $0.window?.webView === message.webView }
    }

    private func forwardInput(_ payload: [String: Any], session: StreamSession) {
        guard let d = session.displayId, d >= 0, !session.closing else { return }
        let displayId = Int(d)
        switch payload["op"] as? String ?? "" {
        case "move":
            if let x = StreamValue.int(payload["x"]), let y = StreamValue.int(payload["y"]) {
                input16(4, ["displayId": displayId, "x": x, "y": y])
            }
        case "button":
            let key = StreamValue.int(payload["key"]) ?? 1
            let down = payload["down"] as? Bool ?? false
            input16(5, ["displayId": displayId, "key": key,
                        "x": StreamValue.int(payload["x"]) ?? 0, "y": StreamValue.int(payload["y"]) ?? 0,
                        "down": down])
        case "wheel":
            // key 4 is the wheel; `down: true` scrolls the content up top-down the phone shows.
            let down = payload["down"] as? Bool ?? true
            let x = StreamValue.int(payload["x"]) ?? 0
            let y = StreamValue.int(payload["y"]) ?? 0
            input16(5, ["displayId": displayId, "key": 4, "x": x, "y": y, "down": down])
        case "key":
            if let flags = StreamValue.int(payload["flags"]),
               let key = StreamValue.int(payload["key"]),
               let down = payload["down"] as? Bool {
                input16(3, ["displayId": displayId, "flags": flags, "key": key,
                            "down": down, "metaState": 0])
            }
        case "text":
            if let text = payload["text"] as? String, !text.isEmpty {
                input16(7, ["displayId": displayId, "text": text])
            }
        case "android":
            if let key = StreamValue.int(payload["keycode"]) {
                for down in [true, false] {
                    input16(3, ["displayId": displayId, "flags": 0x1000, "key": key,
                                "down": down, "metaState": 0])
                }
            }
        default:
            break
        }
    }

    // MARK: answer + candidates

    private func sendAnswer(_ s: StreamSession, sdp: String) {
        guard !s.answered else { return }
        var mid = ""
        for line in sdp.split(separator: "\n") where line.hasPrefix("a=mid:") {
            mid = String(line.dropFirst(6)).trimmingCharacters(in: .whitespaces)
            break
        }
        s.noteAnswer(mid: mid)
        // `webRTCData` is a JSON *string* (double-encoded), not a nested object.
        let answerPayload: [String: Any] = ["type": "answer", "sdp": sdp]
        let answerData = try? JSONSerialization.data(withJSONObject: answerPayload)
        let data: [String: Any] = [
            "sessionId": Int(s.sid), "error": 0, "isWebRTC": 1, "resize": 0, "userId": s.userId,
            "webRTCData": String(decoding: answerData ?? Data("{}".utf8), as: UTF8.self),
        ]
        send15(4, data)
        // One heartbeat right away; the 30 s cadence keeps every later session alive.
        send15(9, nil)
        lastHb = Date()
        // Desktop resolution: the phone streams at its own desktop-resolution setting when it
        // fits the bound we advertised (1920x1080), which can be well below that — upscaled to a
        // fullscreen window it looks like 540p. Service 1 cmd 33 (version 6+) lets the PC ask
        // for a specific desktop-mode resolution instead; only escalate, never shrink.
        if s.pkg == "desktop", let (w, h) = s.stream, w < 1920 || h < 1080 {
            NSLog("SmartConnect: stream \(s.sid) (desktop): stream is \(w)x\(h); asking the phone for 1920x1080 (svc 1 cmd 33)")
            sender().send(service: 1, payload: [
                "cmd": "send", "service": 1,
                "data": ["ver": "1", "cmd": 33, "resolution": ["width": 1920, "height": 1080]],
            ])
        }
        if s.headless {
            // Safety net: if cmd 13 never arrives (the intent did not run), don't keep the
            // headless session forever (the Linux host caps at 12 s after cmd 4).
            scheduleHeadlessClose(s, after: 12)
        }
        for (mLine, candidate) in s.pendingLocalFlush() {
            sendCandidate(s, mLine: mLine, candidate: candidate)
        }
    }

    /// Closes a headless session after a delay unless it already closed (or the user's clickable
    /// stream for the same app run arrived meanwhile — headless sessions are keyed by their own
    /// sid, so a normal window for the app is unaffected).
    private func scheduleHeadlessClose(_ s: StreamSession, after seconds: Double) {
        guard !s.closing, !s.headlessClosed else { return }
        s.headlessClosed = true
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { @MainActor [weak self] in
            guard let self, self.sessions[s.sid] === s else { return }
            self.closeSession(s.sid, why: "headless action stream done", tellPhone: true)
        }
    }

    private func sendCandidate(_ s: StreamSession, mLine: Int, candidate: String) {
        let inner: [String: Any] = ["type": "candidate", "label": mLine, "id": s.mid,
                                    "candidate": candidate]
        let innerData = try? JSONSerialization.data(withJSONObject: inner)
        let data: [String: Any] = [
            "sessionId": Int(s.sid), "type": "candidate", "userId": s.userId, "pkg": s.pkg,
            "data": String(decoding: innerData ?? Data("{}".utf8), as: UTF8.self),
        ]
        send15(20, data)
    }

    // MARK: closing

    private func closeSession(_ sid: Int64, why: String, tellPhone: Bool) {
        guard let s = sessions[sid] else { return }
        sessions[sid] = nil
        notify()
        s.close(why: why, tellPhone: tellPhone)
    }

    /// The user closed the window: the phone must hear a cmd 7.
    func userClosedStream(_ session: StreamSession) {
        closeSession(session.sid, why: "window closed by user", tellPhone: true)
    }
}

extension StreamSession {
    /// Consumes the held-back local candidates once the answer was sent.
    func pendingLocalFlush() -> [(mLine: Int, candidate: String)] {
        let out = pendingLocal
        pendingLocal = []
        return out
    }
}

/// A long-lived `send` connection with its reply drain, like upstream's `Daemon`. The daemon
/// replies `{"ok":bool,…}` to each send on the same connection.
final class StreamSender {
    private var fd: Int32?
    private let queue = DispatchQueue(label: "stream-send", qos: .userInitiated)

    private func channel() -> Int32? {
        if let fd, fd > 0 { return fd }
        guard let opened = UnixSocket.connect(path: Paths.controlSocket, timeout: 2) else { return nil }
        fd = opened
        let drain = dup(opened)
        DispatchQueue.global(qos: .utility).async {
            while let line = UnixSocket.readLine(from: drain, tolerateTimeout: true) {
                if line.contains("\"ok\":false") {
                    NSLog("SmartConnect: stream send: daemon: \(line)")
                }
            }
        }
        return opened
    }

    func send(service: Int, payload: [String: Any]) {
        queue.async { [weak self] in
            guard let self, let fd = self.channel() else { return }
            guard let data = try? JSONSerialization.data(withJSONObject: payload),
                  var line = String(data: data, encoding: .utf8) else { return }
            line.append("\n")
            if !UnixSocket.writeLine(line, to: fd) {
                // The daemon stopped draining this socket (a wedged phone read stalls it).
                // Drop the fd so the next send reconnects instead of failing forever.
                NSLog("SmartConnect: stream send: write to the daemon stalled (errno \(errno)); reconnecting")
                if let old = self.fd { close(old) }
                self.fd = nil
            }
        }
    }
}

/// The window wrapper: owns the NSWindow + webview, receives the page's messages and the
/// window-close notification. One StreamWindow per session; the host matches by webview pointer.
@MainActor
final class StreamWindow: NSObject, NSWindowDelegate, WKScriptMessageHandler {
    let session: StreamSession
    private(set) var window: NSWindow?
    private(set) var webView: WKWebView?
    /// True between `windowWillEnterFullScreen` and `windowDidExitFullScreen`; the transition is
    /// asynchronous, so this is the only honest answer to "are we fullscreen right now".
    private var inFullScreen = false
    /// App-wide options from before fullscreen, restored on the way out.
    private var restorePresentation: NSApplication.PresentationOptions?
    var isFullscreen: Bool { inFullScreen }
    var title: String {
        didSet { window?.title = title }
    }

    /// Fits the window to the video's real aspect (docs/protocol/app-streaming.md): app streams
    /// deliver the app's own portrait surface (610x1356 OBSERVED) no matter what 1920x1080 bound
    /// `cmd 1` advertised, so the default window shape and the video disagree. Also re-fits when
    /// the phone rotates or resizes an app mid-session. 2 % slack avoids churn on rounding.
    func applyVideoSize(w: Int, h: Int) {
        guard let window, w > 0, h > 0 else { return }
        // A rotated phone must not yank the window out of fullscreen: the user asked for one full
        // screen, and `cover` already crops whatever no longer matches.
        guard !isFullscreen else { return }
        let aspect = Double(h) / Double(w)
        let content = window.contentView?.bounds.size ?? window.frame.size
        let currentAspect = content.height / Double(max(content.width, 1))
        guard abs(currentAspect - aspect) > 0.02 else { return }
        let screen = window.screen ?? NSScreen.main
        let avail = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        var width = max(content.width, 480)
        var height = width * aspect
        let maxHeight = avail.height - 90 // title bar and a margin so the window stays on screen
        if height > maxHeight {
            height = maxHeight
            width = height / aspect
        }
        let top = window.frame.maxY
        let originY = max(avail.minY, top - height)
        let originX = max(avail.minX,
                          min(avail.maxX - width, window.frame.midX - width / 2))
        window.setFrame(NSRect(x: originX, y: originY, width: width, height: height), display: true)
        NSLog("SmartConnect: stream \(session.sid) (\(session.pkg)): window refit to video \(w)x\(h)")
    }

    /// A real stream window (frame is the on-screen content frame), or — with `headless` —
    /// a detached WKWebView with no window at all: WebRTC still runs and answers the offer,
    /// which is all the phone needs to fire the notification intent on its virtual display.
    init(session: StreamSession, frame: NSRect = NSRect(x: 0, y: 0, width: 640, height: 360),
         headless: Bool = false) {
        self.session = session
        self.title = session.windowTitle
        super.init()
        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "bridge")
        // The stream is video-only; autoplay must work without a user gesture to answer at all.
        config.mediaTypesRequiringUserActionForPlayback = []
        // NOTE: WebKit hides local ICE candidates behind mDNS `.local` names on some macOS
        // builds. The KVC toggle for it (`WebRTCMDNSICECandidatesEnabled`) does not exist in
        // this WebKit and crashes on setValue — candidate flow is logged in the host instead.
        let view = WKWebView(frame: NSRect(x: 0, y: 0, width: frame.width, height: frame.height),
                             configuration: config)
        view.allowsMagnification = false
        view.autoresizingMask = [.width, .height]
        self.webView = view
        if !headless {
            let window = NSWindow(contentRect: frame,
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable],
                                  backing: .buffered, defer: false)
            // This app is `.accessory` (LSUIElement) unless "Show SmartConnect in the Dock" is on,
            // and for such an app AppKit leaves `collectionBehavior` at 0 and then *silently
            // ignores* `toggleFullScreen(_:)` — the click did nothing at all. Opting the window
            // into `.fullScreenPrimary` is what makes the call land, and with it the kiosk
            // presentation options below.
            window.collectionBehavior.insert(.fullScreenPrimary)
            window.title = title
            window.isReleasedWhenClosed = false
            window.delegate = self
            window.contentView = view
            self.window = window
        }
        // WebRTC needs a secure context: load the page over loopback HTTP (WebKit treats
        // 127.0.0.1 as trustworthy); `loadHTMLString` pages cannot do RTCPeerConnection.
        if let url = StreamPage.server?.url {
            view.load(URLRequest(url: url))
        } else {
            view.loadHTMLString(StreamPage.html(), baseURL: nil)
        }
    }

    func makeKeyAndOrderFront() {
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func setTitle(_ t: String) {
        title = t
    }

    /// Desktop mode's "one full screen" switch, driven by the page's floating button.
    ///
    /// This is AppKit's own fullscreen, not a borderless window pinned over the screen. The
    /// borderless version looked right but did nothing about the Dock and menu bar:
    /// `.hideDock`/`.hideMenuBar` are only honoured while the app is actually in fullscreen mode,
    /// so both stayed on screen and the menu bar came back on every hover. The transition is
    /// asynchronous — the real state changes are in the delegate callbacks below.
    func setFullscreen(_ on: Bool) {
        guard let window else { return }
        guard inFullScreen != on else {
            pushFullscreenState(on) // keep the page's button in step with the real state
            return
        }
        window.toggleFullScreen(nil)
    }

    /// Keeps the page's button glyph in step with the window (it toggles optimistically, so a
    /// refusal on this side — e.g. a headless session — would otherwise leave it inverted).
    private func pushFullscreenState(_ on: Bool) {
        guard let view = webView,
              let data = try? JSONSerialization.data(withJSONObject: ["kind": "fullscreen", "on": on]),
              let text = String(data: data, encoding: .utf8) else { return }
        view.evaluateJavaScript("window.fromHost && window.fromHost(\(text))")
    }

    /// Window-level teardown only (no phone traffic — the close decision lives in the session).
    func closeWindowOnly() {
        // Closing from fullscreen must put the menu bar and Dock back: they are app-wide options
        // and would otherwise stay hidden with no window left to toggle them from.
        if inFullScreen { NSApp.presentationOptions = restorePresentation ?? [] }
        window?.close()
        window = nil
        webView = nil
    }

    // NSWindowDelegate — the user clicked the close button.

    func windowWillClose(_ notification: Notification) {
        let s = session
        Task { @MainActor in
            StreamHost.shared.userClosedStream(s)
        }
    }

    // NSWindowDelegate — fullscreen transitions (they run without a Space of their own here:
    // `toggleFullScreen` gives the window one, but the options below are what actually hide
    // the Dock and the menu bar).

    /// AppKit asks this while entering fullscreen and honours the answer. `.fullScreen` is what
    /// makes the other two stick — without it the app is not "in fullscreen mode" and the Dock
    /// and menu bar ignore the request entirely.
    func window(_ window: NSWindow,
                willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions)
        -> NSApplication.PresentationOptions {
        Self.kioskPresentationOptions
    }

    func windowWillEnterFullScreen(_ notification: Notification) {
        inFullScreen = true
        restorePresentation = NSApp.presentationOptions
        NSApp.presentationOptions = Self.kioskPresentationOptions
        NSLog("SmartConnect: stream \(session.sid) (\(session.pkg)): fullscreen on")
        pushFullscreenState(true)
    }

    func windowDidExitFullScreen(_ notification: Notification) {
        inFullScreen = false
        NSApp.presentationOptions = restorePresentation ?? []
        restorePresentation = nil
        NSLog("SmartConnect: stream \(session.sid) (\(session.pkg)): fullscreen off")
        pushFullscreenState(false)
    }

    /// `.hideMenuBar`/`.hideDock` rather than the `.autoHide*` flavours: the menu bar must not
    /// slide back when the pointer reaches the top edge. The two pairs are mutually exclusive
    /// (AppKit raises on a set that mixes them), so only the hide variants appear here.
    private static let kioskPresentationOptions: NSApplication.PresentationOptions =
        [.fullScreen, .hideDock, .hideMenuBar]

    // WKScriptMessageHandler — the page posts here; forward to the host.

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        let host = StreamHost.shared
        let msg = message
        Task { @MainActor in
            host.userContentController(userContentController, didReceive: msg)
        }
    }
}

// MARK: - The answering page (embedded; RTCPeerConnection + input capture)

enum StreamPage {
    /// Serves [`StreamPage.html`](StreamPage.html()) on `http://127.0.0.1:<port>/`. WebKit only
    /// enables WebRTC in a **secure context**, which `loadHTMLString(baseURL: nil)` is not — the
    /// page must load over HTTP, and WebKit treats loopback as potentially trustworthy. One
    /// server for all stream windows; the OS picks a free port at startup. `nil` when the
    /// loopback bind failed (the window then falls back to `loadHTMLString`, no WebRTC).
    static let server: PageServer? = {
        if let s = PageServer() { return s }
        NSLog("SmartConnect: stream page server init FAILED (loopback page load will be non-secure)")
        return nil
    }()

    static func html() -> String {
        ##"""
        <!doctype html>
        <html><head><meta charset="utf-8">
        <style>
          html,body { margin:0; height:100%; background:#000; overflow:hidden;
                      user-select:none; -webkit-user-select:none; }
          /* `cover` fills the window edge to edge, cropping the overflow: the desktop mirror used
             to render letterboxed (black bars left/right) because `contain` fitted the whole
             picture inside a window of a different aspect. The window is aspect-fitted in normal
             mode, so cover and contain are identical there — only a fullscreen window crops. */
          video { width:100%; height:100%; object-fit:cover; display:block; }
          #status { position:absolute; inset:0; display:flex; align-items:center; justify-content:center;
                    color:#888; font:13px -apple-system, sans-serif; letter-spacing:.06em; }
          /* Fullscreen toggle: floats over the video, fades out while the pointer rests and
             reappears on any movement (the only way out once the menu bar and Dock are hidden).
             Hidden until the host confirms it drives a real window — the webcam preview loads
             this same page and has no fullscreen to offer. */
          #fs { display:none; position:absolute; right:14px; top:12px; width:32px; height:32px; padding:0;
                border:0; border-radius:8px; background:rgba(28,28,30,.62); color:#fff;
                font:15px -apple-system, sans-serif; line-height:1; cursor:pointer;
                align-items:center; justify-content:center;
                opacity:0; transition:opacity .2s ease;
                -webkit-backdrop-filter:blur(8px); backdrop-filter:blur(8px); }
          #fs.on { display:flex; }
          #fs.on.show { opacity:1; }
        </style></head>
        <body>
          <video id="v" autoplay muted playsinline></video>
          <div id="status">Connecting to phone…</div>
          <button id="fs" title="Fullscreen">⤢</button>
          <script>
            'use strict';
            const video = document.getElementById('v');
            const status = document.getElementById('status');
            const post = (obj) => window.webkit.messageHandlers.bridge.postMessage(obj);
            let pc = null, displayId = null;
            let pendingRemote = [];
            const heldMods = [];

            async function startAnswer(rawSdp) {
              try {
                // Keep the offer as the phone built it. The h264-only filter made WebKit
                // reject the whole m-section (`m=video 0` — its codec-list rewrite seems to
                // invalidate the section) and the phone prefers H264 on its own anyway.
                const sdp = rawSdp;
                if (!sdp) { post({kind: 'gone', err: 'no offer'}); return; }
                pc = new RTCPeerConnection();
                pc.ontrack = (ev) => {
                  video.srcObject = ev.streams[0] || new MediaStream([ev.track]);
                  video.play().catch(() => {});
                  status.style.display = 'none';
                };
                pc.onicecandidate = (ev) => {
                  if (ev.candidate) post({kind: 'candidate',
                                          sdpMLineIndex: ev.candidate.sdpMLineIndex || 0,
                                          candidate: ev.candidate.candidate});
                };
                pc.oniceconnectionstatechange = () => {
                  if (pc && (pc.iceConnectionState === 'failed')) { post({kind: 'gone'}); }
                };
                for (const msg of pendingRemote.splice(0)) {
                  if (msg.kind === 'candidate') addRemoteCandidate(msg);
                }
                await pc.setRemoteDescription({type: 'offer', sdp: sdp});
                const ans = await pc.createAnswer();
                await pc.setLocalDescription(ans);
                post({kind: 'answer', sdp: pc.localDescription.sdp});
              } catch (err) {
                post({kind: 'gone', err: String((err && err.message) || err)});
              }
            }

            function addRemoteCandidate(msg) {
              if (!pc) { pendingRemote.push(msg); return; }
              pc.addIceCandidate({candidate: msg.candidate, sdpMLineIndex: msg.label}).catch(() => {});
            }

            window.fromHost = (msg) => {
              if (msg.kind === 'offer') startAnswer(msg.sdp);
              else if (msg.kind === 'candidate') addRemoteCandidate(msg);
              else if (msg.kind === 'display') displayId = msg.displayId;
              else if (msg.kind === 'fullscreen') {
                if (msg.supported) enableFsUI();
                setFsUI(!!msg.on);
              }
            };

            // --- fullscreen: the page owns the button, the host owns the window. Declared before
            // the `ready` post so the host's answer can never arrive while the state is still in
            // its temporal dead zone.
            const fsBtn = document.getElementById('fs');
            let fsOn = false, fsTimer = null;
            function setFsUI(on) {
              fsOn = on;
              fsBtn.textContent = on ? '⤡' : '⤢';
              fsBtn.title = on ? 'Exit fullscreen' : 'Fullscreen';
              showFs();
            }
            function showFs() {
              if (!fsBtn.classList.contains('on')) return;
              fsBtn.classList.add('show');
              clearTimeout(fsTimer);
              fsTimer = setTimeout(() => fsBtn.classList.remove('show'), 2500);
            }
            fsBtn.addEventListener('click', (e) => {
              e.preventDefault();
              e.stopPropagation();
              setFsUI(!fsOn);
              post({kind: 'fullscreen', on: fsOn});
            });
            // Any pointer movement over the video brings the button back for a few seconds.
            window.addEventListener('pointermove', showFs);
            // The button stays invisible until the host says it drives a real window.
            function enableFsUI() { fsBtn.classList.add('on'); }

            post({kind: 'ready'});

            // Report the real decoded frame size so the host can fit the window's aspect to it:
            // app streams deliver the app's own portrait surface (610x1356 observed) whatever
            // the cmd 1 bound advertised, and `resize` fires again when the phone rotates/resizes.
            function reportVideoSize() {
              if (video.videoWidth && video.videoHeight)
                post({kind: 'videosize', w: video.videoWidth, h: video.videoHeight});
            }
            video.addEventListener('loadedmetadata', reportVideoSize);
            video.addEventListener('resize', reportVideoSize);

            // --- input: frame-pixel coordinates and PC/AT scancodes (port of mirror/src/keys.rs).
            function framed(e) {
              if (!video.videoWidth) return null;
              const r = video.getBoundingClientRect();
              // Mirrors `object-fit: cover` — the video is scaled up until it covers the box, so
              // the overflow (cropped edges) pushes the origin negative; `contain` would use
              // min()/grow the offsets instead.
              const dw = Math.max(r.width, r.height * video.videoWidth / video.videoHeight);
              const dh = Math.max(r.height, r.width * video.videoHeight / video.videoWidth);
              const ox = (r.width - dw) / 2, oy = (r.height - dh) / 2;
              const x = Math.round((e.clientX - r.left - ox) * video.videoWidth / dw);
              const y = Math.round((e.clientY - r.top - oy) * video.videoHeight / dh);
              return {x: Math.max(0, Math.min(video.videoWidth - 1, x)),
                      y: Math.max(0, Math.min(video.videoHeight - 1, y))};
            }
            // Coalesce motion to one input per display frame (latest position wins): trackpads
            // fire pointermove far faster than the bridge→host→daemon→phone path drains it, and
            // the queueing made the phone pointer trail ever further behind the real cursor.
            let pendingMove = { p: null, scheduled: false };
            video.addEventListener('pointermove', (e) => {
              const p = framed(e);
              if (!p) return;
              pendingMove.p = p;
              if (pendingMove.scheduled) return;
              pendingMove.scheduled = true;
              requestAnimationFrame(() => {
                pendingMove.scheduled = false;
                if (pendingMove.p) {
                  post({kind: 'input', data: {op: 'move', x: pendingMove.p.x, y: pendingMove.p.y}});
                  pendingMove.p = null;
                }
              });
            });
            video.addEventListener('pointerdown', (e) => {
              video.setPointerCapture(e.pointerId);
              mouseButton(e, true);
            });
            video.addEventListener('pointerup', (e) => mouseButton(e, false));
            video.addEventListener('contextmenu', (e) => e.preventDefault());
            function mouseButton(e, down) {
              const key = [1, 2, 3][e.button] || 0; // 1 left, 2 middle, 3 right
              if (!key) return;
              const p = framed(e);
              if (p) post({kind: 'input', data: {op: 'button', key: key, x: p.x, y: p.y, down: down}});
            }
            let wheelAcc = 0;
            window.addEventListener('wheel', (e) => {
              wheelAcc += e.deltaY > 0 ? 1 : -1;   // DOM deltaY > 0 is "scroll down"
              while (Math.abs(wheelAcc) >= 1) {
                const down = wheelAcc > 0;
                wheelAcc += down ? -1 : 1;
                post({kind: 'input', data: {op: 'wheel', down: down}});
              }
            }, {passive: true});

            // Keyboard: event.code → PC/AT scancode; the 0x100 flag marks extended (E0) keys.
            const KEYS = {
              Escape: 1, Digit1: 2, Digit2: 3, Digit3: 4, Digit4: 5, Digit5: 6,
              Digit6: 7, Digit7: 8, Digit8: 9, Digit9: 10, Digit0: 11,
              Minus: 12, Equal: 13, Backspace: 14, Tab: 15,
              KeyQ: 16, KeyW: 17, KeyE: 18, KeyR: 19, KeyT: 20, KeyY: 21, KeyU: 22,
              KeyI: 23, KeyO: 24, KeyP: 25, BracketLeft: 26, BracketRight: 27,
              Enter: 28, ControlLeft: 29,
              KeyA: 30, KeyS: 31, KeyD: 32, KeyF: 33, KeyG: 34, KeyH: 35, KeyJ: 36,
              KeyK: 37, KeyL: 38, Semicolon: 39, Quote: 40, Backquote: 41,
              ShiftLeft: 42, Backslash: 43,
              KeyZ: 44, KeyX: 45, KeyC: 46, KeyV: 47, KeyB: 48, KeyN: 49, KeyM: 50,
              Comma: 51, Period: 52, Slash: 53, ShiftRight: 54, NumpadMultiply: 55,
              AltLeft: 56, Space: 57, CapsLock: 58,
              F1: 59, F2: 60, F3: 61, F4: 62, F5: 63, F6: 64, F7: 65, F8: 66, F9: 67, F10: 68,
              Numpad7: 71, Numpad8: 72, Numpad9: 73, NumpadSubtract: 74,
              Numpad4: 75, Numpad5: 76, Numpad6: 77, NumpadAdd: 78,
              Numpad1: 79, Numpad2: 80, Numpad3: 81, Numpad0: 82, NumpadDecimal: 83,
              F11: 87, F12: 88,
            };
            const KEYS_E0 = {
              ControlRight: 29, NumpadEnter: 28, NumpadDivide: 53, AltRight: 56,
              Home: 71, ArrowUp: 72, PageUp: 73, ArrowLeft: 75, ArrowRight: 77,
              End: 79, ArrowDown: 80, PageDown: 81, Insert: 82, Delete: 83,
              MetaLeft: 91, MetaRight: 92, ContextMenu: 93,
            };
            function lookup(code) {
              if (KEYS[code] !== undefined) return {key: KEYS[code], flags: 0};
              if (KEYS_E0[code] !== undefined) return {key: KEYS_E0[code], flags: 0x100};
              return null;
            }
            const MOD_CODES = new Set(['ControlLeft', 'ControlRight', 'ShiftLeft', 'ShiftRight',
                                       'AltLeft', 'AltRight', 'MetaLeft', 'MetaRight']);
            function postMods() {
              post({kind: 'mods',
                    held: heldMods.map(h => ({key: h.key, flags: h.flags}))});
            }
            window.addEventListener('keydown', (e) => {
              // Phone navigation: Escape → BACK (unless Shift); Ctrl+Alt+H/R/B → HOME/RECENTS/BACK.
              if (e.key === 'Escape' && !e.shiftKey) {
                post({kind: 'input', data: {op: 'android', keycode: 4}});
                e.preventDefault(); return;
              }
              if (e.ctrlKey && e.altKey && !e.metaKey) {
                if (e.code === 'KeyH') { post({kind: 'input', data: {op: 'android', keycode: 3}}); e.preventDefault(); return; }
                if (e.code === 'KeyR') { post({kind: 'input', data: {op: 'android', keycode: 187}}); e.preventDefault(); return; }
                if (e.code === 'KeyB') { post({kind: 'input', data: {op: 'android', keycode: 4}}); e.preventDefault(); return; }
              }
              const m = lookup(e.code);
              const plain = !e.ctrlKey && !e.altKey && !e.metaKey;
              if (m && plain && e.shiftKey) {
                // Plain scancodes carry no shift state; shifted text goes through the text channel.
                if (e.type && e.key && e.key.length === 1 && !e.repeat) {
                  post({kind: 'input', data: {op: 'text', text: e.key}});
                }
                e.preventDefault(); return;
              }
              if (m) {
                post({kind: 'input', data: {op: 'key', key: m.key, flags: m.flags, down: true}});
                if (MOD_CODES.has(e.code) && !e.repeat) {
                  heldMods.push({key: m.key, flags: m.flags});
                  postMods();
                }
                e.preventDefault(); return;
              }
              if (e.key && e.key.length === 1 && plain && !e.repeat) {
                post({kind: 'input', data: {op: 'text', text: e.key}});
                e.preventDefault();
              }
            });
            window.addEventListener('keyup', (e) => {
              const m = lookup(e.code);
              if (m) {
                post({kind: 'input', data: {op: 'key', key: m.key, flags: m.flags, down: false}});
                if (MOD_CODES.has(e.code)) {
                  const i = heldMods.findIndex(h => h.key === m.key && h.flags === m.flags);
                  if (i >= 0) { heldMods.splice(i, 1); postMods(); }
                }
                e.preventDefault();
              }
            });
          </script></body></html>
        """##
    }

    /// Temporary WebRTC diagnostic page (served at `/test.html`). It waits for a real phone
    /// offer on `/offer.sdp`, then runs the answer through SDP-plan variants, reporting the
    /// resulting `m=video` lines, ICE states and candidate counts to the host log.
    static func testHtml() -> String {
        ##"""
        <!doctype html>
        <html><head><meta charset="utf-8"></head>
        <body style="font:12px -apple-system, sans-serif">
          <pre id="out" style="white-space:pre-wrap"></pre>
          <script>
            'use strict';
            const post = (obj) => window.webkit.messageHandlers.bridge.postMessage(obj);
            const show = (m) => { document.getElementById('out').textContent += m + '\n'; };
            const lg = (m) => { show(m); post({kind: 'dbg', test: true, msg: m}); };
            const sleep = (ms) => new Promise(res => setTimeout(res, ms));
            lg('page up rtc=' + (typeof RTCPeerConnection) + ' origin=' + location.origin);

            // Same filter as the stream page (h264Only).
            function h264Only(sdp) {
              const lines = sdp.replace(/\r\n/g, '\n').split('\n');
              const codec = {}, apt = {};
              for (const l of lines) {
                let m = l.match(/^a=rtpmap:(\d+)\s+([^\/ ]+)/);
                if (m) codec[m[1]] = m[2].toUpperCase();
                m = l.match(/^a=fmtp:(\d+)\b.*\bapt=(\d+)/);
                if (m) apt[m[1]] = m[2];
              }
              const keep = new Set(Object.keys(codec).filter(pt => codec[pt] === 'H264'));
              for (const rtx of Object.keys(apt)) if (keep.has(apt[rtx])) keep.add(rtx);
              if (keep.size === 0) return null;
              const out = [];
              for (const l of lines) {
                let m = l.match(/^a=(rtpmap|fmtp|rtcp-fb):(\d+)\b/);
                if (m && !keep.has(m[2])) continue;
                if (l.startsWith('a=extmap:') && l.includes('urn:3gpp:video-orientation')) continue;
                if (l.startsWith('m=video')) {
                  const parts = l.split(' ');
                  out.push([parts[0], parts[1], parts[2]]
                    .concat(parts.slice(3).filter(f => keep.has(f))).join(' '));
                  continue;
                }
                if (l.startsWith('a=ssrc') || l.startsWith('a=msid')) continue;
                out.push(l);
              }
              return out.join('\r\n');
            }

            const mline = (pc) => {
              const m = /\nm=video[^\r\n]*/.exec('\n' + (pc ? pc.localDescription.sdp : ''));
              return m ? m[0].trim() : 'NO-m-line';
            };

            // Runs one variant; logs the answer m-line, then gathers candidates for 3 s.
            async function run(label, offerSdp, {transceiver = false, ownOffer = false}) {
              try {
                const p = new RTCPeerConnection({iceServers: []});
                const candidates = [];
                let iceState = '', gather = '';
                p.onicecandidate = (ev) => { if (ev.candidate) candidates.push(ev.candidate.candidate); };
                p.oniceconnectionstatechange = () => { iceState = p.iceConnectionState; };
                p.onicegatheringstatechange = () => {
                  gather = p.iceGatheringState;
                  lg(label + ': gathering=' + gather + ' candidates=' + candidates.length);
                };
                if (ownOffer) {
                  p.addTransceiver('video', {direction: 'recvonly'});
                  const off = await p.createOffer();
                  await p.setLocalDescription(off);
                  await p.setRemoteDescription(p.localDescription);
                  const ans = await p.createAnswer();
                  await p.setLocalDescription(ans);
                  lg(label + ': local roundtrip m-line: ' + mline(p));
                } else {
                  if (transceiver) p.addTransceiver('video', {direction: 'recvonly'});
                  await p.setRemoteDescription({type: 'offer', sdp: offerSdp});
                  const ans = await p.createAnswer();
                  await p.setLocalDescription(ans);
                  lg(label + ': answer m-line: ' + mline(p));
                }
                await sleep(3000);
                const c0 = candidates[0] || 'none';
                lg(label + ': after 3s ice=' + iceState + ' gather=' + gather +
                   ' candidates=' + candidates.length + ' first=' + c0.slice(0, 70));
                p.close();
              } catch (e) {
                lg(label + ' ERROR: ' + String((e && e.message) || e));
              }
            }

            (async () => {
              let offerResolve = null;
              window.__setOffer = (sdp) => {
                if (offerResolve) { offerResolve(sdp); offerResolve = null; }
              };
              const waitForOffer = () => new Promise(res => { offerResolve = res; });
              // Re-run the suite for every new offer; the page never times out.
              while (true) {
                show('waiting for an offer …');
                const raw = await waitForOffer();
                if (!raw) { lg('empty offer'); continue; }
                lg('offer captured: len=' + raw.length);
                const sdp = h264Only(raw) || raw;
                await run('A-plain (filtered, no transceiver)', sdp, {});
                await run('B-transceiver (filtered + recvonly)', sdp, {transceiver: true});
                await run('C-unfiltered (raw offer, no transceiver)', raw, {});
                await run('D-selftest (webkit own offer->answer)', sdp, {ownOffer: true});
                lg('done');
              }
            })();
          </script>
        </body></html>
        """##
    }
}

/// Tiny loopback HTTP/1.0 server that replies to every GET with the stream page. Blocking POSIX
/// sockets on one worker thread, in keeping with the `UnixSocket` helpers; the requests are tiny
/// (WKWebView loads the page and may probe `/favicon.ico`), so a sequential loop is plenty.
final class PageServer {
    private let listenFD: Int32
    private let boundPort: UInt16

    init?() {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(0).bigEndian          // let the OS pick a free port
        // NOTE: `INADDR_LOOPBACK` as imported into Swift is byte-swapped; `bind` fails with
        // EINVAL-adjacent errno 49 when using it directly (verified outside the app).
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bindOK = withUnsafePointer(to: &addr) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in Darwin.bind(fd, sp, size) }
        }
        guard bindOK == 0, listen(fd, 8) == 0 else {
            close(fd)
            return nil
        }
        var bound = sockaddr_in()
        var boundLen = size
        _ = withUnsafeMutablePointer(to: &bound) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { sp in
                getsockname(fd, sp, &boundLen)
            }
        }
        listenFD = fd
        boundPort = bound.sin_port.bigEndian
        let thread = Thread { [weak self] in self?.acceptLoop() }
        thread.stackSize = 1 << 18
        thread.start()
        NSLog("SmartConnect: stream page served at http://127.0.0.1:\(boundPort)/")
    }

    var url: URL? {
        guard boundPort != 0 else { return nil }
        return URL(string: "http://127.0.0.1:\(boundPort)/stream.html")
    }

    var testURL: URL? {
        guard boundPort != 0 else { return nil }
        return URL(string: "http://127.0.0.1:\(boundPort)/test.html")
    }

    private func acceptLoop() {
        while true {
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let fd = accept(listenFD, nil, &len)
            guard fd >= 0 else { return }
            handle(fd)
            close(fd)
        }
    }

    private func handle(_ fd: Int32) {
        // Read through the blank line, then answer; the body never arrives on a GET.
        var buffer = [UInt8](repeating: 0, count: 2048)
        var saw = ""
        while !saw.contains("\r\n\r\n") {
            let n = read(fd, &buffer, buffer.count)
            if n <= 0 { return }
            saw.append(String(decoding: buffer[0..<n], as: UTF8.self))
        }
        // Route by path: `GET <path> HTTP/1.x` on the first line.
        let first = saw.components(separatedBy: "\r\n").first ?? ""
        let path = first.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
        switch path {
        case "/offer.sdp":
            reply(fd, type: "text/plain", body: StreamHost.lastOfferSDP ?? "<no offer captured yet>")
        case "/test.html":
            reply(fd, type: "text/html; charset=utf-8", body: StreamPage.testHtml())
        default:
            reply(fd, type: "text/html; charset=utf-8", body: StreamPage.html())
        }
    }

    private func reply(_ fd: Int32, type: String, body: String) {
        let head = """
        HTTP/1.0 200 OK\r
        Content-Type: \(type)\r
        Cache-Control: no-store\r
        Content-Length: \(body.utf8.count)\r
        Connection: close\r
        \r

        """
        var out = Data(head.utf8)
        out.append(Data(body.utf8))
        out.withUnsafeBytes { raw in
            var off = 0
            while off < raw.count {
                let n = Darwin.write(fd, raw.baseAddress!.advanced(by: off), raw.count - off)
                if n <= 0 { return }
                off += n
            }
        }
    }
}
