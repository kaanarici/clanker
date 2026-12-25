import SwiftUI
import XCTest
@testable import ClankerUI

/// An icon inside a line of text must not disturb the line.
@MainActor
final class OpticalAlignmentTests: XCTestCase {
    /// An app's icon in the spoken line never changes the line's height, so words never hop when it appears.
    func testAppIconKeepsTheLineHeight() {
        let size: CGFloat = 13.5
        let icon = NSImage(size: NSSize(width: SpeechLine.iconSide(size), height: SpeechLine.iconSide(size)), flipped: false) { r in
            NSColor.systemBlue.setFill(); r.fill(); return true
        }
        func height(_ t: Text) -> Int {
            ImageRenderer(content: t.font(.system(size: size, weight: .medium)).fixedSize()).cgImage?.height ?? -1
        }
        let plain = height(Text(verbatim: "open Safari"))
        let withIcon = height(Text("open \(SpeechLine.appIcon(icon, fontSize: size))\u{2009}Safari"))
        XCTAssertEqual(withIcon, plain)
    }
}
