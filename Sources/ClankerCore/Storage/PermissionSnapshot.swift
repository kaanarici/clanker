import ApplicationServices
import AVFoundation
import CoreGraphics

public struct PermissionSnapshot: Equatable, Codable, Sendable {
    public let screenRecordingGranted: Bool
    public let accessibilityGranted: Bool
    public let microphoneGranted: Bool

    public static func currentReadOnly() -> PermissionSnapshot {
        PermissionSnapshot(
            screenRecordingGranted: CGPreflightScreenCaptureAccess(),
            accessibilityGranted: AXIsProcessTrusted(),
            microphoneGranted: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        )
    }
}
