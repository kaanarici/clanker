import AppKit
import ComputahLiveCore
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

private struct ComposerMenuAnchor<Items: View>: NSViewRepresentable {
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
    private let capsuleCenterFromTop: CGFloat = 18 + 29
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
                guard let self, let panel = self.panel else { return }
                let mouse = NSEvent.mouseLocation
                let over = panel.isVisible && Self.hoverZone(panelFrame: panel.frame).contains(mouse)
                if self.flight.hovering != over { self.flight.hovering = over }
                let helperHover: String? = {
                    guard panel.isVisible,
                          self.flight.progress > 0.9,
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
        let orb = CGPoint(x: frame.midX, y: frame.maxY - 47)
        return visible && displays.contains { $0.contains(orb) }
    }

    public func open(from point: CGPoint?) {
        guard let panel else { return }
        if let point { dockPoint = point; dockPointAt = Date() }
        dragging = false
        CursorHome.shared.orbVisible = true
        if !Self.canResumeFlight(visible: panel.isVisible, frame: panel.frame, displays: NSScreen.screens.map(\.frame)) {
            displayLink?.invalidate()
            displayLink = nil
            // Summoned from hidden: open on the display under the user's pointer.
            openOrigin = Self.openOrigin(on: Self.screenUnderPointer().visibleFrame, size: size)
            flight.progress = 0
            flight.velocity = 0
            // A display link tied to an offscreen Dock tile can stay suspended.
            panel.setFrameOrigin(openOrigin)
            panel.orderFrontRegardless()
        }
        isOpen = true
        panel.allowKeyFocus = true
        // Out of the Dock it pops just clear of the tile and hangs there for a beat, then launches.
        if flight.progress < 0.02, resolvedDock != nil, !reduceMotion {
            animate(to: Self.popOut, response: 0.16, dampingFraction: 0.9)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12) { [weak self] in
                guard let self, self.isOpen, self.target == Self.popOut, !self.dragging else { return }
                self.animate(to: 1, response: 0.42, dampingFraction: 0.82)
            }
        } else {
            animate(to: 1, response: 0.42, dampingFraction: 0.82)
        }
    }

    /// How far along the path the orb pops before it launches: just clear of the Dock tile.
    static let popOut: CGFloat = 0.08

    /// Keeps the cursor's home (the orb's centre, in global CG points) current. Before the first task
    /// the cursor is parked there, invisible, so its first flight starts from the orb.
    private func updateOrbHome(_ panel: NSPanel) {
        guard isOpen, panel.isVisible, flight.progress > 0.98 else { CursorHome.shared.orbCenterCG = nil; return }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let center = CGPoint(x: panel.frame.midX, y: primaryHeight - (panel.frame.maxY - 18 - 29))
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
        let orbCenter = CGPoint(x: f.midX, y: f.maxY - 18 - 29)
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
        isOpen = false
        dragging = false
        parkedCursor = false
        if stopSession || !controller.isSessionRunning {
            Self.retireComposer(controller)
        } else {
            Self.parkCursor(controller)
        }
        panel.allowKeyFocus = false
        animate(to: 0, response: 0.3, dampingFraction: 1.0)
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

    private func animate(to value: CGFloat, response: CGFloat, dampingFraction: CGFloat) {
        target = value
        // Decided once per flight, so it never switches between flying and fading halfway.
        let inPlace = resolvedDock == nil
        if flight.inPlace != inPlace { flight.inPlace = inPlace }
        if reduceMotion {
            flight.progress = value
            flight.velocity = 0
            layout()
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
        let settled = force || (abs(flight.velocity) < 0.02 && abs(flight.progress - target) < 0.002)
        guard settled else { return }
        flight.progress = target
        flight.velocity = 0
        layout()
        displayLink?.invalidate()
        displayLink = nil
        if target == 0 {
            panel?.orderOut(nil)
            DockIcon.set(.home)
        }
    }

    // MARK: Flight path

    /// Where the Dock tile is right now, on whichever display and side the Dock sits:
    /// the tile itself when Accessibility can see it, else a Dock click from a moment ago, else
    /// the middle of the Dock's edge worked out from the screens.
    /// Where the Dock tile is right now, on whichever display and side the Dock sits: the tile when
    /// Accessibility can see it (or where it last was), or a Dock click from a moment ago. Nil when
    /// unknown: then the composer fades in place instead of flying to a guess.
    private var resolvedDock: (point: CGPoint, edge: DockGeometry.Edge)? {
        let screens = NSScreen.screens.map { (frame: $0.frame, visible: $0.visibleFrame) }
        if let tile = DockTileLocator.tileFrame() {
            return (CGPoint(x: tile.midX, y: tile.midY), DockGeometry.edge(ofTile: tile, screens: screens.map(\.frame)))
        }
        if let dockPoint, Date().timeIntervalSince(dockPointAt) < 1.5 {
            return (dockPoint, DockGeometry.edgePoint(screens: screens, orientation: DockGeometry.orientationSetting(), pointer: dockPoint).edge)
        }
        return nil
    }

    /// Moves the panel so the capsule centre rides a bent path out of the Dock tile: it leaves
    /// straight out of the Dock's edge (up, or sideways for a side Dock), then curves to its spot.
    private func layout() {
        guard let panel else { return }
        let p = flight.progress
        let end = CGPoint(x: openOrigin.x + size.width / 2, y: openOrigin.y + size.height - capsuleCenterFromTop)
        guard !flight.inPlace, let dock = resolvedDock else {
            DockIcon.set(dockState)
            panel.setFrameOrigin(CGPoint(x: end.x - size.width / 2, y: end.y - size.height + capsuleCenterFromTop))
            return
        }
        let start = dock.point
        // The orb is out of the icon as soon as it leaves; the tile shows its empty hollow until it lands.
        DockIcon.set(dockState)
        if let tile = DockTileLocator.tileFrame() {
            let s = tile.width * EmptyDockIconArt.orbFraction / 58
            if abs(flight.startScale - s) > 0.01 { flight.startScale = s }
        }
        let control = DockGeometry.control(from: start, to: end, edge: dock.edge)
        let u = 1 - p
        let center = CGPoint(
            x: u * u * start.x + 2 * u * p * control.x + p * p * end.x,
            y: u * u * start.y + 2 * u * p * control.y + p * p * end.y
        )
        panel.setFrameOrigin(CGPoint(x: center.x - size.width / 2, y: center.y - size.height + capsuleCenterFromTop))
    }

    // MARK: Dock tile click

    /// Home while the orb sits in the Dock; out once it leaves; a stop while it is out during a task.
    private var dockState: DockIcon.State {
        guard let panel, panel.isVisible, flight.progress > 0.01 else { return .home }
        return controller.isSessionRunning ? .stop : .out
    }

    @objc private func handleReopen(_ event: NSAppleEventDescriptor, withReply reply: NSAppleEventDescriptor) {
        // During a task the tile shows a stop square, and clicking it stops the task.
        if isOpen, dockState == .stop, let panel,
           Self.canResumeFlight(visible: panel.isVisible, frame: panel.frame, displays: NSScreen.screens.map(\.frame)) {
            controller.triggerPhysicalTakeover(reason: .stopButton)
            return
        }
        // The pointer is on our Dock tile when it is clicked; the composer flies from there.
        if NSApp.isHidden { NSApp.unhide(nil) }
        open(from: NSEvent.mouseLocation)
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

/// Which edge the Dock is on and where the composer flies to, for any display arrangement.
/// All rects in AppKit global coordinates (origin bottom-left of the primary display).
enum DockGeometry {
    enum Edge: Equatable { case bottom, left, right }

    /// The Dock's side from its settings ("bottom", "left", "right").
    static func orientationSetting() -> Edge {
        switch UserDefaults(suiteName: "com.apple.dock")?.string(forKey: "orientation") {
        case "left": return .left
        case "right": return .right
        default: return .bottom
        }
    }

    /// The edge of its display nearest to the tile.
    static func edge(ofTile tile: CGRect, screens: [CGRect]) -> Edge {
        let c = CGPoint(x: tile.midX, y: tile.midY)
        guard let screen = screens.first(where: { $0.contains(c) })
                ?? screens.min(by: { distance(c, $0) < distance(c, $1) }) else { return .bottom }
        let d: [(Edge, CGFloat)] = [(.bottom, c.y - screen.minY), (.left, c.x - screen.minX), (.right, screen.maxX - c.x)]
        return d.min { $0.1 < $1.1 }!.0
    }

    /// Without the tile: the middle of the Dock's edge on the display that holds it (the one whose
    /// usable area is inset on that side), or the pointer's display when the Dock hides itself.
    static func edgePoint(screens: [(frame: CGRect, visible: CGRect)], orientation: Edge, pointer: CGPoint) -> (point: CGPoint, edge: Edge) {
        func inset(_ s: (frame: CGRect, visible: CGRect)) -> CGFloat {
            switch orientation {
            case .bottom: return s.visible.minY - s.frame.minY
            case .left: return s.visible.minX - s.frame.minX
            case .right: return s.frame.maxX - s.visible.maxX
            }
        }
        let holder = screens.filter { inset($0) > 8 }.max { inset($0) < inset($1) }
            ?? screens.first { $0.frame.contains(pointer) } ?? screens.first
        guard let s = holder else { return (.zero, orientation) }
        let depth = max(inset(s), 8) / 2
        switch orientation {
        case .bottom: return (CGPoint(x: s.frame.midX, y: s.frame.minY + depth), .bottom)
        case .left: return (CGPoint(x: s.frame.minX + depth, y: s.frame.midY), .left)
        case .right: return (CGPoint(x: s.frame.maxX - depth, y: s.frame.midY), .right)
        }
    }

    /// The bend of the flight: out of the Dock's edge first, then across.
    static func control(from start: CGPoint, to end: CGPoint, edge: Edge) -> CGPoint {
        switch edge {
        // A gentle lean, not a hook: it leaves out of the Dock's edge and heads almost straight for its spot.
        case .bottom: return CGPoint(x: start.x + (end.x - start.x) * 0.3, y: start.y + (end.y - start.y) * 0.6)
        case .left, .right: return CGPoint(x: start.x + (end.x - start.x) * 0.6, y: start.y + (end.y - start.y) * 0.3)
        }
    }

    private static func distance(_ p: CGPoint, _ r: CGRect) -> CGFloat {
        hypot(max(r.minX - p.x, 0, p.x - r.maxX), max(r.minY - p.y, 0, p.y - r.maxY))
    }
}

/// Finds this app's Dock tile through the Dock's accessibility tree (needs Accessibility).
@MainActor
enum DockTileLocator {
    private static var cached: (frame: CGRect, at: Date)?

    static func tileFrame() -> CGRect? {
        // Short cache: the Dock can move to another display or side at any time.
        if let cached, Date().timeIntervalSince(cached.at) < 0.5 { return cached.frame }
        // A lookup can fail while the Dock is busy (for instance redrawing our icon); then the last
        // place the tile was found still holds, as long as it is on a display.
        let fallback = lastGood.flatMap { f in NSScreen.screens.contains { $0.frame.intersects(f) } ? f : nil }
        guard AXIsProcessTrusted(),
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first,
              let name = NSRunningApplication.current.localizedName
        else { return fallback }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        for list in children(of: app) {
            for item in children(of: list) where string(item, kAXTitleAttribute) == name {
                guard let position = point(item, kAXPositionAttribute), let size = sizeValue(item) else { continue }
                // AX uses top-left global coordinates; convert to AppKit's bottom-left space.
                let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
                let frame = CGRect(x: position.x, y: primaryHeight - position.y - size.height, width: size.width, height: size.height)
                cached = (frame, Date())
                lastGood = frame
                return frame
            }
        }
        return fallback
    }
    private static var lastGood: CGRect?

    private static func children(of element: AXUIElement) -> [AXUIElement] {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXChildrenAttribute as CFString, &value) == .success else { return [] }
        return value as? [AXUIElement] ?? []
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func point(_ element: AXUIElement, _ attribute: String) -> CGPoint? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var p = CGPoint.zero
        return AXValueGetValue(value as! AXValue, .cgPoint, &p) ? p : nil
    }

    private static func sizeValue(_ element: AXUIElement) -> CGSize? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else { return nil }
        var s = CGSize.zero
        return AXValueGetValue(value as! AXValue, .cgSize, &s) ? s : nil
    }
}

// MARK: - Composer Dock (glass capsule, status pill, listening lens)

public struct ComposerDockView: View {
    /// Asks the composer to expand and put the caret in its field.
    static let focusRequest = Notification.Name("ComputahLive.composer.focus")
    /// Opens (object `true`) or folds away (`false`) the expanded editor.
    static let editorRequest = Notification.Name("ComputahLive.composer.editor")

    @ObservedObject public var controller: LiveCompanionController
    @State private var isEditingPrompt: Bool
    @State private var showSettingsPopover = false
    @State private var modeWhileSettings: Mode?
    @ObservedObject private var cursorHome = CursorHome.shared
    @FocusState private var fieldFocused: Bool
    @State private var dismissedIssue: LiveIssue?
    @State private var speakingHeld = false
    @State private var speakToken = 0
    @State private var barHeight: CGFloat = 0
    /// The expanded editor: the bar's own glass opened up into a card.
    @State private var editing = false
    @State private var editorMounted = false
    /// Which words show inside the glass. They hand over in turn, never overlapping: the old ones are gone
    /// before the new ones arrive.
    @State private var showsBarWords = true
    @State private var showsEditorWords = false
    @Namespace private var glassNS
    @ObservedObject private var flight: ComposerFlight
    @Environment(\.renderingSnapshotPNG) private var renderingSnapshotPNG
    public var isStaticSnapshot: Bool
    public var onRequestFocus: ((Bool) -> Void)?
    public var onOpenPracticeStudio: (() -> Void)?
    public var onHide: (() -> Void)?
    private let onClose: (() -> Void)?
    /// Design captures only: stand-in helpers (and one hovered) without running real helper sessions.
    var previewHelpers: [HelperSummary]?
    var previewHover: String?
    private var helpers: [HelperSummary] { previewHelpers ?? controller.activeHelpers }

    /// Expanded: the glass capsule (plus a working pill while a task runs).
    /// Docked: the capsule folds into the lens orb over a pill with the task and Stop.
    /// Listening: the same orb-and-pill form, reading "Listening".
    private enum Mode: Equatable { case expanded, docked, listening }

    @Environment(\.colorScheme) private var colorScheme
    /// Light mode gets a softer, lighter cyan halo; dark mode the deeper accent blue.
    private var haloColor: Color {
        colorScheme == .light ? Color(red: 0.42, green: 0.78, blue: 1.0) : LiveVisualTokens.focusHalo
    }

    public init(
        controller: LiveCompanionController,
        initialEditing: Bool = false,
        isStaticSnapshot: Bool = false,
        flight: ComposerFlight = ComposerFlight(),
        onRequestFocus: ((Bool) -> Void)? = nil,
        onOpenPracticeStudio: (() -> Void)? = nil,
        onHide: (() -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.controller = controller
        self._isEditingPrompt = State(initialValue: initialEditing)
        self.isStaticSnapshot = isStaticSnapshot
        self._flight = ObservedObject(wrappedValue: flight)
        self.onRequestFocus = onRequestFocus
        self.onOpenPracticeStudio = onOpenPracticeStudio
        self.onHide = onHide
        self.onClose = onClose ?? onHide
    }

    private var mode: Mode {
        // While Settings is open the composer holds still, so clicking a control can't fold it away.
        if let held = modeWhileSettings { return held }
        // Talking into a focused composer keeps the capsule (with live bars); otherwise voice folds into the orb.
        if controller.voiceState == .listening && !isEditingPrompt || controller.isCompactVoiceMode && !controller.isSessionRunning { return .listening }
        if controller.isCompactVoiceMode || controller.isSessionRunning && !isEditingPrompt { return .docked }
        return .expanded
    }

    private var motion: Animation? { controller.effectiveReduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.72) }

    public var body: some View {
        VStack(spacing: 12) {
            // No glass container: the shell morphs on its own, and the orb must stay a separate
            // piece of glass in front of the pill rather than fusing with it.
            Group {
                VStack(spacing: mode == .expanded ? 6 : -6) {
                    // The orb is always the orb: it flies out of the Dock, lands, and stays. The pill, or
                    // the field while typing, slides out from under it.
                    // Helpers rest beside it as marbles: an overlay, so the orb never moves off the pill's centre.
                    morphingShell
                        .overlay {
                            TeammateMarbles(
                                helpers: helpers,
                                animated: !isStaticSnapshot && !controller.effectiveReduceMotion,
                                externalHover: flight.hoveredHelperID,
                                useExternalHover: flight.pollsMarbleHover && previewHover == nil,
                                initialHover: previewHover
                            ) { id in
                                controller.stopHelper(id: id)
                            }
                        }
                        // Out of the Dock the orb leaves at the icon's size and swells to full size at once,
                        // then flies at full size, overshooting a touch as the flight spring settles.
                        .scaleEffect(orbFlightScale, anchor: .center)
                        .zIndex(1)
                    if mode == .expanded {
                        composerCapsule
                            .modifier(Emerge(scale: 0.7 + 0.3 * pillArrival, blur: 6 * (1 - pillArrival),
                                             offsetY: -14 * (1 - pillArrival), anchor: .top, opacity: Double(pillArrival)))
                            .transition(.asymmetric(
                                insertion: .modifier(active: Emerge(scale: 0.85, blur: 6, offsetY: -14, anchor: .top), identity: Emerge.identity)
                                    .animation(.spring(response: 0.42, dampingFraction: 0.8)),
                                removal: .modifier(active: Emerge(scale: 0.9, blur: 6, offsetY: -10, anchor: .top), identity: Emerge.identity)
                                    .animation(.easeIn(duration: 0.12))
                            ))
                        if controller.isSessionRunning && flight.progress > 0.9 { statusPill }
                    } else {
                        dockedPill
                            // Only once the orb has arrived does the pill slide out from under it;
                            // closing, it tucks away first and the orb flies back alone.
                            .modifier(Emerge(scale: 0.7 + 0.3 * pillArrival, blur: 6 * (1 - pillArrival),
                                             offsetY: -14 * (1 - pillArrival), anchor: .top, opacity: Double(pillArrival)))
                            // The pill slides out from under the orb a beat later, coming into focus.
                            .transition(.asymmetric(
                                insertion: .modifier(active: Emerge(scale: 0.85, blur: 6, offsetY: -14, anchor: .top), identity: Emerge.identity)
                                    .animation(.spring(response: 0.42, dampingFraction: 0.8).delay(0.1)),
                                removal: .modifier(active: Emerge(scale: 0.9, blur: 6, offsetY: -10, anchor: .top), identity: Emerge.identity)
                                    .animation(.easeIn(duration: 0.12))
                            ))
                    }
                }
            }
            // A whisper of motion blur at top speed; the orb stays crisp enough to read as the orb.
            .blur(radius: min(1.5, abs(flight.velocity) * 0.25))
            .opacity(flight.inPlace ? Double(min(1, max(0, flight.progress))) : Double(min(1, max(0, flight.progress) / 0.03)))
            // The AppKit menu anchor has no pixels and cannot be rendered by ImageRenderer.
            .background { if !renderingSnapshotPNG { menuAnchor } }

            if let issue = shownIssue, flight.progress > 0.9, !flight.onboardingVisible {
                IssueBanner(issue: issue, perform: { action in
                    switch action {
                    case .openScreenRecordingSettings: PermissionKind.screen.request()
                    case .openAccessibilitySettings: PermissionKind.accessibility.request()
                    case .openMicrophoneSettings: PermissionKind.microphone.request()
                    case .openSpeechSettings: PermissionKind.speech.request()
                    default: controller.perform(action)
                    }
                }, dismiss: { dismissedIssue = issue })
                    .transition(.opacity)
            }

            if let review = controller.pendingReview {
                ActionReviewCardView(
                    review: review,
                    onApprove: { controller.approvePendingReview() },
                    onCancel: { controller.denyPendingReview() }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            Spacer(minLength: 0)
        }
        .padding(.top, 18)
        .frame(width: ComposerPanelController.panelSize.width - 28)
        // Settings hangs from a fixed spot under the composer that never morphs, blurs or moves.
        .overlay(alignment: .top) {
            Color.clear
                .frame(width: 58, height: 58)
                .padding(.top, 18)
                .allowsHitTesting(false)
                .popover(isPresented: $showSettingsPopover, arrowEdge: .bottom) {
                    SettingsPopover(controller: controller)
                }
        }
        // The orb never leaves the composer now, so the cursor always has its home to rest in.
        .onAppear { if !isStaticSnapshot { cursorHome.orbVisible = true } }
        // A request that couldn't be sent comes back to the field, ready to edit and send again.
        .onChange(of: controller.unsentText) { _, text in
            guard let text, !text.isEmpty else { return }
            controller.promptText = text
            expand()
        }
        .onReceive(NotificationCenter.default.publisher(for: .liveIssueOpenSpendLimit)) { _ in showSettingsPopover = true }
        .onReceive(NotificationCenter.default.publisher(for: Self.focusRequest)) { _ in expand() }
        .onReceive(NotificationCenter.default.publisher(for: Self.editorRequest)) { note in
            (note.object as? Bool) == false ? closeEditor() : openEditor()
        }
        .onChange(of: controller.isSessionRunning) { _, running in if running { taskStarted() } }
        .onChange(of: controller.isUserSpeaking) { _, speaking in holdSpeaking(speaking) }
        // A big paste goes straight to the expanded editor, where there's room to read it.
        .onChange(of: controller.promptText) { old, new in
            if new.count - old.count > 160, isEditingPrompt, !editing { openEditor() }
        }
        .animation(controller.effectiveReduceMotion ? nil : .easeOut(duration: 0.15), value: shownIssue)
        .onChange(of: showSettingsPopover) { _, open in
            modeWhileSettings = open ? mode : nil
            if open { onRequestFocus?(true) }
        }
        .environment(\.liveStaticRender, isStaticSnapshot)
        .animation(motion, value: mode)
        // At the top, so the pill's centring animates with its width: both ends move together around the orb.
        .animation(pillMotion, value: pillContent.motionKey)
        .animation(pillMotion, value: controller.voiceState)
        .animation(pillMotion, value: flight.hovering)
        .animation(pillMotion, value: composerWidth)
        // Wrapping onto a new line grows the glass on the same calm spring instead of snapping.
        .animation(isEditingPrompt ? pillMotion : nil, value: controller.promptText)
        .animation(motion, value: controller.isSessionRunning)
        .animation(motion, value: controller.pendingReview?.id)
    }

    private func expand() {
        controller.isCompactVoiceMode = false
        isEditingPrompt = true
        onRequestFocus?(true)
        fieldFocused = true
    }

    // MARK: Morphing shell (orb <-> capsule)

    /// The composer and the orb are the same glass. Folding, it narrows and lifts into a circle while
    /// the field, bars and Stop blur out and the orb's light blurs in; unfolding is the reverse,
    /// with a little overshoot as the capsule reaches full width. In Dock flight the open capsule
    /// also resizes from a small blob.
    private var isOpen: Bool { mode == .expanded }

    /// Orb size along the Dock flight: the icon's orb at the tile, swelling to full size in the first
    /// stretch out of the Dock so it travels at full size, a few percent over on the spring's overshoot.
    /// Flying home it keeps full size until the last stretch, then shrinks into the icon's well.
    private var orbFlightScale: CGFloat {
        if flight.inPlace { return 0.9 + 0.1 * min(1, max(0, flight.progress)) }
        return Self.orbScale(progress: flight.progress, startScale: flight.startScale)
    }

    static func orbScale(progress p: CGFloat, startScale s0: CGFloat) -> CGFloat {
        let g = min(1, max(0, p / 0.22))
        let swell = 1 - pow(1 - g, 3)
        return (s0 + (1 - s0) * swell) * (1 + min(0.06, max(0, p - 1)))
    }

    /// 0 for most of the flight, then eases to 1 while the orb is still slowing into its spot, so the
    /// pill or field grows out from under it as it arrives rather than after.
    private var pillArrival: CGFloat {
        let t = min(1, max(0, (flight.progress - 0.68) / 0.32))
        return t * t * (3 - 2 * t)
    }


    /// The focus ring: shown only while the field really has the keyboard.
    private var menuAnchor: some View {
        ComposerMenuAnchor {
            Button("Settings…") { showSettingsPopover = true }
            Button("Clear Drawings") { controller.clearOverlay() }
            Toggle("Guide Only (No Clicks)", isOn: $controller.preferences.guideOnly)
                .disabled(controller.preferences.readOnlyGuidanceOnly)
            Button("Permissions…") { NotificationCenter.default.post(name: PermissionsWindowController.openRequest, object: nil) }
            Button("Practice Studio") { onOpenPracticeStudio?() }
            ShowInRecordingsToggle()
            Button("Model & API Key…") { NotificationCenter.default.post(name: OnboardingWindowController.apiKeyRequest, object: nil) }
            Button("Set Up Again…") { NotificationCenter.default.post(name: OnboardingWindowController.openRequest, object: nil) }
            if let onHide { Button("Hide Composer", action: onHide) }
            Button(controller.isCompactVoiceMode ? "Show Composer" : "Fold to Orb") {
                controller.isCompactVoiceMode.toggle()
            }
        }
    }

    private var showsHalo: Bool { isOpen && !editorMounted && (isStaticSnapshot ? isEditingPrompt : fieldFocused) }

    /// The field, as its own capsule of glass that slides out from under the orb while typing.
    /// A few words in, the field widens; a longer request wraps onto more lines, the ends staying round.
    private var composerWidth: CGFloat {
        let text = controller.promptText
        return text.split(whereSeparator: \.isWhitespace).count > 2 || text.count > 18 ? 420 : 320
    }


    /// Three lines is a lot for the bar: offer the expanded editor, in the right-hand column above the mic.
    private var offersEditor: Bool { barHeight >= 80 && !editing }

    private var composerShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: editing ? ExpandedComposerView.cornerRadius : 22, style: .continuous)
    }

    /// The bar's first line sits 12pt down (row and field padding); the editor centres its first line on its
    /// 32pt corner control. This lines the two up so the words stay put as the bar opens.
    private static let editorLineShift: CGFloat = 12 + 9.5 - (ExpandedComposerView.textTop + MarkdownTheme.lineHeight / 2)

    /// One piece of glass that is the bar and, opened up, the expanded editor. It never leaves or comes
    /// back: the same glass resizes (top edge fixed, widening evenly) and rounds its corners, while the
    /// bar's words crossfade into the editor's in the same place. Nothing is recreated, so nothing flashes.
    private var composerCapsule: some View {
        composerContents
            .frame(width: editing ? ExpandedComposerView.size.width : composerWidth,
                   height: editing ? ExpandedComposerView.size.height : nil, alignment: .topLeading)
            .frame(minHeight: 44)
            .opacity(showsBarWords ? 1 : 0)
            .overlay(alignment: .topLeading) {
                if editorMounted {
                    ExpandedComposerView(text: $controller.promptText, onSend: {
                        controller.submitOrSteerPrompt()
                        closeEditor()
                    }, onCollapse: closeEditor, chrome: false)
                    .frame(width: ExpandedComposerView.size.width, height: ExpandedComposerView.size.height)
                    .offset(y: editing ? 0 : Self.editorLineShift)
                    .opacity(showsEditorWords ? 1 : 0)
                    .allowsHitTesting(editing)
                }
            }
            // Above the mic, on the centre of the field's top round end: the same column, the same circle.
            .overlay(alignment: .topTrailing) {
                if offersEditor {
                    Button(action: openEditor) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Color.primary.opacity(0.7))
                            .frame(width: 28, height: 32)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Expand")
                    .accessibilityLabel("Expand the composer")
                    .padding(.top, 6)
                    .padding(.trailing, 8)
                    .transition(.blurReplace)
                }
            }
            // Text never shows outside the glass, even while the glass is still catching up.
            .clipShape(composerShape)
            .liveGlass(composerShape, interactive: true, id: "composer", in: glassNS)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { if !editing { barHeight = $0 } }
            .background { shellHalo }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Composer")
            .hoverClose(enabled: onClose != nil, hovering: flight.hovering) { onClose?() }
    }

    private var editorMotion: Animation {
        controller.effectiveReduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.46, dampingFraction: 0.9)
    }

    private func openEditor() {
        guard !editing else { return }
        editorMounted = true
        onRequestFocus?(true)
        let still = controller.effectiveReduceMotion
        withAnimation(editorMotion) { editing = true }
        withAnimation(.easeOut(duration: still ? 0.2 : 0.07)) { showsBarWords = false }
        withAnimation(.easeOut(duration: 0.2).delay(still ? 0 : 0.05)) { showsEditorWords = true }
    }

    /// Folds back into the bar. The caret moves to the bar first, at the end of the text (never selecting
    /// it all), so the bar is already laid out as it will be when the glass reaches it.
    private func closeEditor() {
        guard editing else { return }
        if !controller.promptText.isEmpty {
            fieldFocused = true
            DispatchQueue.main.async {
                let panel = NSApp.windows.first { $0 is NonActivatingComposerPanel && $0.isKeyWindow }
                if let field = panel?.firstResponder as? NSTextView {
                    field.setSelectedRange(NSRange(location: (field.string as NSString).length, length: 0))
                }
            }
        }
        let still = controller.effectiveReduceMotion
        withAnimation(.easeIn(duration: still ? 0.2 : 0.07)) { showsEditorWords = false }
        withAnimation(.easeOut(duration: 0.2).delay(still ? 0 : 0.05)) { showsBarWords = true }
        withAnimation(editorMotion) { editing = false } completion: {
            // The focus ring comes back softly once the glass is a bar again.
            withAnimation(.easeOut(duration: 0.15)) { editorMounted = false }
        }
    }


    private var shellOrbLayer: some View {
        LuminousVoiceOrbView(
            voiceLevel: mode == .listening ? max(controller.voiceLevel, 0.25) : 0.1,
            isListening: mode == .listening,
            phase: 0.8,
            size: 58,
            animated: !isStaticSnapshot && !controller.effectiveReduceMotion,
            bare: true
        )
        // The agent cursor rests inside the orb; the orb swells a little as it leaves or lands.
        // The cursor rests on the orb like a sheet on glass, its shadow falling on the surface.
        .overlay { ResidentCursorMark(orbSize: 58, animated: !isStaticSnapshot && !controller.effectiveReduceMotion) }
        .keyframeAnimator(initialValue: 1.0, trigger: cursorHome.isHome) { [still = controller.effectiveReduceMotion] orb, scale in
            orb.scaleEffect(still ? 1 : scale)
        } keyframes: { _ in
            SpringKeyframe(1.1, duration: 0.14, spring: .snappy)
            SpringKeyframe(1.0, duration: 0.4, spring: .bouncy)
        }
        .saturation(muted ? 0.25 : 1)
        .opacity(muted ? 0.75 : 1)
    }

    private var shellHalo: some View {
        RoundedRectangle(cornerRadius: (editing ? ExpandedComposerView.cornerRadius : 22) + 3, style: .continuous)
            .strokeBorder(haloColor.opacity(0.8), lineWidth: 2)
            .padding(-3)
            .shadow(color: haloColor.opacity(0.35), radius: 4)
            .opacity(showsHalo ? 1 : 0)
            .scaleEffect(showsHalo ? 1 : 0.97)
    }

    /// The orb: one piece of glass that flies out of the Dock and stays. Tapping it opens the field.
    private var morphingShell: some View {
        shellOrbLayer
            .frame(width: 58, height: 58)
            .clipShape(Circle())
            .contentShape(Circle())
            .gesture(TapGesture().onEnded { expand() })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Computah")
            .accessibilityHint("Opens the composer")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { expand() }
            .liveGlass(Circle(), interactive: true, id: "orb", in: glassNS)
    }

    private var composerContents: some View {
        HStack(alignment: .bottom, spacing: 12) {
            promptField
            micButton
            if controller.isSessionRunning {
                LiveStopButton(diameter: 32) { controller.triggerPhysicalTakeover(reason: .stopButton) }
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
            }
        }
        .padding(.leading, 20)
        // The last control sits on the centre of the field's round end, whichever one it is.
        .padding(.trailing, controller.isSessionRunning ? 6 : 8)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private var promptField: some View {
        let placeholder = "Ask Computah"
        if isStaticSnapshot {
            HStack(spacing: 1) {
                if isEditingPrompt {
                    Capsule().fill(LiveVisualTokens.accent).frame(width: 2, height: 19)
                }
                Text(controller.promptText.isEmpty ? placeholder : controller.promptText)
                    .foregroundStyle(controller.promptText.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.primary))
                Spacer(minLength: 0)
            }
            .font(.system(size: 16))
            .lineLimit(1...4)
            .padding(.vertical, 6)
        } else {
            // Return still sends; Option-Return starts a new line.
            TextField("", text: $controller.promptText, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .padding(.vertical, 6)
                .background(alignment: .leading) {
                    if controller.promptText.isEmpty {
                        Text(placeholder).foregroundStyle(.secondary).allowsHitTesting(false)
                    }
                }
                // The placeholder goes with the first keystroke, never lingering as a ghost.
                .transaction { $0.animation = nil }
                .font(.system(size: 16))
                .foregroundStyle(.primary)
                .tint(LiveVisualTokens.accent)
                .focused($fieldFocused)
                .accessibilityLabel("Ask Computah")
                .accessibilityHint("Type a request and press Return")
                .onAppear { if isEditingPrompt && controller.promptText.isEmpty { fieldFocused = true } }
                .onChange(of: fieldFocused) { _, focused in
                    // Clicking into Settings moves focus to the popover; that must not fold the composer.
                    if !focused && showSettingsPopover { return }
                    isEditingPrompt = focused
                    onRequestFocus?(focused)
                }
                .onSubmit {
                    controller.submitOrSteerPrompt()
                    fieldFocused = false
                }
                // Esc leaves the field and hands the keyboard back to the app you were in.
                .onExitCommand {
                    fieldFocused = false
                    NSWorkspace.shared.frontmostApplication.map { if $0 != .current { $0.activate() } }
                }
                // Clicking into another app takes the keyboard away; the ring goes with it.
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
                    guard note.object is NonActivatingComposerPanel, !showSettingsPopover else { return }
                    fieldFocused = false
                }
        }
    }

    private var micButton: some View {
        Button { controller.toggleVoice() } label: {
            Image(systemName: controller.voiceState == .muted ? "mic.slash" : controller.voiceState == .listening ? "mic.fill" : "mic")
                .font(.system(size: 18, weight: .light))
                .foregroundStyle(controller.voiceState == .listening ? AnyShapeStyle(LiveVisualTokens.accent) : AnyShapeStyle(.primary))
                .contentTransition(.symbolEffect(.replace))
            // As tall as Stop, so it shares the round end's centre on the last line of text.
            .frame(width: 28, height: 32)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(controller.voiceState == .listening ? "Stop talking" : "Talk")
        .accessibilityLabel(controller.voiceState == .listening ? "Stop voice" : "Start voice")
    }

    // MARK: Pills

    private var pillContent: PillContent {
        StatusLine.content(
            listening: controller.voiceState == .listening,
            muted: controller.voiceState == .muted,
            speaking: controller.isUserSpeaking || speakingHeld,
            running: controller.isSessionRunning,
            taskLabel: controller.taskLabel,
            liveTranscript: controller.liveTranscript,
        )
    }

    private var pillText: String { StatusLine.text(pillContent) }

    /// No bounce: the glass glides to its new width and settles.
    private var pillMotion: Animation {
        controller.effectiveReduceMotion ? .easeOut(duration: 0.18) : .spring(response: 0.5, dampingFraction: 0.9)
    }

    private func pillLabel(fontSize: CGFloat) -> some View {
        PillLabel(
            content: pillContent,
            fontSize: fontSize,
            shimmer: controller.isSessionRunning && !muted,
            reduceMotion: controller.effectiveReduceMotion,
            animated: !isStaticSnapshot && !controller.effectiveReduceMotion
        )
    }

    /// A new task starts fresh: whatever speech was being held belongs to the request just sent.
    private func taskStarted() {
        speakToken += 1
        speakingHeld = false
    }

    /// Speech detection flickers between words; the pill keeps hearing for a moment so it never ping-pongs.
    private func holdSpeaking(_ speaking: Bool) {
        speakToken += 1
        if speaking {
            speakingHeld = true
            return
        }
        let token = speakToken
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            if token == speakToken && !controller.isUserSpeaking { speakingHeld = false }
        }
    }

    /// Offline or reconnecting: the orb and pill go quiet rather than alarming.
    private var muted: Bool { StatusLine.muted(controller.issue) }

    /// The issue to show, unless the user dismissed this very one.
    private var shownIssue: LiveIssue? {
        guard let issue = controller.issue, issue != dismissedIssue else { return nil }
        return issue
    }

    private var statusPill: some View {
        pillLabel(fontSize: 15)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Status: \(pillText)")
            .accessibilityAddTraits(.updatesFrequently)
            .padding(.horizontal, 18)
            .frame(height: 36)
            .clipShape(Capsule())
            .liveGlass(Capsule(), id: "status", in: glassNS)
            .transition(.scale(scale: 0.6, anchor: .top).combined(with: .opacity))
    }

    private var dockedPill: some View {
        HStack(spacing: 9) {
            // Nothing on the left in voice mode: the slashed mic only while muted, or the mic to mute with
            // while the pointer is over the pill (like the hover ×).
            if let mic = StatusLine.mic(controller.voiceState, speaking: controller.isUserSpeaking || speakingHeld),
               mic == .muted || flight.hovering {
                PillMicButton(mic: mic, fontSize: 13.5) {
                    controller.toggleMicMute()
                }
                // Centred on the pill's round end, mirroring Stop on the other side.
                .padding(.leading, 15 - 14 - 13.5 * 0.8)
                .transition(.blurReplace)
            }
            // Only the text expands the composer; Stop and the mic must always win their own taps.
            pillLabel(fontSize: 13.5)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Status: \(pillText)")
                .accessibilityHint("Opens the composer")
                .accessibilityAddTraits([.updatesFrequently, .isButton])
                .contentShape(Rectangle())
                .onTapGesture(perform: expand)
            LiveStopButton(diameter: 20) { controller.triggerPhysicalTakeover(reason: .stopButton) }
        }
        .padding(.leading, 14)
        .padding(.trailing, 5)
        .frame(height: 30)
        .clipShape(Capsule())
        .liveGlass(Capsule(), interactive: true, id: "pill", in: glassNS)
        .hoverClose(enabled: onClose != nil, hovering: flight.hovering) { onClose?() }
    }
}

/// The pill's words. Listening breathes. Speech is one line that inks in at a soft right edge and glides
/// left at an even pace, in a pill that holds one width while you talk. A task title comes into focus
/// from a blur. The pill sizes to what it's becoming, never to what's leaving, and the pill clips, so
/// nothing spills out as it narrows. With Reduce Motion, plain crossfades.
struct PillLabel: View {
    let content: PillContent
    let fontSize: CGFloat
    let shimmer: Bool
    let reduceMotion: Bool
    let animated: Bool

    static func speechWidth(_ fontSize: CGFloat) -> CGFloat { fontSize * 13 }

    /// The spoken line's natural width, and one follower that eases toward it every display frame. The
    /// pill's width, the line's slide and both edge fades are all read from that one value in the same
    /// frame, so they can never drift apart.
    @State private var lineWidth: CGFloat = 0
    @State private var follower = LineFollower()

    var body: some View {
        TimelineView(.animation(paused: !(isHearing && animated))) { tl in
            let shown = isHearing && animated ? follower.step(toward: lineWidth, at: tl.date.timeIntervalSinceReferenceDate) : lineWidth
            sizer(shown: shown).hidden()
                .overlay { ZStack { visible(shown: shown) } }
        }
        .font(.system(size: fontSize, weight: .medium))
        .foregroundStyle(.primary)
        .lineLimit(1)
        .onChange(of: isHearing) { _, hearing in if hearing { follower.reset(to: fontSize * 3) } }
    }

    /// The pill's width while hearing: the shown part of the line, from a short minimum up to its room.
    private func hearingWidth(_ shown: CGFloat) -> CGFloat {
        min(Self.speechWidth(fontSize), max(fontSize * 3, shown))
    }

    private var isHearing: Bool { if case .hearing = content { true } else { false } }

    /// Lays the pill out for the incoming state only; outgoing content dissolves over it.
    @ViewBuilder private func sizer(shown: CGFloat) -> some View {
        switch content {
        case .listening: Text("Listening")
        case .hearing: Color.clear.frame(width: hearingWidth(shown), height: fontSize)
        case .status(let title): status(title, shimmer: false)
        }
    }

    @ViewBuilder private func visible(shown: CGFloat) -> some View {
        switch content {
        case .listening:
            Breathing(animated: animated) { Text("Listening") }.fixedSize().transition(dissolve)
        case .hearing(let line):
            SpeechLine(text: line, fontSize: fontSize, shown: shown, width: hearingWidth(shown), natural: $lineWidth)
                .transition(dissolve)
        case .status(let title):
            status(title, shimmer: shimmer && animated).id(title).transition(dissolve)
        }
    }

    @ViewBuilder
    private func status(_ title: String, shimmer: Bool) -> some View {
        switch title {
        case "Muted":
            Text(title).opacity(0.7).fixedSize()
        default:
            ShimmerText(title, active: shimmer)
                .truncationMode(.tail)
                .frame(maxWidth: fontSize * 17)
                .fixedSize()
        }
    }

    /// The old words leave quickly and the new ones only start arriving once they're mostly gone, so two
    /// lines never sit garbled on top of each other.
    private var dissolve: AnyTransition {
        reduceMotion ? .opacity : .asymmetric(
            insertion: .modifier(active: Emerge(scale: 0.96, blur: 6, offsetY: 0, anchor: .center), identity: .identity)
                .animation(.spring(response: 0.42, dampingFraction: 0.9).delay(0.1)),
            // Leaving is quicker than arriving, so the old words are gone before the new ones settle.
            removal: .modifier(active: Emerge(scale: 1.02, blur: 6, offsetY: 0, anchor: .center), identity: .identity)
                .animation(.easeOut(duration: 0.12))
        )
    }
}

/// The mic at the pill's leading edge, on the centre of its round end: shown while muted (slashed) or while
/// the pointer is over the pill, to mute with. Muted, the agent hears only silence.
struct PillMicButton: View {
    let mic: PillMic
    let fontSize: CGFloat
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: mic == .muted ? "mic.slash.fill" : "mic.fill")
                .font(.system(size: fontSize * 0.85, weight: .medium))
                .foregroundStyle(mic == .live(speaking: true) ? LiveVisualTokens.accent : Color.primary.opacity(mic == .muted ? 0.75 : 0.6))
                .contentTransition(.symbolEffect(.replace))
                .frame(width: fontSize * 1.6, height: fontSize * 1.6)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(mic == .muted ? "Unmute microphone" : "Mute microphone")
        .accessibilityLabel(mic == .muted ? "Unmute microphone" : "Mute microphone")
    }
}

/// Speech as one line. It's revealed by a soft right edge that follows the transcript on the pill's one
/// follower: while words are still arriving the edge fades them in, and once they've all arrived it's
/// crisp. Past the pill's room the line slides left under that same edge and older words fade out at
/// the left. Named apps show their icon, sized to sit inside the line so it never changes height.
struct SpeechLine: View {
    let text: String
    let fontSize: CGFloat
    /// How much of the line is shown, and the pill's width for it: both from the pill's follower.
    let shown: CGFloat
    let width: CGFloat
    @Binding var natural: CGFloat

    /// Plenty for one utterance; past this the oldest words, long out of sight, are let go.
    private static let keep = 80

    var body: some View {
        let all = text.split(separator: " ").map(String.init)
        let scroll = max(0, shown - width)
        let feather = min(fontSize * 2, width / 2)
        // The right edge fades exactly like the left: fully soft whenever words run past it, easing off over
        // the last few points as the line catches up, so a settled line ends crisp.
        let arriving = min(1, max(0, (natural - shown) / 3))
        let leaving = min(1, scroll / feather)
        line(all, from: max(0, all.count - Self.keep))
            .fixedSize()
            .onGeometryChange(for: CGFloat.self, of: \.size.width) { natural = $0 }
            .offset(x: -scroll)
            .frame(width: width, alignment: .leading)
            .clipped()
            .mask {
                LinearGradient(stops: [
                    .init(color: .black.opacity(1 - leaving), location: 0),
                    .init(color: .black, location: feather / width),
                    .init(color: .black, location: 1 - feather / width),
                    .init(color: .black.opacity(1 - arriving), location: 1),
                ], startPoint: .leading, endPoint: .trailing)
            }
    }

    /// The words, with a named app's icon before its name.
    private func line(_ all: [String], from first: Int) -> Text {
        let apps = Dictionary(AppLexicon.shared.matches(in: all).filter { $0.words.lowerBound >= first }.map { ($0.words.lowerBound, $0) },
                              uniquingKeysWith: { a, _ in a })
        var out = Text(verbatim: "")
        var i = first
        while i < all.count {
            if i > first { out = Text("\(out)\(Text(verbatim: apps[i] != nil ? " \u{200A}" : " "))") }
            if let app = apps[i] {
                let icon = Self.appIcon(AppLexicon.shared.icon(app.name, size: Self.iconSide(fontSize)), fontSize: fontSize)
                out = Text("\(out)\(icon)\u{2009}\(Text(verbatim: all[app.words].joined(separator: " ")))")
                i = app.words.upperBound
            } else {
                out = Text("\(out)\(Text(verbatim: all[i]))")
                i += 1
            }
        }
        return out
    }
}

extension SpeechLine {
    /// Sits on the baseline a little taller than the capitals and below the line's ascent. Any baseline
    /// offset would make the line taller (and the words hop when the icon appears), so there's none.
    static func iconSide(_ fontSize: CGFloat) -> CGFloat { (fontSize * 0.82).rounded() }

    static func appIcon(_ image: NSImage, fontSize: CGFloat) -> Text {
        Text(Image(nsImage: image))
    }
}

/// A critically damped spring, stepped once per display frame. Re-targeting keeps its velocity, so bursts
/// of recognition blend into one even motion.
final class LineFollower {
    private var x: CGFloat = 0
    private var v: CGFloat = 0
    private var last: Double?

    func reset(to value: CGFloat) {
        x = value
        v = 0
        last = nil
    }

    func step(toward target: CGFloat, at t: Double) -> CGFloat {
        let dt = CGFloat(min(1.0 / 30, max(0, t - (last ?? t))))
        last = t
        let w: CGFloat = 9
        v += (w * w * (target - x) - 2 * w * v) * dt
        x += v * dt
        return x
    }
}

/// Text that breathes softly, as if waiting to hear you.
private struct Breathing<Content: View>: View {
    let animated: Bool
    @ViewBuilder let content: Content

    var body: some View {
        if animated {
            TimelineView(.animation(minimumInterval: 1.0 / 30)) { tl in
                let t = tl.date.timeIntervalSinceReferenceDate
                content.opacity(0.72 + 0.2 * sin(t * 2 * .pi / 3.2))
            }
        } else {
            content.opacity(0.82)
        }
    }
}

/// Helpers as teammates: small tinted glass marbles (miniature orbs) resting on a ring over the main
/// orb's shoulders. They are an overlay on the orb, so the orb and its pill never shift. A helper's
/// cursor launches out of its marble and shrinks back into it. Hovering a marble opens a small glass
/// tag with its name and a quiet × that stops just that helper.
struct TeammateMarbles: View {
    let helpers: [HelperSummary]
    var animated = true
    var externalHover: String? = nil
    var useExternalHover = false
    let onStop: (String) -> Void
    @State private var localHoveredID: String?

    init(
        helpers: [HelperSummary],
        animated: Bool = true,
        externalHover: String? = nil,
        useExternalHover: Bool = false,
        initialHover: String? = nil,
        onStop: @escaping (String) -> Void
    ) {
        self.helpers = helpers
        self.animated = animated
        self.externalHover = externalHover
        self.useExternalHover = useExternalHover
        self.onStop = onStop
        _localHoveredID = State(initialValue: initialHover)
    }

    private var hoveredID: String? {
        useExternalHover ? externalHover : localHoveredID
    }

    var body: some View {
        ZStack {
            ForEach(Array(helpers.enumerated()), id: \.element.id) { index, helper in
                let o = TeammateSlots.offset(index: index, count: helpers.count)
                marble(helper, outward: o.dx >= 0)
                    .frame(width: 0, height: TeammateSlots.marbleDiameter, alignment: o.dx >= 0 ? .leading : .trailing)
                    .offset(x: o.dx >= 0 ? -TeammateSlots.marbleDiameter / 2 : TeammateSlots.marbleDiameter / 2)
                    .offset(x: o.dx, y: o.dy)
                    .zIndex(hoveredID == helper.id ? 1 : 0)
                    .transition(.asymmetric(
                        // Splits off the main orb and rolls out to its slot.
                        insertion: .modifier(active: MarbleSpread(t: 0, offset: o), identity: MarbleSpread(t: 1, offset: .zero)),
                        // Waits a beat for its cursor to land, then folds away.
                        removal: .scale(scale: 0.2).combined(with: .opacity).animation(.easeIn(duration: 0.18).delay(0.22))
                    ))
            }
        }
        .animation(animated ? .spring(response: 0.5, dampingFraction: 0.72) : nil, value: helpers.map(\.id))
        .animation(animated ? .spring(response: 0.26, dampingFraction: 0.84) : nil, value: hoveredID)
    }

    private func marble(_ helper: HelperSummary, outward right: Bool) -> some View {
        let hover = hoveredID == helper.id
        return HStack(spacing: 6) {
            if !right && hover { tag(helper) }
            sphere(helper)
                .scaleEffect(hover ? 1.14 : 1)
            if right && hover { tag(helper) }
        }
        .fixedSize()
        .contentShape(Rectangle())
        .onHover { inside in
            guard !useExternalHover else { return }
            let update = {
                localHoveredID = inside ? helper.id : (localHoveredID == helper.id ? nil : localHoveredID)
            }
            if animated {
                withAnimation(.spring(response: 0.26, dampingFraction: 0.84), update)
            } else {
                update()
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Helper \(helper.name)")
    }

    private func sphere(_ helper: HelperSummary) -> some View {
        let d = TeammateSlots.marbleDiameter
        let tint = helper.color.swiftUIColor
        return LuminousVoiceOrbView(voiceLevel: 0.15, isListening: false, phase: 0.8, size: d, animated: animated)
            .hueRotation(helper.color.hueAngle)
            .saturation(helper.phase == .done ? 0.55 : 1.1)
            .background {
                // Coloured light spilling onto the glass under it.
                Circle().fill(tint.opacity(0.45)).blur(radius: 5).scaleEffect(1.25)
            }
            .overlay {
                if helper.phase == .waitingForConfirm { WaitingRing(tint: tint, animated: animated) }
            }
            .frame(width: d, height: d)
    }

    private func tag(_ helper: HelperSummary) -> some View {
        HStack(spacing: 6) {
            Text(helper.name)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .fixedSize()
            Button { onStop(helper.id) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 16, height: 16)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .help("Stop \(helper.name)")
            .accessibilityLabel("Stop helper \(helper.name)")
        }
        .padding(.leading, 9)
        .padding(.trailing, 4)
        .frame(height: 22)
        .liveGlass(Capsule(), interactive: true)
        .transition(.scale(scale: 0.6, anchor: .center).combined(with: .opacity))
    }
}

/// Pulls a marble back to the main orb's centre, small and clear, so inserting it rolls it out to its slot.
private struct MarbleSpread: ViewModifier {
    var t: CGFloat
    let offset: CGVector
    func body(content: Content) -> some View {
        content
            .scaleEffect(0.3 + 0.7 * t)
            .opacity(Double(min(1, t * 1.6)))
            .offset(x: -offset.dx * (1 - t), y: -offset.dy * (1 - t))
    }
}

/// A slow breathing ring while a helper waits for the user to confirm.
private struct WaitingRing: View {
    let tint: Color
    let animated: Bool
    @State private var on = false
    var body: some View {
        Circle()
            .strokeBorder(tint.opacity(on ? 0.0 : 0.85), lineWidth: 1.5)
            .scaleEffect(on ? 1.7 : 1.05)
            .onAppear {
                guard animated else { return }
                withAnimation(.easeOut(duration: 1.4).repeatForever(autoreverses: false)) { on = true }
            }
    }
}

/// The standard panel close: a small glass × in the top-left corner that appears only while the
/// pointer is over the panel. It folds the composer into the Dock; it never stops the task, and it
/// sits opposite Stop so it can't take Stop's tap.
private struct HoverClose: ViewModifier {
    let enabled: Bool
    let hovering: Bool
    let action: () -> Void

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topLeading) {
                if enabled && hovering {
                    Button(action: action) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.primary)
                            .frame(width: 20, height: 20)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .liveGlass(Circle(), interactive: true)
                    .help("Close")
                    .accessibilityLabel("Close composer")
                    .offset(x: -6, y: -6)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

private extension View {
    func hoverClose(enabled: Bool, hovering: Bool, action: @escaping () -> Void) -> some View {
        modifier(HoverClose(enabled: enabled, hovering: hovering, action: action))
    }
}

// MARK: - Inline Action Review Card

public struct ActionReviewCardView: View {
    public let review: ActionReviewRequest
    public var onApprove: () -> Void
    public var onCancel: () -> Void

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Confirm before continuing")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
            Text(review.summary)
                .font(.system(size: 12.5))
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Spacer()
                Button("Cancel", action: onCancel)
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 14)
                    .frame(height: 28)
                    .liveGlass(Capsule(), interactive: true)
                Button("Approve", action: onApprove)
                    .buttonStyle(.plain)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(LiveVisualTokens.stopFace)
                    .padding(.horizontal, 16)
                    .frame(height: 28)
                    .background(Capsule().fill(.white))
            }
            .padding(.top, 4)
        }
        .padding(16)
        .frame(width: 340)
        .liveGlass(RoundedRectangle(cornerRadius: 22, style: .continuous))
    }
}

// MARK: - Settings & Diagnostics Popover

/// Settings: a few plain rows. Debug details appear only when launched with --debug.
public struct SettingsPopover: View {
    @ObservedObject public var controller: LiveCompanionController
    @State private var wakeWordsText = ""
    @State private var showAppNotes = false
    @State private var newNoteApp = ""
    @State private var newNoteText = ""

    public init(controller: LiveCompanionController) {
        self.controller = controller
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                modelSection
                Divider()
                voiceSection
                row("Guide only") {
                    Toggle("Guide only", isOn: $controller.preferences.guideOnly)
                        .disabled(controller.preferences.readOnlyGuidanceOnly)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                if controller.preferences.guideOnly {
                    Text(guideOnlyCaption)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                row("Take focus for actions") {
                    Toggle("Take focus for actions", isOn: $controller.preferences.preferForegroundControl)
                        .disabled(controller.preferences.guideOnly)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                Text(foregroundCaption)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                SharingSettingsSection(controller: controller)
                Divider()
                row("Cursor speed") {
                    Picker("Cursor speed", selection: Binding(
                        get: { controller.preferences.cursorSpeed },
                        set: { CursorSpeedSetting.set($0, on: controller) }
                    )) {
                        ForEach(CursorSpeedPreset.allCases) { Text($0.displayName).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    .fixedSize()
                }
                row("Show in screen recordings") {
                    ShowInRecordingsSwitch()
                }
                row("Parallel helpers") {
                    Toggle("Parallel helpers", isOn: $controller.preferences.enableHelpers)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                wakeWord
                appNotesSection
                spendingLimit

                Divider()

                HStack(spacing: 8) {
                    Button("Permissions…") { NotificationCenter.default.post(name: PermissionsWindowController.openRequest, object: nil) }
                }
                .controlSize(.small)

                if controller.preferences.showLatencyHUD {
                    Divider()
                    Text("Epoch \(controller.coordinator.stateEpoch) · Steering \(controller.coordinator.steeringRevision) · Driver \(controller.driverHealth.ok ? "ok" : "unavailable")")
                        .font(.system(size: 10.5).monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 13))
            .padding(16)
        }
        .frame(width: 376, alignment: .leading)
        .frame(maxHeight: 540)
    }

    private var modelSection: some View {
        let model = controller.preferences.model
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.provider.displayName).fontWeight(.medium)
                    Text(model.provider == .offlineRehearsal ? "Practice on this Mac" : model.modelID)
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(model.modelID)
                }
                Spacer()
                Button("Change…") {
                    NotificationCenter.default.post(name: OnboardingWindowController.apiKeyRequest, object: nil)
                }
                .accessibilityLabel("Change model or API key")
                .controlSize(.small)
            }
            if model.provider != .offlineRehearsal {
                Text(model.isLocalEndpoint ? "On-device voice · Local server" : "Screenshots go to " + (URL(string: model.endpointURL)?.host ?? model.provider.shortName))
                    .font(.caption).foregroundStyle(.secondary)
                Button("Switch to offline practice") {
                    controller.setProviderConfiguration(.defaultConfiguration(for: .offlineRehearsal), apiKey: nil)
                }
                .buttonStyle(.link).font(.caption)
            }
        }
    }

    /// Why Guide only is on, and why the switch can't be turned off when it's locked for this launch.
    private var guideOnlyCaption: String {
        let what = "Draws, spotlights, and answers on screen without clicking or typing."
        if controller.preferences.sharedApplicationID != nil || !controller.preferences.excludedApplicationIDs.isEmpty {
            return what + " Stays on while sharing is limited."
        }
        if controller.preferences.readOnlyGuidanceOnly {
            return what + " Set by --read-only for this launch."
        }
        return what
    }

    /// What the main task does when an action needs focus. Helpers wait for focus on their own either way.
    private var foregroundCaption: String {
        if controller.preferences.guideOnly { return "Off while guiding: nothing is clicked or typed." }
        return controller.preferences.preferForegroundControl
            ? "When a click or shortcut needs focus, the main task brings that window forward for that one action. "
                + "Your mouse and keyboard wait until it's done; Esc stops it."
            : "Clicks and keys for the main task stay in the background. System shortcuts are off. Opening an app can still bring it forward."
    }

    private var voiceSection: some View {
        let needsOpenAIKey = controller.preferences.transcriptionBackend == .gptLiveTranscribe
            && (controller.effectiveOpenAIAPIKey ?? "").isEmpty
        return VStack(alignment: .leading, spacing: 6) {
            row("Voice") {
                Picker("Voice", selection: $controller.preferences.transcriptionBackend) {
                    Text("On this Mac").tag(TranscriptionBackendKind.appleOnDevice)
                    if !controller.preferences.model.isLocalEndpoint {
                        Text("GPT-Live-Transcribe").tag(TranscriptionBackendKind.gptLiveTranscribe)
                    }
                }
                .labelsHidden()
                .fixedSize()
            }
            if needsOpenAIKey {
                Text("GPT-Live-Transcribe needs an OpenAI API key. Switch to On this Mac or add an OpenAI key.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if controller.preferences.transcriptionBackend == .appleOnDevice {
                row("Language") {
                    Picker("Language", selection: $controller.preferences.speechLocaleIdentifier) {
                        ForEach(SpeechLanguages.choices(keeping: controller.preferences.speechLocaleIdentifier), id: \.id) {
                            Text($0.name).tag($0.id)
                        }
                    }
                    .labelsHidden()
                    .frame(maxWidth: 200, alignment: .trailing)
                    .accessibilityLabel("Language you speak")
                }
                Text("The language you speak. Some languages need a one-time download in System Settings > Keyboard > Dictation.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            row("Speak replies") {
                Toggle("Speak replies", isOn: $controller.preferences.speakReplies)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            Text(controller.preferences.speakReplies
                 ? "Replies are read aloud by this Mac's voice; the text never leaves your Mac to be spoken."
                 : "Off: replies are shown on screen only.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var appNotesSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("App notes") {
                HStack(spacing: 8) {
                    Button(showAppNotes ? "Hide" : "Edit (\(controller.appNotes.values.reduce(0) { $0 + $1.count }))") {
                        showAppNotes.toggle()
                    }
                    .controlSize(.small)
                    Toggle("App notes", isOn: $controller.preferences.appNotesEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }
            if showAppNotes {
                Text("Sent only while that app is visible. Never weakens confirmations.")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    TextField("App (e.g. Mail)", text: $newNoteApp)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 108)
                    TextField("Preference note", text: $newNoteText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addAppNote)
                    Button("Add", action: addAppNote)
                        .disabled(newNoteApp.trimmingCharacters(in: .whitespaces).isEmpty
                                  || newNoteText.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                .controlSize(.small)
                ForEach(controller.appNotes.keys.sorted(), id: \.self) { app in
                    ForEach(controller.appNotes[app] ?? [], id: \.self) { note in
                        HStack(alignment: .top, spacing: 6) {
                            Text(app)
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(.secondary)
                            Text(note)
                                .font(.system(size: 11.5))
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 4)
                            Button {
                                controller.appNotes = AppNotesStore.removeNote(note, forApp: app, in: controller.appNotes)
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Remove note for \(app)")
                        }
                    }
                }
            }
        }
    }

    private func addAppNote() {
        let updated = AppNotesStore.addNote(newNoteText, forApp: newNoteApp, in: controller.appNotes)
        if updated != controller.appNotes {
            controller.appNotes = updated
            newNoteText = ""
        }
    }

    /// Say "computer" (or your own phrase) to summon the composer and start listening. Runs on this Mac only.
    private var wakeWord: some View {
        VStack(alignment: .leading, spacing: 8) {
            row("Wake word") {
                Toggle("Wake word", isOn: $controller.preferences.wakeWordEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
            }
            if controller.preferences.wakeWordEnabled {
                HStack(spacing: 8) {
                    TextField("computer", text: $wakeWordsText)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(commitWakeWords)
                        .accessibilityLabel("Wake words, separated by commas")
                    Picker("Sensitivity", selection: $controller.preferences.wakeWordSensitivity) {
                        ForEach(WakeWordSensitivity.allCases) { Text($0.displayName).tag($0) }
                    }
                    .labelsHidden()
                    .pickerStyle(.segmented)
                    .fixedSize()
                }
                .controlSize(.small)
                Text(controller.wakeWordState.caption)
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
        }
        .onAppear { wakeWordsText = controller.preferences.wakeWords.joined(separator: ", ") }
        .onDisappear(perform: commitWakeWords)
        .onChange(of: controller.preferences.wakeWordEnabled) { _, on in
            if on { controller.wakeWordEngine.requestPermissionsIfNeeded() }
        }
    }

    private func commitWakeWords() {
        let parsed = WakeWordMatcher.parse(wakeWordsText)
        if parsed != controller.preferences.wakeWords { controller.preferences.wakeWords = parsed }
        wakeWordsText = parsed.joined(separator: ", ")
    }

    /// The spending limit and what's been spent against it.
    private var spendingLimit: some View {
        let cap = controller.preferences.spendCapUSD
        let spent = controller.spentUSD
        return VStack(alignment: .leading, spacing: 6) {
            row("Spending limit") {
                HStack(spacing: 4) {
                    Text("$").foregroundStyle(.secondary)
                    TextField("Limit", value: $controller.preferences.spendCapUSD, format: .number.precision(.fractionLength(0)))
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .frame(width: 56)
                        .accessibilityLabel("Spending limit in dollars")
                    Stepper("Spending limit", value: $controller.preferences.spendCapUSD, in: 1...1000, step: 5)
                        .labelsHidden()
                }
                .controlSize(.small)
            }
            ProgressView(value: min(spent, cap), total: max(cap, 0.01))
                .tint(spent >= cap ? .orange : LiveVisualTokens.accent)
                .accessibilityLabel("Spent")
                .accessibilityValue(StatusLine.spend(spent, of: cap))
            Text(spent >= cap ? "\(StatusLine.spend(spent, of: cap)). Raise the limit to keep going." : StatusLine.spend(spent, of: cap))
                .font(.system(size: 11.5))
                .foregroundStyle(spent >= cap ? AnyShapeStyle(Color.orange) : AnyShapeStyle(.secondary))
        }
    }

    private func row<Control: View>(_ title: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            Text(title).lineLimit(1).fixedSize()
            Spacer(minLength: 12)
            control()
        }
    }
}

/// Cursor speed is saved so it survives relaunches; the controller reads it on every move.
@MainActor
enum CursorSpeedSetting {
    static let defaultsKey = "ComputahLive.cursorSpeed"

    static func set(_ preset: CursorSpeedPreset, on controller: LiveCompanionController) {
        UserDefaults.standard.set(preset.rawValue, forKey: defaultsKey)
        guard controller.preferences.cursorSpeed != preset else { return }
        controller.preferences.cursorSpeed = preset
    }

    static func restore(into controller: LiveCompanionController) {
        guard let raw = UserDefaults.standard.string(forKey: defaultsKey),
              let preset = CursorSpeedPreset(rawValue: raw),
              controller.preferences.cursorSpeed != preset else { return }
        controller.preferences.cursorSpeed = preset
    }
}

/// Text with a soft highlight sweeping across it while something is in progress.
struct ShimmerText: View {
    let text: String
    let active: Bool

    init(_ text: String, active: Bool) {
        self.text = text
        self.active = active
    }

    /// Always the same view: the sweep pauses and flattens when inactive, so turning it on or off never
    /// swaps one text for another mid-animation (which leaves a ghost of the old one fading behind).
    var body: some View {
        TimelineView(.animation(paused: !active)) { tl in
            let t = tl.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.8) / 1.8
            let x = -0.4 + 1.8 * t
            Text(text).foregroundStyle(LinearGradient(
                stops: [
                    .init(color: .primary.opacity(active ? 0.84 : 1), location: 0),
                    .init(color: .primary, location: 0.5),
                    .init(color: .primary.opacity(active ? 0.84 : 1), location: 1)
                ],
                startPoint: UnitPoint(x: x - 0.35, y: 0.5),
                endPoint: UnitPoint(x: x + 0.35, y: 0.5)
            ))
        }
    }
}

/// Scale + blur + offset + fade used for things that bloom into place.
struct Emerge: ViewModifier {
    var scale: CGFloat
    var blur: CGFloat
    var offsetY: CGFloat
    var anchor: UnitPoint
    var opacity: Double = 0
    var offsetX: CGFloat = 0

    static let identity = Emerge(scale: 1, blur: 0, offsetY: 0, anchor: .center, opacity: 1)

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale, anchor: anchor)
            .blur(radius: blur)
            .offset(x: offsetX, y: offsetY)
            .opacity(opacity)
    }
}

/// The composer panel never steals focus, so its first click must act immediately
/// (Stop in particular) instead of only making the panel key.
public final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
