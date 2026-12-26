import CryptoKit
import Foundation

/// Updates from the project's GitHub releases: find a newer release, download its app zip, check it
/// against the published SHA-256, put it where the running app is (the old copy goes to the Trash)
/// and relaunch.
public enum Updater {
    public static let checkRequest = Notification.Name("ComputahLive.checkForUpdates")
    public static let latestReleaseURL = URL(string: "https://api.github.com/repos/kaanarici/clanker/releases/latest")!
    static let assetSuffix = "-macOS-arm64.zip"

    public struct Release: Equatable, Sendable {
        public let version: AppVersion
        public let zipURL: URL
        public let checksumURL: URL
        public let pageURL: URL?
    }

    public enum Failure: LocalizedError, Equatable {
        case checksumMismatch
        case notTheSameApp
        case invalidSignature
        case networkError(String)
        case cannotReplace(String)

        public var errorDescription: String? {
            switch self {
            case .checksumMismatch: "The download didn't match its published checksum, so it wasn't installed."
            case .notTheSameApp: "The download isn't Clanker, so it wasn't installed."
            case .invalidSignature: "The downloaded app's signature is broken, so it wasn't installed."
            case .networkError(let reason): "Couldn't reach the update server: \(reason)"
            case .cannotReplace(let reason): "Couldn't replace the app: \(reason)"
            }
        }
    }

    /// The release described by GitHub's "latest release" JSON, if it ships an app zip and its checksum.
    public static func release(fromGitHubJSON data: Data) throws -> Release? {
        struct Asset: Decodable { let name: String; let browser_download_url: URL }
        struct Payload: Decodable { let tag_name: String; let html_url: URL?; let assets: [Asset] }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        guard let version = AppVersion(payload.tag_name),
              let zip = payload.assets.first(where: { $0.name.hasSuffix(assetSuffix) }),
              let sum = payload.assets.first(where: { $0.name == zip.name + ".sha256" }),
              zip.browser_download_url.scheme?.lowercased() == "https",
              sum.browser_download_url.scheme?.lowercased() == "https"
        else { return nil }
        let pageURL = payload.html_url?.scheme?.lowercased() == "https" ? payload.html_url : nil
        return Release(version: version, zipURL: zip.browser_download_url, checksumURL: sum.browser_download_url,
                       pageURL: pageURL)
    }

    /// A newer release than `current`, or nil when this copy is up to date.
    public static func newerRelease(than current: AppVersion, session: URLSession = .shared) async throws -> Release? {
        var request = URLRequest(url: latestReleaseURL)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        try ensureHTTP2xx(response)
        guard let release = try release(fromGitHubJSON: data), release.version > current else { return nil }
        return release
    }

    /// The first hex digest in a `.sha256` file (`shasum -a 256` writes "<digest>  <name>").
    static func expectedDigest(_ checksumFile: String) -> String? {
        checksumFile.split(whereSeparator: \.isWhitespace).first.map { $0.lowercased() }
    }

    static func verify(_ file: URL, checksumFile: String) throws {
        let actual = SHA256.hash(data: try Data(contentsOf: file)).map { String(format: "%02x", $0) }.joined()
        guard let expected = expectedDigest(checksumFile), expected == actual else { throw Failure.checksumMismatch }
    }

    /// Built with `scripts/bundle.sh` inside a checkout: updated with `scripts/update.sh`, not from releases.
    public static func isSourceBuild(_ bundle: URL = Bundle.main.bundleURL) -> Bool {
        let checkout = bundle.deletingLastPathComponent().deletingLastPathComponent()
        return FileManager.default.fileExists(atPath: checkout.appendingPathComponent("Package.swift").path)
    }

    /// Downloads, checks and unpacks `release`, then swaps it in for `installed`. Returns the new app's location.
    public static func install(_ release: Release, replacing installed: URL = Bundle.main.bundleURL,
                               bundleID: String = Bundle.main.bundleIdentifier ?? "",
                               session: URLSession = .shared) async throws -> URL {
        let work = FileManager.default.temporaryDirectory.appendingPathComponent("clanker-update-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let (zipTemp, zipResp) = try await session.download(from: release.zipURL)
        try ensureHTTP2xx(zipResp)
        let zip = work.appendingPathComponent("update.zip")
        try FileManager.default.moveItem(at: zipTemp, to: zip)
        let (sumData, sumResp) = try await session.data(from: release.checksumURL)
        try ensureHTTP2xx(sumResp)
        try verify(zip, checksumFile: String(decoding: sumData, as: UTF8.self))
        return try unpackAndSwap(zip: zip, in: work, replacing: installed, bundleID: bundleID)
    }

    static func unpackAndSwap(zip: URL, in work: URL, replacing installed: URL, bundleID: String) throws -> URL {
        let unpacked = work.appendingPathComponent("unpacked")
        try run("/usr/bin/ditto", ["-x", "-k", zip.path, unpacked.path])
        guard let app = try FileManager.default.contentsOfDirectory(at: unpacked, includingPropertiesForKeys: nil)
            .first(where: { $0.pathExtension == "app" }),
              Bundle(url: app)?.bundleIdentifier == bundleID
        else { throw Failure.notTheSameApp }
        do { try run("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path]) } catch { throw Failure.invalidSignature }
        if let installedTeam = teamIdentifier(of: installed), teamIdentifier(of: app) != installedTeam {
            throw Failure.invalidSignature
        }
        // Staged beside the old copy first, so a failure never leaves the folder without an app.
        let folder = installed.deletingLastPathComponent()
        let staged = folder.appendingPathComponent(".\(app.lastPathComponent).update")
        let destination = folder.appendingPathComponent(app.lastPathComponent)
        let files = FileManager.default
        do {
            try? files.removeItem(at: staged)
            try files.moveItem(at: app, to: staged)
        } catch {
            throw Failure.cannotReplace(error.localizedDescription)
        }
        var trashedInstalled: NSURL?
        var trashedDestination: NSURL?
        do {
            try files.trashItem(at: installed, resultingItemURL: &trashedInstalled)
            if destination != installed, files.fileExists(atPath: destination.path) {
                try files.trashItem(at: destination, resultingItemURL: &trashedDestination)
            }
            try files.moveItem(at: staged, to: destination)
        } catch {
            // Roll back from the Trash before discarding the staged copy so the user never loses their app.
            if let trashedDest = trashedDestination as URL?, !files.fileExists(atPath: destination.path) {
                try? files.moveItem(at: trashedDest, to: destination)
            }
            if let trashedOrig = trashedInstalled as URL?, !files.fileExists(atPath: installed.path) {
                try? files.moveItem(at: trashedOrig, to: installed)
            }
            try? files.removeItem(at: staged)
            throw Failure.cannotReplace(error.localizedDescription)
        }
        return destination
    }

    private static func ensureHTTP2xx(_ response: URLResponse) throws {
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            throw Failure.networkError("server returned HTTP \(http.statusCode)")
        }
    }

    private static func teamIdentifier(of app: URL) -> String? {
        guard FileManager.default.fileExists(atPath: app.path) else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["-dv", app.path]
        let errPipe = Pipe()
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errPipe
        guard (try? process.run()) != nil else { return nil }
        let data = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              let text = String(data: data, encoding: .utf8) else { return nil }
        let prefix = "TeamIdentifier="
        for line in text.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix(prefix) {
                let team = String(trimmed.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                return team.isEmpty || team == "not set" ? nil : team
            }
        }
        return nil
    }

    /// Opens `app` (`.app` bundle or direct executable) a moment after this process exits, so the new copy starts clean.
    public static func relaunch(_ app: URL, arguments: [String] = []) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        let launchCmd = app.pathExtension == "app"
            ? "if [ \"$#\" -gt 0 ]; then /usr/bin/open \"$app\" --args \"$@\"; else /usr/bin/open \"$app\"; fi"
            : "\"$app\" \"$@\" >/dev/null 2>&1 &"
        var shellArgs = [
            "-c",
            "pid=\"$1\"; app=\"$2\"; shift 2; while kill -0 \"$pid\" 2>/dev/null; do sleep 0.2; done; \(launchCmd)",
            "_",
            "\(ProcessInfo.processInfo.processIdentifier)",
            app.path
        ]
        shellArgs.append(contentsOf: arguments)
        process.arguments = shellArgs
        try process.run()
    }

    private static func run(_ tool: String, _ arguments: [String]) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw Failure.cannotReplace("\((tool as NSString).lastPathComponent) exited with \(process.terminationStatus)")
        }
    }
}

/// A dotted version like 0.2.0, compared part by part ("v" prefix allowed).
/// When to look for an update, and when to bring one up again.
public enum UpdateSchedule {
    public static func isDue(lastCheck: Date?, now: Date = Date()) -> Bool {
        lastCheck.map { now.timeIntervalSince($0) >= 86_400 || $0 > now } ?? true
    }

    /// "Later" means a week, not never. A newer version is news at once.
    public static func mayOffer(_ version: String, declined: String?, at: Date?, now: Date = Date()) -> Bool {
        version != declined || at.map { now.timeIntervalSince($0) >= 7 * 86_400 } ?? true
    }
}

public struct AppVersion: Comparable, Sendable, CustomStringConvertible {
    public let parts: [Int]

    public init?(_ text: String) {
        let trimmed = text.hasPrefix("v") ? String(text.dropFirst()) : text
        let parts = trimmed.split(separator: ".").map { Int($0) }
        guard !parts.isEmpty, !parts.contains(nil) else { return nil }
        self.parts = parts.compactMap { $0 }
    }

    public static var current: AppVersion? {
        (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).flatMap(AppVersion.init)
    }

    public static func < (a: AppVersion, b: AppVersion) -> Bool {
        for i in 0..<max(a.parts.count, b.parts.count) {
            let x = i < a.parts.count ? a.parts[i] : 0, y = i < b.parts.count ? b.parts[i] : 0
            if x != y { return x < y }
        }
        return false
    }

    public static func == (a: AppVersion, b: AppVersion) -> Bool { !(a < b) && !(b < a) }

    public var description: String { parts.map(String.init).joined(separator: ".") }
}
