import AppKit
import SwiftUI

// MARK: - Markdown spans (pure)

/// A styled stretch of the plain Markdown string, in UTF-16 offsets so it maps straight onto `NSTextStorage`.
public struct MarkdownSpan: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case heading(Int), quote, codeBlock, code, bold, italic, link, listMarker, marker, blankLine
        /// `@Name` for a known app; the range covers the `@` and the name.
        case mention(String)
        /// An app named without `@`; the range covers just the name.
        case app(String)
        /// The `@query` being typed, before it names an app.
        case query
    }

    public var kind: Kind
    public var range: NSRange

    public init(_ kind: Kind, _ range: NSRange) {
        self.kind = kind
        self.range = range
    }
}

public enum MarkdownStyler {
    private static func re(_ pattern: String) -> NSRegularExpression {
        // Patterns are literals below; a bad one is a programming error.
        try! NSRegularExpression(pattern: pattern, options: [.anchorsMatchLines])
    }

    private static let heading = re(#"^(#{1,6})[ \t]+"#)
    private static let quote = re(#"^>[ \t]?"#)
    private static let list = re(#"^[ \t]*([-*+]|\d{1,3}[.)])[ \t]+"#)
    private static let inlineCode = re(#"`[^`\n]+`"#)
    private static let bold = re(#"(\*\*|__)(?=\S)[^\n]+?(?<=\S)\1"#)
    private static let italic = re(#"(?<![*\w])([*_])(?=[^\s*_])[^\n*_]+?(?<=\S)\1(?![*\w])"#)
    private static let link = re(#"\[([^\]\n]+)\]\(([^)\s]+)\)"#)

    /// Styled spans for `text`. `mentions` are the app names that `@Name` may refer to; `apps` are the names
    /// recognised without an `@`, by `AppNames`' rules.
    public static func spans(in text: String, mentions: [String] = [], apps: [String] = []) -> [MarkdownSpan] {
        let ns = text as NSString
        var out: [MarkdownSpan] = []
        var code: [NSRange] = []
        var inFence = false

        ns.enumerateSubstrings(in: NSRange(location: 0, length: ns.length), options: [.byLines, .substringNotRequired]) { _, line, enclosing, _ in
            let s = ns.substring(with: line)
            if !inFence, s.trimmingCharacters(in: .whitespaces).isEmpty {
                out.append(.init(.blankLine, enclosing))
                return
            }
            if s.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                inFence.toggle()
                out.append(.init(.marker, line))
                code.append(line)
                return
            }
            if inFence {
                out.append(.init(.codeBlock, line))
                code.append(line)
                return
            }
            let whole = NSRange(location: 0, length: (s as NSString).length)
            func shifted(_ r: NSRange) -> NSRange { NSRange(location: r.location + line.location, length: r.length) }
            if let m = heading.firstMatch(in: s, range: whole) {
                out.append(.init(.heading(m.range(at: 1).length), line))
                out.append(.init(.marker, shifted(m.range)))
            } else if let m = quote.firstMatch(in: s, range: whole) {
                out.append(.init(.quote, line))
                out.append(.init(.marker, shifted(m.range)))
            } else if let m = list.firstMatch(in: s, range: whole) {
                out.append(.init(.listMarker, shifted(m.range(at: 1))))
            }
        }

        let all = NSRange(location: 0, length: ns.length)
        for m in inlineCode.matches(in: text, range: all) where !code.contains(where: { NSIntersectionRange($0, m.range).length > 0 }) {
            out.append(.init(.code, m.range))
            out.append(.init(.marker, NSRange(location: m.range.location, length: 1)))
            out.append(.init(.marker, NSRange(location: NSMaxRange(m.range) - 1, length: 1)))
            code.append(m.range)
        }
        func outsideCode(_ r: NSRange) -> Bool { !code.contains { NSIntersectionRange($0, r).length > 0 } }

        for (regex, kind) in [(bold, MarkdownSpan.Kind.bold), (italic, .italic)] {
            for m in regex.matches(in: text, range: all) where outsideCode(m.range) {
                let d = m.range(at: 1).length
                out.append(.init(kind, m.range))
                out.append(.init(.marker, NSRange(location: m.range.location, length: d)))
                out.append(.init(.marker, NSRange(location: NSMaxRange(m.range) - d, length: d)))
            }
        }
        for m in link.matches(in: text, range: all) where outsideCode(m.range) {
            let label = m.range(at: 1)
            out.append(.init(.link, label))
            out.append(.init(.marker, NSRange(location: m.range.location, length: 1)))
            out.append(.init(.marker, NSRange(location: NSMaxRange(label), length: NSMaxRange(m.range) - NSMaxRange(label))))
        }
        var taken: [NSRange] = []
        for (r, name) in mentionRanges(in: ns, names: mentions) where outsideCode(r) {
            out.append(.init(.mention(name), r))
            taken.append(r)
        }
        for (r, name) in appRanges(in: ns, names: apps) where outsideCode(r) && !taken.contains(where: { NSIntersectionRange($0, r).length > 0 }) {
            out.append(.init(.app(name), r))
        }
        return out
    }

    private static let word = re(#"\S+"#)

    /// App names said plainly ("open Safari"), as `AppNames` finds them, trimmed of the punctuation around them.
    static func appRanges(in ns: NSString, names: [String]) -> [(NSRange, String)] {
        guard !names.isEmpty else { return [] }
        let words = word.matches(in: ns as String, range: NSRange(location: 0, length: ns.length)).map(\.range)
        let trim = CharacterSet.punctuationCharacters.union(.symbols)
        func trimmed(_ i: Int) -> Bool { Unicode.Scalar(ns.character(at: i)).map(trim.contains) ?? false }
        return AppNames.matches(in: words.map(ns.substring(with:)), names: names).compactMap { m in
            var start = words[m.words.lowerBound].location, end = NSMaxRange(words[m.words.upperBound - 1])
            while start < end, trimmed(start) { start += 1 }
            while end > start, trimmed(end - 1) { end -= 1 }
            return end > start ? (NSRange(location: start, length: end - start), m.name) : nil
        }
    }

    /// `@Name` for any known name (longest first), standing alone rather than inside an email or word.
    static func mentionRanges(in ns: NSString, names: [String]) -> [(NSRange, String)] {
        guard !names.isEmpty else { return [] }
        let sorted = names.sorted { $0.utf16.count > $1.utf16.count }
        var out: [(NSRange, String)] = []
        var search = NSRange(location: 0, length: ns.length)
        while true {
            let at = ns.range(of: "@", range: search)
            guard at.location != NSNotFound else { break }
            defer { search = NSRange(location: NSMaxRange(at), length: ns.length - NSMaxRange(at)) }
            if at.location > 0, !Mentions.isBoundary(ns.character(at: at.location - 1)) { continue }
            for name in sorted {
                let len = name.utf16.count
                let end = NSMaxRange(at) + len
                guard end <= ns.length,
                      ns.substring(with: NSRange(location: NSMaxRange(at), length: len)).caseInsensitiveCompare(name) == .orderedSame,
                      end == ns.length || !Mentions.isWordCharacter(ns.character(at: end))
                else { continue }
                out.append((NSRange(location: at.location, length: len + 1), name))
                break
            }
        }
        return out
    }
}

// MARK: - Mentions (pure)

/// The `@query` being typed at the caret.
public struct MentionQuery: Equatable, Sendable {
    /// The `@` plus the query, in UTF-16 offsets.
    public var range: NSRange
    public var query: String
}

/// One edit to the plain string, and where the selection lands after it.
public struct TextEdit: Equatable, Sendable {
    public var range: NSRange
    public var replacement: String
    public var selection: NSRange

    public func applied(to text: String) -> String {
        (text as NSString).replacingCharacters(in: range, with: replacement)
    }
}

public enum Mentions {
    static func isBoundary(_ c: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(c) else { return false }
        return CharacterSet.whitespacesAndNewlines.contains(scalar) || "([{\"'".unicodeScalars.contains(scalar)
    }

    static func isWordCharacter(_ c: unichar) -> Bool {
        guard let scalar = Unicode.Scalar(c) else { return false }
        return CharacterSet.alphanumerics.contains(scalar)
    }

    /// The mention being typed just before `caret`, if any: an `@` at the start or after a space,
    /// followed by up to 40 characters with no whitespace.
    public static func active(in text: String, caret: Int) -> MentionQuery? {
        let ns = text as NSString
        guard caret <= ns.length else { return nil }
        var i = caret
        while i > 0, caret - i <= 40 {
            let c = ns.character(at: i - 1)
            if c == 0x40 { // "@"
                guard i == 1 || isBoundary(ns.character(at: i - 2)) else { return nil }
                let range = NSRange(location: i - 1, length: caret - i + 1)
                return MentionQuery(range: range, query: ns.substring(with: NSRange(location: i, length: caret - i)))
            }
            if let s = Unicode.Scalar(c), CharacterSet.whitespacesAndNewlines.contains(s) { return nil }
            i -= 1
        }
        return nil
    }

    /// Replaces the typed `@query` with `@Name` and one space, reusing a space that is already there.
    public static func insert(_ name: String, into text: String, replacing range: NSRange) -> TextEdit {
        let ns = text as NSString
        let end = NSMaxRange(range)
        let spaceFollows = end < ns.length && isBoundary(ns.character(at: end))
        let replacement = "@" + name + (spaceFollows ? "" : " ")
        let caret = range.location + (replacement as NSString).length + (spaceFollows ? 1 : 0)
        return TextEdit(range: range, replacement: replacement, selection: NSRange(location: caret, length: 0))
    }
}

/// Matches that start at a word ("fcp" for Final Cut Pro) or run unbroken ("note" in Keynote),
/// favouring prefixes, word starts and runs. Scattered letters ("ke" in Stickies) do not match.
public enum FuzzyMatch {
    public static func match(_ query: String, in candidate: String) -> (score: Int, positions: [Int])? {
        let q = Array(query.lowercased().filter { !$0.isWhitespace })
        guard !q.isEmpty else { return (0, []) }
        let c = Array(candidate)
        let lower = c.map { String($0).lowercased() }
        func wordStart(_ i: Int) -> Bool {
            i == 0 || !(c[i - 1].isLetter || c[i - 1].isNumber) || (c[i].isUppercase && c[i - 1].isLowercase)
        }
        func scored(_ positions: [Int]) -> Int {
            var score = 0
            for (k, i) in positions.enumerated() {
                score += 1 + (wordStart(i) ? 8 : 0) + (k > 0 && positions[k - 1] == i - 1 ? 5 : 0)
            }
            if positions.first == 0, positions.last == q.count - 1 { score += 30 }
            return score - (positions.last! - positions.first!) + (q.count - 1)
        }
        var best: (score: Int, positions: [Int])?
        func consider(_ positions: [Int]) {
            let s = scored(positions)
            if s > best?.score ?? .min { best = (s, positions) }
        }
        for start in c.indices where lower[start] == String(q[0]) {
            if wordStart(start) {
                var positions = [start]
                for i in (start + 1)..<c.count where positions.count < q.count && lower[i] == String(q[positions.count]) {
                    positions.append(i)
                }
                if positions.count == q.count { consider(positions) }
            }
            if start + q.count <= c.count, (0..<q.count).allSatisfy({ lower[start + $0] == String(q[$0]) }) {
                consider(Array(start..<(start + q.count)))
            }
        }
        return best
    }
}

public struct MentionApp: Identifiable, Hashable, Sendable {
    public var name: String
    public var url: URL?
    public var isRunning: Bool
    public var id: String { name }

    public init(name: String, url: URL? = nil, isRunning: Bool = false) {
        self.name = name
        self.url = url
        self.isRunning = isRunning
    }
}

public enum MentionCatalog {
    public static let folders = [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/System/Applications")]

    /// Running apps first, then everything installed, each alphabetical, one entry per name.
    @MainActor
    public static func load() -> [MentionApp] {
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0 != .current }
            .compactMap { app in app.localizedName.map { MentionApp(name: $0, url: app.bundleURL, isRunning: true) } }
        let fm = FileManager.default
        let installed = folders.flatMap { folder in
            ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "app" }
                .map { url in
                    let name = fm.displayName(atPath: url.path)
                    return MentionApp(name: name.hasSuffix(".app") ? String(name.dropLast(4)) : name, url: url)
                }
        }
        return merge(running: running, installed: installed)
    }

    public static func merge(running: [MentionApp], installed: [MentionApp]) -> [MentionApp] {
        var seen = Set<String>()
        func unique(_ apps: [MentionApp]) -> [MentionApp] {
            apps.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                .filter { seen.insert($0.name.lowercased()).inserted }
        }
        return unique(running) + unique(installed)
    }

    /// Empty query keeps catalog order; otherwise best match first, running apps winning ties.
    public static func filter(_ apps: [MentionApp], query: String) -> [MentionApp] {
        guard !query.trimmingCharacters(in: .whitespaces).isEmpty else { return apps }
        return apps
            .compactMap { app in FuzzyMatch.match(query, in: app.name).map { (app, $0.score) } }
            .sorted { a, b in
                if a.1 != b.1 { return a.1 > b.1 }
                if a.0.isRunning != b.0.isRunning { return a.0.isRunning }
                return a.0.name.count < b.0.name.count
            }
            .map(\.0)
    }
}

// MARK: - Markdown edits (pure)

public enum MarkdownEdit {
    private static let listItem = try! NSRegularExpression(pattern: #"^([ \t]*)(?:([-*+])|(\d{1,3})([.)]))[ \t]+"#)

    /// A new line that carries a list on (`- ` stays `- `, `3.` becomes `4.`); on an empty item it ends the list.
    public static func newline(in text: String, at caret: Int) -> TextEdit {
        let ns = text as NSString
        let line = ns.lineRange(for: NSRange(location: caret, length: 0))
        var contentEnd = NSMaxRange(line)
        while contentEnd > line.location, [0x0A, 0x0D].contains(ns.character(at: contentEnd - 1)) { contentEnd -= 1 }
        let before = ns.substring(with: NSRange(location: line.location, length: caret - line.location))
        let plain = TextEdit(range: NSRange(location: caret, length: 0), replacement: "\n", selection: NSRange(location: caret + 1, length: 0))
        guard let m = listItem.firstMatch(in: before, range: NSRange(location: 0, length: (before as NSString).length)) else { return plain }
        let b = before as NSString
        if line.location + m.range.length == contentEnd {
            let marker = NSRange(location: line.location, length: m.range.length)
            return TextEdit(range: marker, replacement: "", selection: NSRange(location: line.location, length: 0))
        }
        let indent = b.substring(with: m.range(at: 1))
        let next: String
        if m.range(at: 2).location != NSNotFound {
            next = b.substring(with: m.range(at: 2))
        } else {
            next = String((Int(b.substring(with: m.range(at: 3))) ?? 0) + 1) + b.substring(with: m.range(at: 4))
        }
        let insert = "\n" + indent + next + " "
        return TextEdit(range: NSRange(location: caret, length: 0), replacement: insert,
                        selection: NSRange(location: caret + (insert as NSString).length, length: 0))
    }

    /// Wraps the selection in `open`/`close` (or unwraps it if it already is), keeping the inner text selected.
    public static func wrap(_ text: String, _ sel: NSRange, open: String, close: String) -> TextEdit {
        let ns = text as NSString
        let o = (open as NSString).length, c = (close as NSString).length
        if sel.location >= o, NSMaxRange(sel) + c <= ns.length,
           ns.substring(with: NSRange(location: sel.location - o, length: o)) == open,
           ns.substring(with: NSRange(location: NSMaxRange(sel), length: c)) == close {
            return TextEdit(range: NSRange(location: sel.location - o, length: sel.length + o + c),
                            replacement: ns.substring(with: sel),
                            selection: NSRange(location: sel.location - o, length: sel.length))
        }
        return TextEdit(range: sel, replacement: open + ns.substring(with: sel) + close,
                        selection: NSRange(location: sel.location + o, length: sel.length))
    }

    /// Adds `prefix` to every line the selection touches, or removes it when all of them already have it.
    public static func toggleLinePrefix(_ text: String, _ sel: NSRange, _ prefix: String) -> TextEdit {
        let ns = text as NSString
        let para = ns.paragraphRange(for: sel)
        let lines = ns.substring(with: para).components(separatedBy: "\n")
        let body = lines.last == "" ? Array(lines.dropLast()) : lines
        let allHave = body.allSatisfy { $0.hasPrefix(prefix) }
        var changed = body.map { allHave ? String($0.dropFirst(prefix.count)) : prefix + $0 }
        if lines.last == "" { changed.append("") }
        let out = changed.joined(separator: "\n")
        let delta = (allHave ? -1 : 1) * (prefix as NSString).length
        let caret = max(para.location, NSMaxRange(sel) + delta)
        return TextEdit(range: para, replacement: out, selection: NSRange(location: caret, length: 0))
    }
}

// MARK: - Live styling

@MainActor
enum MarkdownTheme {
    static let bodySize: CGFloat = 16
    static var body: NSFont { .systemFont(ofSize: bodySize) }
    static var mono: NSFont { .monospacedSystemFont(ofSize: 14.5, weight: .regular) }
    static var accent: NSColor { NSColor(LiveVisualTokens.accent) }

    /// Every line sits on a fixed height, so nothing grows a band of its own.
    nonisolated static let lineHeight: CGFloat = 22
    /// A blank line between paragraphs is a short breath, not a whole empty line.
    static let blankLineHeight: CGFloat = 8

    static func paragraph(lineHeight: CGFloat = lineHeight, indent: CGFloat = 0, spacingBefore: CGFloat = 0) -> NSParagraphStyle {
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = lineHeight
        p.maximumLineHeight = lineHeight
        p.paragraphSpacingBefore = spacingBefore
        p.headIndent = indent
        return p
    }

    /// Lifts glyphs so they sit centred on a fixed line rather than at its foot.
    static func baselineOffset(_ font: NSFont, in lineHeight: CGFloat) -> CGFloat {
        (lineHeight - (font.ascender - font.descender)) / 2
    }

    static var baseAttributes: [NSAttributedString.Key: Any] {
        [.font: body, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph(), .baselineOffset: baselineOffset(body, in: lineHeight)]
    }

    /// Marks the first letter of an app's name with the app, so the editor can draw its icon just before it.
    static let appIcon = NSAttributedString.Key("ComputahAppIcon")
    /// The icon's side for a font, and the room it takes with the gap after it.
    static func iconSide(_ font: NSFont) -> CGFloat { (font.pointSize * 1.125).rounded() }
    static func iconSlot(_ font: NSFont) -> CGFloat { iconSide(font) + (font.pointSize * 0.25).rounded() }

    static func apply(_ spans: [MarkdownSpan], to storage: NSTextStorage) {
        let full = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        defer { storage.endEditing() }
        storage.setAttributes(baseAttributes, range: full)
        func order(_ k: MarkdownSpan.Kind) -> Int {
            switch k {
            case .heading, .quote, .codeBlock, .listMarker, .blankLine: 0
            case .code: 1
            case .bold, .italic: 2
            case .link, .mention, .app, .query: 3
            case .marker: 4
            }
        }
        for span in spans.sorted(by: { order($0.kind) < order($1.kind) }) where NSMaxRange(span.range) <= storage.length {
            let r = span.range
            switch span.kind {
            case .heading(let level):
                let (size, height): (CGFloat, CGFloat) = [(22, 30), (19, 26), (17, 24)][min(level, 3) - 1]
                let font = NSFont.systemFont(ofSize: size, weight: level == 1 ? .bold : .semibold)
                storage.addAttributes([
                    .font: font,
                    .baselineOffset: baselineOffset(font, in: height),
                    .paragraphStyle: paragraph(lineHeight: height, spacingBefore: r.location == 0 ? 0 : 4)
                ], range: r)
            case .blankLine:
                storage.addAttributes([
                    .font: NSFont.systemFont(ofSize: blankLineHeight * 0.8),
                    .baselineOffset: 0,
                    .paragraphStyle: paragraph(lineHeight: blankLineHeight)
                ], range: r)
            case .quote:
                storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: r)
            case .codeBlock:
                storage.addAttributes([.font: mono, .baselineOffset: baselineOffset(mono, in: lineHeight)], range: r)
                storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: r)
            case .listMarker:
                storage.addAttribute(.foregroundColor, value: NSColor.secondaryLabelColor, range: r)
                // A hanging indent, so a wrapped item lines up under its text rather than its bullet.
                let para = storage.mutableString.paragraphRange(for: r)
                let lead = storage.attributedSubstring(from: NSRange(location: para.location, length: NSMaxRange(r) - para.location + 1))
                storage.addAttribute(.paragraphStyle, value: paragraph(indent: ceil(lead.size().width)), range: para)
            case .code:
                storage.addAttributes([.font: mono, .baselineOffset: baselineOffset(mono, in: lineHeight)], range: r)
                storage.addAttribute(.backgroundColor, value: NSColor.labelColor.withAlphaComponent(0.08), range: r)
            case .bold:
                convertFonts(in: storage, r) { add(.bold, to: $0) }
            case .italic:
                convertFonts(in: storage, r) { add(.italic, to: $0) }
            case .link:
                storage.addAttributes([
                    .foregroundColor: accent,
                    .underlineStyle: NSUnderlineStyle.single.rawValue,
                    .underlineColor: accent.withAlphaComponent(0.4)
                ], range: r)
            case .query:
                storage.addAttribute(.foregroundColor, value: accent, range: r)
            case .mention(let name):
                // The `@` stays in the text but gives its place to the icon: unseen, and widened to the icon's slot.
                let at = NSRange(location: r.location, length: 1)
                let font = storage.attribute(.font, at: r.location, effectiveRange: nil) as? NSFont ?? body
                let width = ("@" as NSString).size(withAttributes: [.font: font]).width
                storage.addAttributes([.foregroundColor: NSColor.clear, .kern: iconSlot(font) - width], range: at)
                storage.addAttribute(appIcon, value: name, range: NSRange(location: r.location + 1, length: 1))
            case .app(let name):
                // Room for the icon goes after the character before the name, or before the line when it starts one.
                let font = storage.attribute(.font, at: r.location, effectiveRange: nil) as? NSFont ?? body
                let ns = storage.string as NSString
                if r.location > 0, ![0x0A, 0x0D].contains(ns.character(at: r.location - 1)) {
                    let before = NSRange(location: r.location - 1, length: 1)
                    let kern = storage.attribute(.kern, at: before.location, effectiveRange: nil) as? CGFloat ?? 0
                    storage.addAttribute(.kern, value: kern + iconSlot(font), range: before)
                } else {
                    let para = ns.paragraphRange(for: r)
                    let style = (storage.attribute(.paragraphStyle, at: r.location, effectiveRange: nil) as? NSParagraphStyle ?? paragraph())
                        .mutableCopy() as! NSMutableParagraphStyle
                    style.firstLineHeadIndent += iconSlot(font)
                    storage.addAttribute(.paragraphStyle, value: style, range: para)
                }
                storage.addAttribute(appIcon, value: name, range: NSRange(location: r.location, length: 1))
            case .marker:
                storage.addAttribute(.foregroundColor, value: NSColor.tertiaryLabelColor, range: r)
            }
        }
    }

    private static func convertFonts(in storage: NSTextStorage, _ range: NSRange, _ change: (NSFont) -> NSFont) {
        storage.enumerateAttribute(.font, in: range) { value, sub, _ in
            if let font = value as? NSFont { storage.addAttribute(.font, value: change(font), range: sub) }
        }
    }

    private static func add(_ trait: NSFontDescriptor.SymbolicTraits, to font: NSFont) -> NSFont {
        let d = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(trait))
        return NSFont(descriptor: d, size: font.pointSize) ?? font
    }
}

// MARK: - Model

@MainActor
final class ExpandedComposerModel: ObservableObject {
    enum Format { case heading, bold, italic, code, list, link, mention }

    @Published var apps: [MentionApp] = []
    @Published private(set) var mention: MentionQuery?
    @Published private(set) var anchor: CGRect = .zero
    @Published var highlighted = 0
    weak var textView: ComposerTextView?
    var onSend: () -> Void = {}
    var onCollapse: () -> Void = {}
    /// Where Esc closed the list; it stays closed for that `@` until a new one is typed.
    private var dismissedAt: Int?
    private var icons: [String: NSImage] = [:]

    var results: [MentionApp] { mention.map { MentionCatalog.filter(apps, query: $0.query) } ?? [] }
    var isPicking: Bool { mention != nil && !results.isEmpty }

    func update(_ query: MentionQuery?, anchor: CGRect) {
        guard let query, query.range.location != dismissedAt else {
            if query == nil { dismissedAt = nil }
            if mention != nil { mention = nil }
            return
        }
        if mention == nil { apps = MentionCatalog.load() }
        if mention?.query != query.query { highlighted = 0 }
        mention = query
        self.anchor = anchor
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
            tv.window?.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
            tv.scrollToEndOfDocument(nil)
            context.coordinator.refreshMention()
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        guard let tv = c.textView else { return }
        // NSTextView takes its colours from its own appearance, not from SwiftUI's colour scheme.
        tv.appearance = NSAppearance(named: context.environment.colorScheme == .dark ? .darkAqua : .aqua)
        c.updateExclusion()
        if tv.string != text, !tv.hasMarkedText() {
            tv.string = text
            c.restyle()
        } else if c.styledNames != mentionNames || c.styledApps != appNames {
            c.restyle()
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: MarkdownEditor
        var styledNames: [String] = []
        var styledApps: Set<String> = []
        var styledQuery: NSRange?

        init(_ parent: MarkdownEditor) { self.parent = parent }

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

    static func height(results: [MentionApp], grouped: Bool) -> CGFloat {
        guard !results.isEmpty else { return 44 + 2 * padding }
        let headers = grouped ? CGFloat(Set(results.map(\.isRunning)).count) * headerHeight : 0
        return min(maxListHeight, CGFloat(results.count) * rowHeight + headers) + footerHeight + 2 * padding
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if results.isEmpty {
                Text("No apps match “\(query)”")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 44)
            } else {
                list
                footer
            }
        }
        .padding(Self.padding)
        .frame(width: Self.width, height: Self.height(results: results, grouped: grouped), alignment: .top)
        .liveGlass(RoundedRectangle(cornerRadius: Self.rowRadius + Self.padding, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Apps")
    }

    private var list: some View {
        ScrollViewReader { proxy in
            ScrollView(.vertical) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(results.enumerated()), id: \.element.id) { i, app in
                        if grouped, i == 0 || results[i - 1].isRunning != app.isRunning {
                            Text(app.isRunning ? "Running" : "Applications")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(.tertiary)
                                .padding(.leading, Self.lead)
                                .padding(.bottom, 5)
                                .frame(height: Self.headerHeight, alignment: .bottomLeading)
                        }
                        row(app, index: i).id(app.id)
                    }
                }
            }
            .scrollIndicators(.never)
            .frame(maxHeight: Self.maxListHeight)
            .onChange(of: model.highlighted) { _, i in
                guard let id = results[safe: i]?.id else { return }
                if reduceMotion { proxy.scrollTo(id) } else { withAnimation(.snappy(duration: 0.18)) { proxy.scrollTo(id) } }
            }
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
    public static let size = CGSize(width: 640, height: 420)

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
            MarkdownEditor(text: $text, model: model, mentionNames: model.apps.map(\.name),
                           appNames: Set(AppLexicon.shared.names + model.apps.map(\.name)),
                           exclusion: CGSize(width: Self.control + 12, height: MarkdownTheme.lineHeight))
                .background(alignment: .topLeading) {
                    if text.isEmpty {
                        Text("Ask Computah anything. Use @ to bring in an app.")
                            .font(.system(size: MarkdownTheme.bodySize))
                            .foregroundStyle(.tertiary)
                            .frame(height: MarkdownTheme.lineHeight)
                            .allowsHitTesting(false)
                    }
                }
                // Text scrolled up under the collapse button fades out instead of showing through it.
                .mask {
                    Rectangle().overlay(alignment: .topTrailing) {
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
                // The list may spill over the toolbar but stays inside the card's inset, like every other control.
                let below = a.maxY + 6 + h <= geo.size.height + Self.control
                let x = min(max(a.minX - 16, 0), geo.size.width - MentionPopover.width)
                MentionPopover(model: model)
                    .offset(x: x, y: below ? a.maxY + 6 : a.minY - 6 - h)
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
            NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)
            image.draw(in: CGRect(x: 0, y: 0, width: w, height: h))
            NSGraphicsContext.current = nil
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
                .shadow(color: isEmpty ? .clear : LiveVisualTokens.Marble.deep.opacity(0.5), radius: 1, y: 0.5)
                .frame(width: Self.control, height: Self.control)
                .background {
                    // Ready to send, it takes the cursor's marble; empty, it stays a quiet disc in the glass.
                    if isEmpty {
                        Circle().fill(Color.primary.opacity(0.08))
                    } else {
                        MarbleFill(Circle())
                            .overlay(Circle().strokeBorder(LinearGradient(colors: [.white.opacity(0.45), .white.opacity(0)],
                                                                          startPoint: .top, endPoint: .center), lineWidth: 0.75))
                            .shadow(color: LiveVisualTokens.Marble.deep.opacity(0.35), radius: 3, y: 1.5)
                    }
                }
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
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
                .foregroundStyle(hovering ? AnyShapeStyle(.primary) : AnyShapeStyle(.secondary))
                .frame(width: ExpandedComposerView.control, height: ExpandedComposerView.control)
                .background(Circle().fill(Color.primary.opacity((filled ? 0.08 : 0) + (hovering ? 0.08 : 0))))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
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
