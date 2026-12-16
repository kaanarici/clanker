import ComputahLiveUI
import SwiftUI
import XCTest

final class StopGlyphTests: XCTestCase {
    @MainActor func testGlyphStaysSquareAndCenteredThroughFractionalMotion() throws {
        _ = NSApplication.shared
        for diameter: CGFloat in [20, 32] {
            for scale: CGFloat in [1, 2] {
                for scheme in [ColorScheme.light, .dark] {
                    var widths = [CGFloat]()
                    for step in 0...16 {
                        let button = LiveStopButton(diameter: diameter) {}
                            .padding([.leading, .top], 8 + CGFloat(step) / 16)
                            .frame(width: diameter + 18, height: diameter + 18, alignment: .topLeading)
                            .environment(\.displayScale, scale).environment(\.colorScheme, scheme)
                        let renderer = ImageRenderer(content: button)
                        renderer.scale = scale
                        let image = NSBitmapImageRep(cgImage: try XCTUnwrap(renderer.cgImage))
                        let mid = image.pixelsWide / 2
                        // Measure the two center lines relative to the opaque face, excluding its shadow.
                        for vertical in [false, true] {
                            var face = [CGFloat](), ink = [CGFloat]()
                            for i in 0..<image.pixelsWide {
                                let sample = image.colorAt(x: vertical ? mid : i, y: vertical ? i : mid)
                                let color = try XCTUnwrap(sample?.usingColorSpace(.sRGB))
                                guard color.alphaComponent > 0.6 else { continue }
                                face.append(CGFloat(i))
                                // Weight antialiased edges so a tiny color change can't flip an entire pixel.
                                let weight = scheme == .dark ? (1 - color.redComponent) / 0.91 : color.redComponent
                                ink.append(weight > 0.25 ? weight : 0)  // Exclude the glyph’s drop shadow.
                            }
                            let width = ink.reduce(0, +)
                            let center = zip(face, ink).map(*).reduce(0, +) / width
                            let target = try (XCTUnwrap(face.first) + XCTUnwrap(face.last)) / 2
                            XCTAssertEqual(width, diameter * scale * 0.36, accuracy: 1)
                            XCTAssertEqual(center, target, accuracy: 0.1)
                            widths.append(width)
                        }
                    }
                    let spread = try XCTUnwrap(widths.max()) - XCTUnwrap(widths.min())
                    XCTAssertLessThan(spread, 0.1, "\(diameter)pt, \(scale)×, \(scheme)")
                }
            }
        }
    }
}
