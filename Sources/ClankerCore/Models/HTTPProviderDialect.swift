import Foundation

public enum HTTPProviderDialect: String, Equatable, Sendable {
    case anthropicMessages
    case geminiGenerateContent
    case openAIChatCompletions

    public static func dialect(for provider: ModelProviderKind) -> HTTPProviderDialect {
        switch provider {
        case .anthropic: return .anthropicMessages
        case .gemini: return .geminiGenerateContent
        case .openRouter, .customCompatible, .openAIResponses, .offlineRehearsal: return .openAIChatCompletions
        }
    }

    /// Normalizes a user-supplied endpoint URL for Chat Completions or Gemini streaming.
    public static func resolvedEndpointURL(for config: ModelConfiguration, dialect: HTTPProviderDialect) -> URL? {
        let trimmed = config.endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        switch dialect {
        case .anthropicMessages:
            let base = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
            let path = base.hasSuffix("/messages") ? base : (base.hasSuffix("/v1") ? base + "/messages" : base)
            return URL(string: path)
        case .geminiGenerateContent:
            if trimmed.contains(":streamGenerateContent") {
                return URL(string: trimmed.contains("alt=sse") ? trimmed : trimmed + (trimmed.contains("?") ? "&alt=sse" : "?alt=sse"))
            }
            if trimmed.contains(":generateContent") {
                let streaming = trimmed.replacingOccurrences(of: ":generateContent", with: ":streamGenerateContent")
                return URL(string: streaming.contains("alt=sse") ? streaming : streaming + (streaming.contains("?") ? "&alt=sse" : "?alt=sse"))
            }
            let base = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
            let modelName = config.modelID.trimmingCharacters(in: .whitespacesAndNewlines)
                .replacingOccurrences(of: "^models/", with: "", options: .regularExpression)
            guard !modelName.isEmpty else { return nil }
            let encodedModel = modelName.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? modelName
            let full = base.hasSuffix("/models") ? "\(base)/\(encodedModel):streamGenerateContent?alt=sse" : "\(base)/models/\(encodedModel):streamGenerateContent?alt=sse"
            return URL(string: full)
        case .openAIChatCompletions:
            let base = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
            if base.hasSuffix("/chat/completions") { return URL(string: base) }
            if base.hasSuffix("/v1") { return URL(string: base + "/chat/completions") }
            return URL(string: base + "/v1/chat/completions")
        }
    }

    private nonisolated(unsafe) static let cachedAnthropicToolsNoHelpers = buildAnthropicTools(includeHelpers: false)
    private nonisolated(unsafe) static let cachedAnthropicToolsWithHelpers = buildAnthropicTools(includeHelpers: true)
    private nonisolated(unsafe) static let cachedOpenAIChatToolsNoHelpers = buildOpenAIChatTools(includeHelpers: false)
    private nonisolated(unsafe) static let cachedOpenAIChatToolsWithHelpers = buildOpenAIChatTools(includeHelpers: true)
    private nonisolated(unsafe) static let cachedGeminiToolsNoHelpers = buildGeminiTools(includeHelpers: false)
    private nonisolated(unsafe) static let cachedGeminiToolsWithHelpers = buildGeminiTools(includeHelpers: true)

    /// Maps the canonical tool schemas into Anthropic's `{name, description, input_schema}` format.
    public static func anthropicTools(includeHelpers: Bool) -> [[String: Any]] {
        includeHelpers ? cachedAnthropicToolsWithHelpers : cachedAnthropicToolsNoHelpers
    }

    private static func buildAnthropicTools(includeHelpers: Bool) -> [[String: Any]] {
        TerraToolCatalog.toolSchemas(includeHelpers: includeHelpers).map { schema in
            [
                "name": schema["name"] ?? "",
                "description": schema["description"] ?? "",
                "input_schema": schema["parameters"] ?? ["type": "object", "properties": [:]]
            ]
        }
    }

    /// Maps the canonical tool schemas into OpenAI Chat Completions `{type: "function", function: ...}` format.
    public static func openAIChatTools(includeHelpers: Bool) -> [[String: Any]] {
        includeHelpers ? cachedOpenAIChatToolsWithHelpers : cachedOpenAIChatToolsNoHelpers
    }

    private static func buildOpenAIChatTools(includeHelpers: Bool) -> [[String: Any]] {
        TerraToolCatalog.toolSchemas(includeHelpers: includeHelpers).map { schema in
            [
                "type": "function",
                "function": [
                    "name": schema["name"] ?? "",
                    "description": schema["description"] ?? "",
                    "parameters": schema["parameters"] ?? ["type": "object", "properties": [:]]
                ]
            ]
        }
    }

    /// Maps the canonical tool schemas into Gemini `functionDeclarations`, removing unsupported JSON Schema keys.
    public static func geminiTools(includeHelpers: Bool) -> [[String: Any]] {
        includeHelpers ? cachedGeminiToolsWithHelpers : cachedGeminiToolsNoHelpers
    }

    private static func buildGeminiTools(includeHelpers: Bool) -> [[String: Any]] {
        let decls: [[String: Any]] = TerraToolCatalog.toolSchemas(includeHelpers: includeHelpers).map { schema in
            var decl: [String: Any] = [
                "name": schema["name"] ?? "",
                "description": schema["description"] ?? ""
            ]
            if let rawParams = schema["parameters"] as? [String: Any],
               let params = sanitizeForGeminiSchema(rawParams) as? [String: Any],
               let props = params["properties"] as? [String: Any], !props.isEmpty {
                decl["parameters"] = params
            }
            return decl
        }
        return [["functionDeclarations": decls]]
    }

    /// Explicit widget block properties for Gemini `v1beta`, which rejects `OBJECT` schemas with empty/missing `properties`.
    private static let geminiWidgetBlockProperties: [String: Any] = [
        "kind": ["type": "string", "enum": ["metric", "chart", "slider", "toggle", "picker", "checklist", "text", "actions", "html"]],
        "id": ["type": "string"],
        "label": ["type": "string"],
        "value": ["type": "string"],
        "expr": ["type": "string"],
        "badge": ["type": "string"],
        "badge_expr": ["type": "string"],
        "badge_format": ["type": "string"],
        "text": ["type": "string"],
        "icon": ["type": "string"],
        "style": ["type": "string"],
        "min": ["type": "number"],
        "max": ["type": "number"],
        "step": ["type": "number"],
        "format": ["type": "string"],
        "source": ["type": "string"],
        "html": ["type": "string"],
        "height": ["type": "number"],
        "formula": [
            "type": "object",
            "properties": [
                "expr": ["type": "string"],
                "baseline_expr": ["type": "string"],
                "min_x": ["type": "number"],
                "max_x": ["type": "number"],
                "steps": ["type": "integer"],
                "x_prefix": ["type": "string"],
                "x_suffix": ["type": "string"]
            ]
        ],
        "options": ["type": "array", "items": ["type": "string"]],
        "items": ["type": "array", "items": ["type": "object", "properties": ["text": ["type": "string"], "done": ["type": "boolean"]]]],
        "points": ["type": "array", "items": ["type": "object", "properties": ["x": ["type": "string"], "y": ["type": "number"]]]],
        "buttons": ["type": "array", "items": ["type": "object", "properties": ["id": ["type": "string"], "label": ["type": "string"], "prominent": ["type": "boolean"]]]]
    ]

    /// Gemini rejects `additionalProperties`, JSON Schema array `type` unions (e.g. `["string", "null"]`),
    /// and `OBJECT` schemas with missing/empty `properties`.
    public static func sanitizeForGeminiSchema(_ value: Any) -> Any {
        if let dict = value as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in dict where k != "additionalProperties" {
                if k == "type", let raw = v as? [Any], !raw.isEmpty {
                    let types = raw.compactMap { $0 as? String }
                    if types.count == raw.count, let primary = types.first(where: { $0 != "null" }) {
                        out["type"] = primary
                        if types.contains("null") { out["nullable"] = true }
                        continue
                    }
                }
                out[k] = sanitizeForGeminiSchema(v)
            }
            if (out["type"] as? String)?.lowercased() == "object",
               out["properties"] == nil {
                out["properties"] = geminiWidgetBlockProperties
            }
            return out
        }
        if let arr = value as? [Any] {
            return arr.map(sanitizeForGeminiSchema)
        }
        return value
    }
}
