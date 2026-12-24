import CoreGraphics
import Foundation
import ImageIO

public enum ScreenChange {
    private static func lumaGrid(_ jpeg: Data?) -> [UInt8]? {
        guard let jpeg, let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        return FrameChangeDetector.lumaGrid(from: image, columns: 16, rows: 16)
    }

    /// Whether two screens differ enough to re-send: a different display or desk map, or any 1/256 of the
    /// picture moving by more than `cellThreshold` levels. A ticking clock or blinking caret stays below it.
    public static func differs(_ a: (observation: Observation, frame: CapturedFrame), _ b: (observation: Observation, frame: CapturedFrame),
                               cellThreshold: Int = 10) -> Bool {
        guard a.observation.windowID == b.observation.windowID, a.observation.displayGeneration == b.observation.displayGeneration,
              a.observation.desktopContext == b.observation.desktopContext else { return true }
        if a.frame.jpegData == b.frame.jpegData { return false }
        guard let ga = lumaGrid(a.frame.jpegData), let gb = lumaGrid(b.frame.jpegData) else { return true }
        return zip(ga, gb).contains { abs(Int($0) - Int($1)) > cellThreshold }
    }
}
