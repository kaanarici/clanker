import CoreGraphics
import Foundation

/// A pause before a consequential action: a pill on the target ("Tab to post") with a countdown
/// ring. Pressing Tab approves; Stop or Esc cancels. If the time runs out nothing happens: only an
/// explicit approval lets the action through.
public struct ConfirmPromptState: Equatable, Identifiable, Sendable {
    public enum Outcome: Equatable, Sendable { case waiting, approved, elapsed, cancelled }

    public let id: String
    public let anchorCG: CGPoint
    public let text: String
    public let createdAtSec: Double
    public let durationSec: Double
    public var outcome: Outcome
    public var resolvedAtSec: Double?
    /// Optional target button rect in CG desktop coordinates for the recessed pressed-well frame.
    public var targetRectCG: CGRect? = nil
    /// Owner helper id (nil = main agent) and identity accent color.
    public var ownerID: String? = nil
    public var accentColor: AgentColor = .cobalt

    /// 0 at presentation, 1 at the deadline.
    public func progress(at now: Double) -> Double {
        guard durationSec > 0 else { return 1 }
        let end = resolvedAtSec ?? now
        return min(1, max(0, (end - createdAtSec) / durationSec))
    }

    /// The action may proceed only after an explicit approval.
    public var allowsAction: Bool { outcome == .approved }
}

public struct OverlayRenderSnapshot: Equatable, Sendable {
    public let cursor: CursorState
    public let ripples: [ClickRipple]
    public let strokes: [RenderedInkStroke]
    public let labels: [CalloutLabelState]
    public let timestampSec: Double
    public var confirms: [ConfirmPromptState] = []
    public var frosts: [FrostSpotlightState] = []
    public var helpers: [HelperCursorState] = []
}

/// Manages local ink playback, label reveal clocks, frost spotlights, helper shards, and pointer motion.
public final class OverlayStageEngine: @unchecked Sendable {
    public static let labelPenLandingSec: Double = 0.25
    public static let labelCharactersPerSec: Double = 60

    private struct HelperRecord {
        let id: String
        var name: String
        var color: AgentColor
        var phase: HelperPhase
        let engine: CursorMotionEngine
        let spawnedAtSec: Double
        var phaseChangedAtSec: Double
        var orbOriginCG: CGPoint?
        var returningToOrb: Bool = false
        var returnStartedAtSec: Double? = nil
    }

    private let lock = NSLock()
    public let cursorEngine: CursorMotionEngine

    private var strokes: [RenderedInkStroke] = []
    private var labels: [CalloutLabelState] = []
    private var confirms: [ConfirmPromptState] = []
    private var frosts: [FrostSpotlightState] = []
    private var helperRecords: [HelperRecord] = []
    /// Display bounds in global CG points, provided by the overlay, so moved labels stay on their display.
    public var displayBoundsCG: [CGRect] {
        get { lock.withLock { displays } }
        set {
            lock.withLock {
                displays = newValue
                for h in helperRecords { h.engine.setDisplays(newValue) }
            }
            cursorEngine.setDisplays(newValue)
        }
    }
    private var displays: [CGRect] = []

    /// Approximate on-screen size of a label pill (matches the renderer's padding and wrap width).
    public static func estimatedLabelSize(_ text: String, fontSize: CGFloat) -> CGSize {
        let lineWidth = min(420, CGFloat(text.count) * fontSize * 0.56)
        let lines = max(1, ceil(CGFloat(text.count) * fontSize * 0.56 / 420))
        return CGSize(width: lineWidth + fontSize * 1.9, height: lines * (fontSize * 1.32).rounded() + fontSize * 0.6)
    }

    /// Centre-anchored rect of a label.
    static func labelRect(anchor: CGPoint, size: CGSize) -> CGRect {
        CGRect(x: anchor.x - size.width / 2, y: anchor.y - size.height / 2, width: size.width, height: size.height)
    }

    /// Where a new label goes: its own spot if free, else the nearest free spot just below, above,
    /// right or left (then a little further), on the same display and on screen.
    public static func freeAnchor(for anchor: CGPoint, size: CGSize, avoiding taken: [CGRect], displays: [CGRect]) -> CGPoint {
        let gap: CGFloat = 8
        let home = displays.first { $0.contains(anchor) }
        func fits(_ a: CGPoint) -> Bool {
            let r = labelRect(anchor: a, size: size)
            if let home, !home.contains(r) { return false }
            return !taken.contains { $0.insetBy(dx: -gap / 2, dy: -gap / 2).intersects(r) }
        }
        if fits(anchor) { return anchor }
        let dy = size.height + gap, dx = size.width / 2 + gap
        for step in 1...4 {
            let k = CGFloat(step)
            for c in [CGPoint(x: anchor.x, y: anchor.y + dy * k), CGPoint(x: anchor.x, y: anchor.y - dy * k),
                      CGPoint(x: anchor.x + dx * k, y: anchor.y), CGPoint(x: anchor.x - dx * k, y: anchor.y)] where fits(c) {
                return c
            }
        }
        return anchor
    }

    /// Rects of visible labels and platters (caller holds the lock).
    private func occupiedLabelRects() -> [CGRect] {
        labels.filter { !$0.isCancelled }.map { label in
            label.platterRect ?? Self.labelRect(anchor: label.anchorCG,
                                                size: Self.estimatedLabelSize(label.fullText, fontSize: label.fontSize))
        }
    }

    private func insidePlatter(_ point: CGPoint) -> Bool {
        labels.contains { !$0.isCancelled && ($0.platterRect?.contains(point) ?? false) }
    }
    /// How long a resolved prompt lingers to show its outcome before it is removed.
    public static let confirmLingerSec: Double = 0.6

    /// Present a confirmation on a target. Replaces any prompt with the same id.
    public func presentConfirm(id: String, anchorCG: CGPoint, text: String, durationMS: Int,
                               targetRectCG: CGRect? = nil, ownerID: String? = nil,
                               accentColor: AgentColor = .cobalt,
                               nowSec: Double = LiveClock.monotonicSeconds()) {
        lock.lock(); defer { lock.unlock() }
        confirms.removeAll { $0.id == id }
        confirms.append(ConfirmPromptState(id: id, anchorCG: anchorCG, text: text, createdAtSec: nowSec,
                                           durationSec: max(0.2, Double(durationMS) / 1000), outcome: .waiting,
                                           resolvedAtSec: nil, targetRectCG: targetRectCG,
                                           ownerID: ownerID, accentColor: accentColor))
    }

    /// Approve (click or Tab) or cancel (Stop, Esc) a waiting prompt. Returns the outcome, or nil if none waits.
    @discardableResult
    public func resolveConfirm(id: String? = nil, approved: Bool, nowSec: Double = LiveClock.monotonicSeconds()) -> ConfirmPromptState.Outcome? {
        lock.lock(); defer { lock.unlock() }
        guard let i = confirms.lastIndex(where: { $0.outcome == .waiting && (id == nil || $0.id == id) }) else { return nil }
        confirms[i].outcome = approved ? .approved : .cancelled
        confirms[i].resolvedAtSec = nowSec
        return confirms[i].outcome
    }

    /// Stop or clearing never leaves a prompt that could continue on its own. Caller holds the lock.
    private func cancelWaitingConfirms(nowSec: Double = LiveClock.monotonicSeconds()) {
        for i in confirms.indices where confirms[i].outcome == .waiting {
            confirms[i].outcome = .cancelled
            confirms[i].resolvedAtSec = nowSec
        }
    }

    /// The current state of a prompt, for the controller to gate its action on.
    public func confirmState(id: String) -> ConfirmPromptState? {
        lock.lock(); defer { lock.unlock() }
        return confirms.first { $0.id == id }
    }
    private var lastTickSec: Double = LiveClock.monotonicSeconds()

    public init(cursorEngine: CursorMotionEngine = CursorMotionEngine()) {
        self.cursorEngine = cursorEngine
    }

    public func upsertStroke(
        id: String,
        kind: InkPrimitiveKind,
        pointsCG: [CGPoint],
        style: InkStyle,
        isFinalized: Bool,
        fillHex: String? = nil,
        highlighter: Bool = false,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt,
        reduceMotion: Bool = false,
        nowSec: Double = LiveClock.monotonicSeconds()
    ) {
        lock.lock()
        defer { lock.unlock() }

        let expanded: [CGPoint]
        switch kind {
        case .circle where pointsCG.count == 2:
            let rect = CGRect(
                x: min(pointsCG[0].x, pointsCG[1].x),
                y: min(pointsCG[0].y, pointsCG[1].y),
                width: abs(pointsCG[1].x - pointsCG[0].x),
                height: abs(pointsCG[1].y - pointsCG[0].y)
            )
            expanded = InkPenPhysics.ellipseControlPoints(in: rect)
        case .rect where pointsCG.count == 2, .box where pointsCG.count == 2:
            let rect = CGRect(
                x: min(pointsCG[0].x, pointsCG[1].x),
                y: min(pointsCG[0].y, pointsCG[1].y),
                width: abs(pointsCG[1].x - pointsCG[0].x),
                height: abs(pointsCG[1].y - pointsCG[0].y)
            )
            expanded = InkPenPhysics.rectControlPoints(in: rect)
        default:
            expanded = pointsCG
        }

        let resampled = InkPenPhysics.resampleByDistance(expanded, step: 4.0)
        let smoothed = InkPenPhysics.smoothPoints(resampled, smoothing: style.smoothing)
        let samples = InkPenPhysics.buildRibbonSamples(
            from: smoothed,
            baseWidth: style.strokeWidth,
            baseOpacity: style.opacity,
            liftOff: isFinalized
        )

        if let idx = strokes.firstIndex(where: { $0.id == id }) {
            let prevRevealed = strokes[idx].revealedCount
            if strokes[idx].rawControlPoints != pointsCG || strokes[idx].kind != kind {
                strokes[idx].erasedSamples.removeAll()
            }
            strokes[idx].kind = kind
            strokes[idx].style = style
            strokes[idx].rawControlPoints = pointsCG
            strokes[idx].resampledPoints = smoothed
            strokes[idx].samples = samples
            strokes[idx].isFinalized = isFinalized
            strokes[idx].fillHex = fillHex
            strokes[idx].highlighter = highlighter
            if strokes[idx].samples.count != samples.count { strokes[idx].erasedSamples = [] }
            if reduceMotion {
                strokes[idx].revealedCount = samples.count
            } else {
                strokes[idx].revealedCount = min(samples.count, max(prevRevealed, 1))
            }
            if isFinalized && strokes[idx].completedAtSec == nil {
                strokes[idx].completedAtSec = nowSec
            }
        } else {
            let initialReveal = reduceMotion ? samples.count : min(samples.count, 2)
            strokes.append(
                RenderedInkStroke(
                    id: id,
                    kind: kind,
                    style: style,
                    rawControlPoints: pointsCG,
                    resampledPoints: smoothed,
                    samples: samples,
                    revealedCount: initialReveal,
                    isFinalized: isFinalized,
                    isCancelled: false,
                    cancelFade: 1.0,
                    createdAtSec: nowSec,
                    completedAtSec: isFinalized ? nowSec : nil,
                    fillHex: fillHex,
                    highlighter: highlighter,
                    ownerID: ownerID,
                    accentColor: accentColor
                )
            )
        }
    }

    // MARK: - Frost Spotlights

    public func upsertFrost(
        id: String,
        targetRectCG: CGRect,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt,
        nowSec: Double = LiveClock.monotonicSeconds()
    ) {
        lock.lock(); defer { lock.unlock() }
        let normalized = targetRectCG.standardized
        guard normalized.width >= 4, normalized.height >= 4 else { return }
        if let idx = frosts.firstIndex(where: { $0.id == id }) {
            frosts[idx].targetRectCG = normalized
            frosts[idx].isCancelled = false
            frosts[idx].cancelFade = 1.0
            frosts[idx].accentColor = accentColor
        } else {
            frosts.append(FrostSpotlightState(
                id: id,
                targetRectCG: normalized,
                createdAtSec: nowSec,
                isCancelled: false,
                cancelFade: 1.0,
                ownerID: ownerID,
                accentColor: accentColor
            ))
        }
    }

    // MARK: - Helper Shard Cursors

    public func registerHelper(
        id: String,
        name: String,
        color: AgentColor,
        orbOriginCG: CGPoint?,
        nowSec: Double = LiveClock.monotonicSeconds()
    ) {
        lock.lock(); defer { lock.unlock() }
        helperRecords.removeAll { $0.id == id }
        let start = orbOriginCG ?? displays.first.map { CGPoint(x: $0.midX, y: $0.maxY - 96) } ?? CGPoint(x: 640, y: 640)
        let engine = CursorMotionEngine(initialPositionCG: start)
        engine.setDisplays(displays)
        engine.snapToDrawingPoint(start)
        helperRecords.append(HelperRecord(
            id: id,
            name: name,
            color: color,
            phase: .spawning,
            engine: engine,
            spawnedAtSec: nowSec,
            phaseChangedAtSec: nowSec,
            orbOriginCG: orbOriginCG
        ))
    }

    public func setHelperPhase(id: String, phase: HelperPhase, nowSec: Double = LiveClock.monotonicSeconds()) {
        lock.lock(); defer { lock.unlock() }
        guard let idx = helperRecords.firstIndex(where: { $0.id == id }) else { return }
        if helperRecords[idx].phase != phase {
            helperRecords[idx].phase = phase
            helperRecords[idx].phaseChangedAtSec = nowSec
        }
    }

    public func moveHelperCursor(
        id: String,
        to targetCG: CGPoint,
        preset: CursorSpeedPreset = .balanced,
        reduceMotion: Bool = false
    ) {
        let engine: CursorMotionEngine? = lock.withLock { helperRecords.first(where: { $0.id == id })?.engine }
        _ = engine?.moveTo(targetCG, preset: preset, reduceMotion: reduceMotion)
    }

    public func emitHelperClickRipple(id: String, at pointCG: CGPoint, isRightClick: Bool = false, nowSec: Double = LiveClock.monotonicSeconds()) {
        let engine: CursorMotionEngine? = lock.withLock { helperRecords.first(where: { $0.id == id })?.engine }
        engine?.emitClickRipple(at: pointCG, isRightClick: isRightClick, nowSec: nowSec)
    }

    public func retireHelper(id: String, toOrbCG: CGPoint? = nil, reduceMotion: Bool = false, nowSec: Double = LiveClock.monotonicSeconds()) {
        let target: (CursorMotionEngine, CGPoint?)? = lock.withLock {
            guard let idx = helperRecords.firstIndex(where: { $0.id == id }) else { return nil }
            helperRecords[idx].returningToOrb = true
            helperRecords[idx].returnStartedAtSec = nowSec
            helperRecords[idx].phase = .stopping
            helperRecords[idx].phaseChangedAtSec = nowSec
            let dest = toOrbCG ?? helperRecords[idx].orbOriginCG
            return (helperRecords[idx].engine, dest)
        }
        if let (engine, dest) = target, let dest {
            _ = engine.moveTo(dest, preset: .fast, reduceMotion: reduceMotion)
        }
    }

    /// Cancels every visual owned by one helper (its strokes, labels, frosts, waiting confirms, and cursor).
    public func cancelOwner(_ ownerID: String, toOrbCG: CGPoint? = nil, reduceMotion: Bool = false, nowSec: Double = LiveClock.monotonicSeconds()) {
        lock.lock()
        for i in strokes.indices where strokes[i].ownerID == ownerID { strokes[i].isCancelled = true }
        for i in labels.indices where labels[i].ownerID == ownerID { labels[i].isCancelled = true }
        for i in frosts.indices where frosts[i].ownerID == ownerID { frosts[i].isCancelled = true }
        for i in confirms.indices where confirms[i].ownerID == ownerID && confirms[i].outcome == .waiting {
            confirms[i].outcome = .cancelled
            confirms[i].resolvedAtSec = nowSec
        }
        lock.unlock()
        retireHelper(id: ownerID, toOrbCG: toOrbCG, reduceMotion: reduceMotion, nowSec: nowSec)
    }

    /// Eraser: removes ink under a path (`radius` around each point) and fades labels anchored there.
    /// Returns how many strokes or labels it touched.
    @discardableResult
    public func erase(alongCG path: [CGPoint], radius: CGFloat) -> Int {
        lock.lock()
        defer { lock.unlock() }
        guard !path.isEmpty, radius > 0 else { return 0 }
        // Model paths often contain just the endpoints of a long swipe.
        func hit(_ p: CGPoint) -> Bool {
            var a = path[0]
            if hypot(p.x - a.x, p.y - a.y) <= radius { return true }
            for b in path.dropFirst() {
                let dx = b.x - a.x, dy = b.y - a.y
                let lengthSquared = dx * dx + dy * dy
                guard lengthSquared > 0 else { continue }
                let projection = ((p.x - a.x) * dx + (p.y - a.y) * dy) / lengthSquared
                let t = min(1, max(0, projection))
                if hypot(p.x - a.x - t * dx, p.y - a.y - t * dy) <= radius { return true }
                a = b
            }
            return false
        }
        var touched = 0
        for i in strokes.indices {
            var removed = false
            for (j, sample) in strokes[i].samples.enumerated() where !strokes[i].erasedSamples.contains(j) && hit(sample.point) {
                strokes[i].erasedSamples.insert(j)
                removed = true
            }
            if removed { touched += 1 }
            if strokes[i].erasedSamples.count >= strokes[i].samples.count { strokes[i].isCancelled = true }
        }
        for i in labels.indices where !labels[i].isCancelled && hit(labels[i].anchorCG) {
            labels[i].isCancelled = true
            touched += 1
        }
        return touched
    }

    public func upsertLabel(
        id: String,
        anchorCG: CGPoint,
        text: String,
        colorHex: String = "#FFFFFF",
        fontSize: CGFloat = 15,
        emphasized: Bool = false,
        platterRect: CGRect? = nil,
        platterTintHex: String? = nil,
        fontName: String? = nil,
        platterCornerRadius: CGFloat? = nil,
        style: LabelStyle? = nil,
        moveTo: CGPoint? = nil,
        tetherAnchorCG: CGPoint? = nil,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt,
        reduceMotion: Bool = false,
        nowSec: Double = LiveClock.monotonicSeconds()
    ) {
        lock.lock()
        defer { lock.unlock() }
        if let idx = labels.firstIndex(where: { $0.id == id }) {
            let old = labels[idx]
            let newStyle = style ?? old.style
            let newAnchor = moveTo ?? old.anchorCG
            if old.fontSize != fontSize || old.colorHex != colorHex || old.style != newStyle || old.anchorCG != newAnchor {
                labels[idx].restyledAtSec = nowSec
                labels[idx].previousFontSize = old.fontSize
                labels[idx].previousColorHex = old.colorHex
                labels[idx].previousAnchorCG = old.anchorCG
            }
            labels[idx].style = newStyle
            labels[idx].anchorCG = newAnchor
            if moveTo != nil || tetherAnchorCG != nil || newStyle == .plain || platterRect != nil {
                labels[idx].tetherAnchorCG = tetherAnchorCG
            }
            labels[idx].fullText = text
            labels[idx].colorHex = colorHex
            labels[idx].fontSize = fontSize
            labels[idx].emphasized = emphasized
            labels[idx].platterRect = platterRect
            labels[idx].platterTintHex = platterTintHex
            labels[idx].fontName = fontName
            labels[idx].platterCornerRadius = platterCornerRadius
            if reduceMotion {
                labels[idx].revealedCharacters = text.count
                labels[idx].writtenInstantly = true
            }
        } else {
            // Unasked overlap: a new label moves to the nearest free spot. Labels placed inside a
            // panel (deliberate stacking) and platters keep the position they were given.
            let placedAnchor = platterRect != nil || insidePlatter(anchorCG)
                ? anchorCG
                : Self.freeAnchor(for: anchorCG, size: Self.estimatedLabelSize(text, fontSize: fontSize),
                                  avoiding: occupiedLabelRects(), displays: displays)
            labels.append(
                CalloutLabelState(
                    id: id,
                    anchorCG: placedAnchor,
                    fullText: text,
                    revealedCharacters: reduceMotion ? text.count : 0,
                    createdAtSec: nowSec,
                    opacity: 1.0,
                    isCancelled: false,
                    colorHex: colorHex,
                    fontSize: fontSize,
                    emphasized: emphasized,
                    platterRect: platterRect,
                    platterTintHex: platterTintHex,
                    writtenInstantly: reduceMotion,
                    fontName: fontName,
                    platterCornerRadius: platterCornerRadius,
                    style: style ?? .light,
                    tetherAnchorCG: tetherAnchorCG,
                    ownerID: ownerID,
                    accentColor: accentColor
                )
            )
        }
    }

    public func label(id: String) -> CalloutLabelState? {
        lock.lock()
        defer { lock.unlock() }
        return labels.first { $0.id == id && !$0.isCancelled }
    }

    /// Moves an existing label directly to `anchorCG` (used when the user drags a label on screen).
    public func moveLabel(id: String, toCG anchorCG: CGPoint) {
        lock.lock()
        defer { lock.unlock() }
        guard let idx = labels.firstIndex(where: { $0.id == id && !$0.isCancelled }) else { return }
        labels[idx].anchorCG = anchorCG
        labels[idx].previousAnchorCG = nil
    }

    /// The person closed a label with its ×: it fades out like any cancelled label.
    public func dismissLabel(id: String) {
        lock.lock()
        defer { lock.unlock() }
        for i in labels.indices where labels[i].id == id { labels[i].isCancelled = true }
    }

    /// Immediately halts active strokes and marks them cancelled (zero additional points are drawn).
    public func cancelActiveInProgress(immediateRemove: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        cursorEngine.haltImmediately()
        cancelWaitingConfirms()
        if immediateRemove {
            strokes.removeAll { !$0.isFinalized || $0.revealedCount < $0.samples.count }
            labels.removeAll()
        } else {
            for i in strokes.indices where !strokes[i].isFinalized || strokes[i].revealedCount < strokes[i].samples.count {
                strokes[i].isCancelled = true
                // Truncate sample buffer at current revealedCount so not a single extra dot renders!
                let cut = min(strokes[i].revealedCount, strokes[i].samples.count)
                strokes[i].samples = Array(strokes[i].samples.prefix(cut))
                strokes[i].isFinalized = true
            }
            // Finished labels stay; only text still being written is cancelled.
            for i in labels.indices where labels[i].revealedCharacters < labels[i].fullText.count {
                labels[i].isCancelled = true
            }
        }
    }

    /// One line per visible drawing, for the agent: engine id, shape, text and center in desktop points.
    public func annotationSummaries() -> [(id: String, kind: String, text: String?, centerCG: CGPoint)] {
        lock.lock()
        defer { lock.unlock() }
        let center = { (pts: [CGPoint]) -> CGPoint in
            guard !pts.isEmpty else { return .zero }
            return CGPoint(x: pts.map(\.x).reduce(0, +) / CGFloat(pts.count), y: pts.map(\.y).reduce(0, +) / CGFloat(pts.count))
        }
        let ink = strokes.filter { !$0.isCancelled }.map { ($0.id, $0.kind.rawValue, String?.none, center($0.rawControlPoints)) }
        let text = labels.filter { !$0.isCancelled }.map { ($0.id, $0.platterRect == nil ? "label" : "panel", Optional($0.fullText), $0.anchorCG) }
        let spots = frosts.filter { !$0.isCancelled }.map { ($0.id, "frost", String?.none, CGPoint(x: $0.targetRectCG.midX, y: $0.targetRectCG.midY)) }
        return ink + text + spots
    }

    /// Removes the drawings whose id or center matches; everything else stays.
    @discardableResult
    public func removeAnnotations(where match: (_ id: String, _ centerCG: CGPoint) -> Bool) -> Int {
        lock.lock()
        defer { lock.unlock() }
        let before = strokes.count + labels.count + frosts.count
        strokes.removeAll { stroke in
            let pts = stroke.rawControlPoints
            let c = pts.isEmpty ? CGPoint.zero : CGPoint(x: pts.map(\.x).reduce(0, +) / CGFloat(pts.count), y: pts.map(\.y).reduce(0, +) / CGFloat(pts.count))
            return match(stroke.id, c)
        }
        labels.removeAll { match($0.id, $0.anchorCG) }
        frosts.removeAll { match($0.id, CGPoint(x: $0.targetRectCG.midX, y: $0.targetRectCG.midY)) }
        return before - strokes.count - labels.count - frosts.count
    }

    /// Smoothly fades out annotations whose center sits inside `displayRectCG` (used when the user
    /// slides over to another monitor and settles there). In-flight strokes/labels stay intact.
    @discardableResult
    public func fadeAnnotations(in displayRectCG: CGRect, keepingInFlight: Bool = true) -> Int {
        lock.lock()
        defer { lock.unlock() }
        var faded = 0
        for i in strokes.indices where !strokes[i].isCancelled {
            if keepingInFlight && (!strokes[i].isFinalized || strokes[i].revealedCount < strokes[i].samples.count) {
                continue
            }
            let pts = strokes[i].rawControlPoints
            let center: CGPoint = pts.isEmpty
                ? (strokes[i].samples.first?.point ?? .zero)
                : CGPoint(x: pts.map(\.x).reduce(0, +) / CGFloat(pts.count),
                          y: pts.map(\.y).reduce(0, +) / CGFloat(pts.count))
            if displayRectCG.contains(center) {
                strokes[i].isCancelled = true
                faded += 1
            }
        }
        for i in labels.indices where !labels[i].isCancelled {
            if keepingInFlight && labels[i].revealedCharacters < labels[i].fullText.count {
                continue
            }
            if displayRectCG.contains(labels[i].anchorCG) {
                labels[i].isCancelled = true
                faded += 1
            }
        }
        for i in frosts.indices where !frosts[i].isCancelled {
            let center = CGPoint(x: frosts[i].targetRectCG.midX, y: frosts[i].targetRectCG.midY)
            if displayRectCG.contains(center) {
                frosts[i].isCancelled = true
                faded += 1
            }
        }
        return faded
    }

    /// Fades out finished one-off answer labels and frost spotlights from a completed previous turn
    /// when the user starts a brand-new turn, while keeping explicitly named (`named-…`) drawings/panels.
    @discardableResult
    public func fadeTransientPastTurnMarks() -> Int {
        lock.lock()
        defer { lock.unlock() }
        var faded = 0
        for i in labels.indices where !labels[i].isCancelled {
            guard labels[i].platterRect == nil,
                  !labels[i].id.hasPrefix("named-"),
                  labels[i].revealedCharacters >= labels[i].fullText.count else { continue }
            labels[i].isCancelled = true
            faded += 1
        }
        for i in frosts.indices where !frosts[i].isCancelled && !frosts[i].id.hasPrefix("named-") {
            frosts[i].isCancelled = true
            faded += 1
        }
        return faded
    }

    public func clearAllAnnotations() {
        lock.lock()
        defer { lock.unlock() }
        strokes.removeAll()
        labels.removeAll()
        frosts.removeAll()
        cancelWaitingConfirms()
        cursorEngine.haltImmediately()
    }

    /// Advances ink playback, label reveal clocks, cancel dissolves, and cursor interpolation.
    public func tick(
        nowSec: Double = LiveClock.monotonicSeconds(),
        reduceMotion: Bool = false
    ) -> OverlayRenderSnapshot {
        lock.lock()
        let dt = max(1.0 / 240.0, min(0.1, nowSec - lastTickSec))
        lastTickSec = nowSec

        var drawingTipCG: CGPoint?
        for i in strokes.indices {
            if strokes[i].isCancelled {
                strokes[i].cancelFade = max(0, strokes[i].cancelFade - CGFloat(dt * 8.5))
                continue
            }
            if strokes[i].revealedCount < strokes[i].samples.count {
                if reduceMotion {
                    strokes[i].revealedCount = strokes[i].samples.count
                } else {
                    // ~140 samples/sec (~560 pt/sec) scaled by rasterSpeedMultiplier
                    let rate = 145.0 * Double(max(0.3, strokes[i].style.speedMultiplier))
                    strokes[i].revealCarry += rate * dt
                    let advance = Int(strokes[i].revealCarry)
                    strokes[i].revealCarry -= Double(advance)
                    strokes[i].revealedCount = min(strokes[i].samples.count, strokes[i].revealedCount + advance)
                }
                if strokes[i].revealedCount > 0 {
                    drawingTipCG = strokes[i].samples[strokes[i].revealedCount - 1].point
                }
            }
        }
        strokes.removeAll { $0.isCancelled && $0.cancelFade <= 0.02 }

        for i in labels.indices {
            if labels[i].isCancelled {
                labels[i].opacity = max(0, labels[i].opacity - CGFloat(dt * 9.0))
            } else if labels[i].revealedCharacters < labels[i].fullText.count {
                if reduceMotion {
                    labels[i].revealedCharacters = labels[i].fullText.count
                    labels[i].writtenInstantly = true
                } else {
                    // The pen lands for a beat, then writes ~60 characters per second, independent of frame rate.
                    let writing = nowSec - labels[i].createdAtSec - Self.labelPenLandingSec
                    let written = Int(max(0, writing) * Self.labelCharactersPerSec)
                    labels[i].revealedCharacters = min(labels[i].fullText.count, max(labels[i].revealedCharacters, written))
                }
            }
        }
        labels.removeAll { $0.isCancelled && $0.opacity <= 0.02 }

        for i in confirms.indices where confirms[i].outcome == .waiting
            && nowSec >= confirms[i].createdAtSec + confirms[i].durationSec {
            confirms[i].outcome = .elapsed
            confirms[i].resolvedAtSec = confirms[i].createdAtSec + confirms[i].durationSec
        }
        confirms.removeAll { ($0.resolvedAtSec.map { nowSec - $0 > Self.confirmLingerSec }) ?? false }

        for i in frosts.indices where frosts[i].isCancelled {
            frosts[i].cancelFade = max(0, frosts[i].cancelFade - CGFloat(dt * 4.5))
        }
        frosts.removeAll { $0.isCancelled && $0.cancelFade <= 0.02 }

        helperRecords.removeAll { rec in
            rec.returningToOrb && (rec.returnStartedAtSec.map { nowSec - $0 > 0.35 } ?? true)
        }

        let strokesCopy = strokes
        let labelsCopy = labels
        let confirmsCopy = confirms
        let frostsCopy = frosts
        let helpersCopy = helperRecords
        lock.unlock()

        if let tip = drawingTipCG {
            cursorEngine.snapToDrawingPoint(tip)
        }
        let cursorTick = cursorEngine.tick(nowSec: nowSec)
        let helperStates = helpersCopy.map { rec -> HelperCursorState in
            let tick = rec.engine.tick(nowSec: nowSec)
            return HelperCursorState(
                id: rec.id,
                name: rec.name,
                color: rec.color,
                phase: rec.phase,
                cursor: tick.cursor,
                ripples: tick.ripples,
                spawnedAtSec: rec.spawnedAtSec,
                phaseChangedAtSec: rec.phaseChangedAtSec,
                orbOriginCG: rec.orbOriginCG,
                returningToOrb: rec.returningToOrb,
                returnStartedAtSec: rec.returnStartedAtSec
            )
        }
        return OverlayRenderSnapshot(
            cursor: cursorTick.cursor,
            ripples: cursorTick.ripples,
            strokes: strokesCopy,
            labels: labelsCopy,
            timestampSec: nowSec,
            confirms: confirmsCopy,
            frosts: frostsCopy,
            helpers: helperStates
        )
    }
}
