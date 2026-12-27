import AppKit
import Charts
import Combine
import ClankerCore
import SwiftUI
import WebKit

// MARK: - Interactive On-Screen Liquid Glass Widget Panel Manager

/// Manages floating, draggable Liquid Glass `NSPanel`s for model-generated interactive cards (`show_widget`).
/// - Native SwiftUI blocks (`metric`, `chart`, `slider`, `toggle`, `picker`, `checklist`, `text`, `actions`)
///   render with genuine macOS 26/27 SwiftUI controls and Swift Charts, streaming in block by block.
/// - Optional `.html` blocks (or legacy top-level HTML) render inside a transparent, zero-network CSP `WKWebView`.
public final class WidgetHoverState: ObservableObject {
    @Published public var hovering = false
    public init() {}
}

@MainActor
public final class WidgetPanelManager {
    private let controller: LiveCompanionController
    private var panelsByID: [String: NSPanel] = [:]
    private var lastAnchorByID: [String: CGPoint] = [:]
    private var hoverStatesByID: [String: WidgetHoverState] = [:]
    private var hoverMonitors: [Any] = []
    private var cancellable: AnyCancellable?
    private var recordingObserver: NSObjectProtocol?
    public var onPanelsChanged: (() -> Void)?

    public init(controller: LiveCompanionController) {
        self.controller = controller
    }

    isolated deinit {
        stop()
    }

    public func start() {
        cancellable?.cancel()
        cancellable = controller.$activeWidgets
            .receive(on: RunLoop.main)
            .sink { [weak self] widgets in
                self?.syncPanels(with: widgets)
            }
        if recordingObserver == nil {
            recordingObserver = RecordingVisibility.observe { [weak self] sharingType in
                guard let self else { return }
                for panel in self.panelsByID.values { panel.sharingType = sharingType }
            }
        }
        syncPanels(with: controller.activeWidgets)
    }

    public func stop() {
        cancellable?.cancel()
        cancellable = nil
        removeHoverMonitors()
        if let recordingObserver { NotificationCenter.default.removeObserver(recordingObserver) }
        recordingObserver = nil
        let hadPanels = !panelsByID.isEmpty
        for panel in panelsByID.values { panel.orderOut(nil) }
        panelsByID.removeAll()
        lastAnchorByID.removeAll()
        hoverStatesByID.removeAll()
        if hadPanels { onPanelsChanged?() }
    }

    public var widgetWindowNumbers: Set<CGWindowID> {
        Set(panelsByID.values.compactMap { $0.windowNumber > 0 ? CGWindowID($0.windowNumber) : nil })
    }

    private func removeHoverMonitors() {
        hoverMonitors.forEach(NSEvent.removeMonitor)
        hoverMonitors.removeAll()
    }

    private func refreshHover() {
        let mouse = NSEvent.mouseLocation
        for (id, panel) in panelsByID {
            let over = panel.isVisible && panel.frame.contains(mouse)
            if let state = hoverStatesByID[id], state.hovering != over {
                state.hovering = over
            }
        }
    }

    private func updateHoverMonitors() {
        if panelsByID.isEmpty {
            removeHoverMonitors()
            return
        }
        refreshHover()
        guard hoverMonitors.isEmpty else { return }
        let mask: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .leftMouseUp, .rightMouseUp]
        let onMove: (NSEvent) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshHover() }
        }
        if let global = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: onMove) {
            hoverMonitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { event in
            onMove(event)
            return event
        }) {
            hoverMonitors.append(local)
        }
    }

    private func syncPanels(with widgets: [OverlayWidgetState]) {
        let activeIDs = Set(widgets.map(\.id))
        var topologyChanged = false
        for (id, panel) in panelsByID where !activeIDs.contains(id) {
            panel.orderOut(nil)
            panelsByID.removeValue(forKey: id)
            lastAnchorByID.removeValue(forKey: id)
            hoverStatesByID.removeValue(forKey: id)
            topologyChanged = true
        }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? controller.primaryDisplayHeight
        for widget in widgets {
            let panelFrame = appKitFrame(for: widget, primaryHeight: primaryHeight)
            if let existing = panelsByID[widget.id] {
                let hoverState = hoverStatesByID[widget.id] ?? WidgetHoverState()
                hoverStatesByID[widget.id] = hoverState
                if let host = existing.contentView as? NSHostingView<GlassWidgetCardView> {
                    host.rootView = makeRootView(for: widget, hoverState: hoverState)
                }
                let anchorChanged = lastAnchorByID[widget.id] != widget.anchorCG
                let sizeChanged = abs(existing.frame.width - panelFrame.width) > 1 || abs(existing.frame.height - panelFrame.height) > 1
                if anchorChanged {
                    lastAnchorByID[widget.id] = widget.anchorCG
                    existing.setFrame(panelFrame, display: true, animate: !controller.effectiveReduceMotion)
                } else if sizeChanged {
                    var x = existing.frame.midX - panelFrame.width / 2
                    var y = existing.frame.midY - panelFrame.height / 2
                    if let visible = (existing.screen ?? NSScreen.main)?.visibleFrame.insetBy(dx: 16, dy: 16) {
                        x = min(max(x, visible.minX), max(visible.minX, visible.maxX - panelFrame.width))
                        y = min(max(y, visible.minY), max(visible.minY, visible.maxY - panelFrame.height))
                    }
                    let resized = NSRect(x: x, y: y, width: panelFrame.width, height: panelFrame.height)
                    existing.setFrame(resized, display: true, animate: !controller.effectiveReduceMotion)
                }
            } else {
                let hoverState = WidgetHoverState()
                hoverStatesByID[widget.id] = hoverState
                let panel = makePanel(frame: panelFrame, widget: widget, hoverState: hoverState)
                panelsByID[widget.id] = panel
                lastAnchorByID[widget.id] = widget.anchorCG
                panel.orderFrontRegardless()
                topologyChanged = true
            }
        }
        updateHoverMonitors()
        if topologyChanged { onPanelsChanged?() }
    }

    private func makePanel(frame: NSRect, widget: OverlayWidgetState, hoverState: WidgetHoverState) -> NSPanel {
        Self.makeFloatingPanel(frame: frame, content: FirstMouseHostingView(rootView: makeRootView(for: widget, hoverState: hoverState)))
    }

    static func makeFloatingPanel(frame: NSRect, content: NSView) -> NSPanel {
        let panel = WidgetFloatingPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // Panels hide whenever their app is inactive by default, and this app almost never is.
        panel.hidesOnDeactivate = false
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        // Float above the .statusBar overlay so Frost Spotlight never obscures interactive widgets.
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.sharingType = RecordingVisibility.sharingType
        content.frame = NSRect(origin: .zero, size: frame.size)
        panel.contentView = content
        return panel
    }

    private func makeRootView(for widget: OverlayWidgetState, hoverState: WidgetHoverState) -> GlassWidgetCardView {
        GlassWidgetCardView(
            widget: widget,
            reduceMotion: controller.effectiveReduceMotion,
            hoverState: hoverState,
            onClose: { [weak controller] in
                controller?.dismissWidget(id: widget.id)
            },
            onMessage: { [weak controller] payload in
                controller?.handleWidgetMessage(widgetID: widget.id, payload: payload)
            }
        )
    }

    private func appKitFrame(for widget: OverlayWidgetState, primaryHeight: CGFloat) -> NSRect {
        let headerH = GlassWidgetCardView.headerHeight
        let total = CGSize(width: widget.size.width, height: widget.size.height + headerH)
        let appKitCenter = CGPoint(x: widget.anchorCG.x, y: primaryHeight - widget.anchorCG.y)
        var origin = CGPoint(x: appKitCenter.x - total.width / 2, y: appKitCenter.y - total.height / 2)
        if let screen = NSScreen.screens.first(where: { $0.frame.contains(appKitCenter) }) ?? NSScreen.main {
            let visible = screen.visibleFrame.insetBy(dx: 16, dy: 16)
            origin.x = min(max(visible.minX, origin.x), max(visible.minX, visible.maxX - total.width))
            origin.y = min(max(visible.minY, origin.y), max(visible.minY, visible.maxY - total.height))
        }
        return NSRect(origin: origin, size: total)
    }
}

private final class WidgetFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

// MARK: - Native SwiftUI Liquid Glass Widget Card

public struct GlassWidgetCardView: View {
    static let headerHeight: CGFloat = 36
    public let widget: OverlayWidgetState
    public let reduceMotion: Bool
    public let onClose: () -> Void
    public let onMessage: (String) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject private var hoverState: WidgetHoverState
    @State private var webLoaded = false

    private var hovering: Bool { hoverState.hovering }

    public init(
        widget: OverlayWidgetState,
        reduceMotion: Bool = false,
        hoverState: WidgetHoverState = WidgetHoverState(),
        onClose: @escaping () -> Void = {},
        onMessage: @escaping (String) -> Void = { _ in }
    ) {
        self.widget = widget
        self.reduceMotion = reduceMotion
        self._hoverState = ObservedObject(wrappedValue: hoverState)
        self.onClose = onClose
        self.onMessage = onMessage
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        VStack(spacing: 0) {
            // Plain header: the title, and a close button that only appears on hover.
            HStack(spacing: 8) {
                Text(widget.title.isEmpty ? "Preparing view" : widget.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .help(widget.title)
                Spacer(minLength: 8)
                if widget.phase == .building && !reduceMotion {
                    ProgressView().controlSize(.small).accessibilityLabel("Loading")
                }
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.quiet)
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(.primary.opacity(0.08)))
                        .contentShape(Circle())
                }
                .buttonStyle(.glyph)
                .opacity(hovering ? 1 : 0)
                .scaleEffect(hovering ? 1 : 0.8)
                .animation(reduceMotion ? nil : .spring(response: 0.25, dampingFraction: 0.85), value: hovering)
                .accessibilityLabel("Close \(widget.title)")
            }
            .padding(.leading, 18)
            .padding(.trailing, 10)
            .frame(height: Self.headerHeight)
            .contentShape(Rectangle())

            ZStack {
                if !widget.blocks.isEmpty {
                    NativeWidgetBlocksView(
                        blocks: widget.blocks,
                        accent: widget.accentColor.swiftUIColor,
                        accentHex: widget.accentColor.hex,
                        title: widget.title,
                        isStreaming: widget.phase == .building,
                        reduceMotion: reduceMotion,
                        onMessage: onMessage
                    )
                } else if widget.phase == .ready && !widget.html.isEmpty {
                    SandboxedWidgetWebView(
                        html: WidgetHTMLShell.wrap(html: widget.html, title: widget.title, accentHex: widget.accentColor.hex),
                        onLoaded: { webLoaded = true }
                    )
                    .opacity(webLoaded || reduceMotion ? 1 : 0)
                    .blur(radius: (webLoaded || reduceMotion) ? 0 : 8)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: webLoaded)

                    if !webLoaded && !reduceMotion {
                        WidgetBuildingSkeleton(accent: widget.accentColor.swiftUIColor, reduceMotion: reduceMotion)
                    }
                } else if widget.phase == .building {
                    WidgetBuildingSkeleton(accent: widget.accentColor.swiftUIColor, reduceMotion: reduceMotion)
                } else {
                    Text(widget.title)
                        .font(.system(size: 13))
                        .foregroundStyle(.quiet)
                        .padding(18)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: widget.size.width, height: widget.size.height + Self.headerHeight)
        // Native controls that do follow this (the slider) keep their accent in a background panel.
        .environment(\.appearsActive, true)
        // A quiet veil in the window colour, so busy photos behind the panel can't muddy charts and text.
        .background(shape.fill(Color(nsColor: .windowBackgroundColor).opacity(colorScheme == .dark ? 0.91 : 0.95)))
        .liveGlass(shape)
        .clipShape(shape)
    }
}
