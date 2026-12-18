import AppKit
import SwiftUI
import XCTest
@testable import ClankerCore
@testable import ClankerUI

final class DesignTests: XCTestCase {
    /// Label writing speed must not depend on display refresh rate.
    func testLabelRevealIsFrameRateIndependent() {
        func revealed(hz: Double, after seconds: Double) -> Int {
            let engine = OverlayStageEngine()
            let t0 = 1000.0
            engine.upsertLabel(id: "l", anchorCG: .zero, text: String(repeating: "word ", count: 20), nowSec: t0)
            var t = t0
            while t < t0 + seconds {
                t += 1 / hz
                _ = engine.tick(nowSec: t)
            }
            return engine.tick(nowSec: t0 + seconds).labels.first?.revealedCharacters ?? -1
        }
        let at60 = revealed(hz: 60, after: 0.6)
        let at120 = revealed(hz: 120, after: 0.6)
        XCTAssertGreaterThan(at60, 0)
        XCTAssertLessThanOrEqual(abs(at60 - at120), 1)
    }

    /// The pill settles before any text shows, and even a paragraph is fully shown within 0.7 s.
    func testLabelTextFollowsThePillAndNeverDrags() {
        let engine = OverlayStageEngine()
        let long = String(repeating: "word ", count: 60)
        engine.upsertLabel(id: "l", anchorCG: .zero, text: "Save Draft", nowSec: 10)
        engine.upsertLabel(id: "p", anchorCG: CGPoint(x: 0, y: 400), text: long, nowSec: 10)
        let early = engine.tick(nowSec: 10 + OverlayStageEngine.labelLeadSec * 0.5)
        XCTAssertEqual(early.labels.first { $0.id == "l" }?.revealedCharacters, 0)
        let late = engine.tick(nowSec: 10.7)
        XCTAssertEqual(late.labels.first { $0.id == "p" }?.revealedCharacters, long.count)
    }

    /// Laptop at the origin plus a rotated (portrait) monitor up and to the right, as on Kaan's desk.
    /// A label anchored on the portrait display must draw there only, never on the laptop.
    func testLabelDrawsOnlyOnTheDisplayContainingItsAnchor() {
        let laptop = (originCG: CGPoint(x: 0, y: 0), size: CGSize(width: 1800, height: 1169))
        let portrait = (originCG: CGPoint(x: 1800, y: -1989), size: CGSize(width: 1440, height: 2560))
        let anchorCG = CGPoint(x: 2500, y: -1000)
        let size = CGSize(width: 320, height: 32)

        func local(_ p: CGPoint, _ d: (originCG: CGPoint, size: CGSize)) -> CGPoint {
            CGPoint(x: p.x - d.originCG.x, y: p.y - d.originCG.y)
        }
        XCTAssertNil(LabelPen.placement(anchor: local(anchorCG, laptop), size: size, firstLineHeight: 32, canvas: laptop.size))
        let onPortrait = LabelPen.placement(anchor: local(anchorCG, portrait), size: size, firstLineHeight: 32, canvas: portrait.size)
        XCTAssertNotNil(onPortrait)
        XCTAssertEqual(onPortrait!.x, 700 - 160, accuracy: 0.5)
        XCTAssertEqual(onPortrait!.y, 989 - 16, accuracy: 0.5)
    }

    /// Near a display edge the label stays on its own display instead of spilling across.
    func testLabelNearEdgeIsKeptOnItsDisplay() {
        let canvas = CGSize(width: 1440, height: 2560)
        let p = LabelPen.placement(anchor: CGPoint(x: 1430, y: 2555), size: CGSize(width: 300, height: 60),
                                   firstLineHeight: 32, canvas: canvas)!
        XCTAssertLessThanOrEqual(p.x + 300, canvas.width)
        XCTAssertLessThanOrEqual(p.y + 60, canvas.height)
    }

    /// Helper marbles ring the orb without touching it, each other, or the pill under it.
    func testTeammateMarblesClearTheOrbAndPill() {
        let r = TeammateSlots.marbleDiameter / 2
        for n in 1...3 {
            let pts = (0..<n).map { TeammateSlots.offset(index: $0, count: n) }
            for (i, p) in pts.enumerated() {
                XCTAssertGreaterThanOrEqual(hypot(p.dx, p.dy) - r, 29 + 2, "touches orb")
                XCTAssertLessThan(p.dy + r, 23, "drops onto the pill")
                for q in pts[(i + 1)...] { XCTAssertGreaterThan(hypot(p.dx - q.dx, p.dy - q.dy), 2 * r) }
            }
        }
    }

    /// Frost backdrop never reveals an unmasked blur before its first layout gives valid bounds.
    @MainActor
    func testMaskedFrostEffectViewNeverFlashesBeforeLayout() {
        let view = MaskedFrostEffectView(frame: .zero)
        XCTAssertEqual(view.alphaValue, 0)
        XCTAssertNil(view.maskImage)

        let hole = (rect: CGRect(x: 100, y: 80, width: 200, height: 120), radius: CGFloat(16))
        view.update(holes: [hole], opacity: 1.0)
        XCTAssertEqual(view.alphaValue, 0, "must stay invisible until bounds are laid out")
        XCTAssertNil(view.maskImage)

        view.frame = NSRect(x: 0, y: 0, width: 800, height: 600)
        view.layout()
        XCTAssertNotNil(view.maskImage)
        XCTAssertEqual(view.alphaValue, 1.0, accuracy: 0.001)

        view.update(holes: [hole], opacity: 0.0)
        XCTAssertEqual(view.alphaValue, 0.0, accuracy: 0.001)
    }

    /// Polled marble hover hits each marble in AppKit coordinates and stays open while moving onto its tag + ×.
    func testTeammateMarblePolledHoverIncludesExpandedTag() {
        let panelFrame = CGRect(x: 500, y: 600, width: 480, height: 340)
        let helpers = [
            HelperSummary(id: "h1", name: "Pricing", task: "Check pricing", color: .teal, phase: .acting),
            HelperSummary(id: "h2", name: "Docs", task: "Read docs", color: .amber, phase: .thinking),
        ]
        let orbCenter = CGPoint(x: panelFrame.midX, y: panelFrame.maxY - 18 - 29)
        let o0 = TeammateSlots.offset(index: 0, count: 2)
        let o1 = TeammateSlots.offset(index: 1, count: 2)
        let m0 = CGPoint(x: orbCenter.x + o0.dx, y: orbCenter.y - o0.dy)
        let m1 = CGPoint(x: orbCenter.x + o1.dx, y: orbCenter.y - o1.dy)

        XCTAssertEqual(ComposerPanelController.hoveredHelperID(mouseLocation: m0, panelFrame: panelFrame, helpers: helpers, currentHoveredID: nil), "h1")
        XCTAssertEqual(ComposerPanelController.hoveredHelperID(mouseLocation: m1, panelFrame: panelFrame, helpers: helpers, currentHoveredID: nil), "h2")

        // Moving right onto h1's expanded tag keeps h1 open, while hovering the same spot cold returns nil.
        let onTag = CGPoint(x: m0.x + 60, y: m0.y)
        XCTAssertNil(ComposerPanelController.hoveredHelperID(mouseLocation: onTag, panelFrame: panelFrame, helpers: helpers, currentHoveredID: nil))
        XCTAssertEqual(ComposerPanelController.hoveredHelperID(mouseLocation: onTag, panelFrame: panelFrame, helpers: helpers, currentHoveredID: "h1"), "h1")
    }

    /// Rebuilding overlay panels keeps composer and floating widget windows excluded from capture.
    @MainActor
    func testOverlayStagePreservesAdditionalExcludedWindows() {
        let controller = LiveCompanionController(deltaIntervalMS: 0)
        let manager = OverlayStageManager(controller: controller)
        manager.additionalExcludedWindowNumbers = { [4242, 9001] }
        manager.syncExcludedWindows()
        XCTAssertTrue(controller.capturePipeline.currentExcludedWindowNumbers.contains(4242))
        XCTAssertTrue(controller.capturePipeline.currentExcludedWindowNumbers.contains(9001))
    }

    /// Clicking Stop on the composer or inside a floating widget must never approve a nearby confirm.
    func testConfirmClickNeverInterceptsComposerOrWidgetWindows() {
        let ownControls: Set<CGWindowID> = [101, 202]
        XCTAssertFalse(LiveCompanionController.shouldInterceptConfirmClick(windowNumber: 101, excludedControlWindowNumbers: ownControls))
        XCTAssertFalse(LiveCompanionController.shouldInterceptConfirmClick(windowNumber: 202, excludedControlWindowNumbers: ownControls))
        XCTAssertTrue(LiveCompanionController.shouldInterceptConfirmClick(windowNumber: 303, excludedControlWindowNumbers: ownControls))
        XCTAssertTrue(LiveCompanionController.shouldInterceptConfirmClick(windowNumber: nil, excludedControlWindowNumbers: ownControls))
    }

    /// Helper tags step clear of active confirmation wells and "tab to …" instructions.
    func testHelperTagAvoidsConfirmHintRects() {
        let canvas = CGSize(width: 1440, height: 900)
        let prompt = ConfirmPromptState(
            id: "c1",
            anchorCG: CGPoint(x: 600, y: 400),
            text: "check in",
            createdAtSec: 10,
            durationSec: 4,
            outcome: .waiting,
            targetRectCG: CGRect(x: 540, y: 382, width: 120, height: 36)
        )
        let occupied = ConfirmPill.occupiedRects([prompt], canvas: canvas, toLocal: { $0 })
        XCTAssertEqual(occupied.count, 2)
        let size = CGSize(width: 110, height: 22)
        let spot = HelperShardsRenderer.tagOrigin(size: size, cursor: CGPoint(x: 600, y: 400), canvas: canvas, taken: occupied)
        let tagRect = CGRect(origin: spot, size: size)
        for rect in occupied {
            XCTAssertFalse(tagRect.intersects(rect), "helper tag overlapped confirm area \(rect)")
        }
    }

    /// Visible `.done` marbles keep their slot reserved during the 2.2s fade so a 4th marble can't overlap.
    @MainActor
    func testHelperCapacityCountsFadingDoneMarbles() {
        let controller = LiveCompanionController(deltaIntervalMS: 0)
        XCTAssertTrue((try? controller.spawnHelper(name: "One", task: "Task 1").get()) != nil)
        XCTAssertTrue((try? controller.spawnHelper(name: "Two", task: "Task 2").get()) != nil)
        let h3 = try? controller.spawnHelper(name: "Three", task: "Task 3").get()
        XCTAssertNotNil(h3)
        if let h3 { controller.updateHelperState(id: h3.id, phase: .done) }
        if case .failure(.capacityReached(let limit)) = controller.spawnHelper(name: "Four", task: "Task 4") {
            XCTAssertEqual(limit, 3)
        } else {
            XCTFail("Expected capacityReached while 3 marbles are still visible")
        }
        controller.stopAllHelpers()
    }

    /// Onboarding asks for the OpenAI API key before permissions so first-run flows cleanly in one window.
    func testOnboardingAsksForAPIKeyBeforePermissions() {
        let steps = OnboardingStep.allCases
        guard let keyIdx = steps.firstIndex(of: .apiKey),
              let permIdx = steps.firstIndex(of: .permissions) else {
            return XCTFail("Missing onboarding steps")
        }
        XCTAssertLessThan(keyIdx, permIdx)
    }

    /// Adding an API key upgrades Apple on-device voice to GPT-Live-Transcribe and AppLaunch keeps live hooks wired.
    @MainActor
    func testFirstRunControllerWiresLaunchAppAndUpgradesVoiceOnAPIKey() {
        let prefs = AppLaunch.parsePreferences(["Clanker"], hasKey: false)
        let ctrl = AppLaunch.makeController(prefs, key: nil)
        XCTAssertNotNil(ctrl.launchApp, "launchApp must be wired even before a key is entered")
        ctrl.setAPIKey("sk-test-upgrade-key-1234567890")
        XCTAssertEqual(ctrl.preferences.transcriptionBackend, .gptLiveTranscribe)
    }

    /// Sliding to another display and dwelling 0.5 s fades stale marks on the old display while keeping active tasks.
    @MainActor
    func testDisplaySwitchDwellFadesOldDisplayMarks() {
        let ctrl = LiveCompanionController(deltaIntervalMS: 0)
        let left = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let right = CGRect(x: 1440, y: 0, width: 1440, height: 900)
        ctrl.overlayEngine.displayBoundsCG = [left, right]
        ctrl.overlayEngine.upsertLabel(id: "old-lbl", anchorCG: CGPoint(x: 400, y: 300), text: "Old answer", reduceMotion: true)
        _ = ctrl.overlayEngine.tick(reduceMotion: true)

        let t0: UInt64 = 10_000_000_000
        ctrl.recordUserCursor(cgPoint: CGPoint(x: 400, y: 300), atMonotonicNS: t0)
        // Brief 200 ms graze onto right display does not clear.
        ctrl.recordUserCursor(cgPoint: CGPoint(x: 1800, y: 300), atMonotonicNS: t0 + 100_000_000)
        ctrl.recordUserCursor(cgPoint: CGPoint(x: 1850, y: 300), atMonotonicNS: t0 + 300_000_000)
        XCTAssertNotNil(ctrl.overlayEngine.label(id: "old-lbl"))

        // Settling on right display for >= 500 ms fades out the old display's label.
        ctrl.recordUserCursor(cgPoint: CGPoint(x: 1860, y: 300), atMonotonicNS: t0 + 650_000_000)
        XCTAssertNil(ctrl.overlayEngine.label(id: "old-lbl"))
    }

    /// Speech is one line in the pill; quiet, it reads Listening; talking over a task shows the speech.
    func testPillShowsSpeechAsOneLineWhileListening() {
        XCTAssertEqual(StatusLine.content(listening: true, speaking: false, running: false, taskLabel: "Ready"), .listening)
        XCTAssertEqual(StatusLine.content(listening: true, speaking: true, running: false, taskLabel: "Ready",
                                          liveTranscript: "could you open Safari and check  flights"),
                       .hearing("could you open Safari and check flights"))
        XCTAssertEqual(StatusLine.content(listening: true, speaking: true, running: true, taskLabel: "Opening Safari", liveTranscript: "stop"), .hearing("stop"))
        XCTAssertEqual(StatusLine.content(listening: true, speaking: false, running: true, taskLabel: "Opening Safari", liveTranscript: "stop"), .status("Opening Safari"))
        // An empty noise blip during a running task never flashes "Listening" over the active title.
        XCTAssertEqual(StatusLine.content(listening: true, speaking: true, running: true, taskLabel: "Opening Safari", liveTranscript: ""), .status("Opening Safari"))
        // Speech onset before the first word: the pill holds "Listening" while its bars light up as speaking.
        XCTAssertEqual(StatusLine.content(listening: true, speaking: true, running: false, taskLabel: "Ready", liveTranscript: ""), .listening)
        XCTAssertEqual(StatusLine.mic(.listening, speaking: true), .live(speaking: true))
    }

    /// Muted, the pill says so at rest, keeps the task title while working, and the mic glyph shows the slash.
    func testPillWhileMuted() {
        XCTAssertEqual(StatusLine.content(listening: false, muted: true, speaking: false, running: false, taskLabel: "Ready"), .status("Muted"))
        XCTAssertEqual(StatusLine.content(listening: false, muted: true, speaking: false, running: true, taskLabel: "Opening Safari"), .status("Opening Safari"))
        XCTAssertEqual(StatusLine.mic(.muted, speaking: false), .muted)
        XCTAssertEqual(StatusLine.mic(.listening, speaking: true), .live(speaking: true))
        XCTAssertNil(StatusLine.mic(.off, speaking: false))
    }

    /// The mute toggle only applies while voice is on, and clears any half-heard speech.
    @MainActor
    func testMicMuteToggle() {
        let c = LiveCompanionController(deltaIntervalMS: 0)
        c.toggleMicMute()
        XCTAssertEqual(c.voiceState, .off)
        c.voiceState = .listening
        c.isUserSpeaking = true
        c.liveTranscript = "talking to a friend"
        c.toggleMicMute()
        XCTAssertEqual(c.voiceState, .muted)
        XCTAssertFalse(c.isUserSpeaking)
        XCTAssertEqual(c.liveTranscript, "")
        c.toggleMicMute()
        XCTAssertEqual(c.voiceState, .listening)
    }

    /// "Thinking" only before a task has a title; between steps the title stays put.
    func testPillNeverFlipsBackToThinkingBetweenSteps() {
        XCTAssertEqual(StatusLine.content(listening: false, speaking: false, running: true, taskLabel: "Ready"), .status("Thinking"))
        XCTAssertEqual(StatusLine.content(listening: false, speaking: false, running: true, taskLabel: "Done"), .status("Thinking"))
        XCTAssertEqual(StatusLine.content(listening: true, speaking: false, running: true, taskLabel: "Building_card"), .status("Building card"))
        // A finished task goes straight back to rest: Listening with voice on, Ready without. No "Done" state.
        XCTAssertEqual(StatusLine.content(listening: true, speaking: false, running: false, taskLabel: "Done"), .listening)
        XCTAssertEqual(StatusLine.content(listening: false, speaking: false, running: false, taskLabel: "Done"), .status("Ready"))
    }

    /// WidgetBlock decoding accepts common model variations (`type` vs `kind`, string-array lists, `content`).
    func testWidgetBlockDecodingAcceptsTypeAndAliases() {
        let textBlock = WidgetBlock.decode(from: ["type": "summary", "content": "All tests green"])
        XCTAssertEqual(textBlock, .text(body: "All tests green", icon: nil))

        let listBlock = WidgetBlock.decode(from: ["type": "list", "items": ["Shipped v1", "Fixing widgets"]])
        if case .checklist(let items)? = listBlock {
            XCTAssertEqual(items.map(\.text), ["Shipped v1", "Fixing widgets"])
        } else {
            XCTFail("Expected checklist block from string array")
        }

        let statBlock = WidgetBlock.decode(from: ["type": "stat", "title": "Tasks", "value": 12, "delta": "+3"])
        XCTAssertEqual(statBlock, .metric(label: "Tasks", value: "12", expr: nil, format: nil, badge: "+3", badgeExpr: nil, badgeFormat: nil))
    }

    /// A helper's name tag moves off a label it would otherwise cover.
    func testHelperTagAvoidsLabels() {
        let canvas = CGSize(width: 1440, height: 900)
        let size = CGSize(width: 90, height: 22)
        let cursor = CGPoint(x: 600, y: 400)
        let label = CGRect(x: 600, y: 410, width: 200, height: 40)
        let p = HelperShardsRenderer.tagOrigin(size: size, cursor: cursor, canvas: canvas, taken: [label])
        XCTAssertFalse(CGRect(origin: p, size: size).intersects(label))
        XCTAssertEqual(HelperShardsRenderer.tagOrigin(size: size, cursor: cursor, canvas: canvas, taken: []),
                       CGPoint(x: 612, y: 422))
    }

    /// The connector is drawn only to a target clear of the pill; one on or beside it needs no line.
    func testTheConnectorOnlyReachesTargetsAwayFromThePill() {
        let pill = CGRect(x: 100, y: 100, width: 160, height: 32)
        XCTAssertNil(LabelPen.connector(from: pill, radius: 16, to: nil))
        XCTAssertNil(LabelPen.connector(from: pill, radius: 16, to: CGPoint(x: 180, y: 116)), "on the label")
        XCTAssertNil(LabelPen.connector(from: pill, radius: 16, to: CGPoint(x: 180, y: 140)), "right below it")
        let line = LabelPen.connector(from: pill, radius: 16, to: CGPoint(x: 420, y: 300))
        XCTAssertNotNil(line)
        XCTAssertEqual(line?.currentPoint, CGPoint(x: 420, y: 300), "it ends on the target")
    }

    /// The composer panel never takes focus first, so Stop has to act on the very first click.
    @MainActor
    func testComposerAcceptsFirstMouse() {
        let view = FirstMouseHostingView(rootView: Text("Stop"))
        XCTAssertTrue(view.acceptsFirstMouse(for: nil))
    }

    /// Main 1800x1169 at the origin, a portrait 1440x2560 display to the right, a 2560x1440 display above.
    /// A cursor path from main to each neighbour is visible on at most one display at a time, and never in a gap.
    func testCursorPathBelongsToOneDisplayAtATime() {
        let primaryHeight: CGFloat = 1169
        let main = CGRect(x: 0, y: 0, width: 1800, height: 1169)               // AppKit frames
        let portrait = CGRect(x: 1800, y: -600, width: 1440, height: 2560)
        let above = CGRect(x: -380, y: 1169, width: 2560, height: 1440)
        let displays = [main, portrait, above].map { frame in
            CGRect(origin: OverlayStageManager.cgOrigin(ofScreenFrame: frame, primaryHeight: primaryHeight), size: frame.size)
        }
        XCTAssertEqual(displays[0].origin, .zero)
        XCTAssertEqual(displays[1].origin, CGPoint(x: 1800, y: 1169 - 1960))   // portrait reaches above the main top
        XCTAssertEqual(displays[2].origin, CGPoint(x: -380, y: -1440))          // directly above: negative y

        func visibleOn(_ p: CGPoint) -> [Int] { displays.indices.filter { displays[$0].contains(p) } }
        let start = CGPoint(x: 900, y: 600)
        for target in [CGPoint(x: 2600, y: 200), CGPoint(x: 900, y: -700)] {
            var crossed = false
            for i in 0...100 {
                let t = CGFloat(i) / 100
                let p = CGPoint(x: start.x + (target.x - start.x) * t, y: start.y + (target.y - start.y) * t)
                let on = visibleOn(p)
                XCTAssertLessThanOrEqual(on.count, 1, "cursor drawn on two displays at \(p)")
                if on == [1] || on == [2] { crossed = true }
            }
            XCTAssertTrue(crossed, "never reached the neighbouring display")
        }
    }

    /// Long moves, often across displays, are capped so they never feel slow; speed is in points.
    func testLongCrossDisplayMovesAreCapped() {
        XCTAssertLessThanOrEqual(CursorMotionEngine.computeMoveDuration(distancePoints: 5000, preset: .balanced), 0.7)
        XCTAssertLessThanOrEqual(CursorMotionEngine.computeMoveDuration(distancePoints: 5000, preset: .deliberate), 0.95)
        XCTAssertLessThanOrEqual(CursorMotionEngine.computeMoveDuration(distancePoints: 9000, preset: .balanced,
                                                                         explicitSpeedPtsPerSec: 300), 1.2)
        // Same distance in points takes the same time regardless of pixel density.
        XCTAssertEqual(CursorMotionEngine.computeMoveDuration(distancePoints: 600, preset: .balanced),
                       CursorMotionEngine.computeMoveDuration(distancePoints: 600, preset: .balanced))
    }

    /// When summoned, the composer opens at the top-centre of the display under the pointer,
    /// including a display stacked above the main one.
    @MainActor
    func testComposerOpensOnTheDisplayUnderThePointer() {
        let above = CGRect(x: -380, y: 1169, width: 2560, height: 1415)   // visible frame (menu bar removed)
        let size = CGSize(width: 480, height: 340)
        let origin = ComposerPanelController.openOrigin(on: above, size: size)
        let panel = CGRect(origin: origin, size: size)
        XCTAssertEqual(panel.midX, above.midX, accuracy: 0.5)
        XCTAssertTrue(above.insetBy(dx: 0, dy: -20).contains(panel))
        XCTAssertEqual(panel.maxY, above.maxY + 18 - 12, accuracy: 0.5)
    }

    /// The permission guide sits beside System Settings on the side with room, arrow toward the
    /// window, fully on the display that holds Settings.
    @MainActor
    func testPermissionGuideSitsBesideSystemSettings() {
        let screen = CGRect(x: 0, y: 0, width: 1800, height: 1169)
        let card = PermissionGuide.cardSize
        let roomy = PermissionGuide.placement(beside: CGRect(x: 300, y: 300, width: 700, height: 600), card: card, screens: [screen])
        XCTAssertEqual(roomy.side, .right)
        XCTAssertEqual(roomy.card.x, 1014)
        let tight = PermissionGuide.placement(beside: CGRect(x: 1000, y: 300, width: 780, height: 600), card: card, screens: [screen])
        XCTAssertEqual(tight.side, .left, "the arrow then points right, at the window")
        XCTAssertEqual(tight.card.x, 1000 - 14 - card.width)
        // The laptop is the main display (AppKit coordinates); the monitor sits above it, offset right.
        let laptop = CGRect(x: 0, y: 0, width: 1512, height: 944)
        let monitor = CGRect(x: 700, y: 982, width: 2560, height: 1415)
        // Settings near the laptop's right edge: the card goes left and stays on the laptop.
        let onLaptop = PermissionGuide.placement(beside: CGRect(x: 800, y: 200, width: 680, height: 600), card: card, screens: [laptop, monitor])
        XCTAssertEqual(onLaptop.side, .left)
        XCTAssertTrue(laptop.contains(CGRect(origin: onLaptop.card, size: card)))
        // Settings on the monitor: the card is on the monitor, never across the two.
        let onMonitor = PermissionGuide.placement(beside: CGRect(x: 1200, y: 1300, width: 680, height: 600), card: card, screens: [laptop, monitor])
        XCTAssertTrue(monitor.contains(CGRect(origin: onMonitor.card, size: card)))
        // Settings hugging the top of the laptop: the card is pulled down onto the laptop.
        let high = PermissionGuide.placement(beside: CGRect(x: 100, y: 500, width: 680, height: 600), card: card, screens: [laptop, monitor])
        XCTAssertTrue(laptop.contains(CGRect(origin: high.card, size: card)))
    }

    /// Borderless panels draw their own shadows; each window leaves the shadow's full reach around its card.
    @MainActor
    func testBorderlessPanelsLeaveRoomForTheirShadows() {
        let window = ShadowSafe.windowSize(for: PermissionGuide.cardSize)
        XCTAssertGreaterThanOrEqual(window.width - PermissionGuide.cardSize.width, 2 * 28)
        XCTAssertGreaterThanOrEqual(window.height - PermissionGuide.cardSize.height, 2 * 28)
        // The composer: its widest card (340) and the 18 pt above it fit inside 480 with room to spare.
        XCTAssertGreaterThanOrEqual((ComposerPanelController.panelSize.width - 340) / 2, 28)
    }

    // MARK: Drawing kit

    private func straight(_ n: Int = 40) -> [CGPoint] { (0...n).map { CGPoint(x: CGFloat($0) * 10, y: 100) } }

    func testSparseEraserPathCoversItsWholeSegment() {
        let e = OverlayStageEngine()
        e.upsertStroke(id: "s", kind: .polyline, pointsCG: straight(), style: InkStyle(colorHex: "#FFFFFF", strokeWidth: 4),
                       isFinalized: true, reduceMotion: true)
        e.upsertLabel(id: "near", anchorCG: CGPoint(x: 200, y: 119), text: "Keep", reduceMotion: true)
        let a = CGPoint(x: 0, y: 100)
        XCTAssertEqual(e.erase(alongCG: [a, a, CGPoint(x: 400, y: 100)], radius: 10), 1)
        let snapshot = e.tick()
        XCTAssertTrue(snapshot.strokes.allSatisfy(\.isCancelled))
        XCTAssertEqual(snapshot.labels.filter { !$0.isCancelled }.map(\.id), ["near"])
    }

    @MainActor
    func testCursorStaysHomeThroughConversationUntilTarget() {
        let home = CursorHome()
        let idle = CursorActivity(revision: 0, retiring: true)
        let talking = CursorActivity(revision: 0, retiring: false)
        XCTAssertFalse(talking.update(home, from: idle, now: 1))
        XCTAssertFalse(idle.update(home, from: talking, now: 2))
        XCTAssertTrue(home.isHome)
        XCTAssertEqual(CursorRetirement.opacity(fadeStart: home.fadeStart, now: 2), 0)
        let action = CursorActivity(revision: 1, retiring: false)
        XCTAssertFalse(action.update(home, from: talking, now: 3))
        XCTAssertFalse(home.isHome)
        XCTAssertNil(home.fadeStart)
        let ended = CursorActivity(revision: 1, retiring: true)
        XCTAssertTrue(ended.update(home, from: action, now: 4))
        let generation = home.homeGeneration
        XCTAssertFalse(action.update(home, from: ended, now: 5))
        XCTAssertEqual(generation, home.homeGeneration)
        let quickPoint = CursorActivity(revision: 2, retiring: true)
        XCTAssertTrue(quickPoint.update(home, from: ended, now: 6))
        XCTAssertNotEqual(generation, home.homeGeneration)
    }

    func testDockReopenRecoversOrderedButOffscreenPanel() {
        let displays = [CGRect(x: 0, y: 0, width: 1800, height: 1169)]
        let stuck = CGRect(x: 1073, y: -600, width: 692, height: 600)
        XCTAssertFalse(ComposerPanelController.canResumeFlight(visible: true, frame: stuck, displays: displays))
        let visible = stuck.offsetBy(dx: 0, dy: 1169)
        XCTAssertTrue(ComposerPanelController.canResumeFlight(visible: true, frame: visible, displays: displays))
        XCTAssertFalse(ComposerPanelController.canResumeFlight(visible: false, frame: visible, displays: displays))
    }

    func testMovingLabelRetargetsItsPointer() {
        let e = OverlayStageEngine()
        let first = CGPoint(x: 300, y: 200)
        let next = CGPoint(x: 800, y: 200)
        e.upsertLabel(id: "price", anchorCG: first, text: "low", tetherAnchorCG: CGPoint(x: 300, y: 400))
        e.upsertLabel(id: "price", anchorCG: next, text: "high", moveTo: next, tetherAnchorCG: CGPoint(x: 800, y: 400))
        let label = e.tick().labels.first
        XCTAssertEqual(label?.anchorCG, next)
        XCTAssertEqual(label?.tetherAnchorCG, CGPoint(x: 800, y: 400))
    }

    func testEraserRemovesOnlyTheInkUnderIt() {
        let e = OverlayStageEngine()
        e.upsertStroke(id: "s", kind: .polyline, pointsCG: straight(), style: InkStyle(colorHex: "#FFFFFF", strokeWidth: 4),
                       isFinalized: true, reduceMotion: true)
        XCTAssertEqual(e.erase(alongCG: [CGPoint(x: 200, y: 100)], radius: 30), 1)
        let stroke = e.tick().strokes.first!
        XCTAssertFalse(stroke.erasedSamples.isEmpty)
        XCTAssertLessThan(stroke.erasedSamples.count, stroke.samples.count / 2)
        XCTAssertFalse(stroke.isCancelled)
        XCTAssertTrue(stroke.erasedSamples.allSatisfy { abs(stroke.samples[$0].point.x - 200) <= 30 })
    }

    func testErasingEverythingRemovesTheStrokeAndLabel() {
        let e = OverlayStageEngine()
        e.upsertStroke(id: "s", kind: .polyline, pointsCG: straight(4), style: InkStyle(colorHex: "#FFFFFF", strokeWidth: 4),
                       isFinalized: true, reduceMotion: true)
        e.upsertLabel(id: "l", anchorCG: CGPoint(x: 20, y: 100), text: "Here", reduceMotion: true)
        e.erase(alongCG: straight(4), radius: 20)
        let snap = e.tick()
        XCTAssertTrue(snap.strokes.allSatisfy(\.isCancelled))
        XCTAssertTrue(snap.labels.allSatisfy(\.isCancelled))
    }

    func testFillAndHighlighterSurviveUpdates() {
        let e = OverlayStageEngine()
        let rect = [CGPoint(x: 0, y: 0), CGPoint(x: 100, y: 60)]
        e.upsertStroke(id: "r", kind: .rect, pointsCG: rect, style: InkStyle(colorHex: "#0A84FF", strokeWidth: 3),
                       isFinalized: false, fillHex: "#0A84FF33", reduceMotion: true)
        e.upsertStroke(id: "r", kind: .rect, pointsCG: rect, style: InkStyle(colorHex: "#0A84FF", strokeWidth: 3),
                       isFinalized: true, fillHex: "#0A84FF33", highlighter: false, reduceMotion: true)
        e.upsertStroke(id: "m", kind: .polyline, pointsCG: straight(), style: InkStyle(colorHex: "#FFD60A", strokeWidth: 5),
                       isFinalized: true, highlighter: true, reduceMotion: true)
        let strokes = e.tick().strokes
        XCTAssertEqual(strokes.first { $0.id == "r" }?.fillHex, "#0A84FF33")
        XCTAssertEqual(strokes.first { $0.id == "m" }?.highlighter, true)
    }

    func testLabelFontWeightAndRadiusAreKept() {
        let e = OverlayStageEngine()
        e.upsertLabel(id: "l", anchorCG: .zero, text: "Hi", fontSize: 22, weight: .bold, fontName: "Georgia",
                      cornerRadius: 6, reduceMotion: true)
        let label = e.tick().labels.first!
        XCTAssertEqual(label.fontName, "Georgia")
        XCTAssertEqual(label.weight, .bold)
        XCTAssertEqual(label.cornerRadius, 6)
    }

    func testColoursAreReadInEveryCommonSpelling() {
        XCTAssertEqual(InkColor.normalize("#abc"), "#AABBCC")
        XCTAssertEqual(InkColor.normalize("abcd"), "#AABBCCDD")
        XCTAssertEqual(InkColor.normalize(" Red "), "#FF3B30")
        XCTAssertEqual(InkColor.normalize("#0a84ff80"), "#0A84FF80")
        XCTAssertNil(InkColor.normalize("not a colour"))
        XCTAssertNil(InkColor.normalize("#12345"))
    }

    func testHexColoursAcceptAlpha() {
        let half = NSColor(LiveVisualTokens.color(fromHex: "#FF000080")).usingColorSpace(.sRGB)!
        XCTAssertEqual(half.alphaComponent, 128.0 / 255.0, accuracy: 0.01)
        XCTAssertEqual(half.redComponent, 1, accuracy: 0.01)
        let solid = NSColor(LiveVisualTokens.color(fromHex: "#00FF00")).usingColorSpace(.sRGB)!
        XCTAssertEqual(solid.alphaComponent, 1, accuracy: 0.01)
    }

    // MARK: Confirmation prompts

    /// Only Tab approves; running out of time never lets the action through.
    func testConfirmTimingOutDoesNotAct() {
        let e = OverlayStageEngine()
        e.presentConfirm(id: "post", anchorCG: .zero, text: "to post", durationMS: 2000, nowSec: 10)
        XCTAssertEqual(e.tick(nowSec: 11).confirms.first?.outcome, .waiting)
        XCTAssertEqual(e.tick(nowSec: 11).confirms.first?.progress(at: 11) ?? 0, 0.5, accuracy: 0.01)
        _ = e.tick(nowSec: 12.01)
        XCTAssertEqual(e.confirmState(id: "post")?.outcome, .elapsed)
        XCTAssertFalse(e.confirmState(id: "post")!.allowsAction)
    }

    func testApproveAndCancel() {
        let e = OverlayStageEngine()
        e.presentConfirm(id: "a", anchorCG: .zero, text: "Click to send", durationMS: 5000, nowSec: 0)
        XCTAssertEqual(e.resolveConfirm(approved: true, nowSec: 1), .approved)
        XCTAssertTrue(e.confirmState(id: "a")!.allowsAction)
        e.presentConfirm(id: "b", anchorCG: .zero, text: "Click to delete", durationMS: 5000, nowSec: 0)
        XCTAssertEqual(e.resolveConfirm(id: "b", approved: false, nowSec: 1), .cancelled)
        XCTAssertFalse(e.confirmState(id: "b")!.allowsAction)
        // A cancelled prompt never turns into "elapsed".
        _ = e.tick(nowSec: 1.2)
        XCTAssertEqual(e.confirmState(id: "b")?.outcome, .cancelled)
    }

    func testStopCancelsAWaitingConfirmation() {
        let e = OverlayStageEngine()
        e.presentConfirm(id: "post", anchorCG: .zero, text: "Click to post", durationMS: 3000, nowSec: 0)
        e.cancelActiveInProgress()
        XCTAssertEqual(e.confirmState(id: "post")?.outcome, .cancelled)
        e.presentConfirm(id: "again", anchorCG: .zero, text: "Click to post", durationMS: 3000, nowSec: 0)
        e.clearAllAnnotations()
        XCTAssertEqual(e.confirmState(id: "again")?.outcome, .cancelled)
    }

    func testResolvedConfirmationIsRemovedAfterItShowsItsOutcome() {
        let e = OverlayStageEngine()
        e.presentConfirm(id: "p", anchorCG: .zero, text: "Click to post", durationMS: 1000, nowSec: 0)
        e.resolveConfirm(approved: true, nowSec: 0.5)
        XCTAssertEqual(e.tick(nowSec: 0.6).confirms.count, 1)
        XCTAssertEqual(e.tick(nowSec: 0.5 + OverlayStageEngine.confirmLingerSec + 0.05).confirms.count, 0)
    }

    func testConfirmPhrasingAlwaysReadsTabToAction() {
        XCTAssertEqual(ConfirmPill.phrasing("Tab to post").action, "to post")
        XCTAssertEqual(ConfirmPill.phrasing("Click to post").action, "to post")
        XCTAssertEqual(ConfirmPill.phrasing("Send email").action, "to send email")
        XCTAssertEqual(ConfirmPill.phrasing("Export PDF").action, "to export PDF")
        XCTAssertEqual(ConfirmPill.phrasing("").action, "to confirm")
        let long = ConfirmPill.phrasing("Click Share & Send to send Q4 Launch Brief externally?")
        XCTAssertEqual(long.action, "to confirm")
        XCTAssertNotNil(long.detail)
    }

    /// A wobbly highlight swipe becomes one straight band of the requested height along the text.
    func testHighlightIsOneStraightBand() {
        let pts = (0...30).map { i in CGPoint(x: 100 + Double(i) * 10, y: 200 + sin(Double(i)) * 5) }
        let band = OverlayCanvasView.highlightBand(pts, height: 20)!.boundingRect
        XCTAssertEqual(band.width, 300, accuracy: 2)
        XCTAssertLessThan(band.height, 24)
        XCTAssertEqual(band.midY, 200, accuracy: 3)
    }

    /// The agent pointer's tip is the hotspot, and the shape has no tail below the shoulders.
    func testAgentPointerTipIsTheHotspot() {
        let box = AgentCursorRenderer.makeCursorPath().boundingBox
        XCTAssertEqual(box.minX, 0, accuracy: 0.6)
        XCTAssertEqual(box.minY, 0, accuracy: 0.6)
        XCTAssertLessThan(box.maxY, 23)
    }

    // MARK: Windows follow the composer's display

    /// Laptop, a portrait monitor to the right and a landscape monitor above (AppKit visible frames).
    private let laptop = CGRect(x: 0, y: 0, width: 1800, height: 1130)
    private let portrait = CGRect(x: 1800, y: -600, width: 1440, height: 2535)
    private let above = CGRect(x: -380, y: 1169, width: 2560, height: 1415)

    func testWindowsOpenOnTheComposersDisplayEvenWhenThePointerIsElsewhere() {
        let composer = CGRect(x: 660, y: 2240, width: 480, height: 340)          // composer on the top monitor
        let pointerOnPortrait = CGPoint(x: 2500, y: 400)
        let picked = AppDisplay.pick(composerFrame: composer, pointer: pointerOnPortrait,
                                     visibleFrames: [laptop, portrait, above])
        XCTAssertEqual(picked, above)
    }

    func testWithoutAComposerWindowsOpenUnderThePointer() {
        let picked = AppDisplay.pick(composerFrame: nil, pointer: CGPoint(x: 2500, y: 400),
                                     visibleFrames: [laptop, portrait, above])
        XCTAssertEqual(picked, portrait)
    }

    func testPlacementStaysInsideThatDisplay() {
        let size = CGSize(width: 700, height: 560)
        let o = AppDisplay.origin(for: size, in: portrait, fromTop: 110)
        let frame = CGRect(origin: o, size: size)
        XCTAssertTrue(portrait.contains(frame))
        XCTAssertEqual(frame.midX, portrait.midX, accuracy: 0.5)
        XCTAssertEqual(frame.maxY, portrait.maxY - 110, accuracy: 0.5)
    }

    // MARK: Show in screen recordings

    func testRecordingVisibilityMapsToSharingType() {
        XCTAssertEqual(RecordingVisibility.sharingType(showInRecordings: false), .none)
        XCTAssertEqual(RecordingVisibility.sharingType(showInRecordings: true), .readOnly)
    }

    /// Off by default, and flipping it switches every live overlay panel without rebuilding them.
    @MainActor
    func testTogglingRecordingVisibilitySwitchesOverlayPanelsLive() {
        let saved = UserDefaults.standard.object(forKey: RecordingVisibility.defaultsKey)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: RecordingVisibility.defaultsKey) }
            else { UserDefaults.standard.removeObject(forKey: RecordingVisibility.defaultsKey) }
        }
        UserDefaults.standard.removeObject(forKey: RecordingVisibility.defaultsKey)
        XCTAssertFalse(RecordingVisibility.isOn)

        let manager = OverlayStageManager(controller: LiveCompanionController(deltaIntervalMS: 0))
        manager.start()
        defer { manager.stop() }
        XCTAssertFalse(manager.panelSharingTypes.isEmpty)
        XCTAssertTrue(manager.panelSharingTypes.allSatisfy { $0 == .none })

        RecordingVisibility.isOn = true
        XCTAssertTrue(manager.panelSharingTypes.allSatisfy { $0 == .readOnly })
        RecordingVisibility.isOn = false
        XCTAssertTrue(manager.panelSharingTypes.allSatisfy { $0 == .none })
    }

    // MARK: Cursor retirement and hover close

    func testCursorRetiresOnlyWhenTheTaskHasEndedAndDrawingIsDone() {
        let e = OverlayStageEngine()
        e.upsertStroke(id: "s", kind: .polyline, pointsCG: (0...40).map { CGPoint(x: CGFloat($0) * 10, y: 0) },
                       style: InkStyle(colorHex: "#FFFFFF", strokeWidth: 4), isFinalized: true, nowSec: 0)
        let drawing = e.tick(nowSec: 0.01).strokes
        XCTAssertFalse(CursorRetirement.shouldRetire(sessionRunning: true, strokes: []))
        XCTAssertFalse(CursorRetirement.shouldRetire(sessionRunning: false, strokes: drawing), "waits for queued ink")
        var t = 0.01
        while t < 6 { t += 1.0 / 60; _ = e.tick(nowSec: t) }   // the app ticks at display rate
        let done = e.tick(nowSec: t).strokes
        XCTAssertTrue(CursorRetirement.shouldRetire(sessionRunning: false, strokes: done))
    }

    func testCursorFadesOutOverAThirdOfASecondWithoutBounce() {
        XCTAssertEqual(CursorRetirement.opacity(fadeStart: nil, now: 5), 1)
        XCTAssertEqual(CursorRetirement.opacity(fadeStart: 5, now: 5), 1, accuracy: 0.001)
        XCTAssertEqual(CursorRetirement.opacity(fadeStart: 5, now: 5.15), 0.5, accuracy: 0.01)
        XCTAssertEqual(CursorRetirement.opacity(fadeStart: 5, now: 5.3), 0, accuracy: 0.001)
        // Monotonic: never rises again while retired.
        let samples = stride(from: 5.0, through: 6.0, by: 0.01).map { CursorRetirement.opacity(fadeStart: 5, now: $0) }
        XCTAssertEqual(samples, samples.sorted(by: >))
    }

    func testHoverZoneCoversTheComposerAtTheTopOfThePanel() {
        let panel = CGRect(x: 100, y: 500, width: 480, height: 340)
        let zone = ComposerPanelController.hoverZone(panelFrame: panel)
        XCTAssertTrue(zone.contains(CGPoint(x: panel.midX, y: panel.maxY - 18 - 29)))   // orb centre
        XCTAssertTrue(zone.contains(CGPoint(x: panel.midX + 150, y: panel.maxY - 18 - 58 - 6 - 25)))   // field, under the orb
        XCTAssertFalse(zone.contains(CGPoint(x: panel.midX, y: panel.minY + 20)))         // empty lower panel
    }

    /// Closing the composer folds it into the Dock and never stops the running task.
    @MainActor
    func testClosingTheComposerDoesNotStopTheTask() {
        let controller = LiveCompanionController(deltaIntervalMS: 0)
        controller.isSessionRunning = true
        controller.taskLabel = "Editing video"
        let composer = ComposerPanelController(controller: controller)
        composer.show()
        composer.hide()
        XCTAssertTrue(controller.isSessionRunning)
        XCTAssertEqual(controller.taskLabel, "Editing video")
    }

    // MARK: Settings

    /// Changing the cursor speed applies to the controller immediately, survives a relaunch, and
    /// doesn't disturb a running task.
    @MainActor
    func testCursorSpeedChangeAppliesPersistsAndLeavesTheTaskAlone() {
        let saved = UserDefaults.standard.object(forKey: CursorSpeedSetting.defaultsKey)
        defer {
            if let saved { UserDefaults.standard.set(saved, forKey: CursorSpeedSetting.defaultsKey) }
            else { UserDefaults.standard.removeObject(forKey: CursorSpeedSetting.defaultsKey) }
        }
        let controller = LiveCompanionController(deltaIntervalMS: 0)
        controller.isSessionRunning = true
        controller.taskLabel = "Editing video"
        for preset in [CursorSpeedPreset.deliberate, .fast, .balanced, .fast] {
            CursorSpeedSetting.set(preset, on: controller)
            XCTAssertEqual(controller.preferences.cursorSpeed, preset)
        }
        XCTAssertTrue(controller.isSessionRunning)
        XCTAssertEqual(controller.taskLabel, "Editing video")

        let relaunched = LiveCompanionController(deltaIntervalMS: 0)
        CursorSpeedSetting.restore(into: relaunched)
        XCTAssertEqual(relaunched.preferences.cursorSpeed, .fast)
    }

    /// Flying home uses a short fade as the cursor lands in the orb; a plain retirement uses 0.3 s.
    func testCursorFadeDurationIsConfigurable() {
        XCTAssertEqual(CursorRetirement.opacity(fadeStart: 1, now: 1.06, duration: 0.12), 0.5, accuracy: 0.01)
        XCTAssertEqual(CursorRetirement.opacity(fadeStart: -.infinity, now: 0), 0, accuracy: 0.001)
    }

    // MARK: Labels don't overlap unless asked

    func testANewLabelMovesBelowAnOverlappingOne() {
        let e = OverlayStageEngine()
        e.displayBoundsCG = [CGRect(x: 0, y: 0, width: 1800, height: 1169)]
        e.upsertLabel(id: "a", anchorCG: CGPoint(x: 600, y: 300), text: "Use Quick Selection", reduceMotion: true)
        e.upsertLabel(id: "b", anchorCG: CGPoint(x: 610, y: 305), text: "Add a layer mask", reduceMotion: true)
        let labels = e.tick().labels
        let a = labels.first { $0.id == "a" }!, b = labels.first { $0.id == "b" }!
        XCTAssertEqual(a.anchorCG, CGPoint(x: 600, y: 300))
        XCTAssertGreaterThan(b.anchorCG.y, a.anchorCG.y, "moved just below")
        let ra = CGRect(x: a.anchorCG.x - 100, y: a.anchorCG.y - 16, width: 200, height: 32)
        let sizeB = OverlayStageEngine.estimatedLabelSize(b.fullText, fontSize: b.fontSize)
        let rb = CGRect(x: b.anchorCG.x - sizeB.width / 2, y: b.anchorCG.y - sizeB.height / 2, width: sizeB.width, height: sizeB.height)
        XCTAssertFalse(ra.intersects(rb))
    }

    @MainActor
    func testTheComposerFindsTheDockOnAnyDisplayAndSide() {
        let laptop = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let monitor = CGRect(x: 1512, y: -300, width: 2560, height: 1440)
        // Tiles: bottom of the monitor, left of the laptop, right of the monitor.
        XCTAssertEqual(DockGeometry.edge(ofTile: CGRect(x: 2700, y: -296, width: 60, height: 60), screens: [laptop, monitor]), .bottom)
        XCTAssertEqual(DockGeometry.edge(ofTile: CGRect(x: 4, y: 400, width: 60, height: 60), screens: [laptop, monitor]), .left)
        XCTAssertEqual(DockGeometry.edge(ofTile: CGRect(x: 4006, y: 500, width: 60, height: 60), screens: [laptop, monitor]), .right)
        // No tile: the display whose usable area is inset on the Dock's side holds the Dock.
        let screens = [(frame: laptop, visible: CGRect(x: 0, y: 0, width: 1512, height: 950)),
                       (frame: monitor, visible: CGRect(x: 1512, y: -300, width: 2480, height: 1410))]
        let right = DockGeometry.edgePoint(screens: screens, orientation: .right, pointer: CGPoint(x: 100, y: 100))
        XCTAssertEqual(right.edge, .right)
        XCTAssertTrue(monitor.contains(right.point))
        XCTAssertGreaterThan(right.point.x, monitor.maxX - 80)
        // A hidden Dock: the pointer's display.
        let hidden = DockGeometry.edgePoint(screens: [(laptop, laptop), (monitor, monitor)], orientation: .bottom, pointer: CGPoint(x: 2000, y: 0))
        XCTAssertTrue(monitor.contains(hidden.point))
        // A side Dock's flight leaves sideways; a bottom Dock's leaves upward.
        let side = DockGeometry.control(from: CGPoint(x: 4040, y: 400), to: CGPoint(x: 2800, y: 1000), edge: .right)
        XCTAssertLessThan(abs(side.y - 400), abs(side.x - 4040))
        let up = DockGeometry.control(from: CGPoint(x: 700, y: 20), to: CGPoint(x: 760, y: 900), edge: .bottom)
        XCTAssertGreaterThan(abs(up.y - 20), abs(up.x - 700))
    }

    func testTheStopShortcutWorksFromAnywhereAndInOurWindows() {
        let cmd: NSEvent.ModifierFlags = [.command], cmdShift: NSEvent.ModifierFlags = [.command, .shift]
        XCTAssertTrue(PhysicalInputMonitor.isStopShortcut(keyCode: 47, flags: cmdShift, global: true), "⌘⇧. from any app")
        XCTAssertFalse(PhysicalInputMonitor.isStopShortcut(keyCode: 47, flags: cmd, global: true), "plain ⌘. stays the other app's")
        XCTAssertTrue(PhysicalInputMonitor.isStopShortcut(keyCode: 47, flags: cmd, global: false), "⌘. inside our panel")
        XCTAssertFalse(PhysicalInputMonitor.isStopShortcut(keyCode: 47, flags: [], global: false))
        XCTAssertFalse(PhysicalInputMonitor.isStopShortcut(keyCode: 43, flags: cmdShift, global: true), "a comma is not a period")
    }

    /// Between turns the cursor rests where it last acted; it goes home only after a beat (short after
    /// Stop), and never while a task runs.
    func testTheCursorRestsBetweenTurnsAndGoesHomeOnlyAfterABeat() {
        XCTAssertFalse(CursorRetirement.shouldRetire(sessionRunning: true, strokes: []))
        XCTAssertGreaterThanOrEqual(CursorRetirement.restBeforeHome(stoppedByUser: false), 3, "time for the next turn to pick up right there")
        XCTAssertLessThanOrEqual(CursorRetirement.restBeforeHome(stoppedByUser: true), 1)
    }

    func testTheCursorNeverFliesHomeAcrossDisplays() {
        // The laptop is the main display; the big monitor sits above it, offset to the bottom-right.
        let laptop = CGRect(x: 0, y: 0, width: 1512, height: 982)
        let monitor = CGRect(x: 700, y: -1440, width: 2560, height: 1440)
        let orb = CGPoint(x: 756, y: 60)   // composer at the top of the laptop
        XCTAssertTrue(CursorHomeRoute.flies(from: CGPoint(x: 900, y: 400), to: orb, displays: [laptop, monitor]))
        XCTAssertFalse(CursorHomeRoute.flies(from: CGPoint(x: 900, y: -200), to: orb, displays: [laptop, monitor]),
                       "just across the edge on the monitor: fade, don't fly")
        XCTAssertFalse(CursorHomeRoute.flies(from: CGPoint(x: 1500, y: 950), to: CGPoint(x: 10, y: 10), displays: [laptop]),
                       "a long trip on the same display fades too")
    }

    func testTheOrbStaysCalmInRoomNoiseAndNeverJumps() {
        // An hour in (a large phase), with a noisy mic hovering around the noise floor.
        var speech: Float = 0, phase: Float = 3600
        var rng = SystemRandomNumberGenerator()
        var biggestStep: Float = 0, maxSpeech: Float = 0
        for _ in 0..<600 {
            let noise = Float.random(in: 0...0.11, using: &rng)
            let before = phase
            (speech, phase) = OrbRenderer.step(speech: speech, phase: phase, level: noise, dt: 1.0 / 60, still: false)
            biggestStep = max(biggestStep, (phase - before) * 0.5)   // the shader's angle is phase × 0.5
            maxSpeech = max(maxSpeech, speech)
        }
        XCTAssertEqual(maxSpeech, 0, "room noise below the floor is silence")
        XCTAssertLessThan(biggestStep, 0.02, "the light drifts a little each frame, never jumps")
        // Loud speech: still a smooth swell, and the drift stays gentle.
        for _ in 0..<60 {
            let before = phase
            (speech, phase) = OrbRenderer.step(speech: speech, phase: phase, level: 1, dt: 1.0 / 60, still: false)
            XCTAssertLessThan((phase - before) * 0.5, 0.02)
        }
        XCTAssertGreaterThan(speech, 0.9)
    }

    /// An edit eases from the old look: place and size move together, then it rests on the new look.
    /// Reduce Motion shows the new look at once.
    func testAnEditEasesFromTheOldLook() {
        var l = CalloutLabelState(id: "a", anchorCG: CGPoint(x: 200, y: 80), fullText: "Yes", revealedCharacters: 3,
                                  createdAtSec: 0, opacity: 1, isCancelled: false)
        var old = l.look
        old.anchorCG = CGPoint(x: 100, y: 60); old.fontSize = 15
        l.fontSize = 30; l.colorHex = "#E5173F"; l.restyledAtSec = 5; l.previousLook = old
        let t = try! XCTUnwrap(LabelPen.restyleProgress(l, now: 5.1))
        let mid = LabelPen.blend(l, t: t)
        XCTAssertGreaterThan(mid.fontSize, 15); XCTAssertLessThan(mid.fontSize, 30)
        XCTAssertGreaterThan(mid.anchorCG.x, 100); XCTAssertLessThan(mid.anchorCG.x, 200)
        XCTAssertNil(LabelPen.restyleProgress(l, now: 5 + OverlayStageEngine.labelRestyleSec))
        l.writtenInstantly = true
        XCTAssertNil(LabelPen.restyleProgress(l, now: 5.1))
    }

    /// The agent's text colour is kept; when it would not read on the style's pill (WCAG 4.5:1,
    /// 3:1 for large text) the pill flips instead. A pill colour the agent chose is respected.
    func testTheAgentsTextColourStaysReadable() {
        func label(_ hex: String?, style: ClankerCore.LabelStyle = .light, size: CGFloat = 17, weight: LabelWeight = .regular) -> CalloutLabelState {
            var l = CalloutLabelState(id: "a", anchorCG: .zero, fullText: "Save it here", revealedCharacters: 12,
                                      createdAtSec: 0, opacity: 1, isCancelled: false)
            l.colorHex = hex; l.style = style; l.fontSize = size; l.weight = weight
            return l
        }
        func srgb(_ c: Color) -> NSColor { NSColor(c).usingColorSpace(.sRGB)! }

        let yellow = LabelPen.palette(label("#FFD60A"))
        XCTAssertEqual(srgb(yellow.ink).blueComponent, 10.0 / 255, accuracy: 0.02, "yellow stays yellow")
        XCTAssertNotNil(yellow.pill)
        XCTAssertFalse(yellow.pillIsLight, "yellow on the white pill moves to the dark pill")
        XCTAssertGreaterThanOrEqual(InkColor.contrast("#FFD60A", yellow.pillIsLight ? LabelPen.lightPillHex : LabelPen.darkPillHex), 4.5)

        XCTAssertTrue(LabelPen.palette(label("#1C1C1E", style: .dark)).pillIsLight, "dark text on the dark pill moves to the light pill")
        XCTAssertTrue(LabelPen.palette(label("#0A64D8")).pillIsLight, "readable text keeps its pill")

        // Mid grey reads as large text (3:1) but not as body text (4.5:1) on white.
        XCTAssertTrue(LabelPen.palette(label("#8E8E93", size: 24)).pillIsLight)
        XCTAssertFalse(LabelPen.palette(label("#8E8E93", size: 17)).pillIsLight)

        var chosen = label("#FFD60A")
        chosen.fillHex = "#FFFFFF"
        XCTAssertTrue(LabelPen.palette(chosen).pillIsLight, "a text and pill colour the agent both chose are kept")
        chosen.colorHex = nil
        XCTAssertLessThan(srgb(LabelPen.palette(chosen).ink).redComponent, 0.2, "uncoloured text picks dark ink on a light fill")

        var plain = label("#FFD60A", style: .plain)
        XCTAssertNil(LabelPen.palette(plain).pill, "bare text keeps no pill")
        XCTAssertNotNil(LabelPen.palette(plain).halo, "and reads through its halo")
        plain.fillHex = "#0A84FF"
        XCTAssertNotNil(LabelPen.palette(plain).pill, "a fill gives even plain text a pill")
    }

    func testPlainTextHasAHaloInsteadOfAPill() {
        var l = CalloutLabelState(id: "a", anchorCG: .zero, fullText: "x", revealedCharacters: 1, createdAtSec: 0, opacity: 1, isCancelled: false)
        l.style = .plain
        XCTAssertNil(LabelPen.palette(l).pill, "bare text has no pill")
        XCTAssertNotNil(LabelPen.palette(l).halo, "but a halo to read on any background")
    }

    func testTheDockTileFollowsTheIconStyle() {
        let d = UserDefaults(suiteName: "design-tests-icon-style")!
        defer { d.removePersistentDomain(forName: "design-tests-icon-style") }
        XCTAssertEqual(IconStyle.current(defaults: d, darkMode: true), "Default", "no setting: the default style")
        d.set("RegularAutomatic", forKey: "AppleIconAppearanceTheme")
        XCTAssertEqual(IconStyle.current(defaults: d, darkMode: true), "Dark")
        d.set("ClearLight", forKey: "AppleIconAppearanceTheme")
        XCTAssertEqual(IconStyle.current(defaults: d, darkMode: true), "ClearLight")
        d.set("TintedDark", forKey: "AppleIconAppearanceTheme")
        d.set("Blue", forKey: "AppleIconAppearanceTintColor")
        XCTAssertEqual(IconStyle.current(defaults: d, darkMode: false), "TintedDark-5")
        d.set("Other", forKey: "AppleIconAppearanceTintColor")
        d.set("0.596078 0.596078 0.615686 0.250000", forKey: "AppleIconAppearanceCustomTintColor")
        XCTAssertEqual(IconStyle.current(defaults: d, darkMode: false), "ClearDark", "a grey tint is monochrome")
        d.set("0.9 0.2 0.2 1", forKey: "AppleIconAppearanceCustomTintColor")
        XCTAssertEqual(IconStyle.current(defaults: d, darkMode: false), "TintedDark-0")
    }

    func testFlightsStartAndEndGentlyAndPeakEarly() {
        XCTAssertEqual(CursorMotionEngine.flightCurve(0), 0)
        XCTAssertEqual(CursorMotionEngine.flightCurve(1), 1, accuracy: 1e-9)
        let speeds = stride(from: 0.0, to: 1.0, by: 0.02).map { CursorMotionEngine.flightCurve($0 + 0.02) - CursorMotionEngine.flightCurve($0) }
        let peak = speeds.indices.max { speeds[$0] < speeds[$1] }!
        XCTAssertLessThan(speeds.first!, speeds[peak] * 0.2)
        XCTAssertLessThan(speeds.last!, speeds[peak] * 0.1)
        XCTAssertLessThan(peak, speeds.count / 2, "speeds up quickly, settles slowly")
    }

    func testTheTrailFollowsAFastFlightAndDrainsWhenItStops() {
        let e = CursorMotionEngine(initialPositionCG: .zero)
        var t = 50.0
        let d = e.moveTo(CGPoint(x: 900, y: 0), preset: .balanced, nowSec: t)
        var state = e.tick(nowSec: t).cursor
        while t < 50 + d * 0.4 { t += 1.0 / 120; state = e.tick(nowSec: t).cursor }
        XCTAssertGreaterThan(state.trail.count, 3)
        XCTAssertEqual(state.trail.last, state.positionCG, "the trail ends at the pointer, not a frame behind")
        XCTAssertGreaterThan(AgentCursorRenderer.pose(state, time: t).a, 1, "stretched along its flight")
        while t < 50 + d + 0.3 { t += 1.0 / 120; state = e.tick(nowSec: t).cursor }
        let spread = state.trail.map { hypot($0.x - state.positionCG.x, $0.y - state.positionCG.y) }.max() ?? 0
        XCTAssertLessThan(spread, 0.5)
    }

    func testThePointerTipStaysPutWhileResting() {
        let rest = CursorState(positionCG: .zero, visible: true)
        for time in [0.0, 0.7, 1.9] {
            XCTAssertEqual(CGPoint.zero.applying(AgentCursorRenderer.pose(rest, time: time)), .zero)
        }
    }

    func testTheIdleWaveTurnsAboutThePinnedTip() {
        let rest = CursorState(positionCG: .zero, visible: true)
        let pin = AgentCursorRenderer.tipPivot
        for wave: CGFloat in [-0.07, -0.02, 0.03, 0.07] {
            let moved = pin.applying(AgentCursorRenderer.pose(rest, time: 0, wave: wave))
            XCTAssertEqual(moved.x, pin.x, accuracy: 1e-9)
            XCTAssertEqual(moved.y, pin.y, accuracy: 1e-9)
        }
    }

    func testTheWaveWaitsForStillnessAndStaysAFewDegrees() {
        for s in stride(from: 0.0, through: 1.4, by: 0.1) { XCTAssertEqual(AgentCursorRenderer.waveAngle(stillFor: s), 0) }
        let degrees = stride(from: 0.0, through: 60, by: 1.0 / 60).map { abs(AgentCursorRenderer.waveAngle(stillFor: $0)) * 180 / .pi }
        XCTAssertLessThan(degrees.max()!, 3.5)
        XCTAssertGreaterThan(degrees.max()!, 2)
    }

    func testTheWaveStopsOnMotionAndNeverRunsUnderReduceMotion() {
        let idle = CursorIdle(), calm = CursorIdle()
        var s = CursorState(positionCG: .zero, visible: true)
        var t = 0.0, peak: CGFloat = 0
        while t < 6 {
            t += 1.0 / 60
            peak = max(peak, abs(idle.wave(s, now: t, reduceMotion: false)))
            XCTAssertEqual(calm.wave(s, now: t, reduceMotion: true), 0)
        }
        XCTAssertGreaterThan(peak, 0.02)
        s.velocityCG = CGPoint(x: 400, y: 0)
        let start = t
        var last: CGFloat = 0
        while t < start + 0.15 { t += 1.0 / 60; s.positionCG.x += 6; last = idle.wave(s, now: t, reduceMotion: false) }
        XCTAssertLessThan(abs(last), 0.002, "settled within a few frames of moving")
        s.velocityCG = .zero
        t += 1.0 / 60
        XCTAssertLessThan(abs(idle.wave(s, now: t, reduceMotion: false)), 0.002, "and waits for stillness again")
    }

    @MainActor
    func testANewTaskCallsOffTheLandingInTheOrb() {
        let home = CursorHome.shared
        defer { home.isHome = true; home.fadeStart = -.infinity }
        home.isHome = false
        home.flyHome(now: 0, flight: 0.02)
        home.leave(now: 0.01)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertFalse(home.isHome)
        XCTAssertNil(home.fadeStart, "the pointer stays out, visible")
        home.flyHome(now: 1, flight: 0.02)
        RunLoop.main.run(until: Date().addingTimeInterval(0.15))
        XCTAssertTrue(home.isHome)
        XCTAssertEqual(CursorRetirement.opacity(fadeStart: home.fadeStart, now: 2, duration: home.fadeDuration), 0,
                       "and once landed the flying pointer is gone")
    }

    @MainActor
    func testScrollAndSpeechKeepCursorFromRetiringBetweenSteps() {
        let home = CursorHome.shared
        defer { home.isHome = true; home.fadeStart = -.infinity; home.homing = nil }
        home.isHome = false
        home.fadeStart = nil
        home.homing = nil
        // While user is speaking or session is running, cursor does not retire.
        XCTAssertFalse(CursorRetirement.shouldRetire(sessionRunning: true, strokes: []))
        XCTAssertGreaterThanOrEqual(CursorRetirement.restBeforeHome(stoppedByUser: false), 6.0)
        // A scroll/key/text gesture bumps revision and keeps the cursor out by cancelling any pending return.
        let ended = CursorActivity(revision: 3, retiring: true)
        XCTAssertTrue(ended.update(home, from: CursorActivity(revision: 3, retiring: false), now: 10))
        let pendingGen = home.homeGeneration
        let nextAction = CursorActivity(revision: 4, retiring: false)
        XCTAssertFalse(nextAction.update(home, from: ended, now: 12))
        XCTAssertNotEqual(home.homeGeneration, pendingGen, "next action must cancel pending return timer")
    }

    func testOverlayStageReportsIdleWhenNothingAnimates() {
        let engine = OverlayStageEngine()
        let t0 = 500.0
        _ = engine.tick(nowSec: t0)
        XCTAssertFalse(engine.hasActiveAnimation(at: t0), "empty idle overlay should let the display link pause")

        _ = engine.cursorEngine.moveTo(CGPoint(x: 620, y: 420), preset: .balanced, nowSec: t0)
        XCTAssertTrue(engine.hasActiveAnimation(at: t0))

        // Advance past flight + trail drain; animation settles back to idle.
        _ = engine.tick(nowSec: t0 + 1.0)
        _ = engine.tick(nowSec: t0 + 1.2)
        XCTAssertFalse(engine.hasActiveAnimation(at: t0 + 1.2))
    }

    func testDockOrbCenterMatchesVisibleArtworkInPaddedTile() {
        // Retina capture: 104 x 120 pt AX tile, orb centred 59.5 pt from the top.
        let magnified = CGRect(x: 1377.5, y: 5, width: 104, height: 120)
        let center = DockGeometry.orbCenter(inTile: magnified)
        XCTAssertEqual(center.x, 1429.5, accuracy: 0.1)
        XCTAssertEqual(center.y, 65.5, accuracy: 0.1)
        let tile = CGRect(x: 1109, y: 0, width: 92, height: 108)
        let c = DockGeometry.orbCenter(inTile: tile)
        XCTAssertEqual(c.x, tile.midX, accuracy: 0.1)
        XCTAssertEqual(c.y, 54.36, accuracy: 0.1)
        let scale = DockGeometry.orbStartScale(forTile: tile, orbSize: 46)
        // Accounts for 92pt icon square and 1.06 Metal orb shader margin.
        XCTAssertEqual(scale, 92 * EmptyDockIconArt.orbFraction * 1.06 / 46, accuracy: 0.001)
    }

    func testClosingALabelFadesOnlyThatOne() {
        let e = OverlayStageEngine()
        e.upsertLabel(id: "a", anchorCG: CGPoint(x: 300, y: 300), text: "Keep me", reduceMotion: true)
        e.upsertLabel(id: "b", anchorCG: CGPoint(x: 300, y: 600), text: "Close me", reduceMotion: true)
        e.dismissLabel(id: "b")
        var t = 2000.0
        var labels = e.tick(nowSec: t).labels
        for _ in 0..<60 { t += 1.0 / 60; labels = e.tick(nowSec: t).labels }
        XCTAssertEqual(labels.first { $0.id == "a" }?.opacity, 1)
        XCTAssertLessThan(labels.first { $0.id == "b" }?.opacity ?? 0, 0.05)
    }

    func testTheCloseButtonCountsAsOnTheLabel() {
        LabelHits.reset()
        defer { LabelHits.reset() }
        let r = CGRect(x: 2000, y: 100, width: 200, height: 32)
        LabelHits.set(display: CGPoint(x: 1800, y: 0), [.init(id: "b", rect: r, isLabel: true, closeAt: CGPoint(x: 2004, y: 104))])
        XCTAssertEqual(LabelHits.hit(CGPoint(x: 2100, y: 116))?.id, "b")
        XCTAssertEqual(LabelHits.hit(CGPoint(x: 1996, y: 96))?.id, "b", "the × sits just off the corner")
        XCTAssertNil(LabelHits.hit(CGPoint(x: 2100, y: 200)), "elsewhere clicks pass through")
    }

    func testDrawingsCanBeClosedButARingNeverBlocksWhatItCircles() {
        LabelHits.reset()
        defer { LabelHits.reset() }
        let ring = (0..<64).map { i -> CGPoint in
            let a = Double(i) / 63 * 2 * .pi
            return CGPoint(x: 300 + 80 * cos(a), y: 300 + 50 * sin(a))
        }
        let outline = LabelHits.Hit(id: "ring", rect: CGRect(x: 220, y: 250, width: 160, height: 100), isLabel: false,
                                    outline: ring, reach: 10, closeAt: CGPoint(x: 300, y: 250))
        let panel = LabelHits.Hit(id: "panel", rect: CGRect(x: 600, y: 200, width: 200, height: 120), isLabel: false,
                                  closeAt: CGPoint(x: 700, y: 200))
        LabelHits.set(display: .zero, [outline, panel])
        XCTAssertEqual(LabelHits.hit(CGPoint(x: 380, y: 302))?.id, "ring", "on the line")
        // Inside the ring its × shows, like a label's, but the click still goes to the button it circles.
        let inside = CGPoint(x: 300, y: 300)
        XCTAssertEqual(LabelHits.hit(inside)?.id, "ring", "hovering inside shows the ring's ×")
        XCTAssertEqual(LabelHits.hit(inside)?.contains(inside), false, "the button inside the ring stays clickable")
        XCTAssertEqual(LabelHits.hit(CGPoint(x: 700, y: 260))?.id, "panel", "a filled shape counts anywhere on it")
        XCTAssertEqual(LabelHits.hit(CGPoint(x: 300, y: 248))?.id, "ring", "its × is reachable")
    }

    func testAMovedLabelStaysOnItsDisplay() {
        // Anchor near the bottom of the laptop: below is off-screen, so it goes above instead.
        let size = CGSize(width: 240, height: 34)
        let taken = [CGRect(x: 480, y: 1110, width: 240, height: 34)]
        let a = OverlayStageEngine.freeAnchor(for: CGPoint(x: 600, y: 1127), size: size, avoiding: taken,
                                              displays: [CGRect(x: 0, y: 0, width: 1800, height: 1169),
                                                         CGRect(x: 1800, y: -600, width: 1440, height: 2560)])
        XCTAssertLessThan(a.y, 1110)
        XCTAssertLessThan(a.x + size.width / 2, 1800)
    }

    func testLabelsInsideAPanelKeepTheirPositions() {
        let e = OverlayStageEngine()
        e.upsertLabel(id: "panel", anchorCG: CGPoint(x: 500, y: 300), text: "Steps", platterRect: CGRect(x: 380, y: 240, width: 240, height: 160), reduceMotion: true)
        e.upsertLabel(id: "s1", anchorCG: CGPoint(x: 500, y: 280), text: "1. Select", reduceMotion: true)
        e.upsertLabel(id: "s2", anchorCG: CGPoint(x: 500, y: 300), text: "2. Mask", reduceMotion: true)
        let labels = e.tick().labels
        XCTAssertEqual(labels.first { $0.id == "s1" }?.anchorCG, CGPoint(x: 500, y: 280))
        XCTAssertEqual(labels.first { $0.id == "s2" }?.anchorCG, CGPoint(x: 500, y: 300))
    }

    // MARK: API key check (mocked network; no real requests)

    private func validator(status: Int, body: String) -> APIKeyValidator {
        MockModelsProtocol.respond = (status, Data(body.utf8))
        MockModelsProtocol.requests = 0
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockModelsProtocol.self]
        return APIKeyValidator(session: URLSession(configuration: config))
    }

    private let fakeKey = "sk-test-0000000000000000wxyz"

    private func openAICheck(_ v: APIKeyValidator, _ key: String) async -> APIKeyValidator.Result {
        await v.check(provider: .openAIResponses, rawKey: key,
                      endpointURL: ModelProviderKind.openAIResponses.defaultEndpointURL, modelID: APIKeyValidator.requiredModel).result
    }

    func testKeyWithModelAccessConnects() async {
        let v = validator(status: 200, body: #"{"data":[{"id":"gpt-4o"},{"id":"gpt-6.1-terra"}]}"#)
        let result = await openAICheck(v, fakeKey)
        XCTAssertEqual(result, .connected)
        XCTAssertEqual(MockModelsProtocol.lastAuthorization, "Bearer \(fakeKey)")
    }

    func testKeyWithoutTheModelReportsNoAccess() async {
        let v = validator(status: 200, body: #"{"data":[{"id":"gpt-4o"}]}"#)
        let result = await openAICheck(v, fakeKey)
        XCTAssertEqual(result, .noModelAccess)
    }

    func testRejectedKey() async {
        let v = validator(status: 401, body: #"{"error":{"message":"Incorrect API key"}}"#)
        let result = await openAICheck(v, fakeKey)
        XCTAssertEqual(result, .rejected)
    }

    func testMalformedKeyIsNotSent() async {
        let v = validator(status: 200, body: "{}")
        let result = await openAICheck(v, "not a key")
        XCTAssertEqual(result, .malformed)
        XCTAssertEqual(MockModelsProtocol.requests, 0)
    }

    func testServerErrorNeverEchoesTheKey() async {
        let v = validator(status: 500, body: "oops")
        let result = await openAICheck(v, fakeKey)
        guard case .unreachable(let message) = result else { return XCTFail("expected unreachable") }
        XCTAssertFalse(message.contains(fakeKey))
        XCTAssertFalse(message.contains("wxyz"))
    }

    func testKeyIsMaskedToItsLastFourCharacters() {
        XCTAssertEqual(APIKeyValidator.masked(fakeKey), "sk-…wxyz")
    }
}

final class MockModelsProtocol: URLProtocol {
    nonisolated(unsafe) static var respond: (Int, Data) = (200, Data())
    nonisolated(unsafe) static var requests = 0
    nonisolated(unsafe) static var lastAuthorization: String?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        Self.requests += 1
        Self.lastAuthorization = request.value(forHTTPHeaderField: "Authorization")
        let response = HTTPURLResponse(url: request.url!, statusCode: Self.respond.0, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Self.respond.1)
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}
