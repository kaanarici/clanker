import AppKit
import SwiftUI

/// A small floating guide that sits beside System Settings while a permission is being granted:
/// what to switch on, an arrow toward the list, and the app as a tile to drag in if it's missing.
/// It follows the Settings window and closes itself once the permission is granted.
/// Borderless panels draw their own shadows. The window must be larger than its card by the shadow's
/// full reach on every side, or the window edge cuts the shadow off in a straight line at the corners.
enum ShadowSafe {
    static let margin: CGFloat = 32

    static func windowSize(for card: CGSize) -> CGSize {
        CGSize(width: card.width + margin * 2, height: card.height + margin * 2)
    }
}

/// A small floating guide that sits beside System Settings while a permission is being granted:
/// what to switch on, an arrow pointing at the window, and the app as a tile to drag in if it's
/// missing. It follows the Settings window and closes itself once the permission is granted.
@MainActor
final class PermissionGuide {
    static let shared = PermissionGuide()

    enum Side: Equatable { case right, left, above, below }

    private var panel: NSPanel?
    private var timer: Timer?
    private var kind: PermissionKind?
    private var side: Side?
    static let cardSize = CGSize(width: 296, height: 158)

    func show(for kind: PermissionKind) {
        guard !kind.isGranted else { return }
        self.kind = kind
        side = nil
        if panel == nil {
            let p = NSPanel(contentRect: CGRect(origin: .zero, size: ShadowSafe.windowSize(for: Self.cardSize)),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = false
            p.level = .floating
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            p.hidesOnDeactivate = false
            panel = p
        }
        timer?.invalidate()
        // System Settings animates open and can be moved: keep checking where it is.
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.follow() }
        }
        follow()
    }

    func dismiss() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
        kind = nil
    }

    private func follow() {
        guard let kind, let panel else { return dismiss() }
        if kind.isGranted { return dismiss() }
        guard NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.systempreferences" else {
            panel.orderOut(nil)
            return
        }
        guard let settings = Self.systemSettingsFrame() else {
            panel.orderOut(nil)
            return
        }
        let place = Self.placement(beside: settings, card: Self.cardSize, screens: NSScreen.screens.map(\.visibleFrame))
        guard !CGRect(origin: place.card, size: Self.cardSize).intersects(settings) else {
            panel.orderOut(nil)
            return
        }
        if place.side != side {
            side = place.side
            panel.contentView = NSHostingView(rootView: PermissionGuideView(kind: kind, side: place.side)
                .padding(ShadowSafe.margin))
        }
        // The card sits inside the shadow margin.
        panel.setFrameOrigin(CGPoint(x: place.card.x - ShadowSafe.margin, y: place.card.y - ShadowSafe.margin))
        panel.orderFrontRegardless()
    }

    /// Beside the Settings window on the display that holds it: on the right if the card fits there,
    /// else on the left, else whichever side has more room (kept on screen). Vertically centred on the
    /// window and kept inside the display. Returns the card's origin and which side it is on.
    static func placement(beside settings: CGRect, card: CGSize, screens: [CGRect]) -> (card: CGPoint, side: Side) {
        let gap: CGFloat = 14
        let centre = CGPoint(x: settings.midX, y: settings.midY)
        let screen = screens.first { $0.contains(centre) }
            ?? screens.max { $0.intersection(settings).area < $1.intersection(settings).area }
            ?? settings.insetBy(dx: -2000, dy: -2000)
        let roomRight = screen.maxX - settings.maxX - gap, roomLeft = settings.minX - screen.minX - gap
        let side: Side = roomRight >= card.width ? .right : roomLeft >= card.width ? .left : (roomRight >= roomLeft ? .right : .left)
        if max(roomLeft, roomRight) < card.width + 8 {
            let x = min(max(settings.midX - card.width / 2, screen.minX + 8), screen.maxX - card.width - 8)
            if settings.minY - gap - card.height >= screen.minY + 8 {
                return (CGPoint(x: x, y: settings.minY - gap - card.height), .below)
            }
            if settings.maxY + gap + card.height <= screen.maxY - 8 {
                return (CGPoint(x: x, y: settings.maxY + gap), .above)
            }
        }
        var x = side == .right ? settings.maxX + gap : settings.minX - gap - card.width
        x = min(max(x, screen.minX + 8), screen.maxX - card.width - 8)
        let y = min(max(settings.midY - card.height / 2, screen.minY + 8), screen.maxY - card.height - 8)
        return (CGPoint(x: x, y: y), side)
    }
    /// The frontmost System Settings window in AppKit coordinates. Window bounds and owner names
    /// don't need Screen Recording.
    static func systemSettingsFrame() -> CGRect? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                as? [[String: Any]] else { return nil }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let settings = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences")
        let pids = Set(settings.map(\.processIdentifier))
        for info in list {
            guard let pid = info[kCGWindowOwnerPID as String] as? pid_t, pids.contains(pid),
                  (info[kCGWindowLayer as String] as? Int) == 0,
                  let b = info[kCGWindowBounds as String] as? [String: CGFloat],
                  let w = b["Width"], let h = b["Height"], w > 300, h > 300 else { continue }
            let x = b["X"] ?? 0, yTop = b["Y"] ?? 0
            return CGRect(x: x, y: primaryHeight - yTop - h, width: w, height: h)
        }
        return nil
    }
}

struct PermissionGuideView: View {
    let kind: PermissionKind
    var side: PermissionGuide.Side = .right
    var app = Bundle.main.bundleURL
    @State private var nudge = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var appIsBundle: Bool { app.pathExtension == "app" }
    private var appName: String { appIsBundle ? app.deletingPathExtension().lastPathComponent : "Clanker" }

    /// Points at the Settings window, whichever side the guide is on.
    private var arrow: some View {
        let (symbol, dx, dy): (String, CGFloat, CGFloat) = switch side {
        case .right: ("arrow.left", -5, 0)
        case .left: ("arrow.right", 5, 0)
        case .above: ("arrow.down", 0, 5)
        case .below: ("arrow.up", 0, -5)
        }
        return Image(systemName: symbol)
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(.primary)
            .offset(x: nudge && !reduceMotion ? dx : 0, y: nudge && !reduceMotion ? dy : 0)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.8).repeatForever(autoreverses: true), value: nudge)
            .accessibilityHidden(true)
    }

    var body: some View {
        HStack(spacing: 14) {
            if side != .left { arrow }
            VStack(alignment: .leading, spacing: 8) {
                Text("Turn on \(appName)")
                    .font(.system(size: 14, weight: .semibold))
                Text(appIsBundle
                     ? "In \(kind.title), switch it on. Not in the list? Drag it in:"
                     : "In \(kind.title), switch it on. Not in the list? Use + and choose it.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if appIsBundle {
                    HStack(spacing: 8) {
                        Image(nsImage: NSWorkspace.shared.icon(forFile: app.path))
                            .resizable()
                            .frame(width: 28, height: 28)
                        Text(appName).font(.system(size: 12.5, weight: .medium))
                    }
                    .padding(.horizontal, 10)
                    .frame(height: 38)
                    .liveGlass(Capsule(), interactive: true)
                    .overlay { AppFileDrag() }
                    .help("Drag into the list in System Settings")
                }
            }
            if side == .left { Spacer(minLength: 0); arrow }
        }
        .padding(16)
        .frame(width: PermissionGuide.cardSize.width, height: PermissionGuide.cardSize.height, alignment: .leading)
        .liveGlass(RoundedRectangle(cornerRadius: 22, style: .continuous))
        .accessibilityElement(children: .combine)
        .onAppear { nudge = true }
    }
}

private extension CGRect {
    var area: CGFloat { isNull ? 0 : width * height }
}

/// Give Settings the original file URL. A promised copy can register another app in the drag cache.
private struct AppFileDrag: NSViewRepresentable {
    func makeNSView(context: Context) -> Source { Source() }
    func updateNSView(_ nsView: Source, context: Context) {}

    final class Source: NSView, NSDraggingSource {
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func mouseDown(with event: NSEvent) {}
        override func mouseDragged(with event: NSEvent) {
            let item = NSDraggingItem(pasteboardWriter: Bundle.main.bundleURL as NSURL)
            let point = convert(event.locationInWindow, from: nil)
            let icon = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
            item.setDraggingFrame(CGRect(x: point.x - 20, y: point.y - 20, width: 40, height: 40), contents: icon)
            beginDraggingSession(with: [item], event: event, source: self)
        }
        func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
            [.copy, .link]
        }
    }
}
