import CoreGraphics
import Foundation

/// On-screen glass widgets (`show_widget`): placing, previewing while they stream, committing and dismissing.
extension LiveCompanionController {
    /// Finds a non-overlapping anchor for a new widget so two cards never stack directly on top of each other.
    private func nonOverlappingWidgetAnchor(
        near desired: CGPoint,
        size: CGSize,
        excludingID: String
    ) -> CGPoint {
        let others = activeWidgets.filter { $0.id != excludingID && $0.phase != .dismissing }
        guard others.contains(where: { hypot($0.anchorCG.x - desired.x, $0.anchorCG.y - desired.y) < 100 }) else {
            return desired
        }
        let home = overlayEngine.displayBoundsCG.first { $0.contains(desired) }
        let gap: CGFloat = 18
        let dx = size.width + gap
        let dy = size.height + gap
        let candidates = [
            CGPoint(x: desired.x + dx, y: desired.y),
            CGPoint(x: desired.x - dx, y: desired.y),
            CGPoint(x: desired.x, y: desired.y + dy),
            CGPoint(x: desired.x, y: desired.y - dy),
            CGPoint(x: desired.x + dx / 2, y: desired.y + 44)
        ]
        for candidate in candidates {
            let rect = CGRect(x: candidate.x - size.width / 2, y: candidate.y - size.height / 2,
                              width: size.width, height: size.height)
            if let home, !home.insetBy(dx: 16, dy: 16).contains(rect) { continue }
            let overlaps = others.contains { other in
                let otherRect = CGRect(x: other.anchorCG.x - other.size.width / 2,
                                       y: other.anchorCG.y - other.size.height / 2,
                                       width: other.size.width, height: other.size.height)
                return otherRect.insetBy(dx: -8, dy: -8).intersects(rect)
            }
            if !overlaps { return candidate }
        }
        return CGPoint(x: desired.x + 36, y: desired.y + 36)
    }

    /// Resolves an existing widget to update in place (by explicit id, command id, or matching unpinned title).
    private func matchingWidgetIndex(id: String, explicitID: String?, title: String, ownerID: String?) -> Int? {
        if let idx = activeWidgets.firstIndex(where: { $0.id == id }) { return idx }
        if explicitID == nil, !title.isEmpty {
            let norm = title.lowercased()
            if let idx = activeWidgets.firstIndex(where: {
                !$0.pinned && $0.ownerID == ownerID && $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == norm
            }) {
                return idx
            }
        }
        return nil
    }

    /// Where the model placed a widget: its first point, or the middle of the screenshot it saw.
    private func widgetAnchor(for cmd: ActivePreviewCommand) -> CGPoint {
        if let pt = cmd.points.first {
            return cmd.payload.normalizedCoordinates ? cmd.sourceObservation.transform.normalizedToCGDesktop(pt) : pt
        }
        let b = cmd.sourceObservation.windowBoundsCG
        return CGPoint(x: b.midX, y: b.midY)
    }

    /// Opens or updates a floating glass widget in `.building` phase while arguments stream (never raw HTML).
    internal func previewWidgetBuilding(from cmd: ActivePreviewCommand) {
        // Keep the existing card usable until a replacement is complete. Never open a
        // second placeholder over it. Only complete top-level ids arrive from the adapter.
        let widgetID = cmd.payload.drawingID ?? "widget-\(cmd.commandID)"
        if activeWidgets.contains(where: { $0.id == widgetID && $0.buildingCallID != cmd.commandID }) { return }
        let title = (cmd.payload.widgetTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let rawAnchorCG = widgetAnchor(for: cmd)
        let size = OverlayWidgetState.clampedSize(cmd.payload.widgetSize ?? OverlayWidgetState.defaultSize)
        let streamedBlocks = cmd.payload.widgetBlocks ?? []
        if let idx = activeWidgets.firstIndex(where: { $0.buildingCallID == cmd.commandID }) {
            var next = activeWidgets[idx]
            if !title.isEmpty { next.title = title }
            if !streamedBlocks.isEmpty { next.blocks = streamedBlocks }
            if cmd.payload.widgetSize != nil { next.size = size }
            if next != activeWidgets[idx] { activeWidgets[idx] = next }
        } else {
            let anchor = nonOverlappingWidgetAnchor(near: rawAnchorCG, size: size, excludingID: widgetID)
            var preview = OverlayWidgetState(id: widgetID, title: title, blocks: streamedBlocks,
                                             anchorCG: anchor, size: size, phase: .building)
            preview.buildingCallID = cmd.commandID
            activeWidgets.append(preview)
        }
    }

    /// Commits a complete HTML/SVG/JS widget and transitions its glass card from `.building` to `.ready`.
    @discardableResult
    internal func commitWidget(
        from cmd: ActivePreviewCommand,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt
    ) -> String {
        let widgetID = cmd.payload.drawingID ?? "widget-\(cmd.commandID)"
        let title = (cmd.payload.widgetTitle ?? "Interactive view").trimmingCharacters(in: .whitespacesAndNewlines)
        let blocks = cmd.payload.widgetBlocks ?? []
        let html = cmd.payload.widgetHTML ?? ""
        let rawAnchorCG = widgetAnchor(for: cmd)
        let size = OverlayWidgetState.fittedSize(cmd.payload.widgetSize ?? OverlayWidgetState.defaultSize, blocks: blocks)
        let now = LiveClock.monotonicSeconds()

        let previewID = "widget-\(cmd.commandID)"
        if ownerID == nil, let preview = activeWidgets.firstIndex(where: { $0.id == previewID && $0.phase == .building }) {
            let replacesCard = activeWidgets.contains { $0.phase == .ready && $0.ownerID == nil && !$0.pinned &&
                $0.title.caseInsensitiveCompare(title) == .orderedSame }
            if widgetID != previewID || replacesCard { activeWidgets.remove(at: preview) }
        }
        if let idx = matchingWidgetIndex(id: widgetID, explicitID: cmd.payload.drawingID, title: title, ownerID: ownerID) {
            var next = activeWidgets[idx]
            if !title.isEmpty { next.title = title }
            next.blocks = blocks
            next.html = html
            next.size = OverlayWidgetState.fittedSize(cmd.payload.widgetSize ?? next.size, blocks: blocks)
            next.phase = .ready
            next.buildingCallID = nil
            next.readyAtSec = now
            next.ownerID = ownerID ?? next.ownerID
            next.accentColor = accentColor
            activeWidgets[idx] = next
            return next.id
        } else {
            let anchorCG = nonOverlappingWidgetAnchor(near: rawAnchorCG, size: size, excludingID: widgetID)
            activeWidgets.append(OverlayWidgetState(
                id: widgetID,
                title: title.isEmpty ? "Interactive view" : title,
                blocks: blocks,
                html: html,
                anchorCG: anchorCG,
                size: size,
                phase: .ready,
                createdAtSec: now,
                readyAtSec: now,
                ownerID: ownerID,
                accentColor: accentColor
            ))
            return widgetID
        }
    }

    /// Programmatically present or update an interactive glass widget (useful for practice demos & tests).
    @discardableResult
    public func presentWidget(
        id: String = UUID().uuidString,
        title: String,
        blocks: [WidgetBlock] = [],
        html: String = "",
        anchorCG: CGPoint,
        size: CGSize = OverlayWidgetState.defaultSize,
        phase: WidgetPhase = .ready,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt
    ) -> String {
        let now = LiveClock.monotonicSeconds()
        let widget = OverlayWidgetState(
            id: id,
            title: title,
            blocks: blocks,
            html: html,
            anchorCG: anchorCG,
            size: size,
            phase: phase,
            createdAtSec: now,
            readyAtSec: phase == .ready ? now : nil,
            ownerID: ownerID,
            accentColor: accentColor
        )
        if let idx = activeWidgets.firstIndex(where: { $0.id == id }) {
            activeWidgets[idx] = widget
        } else {
            activeWidgets.append(widget)
        }
        return id
    }

    /// Dismisses one floating glass widget (from its × button, `dismiss_widget`, or `clear`).
    public func dismissWidget(id: String) {
        activeWidgets.removeAll { $0.id == id }
    }

    public func dismissAllWidgets() {
        activeWidgets.removeAll()
    }

    /// Receives an interaction payload from native widget action buttons or `window.computah.send(...)`.
    /// When no custom test/embed callback is installed, forwards the user's choice back to the live agent.
    public func handleWidgetMessage(widgetID: String, payload: String) {
        if let onWidgetInteraction {
            onWidgetInteraction(widgetID, payload)
            return
        }
        guard preferences.model.allowNetworkTransmission || isSessionRunning else { return }
        let title = activeWidgets.first(where: { $0.id == widgetID })?.title ?? "widget"
        submitOrSteerPrompt("From widget \"\(title)\": \(payload)")
    }
}
