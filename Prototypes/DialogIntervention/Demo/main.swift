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
    func bitmap() -> NSBitmapImageRep {
        let view = window.contentView!
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }
    func png(_ url: URL) {
        try? bitmap().representation(using: .png, properties: [:])?.write(to: url)
    }
}

/// Reads rendered pixels only; knows nothing about layout. Points are converted at the bitmap's scale.
struct Pixels {
    let rep: NSBitmapImageRep
    let scale: CGFloat
    init(_ rep: NSBitmapImageRep, points: CGFloat) {
        self.rep = rep.converting(to: .deviceRGB, renderingIntent: .default)!
        scale = CGFloat(rep.pixelsWide) / points
    }
    func rgb(_ x: Int, _ y: Int) -> (Int, Int, Int) {
        var p = [Int](repeating: 0, count: 4)
        rep.getPixel(&p, atX: x, y: y)
        return (p[0], p[1], p[2])
    }
    /// Probe colours: pure blue backdrop (a shadow only darkens it) and pure red dialog.
    func isBackdrop(_ x: Int, _ y: Int) -> Bool { let (r, g, b) = rgb(x, y); return r < 70 && g < 70 && b > 150 }
    func isDialog(_ x: Int, _ y: Int) -> Bool { let (r, g, b) = rgb(x, y); return r > 150 && g < 70 && b < 70 }
    /// Pixels in `rect` (points) that are neither backdrop nor dialog: the card or pill as drawn.
    func foreign(in rect: CGRect) -> (count: Int, box: CGRect?) {
        var count = 0, minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        let r = CGRect(x: rect.minX * scale, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale).integral
        for y in max(0, Int(r.minY))..<min(rep.pixelsHigh, Int(r.maxY)) {
            for x in max(0, Int(r.minX))..<min(rep.pixelsWide, Int(r.maxX)) where !isBackdrop(x, y) && !isDialog(x, y) {
                count += 1; minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard count > 0 else { return (0, nil) }
        return (count, CGRect(x: CGFloat(minX) / scale, y: CGFloat(minY) / scale,
                              width: CGFloat(maxX - minX + 1) / scale, height: CGFloat(maxY - minY + 1) / scale))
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
    let card: CGRect
    /// Flat probe colours so the rendered card can be found from pixels alone.
    var probe = false
    var body: some View {
        ZStack(alignment: .topLeading) {
            if probe {
                Color(red: 0, green: 0, blue: 1)
                Color(red: 1, green: 0, blue: 0).frame(width: dialog.width, height: dialog.height).offset(x: dialog.minX, y: dialog.minY)
            } else {
                realistic
            }
            DialogInterventionView(phase: phase, onRecheck: {}, onStop: {})
                .frame(width: card.width, alignment: .leading)
                .offset(x: card.minX, y: card.minY)
        }
        .frame(width: screen.width, height: screen.height)
    }

    @ViewBuilder private var realistic: some View {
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
    }
}

/// Places the card for `dialog` at `size`, renders it, and checks the drawn pixels: nothing of the card
/// inside the dialog, the whole card inside the screen margin, and drawn height equal to the placed height.
@MainActor func edgeProblems(_ name: String, stage: Stage, screen: CGSize, dialog rect: CGRect,
                             blocking: BlockingDialog, size: CGSize, out: URL) -> [String] {
    let visible = CGRect(origin: .zero, size: screen)
    let card = InterventionPlacement.frame(for: size, avoiding: rect, in: visible)
    stage.show(EdgeScene(screen: screen, dialog: rect, phase: .blocked(blocking, note: nil), card: card))
    stage.png(out.appendingPathComponent("edge-\(name).png"))
    var problems: [String] = []
    for phase in [InterventionPhase.blocked(blocking, note: .stillOpen), .checking(blocking), .resuming(blocking)] {
        stage.show(EdgeScene(screen: screen, dialog: rect, phase: phase, card: card, probe: true))
        let px = Pixels(stage.bitmap(), points: screen.width)
        let tag = "edge \(name) \(String(describing: phase).prefix(while: { $0 != "(" }))"
        let covered = px.foreign(in: rect.insetBy(dx: 1, dy: 1)).count
        if covered > 0 { problems.append("\(tag): \(covered) card pixels drawn over the dialog") }
        guard let drawn = px.foreign(in: visible).box else { problems.append("\(tag): card not drawn"); continue }
        if !visible.insetBy(dx: 11, dy: 11).contains(drawn) { problems.append("\(tag): drawn card \(drawn) leaves the screen margin") }
        if drawn.height > card.height + 1.5 { problems.append("\(tag): drawn height \(drawn.height) exceeds placed height \(card.height)") }
        if case .blocked = phase, abs(drawn.height - card.height) > 1.5 {
            problems.append("\(tag): drawn height \(drawn.height) differs from measured \(card.height)")
        }
    }
    return problems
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
        ("long-checking", .checking(long), nil),
        ("long-resuming", .resuming(long), nil),
        ("no-title", .blocked(BlockingDialog(appName: "Keychain Access", instruction: "Type your password in the dialog yourself, then check again."), note: nil), nil),
    ]
    // Legibility, read from the rendered pixels: every run of ink on the card or pill, its solid
    // colour and the fill right behind it, against WCAG's 4.5:1 for text (3:1 for icon-sized marks).
    var report: [String] = []
    var worst = Double.infinity
    for dark in [false, true] {
        let scheme = dark ? "dark" : "light"
        let stage = Stage(size: CGSize(width: 400, height: 240), dark: dark)
        var sheet: [(String, URL, URL, [InkRun])] = []
        for (name, phase, img) in states {
            let view = DialogInterventionView(phase: phase, icon: img, onRecheck: {}, onStop: {})
            stage.show(VStack { view; Spacer(minLength: 0) }.padding(24))
            let url = out.appendingPathComponent("state-\(name)-\(scheme).png")
            let rep = stage.bitmap()
            try? rep.representation(using: .png, properties: [:])?.write(to: url)
            let size = NSHostingView(rootView: view).fittingSize
            let box = CGRect(x: (400 - size.width) / 2, y: 24, width: size.width, height: size.height)
            // Skip the card's app tile and the working pill's icon or pulsing dot: decorative and hidden
            // from VoiceOver (the dot's opacity also depends on when the frame is taken). Pills: inside the caps.
            let isCard: Bool
            switch phase {
            case .working, .stopped: isCard = false
            case .blocked, .resuming, .checking: isCard = true
            }
            let region = isCard ? box.insetBy(dx: 6, dy: 6) : box.insetBy(dx: 10, dy: 5)
            var skip = CGRect.null
            if isCard { skip = CGRect(x: box.minX + 12, y: box.minY + 12, width: 40, height: 40) }
            if case .working = phase { skip = CGRect(x: box.minX + 10, y: box.minY, width: 22, height: box.height) }
            let runs = inkRuns(rep, points: 400, region: region, ignoring: skip)
            let marked = out.appendingPathComponent("measured-\(name)-\(scheme).png")
            annotate(url, runs: runs, points: 400, to: marked)
            sheet.append((name, url, marked, runs))
            for (i, r) in runs.enumerated() {
                let line = String(format: "%@ %@ #%d at (%.0f,%.0f) %.0fx%.0f: ink %@ on %@ = %.2f:1%@", scheme, name, i + 1,
                                  r.rect.minX, r.rect.minY, r.rect.width, r.rect.height, r.ink.hex, r.fill.hex, r.ratio, r.isMark ? " (icon-sized mark, needs 3:1)" : "")
                report.append(line)
                worst = min(worst, r.ratio)
                if r.ratio < (r.isMark ? 3 : 4.5) { problems.append("legibility: \(line)") }
            }
            if runs.isEmpty { problems.append("legibility: \(scheme) \(name): no text found on the card") }
        }
        let rows = sheet.count
        let film = Stage(size: CGSize(width: 1240, height: CGFloat(rows) * 250 + 20), dark: dark)
        film.show(LegibilitySheet(rows: sheet, dark: dark))
        film.png(out.appendingPathComponent("legibility-\(scheme).png"))
        film.window.close()
        stage.window.close()
    }
    report.forEach { print("ink \($0)") }
    try? report.joined(separator: "\n").write(to: out.appendingPathComponent("legibility.txt"), atomically: true, encoding: .utf8)
    print(String(format: "legibility: %d runs measured, lowest %.2f:1", report.count, worst))

    // Screen edges: placement beside a sheet near each edge, on a small 900x560 mock screen,
    // sized by the card's measured layout and checked from the rendered pixels.
    let screen = CGSize(width: 900, height: 560)
    let bottom = CGRect(x: 250, y: 395, width: 400, height: 150)
    let edges: [(String, CGRect, BlockingDialog)] = [
        ("centre", CGRect(x: 250, y: 120, width: 400, height: 150), d),
        ("bottom", bottom, d),
        ("top-left", CGRect(x: 0, y: 0, width: 380, height: 150), d),
        ("right", CGRect(x: 560, y: 200, width: 340, height: 150), d),
        ("bottom-long", bottom, long),
        ("top-left-long", CGRect(x: 0, y: 0, width: 380, height: 150), long),
    ]
    let edgeStage = Stage(size: screen, dark: false)
    for (name, rect, blocking) in edges {
        let size = DialogInterventionView.cardSize(for: blocking)
        print("edge \(name): measured card \(Int(size.width))x\(Int(size.height))")
        problems += edgeProblems(name, stage: edgeStage, screen: screen, dialog: rect, blocking: blocking, size: size, out: out)
    }
    // The old fixed 340x126 guess must be caught by the same pixel check (it overlapped a bottom dialog).
    let before = edgeProblems("bottom-long-fixed-126", stage: edgeStage, screen: screen, dialog: bottom, blocking: long,
                              size: CGSize(width: 340, height: 126), out: out)
    if before.isEmpty { problems.append("pixel check missed the fixed-size overlap") }
    print("fixed-size control (expected to fail): \(before.first ?? "no problem found")")

    // Pills, read from alpha alone (the hosting view is transparent): one drawn run across the middle
    // row, and each rounded end grows column by column, so no stray flat segment or sliver stands off it.
    let pillStage = Stage(size: CGSize(width: 400, height: 80), dark: false)
    for (name, phase) in [("long", InterventionPhase.working(appName: long.appName)), ("short", .working(appName: "TextEdit")), ("stopped", .stopped)] {
        pillStage.show(DialogInterventionView(phase: phase, onRecheck: {}, onStop: {}))
        let rep = pillStage.bitmap(), scale = CGFloat(rep.pixelsWide) / 400
        func solid(_ x: Int, _ y: Int) -> Bool { var p = [Int](repeating: 0, count: 4); rep.getPixel(&p, atX: x, y: y); return p[3] > 25 }
        let rows = (0..<rep.pixelsWide).map { x in (0..<rep.pixelsHigh).filter { solid(x, $0) }.count }
        let cols = rows.indices.filter { rows[$0] > 0 }
        guard let left = cols.first, let right = cols.last else { problems.append("pill \(name): not drawn"); continue }
        let mid = rep.pixelsHigh / 2
        var runs = 0, inRun = false
        for x in 0..<rep.pixelsWide { let s = solid(x, mid); if s && !inRun { runs += 1 }; inRun = s }
        let ends = (Array(rows[left..<left + 6]), Array(rows[right - 5...right].reversed()))
        let flat = zip(ends.0, ends.0.dropFirst()).contains { $0 > $1 } || zip(ends.1, ends.1.dropFirst()).contains { $0 > $1 }
        let width = CGFloat(right - left + 1) / scale
        print("pill \(name): \(Int(width)) pt wide, runs across middle \(runs), rows per edge column \(ends.0) | \(ends.1)")
        if runs != 1 { problems.append("pill \(name): \(runs) separate drawn runs across the middle row") }
        if flat { problems.append("pill \(name): an end column stands taller than the one inside it (sliver) \(ends)") }
        if width > 340.5 { problems.append("pill \(name): \(width) pt wide, over 340") }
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
        // Sample on a monotonic clock. PNG encoding between frames used to accumulate
        // extra delay, while the strip still claimed the requested capture times.
        let start = ProcessInfo.processInfo.systemUptime
        driver.answer(.dismissed)
        let checkpoints = [0, 300, 600, 640, 680, 720, 780, 900, 1100]
        // Sample the fade more often than the nine snapshots shown in the filmstrip.
        let deadlines = Set(checkpoints + Array(stride(from: 600, through: 820, by: 20))).sorted()
        let samples = deadlines.map { target -> (Int, NSBitmapImageRep) in
            let delay = start + Double(target) / 1000 - ProcessInfo.processInfo.systemUptime
            if target > 0 { pump(max(0.001, delay)) }
            let time = Int(((ProcessInfo.processInfo.systemUptime - start) * 1000).rounded())
            return (time, stage.bitmap())
        }
        var times: [Int] = []
        print("\(tag) capture start times in ms: \(samples.map(\.0))")
        var strip: [URL] = [], cardAlpha: [Int] = [], pillShown: [Bool] = []
        for (target, (time, rep)) in zip(deadlines, samples) {
            if checkpoints.contains(target) {
                times.append(time)
                let url = out.appendingPathComponent("flow-\(tag)-2-resume-\(String(format: "%04d", target))ms.png")
                try? rep.representation(using: .png, properties: [:])?.write(to: url)
                strip.append(url)
            }
            // A point on the card that the pill never covers: opaque while the card shows, clear after.
            var p = [Int](repeating: 0, count: 4)
            rep.getPixel(&p, atX: Int(360 * CGFloat(rep.pixelsWide) / 400), y: Int(60 * CGFloat(rep.pixelsWide) / 400))
            cardAlpha.append(p[3])
            // The pill's words occupy the blank strip to the right of the app name.
            // A single dot sample missed visible text while the pill scaled into place.
            let scale = rep.pixelsWide / 400
            var ink = 0
            for y in (34 * scale)..<(47 * scale) {
                for x in (159 * scale)..<(260 * scale) {
                    if let c = rep.colorAt(x: x, y: y), c.alphaComponent > 0.16,
                       max(c.redComponent, c.greenComponent, c.blueComponent) < 0.8 { ink += 1 }
                }
            }
            pillShown.append(ink >= 12 * scale * scale)
        }
        print("\(tag) card alpha through the transition: \(cardAlpha), pill text shown: \(pillShown.map { $0 ? 1 : 0 })")
        if pillShown.first != false || pillShown.last != true { problems.append("\(tag): working pill did not appear after the card") }
        if zip(cardAlpha, pillShown).contains(where: { $0 > 40 && $1 }) { problems.append("\(tag): card and pill visible together (overlapping text)") }
        if cardAlpha.first ?? 0 < 230 || cardAlpha.last ?? 255 > 25 { problems.append("\(tag): card did not go from shown to gone \(cardAlpha)") }
        if !cardAlpha.contains(where: { (40...215).contains($0) }) { problems.append("\(tag): no in-between frame, the card snaps away \(cardAlpha)") }
        let film = Stage(size: CGSize(width: 3 * 260 + 40, height: 3 * 140 + 40), dark: false)
        film.show(LazyVGrid(columns: Array(repeating: GridItem(.fixed(260), spacing: 10), count: 3), spacing: 10) {
            ForEach(Array(zip(times, strip)), id: \.1) { t, url in
                VStack(spacing: 2) {
                    Image(nsImage: NSImage(contentsOf: url)!).resizable().scaledToFit()
                        .overlay(Rectangle().strokeBorder(.black.opacity(0.15)))
                    Text("\(t) ms after verified dismissal").font(.caption2).foregroundStyle(.secondary)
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
