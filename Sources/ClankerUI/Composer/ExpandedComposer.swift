import AppKit
import SwiftUI

// MARK: - Model

@MainActor
final class ExpandedComposerModel: ObservableObject {
    enum Format { case heading, bold, italic, code, list, link, mention }

    @Published var apps: [MentionApp] = [] {
        didSet {
            cachedMentionNames = apps.map(\.name)
            cachedAppNames = Set(AppLexicon.shared.names + cachedMentionNames)
            recomputeResults()
        }
    }
    @Published private(set) var mention: MentionQuery? { didSet { recomputeResults() } }
    @Published private(set) var results: [MentionApp] = []
    private(set) var cachedMentionNames: [String] = []
    private(set) var cachedAppNames: Set<String> = Set(AppLexicon.shared.names)
    @Published private(set) var anchor: CGRect = .zero
    @Published var highlighted = 0
    /// The lines part-scrolled past the editor's top and bottom edges: how much of each shows, and what share of it.
    struct Cut: Equatable { var top: CGFloat = 0, topShare: CGFloat = 0, bottom: CGFloat = 0, bottomShare: CGFloat = 0 }
    @Published var cut = Cut()
    weak var textView: ComposerTextView?
    var onSend: () -> Void = {}
    var onCollapse: () -> Void = {}
    /// Where Esc closed the list; it stays closed for that `@` until a new one is typed.
    private var dismissedAt: Int?
    private var icons: [String: NSImage] = [:]

    var isPicking: Bool { mention != nil && !results.isEmpty }

    private func recomputeResults() {
        results = mention.map { MentionCatalog.filter(apps, query: $0.query) } ?? []
    }

    func update(_ query: MentionQuery?, anchor: CGRect) {
        guard let query, query.range.location != dismissedAt else {
            if query == nil { dismissedAt = nil }
            if mention != nil { mention = nil }
            return
        }
        if mention == nil { apps = MentionCatalog.load() }
        if mention?.query != query.query { highlighted = 0 }
        if mention != query { mention = query }
        if self.anchor != anchor { self.anchor = anchor }
    }

    func move(_ delta: Int) {
        let n = results.count
        guard n > 0 else { return }
        highlighted = (highlighted + delta + n) % n
    }

    func dismissMention() {
        dismissedAt = mention?.range.location
        mention = nil
    }

    func pick(_ app: MentionApp? = nil) {
        guard let tv = textView, let mention, let app = app ?? results[safe: highlighted] else { return }
        self.mention = nil
        tv.apply(Mentions.insert(app.name, into: tv.string, replacing: mention.range))
    }

    func send() {
        guard let tv = textView, !tv.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        onSend()
    }

    func format(_ f: Format) {
        guard let tv = textView else { return }
        let s = tv.string, sel = tv.selectedRange()
        tv.window?.makeFirstResponder(tv)
        switch f {
        case .bold: tv.apply(MarkdownEdit.wrap(s, sel, open: "**", close: "**"))
        case .italic: tv.apply(MarkdownEdit.wrap(s, sel, open: "*", close: "*"))
        case .code: tv.apply(MarkdownEdit.wrap(s, sel, open: "`", close: "`"))
        case .heading: tv.apply(MarkdownEdit.toggleLinePrefix(s, sel, "## "))
        case .list: tv.apply(MarkdownEdit.toggleLinePrefix(s, sel, "- "))
        case .link:
            var edit = MarkdownEdit.wrap(s, sel, open: "[", close: "]()")
            // With a label in place, the caret goes straight into the parentheses for the URL.
            if sel.length > 0 { edit.selection = NSRange(location: sel.location + (edit.replacement as NSString).length - 1, length: 0) }
            tv.apply(edit)
        case .mention:
            let ns = s as NSString
            let needsSpace = sel.location > 0 && !Mentions.isBoundary(ns.character(at: sel.location - 1))
            let insert = (needsSpace ? " " : "") + "@"
            tv.apply(TextEdit(range: sel, replacement: insert, selection: NSRange(location: sel.location + (insert as NSString).length, length: 0)))
        }
    }

    func icon(named name: String) -> NSImage {
        apps.first { $0.name.caseInsensitiveCompare(name) == .orderedSame }.map(icon) ?? AppLexicon.shared.icon(name, size: 64)
    }

    func icon(_ app: MentionApp) -> NSImage {
        if let cached = icons[app.name] { return cached }
        let image = app.url.map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSWorkspace.shared.icon(for: .application)
        icons[app.name] = image
        return image
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}

// MARK: - Text view

final class ComposerTextView: NSTextView {
    weak var model: ExpandedComposerModel?

    /// Each named app's icon, in the room kept for it just before its name, centred on the letters.
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let storage = textStorage, let lm = layoutManager, let container = textContainer, let model else { return }
        let origin = textContainerOrigin
        storage.enumerateAttribute(MarkdownTheme.appIcon, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard let name = value as? String, let font = storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont else { return }
            let glyph = lm.glyphIndexForCharacter(at: range.location)
            let line = lm.lineFragmentRect(forGlyphAt: glyph, effectiveRange: nil)
            let at = lm.location(forGlyphAt: glyph)
            let x = line.minX + at.x - MarkdownTheme.iconSlot(font)
            // A name wrapped to the start of a line has no room before it; it reads fine without.
            guard x >= line.minX - 0.5, lm.textContainer(forGlyphAt: glyph, effectiveRange: nil) === container else { return }
            let lift = storage.attribute(.baselineOffset, at: range.location, effectiveRange: nil) as? CGFloat ?? 0
            let baseline = line.minY + at.y - lift
            let side = MarkdownTheme.iconSide(font)
            let rect = CGRect(x: origin.x + x, y: origin.y + baseline - font.capHeight / 2 - side / 2, width: side, height: side)
            guard rect.intersects(dirtyRect) else { return }
            model.icon(named: name).draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true,
                                         hints: [.interpolation: NSImageInterpolation.high])
        }
    }

    func apply(_ edit: TextEdit) {
        guard shouldChangeText(in: edit.range, replacementString: edit.replacement) else { return }
        replaceCharacters(in: edit.range, with: edit.replacement)
        didChangeText()
        setSelectedRange(edit.selection)
        scrollRangeToVisible(edit.selection)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard window?.firstResponder === self,
              event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
              let key = event.charactersIgnoringModifiers?.lowercased()
        else { return super.performKeyEquivalent(with: event) }
        let formats: [String: ExpandedComposerModel.Format] = ["b": .bold, "i": .italic, "e": .code, "k": .link]
        guard let f = formats[key] else { return super.performKeyEquivalent(with: event) }
        model?.format(f)
        return true
    }
}

struct MarkdownEditor: NSViewRepresentable {
    @Binding var text: String
    let model: ExpandedComposerModel
    let mentionNames: [String]
    /// App names that read as apps without an `@`.
    var appNames: Set<String> = []
    /// Room kept free at the top-right of the first line for the collapse button.
    var exclusion: CGSize = .zero
    var onSend: (() -> Void)?
    var onCollapse: (() -> Void)?

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.contentInsets = NSEdgeInsets(top: 0, left: 0, bottom: 8, right: 0)

        let tv = ComposerTextView(frame: CGRect(x: 0, y: 0, width: 560, height: 300))
        tv.model = model
        model.textView = tv
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainerInset = .zero
        tv.drawsBackground = false
        tv.isRichText = false
        tv.importsGraphics = false
        tv.allowsUndo = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.insertionPointColor = MarkdownTheme.accent
        tv.typingAttributes = MarkdownTheme.baseAttributes
        tv.string = text
        tv.delegate = context.coordinator
        scroll.documentView = tv
        // The app list follows the `@` as the editor lays out, resizes and scrolls.
        scroll.contentView.postsBoundsChangedNotifications = true
        for (name, object) in [(NSView.frameDidChangeNotification, tv as NSView), (NSView.boundsDidChangeNotification, scroll.contentView)] {
            NotificationCenter.default.addObserver(context.coordinator, selector: #selector(Coordinator.layoutChanged), name: name, object: object)
        }
        context.coordinator.restyle()
        DispatchQueue.main.async {
            if tv.window != nil, tv.superview != nil, tv.window?.firstResponder == nil {
                tv.window?.makeFirstResponder(tv)
                tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
                tv.scrollToEndOfDocument(nil)
            }
            context.coordinator.refreshMention()
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        if let onSend { model.onSend = onSend }
        if let onCollapse { model.onCollapse = onCollapse }
        guard let tv = c.textView else { return }
        // NSTextView takes its colours from its own appearance, not from SwiftUI's colour scheme.
        let targetAppearance: NSAppearance.Name = context.environment.colorScheme == .dark ? .darkAqua : .aqua
        if tv.appearance?.name != targetAppearance {
            tv.appearance = NSAppearance(named: targetAppearance)
        }
        c.updateExclusion()
        if tv.string != text, !tv.hasMarkedText() {
            tv.string = text
            c.restyle()
        } else if c.styledNames != mentionNames || c.styledApps != appNames {
            c.restyle()
        }
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        NotificationCenter.default.removeObserver(coordinator)
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownEditor
        var styledNames: [String] = []
        var styledApps: Set<String> = []
        var styledQuery: NSRange?

        init(_ parent: MarkdownEditor) { self.parent = parent }

        deinit { NotificationCenter.default.removeObserver(self) }

        var textView: ComposerTextView? { parent.model.textView }

        func restyle() {
            guard let tv = textView, let storage = tv.textStorage else { return }
            styledNames = parent.mentionNames
            styledApps = parent.appNames
            styledQuery = parent.model.mention?.range
            var spans = MarkdownStyler.spans(in: tv.string, mentions: styledNames, apps: Array(styledApps))
            // The `@query` being typed is picked out in the accent until it names an app.
            if let r = styledQuery {
                spans.removeAll { span in
                    guard NSIntersectionRange(span.range, r).length > 0 else { return false }
                    switch span.kind { case .mention, .app: return true; default: return false }
                }
                spans.append(.init(.query, r))
            }
            MarkdownTheme.apply(spans, to: storage)
            tv.typingAttributes = MarkdownTheme.baseAttributes
            tv.needsDisplay = true
        }

        @objc func layoutChanged() {
            updateExclusion()
            refreshMention()
            updateCutLines()
        }

        /// Only a line part-scrolled past an edge fades, the more the less of it shows; whole lines, and so the caret's, stay clear.
        func updateCutLines() {
            guard let tv = textView, let lm = tv.layoutManager, let container = tv.textContainer,
                  let visible = tv.enclosingScrollView?.contentView.bounds else { return }
            func line(at y: CGFloat) -> CGRect? {
                let point = CGPoint(x: 0, y: y - tv.textContainerOrigin.y)
                guard lm.numberOfGlyphs > 0, point.y >= 0, point.y < lm.usedRect(for: container).maxY else { return nil }
                return lm.lineFragmentRect(forGlyphAt: lm.glyphIndex(for: point, in: container), effectiveRange: nil)
                    .offsetBy(dx: 0, dy: tv.textContainerOrigin.y)
            }
            var cut = ExpandedComposerModel.Cut()
            if let l = line(at: visible.minY + 0.5), l.minY < visible.minY - 0.5 {
                cut.top = l.maxY - visible.minY
                cut.topShare = cut.top / l.height
            }
            if let l = line(at: visible.maxY - 0.5), l.maxY > visible.maxY + 0.5 {
                cut.bottom = visible.maxY - l.minY
                cut.bottomShare = cut.bottom / l.height
            }
            if parent.model.cut != cut { parent.model.cut = cut }
        }

        func updateExclusion() {
            let size = parent.exclusion
            guard let container = textView?.textContainer, size != .zero, container.size.width > size.width else { return }
            let rect = CGRect(x: container.size.width - size.width, y: 0, width: size.width, height: size.height)
            if container.exclusionPaths.first?.bounds != rect { container.exclusionPaths = [NSBezierPath(rect: rect)] }
        }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            parent.text = tv.string
            refreshMention(restyling: true)
        }

        func textViewDidChangeSelection(_ notification: Notification) { refreshMention() }

        func refreshMention(restyling: Bool = false) {
            guard let tv = textView else { return }
            let sel = tv.selectedRange()
            let query = sel.length == 0 ? Mentions.active(in: tv.string, caret: sel.location) : nil
            parent.model.update(query, anchor: query.flatMap { anchorRect(at: $0.range.location) } ?? .zero)
            if restyling || parent.model.mention?.range != styledQuery, !tv.hasMarkedText() { restyle() }
        }

        /// The `@` glyph's rect in the editor's own top-left coordinates, for placing the app list.
        private func anchorRect(at location: Int) -> CGRect? {
            guard let tv = textView, let scroll = tv.enclosingScrollView, let window = tv.window else { return nil }
            let screen = tv.firstRect(forCharacterRange: NSRange(location: location, length: 1), actualRange: nil)
            guard screen != .zero else { return nil }
            let local = scroll.convert(window.convertFromScreen(screen), from: nil)
            let y = scroll.isFlipped ? local.minY : scroll.bounds.height - local.maxY
            return CGRect(x: local.minX, y: y, width: local.width, height: local.height)
        }

        func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard let tv = self.textView else { return false }
            let model = parent.model
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                if model.isPicking { model.pick(); return true }
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { newline(tv); return true }
                model.send()
                return true
            case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), #selector(NSResponder.insertLineBreak(_:)):
                newline(tv)
                return true
            case #selector(NSResponder.insertTab(_:)):
                guard model.isPicking else { return false }
                model.pick()
                return true
            case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.moveDown(_:)):
                guard model.isPicking else { return false }
                model.move(selector == #selector(NSResponder.moveUp(_:)) ? -1 : 1)
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                if model.mention != nil { model.dismissMention() } else { model.onCollapse() }
                return true
            default:
                return false
            }
        }

        private func newline(_ tv: ComposerTextView) {
            let sel = tv.selectedRange()
            if sel.length > 0 {
                tv.apply(TextEdit(range: sel, replacement: "\n", selection: NSRange(location: sel.location + 1, length: 0)))
            } else {
                tv.apply(MarkdownEdit.newline(in: tv.string, at: sel.location))
            }
        }
    }
}

// MARK: - Mention list

struct MentionPopover: View {
    @ObservedObject var model: ExpandedComposerModel
    /// The room it has; the list gives way, the footer never does.
    var maxHeight: CGFloat = .infinity
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    static let width: CGFloat = 280
    static let rowHeight: CGFloat = 30
    static let headerHeight: CGFloat = 26
    static let footerHeight: CGFloat = 31
    static let maxListHeight: CGFloat = 7.5 * rowHeight
    /// The highlight nests in the list: list radius = row radius + padding.
    static let padding: CGFloat = 6
    static let rowRadius: CGFloat = 10
    /// Headers, icons and key caps all start on this one edge inside the padding.
    static let lead: CGFloat = 10
    static let iconSide: CGFloat = 20

    private var query: String { model.mention?.query ?? "" }
    private var grouped: Bool { query.isEmpty }
    private var results: [MentionApp] { model.results }

    static func height(results: [MentionApp], grouped: Bool, maxHeight: CGFloat = .infinity) -> CGFloat {
        guard !results.isEmpty else { return min(maxHeight, 44 + 2 * padding) }
        return listHeight(results: results, grouped: grouped, room: maxHeight - footerHeight - 2 * padding) + footerHeight + 2 * padding
    }

    /// The list's height in `room`: all of it if it fits, else cut through the middle of a row, never through a heading.
    static func listHeight(results: [MentionApp], grouped: Bool, room: CGFloat) -> CGFloat {
        let headers = grouped ? CGFloat(Set(results.map(\.isRunning)).count) * headerHeight : 0
        let full = CGFloat(results.count) * rowHeight + headers, cap = min(maxListHeight, room)
        guard full > cap else { return full }
        let cuts = results.indices.map { rowTop($0, in: results, grouped: grouped) + rowHeight / 2 }
        return cuts.last { $0 <= cap } ?? max(rowHeight, cap)
    }

    /// Row `i`'s top within the list: rows above it plus the group headings up to it.
    static func rowTop(_ i: Int, in results: [MentionApp], grouped: Bool) -> CGFloat {
        let headings = grouped ? (0...i).filter { $0 == 0 || results[$0 - 1].isRunning != results[$0].isRunning }.count : 0
        return CGFloat(i) * rowHeight + CGFloat(headings) * headerHeight
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if results.isEmpty {
                Text("No apps match “\(query)”")
                    .font(.system(size: 13))
                    .foregroundStyle(.quiet)
                    .frame(maxWidth: .infinity, minHeight: 44)
            } else {
                list
                footer
            }
        }
        .padding(Self.padding)
        .frame(width: Self.width, height: Self.height(results: results, grouped: grouped, maxHeight: maxHeight), alignment: .top)
        .liveGlass(RoundedRectangle(cornerRadius: Self.rowRadius + Self.padding, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Apps")
    }

    /// Where the list's scroll stands: what it shows and how much more there is.
    private struct Scroll: Equatable {
        var offset: CGFloat = 0
        var visible: CGFloat = 0
        var content: CGFloat = 0
    }
    @State private var scroll = Scroll()
    @State private var position = ScrollPosition(edge: .top)
    /// Rows run out under a soft edge wherever the list continues; the highlighted row is kept clear of it.
    private static let fade: CGFloat = 14

    /// Scrolls just enough to show row `i` whole, clear of the faded edges (its heading too, at the top).
    private func reveal(_ i: Int, animated: Bool) {
        guard results.indices.contains(i), scroll.visible > 0 else { return }
        let top = Self.rowTop(i, in: results, grouped: grouped), bottom = top + Self.rowHeight
        let firstOfGroup = grouped && (i == 0 || results[i - 1].isRunning != results[i].isRunning)
        let wantTop = (firstOfGroup ? top - Self.headerHeight : top) - (i == 0 ? 0 : Self.fade)
        let wantBottom = bottom + (i == results.count - 1 ? 0 : Self.fade)
        var y = scroll.offset
        if wantTop < y { y = wantTop } else if wantBottom > y + scroll.visible { y = wantBottom - scroll.visible }
        y = min(max(0, y), max(0, scroll.content - scroll.visible))
        guard abs(y - scroll.offset) > 0.5 else { return }
        if animated { withAnimation(.snappy(duration: 0.18)) { position.scrollTo(y: y) } } else { position.scrollTo(y: y) }
    }

    private var list: some View {
        Group {
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { i, app in
                        if grouped, i == 0 || results[i - 1].isRunning != app.isRunning {
                            Text(app.isRunning ? "Running" : "Applications")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.quiet)
                                .padding(.leading, Self.lead)
                                .padding(.bottom, 5)
                                .frame(height: Self.headerHeight, alignment: .bottomLeading)
                        }
                        row(app, index: i).id(app.id)
                    }
                }
            }
            .scrollIndicators(.never)
            .scrollPosition($position)
            .onScrollGeometryChange(for: Scroll.self, of: {
                Scroll(offset: $0.contentOffset.y, visible: $0.containerSize.height, content: $0.contentSize.height)
            }) { old, new in
                scroll = new
                if old.visible == 0 { reveal(model.highlighted, animated: false) }
            }
            .mask {
                HostWindow.OverflowMask(overflow: .init(above: scroll.offset > 0.5,
                                                        below: scroll.offset + scroll.visible < scroll.content - 0.5),
                                        height: Self.fade)
            }
            .frame(height: Self.listHeight(results: results, grouped: grouped, room: maxHeight - Self.footerHeight - 2 * Self.padding))
            .onChange(of: model.highlighted) { _, i in reveal(i, animated: !reduceMotion) }
        }
    }

    private func row(_ app: MentionApp, index: Int) -> some View {
        let selected = index == model.highlighted
        return Button { model.pick(app) } label: {
            HStack(spacing: 8) {
                Image(nsImage: model.icon(app))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: Self.iconSide, height: Self.iconSide)
                Text(app.name)
                    .font(.system(size: 13))
                    .lineLimit(1)
                Spacer(minLength: 6)
                if app.isRunning && !grouped {
                    Circle().fill(.tertiary).frame(width: 5, height: 5)
                        .accessibilityLabel("Running")
                }
            }
            .padding(.horizontal, Self.lead)
            .frame(height: Self.rowHeight)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: Self.rowRadius, style: .continuous).fill(Color.primary.opacity(0.09))
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { if $0 { model.highlighted = index } }
        .accessibilityLabel(app.name)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var footer: some View {
        HStack(spacing: 12) {
            KeyHint("↑", "↓", action: "choose")
            KeyHint("return", action: "insert")
            KeyHint("esc", action: "close")
        }
        .padding(.leading, Self.lead)
        .padding(.top, 1)
        .frame(maxWidth: .infinity, minHeight: Self.footerHeight, alignment: .leading)
        .overlay(alignment: .top) {
            Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1).padding(.horizontal, Self.lead)
        }
    }
}

// MARK: - Expanded composer

/// The big glass editor: Markdown styled as you type over a plain String, `@` to mention an app.
/// Return sends, Shift-Return starts a new line, Esc closes the app list or collapses.
public struct ExpandedComposerView: View {
    public nonisolated static let size = CGSize(width: 640, height: 420)

    @Binding var text: String
    let onSend: () -> Void
    let onCollapse: () -> Void
    /// Off when a presenter supplies the glass (the bar's glass grows into this card), so there is only ever one.
    var chrome = true
    @StateObject private var model = ExpandedComposerModel()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    public init(text: Binding<String>, onSend: @escaping () -> Void, onCollapse: @escaping () -> Void, chrome: Bool = true) {
        self._text = text
        self.onSend = onSend
        self.onCollapse = onCollapse
        self.chrome = chrome
    }

    /// The card's corner: inset plus half a control, so the corner controls nest.
    static let cornerRadius = inset + control / 2

    /// One inset for all four sides, and one control size, so the corners nest: radius = inset + control / 2.
    static let inset: CGFloat = 20
    static let control: CGFloat = 32
    private static let shape = RoundedRectangle(cornerRadius: inset + control / 2, style: .continuous)
    /// Where the first line sits so it centres on the collapse button.
    static let textTop = inset + (control - MarkdownTheme.lineHeight) / 2
    private var isEmpty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    public var body: some View {
        VStack(spacing: 0) {
            MarkdownEditor(text: $text, model: model, mentionNames: model.cachedMentionNames,
                           appNames: model.cachedAppNames,
                           exclusion: CGSize(width: Self.control + 12, height: MarkdownTheme.lineHeight),
                           onSend: onSend, onCollapse: onCollapse)
                .background(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("Ask Clanker. Type @ to mention an app.")
                            .font(.system(size: MarkdownTheme.bodySize))
                            .foregroundStyle(.quiet)
                            .frame(height: MarkdownTheme.lineHeight)
                            .allowsHitTesting(false)
                    }
                }
                // Text scrolled up under the collapse button fades out instead of showing through it.
                .mask {
                    VStack(spacing: 0) {
                        LinearGradient(colors: [.clear, .black.opacity(model.cut.topShare)], startPoint: .top, endPoint: .bottom)
                            .frame(height: model.cut.top)
                        Color.black
                        LinearGradient(colors: [.black.opacity(model.cut.bottomShare), .clear], startPoint: .top, endPoint: .bottom)
                            .frame(height: model.cut.bottom)
                    }
                    .overlay(alignment: .topTrailing) {
                        Circle().frame(width: Self.control + 8, height: Self.control + 8).blur(radius: 4)
                            .offset(x: 4, y: Self.inset - Self.textTop - 4)
                            .blendMode(.destinationOut)
                    }
                    .compositingGroup()
                }
                .overlay(alignment: .topLeading) { mentionLayer }
                .padding(.top, Self.textTop)
                .padding(.horizontal, Self.inset)
                .accessibilityLabel("Message")
            toolbar
        }
        .overlay(alignment: .topTrailing) {
            CircleIconButton(symbol: "arrow.down.right.and.arrow.up.left", help: "Collapse", filled: true, action: onCollapse)
                .padding(Self.inset)
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .modifier(CardGlass(on: chrome, shape: Self.shape))
        .onAppear {
            model.onSend = onSend
            model.onCollapse = onCollapse
            if model.apps.isEmpty { model.apps = MentionCatalog.load() }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.26, dampingFraction: 0.86), value: model.mention != nil)
    }

    @ViewBuilder
    private var mentionLayer: some View {
        GeometryReader { geo in
            if let mention = model.mention {
                let grouped = mention.query.isEmpty
                let h = MentionPopover.height(results: model.results, grouped: grouped)
                let a = model.anchor
                // Next to the caret, on whichever side has more room inside the card: from one inset under its
                // top edge down to the toolbar, never over either. Short of room, the list scrolls while the
                // highlighted app and the key hints stay in view.
                let top = Self.inset - Self.textTop
                let roomBelow = geo.size.height - (a.maxY + 6)
                let roomAbove = a.minY - 6 - top
                let below = roomBelow >= h || roomBelow >= roomAbove
                let fit = MentionPopover.height(results: model.results, grouped: grouped, maxHeight: max(0, below ? roomBelow : roomAbove))
                let y = below ? a.maxY + 6 : a.minY - 6 - fit
                // Clear of the collapse control in the top-right corner.
                let right = geo.size.width - MentionPopover.width - (y < Self.control + top ? Self.control + 12 : 0)
                MentionPopover(model: model, maxHeight: fit)
                    .offset(x: min(max(a.minX - 16, 0), right), y: y)
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.96, anchor: below ? .topLeading : .bottomLeading)))
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 0) {
            formatButton("textformat.size", "Heading", .heading)
            formatButton("bold", "Bold  ⌘B", .bold)
            formatButton("italic", "Italic  ⌘I", .italic)
            formatButton("chevron.left.forwardslash.chevron.right", "Code  ⌘E", .code)
            formatButton("list.bullet", "List", .list)
            formatButton("link", "Link  ⌘K", .link)
            formatButton("at", "Mention an app", .mention)
            Spacer(minLength: 12)
            HStack(spacing: 14) {
                KeyHint("⇧", "return", action: "new line")
                KeyHint("return", action: "send")
            }
            .padding(.trailing, 12)
            sendButton
        }
        .frame(height: Self.control)
        // Every control sits one inset from the card's edges, so the corners nest: card radius = control radius + inset.
        // The first glyph's ink, not its hover disc, lines up with the text above.
        .padding(.leading, Self.toolbarLead)
        .padding([.trailing, .bottom], Self.inset)
        .padding(.top, 8)
    }

    private static let toolbarLead = inset - glyphMargin("textformat.size")

    /// The room between a toolbar button's edge and its glyph's first inked column, read off the glyph itself.
    static func glyphMargin(_ symbol: String) -> CGFloat {
        let config = NSImage.SymbolConfiguration(pointSize: CircleIconButton.glyphSize, weight: .medium)
        guard let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return 0 }
        let scale = 4, w = Int(image.size.width) * scale, h = Int(image.size.height) * scale
        var alpha = [UInt8](repeating: 0, count: w * h)
        alpha.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(data: buf.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                      space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.alphaOnly.rawValue) else { return }
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            image.draw(in: CGRect(x: 0, y: 0, width: w, height: h))
            NSGraphicsContext.restoreGraphicsState()
        }
        let inset: CGFloat = (control - image.size.width) / 2
        for x in 0..<w {
            for y in 0..<h where alpha[y * w + x] > 64 {
                return inset + CGFloat(x) / CGFloat(scale)
            }
        }
        return inset
    }

    private func formatButton(_ symbol: String, _ help: String, _ format: ExpandedComposerModel.Format) -> some View {
        CircleIconButton(symbol: symbol, help: help) { model.format(format) }
    }

    private var sendButton: some View {
        Button { model.send() } label: {
            Image(systemName: "arrow.up")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(isEmpty ? AnyShapeStyle(.tertiary) : AnyShapeStyle(Color.white))
                .frame(width: Self.control, height: Self.control)
                // Ready to send, a flat fill of the accent like a native default button; empty, a quiet disc.
                .background(Circle().fill(isEmpty ? Color.primary.opacity(0.08) : LiveVisualTokens.Marble.deep))
                .contentShape(Circle())
        }
        .buttonStyle(.glyph)
        .disabled(isEmpty)
        .help("Send  ⏎")
        .accessibilityLabel("Send")
    }
}

/// A quiet round icon button that lights up softly under the pointer; `filled` keeps a resting disc.
private struct CircleIconButton: View {
    static let glyphSize: CGFloat = 13.5
    let symbol: String
    let help: String
    var filled = false
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: Self.glyphSize, weight: .medium))
                .foregroundStyle(hovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.quiet))
                .frame(width: ExpandedComposerView.control, height: ExpandedComposerView.control)
                .background(Circle().fill(Color.primary.opacity((filled ? 0.08 : 0) + (hovering ? 0.08 : 0))))
                .contentShape(Circle())
        }
        .buttonStyle(.glyph)
        .onHover { hovering = $0 }
        .help(help)
        .accessibilityLabel(help.components(separatedBy: "  ").first ?? help)
    }
}

private struct CardGlass: ViewModifier {
    let on: Bool
    let shape: RoundedRectangle

    func body(content: Content) -> some View {
        if on { content.liveGlass(shape) } else { content }
    }
}
