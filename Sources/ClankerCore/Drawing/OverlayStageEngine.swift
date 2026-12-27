import CoreGraphics
import Foundation

/// A pause before a consequential action: a pill on the target ("Tab to post") with a countdown
/// ring. Pressing Tab approves; Stop or Esc cancels. If the time runs out nothing happens: only an
/// explicit approval lets the action through.
public struct ConfirmPromptState: Equatable, Identifiable, Sendable {
    public enum Outcome: Equatable, Sendable { case waiting, approved, elapsed, cancelled }

    public let id: String
    /// Without a target, the anchor only chooses the display. It must never accept a click.
    public var hasTarget: Bool = true
    public var usesComposerCard: Bool = false
    public let anchorCG: CGPoint
    public let text: String
    public let createdAtSec: Double
    public fileprivate(set) var durationSec: Double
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
    /// A new label's pill settles for this long before its text starts to appear.
    public static let labelLeadSec: Double = 0.08
    /// How long the text takes to appear: quick for a word, never more than 0.6 s for a paragraph.
    public static func labelRevealSec(characters: Int) -> Double { min(0.6, 0.12 + Double(characters) / 120) }
    /// 0...1 of a new label's text shown `age` seconds after it was created.
    public static func labelRevealProgress(age: Double, characters: Int) -> Double {
        min(1, max(0, (age - labelLeadSec) / labelRevealSec(characters: characters)))
    }
    /// A label edit (size, colour, place, text) eases from the old look to the new over this long.
    public static let labelRestyleSec: Double = 0.28
    /// A dismissed label fades over this long.
    public static let labelDismissSec: Double = 0.2
    /// Text wraps at this width; bigger type gets a proportionally wider line.
    public static func labelWrapWidth(fontSize: CGFloat) -> CGFloat { max(420, fontSize * 14) }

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
        let wrap = labelWrapWidth(fontSize: fontSize)
        let lineWidth = min(wrap, CGFloat(text.count) * fontSize * 0.56)
        let lines = max(1, ceil(CGFloat(text.count) * fontSize * 0.56 / wrap))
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
                               hasTarget: Bool = true, usesComposerCard: Bool = false, targetRectCG: CGRect? = nil, ownerID: String? = nil,
                               accentColor: AgentColor = .cobalt,
                               nowSec: Double = LiveClock.monotonicSeconds()) {
        lock.lock(); defer { lock.unlock() }
        confirms.removeAll { $0.id == id }
        confirms.append(ConfirmPromptState(id: id, hasTarget: hasTarget, usesComposerCard: usesComposerCard, anchorCG: anchorCG, text: text, createdAtSec: nowSec,
                                           durationSec: max(0.2, Double(durationMS) / 1000), outcome: .waiting,
                                           resolvedAtSec: nil, targetRectCG: targetRectCG,
                                           ownerID: ownerID, accentColor: accentColor))
    }

    /// Scroll gestures share the same deadline as drawing, expiry and every approval route.
    /// A reader gets another 30 seconds from the last gesture, at most three minutes in all.
    func extendReviewForReading(id: String, nowSec: Double = LiveClock.monotonicSeconds()) {
        lock.lock(); defer { lock.unlock() }
        guard let i = confirms.lastIndex(where: { $0.id == id && $0.usesComposerCard && $0.outcome == .waiting }),
              nowSec < confirms[i].createdAtSec + confirms[i].durationSec else { return }
        let elapsed = nowSec - confirms[i].createdAtSec
        confirms[i].durationSec = max(confirms[i].durationSec, min(180, elapsed + 30))
    }

    private var _onConfirmResolved: (@Sendable () -> Void)?
    var onConfirmResolved: (@Sendable () -> Void)? {
        get { lock.lock(); defer { lock.unlock() }; return _onConfirmResolved }
        set { lock.lock(); defer { lock.unlock() }; _onConfirmResolved = newValue }
    }

    /// Approve (click or Tab) or cancel (Stop, Esc) a waiting prompt. Returns the outcome, or nil if none waits.
    @discardableResult
    public func resolveConfirm(id: String? = nil, approved: Bool, nowSec: Double = LiveClock.monotonicSeconds()) -> ConfirmPromptState.Outcome? {
        let (result, notify): (ConfirmPromptState.Outcome?, (@Sendable () -> Void)?) = {
            lock.lock(); defer { lock.unlock() }
            guard let i = confirms.lastIndex(where: { $0.outcome == .waiting && (id == nil || $0.id == id) }) else { return (nil, nil) }
            // Inputs can arrive between frames, or while the render clock is asleep.
            let deadline = confirms[i].createdAtSec + confirms[i].durationSec
            if nowSec >= deadline {
                confirms[i].outcome = .elapsed
                confirms[i].resolvedAtSec = deadline
                return (.elapsed, _onConfirmResolved)
            }
            confirms[i].outcome = approved ? .approved : .cancelled
            confirms[i].resolvedAtSec = nowSec
            return (confirms[i].outcome, _onConfirmResolved)
        }()
        notify?()
        return result
    }

    /// Stop or clearing never leaves a prompt that could continue on its own. Caller holds the lock.
    @discardableResult
    private func cancelWaitingConfirms(nowSec: Double = LiveClock.monotonicSeconds()) -> (@Sendable () -> Void)? {
        var cancelled = false
        for i in confirms.indices where confirms[i].outcome == .waiting {
            confirms[i].outcome = .cancelled
            confirms[i].resolvedAtSec = nowSec
            cancelled = true
        }
        return cancelled ? _onConfirmResolved : nil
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
            expanded = InkPenPhysics.ellipseControlPoints(in: CGRect(spanning: pointsCG[0], pointsCG[1]))
        case .rect where pointsCG.count == 2, .box where pointsCG.count == 2:
            expanded = InkPenPhysics.rectControlPoints(in: CGRect(spanning: pointsCG[0], pointsCG[1]))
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

        strokes.removeAll { $0.id == id && $0.isCancelled }   // Drawn again while the old one fades: a new drawing.
        if let idx = strokes.firstIndex(where: { $0.id == id }) {
            let prevRevealed = strokes[idx].revealedCount
            if strokes[idx].rawControlPoints != pointsCG || strokes[idx].kind != kind {
                strokes[idx].erasedSamples.removeAll()
            }
            strokes[idx].kind = kind
            strokes[idx].style = style
            strokes[idx].rawControlPoints = pointsCG
            strokes[idx].samples = samples
            strokes[idx].isFinalized = isFinalized
            strokes[idx].fillHex = fillHex
            strokes[idx].highlighter = highlighter
            if reduceMotion {
                strokes[idx].revealedCount = samples.count
            } else {
                strokes[idx].revealedCount = min(samples.count, max(prevRevealed, 1))
            }
            if isFinalized && (reduceMotion || strokes[idx].revealedCount >= samples.count) {
                if strokes[idx].completedAtSec == nil { strokes[idx].completedAtSec = nowSec }
            } else {
                strokes[idx].completedAtSec = nil
            }
        } else {
            let initialReveal = reduceMotion ? samples.count : min(samples.count, 2)
            strokes.append(
                RenderedInkStroke(
                    id: id,
                    kind: kind,
                    style: style,
                    rawControlPoints: pointsCG,
                    samples: samples,
                    revealedCount: initialReveal,
                    isFinalized: isFinalized,
                    isCancelled: false,
                    cancelFade: 1.0,
                    createdAtSec: nowSec,
                    completedAtSec: (isFinalized && (reduceMotion || initialReveal >= samples.count)) ? nowSec : nil,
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
        colorHex: String? = nil,
        cornerRadius: CGFloat? = nil,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt,
        nowSec: Double = LiveClock.monotonicSeconds()
    ) {
        lock.lock(); defer { lock.unlock() }
        let normalized = targetRectCG.standardized
        guard normalized.width >= 4, normalized.height >= 4 else { return }
        let clampedRadius = cornerRadius.flatMap { $0.isFinite ? max(0, $0) : nil }
        if let idx = frosts.firstIndex(where: { $0.id == id }) {
            frosts[idx].targetRectCG = normalized
            frosts[idx].isCancelled = false
            frosts[idx].cancelFade = 1.0
            frosts[idx].accentColor = accentColor
            frosts[idx].colorHex = colorHex ?? frosts[idx].colorHex
            frosts[idx].cornerRadius = clampedRadius ?? frosts[idx].cornerRadius
        } else {
            var frost = FrostSpotlightState(
                id: id,
                targetRectCG: normalized,
                createdAtSec: nowSec,
                isCancelled: false,
                cancelFade: 1.0,
                ownerID: ownerID,
                accentColor: accentColor
            )
            frost.colorHex = colorHex
            frost.cornerRadius = clampedRadius
            frosts.append(frost)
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
        var cancelledConfirm = false
        for i in confirms.indices where confirms[i].ownerID == ownerID && confirms[i].outcome == .waiting {
            confirms[i].outcome = .cancelled
            confirms[i].resolvedAtSec = nowSec
            cancelledConfirm = true
        }
        let cb = cancelledConfirm ? _onConfirmResolved : nil
        lock.unlock()
        cb?()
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
        colorHex: String? = nil,
        fillHex: String? = nil,
        fontSize: CGFloat = 15,
        weight: LabelWeight = .regular,
        baseOpacity: CGFloat = 1,
        platterRect: CGRect? = nil,
        fontName: String? = nil,
        cornerRadius: CGFloat? = nil,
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
        labels.removeAll { $0.id == id && $0.isCancelled }
        if let idx = labels.firstIndex(where: { $0.id == id }) {
            let old = labels[idx].look
            var look = old
            look.anchorCG = moveTo ?? old.anchorCG
            // Points move the label and say again whether it points at something.
            if moveTo != nil { look.tetherAnchorCG = tetherAnchorCG }
            look.text = text
            look.colorHex = colorHex
            look.fillHex = fillHex
            look.fontSize = fontSize
            look.weight = weight
            look.fontName = fontName
            look.style = style ?? old.style
            look.baseOpacity = baseOpacity
            look.cornerRadius = cornerRadius
            labels[idx].look = look
            labels[idx].platterRect = platterRect
            // A label still appearing just takes the new look; a finished one eases into it.
            let shownWhole = labels[idx].writtenInstantly || labels[idx].revealedCharacters >= old.text.count
                || Self.labelRevealProgress(age: nowSec - labels[idx].createdAtSec, characters: old.text.count) >= 1
            if look != old, !reduceMotion, shownWhole {
                labels[idx].restyledAtSec = nowSec
                labels[idx].previousLook = old
            }
            if reduceMotion || shownWhole {
                labels[idx].revealedCharacters = text.count
                labels[idx].writtenInstantly = reduceMotion || labels[idx].writtenInstantly
            }
        } else {
            // Unasked overlap: a new label moves to the nearest free spot. Labels placed inside a
            // panel (deliberate stacking) and panels keep the position they were given.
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
                    fillHex: fillHex,
                    fontSize: fontSize,
                    weight: weight,
                    baseOpacity: baseOpacity,
                    platterRect: platterRect,
                    writtenInstantly: reduceMotion,
                    fontName: fontName,
                    cornerRadius: cornerRadius,
                    style: style ?? .light,
                    tetherAnchorCG: tetherAnchorCG,
                    ownerID: ownerID,
                    accentColor: accentColor
                )
            )
        }
    }

    public func stroke(id: String) -> RenderedInkStroke? {
        lock.lock()
        defer { lock.unlock() }
        return strokes.first { $0.id == id && !$0.isCancelled }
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
        labels[idx].previousLook = nil
    }

    /// The person closed a label with its ×: it fades out like any cancelled label.
    public func dismissLabel(id: String) {
        lock.lock()
        defer { lock.unlock() }
        for i in labels.indices where labels[i].id == id { labels[i].isCancelled = true }
    }

    /// Immediately halts active strokes and marks them cancelled (zero additional points are drawn).
    public func cancelActiveInProgress(immediateRemove: Bool = false) {
        let notify: (@Sendable () -> Void)? = {
            lock.lock()
            defer { lock.unlock() }
            cursorEngine.haltImmediately()
            let cb = cancelWaitingConfirms()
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
            return cb
        }()
        notify?()
    }

    private static func strokeCenter(_ stroke: RenderedInkStroke, fallbackToFirstSample: Bool = false) -> CGPoint {
        let pts = stroke.rawControlPoints
        guard !pts.isEmpty else { return fallbackToFirstSample ? (stroke.samples.first?.point ?? .zero) : .zero }
        return CGPoint(x: pts.map(\.x).reduce(0, +) / CGFloat(pts.count), y: pts.map(\.y).reduce(0, +) / CGFloat(pts.count))
    }

    /// One line per visible drawing, for the agent: engine id, shape, text and center in desktop points.
    public func annotationSummaries() -> [(id: String, kind: String, text: String?, centerCG: CGPoint)] {
        lock.lock()
        defer { lock.unlock() }
        let ink = strokes.filter { !$0.isCancelled }.map { ($0.id, $0.kind.rawValue, String?.none, Self.strokeCenter($0)) }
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
        strokes.removeAll { match($0.id, Self.strokeCenter($0)) }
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
            if displayRectCG.contains(Self.strokeCenter(strokes[i], fallbackToFirstSample: true)) {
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
        let notify: (@Sendable () -> Void)? = {
            lock.lock()
            defer { lock.unlock() }
            strokes.removeAll()
            labels.removeAll()
            frosts.removeAll()
            let cb = cancelWaitingConfirms()
            cursorEngine.haltImmediately()
            return cb
        }()
        notify?()
    }

    /// Removes all strokes, labels, and frosts owned by one helper without retiring its cursor.
    public func clearOwnerAnnotations(_ ownerID: String) {
        lock.lock()
        defer { lock.unlock() }
        strokes.removeAll { $0.ownerID == ownerID }
        labels.removeAll { $0.ownerID == ownerID }
        frosts.removeAll { $0.ownerID == ownerID }
    }

    /// True while any stroke, label, confirm, frost, helper, or cursor transition still needs frame ticks.
    /// Letting the display link pause when false drops idle CPU/WindowServer load to ~0%.
    public func hasActiveAnimation(at nowSec: Double = LiveClock.monotonicSeconds()) -> Bool {
        let busy: Bool = lock.withLock {
            if !confirms.isEmpty { return true }
            if helperRecords.contains(where: { rec in
                rec.returningToOrb
                    || nowSec - rec.spawnedAtSec < 2.0
                    || nowSec - rec.phaseChangedAtSec < 0.30
                    || rec.engine.hasActiveAnimation(at: nowSec)
            }) { return true }
            for s in strokes {
                if s.isCancelled || s.revealedCount < s.samples.count { return true }
                if let done = s.completedAtSec, nowSec - done < 0.25 { return true }
            }
            for l in labels {
                if l.isCancelled || l.revealedCharacters < l.fullText.count { return true }
                if nowSec - l.createdAtSec < 0.35 { return true }
                if let restyle = l.restyledAtSec, nowSec - restyle < Self.labelRestyleSec + 0.05 { return true }
            }
            for f in frosts {
                if f.isCancelled || (nowSec - f.createdAtSec < 0.35) { return true }
            }
            return false
        }
        return busy || cursorEngine.hasActiveAnimation(at: nowSec)
    }

    /// True when finished labels or drawings are on screen that need hover-× hit testing.
    public func hasInteractiveMarks() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return !labels.isEmpty || !strokes.isEmpty
    }

    /// True when the named label or stroke is still live (not dismissed or cleared).
    public func hasInteractiveMark(id: String, isLabel: Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isLabel {
            return labels.contains { $0.id == id && !$0.isCancelled }
        }
        return strokes.contains { $0.id == id && !$0.isCancelled }
    }

    /// Advances ink playback, label reveal clocks, cancel dissolves, and cursor interpolation.
    public func tick(
        nowSec: Double = LiveClock.monotonicSeconds(),
        reduceMotion: Bool = false
    ) -> OverlayRenderSnapshot {
        lock.lock()
        let rawDT = nowSec - lastTickSec
        let dt = rawDT > 0.25 ? (1.0 / 60.0) : max(1.0 / 240.0, min(0.1, rawDT))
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
                    // About 145 samples, 580 points, a second.
                    strokes[i].revealCarry += 145.0 * dt
                    let advance = Int(strokes[i].revealCarry)
                    strokes[i].revealCarry -= Double(advance)
                    strokes[i].revealedCount = min(strokes[i].samples.count, strokes[i].revealedCount + advance)
                }
                if strokes[i].revealedCount > 0 {
                    drawingTipCG = strokes[i].samples[strokes[i].revealedCount - 1].point
                }
            }
            if strokes[i].isFinalized && strokes[i].revealedCount >= strokes[i].samples.count && strokes[i].completedAtSec == nil {
                strokes[i].completedAtSec = nowSec
            }
        }
        strokes.removeAll { $0.isCancelled && $0.cancelFade <= 0.02 }

        for i in labels.indices {
            if labels[i].isCancelled {
                labels[i].opacity = max(0, labels[i].opacity - CGFloat(dt / Self.labelDismissSec))
            } else if labels[i].revealedCharacters < labels[i].fullText.count {
                if reduceMotion {
                    labels[i].revealedCharacters = labels[i].fullText.count
                    labels[i].writtenInstantly = true
                } else {
                    // Driven by the clock, not the frame count, so the reveal is the same at any refresh rate.
                    let count = labels[i].fullText.count
                    let shown = Self.labelRevealProgress(age: nowSec - labels[i].createdAtSec, characters: count)
                    labels[i].revealedCharacters = min(count, max(labels[i].revealedCharacters, Int((Double(count) * shown).rounded(.down))))
                }
            }
        }
        labels.removeAll { $0.isCancelled && $0.opacity <= 0 }

        var elapsedConfirm = false
        for i in confirms.indices where confirms[i].outcome == .waiting
            && nowSec >= confirms[i].createdAtSec + confirms[i].durationSec {
            confirms[i].outcome = .elapsed
            confirms[i].resolvedAtSec = confirms[i].createdAtSec + confirms[i].durationSec
            elapsedConfirm = true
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
        let confirmCB = elapsedConfirm ? _onConfirmResolved : nil
        lock.unlock()
        confirmCB?()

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
