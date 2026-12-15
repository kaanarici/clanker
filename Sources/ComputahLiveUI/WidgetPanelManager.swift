import AppKit
import Combine
import ComputahLiveCore
import SwiftUI
import WebKit

// MARK: - Interactive On-Screen Liquid Glass Widget Panel Manager

/// Manages floating, draggable, sandboxed Liquid Glass `NSPanel`s for model-generated
/// interactive HTML/CSS/SVG/JS demos (`show_widget`).
/// - While streaming (`.building`), displays a serene frosted shimmer card — never raw HTML.
/// - Once complete (`.ready`), resolves from blur into focus into a transparent `WKWebView`
///   styled with Computah Live's Liquid Glass CSS tokens and a strict zero-network CSP.
@MainActor
public final class WidgetPanelManager {
    private let controller: LiveCompanionController
    private var panelsByID: [String: NSPanel] = [:]
    private var cancellable: AnyCancellable?
    private var recordingObserver: NSObjectProtocol?

    public init(controller: LiveCompanionController) {
        self.controller = controller
    }

    public func start() {
        cancellable = controller.$activeWidgets
            .receive(on: RunLoop.main)
            .sink { [weak self] widgets in
                self?.syncPanels(with: widgets)
            }
        recordingObserver = NotificationCenter.default.addObserver(
            forName: RecordingVisibility.changed,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                for panel in self.panelsByID.values {
                    panel.sharingType = RecordingVisibility.sharingType
                }
            }
        }
        syncPanels(with: controller.activeWidgets)
    }

    public func stop() {
        cancellable?.cancel()
        cancellable = nil
        if let recordingObserver { NotificationCenter.default.removeObserver(recordingObserver) }
        recordingObserver = nil
        for panel in panelsByID.values { panel.orderOut(nil) }
        panelsByID.removeAll()
    }

    public var widgetWindowNumbers: Set<CGWindowID> {
        Set(panelsByID.values.compactMap { $0.windowNumber > 0 ? CGWindowID($0.windowNumber) : nil })
    }

    private func syncPanels(with widgets: [OverlayWidgetState]) {
        let activeIDs = Set(widgets.map(\.id))
        for (id, panel) in panelsByID where !activeIDs.contains(id) {
            panel.orderOut(nil)
            panelsByID.removeValue(forKey: id)
        }

        let primaryHeight = NSScreen.screens.first?.frame.height ?? controller.primaryDisplayHeight
        for widget in widgets {
            let panelFrame = appKitFrame(for: widget, primaryHeight: primaryHeight)
            if let existing = panelsByID[widget.id] {
                if let host = existing.contentView as? NSHostingView<GlassWidgetCardView> {
                    host.rootView = makeRootView(for: widget)
                }
                if abs(existing.frame.width - panelFrame.width) > 1 || abs(existing.frame.height - panelFrame.height) > 1 {
                    let resized = NSRect(
                        x: existing.frame.midX - panelFrame.width / 2,
                        y: existing.frame.midY - panelFrame.height / 2,
                        width: panelFrame.width,
                        height: panelFrame.height
                    )
                    existing.setFrame(resized, display: true, animate: !controller.effectiveReduceMotion)
                }
            } else {
                let panel = makePanel(frame: panelFrame, widget: widget)
                panelsByID[widget.id] = panel
                panel.orderFrontRegardless()
            }
        }
    }

    private func makePanel(frame: NSRect, widget: OverlayWidgetState) -> NSPanel {
        let panel = WidgetFloatingPanel(
            contentRect: frame,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.isMovableByWindowBackground = true
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.sharingType = RecordingVisibility.sharingType
        let host = NSHostingView(rootView: makeRootView(for: widget))
        host.frame = NSRect(origin: .zero, size: frame.size)
        panel.contentView = host
        return panel
    }

    private func makeRootView(for widget: OverlayWidgetState) -> GlassWidgetCardView {
        GlassWidgetCardView(
            widget: widget,
            reduceMotion: controller.effectiveReduceMotion,
            onClose: { [weak controller] in
                controller?.dismissWidget(id: widget.id)
            },
            onMessage: { [weak controller] payload in
                controller?.handleWidgetMessage(widgetID: widget.id, payload: payload)
            }
        )
    }

    private func appKitFrame(for widget: OverlayWidgetState, primaryHeight: CGFloat) -> NSRect {
        let headerH: CGFloat = 34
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

// MARK: - Glass Widget SwiftUI Card

struct GlassWidgetCardView: View {
    let widget: OverlayWidgetState
    let reduceMotion: Bool
    let onClose: () -> Void
    let onMessage: (String) -> Void

    @State private var hovering = false
    @State private var webLoaded = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 20, style: .continuous)
        VStack(spacing: 0) {
            // Subtle draggable Liquid Glass header
            HStack(spacing: 8) {
                Circle()
                    .fill(widget.accentColor.swiftUIColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: widget.accentColor.swiftUIColor.opacity(0.5), radius: 4)
                Text(widget.title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.88))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.primary.opacity(0.7))
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(.primary.opacity(hovering ? 0.12 : 0.06)))
                }
                .buttonStyle(.plain)
                .opacity(hovering ? 1 : 0.55)
                .accessibilityLabel("Close \(widget.title)")
            }
            .padding(.horizontal, 14)
            .frame(height: 34)

            Divider().opacity(0.28)

            ZStack {
                if widget.phase == .ready {
                    SandboxedWidgetWebView(
                        html: WidgetHTMLShell.wrap(html: widget.html, title: widget.title, accentHex: widget.accentColor.hex),
                        onLoaded: { webLoaded = true },
                        onMessage: onMessage
                    )
                    .opacity(webLoaded || reduceMotion ? 1 : 0)
                    .blur(radius: (webLoaded || reduceMotion) ? 0 : 8)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: webLoaded)
                }

                if widget.phase == .building || (!webLoaded && !reduceMotion) {
                    WidgetBuildingSkeleton(accent: widget.accentColor.swiftUIColor, reduceMotion: reduceMotion)
                        .transition(.opacity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: widget.size.width, height: widget.size.height + 34)
        .liveGlass(shape, interactive: true)
        .clipShape(shape)
        .overlay(
            shape.strokeBorder(
                LinearGradient(colors: [.white.opacity(0.55), .white.opacity(0.14)], startPoint: .top, endPoint: .bottom),
                lineWidth: 1
            )
            .allowsHitTesting(false)
        )
        .onHover { hovering = $0 }
    }
}

/// Serene shimmering glass placeholder shown while the model streams HTML arguments —
/// ensures the user never sees raw HTML tags being typed.
private struct WidgetBuildingSkeleton: View {
    let accent: Color
    let reduceMotion: Bool
    @State private var pulse = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.primary.opacity(pulse ? 0.10 : 0.05))
                .frame(height: 22)
                .frame(maxWidth: 180)
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(accent.opacity(pulse ? 0.14 : 0.06))
                .frame(maxHeight: .infinity)
            HStack(spacing: 10) {
                Capsule().fill(.primary.opacity(pulse ? 0.10 : 0.05)).frame(height: 12)
                Capsule().fill(.primary.opacity(pulse ? 0.09 : 0.04)).frame(width: 72, height: 12)
            }
        }
        .padding(16)
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }
}

// MARK: - Sandboxed Transparent WKWebView

private struct SandboxedWidgetWebView: NSViewRepresentable {
    let html: String
    let onLoaded: () -> Void
    let onMessage: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onLoaded: onLoaded, onMessage: onMessage)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true
        config.userContentController.add(context.coordinator, name: "computah")

        let webView = WKWebView(frame: .zero, configuration: config)
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        webView.allowsBackForwardNavigationGestures = false
        webView.allowsMagnification = false
        context.coordinator.lastHTML = html
        webView.loadHTMLString(html, baseURL: nil)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        context.coordinator.onLoaded = onLoaded
        context.coordinator.onMessage = onMessage
        if context.coordinator.lastHTML != html {
            context.coordinator.lastHTML = html
            webView.loadHTMLString(html, baseURL: nil)
        }
    }

    static func dismantleNSView(_ webView: WKWebView, coordinator: Coordinator) {
        webView.configuration.userContentController.removeScriptMessageHandler(forName: "computah")
    }

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var lastHTML: String = ""
        var onLoaded: () -> Void
        var onMessage: (String) -> Void

        init(onLoaded: @escaping () -> Void, onMessage: @escaping (String) -> Void) {
            self.onLoaded = onLoaded
            self.onMessage = onMessage
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onLoaded()
        }

        /// Block every external navigation — only initial inline HTML loads are permitted.
        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            if navigationAction.navigationType == .other, navigationAction.request.url?.absoluteString == "about:blank" {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.name == "computah" else { return }
            let text = (message.body as? String) ?? String(describing: message.body)
            onMessage(text)
        }
    }
}
