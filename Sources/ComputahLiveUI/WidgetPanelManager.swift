import AppKit
import Charts
import Combine
import ComputahLiveCore
import SwiftUI
import WebKit

// MARK: - Interactive On-Screen Liquid Glass Widget Panel Manager

/// Manages floating, draggable Liquid Glass `NSPanel`s for model-generated interactive cards (`show_widget`).
/// - Native SwiftUI blocks (`metric`, `chart`, `slider`, `toggle`, `picker`, `checklist`, `text`, `actions`)
///   render with genuine macOS 26/27 SwiftUI controls and Swift Charts, streaming in block by block.
/// - Optional `.html` blocks (or legacy top-level HTML) render inside a transparent, zero-network CSP `WKWebView`.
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
        let headerH: CGFloat = 36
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
    public let widget: OverlayWidgetState
    public let reduceMotion: Bool
    public let onClose: () -> Void
    public let onMessage: (String) -> Void

    @State private var hovering = false
    @State private var webLoaded = false

    public init(
        widget: OverlayWidgetState,
        reduceMotion: Bool = false,
        onClose: @escaping () -> Void = {},
        onMessage: @escaping (String) -> Void = { _ in }
    ) {
        self.widget = widget
        self.reduceMotion = reduceMotion
        self.onClose = onClose
        self.onMessage = onMessage
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        VStack(spacing: 0) {
            // Clean native macOS header — no decorative status dot.
            HStack(spacing: 8) {
                Text(widget.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.primary.opacity(0.90))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(.primary.opacity(0.68))
                        .frame(width: 20, height: 20)
                        .background(Circle().fill(.primary.opacity(hovering ? 0.12 : 0.06)))
                }
                .buttonStyle(.plain)
                .opacity(hovering ? 1 : 0.55)
                .accessibilityLabel("Close \(widget.title)")
            }
            .padding(.horizontal, 16)
            .frame(height: 36)

            Divider().opacity(0.24)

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
                        onLoaded: { webLoaded = true },
                        onMessage: onMessage
                    )
                    .opacity(webLoaded || reduceMotion ? 1 : 0)
                    .blur(radius: (webLoaded || reduceMotion) ? 0 : 8)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.28), value: webLoaded)

                    if !webLoaded && !reduceMotion {
                        WidgetBuildingSkeleton(accent: widget.accentColor.swiftUIColor, reduceMotion: reduceMotion)
                    }
                } else {
                    WidgetBuildingSkeleton(accent: widget.accentColor.swiftUIColor, reduceMotion: reduceMotion)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(width: widget.size.width, height: widget.size.height + 36)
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

// MARK: - Emblem-Style Native SwiftUI Block Renderer

/// Renders typed `WidgetBlock` arrays using real macOS 26/27 SwiftUI controls (`Slider`, `Toggle`,
/// segmented `Picker`, Apple `Charts`, glass buttons, interactive checklists) with live reactive math.
struct NativeWidgetBlocksView: View {
    let blocks: [WidgetBlock]
    let accent: Color
    let accentHex: String
    let title: String
    let isStreaming: Bool
    let reduceMotion: Bool
    let onMessage: (String) -> Void

    @State private var numbers: [String: Double] = [:]
    @State private var bools: [String: Bool] = [:]
    @State private var strings: [String: String] = [:]
    @State private var checks: [String: Bool] = [:]

    private var env: [String: Double] {
        var out = numbers
        for (k, v) in bools { out[k] = v ? 1 : 0 }
        return out
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    render(block)
                        .transition(reduceMotion ? .identity : .opacity.combined(with: .scale(scale: 0.98)))
                }
                if isStreaming {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.primary.opacity(0.06))
                        .frame(height: 28)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { seedInitialState() }
        .onChange(of: blocks) { _, _ in seedInitialState() }
    }

    private func seedInitialState() {
        for block in blocks {
            switch block {
            case .slider(let id, _, _, _, _, let value, _):
                if numbers[id] == nil { numbers[id] = value }
            case .toggle(let id, _, let value):
                if bools[id] == nil { bools[id] = value }
            case .picker(let id, _, _, let value):
                if strings[id] == nil { strings[id] = value }
            case .checklist(let items):
                for item in items where checks[item.id] == nil { checks[item.id] = item.done }
            default:
                break
            }
        }
    }

    @ViewBuilder
    private func render(_ block: WidgetBlock) -> some View {
        switch block {
        case .metric(let label, let value, let expr, let format, let badge, let badgeExpr, let badgeFormat):
            let displayVal: String = {
                if let expr, let computed = WidgetExpression.evaluate(expr, env: env) {
                    return WidgetExpression.format(computed, style: format)
                }
                return value
            }()
            let displayBadge: String? = {
                if let badgeExpr, let computed = WidgetExpression.evaluate(badgeExpr, env: env) {
                    return WidgetExpression.format(computed, style: badgeFormat ?? "currency_delta")
                }
                return badge
            }()
            HStack(alignment: .firstTextBaseline) {
                VStack(alignment: .leading, spacing: 2) {
                    if !label.isEmpty {
                        Text(label)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    Text(displayVal)
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .monospacedDigit()
                        .foregroundStyle(.primary)
                        .contentTransition(.numericText())
                }
                Spacer()
                if let displayBadge, !displayBadge.isEmpty {
                    Text(displayBadge)
                        .font(.system(size: 11.5, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(accent)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                        .background(Capsule().fill(accent.opacity(0.14)))
                }
            }

        case .chart(let style, let staticPoints, let formula, let height):
            let computed = chartSeries(staticPoints: staticPoints, formula: formula)
            Chart {
                ForEach(computed.main) { pt in
                    if style == "bar" {
                        BarMark(x: .value("X", pt.label), y: .value("Value", pt.y))
                            .foregroundStyle(accent.gradient)
                            .cornerRadius(4)
                    } else {
                        if style == "area" {
                            AreaMark(x: .value("X", pt.label), y: .value("Value", pt.y))
                                .interpolationMethod(.catmullRom)
                                .foregroundStyle(
                                    LinearGradient(
                                        colors: [accent.opacity(0.28), accent.opacity(0.02)],
                                        startPoint: .top,
                                        endPoint: .bottom
                                    )
                                )
                        }
                        LineMark(x: .value("X", pt.label), y: .value("Value", pt.y))
                            .interpolationMethod(.catmullRom)
                            .foregroundStyle(accent)
                            .lineStyle(StrokeStyle(lineWidth: 2.4, lineCap: .round))
                    }
                }
                ForEach(computed.baseline) { pt in
                    LineMark(x: .value("X", pt.label), y: .value("Baseline", pt.y), series: .value("Series", "Baseline"))
                        .interpolationMethod(.catmullRom)
                        .foregroundStyle(.secondary.opacity(0.45))
                        .lineStyle(StrokeStyle(lineWidth: 1.4, dash: [4, 4]))
                }
            }
            .chartXAxis(.hidden)
            .chartYAxis {
                AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) {
                    AxisGridLine().foregroundStyle(.primary.opacity(0.07))
                    AxisValueLabel().font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }
            .frame(height: CGFloat(min(240, max(96, height ?? 128))))
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.primary.opacity(0.04))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(.primary.opacity(0.07), lineWidth: 0.5)
                    )
            )

        case .slider(let id, let label, let minV, let maxV, let step, let initial, let format):
            let binding = Binding<Double>(
                get: { numbers[id] ?? initial },
                set: { numbers[id] = $0 }
            )
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(label)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(WidgetExpression.format(binding.wrappedValue, style: format))
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(accent)
                }
                if let step, step > 0 {
                    Slider(value: binding, in: minV...maxV, step: step)
                        .tint(accent)
                } else {
                    Slider(value: binding, in: minV...maxV)
                        .tint(accent)
                }
            }

        case .toggle(let id, let label, let initial):
            let binding = Binding<Bool>(
                get: { bools[id] ?? initial },
                set: { bools[id] = $0 }
            )
            Toggle(label, isOn: binding)
                .toggleStyle(.switch)
                .font(.system(size: 13, weight: .medium))
                .tint(accent)

        case .picker(let id, let label, let options, let initial):
            let binding = Binding<String>(
                get: { strings[id] ?? initial },
                set: { strings[id] = $0 }
            )
            VStack(alignment: .leading, spacing: 6) {
                if let label, !label.isEmpty {
                    Text(label)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                }
                Picker(label ?? "", selection: binding) {
                    ForEach(options, id: \.self) { opt in
                        Text(opt).tag(opt)
                    }
                }
                .labelsHidden()
                .pickerStyle(.segmented)
            }

        case .checklist(let items):
            VStack(alignment: .leading, spacing: 7) {
                ForEach(items) { item in
                    let isDone = checks[item.id] ?? item.done
                    Button {
                        checks[item.id] = !isDone
                    } label: {
                        HStack(spacing: 9) {
                            Image(systemName: isDone ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(isDone ? accent : .secondary)
                            Text(item.text)
                                .font(.system(size: 13))
                                .strikethrough(isDone, color: .secondary)
                                .foregroundStyle(isDone ? .secondary : .primary)
                            Spacer()
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }

        case .text(let body, let icon):
            HStack(alignment: .top, spacing: 8) {
                if let icon, !icon.isEmpty {
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(accent)
                        .padding(.top, 2)
                }
                Text(body)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case .actions(let buttons):
            HStack(spacing: 8) {
                ForEach(buttons) { btn in
                    if btn.prominent {
                        Button(btn.label) { sendAction(btn.id) }
                            .buttonStyle(.glassProminent)
                            .tint(accent)
                            .controlSize(.regular)
                    } else {
                        Button(btn.label) { sendAction(btn.id) }
                            .buttonStyle(.glass)
                            .controlSize(.regular)
                    }
                }
            }

        case .html(let source, let height):
            SandboxedWidgetWebView(
                html: WidgetHTMLShell.wrap(html: source, title: title, accentHex: accentHex),
                onLoaded: {},
                onMessage: onMessage
            )
            .frame(height: CGFloat(min(360, max(100, height ?? 180))))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private struct ChartDatum: Identifiable {
        let id: Int
        let label: String
        let y: Double
    }

    private func chartSeries(staticPoints: [WidgetChartPoint], formula: WidgetChartFormula?) -> (main: [ChartDatum], baseline: [ChartDatum]) {
        if let f = formula {
            var main: [ChartDatum] = []
            var base: [ChartDatum] = []
            let span = f.maxX - f.minX
            for i in 0...f.steps {
                let x = f.minX + span * Double(i) / Double(f.steps)
                var localEnv = env
                localEnv["x"] = x
                let xLabel = "\(f.xPrefix ?? "")\(Int(x.rounded()))\(f.xSuffix ?? "")"
                if let y = WidgetExpression.evaluate(f.expr, env: localEnv) {
                    main.append(ChartDatum(id: i, label: xLabel, y: y))
                }
                if let bExpr = f.baselineExpr, let by = WidgetExpression.evaluate(bExpr, env: localEnv) {
                    base.append(ChartDatum(id: i, label: xLabel, y: by))
                }
            }
            return (main, base)
        }
        return (
            staticPoints.enumerated().map { ChartDatum(id: $0.offset, label: $0.element.x, y: $0.element.y) },
            []
        )
    }

    private func sendAction(_ id: String) {
        var stateDict: [String: Any] = ["action": id]
        if !numbers.isEmpty { stateDict["numbers"] = numbers }
        if !bools.isEmpty { stateDict["bools"] = bools }
        if !strings.isEmpty { stateDict["strings"] = strings }
        if let data = try? JSONSerialization.data(withJSONObject: stateDict),
           let json = String(data: data, encoding: .utf8) {
            onMessage(json)
        }
    }
}

/// Serene shimmering glass placeholder shown while the first block or HTML streams —
/// ensures the user never sees raw JSON or HTML tags being typed.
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
                .fill(accent.opacity(pulse ? 0.12 : 0.05))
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

// MARK: - Sandboxed Transparent WKWebView (for Custom SVG/Canvas Escape Hatch)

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
