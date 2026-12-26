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

    static func scanAppBundles(in folders: [URL], preferBundleName: Bool = false) -> [(name: String, url: URL)] {
        let fm = FileManager.default
        return folders.flatMap { folder in
            ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "app" }
                .map { url in
                    let info = preferBundleName ? Bundle(url: url)?.infoDictionary : nil
                    let raw = (info?["CFBundleDisplayName"] as? String)
                        ?? (info?["CFBundleName"] as? String)
                        ?? fm.displayName(atPath: url.path)
                    let name = raw.hasSuffix(".app") ? String(raw.dropLast(4)) : raw
                    return (name, url)
                }
        }
    }

    private static let installedCacheLock = NSLock()
    private nonisolated(unsafe) static var cachedInstalled: (at: TimeInterval, apps: [MentionApp])?
    private static let installedCacheTTL: TimeInterval = 30

    private static func cachedInstalledApps() -> [MentionApp] {
        let now = ProcessInfo.processInfo.systemUptime
        if let hit = installedCacheLock.withLock({ cachedInstalled }), now - hit.at < installedCacheTTL {
            return hit.apps
        }
        let scanned = scanAppBundles(in: folders).map { MentionApp(name: $0.name, url: $0.url) }
        installedCacheLock.withLock { cachedInstalled = (now, scanned) }
        return scanned
    }

    /// Running apps first, then everything installed, each alphabetical, one entry per name.
    @MainActor
    public static func load() -> [MentionApp] {
        let running = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0 != .current }
            .compactMap { app in app.localizedName.map { MentionApp(name: $0, url: app.bundleURL, isRunning: true) } }
        return merge(running: running, installed: cachedInstalledApps())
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
        let outLen = (out as NSString).length
        let caret = min(para.location + outLen, max(para.location, NSMaxRange(sel) + outLen - para.length))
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
