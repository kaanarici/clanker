import AppKit
import ClankerCore
import SwiftUI

// MARK: - Non-Activating Glass Composer Panel (Focus Preserved Unless Editing)

public final class NonActivatingComposerPanel: NSPanel {
    /// True while the composer is open. With `becomesKeyOnlyIfNeeded` the panel only takes the
    /// keyboard when the text field is clicked, so the first click focuses it and typing works, and
    /// it never steals focus from the app you're in otherwise.
    public var allowKeyFocus: Bool = false
    fileprivate weak var menuAnchor: ComposerMenuView?

    // Present from the event's own window, even in another app's full-screen Space.
    public override func sendEvent(_ event: NSEvent) {
        if event.type == .rightMouseDown || (event.type == .leftMouseDown && event.modifierFlags.contains(.control)),
           let anchor = menuAnchor, anchor.window === self,
           anchor.containsMenuPoint(event.locationInWindow), let menu = anchor.makeMenu?() {
            NSMenu.popUpContextMenu(menu, with: event, for: anchor)
            return
        }
        super.sendEvent(event)
    }

    public override var canBecomeKey: Bool { allowKeyFocus }
    public override var canBecomeMain: Bool { false }
}

final class ComposerMenuView: NSView {
    var makeMenu: (() -> NSMenu)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        (window as? NonActivatingComposerPanel)?.menuAnchor = self
    }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func containsMenuPoint(_ point: NSPoint) -> Bool {
        let local = convert(point, from: nil)
        // Leave the expanded text editor's own editing menu intact.
        return bounds.contains(local) && (isFlipped ? local.y - bounds.minY : bounds.maxY - local.y) <= 140
    }
}

struct ComposerMenuAnchor<Items: View>: NSViewRepresentable {
    @ViewBuilder var items: () -> Items

    func makeNSView(context: Context) -> ComposerMenuView { ComposerMenuView() }

    func updateNSView(_ view: ComposerMenuView, context: Context) {
        view.makeMenu = { NSHostingMenu(rootView: items()) }
    }
}

/// Flight state shared with the SwiftUI composer: 0 = tucked into the Dock tile, 1 = open.
public final class ComposerFlight: ObservableObject {
    @Published public var progress: CGFloat = 1
    /// Progress units per second; drives the motion blur.
    @Published public var velocity: CGFloat = 0
    /// The pointer is over the composer (polled, so it works even when the app isn't active).
    @Published public var hovering = false
    /// Helper marble currently under the pointer (polled alongside `hovering` for background panels).
    @Published public var hoveredHelperID: String? = nil
    /// True when `ComposerPanelController` drives `hoveredHelperID` from pointer polling.
    @Published public var pollsMarbleHover = false
    /// True while onboarding or the API key window is open (hides composer issue banners so they never overlap it).
    @Published public var onboardingVisible = false
    /// The orb's size at the Dock, as a fraction of its size on screen: it leaves the tile exactly
    /// as big as the orb drawn in the app icon.
    @Published public var startScale: CGFloat = 0.25
    /// The Dock tile can't be found: open and close by fading where the composer is, never flying
    /// to a guessed spot.
    @Published public var inPlace = false
    public init() {}
}

/// Owns the composer panel and its flight between the Dock tile and the top of the screen:
/// a damped spring on a display link, a bent path out of the Dock, a size morph, late content
/// reveal and velocity blur. Clicking the Dock tile toggles it; a two-finger swipe on the
/// Dock tile or the composer throws it open or closed, following the fingers until release.
@MainActor
public final class ComposerPanelController: NSObject {
    private let controller: LiveCompanionController
    private var panel: NonActivatingComposerPanel?
    private let flight = ComposerFlight()
    public var onOpenPracticeStudio: (() -> Void)?

    /// Room for the orb, the composer opened up into the expanded editor, and a banner under it. Empty
    /// space is transparent and lets clicks through.
    static let panelSize = CGSize(width: 720, height: 600)
    private let size = ComposerPanelController.panelSize
    /// Distance from the panel top to the orb's centre (dock view top padding + half the orb): the
    /// orb rides the flight path out of the Dock tile's centre.
    /// The orb that sits above the field and that the cursor rests in.
    nonisolated static let orbSize: CGFloat = 46
    nonisolated static let orbCenterFromTop: CGFloat = 18 + orbSize / 2
    private var openOrigin: CGPoint = .zero
    private var dockPoint: CGPoint?
    private var enterKeyObserver: NSObjectProtocol?
    private var dockPointAt = Date.distantPast
    private var isOpen = false

    private var displayLink: CADisplayLink?
    private var target: CGFloat = 1
    private var stiffness: CGFloat = 224
    private var damping: CGFloat = 23

    private var swipeMonitors: [Any] = []
    private var shortcut: GlobalShortcut?
    private var onboarding: OnboardingWindowController?
    private var onboardingObserver: NSObjectProtocol?
    private var apiKeyObserver: NSObjectProtocol?
    private var apiKeyWindow: OnboardingWindowController?
    private var recordingObserver: NSObjectProtocol?
    private var hoverTimer: Timer?
    private var parkedCursor = false
    private var closeOrderOutToken = 0
    private var dragging = false
    private var dragStartProgress: CGFloat = 0
    private var dragDistance: CGFloat = 0
    private var lastScrollTime: TimeInterval = 0
    /// Finger travel (points) that maps to a full open or close.
    private let pullTravel: CGFloat = 240

    public init(controller: LiveCompanionController) {
        self.controller = controller
        super.init()
    }

    /// Display the composer is on; tasks act on this display.
    public var displayID: CGDirectDisplayID? {
        (panel?.screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    public var windowNumber: CGWindowID? {
        guard let num = panel?.windowNumber, num > 0 else { return nil }
        return CGWindowID(num)
    }

    private var reduceMotion: Bool { controller.effectiveReduceMotion }

    public func show() {
        if panel == nil { makePanel() }
        open(from: nil)
    }

    public func hide() { fold(to: nil, stopSession: false) }

    private func syncOnboardingVisible() {
        flight.onboardingVisible = onboarding != nil || apiKeyWindow != nil
    }

    /// Just the API key step, from "API Key…" in the composer's menu.
    public func showAPIKey() {
        if let onboarding {
            onboarding.show()
            return
        }
        if apiKeyWindow == nil {
            apiKeyWindow = OnboardingWindowController(controller: controller, shortcut: shortcut, startAt: .apiKey,
                                                      singleStep: true) { [weak self] in
                self?.apiKeyWindow = nil
                self?.syncOnboardingVisible()
            }
        }
        syncOnboardingVisible()
        apiKeyWindow?.show()
    }

    /// First-run setup (and "Set Up Again…" from the context menu). Finishing tucks the composer into the Dock.
    public func showOnboarding() {
        if onboarding == nil {
            onboarding = OnboardingWindowController(controller: controller, shortcut: shortcut) { [weak self] in
                self?.onboarding = nil
                self?.syncOnboardingVisible()
                self?.close()
            }
        }
        syncOnboardingVisible()
        onboarding?.show()
    }

    public func toggle(from point: CGPoint?) {
        isOpen ? fold(to: point, stopSession: false) : open(from: point)
    }

    /// The call shortcut: opens the composer ready to type; if it's open but you're elsewhere, puts
    /// you in its field; if you're already typing in it, puts it away.
    func shortcutPressed() {
        guard let panel, isOpen else {
            open(from: nil)
            focusField()
            return
        }
        if panel.isKeyWindow { hide() } else { focusField() }
    }

    private func focusField() {
        panel?.allowKeyFocus = true
        panel?.makeKey()
        NotificationCenter.default.post(name: ComposerDockView.focusRequest, object: nil)
    }

    private func makePanel() {
        openOrigin = Self.openOrigin(on: Self.screenUnderPointer().visibleFrame, size: size)
        CursorSpeedSetting.restore(into: controller)
        // macOS caches Dock icons per bundle path, so a rebuilt icon can keep showing the old art.
        // Set the Dock icon from the bundled file so the running app always shows the current one.
        DockIcon.set(.home)
        _ = DockTileLocator.tileFrame()   // find the tile once up front, while the Dock is idle
        // Every other Computah window opens on whichever display holds the composer.
        // Hover is polled from the pointer position: tracking areas don't fire reliably in a
        // non-activating panel while another app is active.
        flight.pollsMarbleHover = true
        hoverTimer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel, panel.isVisible else { return }
                let mouse = NSEvent.mouseLocation
                let over = Self.hoverZone(panelFrame: panel.frame).contains(mouse)
                if self.flight.hovering != over { self.flight.hovering = over }
                let helperHover: String? = {
                    guard self.flight.progress > 0.9,
                          CursorHome.shared.orbVisible,
                          !self.controller.activeHelpers.isEmpty else { return nil }
                    return Self.hoveredHelperID(
                        mouseLocation: mouse,
                        panelFrame: panel.frame,
                        helpers: self.controller.activeHelpers,
                        currentHoveredID: self.flight.hoveredHelperID
                    )
                }()
                if self.flight.hoveredHelperID != helperHover {
                    self.flight.hoveredHelperID = helperHover
                }
                self.updateOrbHome(panel)
                DockIcon.set(self.dockState)
            }
        }
        // "Show in Screen Recordings" switches the composer (with its pill and orb) live.
        recordingObserver = NotificationCenter.default.addObserver(
            forName: RecordingVisibility.changed, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.panel?.sharingType = RecordingVisibility.sharingType }
        }
        AppDisplay.composerFrame = { [weak self] in
            guard let panel = self?.panel, panel.isVisible else { return nil }
            return panel.frame
        }

        let p = NonActivatingComposerPanel(
            contentRect: CGRect(origin: openOrigin, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        // Float one level above the .statusBar overlay so Frost Spotlight never blurs the orb or Stop button.
        p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.sharingType = RecordingVisibility.sharingType
        p.allowKeyFocus = true
        p.becomesKeyOnlyIfNeeded = true

        let view = ComposerDockView(
            controller: controller,
            flight: flight,
            onRequestFocus: { [weak p] wantsFocus in
                if wantsFocus { p?.makeKey() }
            },
            onOpenPracticeStudio: { [weak self] in self?.onOpenPracticeStudio?() },
            onHide: { [weak self] in self?.hide() },
            onClose: { [weak self] in self?.close() }
        )
        let hosting = FirstMouseHostingView(rootView: view)
        hosting.frame = CGRect(origin: .zero, size: size)
        p.contentView = hosting
        panel = p
        flight.progress = 0

        installSwipeMonitors()
        // The call shortcut flies the composer out of (or back into) the Dock from anywhere.
        shortcut = GlobalShortcut { [weak self] in self?.shortcutPressed() }
        onboardingObserver = NotificationCenter.default.addObserver(
            forName: OnboardingWindowController.openRequest, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.showOnboarding() } }
        apiKeyObserver = NotificationCenter.default.addObserver(
            forName: OnboardingWindowController.apiKeyRequest, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.showAPIKey() } }
        enterKeyObserver = NotificationCenter.default.addObserver(
            forName: .liveIssueEnterKey, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.showAPIKey() } }
        if !OnboardingWindowController.isCompleted {
            flight.onboardingVisible = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in self?.showOnboarding() }
        }
        NSAppleEventManager.shared().setEventHandler(
            self,
            andSelector: #selector(handleReopen(_:withReply:)),
            forEventClass: AEEventClass(kCoreEventClass),
            andEventID: AEEventID(kAEReopenApplication)
        )
    }

    // MARK: Open / close

    nonisolated static func canResumeFlight(visible: Bool, frame: CGRect, displays: [CGRect]) -> Bool {
        let orb = CGPoint(x: frame.midX, y: frame.maxY - orbCenterFromTop)
        return visible && displays.contains { $0.contains(orb) }
    }

    public func open(from point: CGPoint?) {
        guard let panel else { return }
        closeOrderOutToken &+= 1
        if let point { dockPoint = point; dockPointAt = Date() }
        dragging = false
        CursorHome.shared.orbVisible = true
        let freshDock = resolvedDock(fresh: true)
        if !Self.canResumeFlight(visible: panel.isVisible, frame: panel.frame, displays: NSScreen.screens.map(\.frame)) {
            displayLink?.invalidate()
            displayLink = nil
            // Summoned from hidden: open on the display under the user's pointer.
            openOrigin = Self.openOrigin(on: Self.screenUnderPointer().visibleFrame, size: size)
            let inPlace = freshDock == nil
            if flight.inPlace != inPlace { flight.inPlace = inPlace }
            flight.progress = 0
            flight.velocity = 0
            // Position the solid orb directly on top of the Dock tile BEFORE showing the panel,
            // so frame 0 never flashes at the top of the screen and the Dock swap is invisible.
            layout(using: freshDock)
            panel.orderFrontRegardless()
        }
        isOpen = true
        panel.allowKeyFocus = true
        // Now that the solid orb is covering the Dock tile, empty the tile on the next beat.
        DockIcon.set(dockState)
        // Out of the Dock it pops just clear of the tile and hangs there for a beat, then launches.
        if flight.progress < 0.02, freshDock != nil, !reduceMotion {
            animate(to: Self.popOut, response: 0.15, dampingFraction: 0.9, dock: freshDock)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.11) { [weak self] in
                guard let self, self.isOpen, self.target == Self.popOut, !self.dragging else { return }
                self.animate(to: 1, response: 0.40, dampingFraction: 0.84)
            }
        } else {
            animate(to: 1, response: 0.40, dampingFraction: 0.84, dock: freshDock)
        }
    }

    /// How far along the path the orb pops before it launches: just clear of the Dock tile.
    static let popOut: CGFloat = 0.08

    /// Keeps the cursor's home (the orb's centre, in global CG points) current. Before the first task
    /// the cursor is parked there, invisible, so its first flight starts from the orb.
    private func updateOrbHome(_ panel: NSPanel) {
        guard isOpen, panel.isVisible, flight.progress > 0.98 else { CursorHome.shared.orbCenterCG = nil; return }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let center = CGPoint(x: panel.frame.midX, y: primaryHeight - (panel.frame.maxY - Self.orbCenterFromTop))
        let first = CursorHome.shared.orbCenterCG == nil && !parkedCursor
        CursorHome.shared.orbCenterCG = center
        if first, !controller.isSessionRunning {
            parkedCursor = true
            let off = AgentCursorRenderer.bodyCentreOffset
            _ = controller.overlayEngine.cursorEngine.moveTo(CGPoint(x: center.x - off.width, y: center.y - off.height), preset: .fast)
        }
    }

    /// The visible composer region inside the panel: the top band holding the capsule or orb + pill,
    /// plus a little margin so the corner × stays reachable.
    nonisolated static func hoverZone(panelFrame f: CGRect) -> CGRect {
        CGRect(x: f.midX - 190, y: f.maxY - 140, width: 380, height: 140)
    }

    /// Hit-tests teammate marbles (and an already-open helper's glass tag + ×) in AppKit screen
    /// coordinates so hovering works reliably even while another app is frontmost.
    nonisolated static func hoveredHelperID(
        mouseLocation: CGPoint,
        panelFrame f: CGRect,
        helpers: [HelperSummary],
        currentHoveredID: String?
    ) -> String? {
        guard !helpers.isEmpty else { return nil }
        let orbCenter = CGPoint(x: f.midX, y: f.maxY - Self.orbCenterFromTop)
        let marbleR = TeammateSlots.marbleDiameter / 2 + 6
        let count = helpers.count

        func rect(forIndex i: Int, expanded: Bool) -> CGRect {
            let o = TeammateSlots.offset(index: i, count: count)
            // TeammateSlots uses y-down; AppKit screen coordinates are y-up.
            let center = CGPoint(x: orbCenter.x + o.dx, y: orbCenter.y - o.dy)
            let base = CGRect(
                x: center.x - marbleR,
                y: center.y - marbleR,
                width: marbleR * 2,
                height: marbleR * 2
            )
            guard expanded else { return base }
            let nameLen = CGFloat(max(4, min(20, helpers[i].name.count)))
            let tagSpan = nameLen * 7.2 + 44
            let tagRect: CGRect = o.dx >= 0
                ? CGRect(x: center.x - marbleR, y: center.y - 16, width: marbleR + tagSpan, height: 32)
                : CGRect(x: center.x - tagSpan, y: center.y - 16, width: marbleR + tagSpan, height: 32)
            return base.union(tagRect)
        }

        // Keep the currently hovered helper open while the pointer slides onto its tag and ×.
        if let current = currentHoveredID,
           let idx = helpers.firstIndex(where: { $0.id == current }),
           rect(forIndex: idx, expanded: true).contains(mouseLocation) {
            return current
        }

        for i in helpers.indices {
            if rect(forIndex: i, expanded: false).contains(mouseLocation) {
                return helpers[i].id
            }
        }
        return nil
    }

    /// The display the user is working on: the one under the mouse pointer.
    static func screenUnderPointer() -> NSScreen {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
    }

    /// Top-centre of a display, 12 pt below its menu bar / safe area (the panel adds 18 pt of padding).
    static func openOrigin(on visibleFrame: CGRect, size: CGSize) -> CGPoint {
        CGPoint(x: visibleFrame.midX - size.width / 2, y: visibleFrame.maxY - size.height + 18 - 12)
    }

    public func close(to point: CGPoint? = nil) {
        fold(to: point, stopSession: true)
    }

    private func fold(to point: CGPoint?, stopSession: Bool) {
        guard let panel, panel.isVisible else { return }
        if let point { dockPoint = point; dockPointAt = Date() }
        if flight.progress > 0.98 { openOrigin = panel.frame.origin }
        let freshDock = resolvedDock(fresh: true)
        isOpen = false
        dragging = false
        parkedCursor = false
        if stopSession || !controller.isSessionRunning {
            Self.retireComposer(controller)
        } else {
            Self.parkCursor(controller)
        }
        panel.allowKeyFocus = false
        // Crisp landing straight into the Dock dimple without a slow crawl at the end.
        animate(to: 0, response: 0.28, dampingFraction: 0.92, dock: freshDock)
    }

    private static func parkCursor(_ controller: LiveCompanionController) {
        let home = CursorHome.shared
        home.homeGeneration &+= 1
        home.orbVisible = false
        home.orbCenterCG = nil
        home.fadeStart = -.infinity
        home.homing = nil
        home.isHome = true
        controller.overlayEngine.cursorEngine.hide()
    }

    static func retireComposer(_ controller: LiveCompanionController) {
        let draft = controller.promptText
        controller.stopSession()
        controller.promptText = draft
        parkCursor(controller)
        controller.clearOverlay()
        controller.dismissAllWidgets()
    }

    private func animate(to value: CGFloat, response: CGFloat, dampingFraction: CGFloat,
                         dock: (point: CGPoint, edge: DockGeometry.Edge, tile: CGRect?)? = nil) {
        target = value
        // Decided once per flight, so it never switches between flying and fading halfway.
        let activeDock = dock ?? resolvedDock(fresh: false)
        let inPlace = activeDock == nil
        if flight.inPlace != inPlace { flight.inPlace = inPlace }
        if reduceMotion {
            flight.progress = value
            flight.velocity = 0
            layout(using: activeDock)
            finishIfSettled(force: true)
            return
        }
        stiffness = pow(2 * .pi / response, 2)
        damping = 2 * dampingFraction * sqrt(stiffness)
        startDisplayLink()
    }

    private func startDisplayLink() {
        // The panel can leave every display on its way to a hidden Dock. A view link
        // then stops ticking before orderOut, so drive the spring from the display.
        guard displayLink == nil, let screen = panel?.screen ?? NSScreen.main ?? NSScreen.screens.first else { return }
        let link = screen.displayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    @objc private func step(_ link: CADisplayLink) {
        let dt = CGFloat(min(1.0 / 30.0, max(1.0 / 240.0, link.targetTimestamp - link.timestamp)))
        if !dragging {
            // Velocity Verlet on a damped spring.
            var p = flight.progress, v = flight.velocity
            let a0 = -stiffness * (p - target) - damping * v
            p += v * dt + 0.5 * a0 * dt * dt
            let vHalf = v + 0.5 * a0 * dt
            let a1 = -stiffness * (p - target) - damping * vHalf
            v += 0.5 * (a0 + a1) * dt
            flight.progress = p
            flight.velocity = v
        }
        layout()
        finishIfSettled(force: false)
    }

    private func finishIfSettled(force: Bool) {
        guard !dragging else { return }
        let settled: Bool
        if force {
            settled = true
        } else if target == 0 {
            // Land crisply into the Dock dimple once the orb reaches the tile.
            settled = flight.progress <= 0.001 || (abs(flight.progress) < 0.006 && abs(flight.velocity) < 0.06)
        } else {
            settled = abs(flight.velocity) < 0.02 && abs(flight.progress - target) < 0.002
        }
        guard settled else { return }
        flight.progress = target
        flight.velocity = 0
        layout()
        displayLink?.invalidate()
        displayLink = nil
        if target == 0 {
            // Swap the Dock icon back to .home FIRST while the solid orb still covers the dimple,
            // then hide the panel ~40 ms later once the Dock has painted underneath — zero blink, zero fade.
            DockIcon.set(.home)
            let token = closeOrderOutToken &+ 1
            closeOrderOutToken = token
            if reduceMotion || flight.inPlace {
                panel?.orderOut(nil)
                CursorHome.shared.orbVisible = false
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                    guard let self, self.closeOrderOutToken == token, !self.isOpen, self.target == 0 else { return }
                    self.panel?.orderOut(nil)
                    CursorHome.shared.orbVisible = false
                }
            }
        }
    }

    // MARK: Flight path

    /// Where the Dock tile's orb centre is right now, on whichever display and side the Dock sits:
    /// the exact orb centre inside the live AX tile when Accessibility can see it, else a Dock click
    /// from a moment ago. Nil when unknown: then the composer fades in place instead of flying to a guess.
    private func resolvedDock(fresh: Bool) -> (point: CGPoint, edge: DockGeometry.Edge, tile: CGRect?)? {
        let screens = NSScreen.screens.map { (frame: $0.frame, visible: $0.visibleFrame) }
        if let tile = DockTileLocator.tileFrame(fresh: fresh) {
            let edge = DockGeometry.edge(ofTile: tile, screens: screens.map(\.frame))
            return (DockGeometry.orbCenter(inTile: tile, edge: edge), edge, tile)
        }
        if let dockPoint, Date().timeIntervalSince(dockPointAt) < 1.5 {
            let edge = DockGeometry.edgePoint(screens: screens, orientation: DockGeometry.orientationSetting(), pointer: dockPoint).edge
            return (dockPoint, edge, nil)
        }
        return nil
    }

    /// Moves the panel so the orb centre rides a bent path directly out of / into the Dock tile's orb.
    private func layout(using preResolved: (point: CGPoint, edge: DockGeometry.Edge, tile: CGRect?)? = nil) {
        guard let panel else { return }
        let p = flight.progress
        let end = CGPoint(x: openOrigin.x + size.width / 2, y: openOrigin.y + size.height - Self.orbCenterFromTop)
        let dock = preResolved ?? resolvedDock(fresh: false)
        guard !flight.inPlace, let dock else {
            DockIcon.set(dockState)
            panel.setFrameOrigin(CGPoint(x: end.x - size.width / 2, y: end.y - size.height + Self.orbCenterFromTop))
            return
        }
        let start = dock.point
        // Keep the tile empty while the orb is out or landing; finishIfSettled restores .home at landing.
        if target > 0 || p > 0.001 {
            DockIcon.set(dockState)
        }
        if let tile = dock.tile ?? DockTileLocator.tileFrame(fresh: false) {
            let s = DockGeometry.orbStartScale(forTile: tile, orbSize: Self.orbSize)
            if abs(flight.startScale - s) > 0.005 { flight.startScale = s }
        }
        let control = DockGeometry.control(from: start, to: end, edge: dock.edge)
        let u = 1 - p
        let center = CGPoint(
            x: u * u * start.x + 2 * u * p * control.x + p * p * end.x,
            y: u * u * start.y + 2 * u * p * control.y + p * p * end.y
        )
        panel.setFrameOrigin(CGPoint(x: center.x - size.width / 2, y: center.y - size.height + Self.orbCenterFromTop))
    }

    // MARK: Dock tile click

    /// Home while the orb sits in the Dock; out once it leaves; a stop while it is out during a task.
    private var dockState: DockIcon.State {
        guard let panel, panel.isVisible, (isOpen || target > 0 || flight.progress > 0.001) else { return .home }
        return controller.isSessionRunning ? .stop : .out
    }

    @objc private func handleReopen(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        // During a task the tile shows a stop square, and clicking it stops the task.
        if isOpen, dockState == .stop, let panel,
           Self.canResumeFlight(visible: panel.isVisible, frame: panel.frame, displays: NSScreen.screens.map(\.frame)) {
            controller.triggerPhysicalTakeover(reason: .stopButton)
            return
        }
        // The pointer is on our Dock tile when it is clicked; the composer flies from there, and back
        // into it on the next click. A running task keeps going, as with the shortcut.
        if NSApp.isHidden { NSApp.unhide(nil) }
        if isOpen, let panel, panel.isVisible {
            fold(to: NSEvent.mouseLocation, stopSession: false)
        } else {
            open(from: NSEvent.mouseLocation)
        }
    }

    // MARK: Two-finger throw

    private func installSwipeMonitors() {
        if let global = NSEvent.addGlobalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handleScroll(event) }
        }) { swipeMonitors.append(global) }
        if let local = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.handleScroll(event) }
            return event
        }) { swipeMonitors.append(local) }
    }

    private func isOverComposer(_ location: CGPoint) -> Bool {
        guard let panel, panel.isVisible, flight.progress > 0.9 else { return false }
        let f = panel.frame
        return CGRect(x: f.midX - 180, y: f.maxY - 140, width: 360, height: 140).contains(location)
    }

    private func isOverDockTile(_ location: CGPoint) -> Bool {
        if let tile = DockTileLocator.tileFrame() { return tile.insetBy(dx: -6, dy: -6).contains(location) }
        guard Date().timeIntervalSince(dockPointAt) < 30 else { return false }
        guard let dockPoint else { return false }
        return CGRect(x: dockPoint.x - 34, y: dockPoint.y - 34, width: 68, height: 68).contains(location)
    }

    private func handleScroll(_ event: NSEvent) {
        guard event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty, !reduceMotion else { return }
        // Positive when the fingers move up the trackpad, regardless of natural scrolling.
        let fingerUp = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY

        if event.phase.contains(.began) {
            let location = NSEvent.mouseLocation
            guard isOverDockTile(location) || isOverComposer(location) else { return }
            if panel?.isVisible == false {
                flight.progress = 0
                panel?.orderFrontRegardless()
            }
            if flight.progress > 0.98, let panel { openOrigin = panel.frame.origin }
            dragging = true
            dragStartProgress = flight.progress
            dragDistance = 0
            lastScrollTime = event.timestamp
            startDisplayLink()
            return
        }
        guard dragging else { return }

        if event.phase.contains(.changed) {
            dragDistance += fingerUp
            let raw = dragStartProgress + dragDistance / pullTravel
            // Rubber-band past either end.
            let p = raw > 1 ? 1 + (raw - 1) * 0.25 : raw < 0 ? raw * 0.25 : raw
            let dt = max(1.0 / 240.0, event.timestamp - lastScrollTime)
            let instant = (p - flight.progress) / CGFloat(dt)
            flight.velocity = flight.velocity * 0.6 + instant * 0.4
            flight.progress = p
            lastScrollTime = event.timestamp
        } else if event.phase.contains(.ended) || event.phase.contains(.cancelled) {
            dragging = false
            // Project where the throw would glide, then commit to the nearer end.
            let projected = flight.progress + flight.velocity * 0.18
            if projected > 0.5 {
                isOpen = true
                CursorHome.shared.orbVisible = true
                panel?.allowKeyFocus = true
                animate(to: 1, response: 0.42, dampingFraction: 0.78)
            } else {
                hide()
            }
        }
    }
}

/// The composer panel never steals focus, so its first click must act immediately
/// (Stop in particular) instead of only making the panel key.
public final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
