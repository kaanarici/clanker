import Foundation

/// Discard image bytes before copying a snapshot to the wire encoder. Preserve tool
/// call IDs, results and text so a follow-up can still reference earlier steps.
struct HTTPConversation {
    typealias Turn = HTTPStreamingModelAdapter.HistoryTurn
    private var turns: [Turn] = []
    private var imageTurns: [Int] = []

    var endsInToolResults: Bool {
        if case .toolResults = turns.last { return true }
        return false
    }

    mutating func append(_ turn: Turn) {
        switch turn {
        case .user(_, let images, _) where !images.isEmpty:
            imageTurns.append(turns.count)
        case .toolResults(let results) where results.contains(where: { $0.postActionJPEG != nil }):
            imageTurns.append(turns.count)
        default: break
        }
        turns.append(turn)
    }

    mutating func snapshot(keepingImagesIn limit: Int) -> [Turn] {
        while imageTurns.count > max(1, limit) {
            let index = imageTurns.removeFirst()
            switch turns[index] {
            case .user(let text, _, _):
                turns[index] = .user(text: text, images: [], omitted: true)
            case .toolResults(var records):
                for i in records.indices where records[i].postActionJPEG != nil {
                    records[i].postActionJPEG = nil
                    records[i].omittedImage = true
                }
                turns[index] = .toolResults(records)
            case .assistant: break
            }
        }
        return turns
    }

    /// Nothing yet but the request itself.
    var isNew: Bool { turns.count < 2 }

    mutating func removeAll() { self = HTTPConversation() }
}

struct HTTPRequestBody {
    typealias HistoryTurn = HTTPConversation.Turn
    let configuration: ModelConfiguration
    let instructions: String
    let allowHelpers: Bool

    func encode(_ turns: [HistoryTurn]) -> [String: Any] {
        switch HTTPProviderDialect.dialect(for: configuration.provider) {
        case .anthropicMessages: return buildAnthropicBody(turns: turns)
        case .geminiGenerateContent: return buildGeminiBody(turns: turns)
        case .openAIChatCompletions: return buildOpenAIChatBody(turns: turns)
        }
    }

    private func buildAnthropicBody(turns: [HistoryTurn]) -> [String: Any] {
        var messages: [[String: Any]] = []
        for turn in turns {
            switch turn {
            case .user(let text, let images, let omitted):
                var blocks: [[String: Any]] = [["type": "text", "text": text]]
                if !omitted {
                    for jpeg in images {
                        blocks.append([
                            "type": "image",
                            "source": [
                                "type": "base64",
                                "media_type": "image/jpeg",
                                "data": jpeg.base64EncodedString()
                            ]
                        ])
                    }
                } else {
                    blocks.append(["type": "text", "text": "[earlier screenshot omitted]"])
                }
                messages.append(["role": "user", "content": blocks])

            case .assistant(let text, let calls):
                var blocks: [[String: Any]] = []
                if let text, !text.isEmpty {
                    blocks.append(["type": "text", "text": text])
                }
                for call in calls {
                    blocks.append([
                        "type": "tool_use",
                        "id": call.callID,
                        "name": call.tool.rawValue,
                        "input": call.parsedArguments
                    ])
                }
                if !blocks.isEmpty {
                    messages.append(["role": "assistant", "content": blocks])
                }

            case .toolResults(let records):
                var blocks: [[String: Any]] = []
                for rec in records {
                    let text = rec.outputJSON + (rec.desktopContext.map { "\n" + $0 } ?? "")
                    var content: [[String: Any]] = [["type": "text", "text": text]]
                    if let jpeg = rec.postActionJPEG {
                        content.append([
                            "type": "image",
                            "source": [
                                "type": "base64",
                                "media_type": "image/jpeg",
                                "data": jpeg.base64EncodedString()
                            ]
                        ])
                    } else if rec.omittedImage {
                        content.append(["type": "text", "text": "[earlier screenshot omitted]"])
                    }
                    blocks.append([
                        "type": "tool_result",
                        "tool_use_id": rec.callID,
                        "content": content
                    ])
                }
                if !blocks.isEmpty {
                    messages.append(["role": "user", "content": blocks])
                }
            }
        }
        return [
            "model": configuration.modelID,
            "max_tokens": 4096,
            "stream": true,
            "system": instructions,
            "tools": HTTPProviderDialect.anthropicTools(includeHelpers: allowHelpers),
            "messages": messages
        ]
    }

    private func buildGeminiBody(turns: [HistoryTurn]) -> [String: Any] {
        var contents: [[String: Any]] = []
        for turn in turns {
            switch turn {
            case .user(let text, let images, let omitted):
                var parts: [[String: Any]] = [["text": text]]
                if !omitted {
                    for jpeg in images {
                        parts.append([
                            "inline_data": [
                                "mime_type": "image/jpeg",
                                "data": jpeg.base64EncodedString()
                            ]
                        ])
                    }
                } else {
                    parts.append(["text": "[earlier screenshot omitted]"])
                }
                contents.append(["role": "user", "parts": parts])

            case .assistant(let text, let calls):
                var parts: [[String: Any]] = []
                if let text, !text.isEmpty {
                    parts.append(["text": text])
                }
                for call in calls {
                    var part: [String: Any] = [
                        "functionCall": [
                            "name": call.tool.rawValue,
                            "args": call.parsedArguments
                        ]
                    ]
                    if let sig = call.thoughtSignature, !sig.isEmpty {
                        part["thoughtSignature"] = sig
                    }
                    parts.append(part)
                }
                if !parts.isEmpty {
                    contents.append(["role": "model", "parts": parts])
                }

            case .toolResults(let records):
                var parts: [[String: Any]] = []
                var trailingContext: String?
                var trailingImages: [Data] = []
                for rec in records {
                    let parsed = (try? JSONSerialization.jsonObject(with: Data(rec.outputJSON.utf8)) as? [String: Any])
                        ?? ["result": rec.outputJSON]
                    parts.append([
                        "functionResponse": [
                            "name": rec.tool.rawValue,
                            "response": parsed
                        ]
                    ])
                    if let ctx = rec.desktopContext, !ctx.isEmpty { trailingContext = ctx }
                    if let jpeg = rec.postActionJPEG { trailingImages.append(jpeg) }
                }
                if let trailingContext {
                    parts.append(["text": trailingContext])
                }
                if !records.contains(where: \.omittedImage) {
                    for jpeg in trailingImages {
                        parts.append([
                            "inline_data": [
                                "mime_type": "image/jpeg",
                                "data": jpeg.base64EncodedString()
                            ]
                        ])
                    }
                } else {
                    parts.append(["text": "[earlier screenshot omitted]"])
                }
                if !parts.isEmpty {
                    contents.append(["role": "user", "parts": parts])
                }
            }
        }
        return [
            "systemInstruction": ["parts": [["text": instructions]]],
            "tools": HTTPProviderDialect.geminiTools(includeHelpers: allowHelpers),
            "toolConfig": ["functionCallingConfig": ["mode": "AUTO"]],
            "contents": contents
        ]
    }

    private func buildOpenAIChatBody(turns: [HistoryTurn]) -> [String: Any] {
        var messages: [[String: Any]] = [
            ["role": "system", "content": instructions]
        ]
        for turn in turns {
            switch turn {
            case .user(let text, let images, let omitted):
                var content: [[String: Any]] = [["type": "text", "text": text]]
                if !omitted {
                    for jpeg in images {
                        content.append([
                            "type": "image_url",
                            "image_url": ["url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())"]
                        ])
                    }
                } else {
                    content.append(["type": "text", "text": "[earlier screenshot omitted]"])
                }
                messages.append(["role": "user", "content": content])

            case .assistant(let text, let calls):
                var msg: [String: Any] = ["role": "assistant"]
                msg["content"] = (text?.isEmpty == false) ? text! : NSNull()
                if !calls.isEmpty {
                    msg["tool_calls"] = calls.map { call in
                        [
                            "id": call.callID,
                            "type": "function",
                            "function": [
                                "name": call.tool.rawValue,
                                "arguments": call.rawArguments
                            ]
                        ]
                    }
                }
                messages.append(msg)

            case .toolResults(let records):
                var trailingContext: String?
                var trailingImages: [Data] = []
                for rec in records {
                    messages.append([
                        "role": "tool",
                        "tool_call_id": rec.callID,
                        "content": rec.outputJSON
                    ])
                    if let ctx = rec.desktopContext, !ctx.isEmpty { trailingContext = ctx }
                    if let jpeg = rec.postActionJPEG { trailingImages.append(jpeg) }
                }
                if trailingContext != nil || !trailingImages.isEmpty || records.contains(where: \.omittedImage) {
                    var content: [[String: Any]] = [
                        ["type": "text", "text": "Updated screen after action. Check the result. If the request is complete, reply only OK. Otherwise continue with tools." + (trailingContext.map { "\n" + $0 } ?? "")]
                    ]
                    if !records.contains(where: \.omittedImage) {
                        for jpeg in trailingImages {
                            content.append([
                                "type": "image_url",
                                "image_url": ["url": "data:image/jpeg;base64,\(jpeg.base64EncodedString())"]
                            ])
                        }
                    } else {
                        content.append(["type": "text", "text": "[earlier screenshot omitted]"])
                    }
                    messages.append(["role": "user", "content": content])
                }
            }
        }
        var body: [String: Any] = [
            "model": configuration.modelID,
            "stream": true,
            "tools": HTTPProviderDialect.openAIChatTools(includeHelpers: allowHelpers),
            "messages": messages
        ]
        // Without this most servers never say what a reply cost, and the spending limit would never be reached.
        if !configuration.isLocalEndpoint {
            body["stream_options"] = ["include_usage": true]
        }
        return body
    }
}
