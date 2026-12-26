import XCTest
@testable import ClankerCore

/// Drawing on the screen: what the model asks for is what appears, stays, changes and goes.
@MainActor
final class LiveDrawingTests: LiveTestCase {
    func testDrawingSurvivesSteeringAndClearRemovesOnlyWhatIsNamed() async throws {
        try await live(driver([], displays: TestBox([Self.display(1, Self.main, main: true), Self.display(2, Self.left)])))
        await start("Draw flowers")

        let flower: [String: Any] = ["shape": "circle", "points": [[0.2, 0.2], [0.3, 0.3]]]
        let stem: [String: Any] = ["shape": "line", "points": [[0.25, 0.3], [0.25, 0.6]]]
        let leaf: [String: Any] = ["shape": "arrow", "points": [[0.25, 0.45], [0.35, 0.4]]]
        adapter.playReply("resp_draw", [("ink_a", "ink", ["strokes": [flower, stem, leaf]])], complete: false)
        _ = await waitUntil(3) { !ctrl.renderSnapshot.strokes.isEmpty }
        ctrl.submitOrSteerPrompt("also draw a sun")
        ctrl.submitOrSteerPrompt("make them more detailed")
        _ = await waitUntil(3) { ws.sentJSONObjects().filter { ($0["type"] as? String) == "response.steer" }.count == 2 }
        let steers = ws.sentJSONObjects().filter { ($0["type"] as? String) == "response.steer" }
        XCTAssertEqual(steers.count, 2)
        XCTAssertTrue(steers.allSatisfy { ($0["previous_response_id"] as? String) == "resp_draw" })
        playPen()
        let ids = { self.ctrl.renderSnapshot.strokes.map(\.id) }
        XCTAssertEqual(ids(), ["ink_a/0", "ink_a/1", "ink_a/2"])
        XCTAssertTrue(ctrl.renderSnapshot.strokes.allSatisfy { !$0.isCancelled && $0.revealedCount == $0.samples.count })
        adapter.handleServerEventJSON("{\"type\":\"response.completed\",\"response\":{\"id\":\"resp_draw\"}}")
        _ = await waitUntil(3) { answered(ws, "ink_a") }

        try await call("look_left", "look", ["display": 2])
        await ink("ink_b", ["shape": "circle", "points": [[0.4, 0.4], [0.6, 0.6]]])
        XCTAssertEqual(ids(), ["ink_a/0", "ink_a/1", "ink_a/2", "ink_b/0"]) // d1, d2, d3 on main; d4 on the left display

        await draw("clear_id", "clear", ["ids": ["d2"]])
        XCTAssertEqual(ids(), ["ink_a/0", "ink_a/2", "ink_b/0"])

        await draw("clear_bare", "clear", [:])
        XCTAssertEqual(ids(), ["ink_a/0", "ink_a/2", "ink_b/0"], "a bare clear removes nothing")
        XCTAssertTrue(outputItem("clear_bare")?.text.contains("\"ok\":false") ?? false)

        await draw("clear_left", "clear", ["display": 2])
        XCTAssertEqual(ids(), ["ink_a/0", "ink_a/2"])

        ctrl.triggerPhysicalTakeover(reason: .stopButton)
        playPen()
        XCTAssertEqual(ids(), ["ink_a/0", "ink_a/2"], "Stop keeps finished drawings")
        XCTAssertTrue(ctrl.renderSnapshot.strokes.allSatisfy { !$0.isCancelled })

        await start("Clear everything")
        await draw("clear_all", "clear", ["all": true])
        XCTAssertTrue(ctrl.renderSnapshot.strokes.isEmpty && ctrl.renderSnapshot.labels.isEmpty)
        assertCleanLabels()
    }

    func testSpokenStopDrawingDropsQueueAndRejectsLateInk() async throws {
        try await live(driver([Self.notes]))
        await start("Draw some rings")
        let ring: [String: Any] = ["shape": "circle", "points": [[0.1, 0.1], [0.8, 0.8]]]
        adapter.playReply("resp_art", [("art", "ink", ["strokes": [ring, ring, ring]])], complete: false)
        await expect(1) { ctrl.cursorActionRevision > 0 }
        let before = ctrl.cursorActionRevision
        let voice = ctrl.voiceState
        ctrl.handleFinalTranscript(TranscriptUtterance(itemID: "stop", text: "Stop drawing!", words: [],
            isFinal: true, speechOnsetNS: 0, completedNS: LiveClock.monotonicNanoseconds()))
        XCTAssertFalse(ctrl.isSessionRunning)
        XCTAssertEqual(ctrl.voiceState, voice)
        adapter.playReply("resp_late", [("late", "ink", ["strokes": [ring]])])
        try await Task.sleep(for: .milliseconds(120))
        playPen()
        XCTAssertEqual(ctrl.cursorActionRevision, before)
        XCTAssertTrue(ctrl.renderSnapshot.strokes.allSatisfy { $0.isCancelled })
        XCTAssertTrue(acts.isEmpty)
    }

    func testTalkAndLabelDoNotLaunchCursorButMoveAndInkDo() async throws {
        try await live(driver([Self.notes]))
        let initial = ctrl.cursorActionRevision
        await start("Just say hello")
        XCTAssertEqual(ctrl.cursorActionRevision, initial)
        let label: [String: Any] = ["shape": "label", "text": "Hello", "points": [[0.3, 0.2]]]
        await ink("greeting", label)
        XCTAssertEqual(ctrl.cursorActionRevision, initial)
        await draw("point", "move", ["x": 0.5, "y": 0.4])
        let pointed = ctrl.cursorActionRevision
        XCTAssertGreaterThan(pointed, initial)
        let circle: [String: Any] = ["shape": "circle", "points": [[0.3, 0.2], [0.4, 0.3]]]
        await ink("ring", circle)
        XCTAssertGreaterThan(ctrl.cursorActionRevision, pointed)
    }

    func testNamedStrokeEditsMoveRecolorAndKeepIdentity() async throws {
        try await live(driver([Self.notes]))
        await start("Edit a mark")
        let initial: [String: Any] = ["shape": "circle", "id": "price", "color": "#FF0000",
                                      "points": [[0.1, 0.1], [0.2, 0.2]]]
        await ink("initial", initial)
        let edit: [String: Any] = ["shape": "circle", "id": "price", "color": "#0000FF",
                                   "points": [[0.6, 0.1], [0.7, 0.2]]]
        await ink("edit", edit)
        let moved = try XCTUnwrap(ctrl.renderSnapshot.strokes.first)
        XCTAssertEqual(moved.style.colorHex, "#0000FF")
        let recolor = ["shape": "circle", "id": "price", "color": "#00FF00"]
        await ink("recolor", recolor)
        XCTAssertEqual(ctrl.renderSnapshot.strokes.map(\.id), ["named-price"])
        XCTAssertEqual(ctrl.renderSnapshot.strokes.first?.rawControlPoints, moved.rawControlPoints)
        XCTAssertEqual(ctrl.renderSnapshot.strokes.first?.style.colorHex, "#00FF00")
    }

    func testInkAcknowledgedBeforePlaybackAndClearDropsQueuedIDs() async throws {
        try await live(driver([Self.notes]))
        await start("Mark three things")
        let shapes: [[String: Any]] = ["a", "b", "c"].map { id in
            ["shape": "circle", "id": id, "points": [[0.2, 0.2], [0.8, 0.8]]]
        }
        adapter.playReply("resp_rings", [("rings", "ink", ["strokes": shapes])])
        await expect(1) { answered(ws, "rings") }
        XCTAssertTrue(ctrl.renderSnapshot.strokes.contains { $0.revealedCount < $0.samples.count })
        await draw("drop", "clear", ["ids": ["b"]])
        XCTAssertEqual(ctrl.renderSnapshot.strokes.filter { !$0.isCancelled }.map(\.id), ["named-a", "named-c"])
    }

    /// A label sits on its own point with no line. The line appears only when a second point names
    /// a target away from the label.
    func testALabelDrawsItsConnectorOnlyToASeparateTarget() async throws {
        try await live(driver([Self.notes]))
        await start("Label it")
        let label = { (id: String) in self.ctrl.renderSnapshot.labels.first { $0.id == id && !$0.isCancelled } }

        await ink("l1", ["shape": "label", "id": "here", "text": "Save", "points": [[0.3, 0.3]]])
        XCTAssertNil(try XCTUnwrap(label("named-here")).tetherAnchorCG, "one point: no line")

        await draw("l2", "ink", ["strokes": [["shape": "label", "id": "there", "text": "Export from here",
                                                           "points": [[0.6, 0.2], [0.8, 0.7]]]]])
        let pointed = try XCTUnwrap(label("named-there"))
        let target = try XCTUnwrap(pointed.tetherAnchorCG, "a second point is the target")
        XCTAssertGreaterThan(target.y - pointed.anchorCG.y, 100, "the label sits on the first point, the line runs to the second")

        // Moving it with one point drops the line.
        await ink("l3", ["shape": "label", "id": "there", "points": [[0.5, 0.5]]])
        XCTAssertNil(try XCTUnwrap(label("named-there")).tetherAnchorCG)
    }

    /// The highlighter takes the colour and opacity it is given, in any common spelling, and is a
    /// marker yellow when none is given.
    func testAHighlightTakesItsColourAndOpacity() async throws {
        let d = driver([Self.notes])
        try await live(d)
        await start("Highlight it")
        let stroke = { (id: String) in self.ctrl.renderSnapshot.strokes.first { $0.id == id } }

        await draw("h1", "ink", ["strokes": [
            ["shape": "highlight", "id": "a", "points": [[0.1, 0.3], [0.5, 0.3]], "color": "#34C759", "opacity": 0.3],
            ["shape": "highlight", "id": "b", "points": [[0.1, 0.4], [0.5, 0.4]], "color": "pink"],
            ["shape": "highlight", "id": "c", "points": [[0.1, 0.5], [0.5, 0.5]], "color": "#f0a"],
            ["shape": "highlight", "id": "d", "points": [[0.1, 0.6], [0.5, 0.6]]]
        ]])
        let a = try XCTUnwrap(stroke("named-a"))
        XCTAssertTrue(a.highlighter)
        XCTAssertEqual(a.style.colorHex, "#34C759")
        XCTAssertEqual(a.style.opacity, 0.3, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(stroke("named-b")).style.colorHex, "#FF2D55")
        XCTAssertEqual(try XCTUnwrap(stroke("named-c")).style.colorHex, "#FF00AA")
        XCTAssertEqual(try XCTUnwrap(stroke("named-d")).style.colorHex, "#FFD60A", "a highlighter is yellow by default")
    }

    func testDrawingsWithoutNamesAreKeptApart() async throws {
        try await live(driver([Self.notes]))
        await start("Draw a panel and a dot")
        await draw("f1", "ink", ["strokes": [["shape": "rect", "points": [[0.1, 0.1], [0.4, 0.3]]], ["shape": "circle", "points": [[0.5, 0.5], [0.52, 0.52]]],
                                             ["shape": "line", "points": [[0.1, 0.8], [0.9, 0.8]]]]])
        XCTAssertEqual(ctrl.renderSnapshot.strokes.count, 3)
    }

    /// Every visual property in the ink schema reaches what is drawn.
    func testEveryInkPropertyReachesTheDrawing() async throws {
        try await live(driver([Self.notes]))
        await start("Draw")
        await draw("p1", "ink", ["strokes": [
            ["shape": "line", "id": "l", "points": [[0.1, 0.1], [0.4, 0.1]], "color": "red", "width": 90, "opacity": 0.5, "style": "dashed"],
            ["shape": "label", "id": "t", "points": [[0.5, 0.5]], "text": "Hi", "color": "#111111", "fill": "#FFD60ACC",
             "size": 200, "opacity": 0.8, "font": "Georgia", "weight": "bold", "radius": 6],
            ["shape": "panel", "id": "p", "points": [[0.6, 0.6], [0.9, 0.8]], "text": "Panel", "color": "#000000", "fill": "#FFFFFF"],
            ["shape": "frost", "id": "f", "points": [[0.1, 0.7], [0.3, 0.8]], "color": "green", "radius": 4],
            ["shape": "rect", "id": "r", "points": [[0.1, 0.4], [0.3, 0.6]], "fill": "#8E8E93", "color": "#8E8E93"],
            ["shape": "circle", "id": "c", "points": [[0.5, 0.2], [0.52, 0.22]], "fill": "#FF3B30"],
            ["shape": "eraser", "points": [[0.1, 0.1]], "width": 200]
        ]])
        let snap = ctrl.renderSnapshot
        let line = try XCTUnwrap(snap.strokes.first { $0.id == "named-l" })
        XCTAssertEqual(line.style.colorHex, InkColor.named["red"])
        XCTAssertEqual(line.style.strokeWidth, 90, "no hidden width cap")
        XCTAssertEqual(line.style.opacity, 0.5, accuracy: 0.001)
        XCTAssertEqual(line.style.dash, .dashed)
        XCTAssertNil(line.fillHex)
        XCTAssertEqual(snap.strokes.first { $0.id == "named-r" }?.fillHex, "#8E8E93")
        XCTAssertEqual(snap.strokes.first { $0.id == "named-c" }?.fillHex, "#FF3B30")
        let t = try XCTUnwrap(snap.labels.first { $0.id == "named-t" })
        XCTAssertEqual(t.colorHex, "#111111")
        XCTAssertEqual(t.fillHex, "#FFD60ACC")
        XCTAssertEqual(t.fontSize, 200, "no hidden size cap")
        XCTAssertEqual(t.baseOpacity, 0.8, accuracy: 0.001)
        XCTAssertEqual(t.fontName, "Georgia")
        XCTAssertEqual(t.weight, .bold)
        XCTAssertEqual(t.cornerRadius, 6)
        let p = try XCTUnwrap(snap.labels.first { $0.id == "named-p" })
        XCTAssertNotNil(p.platterRect)
        XCTAssertEqual(p.colorHex, "#000000")
        XCTAssertEqual(p.fillHex, "#FFFFFF")
        let f = try XCTUnwrap(snap.frosts.first { $0.id == "named-f" })
        XCTAssertEqual(f.colorHex, InkColor.named["green"])
        XCTAssertEqual(f.cornerRadius, 4)
        XCTAssertFalse(line.erasedSamples.isEmpty, "a 200 pt eraser reaches the line's start")
    }

    func testALabelWithAnIdIsEditedInPlaceAndListedInTheDeskMap() async throws {
        try await live(driver([Self.notes]))
        await start("Write hello")
        let labels = { self.ctrl.renderSnapshot.labels.filter { !$0.isCancelled } }

        await ink("w1", ["shape": "label", "id": "greeting", "text": "Hello", "points": [[0.3, 0.3]]])
        XCTAssertEqual(labels().map(\.fullText), ["Hello"])
        let first = try XCTUnwrap(labels().first)

        // "write that in red": only the color changes, in place.
        await ink("w2", ["shape": "label", "id": "greeting", "color": "#FF3B30"])
        var l = try XCTUnwrap(labels().first)
        XCTAssertEqual(labels().count, 1)
        XCTAssertEqual(l.id, first.id)
        XCTAssertEqual(l.colorHex, "#FF3B30")
        XCTAssertEqual(l.fullText, "Hello")
        XCTAssertEqual(l.anchorCG, first.anchorCG, "no points keeps it where it is")
        XCTAssertEqual(l.fontSize, first.fontSize)

        // "make it way bigger", dark text, live text update.
        await ink("w3", ["shape": "label", "id": "greeting", "size": 64, "style": "dark", "text": "Hello 1"])
        l = try XCTUnwrap(labels().first)
        XCTAssertEqual(labels().count, 1)
        XCTAssertEqual(l.fontSize, 64)
        XCTAssertEqual(l.style, .dark)
        XCTAssertEqual(l.fullText, "Hello 1")
        XCTAssertEqual(l.colorHex, "#FF3B30", "color kept")
        XCTAssertEqual(l.previousLook?.fontSize, first.fontSize)
        XCTAssertNotNil(l.restyledAtSec)

        // Moving it needs points.
        await ink("w4", ["shape": "label", "id": "greeting", "points": [[0.6, 0.6]]])
        l = try XCTUnwrap(labels().first)
        XCTAssertNotEqual(l.anchorCG, first.anchorCG)
        XCTAssertEqual(l.previousLook?.anchorCG, first.anchorCG)

        // The desk map names it, with its text and look.
        let screen = try await ctrl.observeScreen()
        let map = try XCTUnwrap(screen.observation.desktopContext)
        XCTAssertTrue(map.contains("greeting label \"Hello 1\" 64pt #FF3B30 dark"), map)

        // "get rid of that"
        await draw("w5", "clear", ["ids": ["greeting"]])
        XCTAssertTrue(labels().isEmpty)
    }

    func testDrawingsStayAfterStopTakeoverAndHangUp() async throws {
        try await live(driver([]))
        await start("Label it")
        await draw("i1", "ink", ["strokes": [["shape": "label", "id": "note", "text": "Here", "points": [[0.3, 0.3]]],
                                                           ["shape": "circle", "points": [[0.4, 0.4], [0.5, 0.5]]]]])
        let visible = { (self.ctrl.renderSnapshot.labels.filter { !$0.isCancelled }.count, self.ctrl.renderSnapshot.strokes.filter { !$0.isCancelled }.count) }
        XCTAssertTrue(visible() == (1, 1))
        ctrl.pauseForPhysicalTakeover(reason: .escapeKey)
        playPen()
        XCTAssertTrue(visible() == (1, 1), "takeover keeps finished drawings")
        ctrl.stopSession()
        playPen()
        XCTAssertTrue(visible() == (1, 1), "Stop and hang-up keep them")
    }

    func testThePointerRestsOnceADrawingIsDone() {
        let s = OverlayStageEngine()
        s.displayBoundsCG = [CGRect(x: 0, y: 0, width: 1728, height: 1117)]
        s.upsertStroke(id: "line", kind: .line, pointsCG: [CGPoint(x: 200, y: 200), CGPoint(x: 700, y: 500)], style: InkStyle(), isFinalized: true, nowSec: 0)
        for t in stride(from: 0.0, through: 6, by: 1.0 / 120) { _ = s.tick(nowSec: t) }
        XCTAssertFalse(s.hasActiveAnimation(at: 6), "every frame is still drawn")
    }

    func testADrawingMadeAgainWhileTheOldOneFadesStays() {
        let s = OverlayStageEngine()
        s.displayBoundsCG = [CGRect(x: 0, y: 0, width: 1728, height: 1117)]
        let points = [CGPoint(x: 200, y: 200), CGPoint(x: 400, y: 200)]
        func draw(_ now: Double) {
            s.upsertStroke(id: "named-a", kind: .line, pointsCG: points, style: InkStyle(), isFinalized: true, nowSec: now)
            s.upsertLabel(id: "named-b", anchorCG: CGPoint(x: 900, y: 600), text: "Here", nowSec: now)
        }
        draw(0)
        for t in stride(from: 0.0, through: 3, by: 1.0 / 60) { _ = s.tick(nowSec: t) }
        s.erase(alongCG: points, radius: 20)
        s.dismissLabel(id: "named-b")
        _ = s.tick(nowSec: 3.02)
        draw(3.03)
        for t in stride(from: 3.03, through: 6, by: 1.0 / 60) { _ = s.tick(nowSec: t) }
        let shown = s.tick(nowSec: 6.02)
        XCTAssertEqual(shown.strokes.map(\.id), ["named-a"])
        XCTAssertEqual(shown.labels.map(\.visibleText), ["Here"])
    }

    /// Fill and style mean something on every shape: a pill colour or a dash on a line.
    func testFillAndStyleReachEveryShape() {
        let adapter = OpenAIResponsesWebSocketAdapter(configuration: .preferredTerraFast, transport: MockLiveWebSocketTransport())
        let updates = TestBox<[CommandUpdate]>([])
        adapter.setUpdateHandler { u in updates.mutate { $0.append(u) } }
        adapter.playReply("r", [("i1", "ink", ["strokes": [
            ["shape": "rect", "points": [[0.1, 0.1], [0.2, 0.2]], "style": "dashed", "fill": "#000000"],
            ["shape": "label", "points": [[0.3, 0.3]], "text": "Hi", "style": "dark", "fill": "#000000"],
        ]])])
        let strokes = updates.get().filter { $0.commandID.hasPrefix("i1/") }
        XCTAssertEqual(strokes.count, 2)
        XCTAssertEqual(strokes[0].payload.inkStyle?.dash, .dashed)
        XCTAssertEqual(strokes[0].payload.fillHex, "#000000")
        XCTAssertEqual(strokes[1].payload.labelStyle, .dark)
        XCTAssertEqual(strokes[1].payload.fillHex, "#000000", "a label's fill is its pill colour")
        let schema = "\(TerraToolCatalog.toolSchemas.first { ($0["name"] as? String) == "ink" } ?? [:])"
        for property in ["color", "fill", "opacity", "width", "style", "size", "font", "weight", "radius"] {
            XCTAssertTrue(schema.contains("\"\(property)\""), property)
        }
    }

    func testEditingALabelInPlaceRecordsWhatChangedForTheAnimation() {
        let engine = OverlayStageEngine()
        engine.upsertLabel(id: "l1", anchorCG: CGPoint(x: 100, y: 100), text: "Hello", nowSec: 1)
        var label = engine.tick(nowSec: 1).labels.first { $0.id == "l1" }
        XCTAssertEqual(label?.style, .light)
        XCTAssertNil(label?.restyledAtSec, "a new label has no previous look")

        engine.upsertLabel(id: "l1", anchorCG: CGPoint(x: 100, y: 100), text: "Hello", colorHex: "#FF3B30", fontSize: 40,
                           style: .dark, moveTo: CGPoint(x: 300, y: 200), nowSec: 2)
        label = engine.tick(nowSec: 2).labels.first { $0.id == "l1" }
        XCTAssertEqual(engine.tick(nowSec: 2).labels.filter { $0.id == "l1" }.count, 1, "the same label, not a second one")
        XCTAssertEqual(label?.colorHex, "#FF3B30")
        XCTAssertEqual(label?.fontSize, 40)
        XCTAssertEqual(label?.style, .dark)
        XCTAssertEqual(label?.anchorCG, CGPoint(x: 300, y: 200))
        XCTAssertEqual(label?.restyledAtSec, 2)
        XCTAssertEqual(label?.previousLook?.fontSize, 15)
        XCTAssertNil(label?.previousLook?.colorHex, "the old text colour was automatic")
        XCTAssertEqual(label?.previousLook?.anchorCG, CGPoint(x: 100, y: 100))

        // New text eases in too, from the look before it; style stays when not given.
        engine.upsertLabel(id: "l1", anchorCG: CGPoint(x: 100, y: 100), text: "Hello 1", colorHex: "#FF3B30", fontSize: 40, nowSec: 3)
        label = engine.tick(nowSec: 3).labels.first { $0.id == "l1" }
        XCTAssertEqual(label?.fullText, "Hello 1")
        XCTAssertEqual(label?.restyledAtSec, 3)
        XCTAssertEqual(label?.previousLook?.text, "Hello")
        XCTAssertEqual(label?.style, .dark, "style stays when not given")
    }
}
