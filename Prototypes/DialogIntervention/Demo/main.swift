import AppKit
import SwiftUI

/// Hidden demonstrator: hosts the intervention in its own borderless window below the
/// desktop, drives the model through a scripted verifier, renders frames to PNG and
/// checks Return/Escape. Never touches other apps or the person's screen.
@MainActor
final class Stage {
    let window: NSWindow
    init(size: CGSize, dark: Bool) {
        window = KeyWindow(contentRect: CGRect(origin: CGPoint(x: -6000, y: -6000), size: size),
                           styleMask: .borderless, backing: .buffered, defer: false)
        window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.backgroundColor = dark ? NSColor(white: 0.12, alpha: 1) : NSColor(white: 0.93, alpha: 1)
    }
    func show<V: View>(_ view: V) {
        window.contentView = NSHostingView(rootView: view.frame(maxWidth: .infinity, maxHeight: .infinity))
        window.orderFrontRegardless()
        pump(0.35)
    }
    func png(_ url: URL) {
        guard let view = window.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: url)
    }
}

final class KeyWindow: NSWindow { override var canBecomeKey: Bool { true } }

@MainActor func pump(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }

/// The live wiring an integrator would write: the model decides, a verifier answers.
@MainActor @Observable final class DemoDriver {
    var model = DialogInterventionModel()
    var log: [String] = []
    var verifierAnswers: [VerificationResult] = []
    var pending: [CheckTicket] = []

    func send(_ e: InterventionEvent) {
        for fx in model.send(e) {
            log.append(String(describing: fx))
            switch fx {
            case let .verifyDismissal(t): pending.append(t)
            case let .resumeTask(epoch):
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.send(.resumeSettled(epoch: epoch)) }
            case .cancelVerification, .stopTask: break
            }
        }
    }
    /// Answers the oldest pending check, as a real window-list verifier would, possibly late.
    func answer(_ r: VerificationResult) {
        guard !pending.isEmpty else { return }
        send(.verification(r, ticket: pending.removeFirst()))
    }
}

struct Scene: View {
    let driver: DemoDriver
    var reduced = false
    var body: some View {
        VStack {
            DialogInterventionView(phase: driver.model.phase, forceReducedMotion: reduced,
                                   onRecheck: { driver.send(.recheckRequested) },
                                   onStop: { driver.send(.stopRequested) })
            Spacer(minLength: 0)
        }
        .padding(24)
    }
}

/// A full-screen mock: a document window with a sheet and the card placed by `InterventionPlacement`.
struct EdgeScene: View {
    let screen: CGSize
    let dialog: CGRect
    let phase: InterventionPhase
    var body: some View {
        let card = InterventionPlacement.frame(for: CGSize(width: 340, height: 126), avoiding: dialog,
                                               in: CGRect(origin: .zero, size: screen))
        ZStack(alignment: .topLeading) {
            LinearGradient(colors: [Color(red: 0.16, green: 0.30, blue: 0.42), Color(red: 0.42, green: 0.58, blue: 0.62)],
                           startPoint: .top, endPoint: .bottom)
            RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .textBackgroundColor))
                .frame(width: screen.width - 120, height: screen.height - 90).offset(x: 60, y: 50)
            VStack(alignment: .leading, spacing: 8) {
                Text("Save changes to “Notes”?").font(.headline)
                Text("Your changes will be lost if you don’t save them.").font(.callout).foregroundStyle(.secondary)
                Spacer()
                HStack { Spacer(); Text("Don’t Save"); Text("Save").bold() }.font(.callout)
            }
            .padding(16)
            .frame(width: dialog.width, height: dialog.height, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: .windowBackgroundColor))
                .shadow(radius: 10, y: 4))
            .offset(x: dialog.minX, y: dialog.minY)
            DialogInterventionView(phase: phase, onRecheck: {}, onStop: {})
                .frame(width: card.width, alignment: .leading)
                .offset(x: card.minX, y: card.minY)
        }
        .frame(width: screen.width, height: screen.height)
    }
}

@MainActor func run(out: URL) -> Int32 {
    var problems: [String] = []
    let icon = Image(nsImage: NSWorkspace.shared.icon(forFile: "/System/Applications/TextEdit.app"))
    let d = BlockingDialog(appName: "TextEdit", dialogTitle: "Save changes?", instruction: "Choose Save or Don’t Save, then check again.")
    let long = BlockingDialog(appName: "Microsoft Excel — Quarterly Forecast Workbook (Shared Copy)",
                              dialogTitle: "This workbook contains links to one or more external sources that could be unsafe",
                              instruction: "Choose Enable Content or Don’t Update. Clanker won’t pick for you, and it continues only after the dialog is gone.")
    let states: [(String, InterventionPhase, Image?)] = [
        ("blocked", .blocked(d, note: nil), icon),
        ("still-open", .blocked(d, note: .stillOpen), icon),
        ("inconclusive", .blocked(d, note: .inconclusive), icon),
        ("checking", .checking(d), icon),
        ("resuming", .resuming(d), icon),
        ("working", .working(appName: "TextEdit"), icon),
        ("stopped", .stopped, nil),
        ("long-names", .blocked(long, note: .stillOpen), nil),
        ("long-working", .working(appName: long.appName), nil),
    ]
    for dark in [false, true] {
        let stage = Stage(size: CGSize(width: 400, height: 210), dark: dark)
        for (name, phase, img) in states {
            stage.show(VStack { DialogInterventionView(phase: phase, icon: img, onRecheck: {}, onStop: {}); Spacer(minLength: 0) }.padding(24))
            stage.png(out.appendingPathComponent("state-\(name)-\(dark ? "dark" : "light").png"))
        }
    }

    // Screen edges: placement beside a sheet near each edge, on a small 900x560 mock screen.
    let screen = CGSize(width: 900, height: 560)
    let edges: [(String, CGRect)] = [
        ("centre", CGRect(x: 250, y: 120, width: 400, height: 150)),
        ("bottom", CGRect(x: 250, y: 395, width: 400, height: 150)),
        ("top-left", CGRect(x: 0, y: 0, width: 380, height: 150)),
        ("right", CGRect(x: 560, y: 200, width: 340, height: 150)),
    ]
    let edgeStage = Stage(size: screen, dark: false)
    for (name, rect) in edges {
        edgeStage.show(EdgeScene(screen: screen, dialog: rect, phase: .blocked(d, note: nil)))
        edgeStage.png(out.appendingPathComponent("edge-\(name).png"))
        let card = InterventionPlacement.frame(for: CGSize(width: 340, height: 126), avoiding: rect, in: CGRect(origin: .zero, size: screen))
        if card.intersects(rect) { problems.append("edge \(name): card covers dialog") }
    }

    // Live flow with a scripted verifier, frames captured during each transition, then keyboard.
    for reduced in [false, true] {
        let tag = reduced ? "reduced" : "full"
        let driver = DemoDriver()
        let stage = Stage(size: CGSize(width: 400, height: 210), dark: false)
        driver.send(.taskStarted(epoch: 1, appName: "TextEdit"))
        stage.show(Scene(driver: driver, reduced: reduced))
        driver.send(.dialogBlocked(d, epoch: 1))
        pump(0.5)
        stage.window.makeKey()
        let ret = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                   windowNumber: stage.window.windowNumber, context: nil,
                                   characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36)!
        _ = stage.window.performKeyEquivalent(with: ret)
        pump(0.2)
        if driver.model.phase != .checking(d) { problems.append("\(tag): Return did not request a recheck (phase \(driver.model.phase))") }
        driver.answer(.stillOpen)
        pump(0.4)
        stage.png(out.appendingPathComponent("flow-\(tag)-1-still-open.png"))
        driver.send(.recheckRequested)
        driver.answer(.dismissed)
        let times = [0.0, 0.1, 0.3, 0.58, 0.62, 0.66, 0.7, 0.78, 1.0]
        var strip: [URL] = []
        for (i, t) in times.enumerated() {
            pump(i == 0 ? 0.01 : t - times[i - 1])
            let url = out.appendingPathComponent("flow-\(tag)-2-resume-\(String(format: "%04d", Int(t * 1000)))ms.png")
            stage.png(url)
            strip.append(url)
        }
        let film = Stage(size: CGSize(width: 3 * 260 + 40, height: 3 * 140 + 40), dark: false)
        film.show(LazyVGrid(columns: Array(repeating: GridItem(.fixed(260), spacing: 10), count: 3), spacing: 10) {
            ForEach(Array(zip(times, strip)), id: \.0) { t, url in
                VStack(spacing: 2) {
                    Image(nsImage: NSImage(contentsOf: url)!).resizable().scaledToFit()
                        .overlay(Rectangle().strokeBorder(.black.opacity(0.15)))
                    Text("\(Int(t * 1000)) ms after verified dismissal").font(.caption2).foregroundStyle(.secondary)
                }
            }
        }.padding(10))
        film.png(out.appendingPathComponent("filmstrip-resume-\(tag).png"))
        film.window.close()
        if driver.model.phase != .working(appName: "TextEdit") { problems.append("\(tag): did not settle into working") }

        // Stop with Escape during a check; the verifier answers late with a dismissal.
        driver.send(.dialogBlocked(d, epoch: 1))
        pump(0.4)
        driver.send(.recheckRequested)
        let esc = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
                                   windowNumber: stage.window.windowNumber, context: nil,
                                   characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
        _ = stage.window.performKeyEquivalent(with: esc)
        pump(0.2)
        if driver.model.phase != .stopped { problems.append("\(tag): Escape did not stop (phase \(driver.model.phase))") }
        driver.answer(.dismissed)
        pump(0.8)
        stage.png(out.appendingPathComponent("flow-\(tag)-3-stopped-after-late-dismissal.png"))
        if driver.model.phase != .stopped || driver.log.filter({ $0.hasPrefix("resumeTask") }).count != 1 {
            problems.append("\(tag): late dismissal after stop resumed (\(driver.log))")
        }
        print("\(tag) effects: \(driver.log.joined(separator: ", "))")
        stage.window.close()
    }

    problems.forEach { print("PROBLEM: \($0)") }
    print("demo: \(problems.isEmpty ? "ok" : "\(problems.count) problems"); frames in \(out.path)")
    return problems.isEmpty ? 0 : 1
}

@main enum Demonstrator {
    @MainActor static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.prohibited)
        let out = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "frames")
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        exit(run(out: out))
    }
}
