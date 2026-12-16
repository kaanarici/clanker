import AppKit
import ComputahLiveCore

/// Checks the actual compositor with non-activating, mouse-transparent windows.
/// No model, driver, permissions prompt, image files or fallback to a different display.
@main @MainActor
struct SharingCheck {
    enum Expected { case cyan, magenta, absent }

    static func main() async {
        do { try await run() }
        catch { print("Sharing check failed", error); exit(1) }
    }

    static func run() async throws {
        NSApplication.shared.setActivationPolicy(.accessory)
        let screens = NSScreen.screens.filter { $0.localizedName == CommandLine.arguments.last }
        guard screens.count == 1, let screen = screens.first,
              let id = screen.deviceDescription[.init("NSScreenNumber")] as? CGDirectDisplayID,
              CGDisplayIsInMirrorSet(id) == 0,
              let bundle = Bundle.main.bundleIdentifier, CGPreflightScreenCaptureAccess() else {
            print("Check the display name, mirroring and Screen Recording permission.")
            exit(2)
        }

        let area = screen.visibleFrame
        let frame = NSRect(x: area.midX - 180, y: area.midY - 100, width: 230, height: 145)
        let moved = frame.offsetBy(dx: 120, dy: 50).insetBy(dx: -24, dy: -16)
        guard area.contains(frame), area.contains(moved) else { throw CocoaError(.userCancelled) }
        let panel = NSPanel(contentRect: frame, styleMask: [.nonactivatingPanel, .borderless],
                            backing: .buffered, defer: false)
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.level = .floating
        panel.backgroundColor = .cyan
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        let window = CGWindowID(panel.windowNumber)
        let pipeline = ScreenCapturePipeline(sharedApplicationID: bundle)

        func check(_ name: String, _ expected: Expected, using source: ScreenCapturePipeline,
                   second: NSPanel? = nil) async throws {
            guard !panel.isVisible || panel.screen === screen else { throw CocoaError(.userCancelled) }
            print("Checking", name)
            let start = ContinuousClock.now
            do {
                let panels = [panel, second].compactMap { $0 }
                let ids = Set(panels.map { CGWindowID($0.windowNumber) })
                let snapshot = try await source.captureDisplaySnapshot(displayID: id, maxSide: 1280, keepingOwnWindows: ids)
                guard expected != .absent, let image = NSBitmapImageRep(data: snapshot.jpegData) else {
                    throw CocoaError(.fileReadCorruptFile)
                }
                // Allow for JPEG ringing near the boundary. All other pixels must be black.
                let sx = CGFloat(image.pixelsWide) / screen.frame.width
                let sy = CGFloat(image.pixelsHigh) / screen.frame.height
                let targets = panels.map { window in
                    let rect = window.frame
                    return CGRect(x: (rect.minX - screen.frame.minX) * sx, y: (screen.frame.maxY - rect.maxY) * sy,
                                  width: rect.width * sx, height: rect.height * sy)
                }
                var hits = Set<Int>()
                for y in stride(from: 4, to: image.pixelsHigh, by: 8) {
                    for x in stride(from: 4, to: image.pixelsWide, by: 8) {
                        let point = CGPoint(x: x, y: y)
                        guard let color = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                        let (r, g, b) = (color.redComponent, color.greenComponent, color.blueComponent)
                        if let index = targets.firstIndex(where: { $0.insetBy(dx: 8, dy: 8).contains(point) }) {
                            let match = expected == .cyan || index == 1 ? r < 0.4 && g > 0.75 : g < 0.4 && r > 0.75
                            guard match && b > 0.75 else { throw CocoaError(.fileReadCorruptFile) }
                            hits.insert(index)
                        } else if !targets.contains(where: { $0.insetBy(dx: -8, dy: -8).contains(point) }), max(r, g, b) > 0.12 {
                            throw CocoaError(.fileReadCorruptFile)
                        }
                    }
                }
                guard hits.count == panels.count else { throw CocoaError(.fileReadCorruptFile) }
            } catch CocoaError.fileNoSuchFile where expected == .absent {}
            print("Passed", name, start.duration(to: .now))
        }

        try await Task.sleep(for: .milliseconds(300))
        try await check("initial", .cyan, using: pipeline)
        try await check("app excluded", .absent, using: ScreenCapturePipeline(sharedApplicationID: bundle,
                                                                             excludedApplicationIDs: [bundle]))
        panel.backgroundColor = .magenta
        panel.setFrame(moved, display: true)
        try await Task.sleep(for: .milliseconds(170))
        try await check("moved", .magenta, using: pipeline)
        let siblingFrame = frame.offsetBy(dx: -20, dy: -200)
        guard area.contains(siblingFrame) else { throw CocoaError(.userCancelled) }
        let sibling = NSPanel(contentRect: siblingFrame, styleMask: [.nonactivatingPanel, .borderless],
                              backing: .buffered, defer: false)
        sibling.hidesOnDeactivate = false
        sibling.ignoresMouseEvents = true
        sibling.backgroundColor = .cyan
        sibling.animationBehavior = .none
        sibling.level = .floating
        sibling.collectionBehavior = panel.collectionBehavior
        sibling.orderFrontRegardless()
        defer { sibling.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(120))
        try await check("two windows", .magenta, using: pipeline, second: sibling)
        sibling.orderOut(nil)
        pipeline.setExcludedWindowNumbers([window])
        try await check("window excluded", .absent, using: pipeline)
        pipeline.setExcludedWindowNumbers([])
        try await check("restored", .magenta, using: pipeline)
        panel.orderOut(nil)
        try await Task.sleep(for: .milliseconds(100))
        try await check("closing", .absent, using: pipeline)
    }
}
