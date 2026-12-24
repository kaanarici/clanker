import AppKit
import ApplicationServices
import Foundation

/// Opening apps by the names people use. Beside it: which app a name means (`+Naming`), bringing its window into view
/// (`+Surfacing`), and what the app and the developer probes share at launch (`+Setup`).
public enum AppLaunch {
    enum AppResolution: Equatable, Sendable {
        case running(AppCandidate)
        case installed(AppCandidate)
        case ambiguous([String])
        case notFound
    }

    enum LaunchFailure: Equatable, Sendable {
        case notFound
        case ambiguous([String])
        case launchFailed(String)
    }

    @MainActor private static var recentLaunchFailure: (query: String, failure: LaunchFailure, atNS: UInt64)?

    @MainActor static func consumeRecentLaunchFailure(for rawQuery: String) -> LaunchFailure? {
        let key = normalizeAppQuery(rawQuery)
        defer { recentLaunchFailure = nil }
        guard let recent = recentLaunchFailure,
              recent.query == key,
              LiveClock.elapsedMilliseconds(since: recent.atNS) < 5_000 else {
            return nil
        }
        return recent.failure
    }

    static func normalizeAppQuery(_ raw: String) -> String {
        var s = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = s.last, ".!?".contains(last) { s.removeLast() }
        if s.hasSuffix(".app") { s.removeLast(4) }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Resolves a user/model app query across localized names, bundle display/short names, filenames,
    /// bundle IDs, generic roles, prefixes, and unique word tokens.
    static func resolveApp(
        query raw: String,
        running: [AppCandidate],
        installed: [AppCandidate]
    ) -> AppResolution {
        let query = normalizeAppQuery(raw)
        guard !query.isEmpty else { return .notFound }

        func uniqueOrAmbiguous(_ list: [AppCandidate], isRunning: Bool) -> AppResolution? {
            guard !list.isEmpty else { return nil }
            var dedup: [AppCandidate] = []
            var seenKeys = Set<String>()
            for c in list {
                let key = (c.bundleIdentifier?.lowercased() ?? c.displayLabel.lowercased())
                if seenKeys.insert(key).inserted { dedup.append(c) }
            }
            if dedup.count == 1 {
                return isRunning ? .running(dedup[0]) : .installed(dedup[0])
            }
            return .ambiguous(dedup.map(\.displayLabel).sorted())
        }

        func exactMatches(in pool: [AppCandidate]) -> [AppCandidate] {
            pool.filter { c in
                c.searchableNames.contains(query) || c.bundleIdentifier?.lowercased() == query
            }
        }

        func prefixMatches(in pool: [AppCandidate]) -> [AppCandidate] {
            pool.filter { c in c.searchableNames.contains { $0.hasPrefix(query) } }
        }

        func wordMatches(in pool: [AppCandidate]) -> [AppCandidate] {
            guard query.count >= 3 else { return [] }
            let queryTokens = query.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
            guard !queryTokens.isEmpty else { return [] }
            return pool.filter { c in
                c.searchableNames.contains { candidateName in
                    let tokens = candidateName.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
                    guard tokens.count >= queryTokens.count else { return false }
                    if queryTokens.count == 1 {
                        return tokens.contains(queryTokens[0])
                    }
                    for start in 0...(tokens.count - queryTokens.count) {
                        if Array(tokens[start..<(start + queryTokens.count)]) == queryTokens {
                            return true
                        }
                    }
                    return false
                }
            }
        }

        func pickRole(_ role: AppRole, in pool: [AppCandidate]) -> AppCandidate? {
            let matching = pool.filter { $0.role == role }
            guard !matching.isEmpty else { return nil }
            if role == .browser {
                if let def = matching.first(where: \.isDefaultBrowser) { return def }
                if let nonSafari = matching.first(where: { $0.bundleIdentifier?.lowercased() != "com.apple.safari" }) {
                    return nonSafari
                }
            }
            return matching.first
        }

        // 1. Exact match on running apps.
        if let res = uniqueOrAmbiguous(exactMatches(in: running), isRunning: true) { return res }
        // 2. Exact match on installed apps (beats fuzzy prefix matches on unrelated running apps).
        if let res = uniqueOrAmbiguous(exactMatches(in: installed), isRunning: false) { return res }
        // 3. Generic role query ("my browser", "terminal", etc.) — running first, then installed.
        if let role = roleQuery(from: query) {
            if let hit = pickRole(role, in: running) { return .running(hit) }
            if let hit = pickRole(role, in: installed) { return .installed(hit) }
        }
        // 4. Prefix then word-token match on running apps.
        if let res = uniqueOrAmbiguous(prefixMatches(in: running), isRunning: true) { return res }
        if let res = uniqueOrAmbiguous(wordMatches(in: running), isRunning: true) { return res }
        // 5. Prefix then word-token match on installed apps.
        if let res = uniqueOrAmbiguous(prefixMatches(in: installed), isRunning: false) { return res }
        if let res = uniqueOrAmbiguous(wordMatches(in: installed), isRunning: false) { return res }
        return .notFound
    }

    /// Standard visible window predicate: excludes off-Space/minimized/hidden AppKit backing windows
    /// (e.g. 500×500 `onScreen == false`), transparent strips, and <=90 pt full-screen toolbars.
    static func isStandardOnScreenWindow(
        layer: Int,
        onScreen: Bool,
        alpha: Double,
        width: Double,
        height: Double
    ) -> Bool {
        layer == 0 && onScreen && alpha > 0.01 && width > 90 && height > 90
    }

    /// The running app matching `name` (name, localized/bundle display name, alias, bundle id, or
    /// generic role like "browser"), or the installed one, launched and brought forward.
    @MainActor public static func openOrFindApp(named raw: String) async -> UInt32? {
        let query = normalizeAppQuery(raw)
        recentLaunchFailure = nil
        guard !query.isEmpty else {
            recentLaunchFailure = (query, .notFound, LiveClock.monotonicNanoseconds())
            return nil
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let defaultBrowserID = defaultBrowserBundleID()
        let regularApps = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != ownPID
        }
        let runningCandidates = regularApps.map { candidate(for: $0, defaultBrowserID: defaultBrowserID) }

        // Fast path: an unambiguous exact match on a running app avoids scanning installed bundles.
        let exactRunning = runningCandidates.filter { c in
            c.searchableNames.contains(query) || c.bundleIdentifier?.lowercased() == query
        }
        var resolution: AppResolution
        let distinctExactRunning = Set(exactRunning.map { $0.bundleIdentifier?.lowercased() ?? $0.displayLabel.lowercased() })
        if distinctExactRunning.count == 1, let only = exactRunning.first {
            resolution = .running(only)
        } else {
            let installedCandidates = installedAppCandidates(defaultBrowserID: defaultBrowserID, rawBundleIDHint: raw)
            resolution = resolveApp(query: raw, running: runningCandidates, installed: installedCandidates)
        }

        /// Opens it, or wakes the one macOS put to sleep. The process is known a moment later.
        func launch(_ url: URL) async -> UInt32? {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            do {
                let app = try await NSWorkspace.shared.openApplication(at: url, configuration: config)
                for _ in 0..<20 where app.pid == nil { try? await Task.sleep(for: .milliseconds(100)) }
                if let pid = app.pid { return pid }
                recentLaunchFailure = (query, .launchFailed("it didn't start"), LiveClock.monotonicNanoseconds())
            } catch {
                recentLaunchFailure = (query, .launchFailed(error.localizedDescription), LiveClock.monotonicNanoseconds())
            }
            return nil
        }

        switch resolution {
        // macOS ends idle apps on its own and goes on listing them as running.
        case .running(let hit) where hit.pid == nil && hit.bundleURL != nil:
            return await launch(hit.bundleURL!)

        case .running(let hit):
            guard let pid = hit.pid,
                  let app = regularApps.first(where: { $0.pid == pid && !$0.isTerminated }) else {
                recentLaunchFailure = (query, .notFound, LiveClock.monotonicNanoseconds())
                return nil
            }
            await activateAndSurface(app)
            return pid

        case .installed(let hit):
            guard let url = hit.bundleURL else {
                recentLaunchFailure = (query, .notFound, LiveClock.monotonicNanoseconds())
                return nil
            }
            return await launch(url)

        case .ambiguous(let names):
            recentLaunchFailure = (query, .ambiguous(names), LiveClock.monotonicNanoseconds())
            return nil

        case .notFound:
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: raw) {
                return await launch(url)
            }
            recentLaunchFailure = (query, .notFound, LiveClock.monotonicNanoseconds())
            return nil
        }
    }

    private static func candidate(for app: NSRunningApplication, defaultBrowserID: String?) -> AppCandidate {
        let bundle = app.bundleURL.flatMap(Bundle.init(url:))
        let info = bundle?.infoDictionary
        let localizedInfo = bundle?.localizedInfoDictionary
        let displayName = (localizedInfo?["CFBundleDisplayName"] as? String)
            ?? (info?["CFBundleDisplayName"] as? String)
        let bundleName = (localizedInfo?["CFBundleName"] as? String)
            ?? (info?["CFBundleName"] as? String)
        let filename = app.bundleURL?.deletingPathExtension().lastPathComponent
        let bid = app.bundleIdentifier
        let category = info?["LSApplicationCategoryType"] as? String
        let urlTypes = info?["CFBundleURLTypes"] as? [[String: Any]] ?? []
        let schemes = urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
        let appRole = classifyAppRole(
            bundleID: bid,
            name: app.localizedName ?? displayName ?? bundleName ?? filename,
            category: category,
            urlSchemes: schemes
        )
        return AppCandidate(
            pid: app.pid,
            localizedName: app.localizedName ?? displayName ?? bundleName ?? filename ?? "",
            bundleDisplayName: displayName,
            bundleName: bundleName,
            bundleFilename: filename,
            bundleIdentifier: bid,
            bundleURL: app.bundleURL,
            role: appRole,
            isDefaultBrowser: bid != nil && bid == defaultBrowserID
        )
    }

    private static func installedAppCandidates(defaultBrowserID: String?, rawBundleIDHint: String) -> [AppCandidate] {
        let fm = FileManager.default
        let dirs = [
            "/Applications",
            "/Applications/Utilities",
            "/System/Applications",
            "/System/Applications/Utilities",
            "/System/Library/CoreServices",
            fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        ]
        var urls: [URL] = []
        var seenPaths = Set<String>()
        func addURL(_ url: URL) {
            let path = url.standardizedFileURL.path
            if seenPaths.insert(path).inserted { urls.append(url) }
        }
        if let direct = NSWorkspace.shared.urlForApplication(withBundleIdentifier: rawBundleIDHint) {
            addURL(direct)
        }
        if let defaultBrowserID, let defURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: defaultBrowserID) {
            addURL(defURL)
        }
        for dir in dirs {
            guard let items = try? fm.contentsOfDirectory(atPath: dir) else { continue }
            for item in items where item.hasSuffix(".app") {
                addURL(URL(fileURLWithPath: dir).appendingPathComponent(item))
            }
        }
        return urls.compactMap { url -> AppCandidate? in
            guard let bundle = Bundle(url: url), bundle.executableURL != nil else { return nil }
            let info = bundle.infoDictionary
            let localizedInfo = bundle.localizedInfoDictionary
            let filename = url.deletingPathExtension().lastPathComponent
            let displayName = (localizedInfo?["CFBundleDisplayName"] as? String)
                ?? (info?["CFBundleDisplayName"] as? String)
            let bundleName = (localizedInfo?["CFBundleName"] as? String)
                ?? (info?["CFBundleName"] as? String)
            let bid = bundle.bundleIdentifier
            let category = info?["LSApplicationCategoryType"] as? String
            let urlTypes = info?["CFBundleURLTypes"] as? [[String: Any]] ?? []
            let schemes = urlTypes.flatMap { $0["CFBundleURLSchemes"] as? [String] ?? [] }
            let appRole = classifyAppRole(
                bundleID: bid,
                name: displayName ?? bundleName ?? filename,
                category: category,
                urlSchemes: schemes
            )
            return AppCandidate(
                pid: nil,
                localizedName: displayName ?? bundleName ?? filename,
                bundleDisplayName: displayName,
                bundleName: bundleName,
                bundleFilename: filename,
                bundleIdentifier: bid,
                bundleURL: url,
                role: appRole,
                isDefaultBrowser: bid != nil && bid == defaultBrowserID
            )
        }
    }
}
