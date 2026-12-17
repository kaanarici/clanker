import CoreGraphics
import Foundation

/// The pen: drawing previews and committed marks, the draw queue, drawing ids, and cursor cues.
extension LiveCompanionController {
    private func alias(for engineID: String) -> String {
        if let a = drawingAliases[engineID] { return a }
        nextDrawingAlias += 1
        let a = "d\(nextDrawingAlias)"
        drawingAliases[engineID] = a
        return a
    }

    /// Removes only the named drawings (or one display's, or all when asked). Returns -1 if nothing was named.
    func clearDrawings(_ p: CommandPayload) -> Int {
        if p.clearAll {
            drawQueue.removeAll()
            overlayEngine.clearAllAnnotations()
            drawingAliases.removeAll()
            dismissAllWidgets()
            return 0
        }
        if let ids = p.clearIDs, !ids.isEmpty {
            let wanted = Set(ids)
            let queued = drawQueue.count
            drawQueue.removeAll { command in
                wanted.contains(command.commandID) || command.payload.drawingID.map(wanted.contains) == true
            }
            var removed = overlayEngine.removeAnnotations { id, _ in wanted.contains(drawingAliases[id] ?? "") || wanted.contains(id) }
            removed += queued - drawQueue.count
            for wid in wanted where activeWidgets.contains(where: { $0.id == wid }) {
                dismissWidget(id: wid)
                removed += 1
            }
            return removed
        }
        if let display = p.targetDisplayID, let bounds = cachedDisplays.first(where: { $0.displayID == display })?.bounds.cgRect {
            var removed = overlayEngine.removeAnnotations { _, c in bounds.contains(c) }
            for w in activeWidgets where bounds.contains(w.anchorCG) {
                dismissWidget(id: w.id)
                removed += 1
            }
            return removed
        }
        return -1
    }

    /// Drawings currently on screen, grouped by display, for the desk map.
    func drawingsSummary() -> String? {
        let items = overlayEngine.annotationSummaries()
        let widgetLines = activeWidgets.filter { $0.phase != .dismissing }.map { w in
            "  \(w.id) widget \"\(w.title.prefix(40))\""
        }
        guard !items.isEmpty || !widgetLines.isEmpty else { return nil }
        let names = displayNames
        let lines = items.map { item -> String in
            let display = cachedDisplays.first { $0.bounds.cgRect.contains(item.centerCG) }
            let place = display.map { names[$0.displayID] ?? "Display \($0.displayID)" } ?? "off screen"
            let text = item.text.map { " \"\($0.prefix(40))\"" } ?? ""
            let look = overlayEngine.label(id: item.id).map { " \(Int($0.fontSize))pt \($0.colorHex) \($0.style.rawValue)" } ?? ""
            return "  \(alias(for: item.id)) \(item.kind)\(text)\(look) on \(place)"
        }
        return (["Drawings:"] + lines + widgetLines).joined(separator: "\n")
    }

    public func recordUserCursor(
        cgPoint: CGPoint,
        displayID: UInt32 = CGMainDisplayID(),
        atMonotonicNS timestampNS: UInt64 = LiveClock.monotonicNanoseconds()
    ) {
        cursorLog.record(pointCG: cgPoint, displayID: displayID, atMonotonicNS: timestampNS)
        updatePointerDisplay(cgPoint: cgPoint, atMonotonicNS: timestampNS)
    }

    /// When the pointer slides onto another monitor and settles there for 0.5 s, smoothly fade out
    /// finished marks and unpinned widgets left behind on the old display (keeping active work intact).
    private func updatePointerDisplay(cgPoint: CGPoint, atMonotonicNS nowNS: UInt64) {
        let displays = overlayEngine.displayBoundsCG
        guard displays.count > 1,
              let currentRect = displays.first(where: { $0.contains(cgPoint) }) else { return }
        guard let previousRect = activePointerDisplayRect else {
            activePointerDisplayRect = currentRect
            return
        }
        if previousRect == currentRect {
            pendingDisplaySwitch = nil
            return
        }
        if let pending = pendingDisplaySwitch, pending.rect == currentRect {
            guard nowNS >= pending.enteredAtNS, nowNS - pending.enteredAtNS >= Self.displaySwitchDwellNS else { return }
            activePointerDisplayRect = currentRect
            pendingDisplaySwitch = nil
            // Keep marks intact while a task, helper, or confirmation is actively running.
            guard !isSessionRunning, activeHelpers.isEmpty, !hasWaitingConfirm else { return }
            let faded = overlayEngine.fadeAnnotations(in: previousRect, keepingInFlight: true)
            let beforeWidgets = activeWidgets.count
            activeWidgets.removeAll { !$0.pinned && $0.phase == .ready && $0.ownerID == nil && previousRect.contains($0.anchorCG) }
            if faded > 0 || activeWidgets.count != beforeWidgets {
                renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
            }
        } else {
            pendingDisplaySwitch = (rect: currentRect, enteredAtNS: nowNS)
        }
    }

    public func clearOverlay() {
        drawQueue.removeAll()
        overlayEngine.clearAllAnnotations()
        renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
    }

    /// Strokes already on screen as live previews finish in place; new ones wait for the pen.
    func draw(_ cmd: ActivePreviewCommand) {
        if previewedCommandIDs.remove(cmd.commandID) != nil {
            renderPreviewOnOverlay(cmd, isFinalized: true, reduceMotion: effectiveReduceMotion)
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
            renderPreviewOnOverlay(drawQueue.removeFirst(), isFinalized: true, reduceMotion: effectiveReduceMotion)
            renderSnapshot = overlayEngine.tick(reduceMotion: effectiveReduceMotion)
        }
    }

    /// The overlay id for a drawing: the one already named by the model's id (its alias), or a new one.
    private func engineID(for cmd: ActivePreviewCommand) -> String {
        guard let name = cmd.payload.drawingID else {
            _ = alias(for: cmd.commandID)
            return cmd.commandID
        }
        if let existing = drawingAliases.first(where: { $0.value == name })?.key { return existing }
        let id = "named-\(name)"
        drawingAliases[id] = name
        return id
    }

    func renderPreviewOnOverlay(_ cmd: ActivePreviewCommand, isFinalized: Bool, reduceMotion: Bool) {
        let id = engineID(for: cmd)
        let transform = cmd.sourceObservation.transform
        let mappedCG = cmd.points.map { cmd.payload.normalizedCoordinates ? transform.normalizedToCGDesktop($0) : $0 }

        switch cmd.kind {
        case .showWidget, .frost, .circle, .polyline, .ink, .label, .platter, .click, .doubleClick, .rightClick, .drag, .scroll, .text, .hotkey, .confirm:
            lastVoiceSubmit?.hasVisibleAction = true
        default:
            break
        }
        switch cmd.kind {
        case .showWidget:
            if !isFinalized {
                previewWidgetBuilding(from: cmd)
            }
        case .frost:
            let rect: CGRect? = {
                if let r = cmd.payload.targetRect {
                    return cmd.payload.normalizedCoordinates ? transform.normalizedRectToCGDesktop(r).standardized : r.standardized
                }
                if mappedCG.count >= 2 {
                    return CGRect(x: mappedCG[0].x, y: mappedCG[0].y,
                                  width: mappedCG[1].x - mappedCG[0].x, height: mappedCG[1].y - mappedCG[0].y).standardized
                }
                if let c = mappedCG.first {
                    return CGRect(x: c.x - 130, y: c.y - 32, width: 260, height: 64)
                }
                return nil
            }()
            if let rect {
                overlayEngine.upsertFrost(id: id, targetRectCG: rect)
            }
        case .eraseInk:
            if !mappedCG.isEmpty {
                overlayEngine.erase(alongCG: mappedCG, radius: cmd.payload.eraserRadius ?? 22.0)
            }
        case .circle, .polyline, .ink:
            let existing = cmd.payload.drawingID == nil ? nil : renderSnapshot.strokes.first { $0.id == id && !$0.isCancelled }
            let points = mappedCG.isEmpty ? existing?.rawControlPoints ?? [] : mappedCG
            if !points.isEmpty {
                var style = cmd.inkStyle
                if let existing, cmd.payload.requestedColorHex?.isEmpty != false {
                    style.colorHex = existing.style.colorHex
                }
                cursorActionRevision &+= 1
                overlayEngine.upsertStroke(
                    id: id,
                    kind: cmd.inkKind ?? existing?.kind ?? (cmd.kind == .circle ? .circle : .polyline),
                    pointsCG: points,
                    style: style,
                    isFinalized: isFinalized,
                    fillHex: cmd.payload.fillHex ?? existing?.fillHex,
                    highlighter: cmd.payload.highlighter,
                    reduceMotion: reduceMotion
                )
            }
        case .label, .platter:
            // A platter is a glass panel spanning an explicit rect or two corner points.
            let platter: CGRect? = {
                if let r = cmd.payload.platterRect {
                    return cmd.payload.normalizedCoordinates ? transform.normalizedRectToCGDesktop(r).standardized : r
                }
                guard cmd.kind == .platter, mappedCG.count >= 2 else { return nil }
                return CGRect(x: mappedCG[0].x, y: mappedCG[0].y, width: mappedCG[1].x - mappedCG[0].x, height: mappedCG[1].y - mappedCG[0].y).standardized
            }()
            // Editing a label by id keeps what the edit leaves out, and moves it only when points are given.
            let existing = cmd.kind == .label && cmd.payload.drawingID != nil ? overlayEngine.label(id: id) : nil
            let text = cmd.labelText ?? existing?.fullText ?? ""
            guard let anchor = platter.map({ CGPoint(x: $0.midX, y: $0.midY) }) ?? existing?.anchorCG ?? mappedCG.first,
                  !text.isEmpty || platter != nil else { break }
            let textStyle = cmd.payload.labelTextStyle.flatMap { raw -> LabelTextStyle? in
                let norm = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                if ["large_title", "largetitle"].contains(norm.lowercased()) { return .largeTitle }
                return LabelTextStyle(rawValue: norm) ?? LabelTextStyle(rawValue: norm.lowercased())
            }
            let isPlatterKind = cmd.kind == .platter
            let color = existing.map { cmd.payload.requestedColorHex ?? $0.colorHex }
                ?? (platter != nil && cmd.payload.platterTintHex == nil && isPlatterKind ? "#FFFFFF" : (cmd.payload.inkStyle?.colorHex ?? "#FFFFFF"))
            overlayEngine.upsertLabel(
                id: id,
                anchorCG: anchor,
                text: text,
                colorHex: color,
                fontSize: cmd.payload.labelFontSize ?? textStyle?.fontSize ?? existing?.fontSize ?? (platter != nil ? 15 : 17),
                emphasized: textStyle?.emphasized ?? (platter != nil),
                platterRect: platter,
                platterTintHex: cmd.payload.platterTintHex ?? (isPlatterKind ? cmd.payload.inkStyle?.colorHex : nil),
                fontName: cmd.payload.labelFontName,
                platterCornerRadius: cmd.payload.platterCornerRadius,
                style: cmd.payload.labelStyle,
                moveTo: existing != nil ? mappedCG.first : nil,
                // Only attach a curved pointer tether for short element callouts; longer conversational
                // answers float cleanly as a glass pill without a line pointing at empty space.
                tetherAnchorCG: (platter == nil && cmd.payload.labelStyle != .plain && text.count <= 36) ? mappedCG.first : nil,
                reduceMotion: reduceMotion
            )
        case .move, .click, .doubleClick, .rightClick, .text:
            if let pt = mappedCG.last {
                cursorActionRevision &+= 1
                _ = overlayEngine.cursorEngine.moveTo(pt, preset: preferences.cursorSpeed,
                                                      explicitSpeedPtsPerSec: cmd.payload.explicitSpeedPtsPerSec, reduceMotion: reduceMotion)
            }
        default:
            break
        }
    }

    /// Actions without a click get a calm cue at the cursor, which stays put: scrolling drifts a
    /// chevron in the scroll direction, typing pulses a caret, a key press ticks, and a drag carries
    /// the pointer from its start to its end.
    func showCursorGesture(for proposal: ValidatedActionProposal, reduceMotion: Bool) {
        let cursor = overlayEngine.cursorEngine
        switch proposal.kind {
        case .scroll:
            let v = Self.scrollVector(proposal.payload.scrollDirection)
            cursor.emitGesture(.scroll(dx: v.dx, dy: v.dy), durationSec: 0.7)
        case .text:
            let n = Double(proposal.payload.text?.count ?? 10)
            cursor.emitGesture(.typing, durationSec: min(3, max(0.6, n / 35)))
        case .hotkey:
            cursor.emitGesture(.key, durationSec: 0.45)
        case .drag:
            let pts = proposal.payload.points
            if let last = pts.last, pts.count > 1 {
                let end = proposal.payload.normalizedCoordinates ? proposal.sourceObservation.transform.normalizedToCGDesktop(last) : last
                cursor.carry(to: end, reduceMotion: reduceMotion)
            }
        default:
            break
        }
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
