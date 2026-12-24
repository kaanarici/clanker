import Foundation

public struct CapturedFrame: Sendable {
    public let frameID: UInt64
    /// A previous upload with identical pixels. Retain this frame's own identity for grounding.
    var identicalPreloadID: UInt64?
    public let width: Int
    public let height: Int
    public let jpegData: Data?

    public init(frameID: UInt64, width: Int, height: Int, jpegData: Data? = nil) {
        self.frameID = frameID
        self.width = width
        self.height = height
        self.jpegData = jpegData
    }
}
