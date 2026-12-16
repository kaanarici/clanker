import AppKit
import SwiftUI

/// An app named in what someone said or typed: which words, and which app.
struct AppMatch: Equatable {
    let words: Range<Int>
    let name: String
}

/// Finds app names in a run of words. A name that is also an ordinary word (Notes, Mail, Safari) only
/// counts when it's capitalised and isn't just starting a sentence; made-up names (Figma, Xcode) match in
/// any case. Generic utilities (Screenshot, Console) never count. The longest name wins, so "Google
/// Chrome" beats "Chrome".
enum AppNames {
    static func matches(in words: [String], names: [String], isWord: (String) -> Bool = AppNames.isDictionaryWord) -> [AppMatch] {
        let byLength = names
            .map { ($0, $0.split(separator: " ").map { $0.lowercased() }) }
            .filter { !$0.1.isEmpty && !never.contains($0.1.joined(separator: " ")) }
            .sorted { $0.1.count > $1.1.count }
        let bare = words.map(strip)
        var found: [AppMatch] = []
        var i = 0
        while i < words.count {
            let hit = byLength.first { name, parts in
                i + parts.count <= words.count
                    && zip(parts, bare[i..<(i + parts.count)]).allSatisfy { $0 == $1.lowercased() }
                    && (distinctive(parts, isWord) || (i > 0 && bare[i].first?.isUppercase == true))
            }
            if let (name, parts) = hit {
                found.append(AppMatch(words: i..<(i + parts.count), name: name))
                i += parts.count
            } else {
                i += 1
            }
        }
        return found
    }

    /// The names people actually say: "Chrome" for Google Chrome, "Excel" for Microsoft Excel.
    static func spoken(_ name: String) -> [String] {
        let aliases = ["Google ", "Microsoft "].compactMap { name.hasPrefix($0) ? String(name.dropFirst($0.count)) : nil }
        return [name] + aliases
    }

    private static func strip(_ w: String) -> String {
        w.trimmingCharacters(in: .punctuationCharacters.union(.symbols))
    }

    private static func distinctive(_ parts: [String], _ isWord: (String) -> Bool) -> Bool {
        parts.count > 1 || !(everyday.contains(parts[0]) || isWord(parts[0]))
    }

    /// Whether the system dictionary knows the word, so it's likely meant as a word, not an app.
    static func isDictionaryWord(_ w: String) -> Bool {
        NSSpellChecker.shared.checkSpelling(of: w, startingAt: 0).location == NSNotFound
    }

    /// Apps whose names are what people say about the screen, not the app.
    private static let never: Set<String> = [
        "screenshot", "console", "utilities", "developer", "apps", "games", "grapher", "migration assistant",
        "system information", "image capture", "font book", "activity monitor", "disk utility",
    ]

    private static let everyday: Set<String> = [
        "notes", "mail", "music", "photos", "messages", "maps", "books", "news", "stocks", "weather", "clock",
        "calendar", "preview", "contacts", "reminders", "home", "shortcuts", "podcasts", "tips", "passwords",
        "phone", "games", "journal", "dictionary", "chess", "calculator", "apps", "word", "linear", "notion",
        "arc", "things", "bear", "craft", "mercury", "slack", "teams", "zoom", "pages", "numbers", "keynote",
        "terminal", "finder", "tv", "freeform", "stickies", "utilities", "developer", "muse", "snip",
    ]
}

/// The apps on this Mac, with their icons.
@MainActor
final class AppLexicon {
    static let shared = AppLexicon()

    private(set) var names: [String] = []
    private var urls: [String: URL] = [:]
    private var icons: [String: NSImage] = [:]

    private init() { reload() }

    func reload() {
        var found: [String: URL] = [:]
        let folders = ["/Applications", "/System/Applications", "/System/Applications/Utilities", NSHomeDirectory() + "/Applications"]
        for folder in folders {
            let items = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
            for item in items where item.hasSuffix(".app") {
                let url = URL(fileURLWithPath: folder).appendingPathComponent(item)
                let info = Bundle(url: url)?.infoDictionary
                let name = (info?["CFBundleDisplayName"] as? String) ?? (info?["CFBundleName"] as? String)
                    ?? FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
                for spoken in AppNames.spoken(name) where found[spoken] == nil { found[spoken] = url }
            }
        }
        for app in NSWorkspace.shared.runningApplications where app.activationPolicy == .regular {
            if let name = app.localizedName, let url = app.bundleURL, found[name] == nil { found[name] = url }
        }
        urls = found
        names = Array(found.keys)
    }

    func matches(in words: [String]) -> [AppMatch] { AppNames.matches(in: words, names: names) }

    func icon(_ name: String, size: CGFloat) -> NSImage {
        let key = "\(name)@\(size)"
        if let cached = icons[key] { return cached }
        let source = urls[name].map { NSWorkspace.shared.icon(forFile: $0.path) } ?? NSWorkspace.shared.icon(for: .application)
        let image = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
            source.draw(in: rect)
            return true
        }
        icons[key] = image
        return image
    }
}
