import AppKit
import Foundation

/// How a finished task was done: which app, which controls and shortcuts, never the text that was typed.
public struct LearnedRoute: Codable, Equatable, Identifiable, Sendable {
    public var id = UUID()
    public var app: String
    /// The request it answered, with typed text, quotes and long numbers blanked out.
    public var request: String
    public var steps: [String]
    /// Model replies it took. A shorter way of doing the same thing replaces a longer one.
    public var replies: Int
    /// Times in a row a task given this route was stopped, corrected or went worse.
    public var misses = 0
    public var lastUsed = Date()

    public init(app: String, request: String, steps: [String], replies: Int) {
        self.app = app; self.request = request; self.steps = steps; self.replies = replies
    }
}

/// Routes that worked, kept in one private file on this Mac. A similar request gets the matching ones as a hint.
/// The screen, the user's words and approvals always win over a hint.
public enum TaskMemory {
    public static let maxRoutes = 80
    static let maxSteps = 14
    static let maxMisses = 2

    public static var fileURL: URL { UserFiles.folder.appendingPathComponent("task-memory.json") }

    public static func load(from url: URL = fileURL) -> [LearnedRoute] {
        guard let data = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([LearnedRoute].self, from: data)) ?? []
    }

    static func save(_ routes: [LearnedRoute], to url: URL) {
        let fm = FileManager.default
        guard !routes.isEmpty else { try? fm.removeItem(at: url); return }
        guard let data = try? JSONEncoder().encode(routes) else { return }
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700])
        // Private from the first byte, then swapped in whole.
        let part = url.appendingPathExtension("part")
        guard fm.createFile(atPath: part.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return }
        if rename(part.path, url.path) != 0 { try? fm.removeItem(at: part) }
    }

    // MARK: - Matching

    private static let skipped: Set<String> = [
        "the", "a", "an", "to", "in", "on", "at", "of", "and", "then", "it", "its", "that", "this", "my", "me", "for", "with", "please",
        "can", "could", "would", "you", "hey", "ok", "okay", "um", "uh", "so", "just", "now", "is", "are", "be", "from", "into", "i", "want", "app",
    ]

    static func words(_ text: String) -> Set<String> {
        var found: Set<String> = []
        for part in text.lowercased().split(whereSeparator: { !$0.isLetter }) {
            let plural = part.count > 3 && part.hasSuffix("s") && !part.hasSuffix("ss")
            let word = String(plural ? part.dropLast() : part)
            if word.count > 1, !skipped.contains(word) { found.insert(word) }
        }
        return found
    }

    /// The best routes for `request`, at most two. A route counts only if nearly all of its own words were said,
    /// and its app is named, in front, or opened by its first step.
    static func recall(_ request: String, frontApps: Set<String>, in routes: [LearnedRoute]) -> [LearnedRoute] {
        let said = words(request)
        let front = Set(frontApps.map { $0.lowercased() })
        let scored = routes.compactMap { route -> (route: LearnedRoute, score: Double)? in
            let app = words(route.app), own = words(route.request).subtracting(app)
            guard !own.isEmpty else { return nil }
            let shared = own.intersection(said).count
            guard Double(shared) / Double(own.count) >= 0.7 else { return nil }
            let named = !app.isEmpty && app.isSubset(of: said)
            guard named || front.contains(route.app.lowercased()) || route.steps.first?.hasPrefix("open ") == true else { return nil }
            return (route, Double(shared) / Double(own.union(said.subtracting(app)).count))
        }
        return scored.sorted { ($0.score, $0.route.lastUsed) > ($1.score, $1.route.lastUsed) }.prefix(2).map(\.route)
    }

    public static func hint(_ routes: [LearnedRoute]) -> String? {
        guard !routes.isEmpty else { return nil }
        var lines = ["(What worked before on this Mac for a similar request. Use it only where it fits what you see: the screenshot and the words above win, "
            + "and approvals still apply. Send every step you can already aim or type in one reply.)"]
        for route in routes { lines.append("- \(route.app), “\(route.request)”: \(route.steps.joined(separator: " → "))") }
        return lines.joined(separator: "\n")
    }

    // MARK: - Learning

    static func adding(_ route: LearnedRoute, to routes: [LearnedRoute]) -> [LearnedRoute] {
        var out = routes
        let new = words(route.request)
        // The same words, or nearly the same words done the same way ("add eggs…", "add milk…"), are one lesson.
        let same = { (r: LearnedRoute) in
            guard r.app.caseInsensitiveCompare(route.app) == .orderedSame else { return false }
            let old = words(r.request)
            return old == new || r.steps == route.steps && Double(old.intersection(new).count) / Double(old.union(new).count) >= 0.6
        }
        if let i = out.firstIndex(where: same) {
            if route.replies <= out[i].replies {
                var better = route
                better.id = out[i].id
                if words(out[i].request).count < new.count { better.request = out[i].request }
                out[i] = better
            } else { out[i].lastUsed = route.lastUsed }
        } else { out.append(route) }
        if out.count > maxRoutes { out = Array(out.sorted { $0.lastUsed > $1.lastUsed }.prefix(maxRoutes)) }
        return out
    }

    /// The request without anything private in it: what was typed, anything quoted, and long numbers.
    static func redact(_ request: String, typed: [String]) -> String {
        var text = request.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        for secret in typed.flatMap({ $0.split(whereSeparator: \.isNewline) }) {
            let bare = secret.trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
            guard bare.count > 1 else { continue }
            text = text.replacingOccurrences(of: bare, with: "…", options: [.caseInsensitive, .diacriticInsensitive])
        }
        for pattern in [#"[“"][^”"]*[”"]"#, #"(?<!\w)'[^']+'(?!\w)"#, #"\S+@\S+"#, #"\d[\d ().-]{3,}\d"#] {
            text = text.replacingOccurrences(of: pattern, with: "…", options: .regularExpression)
        }
        return text.count > 140 ? String(text.prefix(139)) + "…" : text
    }

    private static let controls: Set<String> = ["button", "checkbox", "radiobutton", "popupbutton", "menubutton", "menuitem", "menubaritem",
                                                "tab", "disclosuretriangle", "slider", "switch"]
    private static let fields: Set<String> = ["textfield", "textarea", "searchfield", "combobox"]

    /// One step in the model's own words. Names only real controls: a row, link or message under the pointer
    /// could hold anything. Nil for a step that says nothing worth keeping.
    static func describe(_ kind: CommandKind, payload: CommandPayload, control: ComputahElementSummary?) -> String? {
        switch kind {
        case .openApp:
            return payload.text.map { "open \(label($0))" }
        case .text:
            return "type …" + (payload.submitAfterTyping ? " with submit" : "")
        case .hotkey:
            guard let chord = payload.hotkeyChord?.lowercased().replacingOccurrences(of: " ", with: ""), !chord.isEmpty else { return nil }
            // Bare characters are typing by another name.
            let keys = chord.split(separator: ",")
            return keys.contains { $0.count == 1 } ? "key …" : "key \(keys.prefix(8).joined(separator: ","))"
        case .click, .doubleClick, .rightClick:
            let verb = kind == .doubleClick ? "double-click" : kind == .rightClick ? "right-click" : "click"
            guard let control, !control.secure, !control.sensitive else { return verb }
            let role = control.role.lowercased().replacingOccurrences(of: "ax", with: "", options: .anchored)
            if fields.contains(role) { return "\(verb) the text field" }
            let name = label(control.label)
            return controls.contains(role) && !name.isEmpty ? "\(verb) “\(name)”" : verb
        case .scroll:
            return "scroll \(payload.scrollDirection ?? "down")"
        case .drag:
            return "drag"
        default:
            return nil
        }
    }

    private static func label(_ raw: String) -> String {
        let kept = raw.map { $0.isLetter || $0.isNumber || "&+-./'".contains($0) ? $0 : " " }
        return String(String(kept).split(separator: " ").joined(separator: " ").prefix(32))
    }
}

/// The steps of the task under way, until it ends.
struct TaskTrail {
    let request: String
    var hinted: [LearnedRoute] = []
    var app: String?
    var steps: [(text: String, count: Int)] = []
    var typed: [String] = []
    var replies = 0
    var lastStepWorked = false
    /// Steered, reviewed, resumed halfway or answered in words: not a clean example of the request.
    var unusable = false

    mutating func add(_ step: String, app name: String) {
        if app == nil || steps.allSatisfy({ $0.text.hasPrefix("open ") }) { app = name }
        if steps.last?.text == step { steps[steps.count - 1].count += 1 } else { steps.append((step, 1)) }
    }

    /// Worth keeping only when the model needed more than one look to get there.
    var route: LearnedRoute? {
        guard !unusable, lastStepWorked, replies > 1, let app, (1...TaskMemory.maxSteps).contains(steps.count) else { return nil }
        let request = TaskMemory.redact(request, typed: typed)
        guard !TaskMemory.words(request).subtracting(TaskMemory.words(app)).isEmpty else { return nil }
        return LearnedRoute(app: app, request: request, steps: steps.map { $0.count > 1 ? "\($0.text) ×\($0.count)" : $0.text }, replies: replies)
    }
}

/// Learning from tasks as they finish, and handing the route back when a similar one starts.
extension LiveCompanionController {
    static let regretWindowNS: UInt64 = 90_000_000_000

    /// The routes offered for the task under way.
    public var recalledRoutes: [LearnedRoute] { trail?.hinted ?? [] }

    private var remembers: Bool {
        preferences.learnsFromTasks && isLive && !preferences.guideOnly && !capturePipeline.restricted
    }

    /// A fresh request: returns it with any matching route attached.
    func beginTrail(_ request: String) -> String {
        if let learned = lastLearned, SpokenCue.read(request) == .correct,
           LiveClock.monotonicNanoseconds() - learned.atNS < Self.regretWindowNS {
            // "No, that's wrong": what it just learned was not the way to do it.
            learnedRoutes.removeAll { $0.id == learned.id }
        }
        lastLearned = nil
        let resumed = trail.map { request.hasPrefix($0.request) } ?? false
        trail = nil
        guard remembers else { return request }
        var next = TaskTrail(request: request)
        next.unusable = resumed
        let front = [frontAppPID(), systemFocusedPID?(), keyboardTarget?.pid].compactMap { $0 }.compactMap(memoryAppName)
        next.hinted = TaskMemory.recall(request, frontApps: Set(front), in: learnedRoutes)
        trail = next
        guard let hint = TaskMemory.hint(next.hinted) else { return request }
        Self.log("memory: recalled \(next.hinted.count)")
        return "\(request)\n\n\(hint)"
    }

    func noteStep(_ proposal: ValidatedActionProposal, ok: Bool, pid: UInt32?, control: ComputahElementSummary? = nil) {
        guard trail != nil else { return }
        trail?.lastStepWorked = ok
        if proposal.approvedByReview != nil { trail?.unusable = true }
        if proposal.kind == .text, let text = proposal.payload.text { trail?.typed.append(text) }
        guard ok, let app = pid.flatMap(memoryAppName),
              let step = TaskMemory.describe(proposal.kind, payload: proposal.payload, control: control) else { return }
        trail?.add(step, app: app)
    }

    /// The model says the task is done.
    func endTrail() {
        guard let done = trail else { return }
        trail = nil
        guard remembers else { return }
        let route = done.route
        for hinted in done.hinted {
            guard let i = learnedRoutes.firstIndex(where: { $0.id == hinted.id }) else { continue }
            learnedRoutes[i].lastUsed = Date()
            if route != nil || done.replies <= hinted.replies, done.lastStepWorked, done.replies <= hinted.replies + 2 {
                learnedRoutes[i].misses = 0
            } else if !done.unusable { missed(hinted) }
        }
        guard let route else { return }
        let before = learnedRoutes
        learnedRoutes = TaskMemory.adding(route, to: before)
        if let kept = learnedRoutes.first(where: { !before.contains($0) }) { lastLearned = (kept.id, LiveClock.monotonicNanoseconds()) }
        Self.log("memory: learned \(route.steps.count) steps, \(route.replies) replies")
    }

    /// Stopped by hand: whatever was suggested gets part of the blame, and nothing is learned.
    func abandonTrail(byUser: Bool) {
        guard trail != nil else { return }
        if byUser, trail?.unusable == false { trail?.hinted.forEach(missed) }
        trail?.unusable = true
    }

    private func missed(_ route: LearnedRoute) {
        guard let i = learnedRoutes.firstIndex(where: { $0.id == route.id }) else { return }
        learnedRoutes[i].misses += 1
        if learnedRoutes[i].misses >= TaskMemory.maxMisses { learnedRoutes.remove(at: i) }
    }

    private func memoryAppName(_ pid: UInt32) -> String? {
        guard pid != UInt32(ProcessInfo.processInfo.processIdentifier) else { return nil }
        return cachedApps.first { $0.pid == pid }?.name ?? NSRunningApplication(processIdentifier: pid_t(pid))?.localizedName
    }
}
