import CoreGraphics
import Foundation

/// The pen: drawing previews and committed marks, the draw queue, drawing ids, and cursor cues.
extension LiveCompanionController {
    @discardableResult
    private func alias(for engineID: String) -> String {
        if let known = drawingAliases[engineID] { return known }
        nextDrawingAlias += 1
        let alias = "d\(nextDrawingAlias)"
        drawingAliases[engineID] = alias
        return alias
    }

    /// Removes only the named drawings (or one display's, or all when asked). Returns -1 if nothing was named.
    func clearDrawings(_ p: CommandPayload) -> Int {
        if p.clearAll {
            clearCardReading()
            drawQueue.removeAll()
            previewedCommandIDs.removeAll()
            overlayEngine.clearAllAnnotations()
            drawingAliases.removeAll()
            dismissAllWidgets()
            return 0
        }
        let before = drawQueue.count + activeWidgets.count
        let removed: Int
        if let ids = p.clearIDs, !ids.isEmpty {
            let wanted = Set(ids)
            drawQueue.removeAll { wanted.contains($0.commandID) || $0.payload.drawingID.map(wanted.contains) == true }
            activeWidgets.removeAll { wanted.contains($0.id) }
            removed = overlayEngine.removeAnnotations { id, _ in wanted.contains(drawingAliases[id] ?? "") || wanted.contains(id) }
        } else if let display = p.targetDisplayID, let bounds = displayBounds(display) {
            drawQueue.removeAll { cmd in
                if let rect = cmd.payload.targetRectCG(on: cmd.sourceObservation) {
                    return bounds.contains(CGPoint(x: rect.midX, y: rect.midY))
                }
                let pts = cmd.payload.pointsCG(on: cmd.sourceObservation)
                guard !pts.isEmpty else { return false }
                let sum = pts.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
                let center = CGPoint(x: sum.x / CGFloat(pts.count), y: sum.y / CGFloat(pts.count))
                return bounds.contains(center)
            }
            activeWidgets.removeAll { bounds.contains($0.anchorCG) }
            removed = overlayEngine.removeAnnotations { _, center in bounds.contains(center) }
        } else {
            return -1
        }
        let liveIDs = Set(overlayEngine.annotationSummaries().map(\.id))
            .union(drawQueue.map(\.commandID))
            .union(drawQueue.compactMap { $0.payload.drawingID.map { "named-\($0)" } })
        drawingAliases = drawingAliases.filter { liveIDs.contains($0.key) }
        return removed + before - drawQueue.count - activeWidgets.count
    }

    func displayBounds(_ id: UInt32) -> CGRect? { cachedDisplays.first { $0.displayID == id }?.bounds.cgRect }

    /// Drawings currently on screen, grouped by display, for the desk map.
    func drawingsSummary() -> String? {
        let items = overlayEngine.annotationSummaries()
        let widgetLines = activeWidgets.map { "  \($0.id) widget \"\($0.title.prefix(40))\"" }
        guard !items.isEmpty || !widgetLines.isEmpty else { return nil }
        let names = displayNames
        let lines = items.map { item -> String in
            let display = cachedDisplays.first { $0.bounds.cgRect.contains(item.centerCG) }
            let place = display.map { names[$0.displayID] ?? "Display \($0.displayID)" } ?? "off screen"
            let text = item.text.map { " \"\($0.prefix(40))\"" } ?? ""
            let look = overlayEngine.label(id: item.id).map { l in
                " \(Int(l.fontSize))pt \(l.colorHex ?? "auto")\(l.fillHex.map { " on \($0)" } ?? "") \(l.style.rawValue)\(l.tetherAnchorCG == nil ? "" : " pointing")"
            } ?? ""
            return "  \(alias(for: item.id)) \(item.kind)\(text)\(look) on \(place)"
        }
        return (["Drawings:"] + lines + widgetLines).joined(separator: "\n")
    }

    public func recordUserCursor(cgPoint: CGPoint, displayID: UInt32 = CGMainDisplayID(),
                                 atMonotonicNS timestampNS: UInt64 = LiveClock.monotonicNanoseconds()) {
        cursorLog.record(pointCG: cgPoint, displayID: displayID, atMonotonicNS: timestampNS)
        updatePointerDisplay(cgPoint: cgPoint, atMonotonicNS: timestampNS)
    }

    /// When the pointer slides onto another monitor and settles there for 0.5 s, smoothly fade out
    /// finished marks and unpinned widgets left behind on the old display (keeping active work intact).
    private func updatePointerDisplay(cgPoint: CGPoint, atMonotonicNS nowNS: UInt64) {
        let displays = overlayEngine.displayBoundsCG
        guard displays.count > 1, let current = displays.first(where: { $0.contains(cgPoint) }) else { return }
        let previous = activePointerDisplayRect ?? current
        guard previous != current else { (activePointerDisplayRect, pendingDisplaySwitch) = (current, nil); return }
        guard let pending = pendingDisplaySwitch, pending.rect == current else { return pendingDisplaySwitch = (current, nowNS) }
        guard nowNS >= pending.enteredAtNS, nowNS - pending.enteredAtNS >= Self.displaySwitchDwellNS else { return }
        (activePointerDisplayRect, pendingDisplaySwitch) = (current, nil)
        // Keep marks intact while a task, helper, or confirmation is actively running.
        guard !isSessionRunning, activeHelpers.isEmpty, !hasWaitingConfirm else { return }
        overlayEngine.fadeAnnotations(in: previous, keepingInFlight: true)
        activeWidgets.removeAll { !$0.pinned && $0.phase == .ready && $0.ownerID == nil && previous.contains($0.anchorCG) }
        redrawOverlay()
    }

    public func clearOverlay() {
        clearCardReading()
        drawQueue.removeAll()
        previewedCommandIDs.removeAll()
        drawingAliases.removeAll()
        overlayEngine.clearAllAnnotations()
        redrawOverlay()
    }

    /// Strokes already on screen as live previews finish in place; new ones wait for the pen.
    func draw(_ cmd: ActivePreviewCommand) {
        if previewedCommandIDs.remove(cmd.commandID) != nil {
            renderPreviewOnOverlay(cmd, isFinalized: true)
        } else {
            drawQueue.append(cmd)
            drainDrawQueue()
        }
    }

    var penIsBusy: Bool {
        renderSnapshot.strokes.contains { !$0.isCancelled && $0.revealedCount < $0.samples.count }
            || renderSnapshot.labels.contains { !$0.isCancelled && $0.revealedCharacters < $0.fullText.count }
    }

    /// Hands the next queued stroke to the pen whenever it is free, so it never idles while more stream in.
    func drainDrawQueue() {
        while !drawQueue.isEmpty && !penIsBusy {
            renderPreviewOnOverlay(drawQueue.removeFirst(), isFinalized: true)
            redrawOverlay()
        }
    }

    /// The overlay id for a drawing: the one already named by the model's id (its alias), or a new one.
    private func engineID(for cmd: ActivePreviewCommand) -> String {
        guard let name = cmd.payload.drawingID else {
            alias(for: cmd.commandID)
            return cmd.commandID
        }
        if let existing = drawingAliases.first(where: { $0.value == name })?.key { return existing }
        let id = "named-\(name)"
        drawingAliases[id] = name
        return id
    }

    func renderPreviewOnOverlay(_ cmd: ActivePreviewCommand, isFinalized: Bool) {
        let id = engineID(for: cmd), points = cmd.payload.pointsCG(on: cmd.sourceObservation)
        if ![.move, .hover, .eraseInk].contains(cmd.kind) { lastVoiceSubmit?.hasVisibleAction = true }
        switch cmd.kind {
        case .showWidget:
            if !isFinalized { previewWidgetBuilding(from: cmd) }
        case .eraseInk:
            overlayEngine.erase(alongCG: points, radius: cmd.payload.eraserRadius ?? 22)
        case .move, .hover, .click, .doubleClick, .rightClick, .text, .scroll, .drag:
            if let point = cmd.kind == .drag ? points.first : points.last { moveCursor(to: point, for: cmd.payload) }
        default:
            putMark(cmd, id: id, isFinalized: isFinalized)
        }
    }

    func moveCursor(to point: CGPoint, for payload: CommandPayload) {
        cursorActionRevision &+= 1
        _ = overlayEngine.cursorEngine.moveTo(point, preset: preferences.cursorSpeed, reduceMotion: effectiveReduceMotion)
    }

    /// Puts a stroke, label, panel or spotlight on the overlay. Naming one that is there edits it: what the edit leaves out
    /// stays. A helper's marks have its colour, and go when it goes.
    func putMark(_ cmd: ActivePreviewCommand, id: String, isFinalized: Bool, owner: (id: String, color: AgentColor)? = nil) {
        let p = cmd.payload, points = p.pointsCG(on: cmd.sourceObservation), isEdit = p.drawingID != nil
        let accent = owner?.color ?? .cobalt, reduceMotion = effectiveReduceMotion
        let corners = points.count >= 2 ? CGRect(spanning: points[0], points[1]) : nil
        switch cmd.kind {
        case .frost:
            let strip = points.first.map { CGRect(x: $0.x - 130, y: $0.y - 32, width: 260, height: 64) }
            guard let rect = p.targetRectCG(on: cmd.sourceObservation) ?? corners ?? strip else { return }
            overlayEngine.upsertFrost(id: id, targetRectCG: rect, colorHex: p.requestedColorHex, cornerRadius: p.cornerRadius,
                                      ownerID: owner?.id, accentColor: accent)
        case .circle, .polyline, .ink:
            let existing = isEdit ? renderSnapshot.strokes.first { $0.id == id && !$0.isCancelled } : nil
            let path = points.isEmpty ? existing?.rawControlPoints ?? [] : points
            guard !path.isEmpty else { return }
            var style = cmd.inkStyle
            if p.requestedColorHex == nil { style.colorHex = existing?.style.colorHex ?? owner?.color.hex ?? style.colorHex }
            if p.requestedOpacity == nil { style.opacity = existing?.style.opacity ?? style.opacity }
            if owner == nil { cursorActionRevision &+= 1 }
            overlayEngine.upsertStroke(
                id: id, kind: p.inkKind ?? existing?.kind ?? (cmd.kind == .circle ? .circle : .polyline), pointsCG: path, style: style,
                isFinalized: isFinalized, fillHex: p.fillHex ?? existing?.fillHex, highlighter: p.highlighter,
                ownerID: owner?.id, accentColor: accent, reduceMotion: reduceMotion)
        case .label, .platter:
            // A panel is a glass rect spanning two corner points; a label sits on its first point
            // and, given a second, draws a line to it.
            let panel = cmd.kind == .platter ? corners : nil
            let existing = isEdit ? overlayEngine.label(id: id) : nil
            let text = p.labelText ?? existing?.fullText ?? ""
            guard let anchor = panel.map({ CGPoint(x: $0.midX, y: $0.midY) }) ?? existing?.anchorCG ?? points.first,
                  !text.isEmpty || panel != nil else { return }
            overlayEngine.upsertLabel(
                id: id, anchorCG: anchor, text: text,
                colorHex: p.requestedColorHex ?? existing?.colorHex ?? owner?.color.hex, fillHex: p.fillHex ?? existing?.fillHex,
                fontSize: p.labelFontSize ?? existing?.fontSize ?? (panel != nil || owner != nil ? 15 : 17),
                weight: p.labelWeight ?? existing?.weight ?? (panel != nil ? .semibold : .regular),
                baseOpacity: p.requestedOpacity ?? existing?.baseOpacity ?? 1, platterRect: panel ?? existing?.platterRect,
                fontName: p.labelFontName ?? existing?.fontName, cornerRadius: p.cornerRadius ?? existing?.cornerRadius,
                style: p.labelStyle, moveTo: existing != nil && panel == nil ? points.first : nil,
                tetherAnchorCG: panel == nil && points.count >= 2 ? points[1] : nil,
                ownerID: owner?.id, accentColor: accent, reduceMotion: reduceMotion)
        default:
            break
        }
    }

    /// Actions without a click get a calm cue at the cursor, which stays put: scrolling drifts a
    /// chevron in the scroll direction, typing pulses a caret, a key press ticks, and a drag carries
    /// the pointer from its start to its end.
    func showCursorGesture(for proposal: ValidatedActionProposal) {
        let cursor = overlayEngine.cursorEngine
        switch proposal.kind {
        case .scroll:
            let v = Self.scrollVector(proposal.payload.scrollDirection)
            cursor.emitGesture(.scroll(dx: v.dx, dy: v.dy), durationSec: 0.48)
        case .text:
            cursor.emitGesture(.typing, durationSec: min(2.4, max(0.45, Double(proposal.payload.text?.count ?? 10) / 40)))
        case .hotkey:
            cursor.emitGesture(.key, durationSec: 0.35)
        case .drag:
            let points = proposal.payload.pointsCG(on: proposal.sourceObservation)
            if points.count > 1 { cursor.carry(to: points[points.count - 1], reduceMotion: effectiveReduceMotion) }
        default:
            onOverlayActivity?()
            return
        }
        cursorActionRevision &+= 1
    }

    /// "up", "down", "left", "right" as a unit vector on screen (y down).
    nonisolated static func scrollVector(_ direction: String?) -> (dx: CGFloat, dy: CGFloat) {
        switch direction?.lowercased() {
        case "up": (0, -1)
        case "left": (-1, 0)
        case "right": (1, 0)
        default: (0, 1)
        }
    }
}
