import CoreGraphics
import Foundation

// MARK: - Practice Target Regions (Normalized [0, 1] in Practice Studio)

public enum PracticeFixtureTargets {
    /// Normalized bounding rects inside the interactive Practice Studio canvas (top-left origin).
    public static let exportButton = CGRect(x: 0.67, y: 0.085, width: 0.145, height: 0.095)
    public static let saveDraftButton = CGRect(x: 0.505, y: 0.085, width: 0.145, height: 0.095)
    public static let shareSendButton = CGRect(x: 0.835, y: 0.085, width: 0.13, height: 0.095)
    public static let noteEditorArea = CGRect(x: 0.28, y: 0.28, width: 0.66, height: 0.42)
    public static let calendarStandupCard = CGRect(x: 0.04, y: 0.34, width: 0.20, height: 0.16)
    public static let calendarCritiqueCard = CGRect(x: 0.04, y: 0.54, width: 0.20, height: 0.16)

    public static func circlePoints(around rect: CGRect, padding: CGFloat = 0.014, segments: Int = 24) -> [CGPoint] {
        let padded = rect.insetBy(dx: -padding, dy: -padding)
        return InkPenPhysics.ellipseControlPoints(in: padded, segments: segments)
    }
}

// MARK: - Offline Rehearsal & Interactive Steering Adapter (Zero Network, Zero Spend)

public final class RehearsalScriptAdapter: LiveModelAdapter, @unchecked Sendable {
    private let lock = NSLock()
    public private(set) var configuration: ModelConfiguration
    public private(set) var connectionHealth: ConnectionHealth = .offlineRehearsal

    private var onUpdate: (@Sendable (CommandUpdate) -> Void)?
    private var activeTask: Task<Void, Never>?
    private var nextSeq: UInt64 = 1
    /// Configurable inter-delta delay (ms) to simulate realistic incremental token streaming.
    public var deltaIntervalMS: UInt64

    public init(
        configuration: ModelConfiguration = .defaultOfflineRehearsal,
        deltaIntervalMS: UInt64 = 24
    ) {
        self.configuration = configuration
        self.deltaIntervalMS = deltaIntervalMS
    }

    public var capabilityReport: ProviderCapabilityReport {
        ProviderCapabilityReport(
            provider: .offlineRehearsal,
            modelID: configuration.modelID,
            supportsLowReasoningEffort: true,
            supportsFastServiceTier: true,
            supportsPersistentWebSocket: false,
            supportsMidTurnSteer: true,
            supportsStreamedToolArguments: true,
            supportsSpeechOutput: false,
            summary: configuration.provider.capabilityDisclosure
        )
    }

    public func setUpdateHandler(_ handler: @escaping @Sendable (CommandUpdate) -> Void) {
        lock.withLock { onUpdate = handler }
    }

    public func warmUp() async {}

    public func submitToolOutput(
        callID: String,
        outputJSON: String,
        postActionFrame: CapturedFrame?,
        observation: Observation,
        steeringRevision: UInt64,
        displayGeneration: UInt64,
        connectionNamespace: UInt64
    ) async {}

    public func cancelInFlight(steeringRevision: UInt64) async {
        await disconnect()
    }

    public func disconnect() async {
        let taskToCancel: Task<Void, Never>? = lock.withLock {
            let t = activeTask
            activeTask = nil
            return t
        }
        taskToCancel?.cancel()
    }

    public func submitInstruction(
        _ instruction: String,
        observation: Observation,
        frame: CapturedFrame?,
        deicticCrop: DeicticCropAttachment?,
        steeringRevision: UInt64,
        displayGeneration: UInt64,
        connectionNamespace: UInt64
    ) async {
        await cancelInFlight(steeringRevision: steeringRevision)

        let lower = instruction.lowercased()
        let task = Task { [weak self] in
            guard let self else { return }

            func send(_ id: String, _ kind: CommandKind, _ payload: CommandPayload, op: CommandUpdateOp = .ready) {
                guard !Task.isCancelled else { return }
                self.emit(CommandUpdate(
                    connectionNamespace: connectionNamespace, sequenceID: self.takeSeq(), commandID: id,
                    op: op, kind: kind, sourceFrameID: observation.frameID,
                    inputVideoCaptureNTPMilliseconds: observation.captureNTPMS, steeringRevision: steeringRevision,
                    displayGeneration: displayGeneration, payload: payload
                ))
            }

            func title(_ text: String) {
                send("task-\(steeringRevision)", .task, CommandPayload(taskTitle: text))
            }

            func circle(_ id: String, rect: CGRect, color: String, label: String) async {
                let points = PracticeFixtureTargets.circlePoints(around: rect, padding: 0.015, segments: 32)
                let style = InkStyle(colorHex: color, strokeWidth: 4.2, opacity: 0.94, smoothing: 0.44, speedMultiplier: 1.0)
                let chunk = 5
                for start in stride(from: 0, to: points.count, by: chunk) {
                    if start > 0 && self.deltaIntervalMS > 0 {
                        try? await Task.sleep(nanoseconds: self.deltaIntervalMS * 1_000_000)
                    }
                    guard !Task.isCancelled else { return }
                    let slice = Array(points[start...].prefix(chunk))
                    send(id, .circle, CommandPayload(points: slice, inkKind: .circle, inkStyle: style,
                        labelText: start == 0 ? label : nil, targetLabel: label), op: start == 0 ? .begin : .delta)
                }
                send(id, .circle, CommandPayload(inkKind: .circle, inkStyle: style, labelText: label, targetLabel: label))
                let anchor = CGPoint(x: rect.midX, y: min(0.95, rect.maxY + 0.045))
                send("\(id)-label", .label, CommandPayload(points: [anchor], inkKind: .label, labelText: label))
            }

            if lower.contains("clear") {
                send("clear-\(steeringRevision)", .clearAnnotations, CommandPayload())
                return
            }

            if lower.contains("send") || lower.contains("share") || lower.contains("delete") {
                let rect = PracticeFixtureTargets.shareSendButton
                title("Preparing external action")
                await circle("ink-send-\(steeringRevision)", rect: rect, color: "#F59E0B", label: "Share & Send (requires review)")
                send("confirm-send-\(steeringRevision)", .click, CommandPayload(
                    points: [CGPoint(x: rect.midX, y: rect.midY)], elementToken: observation.elementToken ?? "btn-share-send",
                    targetLabel: "Send Report", requiresReview: true,
                    reviewSummary: "Click \"Share & Send\" to send the current draft externally?"
                ))
                return
            }

            if lower.contains("type") || lower.contains("write") {
                let rect = PracticeFixtureTargets.noteEditorArea
                var payload = CommandPayload(points: [CGPoint(x: rect.midX, y: rect.midY)], text: "",
                    elementToken: observation.elementToken ?? "editor-draft", targetLabel: "Draft Note", beginsTyping: true)
                title("Typing into draft")
                send("type-\(steeringRevision)", .text, payload, op: .begin)
                try? await Task.sleep(nanoseconds: self.deltaIntervalMS * 1_000_000)
                payload.text = instruction.range(of: "type ", options: .caseInsensitive).map {
                    String(instruction[$0.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                } ?? "Launch checklist verified on macOS 27."
                send("type-\(steeringRevision)", .text, payload)
                return
            }

            let isOtherOrSave = lower.contains("other") || lower.contains("save") || lower.contains("draft")
            if lower.contains("click") {
                let rect = isOtherOrSave ? PracticeFixtureTargets.saveDraftButton : PracticeFixtureTargets.exportButton
                let label = isOtherOrSave ? "Save Draft" : "Export PDF"
                let point = deicticCrop?.normalizedPoint ?? CGPoint(x: rect.midX, y: rect.midY)
                title("Clicking \(label)")
                var payload = CommandPayload(points: [point], targetLabel: label)
                send("move-\(steeringRevision)", .move, payload)
                try? await Task.sleep(nanoseconds: self.deltaIntervalMS * 2_000_000)
                payload.elementToken = observation.elementToken ?? (isOtherOrSave ? "btn-save-draft" : "btn-export-pdf")
                send("click-\(steeringRevision)", .click, payload)
                return
            }

            let isCalendar = lower.contains("calendar") || lower.contains("standup") || lower.contains("critique")

            let rect: CGRect
            let color: String
            let label: String
            let taskTitle: String
            if let deictic = deicticCrop {
                rect = CGRect(
                    x: max(0, deictic.normalizedPoint.x - 0.07),
                    y: max(0, deictic.normalizedPoint.y - 0.05),
                    width: 0.14,
                    height: 0.10
                )
                color = "#3B82F6"
                label = "Pointed target"
                taskTitle = "Circling pointed target"
            } else if isCalendar {
                let critique = lower.contains("critique")
                rect = critique ? PracticeFixtureTargets.calendarCritiqueCard : PracticeFixtureTargets.calendarStandupCard
                color = "#6366F1"
                label = critique ? "Design Critique · 2:00 PM" : "Team Standup · 10:30 AM"
                taskTitle = critique ? "Circling Design Critique" : "Circling Team Standup"
            } else if isOtherOrSave {
                rect = PracticeFixtureTargets.saveDraftButton
                color = "#10B981"
                label = "Save Draft"
                taskTitle = "Circling Save Draft"
            } else {
                rect = PracticeFixtureTargets.exportButton
                color = "#3B82F6"
                label = "Export PDF"
                taskTitle = "Circling Export PDF"
            }

            title(taskTitle)
            await circle("circle-\(steeringRevision)-\(isOtherOrSave ? "save" : "export")",
                         rect: rect, color: color, label: label)
        }
        lock.withLock { activeTask = task }
    }

    private func takeSeq() -> UInt64 {
        lock.withLock {
            let s = nextSeq
            nextSeq += 1
            return s
        }
    }

    private func emit(_ update: CommandUpdate) {
        let handler = lock.withLock { onUpdate }
        handler?(update)
    }
}
