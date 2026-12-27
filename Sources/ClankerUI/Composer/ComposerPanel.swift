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

    public override var canBecomeKey: Bool { allowKeyFocus && ComposerPanelController.rehearsal == nil }
    public override var canBecomeMain: Bool { false }
    /// Tests can't take the real keyboard.
    var keyboardOverride: Bool?
    var hasKeyboard: Bool { keyboardOverride ?? isKeyWindow }

    /// Counts views taking the keyboard (a field that does selects all its text), so a select-all the
    /// person chose is told apart from one AppKit made.
    private(set) var fieldTakeovers = 0
    /// `fieldTakeovers` when the bar's field was last handed its caret.
    var takeoversAtHandoff = 0

    public override func makeFirstResponder(_ responder: NSResponder?) -> Bool {
        fieldTakeovers &+= 1
        return super.makeFirstResponder(responder)
    }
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
    /// Progress units per second for interactive throws.
    public var velocity: CGFloat = 0
    /// The pointer is over the composer (polled, so it works even when the app isn't active).
    @Published public var hovering = false
    /// The helper marble under the pointer, polled alongside `hovering`.
    @Published public var hoveredHelperID: String? = nil
    /// True while onboarding or the API key window is open (hides composer issue banners so they never overlap it).
    @Published public var onboardingVisible = false
    /// The orb's size at the Dock, as a fraction of its size on screen: it leaves the tile exactly
    /// as big as the orb drawn in the app icon.
    @Published public var startScale: CGFloat = 0.25
    /// The orb as the Dock draws it in our tile: what leaves and lands. Nil when the tile can't be found.
    @Published package var icon: TileArt?
    /// What the window's whole-point position leaves over, so the orb lands on the Dock's own pixels.
    @Published package var nudge = CGSize.zero
    /// The Dock tile can't be found: open and close by fading where the composer is, never flying
    /// to a guessed spot.
    @Published public var inPlace = false
    /// Width of the bar or pill under the orb's spot, so polled hover finds typed marbles beside it.
    @Published public var contentWidth: CGFloat = VoiceOrb.barWidth
    /// The panel is open (not folding away). With `progress` it decides whether the composer may show a
    /// review card; true for static captures, which have no panel.
    @Published public var isOpen = true
    /// Where each thing drawn in the window is, from its top left. Only these take the pointer.
    var parts: [UUID: CGRect] = [:]
    public init() {}

    func catches(_ point: CGPoint) -> Bool {
        hoveredHelperID != nil || parts.values.contains { $0.insetBy(dx: -3, dy: -3).contains(point) }
    }
}

/// A piece of the composer that takes clicks while it is on screen.
private struct TakesPointer: ViewModifier {
    let flight: ComposerFlight
    let on: Bool
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect?.self) { [on] in on ? $0.frame(in: .global) : nil } action: { flight.parts[id] = $0 }
            .onDisappear { flight.parts[id] = nil }
    }
}

extension View {
    func takesPointer(in flight: ComposerFlight, _ on: Bool = true) -> some View { modifier(TakesPointer(flight: flight, on: on)) }
}

/// Owns the composer panel and its flight between the Dock tile and the top of the screen:
/// a timed curve on a display link, a bent path out of the Dock, a size morph, late content
/// reveal. Clicking the Dock tile toggles it; a two-finger swipe on the
/// Dock tile or the composer throws it open or closed, following the fingers until release.
@MainActor
public final class ComposerPanelController: NSObject {
    private let controller: LiveCompanionController
    package private(set) var panel: NonActivatingComposerPanel?
    package let flight: ComposerFlight = { let f = ComposerFlight(); f.isOpen = false; return f }()

    /// Room for the orb, the composer opened up into the expanded editor, and a banner under it. Empty
    /// space is transparent and lets clicks through (`catchPointer`).
    package nonisolated static let panelSize = CGSize(width: 720, height: 600)
    private let size = ComposerPanelController.panelSize
    /// Distance from the panel top to the orb's centre (dock view top padding + half the orb): the
    /// orb rides the flight path out of the Dock tile's centre.
    /// The orb that sits above the field and that the cursor rests in.
    package nonisolated static let orbSize: CGFloat = 46
    package nonisolated static let orbCenterFromTop: CGFloat = 18 + orbSize / 2
    private var openOrigin: CGPoint = .zero
    private var dockPoint: CGPoint?
    private var enterKeyObserver: NSObjectProtocol?
    private var dockPointAt = Date.distantPast
    private var isOpen = false { didSet { flight.isOpen = isOpen } }

    private var displayLink: CADisplayLink?
    /// The orb is on its way (or held by two fingers). The display link runs on a little after it lands,
    /// while the cover waits for the Dock.
    private var flying = false
    private let cover = DockCover()
    private var coverState = DockIcon.State.home
    private var coverHold = DockHold(now: 0, answers: 0)
    /// Over the tile and not yet known to be on screen. Nothing changes until it is.
    private var leaving = false
    private var leavingTicks = 0
    private var target: CGFloat = 1
    private var motion = DockFlight(from: 1, to: 1, velocity: 0)
    private var flightStart: CFTimeInterval = 0
    private var anchor: (point: CGPoint, edge: DockGeometry.Edge, tile: CGRect?)?

    private var swipeMonitors: [Any] = []
    private var shortcut: GlobalShortcut?
    private var onboarding: OnboardingWindowController?
    private var activeObserver: NSObjectProtocol?
    private var onboardingObserver: NSObjectProtocol?
    private var apiKeyObserver: NSObjectProtocol?
    private var keyWindow: KeyWindowController?
    private var recordingObserver: NSObjectProtocol?
    private var hoverTimer: Timer?
    private var pointerMonitors: [Any] = []
    private var closeOrderOutToken = 0
    private var dragging = false
    private var dragStartProgress: CGFloat = 0
    private var dragDistance: CGFloat = 0
    private var lastScrollTime: TimeInterval = 0
    private var lastScrollWallTime: CFTimeInterval = 0
    private var registeredReopenHandler = false
    /// Finger travel (points) that maps to a full open or close.
    private let pullTravel: CGFloat = 240

    /// Checks run the real thing under the desktop picture, with a spot of their own for the Dock's tile.
    package static var rehearsal: (level: NSWindow.Level, tile: CGRect, pointer: CGPoint)?
    package var flightScale: Double = 1.0
    package var refocusIntervalMS: Int = 200

    public init(controller: LiveCompanionController) {
        self.controller = controller
        super.init()
    }

    isolated deinit {
        for obs in [enterKeyObserver, activeObserver, onboardingObserver, apiKeyObserver, recordingObserver].compactMap({ $0 }) {
            NotificationCenter.default.removeObserver(obs)
        }
        (swipeMonitors + pointerMonitors).forEach(NSEvent.removeMonitor)
        hoverTimer?.invalidate()
        displayLink?.invalidate()
        DockTileLocator.stopFollowing()
        cover.hide()
        if registeredReopenHandler {
            NSAppleEventManager.shared().removeEventHandler(
                forEventClass: AEEventClass(kCoreEventClass),
                andEventID: AEEventID(kAEReopenApplication)
            )
        }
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
        flight.onboardingVisible = onboarding != nil || keyWindow != nil
    }

    /// The model and key on their own, from Settings, the composer's menu, or a key that was turned down.
    public func showAPIKey() {
        if let onboarding {
            onboarding.show()
            return
        }
        if keyWindow == nil {
            keyWindow = KeyWindowController(controller: controller) { [weak self] in
                self?.keyWindow = nil
                self?.syncOnboardingVisible()
            }
        }
        syncOnboardingVisible()
        keyWindow?.show()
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

    /// The composer came onto the screen or left it.
    public var onScreen: ((Bool) -> Void)? { didSet { onScreen?(hoverTimer != nil) } }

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
        // Without a field there is nothing being typed in, however much the keyboard is ours.
        if panel.hasKeyboard, panel.firstResponder is NSTextView { hide() } else { focusField() }
    }

    /// With Clanker in front, typing goes to the open composer unless another of its windows has the keyboard.
    /// AppKit leaves a panel like this one out when it hands the keyboard to an app.
    private func takeKeyboardInFront() {
        DispatchQueue.main.async { [weak self] in   // once AppKit has given it to a window of its own choice
            guard let self, isOpen, NSApp.isActive, NSApp.keyWindow == nil else { return }
            panel?.makeKey()
        }
    }

    private func focusField() {
        panel?.allowKeyFocus = true
        panel?.makeKey()
        NotificationCenter.default.post(name: ComposerDockView.focusRequest, object: nil)
    }

    /// Only while the composer is on screen: in the Dock, Clanker wakes the processor for nothing.
    private func watchPointer(_ on: Bool) {
        guard on != (hoverTimer != nil) else { return }
        onScreen?(on)
        hoverTimer?.invalidate()
        hoverTimer = nil
        pointerMonitors.forEach(NSEvent.removeMonitor)
        pointerMonitors = []
        flight.hovering = false
        guard on else { return }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.06, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let panel = self.panel, panel.isVisible else { return }
                let mouse = self.pointer
                // Not on the way to or from the Dock, or its × would ride along beside the orb.
                let over = self.isOpen && self.flight.progress > 0.9 && Self.hoverZone(panelFrame: panel.frame, contentWidth: self.flight.contentWidth).contains(mouse)
                if self.flight.hovering != over { self.flight.hovering = over }
                let helperHover: String? = {
                    guard self.flight.progress > 0.9,
                          CursorHome.shared.orbVisible,
                          !self.controller.activeHelpers.isEmpty else { return nil }
                    return Self.hoveredHelperID(
                        mouseLocation: mouse,
                        panelFrame: panel.frame,
                        helpers: self.controller.activeHelpers,
                        currentHoveredID: self.flight.hoveredHelperID,
                        orb: VoiceOrb.shows(self.controller.voiceState),
                        contentWidth: self.flight.contentWidth
                    )
                }()
                if self.flight.hoveredHelperID != helperHover {
                    self.flight.hoveredHelperID = helperHover
                }
                self.catchPointer()
                self.updateOrbHome(panel)
                if !self.flying { DockIcon.set(self.dockState) }
            }
        }
        timer.tolerance = 0.02
        hoverTimer = timer
        // Every move, so the window is ready before a click can follow.
        let moves: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseUp, .rightMouseUp]
        if let far = NSEvent.addGlobalMonitorForEvents(matching: moves, handler: { [weak self] _ in MainActor.assumeIsolated { self?.catchPointer() } }) {
            pointerMonitors.append(far)
        }
        if let near = NSEvent.addLocalMonitorForEvents(matching: moves, handler: { [weak self] event in
            MainActor.assumeIsolated { self?.catchPointer() }
            return event
        }) { pointerMonitors.append(near) }
    }

    private var pointer: CGPoint { Self.rehearsal?.pointer ?? NSEvent.mouseLocation }

    /// The window is far bigger than what is drawn in it, and macOS doesn't reliably know which part that is
    /// while the glass changes shape: it left the whole window, or only the middle of the bar, taking clicks.
    /// So it takes the pointer only while the pointer is on something drawn. A press in progress is left alone.
    package func catchPointer() {
        guard let panel, NSEvent.pressedMouseButtons == 0 || Self.rehearsal != nil else { return }
        let f = panel.frame, at = CGPoint(x: pointer.x - f.minX, y: f.maxY - pointer.y)
        let ignores = !(isOpen && flight.progress > 0.9 && flight.catches(at))
        if panel.ignoresMouseEvents != ignores { panel.ignoresMouseEvents = ignores }
    }

    private func makePanel() {
        openOrigin = Self.openOrigin(on: Self.screenUnderPointer()?.visibleFrame ?? .zero, size: size)
        CursorSpeedSetting.migrateLegacyIfNeeded(into: controller)
        // macOS caches Dock icons per bundle path, so a rebuilt icon can keep showing the old art.
        // Set the Dock icon from the bundled file so the running app always shows the current one.
        DockIcon.set(.home)
        _ = DockTileLocator.tileFrame()   // find the tile once up front, while the Dock is idle
        // Helper cursors launch from and land in the marbles where they are drawn, typed or voiced.
        controller.helperSlotOffset = VoiceOrb.marbleOffsets(controller: controller, flight: flight)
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

        let p = NonActivatingComposerPanel(contentRect: CGRect(origin: openOrigin, size: size),
                                           styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.animationBehavior = .none
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false
        // Float one level above the .statusBar overlay so Frost Spotlight never blurs the orb or Stop button.
        p.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        p.isMovableByWindowBackground = true
        p.ignoresMouseEvents = true   // until the pointer is on something drawn: `catchPointer`
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.sharingType = RecordingVisibility.sharingType
        p.allowKeyFocus = true
        p.becomesKeyOnlyIfNeeded = true
        if let rehearsal = Self.rehearsal { p.level = rehearsal.level; p.sharingType = .readOnly }

        let view = ComposerDockView(
            controller: controller,
            flight: flight,
            refocusIntervalMS: refocusIntervalMS,
            onRequestFocus: { [weak p] in p?.makeKey() },
            onHide: { [weak self] in self?.hide() },
            onClose: { [weak self] in self?.close() }
        )
        let hosting = FirstMouseHostingView(rootView: view)
        hosting.sizingOptions = []
        hosting.frame = CGRect(origin: .zero, size: size)
        p.contentView = hosting
        panel = p
        flight.progress = 0
        // Cutting the orb out of the icon takes a moment: do it once now, not on the first click.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.warmDockArt() }

        if Self.rehearsal != nil { return }
        installSwipeMonitors()
        // The call shortcut flies the composer out of (or back into) the Dock from anywhere.
        shortcut = GlobalShortcut { [weak self] in self?.shortcutPressed() }
        activeObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in MainActor.assumeIsolated { self?.takeKeyboardInFront() } }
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
        registeredReopenHandler = true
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
        prepareFlight()
        if !Self.canResumeFlight(visible: panel.isVisible, frame: panel.frame, displays: NSScreen.screens.map(\.frame)) {
            appear(panel)
        } else if cover.isUp {
            // Caught as it landed: the full icon must not stay over the tile it is leaving again.
            coverDimple(emptyState, .below, panel)
            DockIcon.set(emptyState)
        }
        isOpen = true
        panel.allowKeyFocus = true
        takeKeyboardInFront()
        if !leaving { animate(to: 1) }
    }

    /// From hidden, on the display under the pointer: the orb goes exactly over the tile's own, which changes
    /// nothing to look at. `leave` does the rest once it is really on screen, however long a busy Mac takes.
    private func appear(_ panel: NSPanel) {
        openOrigin = Self.openOrigin(on: Self.screenUnderPointer()?.visibleFrame ?? .zero, size: size)
        flight.progress = 0
        flight.velocity = 0
        layout()
        panel.contentView?.layoutSubtreeIfNeeded()
        panel.orderFrontRegardless()
        watchPointer(true)
        guard anchor?.tile != nil, startDisplayLink() else { return DockIcon.set(emptyState) }
        leaving = true
        leavingTicks = 0
        flying = true
    }

    /// The orb has been drawn over the tile: now the empty dimple goes under it, the Dock is told, and it flies.
    private func leave(_ panel: NSPanel) {
        leaving = false
        coverDimple(emptyState, .below, panel)
        DockIcon.set(emptyState)
        if isOpen, !dragging { animate(to: 1) }
    }

    private func warmDockArt() {
        guard let tile = DockTileLocator.tileFrame() else { return }
        let side = DockGeometry.iconRect(inTile: tile).width, scale = panel?.backingScaleFactor ?? 2
        for state in [DockIcon.State.home, .out, .stop] { _ = DockIcon.art(state, side: side, scale: scale) }
        _ = DockIcon.orb(side: side, scale: scale)
    }

    private var emptyState: DockIcon.State { controller.isSessionRunning ? .stop : .out }

    private func coverDimple(_ state: DockIcon.State, _ order: NSWindow.OrderingMode, _ panel: NSPanel) {
        guard let tile = anchor?.tile,
              let art = DockIcon.art(state, side: DockGeometry.iconRect(inTile: tile).width, scale: panel.backingScaleFactor)
        else { return cover.hide() }
        cover.show(art, tile: tile, order, panel)
        coverState = state
        coverHold = DockHold(now: CACurrentMediaTime(), answers: DockTileLocator.answers)
        startDisplayLink()
    }

    /// Keeps the cursor's home (the orb's centre, in global CG points) current. While it rests in the
    /// orb the hidden cursor follows it, so the next flight starts from the orb wherever it now is.
    private func updateOrbHome(_ panel: NSPanel) {
        guard isOpen, panel.isVisible, flight.progress > 0.98 else { CursorHome.shared.orbCenterCG = nil; return }
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        let center = CGPoint(x: panel.frame.midX, y: primaryHeight - (panel.frame.maxY - Self.orbCenterFromTop))
        let moved = CursorHome.shared.orbCenterCG != center
        CursorHome.shared.orbCenterCG = center
        if moved, !controller.isSessionRunning {
            CursorHome.shared.follow(orb: center, engine: controller.overlayEngine.cursorEngine)
        }
    }

    /// The visible composer region inside the panel: the capsule, orb + pill, or expanded editor,
    /// plus a little margin so the corner × stays reachable in every mode.
    nonisolated static func hoverZone(panelFrame f: CGRect, contentWidth: CGFloat = 0) -> CGRect {
        let width = max(380, contentWidth + 44)
        let height: CGFloat = contentWidth > 420 ? max(140, ExpandedComposerView.size.height + 44) : 140
        return CGRect(x: f.midX - width / 2, y: f.maxY - height, width: width, height: height)
    }

    /// Hit-tests teammate marbles (and an already-open helper's glass tag + ×) in AppKit screen
    /// coordinates so hovering works reliably even while another app is frontmost.
    nonisolated static func hoveredHelperID(
        mouseLocation: CGPoint,
        panelFrame f: CGRect,
        helpers: [HelperSummary],
        currentHoveredID: String?,
        orb: Bool = true,
        contentWidth: CGFloat = 0
    ) -> String? {
        guard !helpers.isEmpty else { return nil }
        let orbCenter = CGPoint(x: f.midX, y: f.maxY - Self.orbCenterFromTop)
        let marbleR = TeammateSlots.marbleDiameter / 2 + 6
        let count = helpers.count

        func rect(forIndex i: Int, expanded: Bool) -> CGRect {
            let o = VoiceOrb.marbleOffset(index: i, count: count, orb: orb, contentWidth: contentWidth)
            // TeammateSlots uses y-down; AppKit screen coordinates are y-up.
            let center = CGPoint(x: orbCenter.x + o.dx, y: orbCenter.y - o.dy)
            let base = CGRect(
                x: center.x - marbleR,
                y: center.y - marbleR,
                width: marbleR * 2,
                height: marbleR * 2
            )
            guard expanded else { return base }
            let tagSpan = VoiceOrb.tagSpan(name: helpers[i].name)
            let outward = VoiceOrb.tagOpensOutward(dx: o.dx, name: helpers[i].name)
            // Drawn lifted above the glass when it opens back over the bar or editor (AppKit is y-up).
            let tagY = center.y + VoiceOrb.tagLift(dy: o.dy, outward: outward, editor: !orb && VoiceOrb.besideEditor(dx: o.dx)) - 16
            let tagRect: CGRect = (o.dx >= 0) == outward
                ? CGRect(x: center.x - marbleR, y: tagY, width: 2 * marbleR + tagSpan, height: 32)
                : CGRect(x: center.x - marbleR - tagSpan, y: tagY, width: 2 * marbleR + tagSpan, height: 32)
            // The span between sphere and tag stays live, so the pointer can travel to the tag's Stop.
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
    /// There is none while the last one is unplugged; the panel is placed again once one is back.
    static func screenUnderPointer() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
    }

    /// Top-centre of a display, 12 pt below its menu bar / safe area (the panel adds 18 pt of padding).
    static func openOrigin(on visibleFrame: CGRect, size: CGSize) -> CGPoint {
        CGPoint(x: visibleFrame.midX - size.width / 2, y: visibleFrame.maxY - size.height + topOverhang)
    }

    /// How far the open panel reaches past the top of the usable area: its 18pt top padding, less the 12pt
    /// the orb keeps below the menu bar.
    nonisolated static let topOverhang: CGFloat = 18 - 12

    public func close(to point: CGPoint? = nil) {
        fold(to: point, stopSession: true)
    }

    private func fold(to point: CGPoint?, stopSession: Bool) {
        guard let panel, panel.isVisible else { return }
        if let point { dockPoint = point; dockPointAt = Date() }
        if !flying, flight.progress == 1 { openOrigin = panel.frame.origin }
        prepareFlight()
        isOpen = false
        controller.composerShowsReviewCard = false
        dragging = false
        if stopSession {
            Self.retireComposer(controller)
        } else {
            Self.parkCursor(controller)
            controller.stopWarmCaptureIfIdle()
        }
        panel.allowKeyFocus = false
        // A click meant for the Dock goes to the Dock, not to the orb landing in it.
        catchPointer()
        // Crisp landing straight into the Dock dimple without a slow crawl at the end.
        animate(to: 0)
    }

    private static func parkCursor(_ controller: LiveCompanionController) {
        let home = CursorHome.shared
        home.homeGeneration &+= 1
        home.orbVisible = false
        home.orbCenterCG = nil
        home.fadeStart = -.infinity
        home.settling = false
        home.isHome = true
        controller.overlayEngine.cursorEngine.hide()
    }

    static func retireComposer(_ controller: LiveCompanionController) {
        let draft = controller.promptText
        controller.stopSession()
        controller.restoreDraft(draft)
        parkCursor(controller)
        controller.clearOverlay()
        controller.dismissAllWidgets()
    }

    private func prepareFlight() {
        // Preserve the same path through a reversal. Reduce Motion fades in place instead of flying.
        guard !flying else { return }
        anchor = reduceMotion ? nil : resolvedDock()
        flight.inPlace = anchor == nil
        if anchor?.tile != nil { DockTileLocator.startFollowing() }
        matchTile()
    }

    /// The flying orb takes the tile's current size, whatever the Dock is doing to it.
    private func matchTile() {
        let icon = anchor?.tile.map { DockGeometry.iconRect(inTile: $0) }
        let art = icon.flatMap { DockIcon.orb(side: $0.width, scale: panel?.backingScaleFactor ?? 2) }
        if flight.icon != art { flight.icon = art }
        let scale = anchor?.tile.map { DockGeometry.orbStartScale(forTile: $0, orbSize: Self.orbSize) } ?? 1
        if flight.startScale != scale { flight.startScale = scale }
    }

    private func followTile() {
        guard anchor?.tile != nil, let tile = DockTileLocator.followed, tile != anchor?.tile else { return }
        anchor?.tile = tile
        anchor?.point = DockGeometry.orbCenter(inTile: tile, scale: panel?.backingScaleFactor ?? 2)
        matchTile()
    }

    private func animate(to value: CGFloat) {
        if leaving {
            leaving = false
            if value > 0, let panel {
                coverDimple(emptyState, .below, panel)
                DockIcon.set(emptyState)
            }
        }
        target = value
        motion = DockFlight(from: flight.progress, to: value, velocity: flight.velocity, scale: flightScale)
        flightStart = CACurrentMediaTime()
        flying = true
        if motion.duration > 0, startDisplayLink() { return }
        finishFlight()
        if displayLink == nil { DockTileLocator.stopFollowing() }
    }

    private final class DisplayLinkProxy: NSObject {
        weak var owner: ComposerPanelController?
        init(_ owner: ComposerPanelController) { self.owner = owner }
        @objc func step(_ link: CADisplayLink) {
            MainActor.assumeIsolated {
                if let owner { owner.step(link) } else { link.invalidate() }
            }
        }
    }

    @discardableResult
    private func startDisplayLink() -> Bool {
        // The panel can leave every display on its way to a hidden Dock. A view link
        // then stops ticking before orderOut, so drive the flight from the display.
        if displayLink != nil { return true }
        guard let screen = panel?.screen ?? NSScreen.main ?? NSScreen.screens.first else { return false }
        let link = screen.displayLink(target: DisplayLinkProxy(self), selector: #selector(DisplayLinkProxy.step(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
        return true
    }

    private func step(_ link: CADisplayLink) {
        followTile()
        if cover.isUp {
            if coverHold.isOver(now: CACurrentMediaTime(), answers: DockTileLocator.answers) { cover.hide() }
            else if isOpen, coverState != emptyState, let panel { coverDimple(emptyState, .below, panel); DockIcon.set(emptyState) }
            else if let tile = anchor?.tile { cover.follow(tile, scale: panel?.backingScaleFactor ?? 2) }
        }
        if leaving {
            // Two turns of the display: what went on screen in one is there before anything in the next.
            leavingTicks += 1
            guard leavingTicks > 2, let panel else { return }
            leave(panel)
            return
        }
        if dragging {
            if CACurrentMediaTime() - lastScrollWallTime > 2.0 {
                finishDrag()
                return
            }
            layout()
            return
        }
        guard flying else {
            if !cover.isUp { stopDisplayLink() }
            return
        }
        let elapsed = link.targetTimestamp - flightStart
        guard elapsed < motion.duration else { finishFlight(); return }
        let sample = motion.sample(at: elapsed)
        flight.progress = sample.progress
        flight.velocity = sample.velocity
        layout()
    }

    private func finishFlight() {
        flight.progress = target
        flight.velocity = 0
        layout()
        flying = false
        if target == 0, let panel {
            // The landed orb and the full icon are the same pixels. The icon's own dimple goes over the orb, the
            // composer leaves behind it, and the cover waits out the Dock.
            coverDimple(.home, .above, panel)
            DockIcon.set(.home)
            let token = closeOrderOutToken &+ 1
            closeOrderOutToken = token
            if flight.inPlace {
                panel.orderOut(nil)
                watchPointer(false)
                CursorHome.shared.orbVisible = false
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.0 / 60) { [weak self] in
                    guard let self, self.closeOrderOutToken == token, !self.isOpen, self.target == 0 else { return }
                    self.panel?.orderOut(nil)
                    self.watchPointer(false)
                    CursorHome.shared.orbVisible = false
                }
            }
        }
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
        DockTileLocator.stopFollowing()
    }

    // MARK: Flight path

    /// Where the Dock tile's orb centre is right now, on whichever display and side the Dock sits:
    /// the exact orb centre inside the live AX tile when Accessibility can see it, else a Dock click
    /// from a moment ago. Nil when unknown: then the composer fades in place instead of flying to a guess.
    private func resolvedDock() -> (point: CGPoint, edge: DockGeometry.Edge, tile: CGRect?)? {
        let screens = NSScreen.screens.map { (frame: $0.frame, visible: $0.visibleFrame) }
        if let tile = DockTileLocator.tileFrame(fresh: true) {
            let edge = DockGeometry.edge(ofTile: tile, screens: screens.map(\.frame))
            return (DockGeometry.orbCenter(inTile: tile, scale: panel?.backingScaleFactor ?? 2), edge, tile)
        }
        if let dockPoint, Date().timeIntervalSince(dockPointAt) < 1.5 {
            let edge = DockGeometry.edgePoint(screens: screens, orientation: DockGeometry.orientationSetting(), pointer: dockPoint).edge
            return (dockPoint, edge, nil)
        }
        return nil
    }

    /// Moves the panel so the orb centre rides a bent path directly out of / into the Dock tile's orb.
    private func layout() {
        guard let panel else { return }
        let p = flight.progress
        let end = CGPoint(x: openOrigin.x + size.width / 2, y: openOrigin.y + size.height - Self.orbCenterFromTop)
        guard let dock = anchor, p != 1 else {
            panel.setFrameOrigin(openOrigin)
            if flight.nudge != .zero { flight.nudge = .zero }
            return
        }
        let center = DockGeometry.point(at: p, from: dock.point, to: end, edge: dock.edge)
        let spot = DockGeometry.snapped(CGPoint(x: center.x - size.width / 2, y: center.y - size.height + Self.orbCenterFromTop))
        panel.setFrameOrigin(spot.origin)
        flight.nudge = spot.rest
    }

    // MARK: Dock tile click

    /// Home while the orb sits in the Dock; out once it leaves; a stop while it is out during a task.
    private var dockState: DockIcon.State {
        guard let panel, panel.isVisible, (isOpen || target > 0 || flight.progress > 0.001) else { return .home }
        return emptyState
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
        guard let panel, panel.isVisible, flight.progress > 0.9, flight.contentWidth <= 420 else { return false }
        let f = panel.frame, at = CGPoint(x: location.x - f.minX, y: f.maxY - location.y)
        guard CGRect(x: f.midX - 180, y: f.maxY - 140, width: 360, height: 140).contains(location), flight.catches(at) else { return false }
        // Over a long draft or approval the fingers are reading, not throwing.
        let scroller = panel.contentView?.hitTest(panel.convertPoint(fromScreen: location))?.enclosingScrollView
        return scroller.map { ($0.documentView?.frame.height ?? 0) <= $0.contentSize.height + 1 } ?? true
    }

    /// Two fingers begin here: a throw to or from the Dock, or a scroll meant for what is underneath?
    func startsThrow(at location: CGPoint, in window: NSWindow?) -> Bool {
        isOverDockTile(location) || (window == nil || window === panel) && isOverComposer(location)
    }

    private func isOverDockTile(_ location: CGPoint) -> Bool {
        if let tile = DockTileLocator.tileFrame() { return tile.insetBy(dx: -6, dy: -6).contains(location) }
        guard Date().timeIntervalSince(dockPointAt) < 30 else { return false }
        guard let dockPoint else { return false }
        return CGRect(x: dockPoint.x - 34, y: dockPoint.y - 34, width: 68, height: 68).contains(location)
    }

    private func handleScroll(_ event: NSEvent) {
        let ending = event.phase.contains(.ended) || event.phase.contains(.cancelled)
        if ending && dragging {
            finishDrag()
            return
        }
        guard event.hasPreciseScrollingDeltas, event.momentumPhase.isEmpty, !reduceMotion else { return }
        // Positive when the fingers move up the trackpad, regardless of natural scrolling.
        let fingerUp = event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY

        if event.phase.contains(.began) {
            let location = NSEvent.mouseLocation
            guard startsThrow(at: location, in: event.window) else { return }
            closeOrderOutToken &+= 1
            prepareFlight()
            flight.velocity = 0
            if let panel, !panel.isVisible {
                appear(panel)
            } else if cover.isUp, let panel {
                coverDimple(emptyState, .below, panel)
                DockIcon.set(emptyState)
            }
            if !flying, flight.progress == 1, let panel { openOrigin = panel.frame.origin }
            dragging = true
            flying = true
            dragStartProgress = flight.progress
            dragDistance = 0
            lastScrollTime = event.timestamp
            lastScrollWallTime = CACurrentMediaTime()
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
            lastScrollWallTime = CACurrentMediaTime()
        }
    }

    private func finishDrag() {
        dragging = false
        // Project where the throw would glide, then commit to the nearer end.
        let projected = flight.progress + flight.velocity * 0.18
        if projected > 0.5 {
            isOpen = true
            CursorHome.shared.orbVisible = true
            panel?.allowKeyFocus = true
            animate(to: 1)
        } else {
            hide()
        }
    }
}

/// The composer panel never steals focus, so its first click must act immediately
/// (Stop in particular) instead of only making the panel key.
public final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    public override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
