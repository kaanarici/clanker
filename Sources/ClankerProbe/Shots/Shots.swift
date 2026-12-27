import AppKit
import ClankerCore
import ClankerUI
import SwiftUI

/// Pictures of the real interface, to look at. Windows go under the desktop picture, so nothing shows on the
/// person's screen, and `screencapture -l` still sees them with real Liquid Glass.
@MainActor
enum Shots {
    /// How a picture is looked at. More contrast is what a view hears when the person turns on Increase contrast.
    enum Look: String, CaseIterable {
        case dark, light, dark_contrast, light_contrast

        var isLight: Bool { self == .light || self == .light_contrast }
        var contrast: ColorSchemeContrast { self == .dark_contrast || self == .light_contrast ? .increased : .standard }
        var appearance: NSAppearance? {
            let name: NSAppearance.Name = switch self {
            case .dark: .darkAqua
            case .light: .aqua
            case .dark_contrast: .accessibilityHighContrastDarkAqua
            case .light_contrast: .accessibilityHighContrastAqua
            }
            return NSAppearance(named: name)
        }
    }

    /// On a display (capture needs that) but under the desktop picture.
    static let origin = CGPoint(x: 120, y: 160)
    /// Only pictures whose name contains this (CLANKER_SHOT_ONLY=voice), so one state is checked in seconds.
    static let only = ProcessInfo.processInfo.environment["CLANKER_SHOT_ONLY"]
    static func wanted(_ name: String) -> Bool { only.map(name.contains) ?? true }
    /// A real wallpaper to judge glass against (CLANKER_SHOT_BACKDROP=/path/to/image), instead of the gradients.
    static let photo = ProcessInfo.processInfo.environment["CLANKER_SHOT_BACKDROP"].flatMap(NSImage.init(contentsOfFile:))

    /// Locates `Resources/DockStates` from the current directory or the repository root containing this source file.
    static func repositoryDockStatesURL() -> URL {
        let cwdCandidate = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/DockStates")
        if FileManager.default.fileExists(atPath: cwdCandidate.path) { return cwdCandidate }
        var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        for _ in 0..<8 {
            let candidate = dir.appendingPathComponent("Resources/DockStates")
            if FileManager.default.fileExists(atPath: candidate.path) { return candidate }
            let parent = dir.deletingLastPathComponent()
            if parent == dir { break }
            dir = parent
        }
        return cwdCandidate
    }

    /// Deep teal, so the glass has something to refract.
    static let night = LinearGradient(
        stops: [
            .init(color: Color(red: 0.02, green: 0.09, blue: 0.11), location: 0),
            .init(color: Color(red: 0.04, green: 0.20, blue: 0.22), location: 0.4),
            .init(color: Color(red: 0.10, green: 0.34, blue: 0.34), location: 0.7),
            .init(color: Color(red: 0.55, green: 0.76, blue: 0.68), location: 1)
        ],
        startPoint: .top, endPoint: .bottom)
    /// Bright daylight, to check that what sits on glass flips to dark.
    static let day = LinearGradient(colors: [Color(red: 0.62, green: 0.85, blue: 0.98), Color(red: 0.98, green: 0.80, blue: 0.40)],
                                    startPoint: .topLeading, endPoint: .bottomTrailing)

    static func backdrop(light: Bool) -> some View {
        Color.clear
            .overlay { if let photo { Image(nsImage: photo).resizable().scaledToFill() } else if light { day } else { night } }
            .clipped()
    }

    // MARK: Taking pictures

    /// Every picture taken so far.
    static private(set) var taken: [URL] = []

    static func window(_ view: some View, _ size: CGSize, _ look: Look = .dark, clear: Bool = false) -> NSWindow {
        let window = NSWindow(contentRect: CGRect(origin: origin, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.hasShadow = false
        window.level = AppDisplay.hiddenLevel
        window.appearance = look.appearance
        if clear { window.isOpaque = false; window.backgroundColor = .clear }
        window.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height)
            .environment(\._colorSchemeContrast, look.contrast))
        window.orderFrontRegardless()
        return window
    }

    /// Pictures of windows already on screen, taken together. One that comes back empty is asked for again.
    static func grab(_ windows: [(name: String, window: NSWindow)], in dir: URL) async throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { windows.forEach { $0.window.orderOut(nil) } }
        var left = windows.map { (dir.appendingPathComponent($0.name + ".png"), $0.window) }
        for (url, window) in left {
            try? FileManager.default.removeItem(at: url)
            taken.append(url)
            // The system's input-source bubble beside a caret rides along as a child window; it is not ours.
            for child in window.childWindows ?? [] { window.removeChildWindow(child); child.orderOut(nil) }
        }
        for _ in 0..<3 where !left.isEmpty {
            for start in stride(from: 0, to: left.count, by: 4) {
                let running = try left[start..<min(start + 4, left.count)].map { try screencapture($0.1, to: $0.0) }
                running.forEach { $0.waitUntilExit() }
            }
            left.removeAll { FileManager.default.fileExists(atPath: $0.0.path) }
        }
        if let missing = left.first { throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: missing.0.path]) }
    }

    static func screencapture(_ window: NSWindow, to url: URL) throws -> Process {
        try Process.run(URL(fileURLWithPath: "/usr/sbin/screencapture"), arguments: ["-x", "-o", "-l\(window.windowNumber)", url.path])
    }

    static func capture(_ view: some View, _ name: String, _ size: CGSize, _ look: Look = .dark, clear: Bool = false, in dir: URL) async throws {
        guard wanted(name) else { return }
        let window = window(view, size, look, clear: clear)
        try await Task.sleep(for: .milliseconds(1200))
        try await grab([(name, window)], in: dir)
    }

    /// One window at several moments after `change`, to see a change in motion.
    static func transition(_ view: some View, _ name: String, _ size: CGSize, at moments: [Double], in dir: URL, change: () -> Void) async throws {
        guard wanted(name) else { return }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let window = window(view, size)
        try await Task.sleep(for: .milliseconds(1200))
        let start = Date()
        change()
        var running: [Process] = []
        for (i, moment) in moments.enumerated() {
            let wait = moment - Date().timeIntervalSince(start)
            if wait > 0 { try await Task.sleep(for: .milliseconds(Int(wait * 1000))) }
            let url = dir.appendingPathComponent("\(name)_\(i).png")
            running.append(try screencapture(window, to: url))
            taken.append(url)
        }
        running.forEach { $0.waitUntilExit() }
        window.orderOut(nil)
    }

    /// Drawn without a window: quick, for what is painted rather than laid on glass.
    static func draw(_ view: some View, _ name: String, _ size: CGSize, in dir: URL) throws {
        guard wanted(name) else { return }
        let renderer = ImageRenderer(content: view.frame(width: size.width, height: size.height))
        renderer.scale = 2
        guard let image = renderer.cgImage, let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name + ".png")
        try png.write(to: url, options: .atomic)
        taken.append(url)
    }

    static func controller(_ configure: (LiveCompanionController) -> Void = { _ in }) -> LiveCompanionController {
        let c = LiveCompanionController(deltaIntervalMS: 0)
        configure(c)
        return c
    }

    // MARK: What each flag takes

    static let sets: [(flag: String, about: String, take: @MainActor (URL) async throws -> Void)] = [
        ("--composer-shots", "The bar, pill, editor, voice, approvals, problems and settings: light, dark, more contrast", { try await composer(in: $0); try await motion(in: $0) }),
        ("--setup-shots", "Onboarding, the key window and permissions, every state, light and dark", { try await setup(in: $0) }),
        ("--drawing-shots", "Labels, ink, the cursor, on-screen approvals, spotlights, helpers and widgets", {
            try await labels(in: $0); try await ink(in: $0); try cursor(in: $0); try await glass(in: $0); try await helpers(in: $0) }),
        ("--icon-shots", "The app icon's artwork, 1024 px", { try await icons(in: $0) }),
        ("--flight-reel", "Every frame of the Dock flight at 120 Hz: open, close, reversal, Reduce Motion (run from the repository)", { try await FlightReel.record(in: $0) }),
        ("--landing-shots", "The last flying frame against the tile, every icon style and size (run from the repository)", { try await FlightReel.landings(in: $0) }),
        ("--pill-check", "The real composer opened, spoken to and put away: where clicks land, what it costs", { try await PillCheck.run(in: $0) }),
    ]
    static var help: String {
        sets.map { "  " + "\($0.flag) <dir>".padding(toLength: 56, withPad: " ", startingAt: 0) + $0.about }.joined(separator: "\n")
    }

    /// Takes the pictures a flag asks for and quits.
    static func runIfAsked(_ args: [String]) {
        for set in sets {
            guard let at = args.firstIndex(of: set.flag), at + 1 < args.count else { continue }
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task {
                do {
                    try await set.take(URL(fileURLWithPath: args[at + 1], isDirectory: true))
                    taken.forEach { print($0.path) }
                    exit(0)
                } catch {
                    fputs("Pictures failed: \(error)\n", stderr)
                    exit(1)
                }
            }
            app.run()
        }
    }
}
