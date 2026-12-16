import SwiftUI
import XCTest
@testable import ComputahLiveUI

/// The glyphs that sit on the pill's and composer's round ends must be optically centred in their
/// frames, or the careful end-cap placement around them is undone.
@MainActor
final class OpticalAlignmentTests: XCTestCase {
    private func inkCentreOffset(_ v: some View, _ side: CGFloat) -> CGVector {
        let r = ImageRenderer(content: v.frame(width: side, height: side).foregroundStyle(.black))
        r.scale = 8
        guard let img = r.cgImage, let data = img.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return CGVector(dx: 99, dy: 99) }
        let bpr = img.bytesPerRow, bpp = img.bitsPerPixel / 8
        var minX = Int.max, minY = Int.max, maxX = -1, maxY = -1
        for y in 0..<img.height { for x in 0..<img.width where p[y * bpr + x * bpp + 3] > 60 {
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
        } }
        return CGVector(dx: CGFloat(minX + maxX + 1) / 16 - side / 2, dy: CGFloat(minY + maxY + 1) / 16 - side / 2)
    }

    func testEndCapGlyphsAreOpticallyCentred() {
        let glyphs: [(String, AnyView, CGFloat)] = [
            ("mic", AnyView(Image(systemName: "mic").font(.system(size: 18, weight: .light))), 28),
            ("muted", AnyView(Image(systemName: "mic.slash.fill").font(.system(size: 13.5 * 0.9, weight: .medium))), 21.6),
            ("pill mic", AnyView(Image(systemName: "mic.fill").font(.system(size: 13.5 * 0.85, weight: .medium))), 21.6),
        ]
        for (name, view, side) in glyphs {
            let d = inkCentreOffset(view, side)
            XCTAssertLessThan(abs(d.dx), 0.35, "\(name) sits \(d.dx)pt off centre horizontally")
            XCTAssertLessThan(abs(d.dy), 0.35, "\(name) sits \(d.dy)pt off centre vertically")
        }
    }

    /// Outer radius = inner radius + padding: the pill's mic stays inside the 10pt circle that Stop fills
    /// at the pill's other end (pill radius 15, padding 5).
    func testPillMicStaysInsideTheEndCapCircle() {
        let side: CGFloat = 21.6
        for name in ["mic.fill", "mic.slash.fill"] {
            let r = ImageRenderer(content: Image(systemName: name).font(.system(size: 13.5 * 0.85, weight: .medium))
                .frame(width: side, height: side).foregroundStyle(.black))
            r.scale = 8
            guard let img = r.cgImage, let data = img.dataProvider?.data, let p = CFDataGetBytePtr(data) else { return XCTFail("no render") }
            let bpr = img.bytesPerRow, bpp = img.bitsPerPixel / 8, c = side * 4
            var reach: CGFloat = 0
            for y in 0..<img.height { for x in 0..<img.width where p[y * bpr + x * bpp + 3] > 60 {
                reach = max(reach, hypot(CGFloat(x) + 0.5 - c, CGFloat(y) + 0.5 - c) / 8)
            } }
            XCTAssertLessThanOrEqual(reach, 10, "\(name) reaches \(reach)pt from the end cap's centre")
        }
    }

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
