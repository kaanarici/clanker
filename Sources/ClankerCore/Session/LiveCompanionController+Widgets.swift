import CoreGraphics
import Foundation

/// On-screen glass widgets (`show_widget`): placing, previewing while they stream, committing and dismissing.
extension LiveCompanionController {
    /// Finds a non-overlapping anchor for a new widget so two cards never stack directly on top of each other.
    /// Where a new widget goes: where the model placed it (or the middle of the screenshot it saw), moved over so two
    /// cards never stack directly on top of each other.
    private func anchor(for cmd: ActivePreviewCommand, size: CGSize, id: String) -> CGPoint {
        let window = cmd.sourceObservation.windowBoundsCG
        let desired = cmd.payload.pointsCG(on: cmd.sourceObservation).first ?? CGPoint(x: window.midX, y: window.midY)
        let others = activeWidgets.filter { $0.id != id }
        guard others.contains(where: { hypot($0.anchorCG.x - desired.x, $0.anchorCG.y - desired.y) < 100 }) else { return desired }
        func card(at center: CGPoint, _ size: CGSize) -> CGRect {
            CGRect(x: center.x - size.width / 2, y: center.y - size.height / 2, width: size.width, height: size.height)
        }
        let home = overlayEngine.displayBoundsCG.first { $0.contains(desired) }
        let dx = size.width + 18, dy = size.height + 18
        return [(dx, 0), (-dx, 0), (0, dy), (0, -dy), (dx / 2, 44)].map { CGPoint(x: desired.x + $0.0, y: desired.y + $0.1) }.first { place in
            let rect = card(at: place, size)
            return home?.insetBy(dx: 16, dy: 16).contains(rect) != false
                && !others.contains { card(at: $0.anchorCG, $0.size).insetBy(dx: -8, dy: -8).intersects(rect) }
        } ?? CGPoint(x: desired.x + 36, y: desired.y + 36)
    }

    /// Opens or updates a floating glass widget in `.building` phase while arguments stream (never raw HTML).
    func previewWidgetBuilding(from cmd: ActivePreviewCommand, ownerID: String? = nil, accentColor: AgentColor = .cobalt) {
        // Keep the existing card usable until a replacement is complete. Never open a
        // second placeholder over it. Only complete top-level ids arrive from the adapter.
        let widgetID = cmd.payload.drawingID ?? "widget-\(cmd.commandID)"
        if activeWidgets.contains(where: { $0.id == widgetID && $0.buildingCallID != cmd.commandID }) { return }
        let title = (cmd.payload.widgetTitle ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let size = OverlayWidgetState.clampedSize(cmd.payload.widgetSize ?? OverlayWidgetState.defaultSize)
        let blocks = cmd.payload.widgetBlocks ?? []
        if let idx = activeWidgets.firstIndex(where: { $0.buildingCallID == cmd.commandID }) {
            var next = activeWidgets[idx]
            if !title.isEmpty { next.title = title }
            if !blocks.isEmpty { next.blocks = blocks }
            if cmd.payload.widgetSize != nil { next.size = size }
            if next != activeWidgets[idx] { activeWidgets[idx] = next }
        } else {
            var preview = OverlayWidgetState(id: widgetID, title: title, blocks: blocks, anchorCG: anchor(for: cmd, size: size, id: widgetID),
                                             size: size, phase: .building, ownerID: ownerID, accentColor: accentColor)
            preview.buildingCallID = cmd.commandID
            activeWidgets.append(preview)
        }
    }

    /// Commits a complete HTML/SVG/JS widget and transitions its glass card from `.building` to `.ready`.
    @discardableResult
    func commitWidget(from cmd: ActivePreviewCommand, ownerID: String? = nil, accentColor: AgentColor = .cobalt) -> String {
        let previewID = "widget-\(cmd.commandID)", widgetID = cmd.payload.drawingID ?? previewID
        let title = (cmd.payload.widgetTitle ?? "Interactive view").trimmingCharacters(in: .whitespacesAndNewlines)
        let blocks = cmd.payload.widgetBlocks ?? []

        if let preview = activeWidgets.firstIndex(where: { $0.id == previewID && $0.ownerID == ownerID && $0.phase == .building }) {
            let replacesCard = activeWidgets.contains { $0.phase == .ready && $0.ownerID == ownerID && !$0.pinned &&
                $0.title.caseInsensitiveCompare(title) == .orderedSame }
            if widgetID != previewID || replacesCard { activeWidgets.remove(at: preview) }
        }
        // The card with this id or, when the model named none, an unpinned one with the same title is updated in place.
        let existing = activeWidgets.firstIndex { $0.id == widgetID } ?? (cmd.payload.drawingID != nil || title.isEmpty ? nil : activeWidgets.firstIndex {
            !$0.pinned && $0.ownerID == ownerID && $0.title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == title.lowercased()
        })
        let size = OverlayWidgetState.fittedSize(cmd.payload.widgetSize ?? existing.map { activeWidgets[$0].size } ?? OverlayWidgetState.defaultSize, blocks: blocks)
        var widget = existing.map { activeWidgets[$0] } ?? OverlayWidgetState(
            id: widgetID, title: "Interactive view", anchorCG: anchor(for: cmd, size: size, id: widgetID), size: size, phase: .ready)
        if existing != nil, widget.phase == .building || !cmd.payload.points.isEmpty {
            widget.anchorCG = anchor(for: cmd, size: size, id: widgetID)
        }
        if !title.isEmpty { widget.title = title }
        widget.blocks = blocks
        widget.html = cmd.payload.widgetHTML ?? ""
        widget.size = size
        widget.phase = .ready
        widget.buildingCallID = nil
        widget.ownerID = ownerID ?? widget.ownerID
        widget.accentColor = accentColor
        if let existing { activeWidgets[existing] = widget } else { activeWidgets.append(widget) }
        return widget.id
    }

    /// Dismisses one floating glass widget (from its × button, `dismiss_widget`, or `clear`).
    public func dismissWidget(id: String) { activeWidgets.removeAll { $0.id == id } }

    public func dismissAllWidgets() { activeWidgets.removeAll() }

    /// Receives an interaction payload from native widget action buttons.
    /// When no custom test/embed callback is installed, forwards the user's choice back to the live agent.
    public func handleWidgetMessage(widgetID: String, payload: String) {
        if let onWidgetInteraction { return onWidgetInteraction(widgetID, payload) }
        guard preferences.model.allowNetworkTransmission || isSessionRunning else { return }
        let title = activeWidgets.first(where: { $0.id == widgetID })?.title ?? "widget"
        submitOrSteerPrompt("From widget \"\(title)\": \(payload)")
    }
}
