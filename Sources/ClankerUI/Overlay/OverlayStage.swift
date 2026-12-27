import AppKit
import Combine
import ClankerCore
import SwiftUI

// MARK: - Per-Display Transparent Click-Through Overlay Panel Manager

/// Creates one transparent, click-through, capture-excluded `NSPanel` per active `NSScreen`,
/// keeping drawing independent of model inference and invalidating on display reconfiguration.
@MainActor
public final class OverlayStageManager {
    private let controller: LiveCompanionController
    private let cursorHome: CursorHome
    private var panelsByDisplayID: [CGDirectDisplayID: NSPanel] = [:]
    private var builtFor: ScreenLayout?
    private var ticker: FrameTicker?
    private var screenObserver: NSObjectProtocol?
    private var recordingObserver: NSObjectProtocol?
    private var hoverMonitors: [Any] = []
    private var cursorRetirementWatch: AnyCancellable?
    private var previousCursorActivity: CursorActivity?
    private var isStarted = false
    private let instanceID = UUID()
    private static var activeInstanceID: UUID?

    public convenience init(controller: LiveCompanionController) {
        self.init(controller: controller, cursorHome: .shared)
    }

    package init(controller: LiveCompanionController, cursorHome: CursorHome) {
        self.controller = controller
        self.cursorHome = cursorHome
    }

    isolated deinit {
        stop()
    }

    public func start() {
        isStarted = true
        Self.activeInstanceID = instanceID
        let home = cursorHome
        controller.orbHomeCG = { [weak home] in home?.orbCenterCG }
        controller.onOverlayActivity = { [weak self] in self?.wakeFrameTicker() }
        cursorHome.onActivity = { [weak self] in self?.wakeFrameTicker() }
        rebuildDisplayPanels()
        observeRecordingVisibility()
        installHoverMonitors()
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    // macOS posts this for a resized Dock or a dimmed screen too. What is under way is the controller's to stop.
                    guard let self, self.builtFor != ScreenLayout.now else { return }
                    self.rebuildDisplayPanels()
                }
            }
        }

        startFrameTicker()
        observeCursorRetirement()
    }

    private func observeCursorRetirement() {
        cursorRetirementWatch?.cancel()
        let active = Publishers.CombineLatest4(
            controller.$cursorActionRevision.removeDuplicates(),
            controller.$isSessionRunning.removeDuplicates(),
            controller.$isUserSpeaking.removeDuplicates(),
            controller.$haltState.map { $0 != .active }.removeDuplicates()
        )
        let strokesDone = controller.frame.$snapshot
            .map { !($0.strokes.contains { !$0.isCancelled && $0.revealedCount < $0.samples.count }) }
            .removeDuplicates()
        let currentActivity = { [weak self] () -> CursorActivity? in
            guard let self else { return nil }
            let retire = CursorRetirement.shouldRetire(
                sessionRunning: self.controller.isSessionRunning || self.controller.isUserSpeaking,
                strokes: self.controller.renderSnapshot.strokes
            )
            return CursorActivity(revision: self.controller.cursorActionRevision, retiring: retire, stopped: self.controller.stoppedByUser)
        }
        previousCursorActivity = currentActivity()
        cursorRetirementWatch = Publishers.CombineLatest(active, strokesDone)
            .map { tuple, done in
                let (revision, running, speaking, stopped) = tuple
                return CursorActivity(revision: revision, retiring: !(running || speaking) && done, stopped: stopped)
            }
            .removeDuplicates()
            // `@Published` emits in `willSet`; hopping one turn onto the main queue ensures
            // `idle()` reads the post-mutation `isSessionRunning` / `haltState` values.
            .receive(on: DispatchQueue.main)
            .sink { [weak self] current in
                guard let self, self.isStarted else { return }
                let previous = self.previousCursorActivity ?? current
                self.previousCursorActivity = current
                let home = self.cursorHome
                let now = max(self.controller.renderSnapshot.timestampSec, LiveClock.monotonicSeconds())
                guard current.update(home, from: previous, now: now) else { return }
                let engine = self.controller.overlayEngine.cursorEngine
                home.retire(
                    stopped: current.stopped,
                    idle: { [weak self] in
                        guard let self else { return true }
                        return CursorRetirement.shouldRetire(
                            sessionRunning: self.controller.isSessionRunning || self.controller.isUserSpeaking,
                            strokes: self.controller.renderSnapshot.strokes
                        )
                    },
                    moving: { engine.hasActiveAnimation() },
                    park: { [weak self] in self?.parkCursor() }
                )
            }
    }

    private func parkCursor() {
        let engine = controller.overlayEngine.cursorEngine
        if let orb = cursorHome.orbCenterCG {
            let off = AgentCursorRenderer.bodyCentreOffset
            _ = engine.moveTo(CGPoint(x: orb.x - off.width, y: orb.y - off.height), preset: .fast, reduceMotion: true)
        }
        engine.hide()
    }

    /// The render loop runs on the display's own refresh (120 Hz on ProMotion) only while something on
    /// the overlay is actively moving, fading, or visible; when completely idle it pauses so Clanker and
    /// WindowServer burn ~0% CPU.
    private func startFrameTicker() {
        ticker?.stop()
        guard let view = panelsByDisplayID[CGMainDisplayID()]?.contentView ?? panelsByDisplayID.values.first?.contentView else { return }
        ticker = FrameTicker(view: view) { [weak self] presentAt in
            guard let self else { return }
            let now = LiveClock.monotonicSeconds() + presentAt
            self.controller.stepRenderClock(nowSec: now)
            self.updateLabelHover()
            if !self.shouldKeepTicking(nowSec: now) {
                self.ticker?.isPaused = true
            }
        }
        if !shouldKeepTicking(nowSec: LiveClock.monotonicSeconds()) {
            ticker?.isPaused = true
        }
    }

    private func wakeFrameTicker() {
        ticker?.isPaused = false
    }

    private func shouldKeepTicking(nowSec: Double) -> Bool {
        if controller.needsOverlayAnimation(at: nowSec) { return true }
        if LabelHover.shared.isDragging { return true }
        let home = cursorHome
        // Keep ticking while the agent cursor is visible on screen, flying home, fading or revealing;
        // parked unseen between turns it needs no frames.
        return home.needsFrames(now: nowSec)
    }

    /// Mouse movement wakes hover-× hit testing only when finished marks exist on screen, so an empty
    /// idle overlay never polls mouse coordinates at 120 Hz.
    private func installHoverMonitors() {
        guard hoverMonitors.isEmpty else { return }
        let handler: (NSEvent) -> Void = { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self,
                      self.controller.overlayEngine.hasInteractiveMarks()
                        || LabelHover.shared.hit != nil
                        || LabelHover.shared.isDragging
                        || self.panelsByDisplayID.values.contains(where: { !$0.ignoresMouseEvents }) else { return }
                let before = LabelHover.shared.hit
                self.updateLabelHover()
                if LabelHover.shared.hit != before {
                    self.controller.stepRenderClock()
                    self.wakeFrameTicker()
                }
            }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged], handler: handler) {
            hoverMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: [.mouseMoved, .leftMouseDragged], handler: { event in
            handler(event)
            return event
        }) {
            hoverMonitors.append(local)
        }
    }

    /// Overlays let clicks through except while the pointer is over a finished label or dragging one,
    /// so its × can be clicked or the label dragged. Checked every frame; nothing else on screen is blocked.
    private func updateLabelHover() {
        let hover = LabelHover.shared
        let m = NSEvent.mouseLocation
        let p = CGPoint(x: m.x, y: controller.primaryDisplayHeight - m.y)
        if hover.isDragging {
            if (NSEvent.pressedMouseButtons & 1) == 0 {
                hover.isDragging = false
            } else {
                for panel in panelsByDisplayID.values {
                    let wantsClicks = panel.frame.contains(m)
                    if panel.ignoresMouseEvents == wantsClicks {
                        panel.ignoresMouseEvents = !wantsClicks
                    }
                }
                return
            }
        }
        let hit = LabelHits.hit(p) { [controller] candidate in
            controller.overlayEngine.hasInteractiveMark(id: candidate.id, isLabel: candidate.isLabel)
        }
        if hover.hit != hit { hover.hit = hit }
        // Showing a × never blocks what's under the pointer; only being on the thing itself (or its ×) does,
        // and only on the display panel under the pointer so other displays stay click-through.
        let takesClicks = hit?.contains(p) == true
        for panel in panelsByDisplayID.values {
            let wantsClicks = takesClicks && panel.frame.contains(m)
            if panel.ignoresMouseEvents == wantsClicks {
                panel.ignoresMouseEvents = !wantsClicks
            }
        }
    }

    /// Current sharing type of each overlay panel (for tests).
    var panelSharingTypes: [NSWindow.SharingType] { panelsByDisplayID.values.map(\.sharingType) }

    /// Apply "Show in Screen Recordings" to every overlay panel right away.
    private func observeRecordingVisibility() {
        guard recordingObserver == nil else { return }
        recordingObserver = NotificationCenter.default.addObserver(
            forName: RecordingVisibility.changed, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for panel in self.panelsByDisplayID.values { panel.sharingType = RecordingVisibility.sharingType }
            }
        }
    }

    public func stop() {
        guard isStarted else { return }
        isStarted = false
        cursorRetirementWatch?.cancel()
        cursorRetirementWatch = nil
        previousCursorActivity = nil
        for monitor in hoverMonitors { NSEvent.removeMonitor(monitor) }
        hoverMonitors.removeAll()
        if let recordingObserver { NotificationCenter.default.removeObserver(recordingObserver) }
        recordingObserver = nil
        ticker?.stop()
        ticker = nil
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
            screenObserver = nil
        }
        for (_, panel) in panelsByDisplayID {
            panel.orderOut(nil)
        }
        panelsByDisplayID.removeAll()
        if Self.activeInstanceID == instanceID {
            Self.activeInstanceID = nil
            controller.onOverlayActivity = nil
            cursorHome.onActivity = nil
            LabelHits.reset()
            LabelHover.shared.hit = nil
            LabelHover.shared.isDragging = false
        }
    }

    public var additionalExcludedWindowNumbers: (() -> Set<CGWindowID>)?

    public func syncExcludedWindows() {
        let extra = additionalExcludedWindowNumbers?() ?? []
        controller.capturePipeline.setExcludedWindowNumbers(overlayWindowNumbers.union(extra))
    }

    public var overlayWindowNumbers: Set<CGWindowID> {
        Set(panelsByDisplayID.values.compactMap { panel in
            panel.windowNumber > 0 ? CGWindowID(panel.windowNumber) : nil
        })
    }

    /// Top-left of a display in global CG coordinates (origin at the primary display's top-left,
    /// y down) from its AppKit frame (origin bottom-left, y up). Works for any arrangement:
    /// displays above, below, left (negative x) and rotated portrait ones.
    nonisolated static func cgOrigin(ofScreenFrame frame: CGRect, primaryHeight: CGFloat) -> CGPoint {
        CGPoint(x: frame.origin.x, y: primaryHeight - frame.maxY)
    }

    public func rebuildDisplayPanels() {
        for (_, panel) in panelsByDisplayID {
            panel.orderOut(nil)
        }
        panelsByDisplayID.removeAll()
        LabelHits.reset()
        LabelHover.shared.hit = nil
        LabelHover.shared.isDragging = false
        builtFor = .now

        let screens = NSScreen.screens
        let primaryHeight = screens.first?.frame.height ?? 1080
        controller.primaryDisplayHeight = primaryHeight

        for screen in screens {
            let displayID = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
            let frame = screen.frame
            // Convert AppKit bottom-left screen origin to CG top-left origin (single flip!)
            let cgOrigin = Self.cgOrigin(ofScreenFrame: frame, primaryHeight: primaryHeight)

            let panel = NSPanel(
                contentRect: frame,
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            panel.isOpaque = false
            panel.backgroundColor = .clear
            panel.hasShadow = false
            panel.ignoresMouseEvents = true
            panel.level = .statusBar
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
            panel.sharingType = RecordingVisibility.sharingType

            let hostView = FirstMouseHostingView(
                rootView: LiveDisplayOverlayHost(
                    controller: controller,
                    frame: controller.frame,
                    stageOriginCG: cgOrigin
                )
            )
            hostView.frame = CGRect(origin: .zero, size: frame.size)
            // Invisible to accessibility so hit tests at a point reach the app underneath.
            hostView.setAccessibilityElement(false)
            hostView.setAccessibilityChildren([])
            panel.setAccessibilityElement(false)
            panel.contentView = hostView
            panel.orderFrontRegardless()
            panelsByDisplayID[displayID] = panel
        }

        syncExcludedWindows()
        if isStarted { startFrameTicker() }   // follow the (new) primary display's refresh
        // Labels that move out of each other's way stay on their own display.
        controller.overlayEngine.displayBoundsCG = screens.map {
            CGRect(origin: Self.cgOrigin(ofScreenFrame: $0.frame, primaryHeight: primaryHeight), size: $0.frame.size)
        }
    }
}

/// When the agent's cursor goes away: once the session has ended (done, Stop or takeover) and any
/// queued pen strokes have finished drawing, it rests a beat, fades where it is and stays there unseen
/// through the between-turn grace (see `CursorHome.retire`). The next action brings it back. Drawings stay.
struct CursorActivity: Equatable {
    let revision: UInt64
    let retiring: Bool
    var stopped = false

    /// True when retirement should (re)start: work just ended, a new action ended it, or Stop came while
    /// it was already idle (which changes nothing else the overlay watches).
    @MainActor
    func update(_ home: CursorHome, from previous: Self, now: Double) -> Bool {
        // Conversation alone must neither lift a parked cursor nor interrupt a landing.
        if revision != previous.revision { home.leave(now: now) }
        guard retiring, !home.isHome,
              revision != previous.revision || !previous.retiring || (stopped && !previous.stopped) else { return false }
        home.homeGeneration &+= 1
        return true
    }
}

enum CursorRetirement {
    static let fadeSec = 0.3
    /// Still-pointer beat before it fades after work, the fade itself, and the fade back in.
    static let holdSec = 0.4, settleFadeSec = 0.2, revealSec = 0.16

    struct Timing {
        var hold = holdSec, fade = settleFadeSec
        var grace = restBeforeHome(stoppedByUser: false), stopGrace = restBeforeHome(stoppedByUser: true)
        static let live = Timing()
    }

    static func shouldRetire(sessionRunning: Bool, strokes: [RenderedInkStroke]) -> Bool {
        !sessionRunning && !strokes.contains { !$0.isCancelled && $0.revealedCount < $0.samples.count }
    }

    /// How long the cursor stays parked (faded) where it last acted before going home: long enough that
    /// back-to-back steps and spoken follow-ups pick up right there without returning to the orb; short after Stop.
    static func restBeforeHome(stoppedByUser: Bool) -> Double { stoppedByUser ? 0.5 : 6.5 }

    static func opacity(fadeStart: Double?, now: Double, duration: Double = fadeSec) -> Double {
        guard let fadeStart else { return 1 }
        return 1 - min(1, max(0, (now - fadeStart) / duration))
    }
}

/// Finished labels and drawings in global CG coordinates, per display, as last drawn, so each can be
/// closed with its own × at its top-left corner. Hovering anywhere over one shows its ×. Labels and
/// filled shapes also take clicks anywhere on them; an outline only on its line and its ×, so a circle
/// drawn round a button shows its × but never blocks clicking that button.
enum LabelHits {
    struct Hit: Equatable {
        var id: String
        var rect: CGRect
        var isLabel: Bool
        /// Set for outlines: hovering counts within `reach` of this line.
        var outline: [CGPoint]? = nil
        var reach: CGFloat = 10
        /// Where the × sits; the spot around it always counts, so the × stays reachable.
        var closeAt: CGPoint

        /// Hovering here shows the ×: anywhere over it, or on the × itself.
        func shows(_ p: CGPoint) -> Bool {
            onClose(p) || rect.insetBy(dx: -LabelHits.slop, dy: -LabelHits.slop).contains(p)
        }

        /// Clicks here go to it (its × or dragging it) instead of whatever is underneath.
        func contains(_ p: CGPoint) -> Bool {
            if onClose(p) { return true }
            guard let line = outline, line.count > 1 else { return rect.insetBy(dx: -LabelHits.slop, dy: -LabelHits.slop).contains(p) }
            return zip(line, line.dropFirst()).contains { LabelHits.distance(p, $0, $1) <= reach }
        }

        private func onClose(_ p: CGPoint) -> Bool { hypot(p.x - closeAt.x, p.y - closeAt.y) <= 14 }
    }

    nonisolated(unsafe) private static var byDisplay: [String: [Hit]] = [:]
    private static let lock = NSLock()
    /// Room around a pill that still counts as on it, so the × at its corner is reachable.
    static let slop: CGFloat = 12

    static func set(display origin: CGPoint, _ hits: [Hit]) {
        lock.withLock { byDisplay["\(origin.x),\(origin.y)"] = hits }
    }

    /// The topmost thing hovered at the point (labels draw above drawings); its × shows.
    static func hit(_ p: CGPoint, where valid: (Hit) -> Bool = { _ in true }) -> Hit? {
        lock.withLock {
            let all = byDisplay.values.flatMap { $0 }.filter(valid)
            return all.last { $0.isLabel && $0.shows(p) } ?? all.last { !$0.isLabel && $0.shows(p) }
        }
    }

    static func reset() { lock.withLock { byDisplay.removeAll() } }

    static func remove(id: String) {
        lock.withLock {
            for key in byDisplay.keys {
                byDisplay[key]?.removeAll { $0.id == id }
            }
        }
    }

    /// The × itself: a small white disc with a soft shadow.
    static func drawCloseMark(at c: CGPoint, context: inout GraphicsContext) {
        let disc = Path(ellipseIn: CGRect(x: c.x - 10, y: c.y - 10, width: 20, height: 20))
        context.drawLayer { layer in
            layer.addFilter(.shadow(color: .black.opacity(0.22), radius: 4, y: 1))
            layer.fill(disc, with: .color(Color(white: 0.985)))
        }
        context.draw(Text(Image(systemName: "xmark")).font(.system(size: 9, weight: .bold)).foregroundStyle(Color(white: 0.1)), at: c)
    }

    static func distance(_ p: CGPoint, _ a: CGPoint, _ b: CGPoint) -> CGFloat {
        let dx = b.x - a.x, dy = b.y - a.y, len2 = dx * dx + dy * dy
        let t = len2 > 0 ? max(0, min(1, ((p.x - a.x) * dx + (p.y - a.y) * dy) / len2)) : 0
        return hypot(p.x - (a.x + t * dx), p.y - (a.y + t * dy))
    }

    /// A finished, visible drawing as something that can be closed.
    static func hit(for stroke: RenderedInkStroke) -> Hit? {
        guard !stroke.isCancelled, stroke.revealedCount >= stroke.samples.count else { return nil }
        let pts = stroke.visibleSamples.map(\.point)
        guard pts.count > 1 else { return nil }
        let xs = pts.map(\.x), ys = pts.map(\.y)
        let rect = CGRect(x: xs.min()!, y: ys.min()!, width: xs.max()! - xs.min()!, height: ys.max()! - ys.min()!)
        let solid = stroke.fillHex != nil || stroke.kind == .fill || stroke.highlighter
        // The × sits on the drawing at its top-left, as a label's sits on its own corner: the point of the
        // stroke nearest the top-left of its bounds (a box's corner, a ring's upper-left curve).
        let corner = CGPoint(x: rect.minX, y: rect.minY)
        let closeAt = pts.min { hypot($0.x - corner.x, $0.y - corner.y) < hypot($1.x - corner.x, $1.y - corner.y) } ?? corner
        return Hit(id: stroke.id, rect: rect, isLabel: false, outline: solid ? nil : pts,
                   reach: max(10, stroke.style.strokeWidth / 2 + 8), closeAt: closeAt)
    }
}

final class LabelHover: ObservableObject {
    @MainActor static let shared = LabelHover()
    @Published var hit: LabelHits.Hit?
    @Published var isDragging = false
}

/// Where the × is clicked and the drag handle on the label or drawing under the pointer: clicking × removes just that one,
/// and dragging a label pill moves it freely anywhere on screen.
private struct LabelCloseButton: View {
    let controller: LiveCompanionController
    let stageOriginCG: CGPoint
    @ObservedObject private var hover = LabelHover.shared
    @State private var dragStartAnchorCG: CGPoint?

    var body: some View {
        GeometryReader { geo in
            if let hit = hover.hit,
               CGRect(origin: stageOriginCG, size: geo.size).intersects(hit.rect) || CGRect(origin: stageOriginCG, size: geo.size).contains(hit.closeAt) {
                ZStack(alignment: .topLeading) {
                    if hit.isLabel {
                        Color.clear
                            .frame(width: max(28, hit.rect.width), height: max(24, hit.rect.height))
                            .contentShape(Rectangle())
                            .position(x: hit.rect.midX - stageOriginCG.x, y: hit.rect.midY - stageOriginCG.y)
                            .gesture(
                                DragGesture(minimumDistance: 3, coordinateSpace: .global)
                                    .onChanged { value in
                                        if dragStartAnchorCG == nil {
                                            dragStartAnchorCG = controller.overlayEngine.label(id: hit.id)?.anchorCG
                                                ?? CGPoint(x: hit.rect.midX, y: hit.rect.midY)
                                            LabelHover.shared.isDragging = true
                                        }
                                        guard let start = dragStartAnchorCG else { return }
                                        let next = CGPoint(
                                            x: start.x + value.translation.width,
                                            y: start.y + value.translation.height
                                        )
                                        controller.overlayEngine.moveLabel(id: hit.id, toCG: next)
                                        controller.redrawOverlay()
                                    }
                                    .onEnded { _ in
                                        dragStartAnchorCG = nil
                                        LabelHover.shared.isDragging = false
                                    }
                            )
                    }
                    Button {
                        if hit.isLabel { controller.overlayEngine.dismissLabel(id: hit.id) }
                        else { controller.overlayEngine.removeAnnotations { id, _ in id == hit.id } }
                        LabelHits.remove(id: hit.id)
                        dragStartAnchorCG = nil
                        LabelHover.shared.isDragging = false
                        LabelHover.shared.hit = nil
                        controller.redrawOverlay()
                    } label: {
                        // The × is drawn with its label on the canvas; this is only where it's clicked.
                        Color.clear.frame(width: 20, height: 20).contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(hit.isLabel ? "Close label" : "Remove drawing")
                    .position(x: hit.closeAt.x - stageOriginCG.x, y: hit.closeAt.y - stageOriginCG.y)
                    .id(hit.id)
                }
            }
        }
        .transaction { $0.animation = nil }
        .onChange(of: hover.isDragging) { _, dragging in
            if !dragging { dragStartAnchorCG = nil }
        }
        .onChange(of: hover.hit?.id) { _, _ in
            dragStartAnchorCG = nil
        }
    }
}

private struct LiveDisplayOverlayHost: View {
    let controller: LiveCompanionController
    /// The per-frame picture; only this makes the overlay redraw every frame.
    @ObservedObject var frame: OverlayFrame
    let stageOriginCG: CGPoint
    @ObservedObject private var home = CursorHome.shared
    @ObservedObject private var hover = LabelHover.shared
    @State private var composerShowsReviewCard: Bool

    init(controller: LiveCompanionController, frame: OverlayFrame, stageOriginCG: CGPoint) {
        self.controller = controller
        self.frame = frame
        self.stageOriginCG = stageOriginCG
        _composerShowsReviewCard = State(initialValue: controller.composerShowsReviewCard)
    }

    var body: some View {
        OverlayCanvasView(
            snapshot: frame.snapshot,
            stageOriginCG: stageOriginCG,
            cursorOpacity: home.opacity(now: frame.snapshot.timestampSec),
            cursorScale: home.flightScale(now: frame.snapshot.timestampSec),
            reduceMotion: controller.effectiveReduceMotion,
            closeMarkFor: hover.hit?.id,
            composerShowsReviewCard: composerShowsReviewCard
        )
        .onReceive(controller.$composerShowsReviewCard.removeDuplicates()) { shows in
            if composerShowsReviewCard != shows { composerShowsReviewCard = shows }
        }
        .overlay(alignment: .topLeading) { LabelCloseButton(controller: controller, stageOriginCG: stageOriginCG) }
    }
}

/// A display link on an overlay view: calls back once per refresh with how far ahead the frame will be
/// shown.
@MainActor
final class FrameTicker: NSObject {
    private var link: CADisplayLink?
    private let step: (Double) -> Void

    var isPaused: Bool {
        get { link?.isPaused ?? true }
        set { link?.isPaused = newValue }
    }

    init(view: NSView, step: @escaping (Double) -> Void) {
        self.step = step
        super.init()
        let link = view.displayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    @objc private func tick(_ link: CADisplayLink) {
        step(max(0, link.targetTimestamp - CACurrentMediaTime()))
    }

    func stop() {
        link?.invalidate()
        link = nil
    }
}
