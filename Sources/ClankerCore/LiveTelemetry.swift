import Foundation

public struct LiveTelemetrySnapshot: Equatable, Codable, Sendable {
    public var capturedFrames: UInt64 = 0
    public var droppedFrames: UInt64 = 0
    public var dispatchedFrames: UInt64 = 0
    public var acceptedCommands: UInt64 = 0
    public var executedActions: UInt64 = 0
    public var staleCommandsRejected: UInt64 = 0
    public var duplicateCompletionsRejected: UInt64 = 0
    public var steeringInterruptions: UInt64 = 0
    public var physicalTakeovers: UInt64 = 0
    public var clicks: UInt64 = 0
    public var keyPresses: UInt64 = 0
    public var charactersTyped: UInt64 = 0
    public var lastPictureAgeMS: Double = 0
    public var lastFirstVisibleMarkMS: Double = 0
    public var lastSteeringCancelMS: Double = 0
    public var renderFPS: Double = 60.0
    public var timingSamples: [CommandTimingSample] = []
    public var steeringCancelSamplesMS: [Double] = []
    public var renderFrameSamplesMS: [Double] = []

    public init() {}

    public static func percentile(_ values: [Double], p: Double) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let idx = min(sorted.count - 1, max(0, Int(ceil(p * Double(sorted.count))) - 1))
        return sorted[idx]
    }

}

public struct CommandTimingSample: Equatable, Codable, Sendable {
    public let commandID: String
    public let kind: CommandKind
    public let captureToReadyMS: Double
    public let readyToStartMS: Double
    public let executionMS: Double
    public let pictureAgeAtResponseMS: Double
}

public struct SessionEventRecord: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let timestampNS: UInt64
    public let category: String
    public let summary: String

    public init(category: String, summary: String, timestampNS: UInt64 = LiveClock.monotonicNanoseconds()) {
        self.id = UUID()
        self.timestampNS = timestampNS
        self.category = category
        self.summary = summary
    }
}
