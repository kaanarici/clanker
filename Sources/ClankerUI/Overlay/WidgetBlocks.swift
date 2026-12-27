import AppKit
import Charts
import ClankerCore
import SwiftUI
import WebKit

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

    @Environment(\.colorScheme) private var colorScheme
    @State private var numbers: [String: Double] = [:]
    @State private var bools: [String: Bool] = [:]
    @State private var strings: [String: String] = [:]
    @State private var checks: [String: Bool] = [:]

    /// Brighter accent tint for text and pills over dark glass so numbers clear WCAG AA contrast.
    private var accentText: Color {
        colorScheme == .dark ? accent.mix(with: .white, by: 0.44) : accent
    }

    /// Higher-contrast muted label color over translucent dark glass (avoids dim ~3:1 .secondary text).
    private var labelMuted: Color {
        .primary.opacity(colorScheme == .dark ? 0.80 : 0.65)
    }

    private var env: [String: Double] {
        var out = numbers
        for block in blocks {
            switch block {
            case .picker(let id, _, let options, let value):
                out[id] = Double(options.firstIndex(of: strings[id] ?? value) ?? 0)
            case .toggle(let id, _, let value):
                out[id] = (bools[id] ?? value) ? 1 : 0
            case .slider(let id, _, _, _, _, let value, _):
                out[id] = numbers[id] ?? value
            default: break
            }
        }
        return out
    }

    var body: some View {
        ScrollView(.vertical, showsIndicators: true) {
            VStack(alignment: .leading, spacing: 12) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    render(block)
                        .transition(reduceMotion ? .opacity : .blockFocus)
                }
                if isStreaming {
                    StreamingPlaceholder(reduceMotion: reduceMotion)
                        .transition(.opacity)
                }
            }
            .padding(.horizontal, 18)
            .padding(.top, 8)
            .padding(.bottom, 18)
            .animation(reduceMotion ? nil : .smooth(duration: 0.18), value: blocks.count)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: isStreaming)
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

    private var compactMetrics: Bool {
        blocks.filter { if case .metric = $0 { return true }; return false }.count > 1
    }

    @ViewBuilder
    private func render(_ block: WidgetBlock) -> some View {
        switch block {
        case .metric(let label, let value, let expr, let format, let badge, let badgeExpr, let badgeFormat):
            let displayVal: String = {
                if let expr, let computed = WidgetExpression.evaluate(expr, env: env) {
                    return WidgetExpression.format(computed, style: format)
                }
                return value.isEmpty ? "—" : value
            }()
            let displayBadge: String? = {
                if let badgeExpr, let computed = WidgetExpression.evaluate(badgeExpr, env: env) {
                    return WidgetExpression.format(computed, style: badgeFormat ?? "currency_delta")
                }
                return badge
            }()
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if compactMetrics {
                    Text(label).font(.system(size: 13, weight: .medium)).lineLimit(2)
                    if let displayBadge, !displayBadge.isEmpty {
                        Text(displayBadge).font(.caption.weight(.medium)).foregroundStyle(accentText).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Text(displayVal).font(.system(size: 17, weight: .semibold)).monospacedDigit()
                        .lineLimit(1).minimumScaleFactor(0.75).layoutPriority(1)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        if !label.isEmpty {
                            Text(label)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(labelMuted)
                        }
                        Text(displayVal)
                            .font(.system(size: 27, weight: .semibold))
                            .lineLimit(1).minimumScaleFactor(0.7)
                            .monospacedDigit()
                            .foregroundStyle(.primary)
                            .contentTransition(.numericText())
                    }
                    Spacer()
                    if let displayBadge, !displayBadge.isEmpty {
                        Text(displayBadge)
                            .font(.system(size: 11.5, weight: .semibold))
                            .monospacedDigit()
                            .foregroundStyle(accentText)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(Capsule().fill(accent.opacity(colorScheme == .dark ? 0.24 : 0.14)))
                    }
                }
            }

        case .chart(let style, let staticPoints, let formula, let height):
            let computed = chartSeries(staticPoints: staticPoints, formula: formula)
            if ["bar", "horizontal", "horizontal_bar"].contains(style), (1...5).contains(computed.main.count),
               computed.baseline.isEmpty, computed.main.allSatisfy({ $0.y >= 0 }) {
                comparisonRows(computed.main)
            } else {
                Chart {
                    ForEach(computed.main) { pt in
                        if style == "bar" {
                            BarMark(x: .value("X", pt.label), y: .value("Value", pt.y))
                                .foregroundStyle(accent)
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
                // A label for every point collides on long series; show about six, like Charts' own numeric axes.
                .chartXAxis {
                    let labels = computed.main.map(\.label)
                    let step = max(1, Int((Double(labels.count) / 6).rounded(.up)))
                    AxisMarks(values: labels.enumerated().filter { $0.offset % step == 0 }.map(\.element)) {
                        AxisValueLabel().font(.system(size: 10).monospacedDigit()).foregroundStyle(labelMuted)
                    }
                }
                .chartXScale(range: .plotDimension(padding: 8))
                .chartYAxis {
                    AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) {
                        AxisGridLine().foregroundStyle(.primary.opacity(0.08))
                        AxisValueLabel(format: FloatingPointFormatStyle<Double>.number.notation(.compactName))
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(labelMuted)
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

            }

        case .slider(let id, let label, let minV, let maxV, let step, let initial, let format):
            let binding = Binding<Double>(
                get: { numbers[id] ?? initial },
                set: { numbers[id] = $0 }
            )
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(label)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(labelMuted)
                    Spacer()
                    Text(WidgetExpression.format(binding.wrappedValue, style: format))
                        .font(.system(size: 12.5, weight: .semibold))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .foregroundStyle(accentText)
                }
                Group {
                    if let step, step > 0 {
                        Slider(value: binding, in: minV...maxV, step: step) { Text(label) }
                    } else {
                        Slider(value: binding, in: minV...maxV) { Text(label) }
                    }
                }
                .labelsHidden()
                .tint(accent)
                .accessibilityValue(WidgetExpression.format(binding.wrappedValue, style: format))
            }

        case .toggle(let id, let label, let initial):
            let binding = Binding<Bool>(
                get: { bools[id] ?? initial },
                set: { bools[id] = $0 }
            )
            Toggle(label, isOn: binding)
                .toggleStyle(LiveSwitchStyle(accent: accent, reduceMotion: reduceMotion))
                .font(.system(size: 13, weight: .medium))

        case .picker(let id, let label, let options, let initial):
            let binding = Binding<String>(
                get: { strings[id] ?? initial },
                set: { strings[id] = $0 }
            )
            VStack(alignment: .leading, spacing: 6) {
                if let label, !label.isEmpty {
                    Text(label)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(labelMuted)
                }
                if options.count > 3 || options.contains(where: { $0.count > 12 }) {
                    Picker(label ?? "Select", selection: binding) {
                        ForEach(options, id: \.self) { Text($0).tag($0) }
                    }.pickerStyle(.menu).labelsHidden()
                } else {
                    GlassSegmentedPicker(options: options, selection: binding, reduceMotion: reduceMotion)
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel(label ?? "Select")
                }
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
                    .accessibilityRepresentation { Toggle(item.text, isOn: Binding(get: { isDone }, set: { checks[item.id] = $0 })) }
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
                    .foregroundStyle(labelMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }

        case .actions(let buttons):
            HStack(spacing: 8) {
                ForEach(buttons) { btn in
                    Button(btn.label) { sendAction(btn.id) }
                        .buttonStyle(WidgetGlassButtonStyle(accent: btn.prominent ? accent : nil, reduceMotion: reduceMotion))
                }
            }

        case .html(let source, let height):
            SandboxedWidgetWebView(
                html: WidgetHTMLShell.wrap(html: source, title: title, accentHex: accentHex),
                onLoaded: {}
            )
            .frame(height: CGFloat(min(360, max(100, height ?? 180))))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

    private func comparisonRows(_ points: [ChartDatum]) -> some View {
        let peak = max(points.map(\.y).filter(\.isFinite).max() ?? 0, 0.001)
        return VStack(spacing: 11) {
            ForEach(points) { point in
                let rawRatio = point.y / peak
                let ratio = rawRatio.isFinite ? max(0, min(1, rawRatio)) : 0
                VStack(spacing: 5) {
                    HStack {
                        Text(point.label).foregroundStyle(labelMuted)
                        Spacer()
                        Text(point.y.formatted(.number.precision(.fractionLength(0...2))))
                            .fontWeight(.semibold).monospacedDigit()
                    }.font(.system(size: 13))
                    GeometryReader { proxy in
                        Capsule().fill(.primary.opacity(0.07))
                            .overlay(alignment: .leading) {
                                Capsule().fill(accent).frame(width: proxy.size.width * CGFloat(ratio))
                            }
                    }.frame(height: 7)
                }.accessibilityElement(children: .combine)
            }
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
            var localEnv = env
            for i in 0...f.steps {
                let x = f.minX + span * Double(i) / Double(f.steps)
                localEnv["x"] = x
                let formattedX = x.formatted(.number.grouping(.never).precision(.fractionLength(0...2)))
                let xLabel = "\(f.xPrefix ?? "")\(formattedX)\(f.xSuffix ?? "")"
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
        if id.lowercased() == "reset" {
            numbers.removeAll()
            bools.removeAll()
            strings.removeAll()
            checks.removeAll()
            seedInitialState()
        }
        var stateDict: [String: Any] = ["action": id]
        if !numbers.isEmpty { stateDict["numbers"] = numbers }
        if !bools.isEmpty { stateDict["bools"] = bools }
        if !strings.isEmpty { stateDict["strings"] = strings }
        if !checks.isEmpty { stateDict["checks"] = checks }
        if let data = SafeJSON.data(stateDict),
           let json = String(data: data, encoding: .utf8) {
            onMessage(json)
        }
    }
}

// The widget panel never activates the app, and AppKit draws native switches, segmented controls
// and prominent glass buttons grey in an inactive app. These styles draw the same controls so they
// stay in full colour while the user works in another app.

/// A switch in the macOS proportions that keeps its accent colour in a background panel.
private struct LiveSwitchStyle: ToggleStyle {
    let accent: Color
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack {
                configuration.label
                Spacer(minLength: 12)
                Capsule()
                    .fill(configuration.isOn ? AnyShapeStyle(accent) : AnyShapeStyle(Color.primary.opacity(0.14)))
                    .overlay(Capsule().strokeBorder(.black.opacity(configuration.isOn ? 0.06 : 0.08), lineWidth: 0.5))
                    .frame(width: 38, height: 22)
                    .overlay(alignment: configuration.isOn ? .trailing : .leading) {
                        Circle()
                            .fill(.white)
                            .shadow(color: .black.opacity(0.22), radius: 1.5, y: 1)
                            .padding(2)
                    }
                    .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.8), value: configuration.isOn)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityRepresentation { Toggle(isOn: configuration.$isOn) { configuration.label } }
    }
}

/// Segmented choice drawn like the native macOS control: a quiet track and a raised neutral thumb
/// that slides between segments. The accent stays out of it, as it does in AppKit.
private struct GlassSegmentedPicker: View {
    let options: [String]
    @Binding var selection: String
    let reduceMotion: Bool
    @Namespace private var thumb
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(spacing: 0) {
            ForEach(options, id: \.self) { opt in
                let selected = opt == selection
                Button {
                    withAnimation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.82)) { selection = opt }
                } label: {
                    Text(opt)
                        .font(.system(size: 13, weight: selected ? .semibold : .regular))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .background {
                            if selected {
                                Capsule()
                                    .fill(colorScheme == .dark ? Color(white: 0.42) : .white)
                                    .shadow(color: .black.opacity(colorScheme == .dark ? 0.3 : 0.14), radius: 1.5, y: 0.5)
                                    .matchedGeometryEffect(id: "thumb", in: thumb)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Capsule().fill(.primary.opacity(0.07)))
        .overlay(Capsule().strokeBorder(.primary.opacity(0.06), lineWidth: 0.5))
    }
}

/// Capsule glass button; with an accent it is the filled, prominent action.
private struct WidgetGlassButtonStyle: ButtonStyle {
    let accent: Color?
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(accent == nil ? AnyShapeStyle(.primary) : AnyShapeStyle(.white))
            .padding(.horizontal, 16)
            .frame(height: 32)
            // The prominent action is a flat fill of the accent, as on a native default button: no gradient, no glow.
            .background { if let accent { Capsule().fill(accent) } }
            .glassEffect(accent == nil ? .regular.interactive() : .clear.interactive(), in: Capsule())
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.96 : 1)
            .animation(reduceMotion ? nil : LiveVisualTokens.press, value: configuration.isPressed)
    }
}

/// Blocks arrive out of focus and slightly low, then settle sharp: a lens finding focus.
private struct BlockFocus: ViewModifier {
    let amount: Double
    func body(content: Content) -> some View {
        content
            .blur(radius: 2 * amount)
            .opacity(1 - amount)
            .offset(y: 2 * amount)
            .scaleEffect(1 - 0.015 * amount, anchor: .top)
    }
}

private extension AnyTransition {
    static var blockFocus: AnyTransition {
        .modifier(active: BlockFocus(amount: 1), identity: BlockFocus(amount: 0))
    }
}

/// A soft bar where the next block will land while the card is still streaming.
private struct StreamingPlaceholder: View {
    let reduceMotion: Bool
    @State private var lit = false

    var body: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(.primary.opacity(lit ? 0.09 : 0.04))
            .frame(height: 28)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { lit = true }
            }
    }
}

/// Serene shimmering glass placeholder shown while the first block or HTML streams —
/// ensures the user never sees raw JSON or HTML tags being typed.
struct WidgetBuildingSkeleton: View {
    let accent: Color
    let reduceMotion: Bool
    @State private var pulse = false

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            ForEach([0.52, 0.72, 0.38], id: \.self) { portion in
                HStack {
                    Capsule().fill(.primary.opacity(pulse ? 0.12 : 0.07))
                        .frame(maxWidth: 190 * portion)
                    Spacer()
                    Capsule().fill(.primary.opacity(pulse ? 0.10 : 0.06)).frame(width: 38)
                }.frame(height: 10)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 18).padding(.top, 12)
        .accessibilityElement(children: .ignore).accessibilityLabel("Loading content")
        .onAppear {
            guard !reduceMotion else { return }
            withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                pulse = true
            }
        }
    }
}

// MARK: - Sandboxed Transparent WKWebView (for Custom SVG/Canvas Escape Hatch)

/// Display only. Web content is untrusted, so no script bridge is registered: only native
/// widget actions may reach the controller's steering path.
struct SandboxedWidgetWebView: NSViewRepresentable {
    let html: String
    let onLoaded: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onLoaded: onLoaded)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = true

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
        if context.coordinator.lastHTML != html {
            context.coordinator.lastHTML = html
            webView.loadHTMLString(html, baseURL: nil)
        }
    }

    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastHTML: String = ""
        var onLoaded: () -> Void

        init(onLoaded: @escaping () -> Void) {
            self.onLoaded = onLoaded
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
    }
}
