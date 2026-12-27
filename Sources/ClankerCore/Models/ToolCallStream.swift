import Foundation

/// The turn a tool call belongs to: steering revision, display generation, connection and screenshot.
struct TurnContext {
    var rev: UInt64 = 0
    var dispGen: UInt64 = 0
    var ns: UInt64 = 1
    var obs: Observation?
}

/// One reply's function calls and their outputs. The outputs go back together once every call has one.
struct ToolCallBatch<Output> {
    var callIDs: [String] = []
    var tools: [String: TerraToolName] = [:]
    var outputs: [String: Output] = [:]
    var finished = false
    /// The lines of each `act` script, by its own ID.
    var lines: [String: [String]] = [:]

    /// The reply finished streaming and every call has its output.
    var isReady: Bool { finished && callIDs.allSatisfy { outputs[$0] != nil } }

    /// Calls after `callID` in this reply whose results carry a screenshot.
    func screenshotCalls(after callID: String) -> [String] {
        callIDs.drop(while: { $0 != callID }).dropFirst()
            .filter { tools[$0].map(TerraToolCatalog.screenshotTools.contains) ?? false }
    }

    /// The screenshot calls after `callID` in its reply; empty for an unknown call or after `timeoutMS`. A step that
    /// worked only needs to know that one follows, and goes on at once. One that failed needs `all` of them, to skip
    /// them, so it waits until the model has finished writing: nothing could be sent back before then anyway.
    static func laterActions(after callID: String, all: Bool, timeoutMS: Int, batch: (String) -> ToolCallBatch?) async -> [String] {
        let deadline = LiveClock.monotonicNanoseconds() + UInt64(timeoutMS) * 1_000_000
        while true {
            guard let b = batch(callID) else { return [] }
            let later = b.screenshotCalls(after: callID)
            if b.finished || !all && !later.isEmpty { return later }
            guard LiveClock.monotonicNanoseconds() < deadline, !Task.isCancelled else { return later }
            try? await Task.sleep(nanoseconds: 3_000_000)
        }
    }
}

/// One parser per adapter, mutated under the adapter's lock. Transport-specific
/// response ordering and acknowledgement batches stay with the adapter.
struct ToolCallStream {
    private var nextSeq: UInt64 = 1
    private var openCalls: [String: OpenCall] = [:]

    /// Whether the model gives positions in pixels of its screenshot instead of fractions of it.
    var pixels = false
    private func unit(_ ctx: TurnContext) -> CGSize {
        guard pixels, let size = ctx.obs?.transform.imagePixelSize, size.width > 0, size.height > 0 else { return CGSize(width: 1, height: 1) }
        return size
    }

    /// No position, size or count a model means is larger.
    static let largest = 1_000_000.0

    /// A position as a fraction of the screenshot. Nil a hundred screens away: a line there takes forever to draw.
    private func place(_ x: Double, _ y: Double, _ ctx: TurnContext) -> CGPoint? {
        let unit = self.unit(ctx)
        guard let x = (x / unit.width).within(100), let y = (y / unit.height).within(100) else { return nil }
        return CGPoint(x: x, y: y)
    }

    private func places(_ raw: Any?, _ ctx: TurnContext) -> [CGPoint] {
        ((raw as? [[NSNumber]]) ?? []).compactMap { $0.count >= 2 ? place($0[0].doubleValue, $0[1].doubleValue, ctx) : nil }
    }

    struct OpenCall {
        let callID: String
        let tool: TerraToolName
        let responseID: String
        let ctx: TurnContext
        var kind: CommandKind
        var args = ""
        /// Each look at `args` reads all of it. From 32 KB on it has to grow by a sixteenth first; the finished call is read whole anyway.
        var nextLook = 0
        var emittedPoints = 0
        var emittedText = 0
        var emittedStrokes = 0
        var scannedStrokes = 0
        var scannedWidgetBlocks = 0
        var parsedWidgetBlocks: [WidgetBlock] = []
        /// A line of its script that is no action. Nothing after it runs.
        var stopped = false

        /// Takes in what arrived; false while a look at it would be too soon.
        mutating func add(_ delta: String) -> Bool {
            guard args.utf8.count < 8 << 20 else { return false }   // Endless, it would fill the memory.
            args += delta
            let size = args.utf8.count
            guard size >= nextLook else { return false }
            nextLook = size < 32_768 ? 0 : size + size / 16
            return true
        }
    }

    /// One line of a script: an action, or the reason there is none.
    struct ScriptStep {
        let call: OpenCall
        var args: [String: Any] = [:]
        var problem: String?
    }

    mutating func reset() { openCalls.removeAll() }

    func responseID(for itemID: String) -> String? { openCalls[itemID]?.responseID }

    mutating func update(_ call: OpenCall, _ op: CommandUpdateOp, id: String? = nil, kind: CommandKind? = nil,
                        payload: CommandPayload = CommandPayload(), acknowledges: Bool = true) -> CommandUpdate {
        defer { nextSeq += 1 }
        var payload = payload
        payload.toolCallID = acknowledges ? call.callID : nil
        return CommandUpdate(
            connectionNamespace: call.ctx.ns,
            sequenceID: nextSeq,
            commandID: id ?? call.callID,
            op: op,
            kind: kind ?? call.kind,
            sourceFrameID: call.ctx.obs?.frameID ?? 0,
            steeringRevision: call.ctx.rev,
            displayGeneration: call.ctx.dispGen,
            payload: payload
        )
    }

    mutating func begin(itemID: String, callID: String, tool: TerraToolName, responseID: String, context: TurnContext) -> [CommandUpdate] {
        let call = OpenCall(callID: callID, tool: tool, responseID: responseID, ctx: context, kind: tool.commandKind)
        openCalls[itemID] = call
        // Only tools with a live preview (pointer target, typed text) announce themselves early.
        guard [.move, .click, .drag, .scroll, .type].contains(tool) else { return [] }
        return [update(call, .begin)]
    }

    mutating func ingest(itemID: String, delta: String) -> [CommandUpdate] {
        guard var call = openCalls[itemID], call.tool != .act else { return [] }
        defer { openCalls[itemID] = call }
        guard call.add(delta) else { return [] }
        switch call.tool {
        case .ink:
            let res = PartialToolArgumentExtractor.extractCompletedObjectsWithCount(named: "strokes", from: call.args, skipping: call.scannedStrokes)
            call.scannedStrokes = res.scanned
            return newStrokes(&call, res.objects)
        case .move, .click, .drag, .scroll:
            guard call.emittedPoints == 0,
                  let x = PartialToolArgumentExtractor.extractNumber(named: "x", from: call.args),
                  let y = PartialToolArgumentExtractor.extractNumber(named: "y", from: call.args),
                  let at = place(x, y, call.ctx)
            else { return [] }
            call.emittedPoints = 1
            return [update(call, .delta, payload: CommandPayload(points: [at]))]
        case .type:
            guard let text = PartialToolArgumentExtractor.extractPartialString(named: "text", from: call.args),
                  text.value.count > call.emittedText
            else { return [] }
            let fresh = String(text.value.dropFirst(call.emittedText))
            call.emittedText = text.value.count
            return [update(call, .delta, payload: CommandPayload(text: fresh))]
        case .showWidget:
            // Stream the glass card + each completed native SwiftUI block as it arrives — never raw HTML/JSON.
            let titleField = PartialToolArgumentExtractor.extractPartialString(named: "title", from: call.args)
            let title = titleField?.isComplete == true ? titleField?.value : nil
            let res = PartialToolArgumentExtractor.extractCompletedObjectsWithCount(named: "blocks", from: call.args, skipping: call.scannedWidgetBlocks)
            call.scannedWidgetBlocks = res.scanned
            if !res.objects.isEmpty {
                call.parsedWidgetBlocks.append(contentsOf: WidgetBlock.decode(all: res.objects))
            }
            let parsedBlocks = call.parsedWidgetBlocks
            let positioned = PartialToolArgumentExtractor.hasTopLevelKey("blocks", in: call.args)
                || PartialToolArgumentExtractor.hasTopLevelKey("html", in: call.args)
            let hasNewTitle = call.emittedPoints == 0 && positioned && (title?.isEmpty == false)
            let hasNewBlocks = parsedBlocks.count > call.emittedStrokes
            guard hasNewTitle || hasNewBlocks else { return [] }
            let x = PartialToolArgumentExtractor.extractNumber(named: "x", from: call.args)
            let y = PartialToolArgumentExtractor.extractNumber(named: "y", from: call.args)
            call.emittedPoints = 1
            call.emittedStrokes = parsedBlocks.count
            let at = x.flatMap { x in y.flatMap { place(x, $0, call.ctx) } }
            var p = CommandPayload(points: [at ?? CGPoint(x: 0.5, y: 0.5)])
            p.widgetTitle = title
            if !parsedBlocks.isEmpty { p.widgetBlocks = parsedBlocks }
            // Top-level id only: a nested control id is never a panel identity.
            if let id = PartialToolArgumentExtractor.extractPartialString(named: "id", from: call.args), id.isComplete {
                p.drawingID = id.value.isEmpty ? nil : id.value
            }
            if let w = PartialToolArgumentExtractor.extractNumber(named: "width", from: call.args),
               let h = PartialToolArgumentExtractor.extractNumber(named: "height", from: call.args) {
                p.widgetSize = CGSize(width: w, height: h)
            }
            return [update(call, .delta, payload: p)]
        default:
            return []
        }
    }

    /// One ready command per not-yet-emitted stroke. Strokes don't answer the call; the call's own ready does.
    private mutating func newStrokes(_ call: inout OpenCall, _ freshStrokes: [[String: Any]]) -> [CommandUpdate] {
        guard !freshStrokes.isEmpty else { return [] }
        let baseIndex = call.emittedStrokes
        let fresh = freshStrokes.enumerated().map { offset, stroke -> CommandUpdate in
            let shape = (stroke["shape"] as? String)?.lowercased()
            let points = places(stroke["points"], call.ctx)
            func num(_ key: String) -> CGFloat? { (stroke[key] as? NSNumber)?.doubleValue.within(Self.largest).map { CGFloat($0) } }
            let color = InkColor.normalize(stroke["color"] as? String)
            let highlight = shape == "highlight"
            // A highlighter is a broad translucent yellow marker unless told otherwise.
            var style = InkStyle(colorHex: color ?? (highlight ? InkColor.named["yellow"]! : InkStyle().colorHex))
            if highlight { style.strokeWidth = 18; style.opacity = 0.45 }
            // Dashes are as long as the line is wide: a hair of a line has too many to draw.
            if let w = num("width"), w > 0 { style.strokeWidth = max(0.25, w) }
            let opacity = num("opacity").map { min(1, max(0, $0)) }
            if let opacity { style.opacity = opacity }
            let styleName = stroke["style"] as? String
            if let dash = styleName.flatMap(InkDash.init(rawValue:)) { style.dash = dash }
            var p = CommandPayload(points: points, inkKind: Self.inkPrimitive(shape), inkStyle: style)
            p.highlighter = highlight
            p.drawingID = (stroke["id"] as? String)?.trimmingCharacters(in: .whitespaces).nilIfEmpty
            p.requestedColorHex = color
            p.requestedOpacity = opacity
            p.labelStyle = styleName.flatMap(LabelStyle.init(rawValue:))
            p.fillHex = InkColor.normalize(stroke["fill"] as? String)
            p.labelText = (stroke["text"] as? String).map { String($0.prefix(4_000)) }
            // Below 6 pt no display renders text that can be read; far above, a panel tries every size down to one that fits.
            p.labelFontSize = num("size").map { min(400, max(6, $0)) }
            p.labelFontName = (stroke["font"] as? String)?.trimmingCharacters(in: .whitespaces).nilIfEmpty
            p.labelWeight = (stroke["weight"] as? String).flatMap(LabelWeight.init(rawValue:))
            p.cornerRadius = num("radius").map { max(0, $0) }
            if shape == "eraser", let w = num("width"), w > 0 { p.eraserRadius = w / 2 }
            return update(call, .ready, id: "\(call.callID)/\(baseIndex + offset)", kind: Self.inkCommandKind(shape),
                          payload: p, acknowledges: false)
        }
        call.emittedStrokes += freshStrokes.count
        return fresh
    }

    /// The lines of an `act` script completed since last asked, each as a call of its own.
    mutating func newLines(itemID: String, delta: String) -> [ScriptStep] {
        guard var call = openCalls[itemID], call.tool == .act else { return [] }
        defer { openCalls[itemID] = call }
        guard call.add(delta), let script = PartialToolArgumentExtractor.extractPartialString(named: "script", from: call.args) else { return [] }
        return Self.lines(&call, script.value, finished: script.isComplete)
    }

    static func lines(_ call: inout OpenCall, _ script: String, finished: Bool) -> [ScriptStep] {
        var all = script.components(separatedBy: "\n")
        if !finished { all.removeLast() }
        guard !call.stopped, all.count > call.emittedStrokes else { return [] }
        var steps: [ScriptStep] = []
        for n in call.emittedStrokes..<all.count {
            let line = all[n].trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("```") { continue }
            let parsed = ActScript.parse(all[n])
            let step = OpenCall(callID: "\(call.callID)/\(n + 1)", tool: parsed?.0 ?? .status, responseID: call.responseID, ctx: call.ctx,
                                kind: (parsed?.0 ?? .status).commandKind)
            if let parsed {
                steps.append(ScriptStep(call: step, args: parsed.1))
            } else {
                // Usually the second line of a text. Running what follows could press Return on half a message.
                call.stopped = true
                steps.append(ScriptStep(call: step, problem: "“\(line.prefix(40))” is no action, so it and every line after it were not done. "
                    + "Write a line break inside a text as \\n."))
                break
            }
        }
        call.emittedStrokes = all.count
        return steps
    }

    mutating func take(_ itemID: String) -> OpenCall? { openCalls.removeValue(forKey: itemID) }

    mutating func finish(_ input: OpenCall, args: [String: Any]) -> [CommandUpdate] {
        var call = input
        func num(_ key: String) -> Double? { (args[key] as? NSNumber)?.doubleValue.within(Self.largest) }
        /// A display's ID can be larger than any other number here.
        func display() -> UInt32? { (args["display"] as? NSNumber).flatMap { UInt32(exactly: $0.doubleValue.rounded()) } }
        func str(_ key: String) -> String? {
            guard let s = (args[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
            return s
        }
        func point(_ xKey: String, _ yKey: String) -> CGPoint? {
            guard let x = num(xKey), let y = num(yKey) else { return nil }
            return place(x, y, input.ctx)
        }

        var kind = call.kind
        var points = [point("x", "y")].compactMap { $0 }
        var p = CommandPayload()
        var strokes: [CommandUpdate] = []
        switch call.tool {
        case .move:
            if args["hover"] as? Bool == true { kind = .hover }
            p.labelText = str("label")
        case .confirm:
            p.labelText = str("label")
            let unit = self.unit(call.ctx)
            if let w = num("width").map({ $0 / unit.width }), let h = num("height").map({ $0 / unit.height }), w > 0, h > 0, let center = points.first {
                p.targetRect = CGRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h)
            }
        case .click:
            kind = str("button") == "right" ? .rightClick : ((num("count") ?? 1) >= 2 ? .doubleClick : .click)
            p.activateTarget = args["focus"] as? Bool ?? false
            p.option = str("option")
            p.heldKey = str("held")
        case .drag:
            points += places(args["via"], call.ctx)
            points += [point("to_x", "to_y")].compactMap { $0 }
        case .scroll:
            p.scrollDirection = str("direction")
            p.scrollAmount = num("amount")
        case .type:
            p.text = args["text"] as? String
            // Models send 0,0 or -1,-1 to mean "no point": the menu bar corner or off the screenshot, never a field.
            if let pt = points.first, pt == .zero || !(0...1).contains(pt.x) || !(0...1).contains(pt.y) { points = [] }
            p.submitAfterTyping = args["submit"] as? Bool ?? false
        case .key:
            p.hotkeyChord = str("keys")
        case .ink:
            let allStrokes = (args["strokes"] as? [[String: Any]]) ?? []
            strokes = newStrokes(&call, Array(allStrokes.dropFirst(call.scannedStrokes)))
            points = []
        case .look:
            p.targetDisplayID = display()
        case .wait:
            p.durationMS = Int(min(30, max(0, num("seconds") ?? 1)) * 1000)
        case .open:
            p.text = str("app")
        case .window:
            p.text = str("place")
        case .menu:
            p.text = str("path")
            p.targetLabel = p.text
        case .clear:
            p.clearIDs = (args["ids"] as? [String]).map { $0.map { $0.trimmingCharacters(in: .whitespaces) } }
            p.clearAll = args["all"] as? Bool ?? false
            p.targetDisplayID = display()
        case .status:
            p.taskTitle = str("title")
        case .cancelConfirm:
            break
        case .showWidget:
            p.drawingID = str("id")
            p.widgetTitle = str("title") ?? "Interactive view"
            let rawBlocks = (args["blocks"] as? [[String: Any]]) ?? []
            let decodedBlocks = WidgetBlock.decode(all: rawBlocks)
            if !decodedBlocks.isEmpty { p.widgetBlocks = decodedBlocks }
            p.widgetHTML = args["html"] as? String ?? ""
            if let w = num("width"), let h = num("height") {
                p.widgetSize = CGSize(width: w, height: h)
            }
            // Always send final anchor point even if a building preview already emitted one.
            call.emittedPoints = 0
        case .spawnHelper:
            p.helperName = str("name") ?? "Helper"
            p.helperTask = str("task") ?? ""
        case .stopHelper:
            p.helperID = str("helper_id")
        case .steerHelper:
            p.helperName = str("name")
            p.helperTask = str("text")
        case .act:
            break
        }
        // Bind the decision to the final call; streamed deltas can only preview it.
        // A nullable tool field can be present even when no review was requested.
        // Keep blank or malformed requests guarded. Local shortcut checks run independently.
        if [.click, .type, .key, .drag, .menu].contains(call.tool), let review = args["review"], !(review is NSNull) {
            p.requiresReview = true
            p.reviewSummary = str("review")
        }
        p.points = Array(points.dropFirst(call.emittedPoints))
        return strokes + [update(call, .ready, kind: kind, payload: p)]
    }

    private static func inkCommandKind(_ shape: String?) -> CommandKind {
        switch shape {
        case "eraser": return .eraseInk
        case "label": return .label
        case "circle": return .circle
        case "frost": return .frost
        case "panel": return .platter
        case "highlight": return .polyline
        default: return .ink
        }
    }

    private static func inkPrimitive(_ shape: String?) -> InkPrimitiveKind {
        if shape == "highlight" { return .polyline }
        return shape.flatMap(InkPrimitiveKind.init(rawValue:)) ?? .polyline
    }

    mutating func cancel(responseID: String?) -> [CommandUpdate] {
        let matching = openCalls.filter { responseID == nil || $0.value.responseID == responseID }
        return matching.keys.compactMap { openCalls.removeValue(forKey: $0) }.map { update($0, .cancelled) }
    }
}
