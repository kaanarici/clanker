import AppKit
import Foundation

/// Opening apps by the names people use. Beside it: which app a name means (`+Naming`), bringing its window into view
/// (`+Surfacing`), and what the app and the developer probes share at launch (`+Setup`).
public enum AppLaunch {
    /// Why an app didn't open.
    public enum LaunchFailure: Error, Equatable, Sendable {
        case notFound
        case ambiguous([String])
        case launchFailed(String)
    }

    /// The running app matching `name` (name, localized/bundle display name, alias, bundle id, or
    /// generic role like "browser"), or the installed one, launched and brought forward.
    @MainActor public static func openOrFindApp(named raw: String) async -> UInt32? {
        try? await openOrFindAppResult(named: raw).get()
    }

    /// Like `openOrFindApp(named:)`, returning a typed failure instead of using global state.
    @MainActor public static func openOrFindAppResult(named raw: String) async -> Result<UInt32, LaunchFailure> {
        let browser = await Task.detached(priority: .userInitiated) { defaultBrowserBundleID() }.value
        let running = NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier != ProcessInfo.processInfo.processIdentifier
        }
        let runningSnapshots: [(pid: UInt32?, url: URL?, id: String?, name: String?)] = running.map {
            ($0.pid, $0.bundleURL, $0.bundleIdentifier, $0.localizedName)
        }
        let found: AppResolution = await Task.detached(priority: .userInitiated) {
            let runningCandidates = runningSnapshots.map {
                AppCandidate(bundleURL: $0.url, bundleIdentifier: $0.id, localizedName: $0.name, pid: $0.pid, defaultBrowserID: browser)
            }
            return resolveApp(query: raw, running: runningCandidates,
                              installed: installedApps(defaultBrowserID: browser, bundleID: raw))
        }.value
        switch found {
        case .running(let hit):
            if let pid = hit.pid {
                guard let app = running.first(where: { $0.pid == pid && !$0.isTerminated }) else {
                    return .failure(.launchFailed("it exited while switching to it"))
                }
                await bringForward(app)
                return .success(pid)
            }
            // macOS ends idle apps on its own and goes on listing them as running.
            return await launch(hit.bundleURL)
        case .installed(let hit):
            return await launch(hit.bundleURL)
        case .ambiguous(let names):
            return .failure(.ambiguous(names))
        case .notFound:
            // A name loses its “.app”, and some bundle ids end that way.
            return await launch(NSWorkspace.shared.urlForApplication(withBundleIdentifier: raw))
        }
    }

    static func open(_ url: URL) async throws -> NSRunningApplication {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        return try await NSWorkspace.shared.openApplication(at: url, configuration: config)
    }

    /// Opens it, or wakes the one macOS put to sleep. The process is known a moment later.
    @MainActor private static func launch(_ url: URL?) async -> Result<UInt32, LaunchFailure> {
        guard let url else { return .failure(.notFound) }
        do {
            let app = try await open(url)
            for _ in 0..<20 where app.pid == nil { try? await Task.sleep(for: .milliseconds(100)) }
            if let pid = app.pid { return .success(pid) }
            return .failure(.launchFailed("it didn't start"))
        } catch {
            return .failure(.launchFailed(error.localizedDescription))
        }
    }

    private static func installedApps(defaultBrowserID: String?, bundleID: String) -> [AppCandidate] {
        let named = [bundleID, defaultBrowserID].compactMap { $0.flatMap(NSWorkspace.shared.urlForApplication(withBundleIdentifier:)) }
        let folders = ["/Applications", "/Applications/Utilities", "/System/Applications", "/System/Applications/Utilities",
                       "/System/Library/CoreServices", FileManager.default.homeDirectoryForCurrentUser.path + "/Applications"]
        let listed = folders.flatMap { folder in
            ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).filter { $0.hasSuffix(".app") }
                .map { URL(fileURLWithPath: folder).appendingPathComponent($0) }
        }
        var seen = Set<String>()
        return (named + listed).filter { seen.insert($0.standardizedFileURL.path).inserted }.compactMap { url in
            guard let bundle = Bundle(url: url), bundle.executableURL != nil else { return nil }
            return AppCandidate(bundle: bundle, url: url, defaultBrowserID: defaultBrowserID)
        }
    }
}
