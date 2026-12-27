import XCTest
@testable import ClankerCore

final class ActScriptTests: XCTestCase {
    private func read(_ line: String) -> String {
        guard let (tool, args) = ActScript.parse(line) else { return "nothing" }
        return tool.rawValue + " " + args.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " ")
    }

    func testEveryLineTheModelIsTaught() {
        for (line, expected) in [
            ("click 415 148", "click x=415.0 y=148.0"),
            ("  double 3 4 ", "click count=2 x=3.0 y=4.0"),
            ("right 3 4", "click button=right x=3.0 y=4.0"),
            ("cmd+click 3 4", "click held=cmd x=3.0 y=4.0"),
            ("shift+click 3 4", "click held=shift x=3.0 y=4.0"),
            ("fill 10 20 Ada  Moss", "type text=Ada  Moss x=10.0 y=20.0"),
            ("fill 10 20 14 May", "type text=14 May x=10.0 y=20.0"),
            ("type 42", "type text=42"),
            ("type and then ", "type text=and then "),
            ("type one\\ntwo", "type text=one\ntwo"),
            ("choose 12 34 New Zealand", "click option=New Zealand x=12.0 y=34.0"),
            ("key cmd+l", "key keys=cmd+l"),
            ("key left,down,left", "key keys=left,down,left"),
            ("scroll 700 400 down 6", "scroll amount=6.0 direction=down x=700.0 y=400.0"),
            ("scroll 700 400 up", "scroll direction=up x=700.0 y=400.0"),
            ("drag 1 2 3 4", "drag to_x=3.0 to_y=4.0 x=1.0 y=2.0"),
            ("drag 1 2 3 4 5 6", "drag to_x=5.0 to_y=6.0 via=[[3.0, 4.0]] x=1.0 y=2.0"),
            ("hover 3 4", "move hover=true x=3.0 y=4.0"),
            ("open Final Cut Pro", "open app=Final Cut Pro"),
            ("menu Insert > Chart > 2D Bar", "menu path=Insert > Chart > 2D Bar"),
            ("window Left", "window place=left"),
            ("wait 2", "wait seconds=2.0"),
        ] { XCTAssertEqual(read(line), expected, line) }
    }

    func testAnythingElseIsNotAnAction() {
        for line in ["", "   ", "click", "click 3", "click the button", "choose 3 4", "type", "key", "scroll 3 4", "scroll 3 4 sideways", "drag 1 2 3", "drag 1 2 3 4 5", "hover 3", "window", "open", "Now I will click", "```"] {
            XCTAssertEqual(read(line), "nothing", line)
        }
        let area = CGRect(x: 0, y: 25, width: 1200, height: 700)
        let centered = WindowPlacement.center.frame(in: area, size: CGSize(width: 1600, height: 900))
        XCTAssertEqual(centered, area, "center placement must clamp oversized windows to the visible screen area")
    }

    func testOnlyANearMissOfOneControlIsMoved() {
        func miss(_ point: CGPoint, _ buttons: [CGRect]) -> CGPoint? {
            ControlUnderPoint.aim(point) { p in
                buttons.first { $0.contains(p) }.map { ControlUnderPoint(role: "AXButton", name: "", frame: $0, isControl: true) }
                    ?? ControlUnderPoint(role: "AXGroup", name: "", frame: .zero, isControl: false)
            }.nudged
        }
        let box = CGRect(x: 100, y: 100, width: 40, height: 20)
        XCTAssertEqual(miss(CGPoint(x: 95, y: 110), [box]), CGPoint(x: 104, y: 110))
        XCTAssertNil(miss(CGPoint(x: 110, y: 110), [box]), "already on it")
        XCTAssertNil(miss(CGPoint(x: 90, y: 110), [box]), "too far to be sure")
        XCTAssertNil(miss(CGPoint(x: 145, y: 110), [box, box.offsetBy(dx: 50, dy: 0)]), "between two, it could be either")
        XCTAssertNil(ControlUnderPoint.aim(CGPoint(x: 95, y: 110)) { _ in nil }.nudged, "an app that says nothing")
    }

    func testNamesThatSendBuyOrDelete() {
        for name in ["Send", "Send now", "Delete…", "Move to Trash", "Buy", "Post", "Publish site", "Place your order", "Discard", "Don’t Save", "Quit", "Close window"] { XCTAssertTrue(LiveSessionCoordinator.isConsequential(label: name), name) }
        for name in ["", "Save", "Reply", "Sender", "Posters ready", "Paypal", "Order by date", "Close", "How to quit smoking", "How to send a parcel abroad in five steps"] {
            XCTAssertFalse(LiveSessionCoordinator.isConsequential(label: name), name)
        }
    }

    func testOkayBeforeACorrectionIsStillACorrection() {
        XCTAssertEqual(SpokenCue.read("okay stop it"), .correct)
        XCTAssertEqual(SpokenCue.read("OK, no, the other one"), .correct)
        XCTAssertEqual(SpokenCue.read("okay, go on"), .resume)
        XCTAssertEqual(SpokenCue.read("okay"), .none)
    }
}
