import ComputahLiveCore
import Foundation

/// Validates provider credentials and endpoint reachability without sending prompts or screenshots.
/// Messages never contain the key.
public struct APIKeyValidator: Sendable {
    public static let requiredModel = "gpt-6.1-terra"
    public static let endpoint = URL(string: "https://api.openai.com/v1/models")!
    public static let getKeyPage = URL(string: "https://platform.openai.com/api-keys")!

    public enum Result: Equatable, Sendable {
        case connected
        case noModelAccess
        case rejected
        case malformed
        case unreachable(String)
    }

    public struct ProviderCheckResult: Equatable, Sendable {
        public let result: Result
        public let discoveredModels: [String]

        public init(result: Result, discoveredModels: [String] = []) {
            self.result = result
            self.discoveredModels = discoveredModels
        }
    }

    let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public static func looksLikeKey(_ key: String) -> Bool {
        looksLikeKey(key, for: .openAIResponses)
    }

    public static func looksLikeKey(_ key: String, for provider: ModelProviderKind) -> Bool {
        guard !key.contains(where: \.isWhitespace) else { return false }
        switch provider {
        case .openAIResponses:
            return key.hasPrefix("sk-") && key.count >= 20
        case .anthropic:
            return key.hasPrefix("sk-ant-") && key.count >= 20
        case .gemini:
            return key.count >= 16
        case .openRouter:
            return key.hasPrefix("sk-or-") && key.count >= 20
        case .customCompatible:
            return true
        case .offlineRehearsal:
            return true
        }
    }

    /// "sk-…ab12": enough to recognise the key, never enough to use it.
    public static func masked(_ key: String) -> String {
        guard key.count > 4 else { return "••••" }
        if key.hasPrefix("sk-ant-") { return "sk-ant-…" + String(key.suffix(4)) }
        if key.hasPrefix("sk-or-") { return "sk-or-…" + String(key.suffix(4)) }
        if key.hasPrefix("sk-") { return "sk-…" + String(key.suffix(4)) }
        return "••••" + String(key.suffix(4))
    }

    /// OpenAI default check (kept compatible with existing callers and tests).
    public func check(_ rawKey: String) async -> Result {
        await check(provider: .openAIResponses, rawKey: rawKey, endpointURL: ModelProviderKind.openAIResponses.defaultEndpointURL, modelID: Self.requiredModel).result
    }

    /// Checks key / reachability for any supported provider and discovers available model IDs where supported.
    public func check(
        provider: ModelProviderKind,
        rawKey: String,
        endpointURL: String,
        modelID: String
    ) async -> ProviderCheckResult {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let targetModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)

        if provider.requiresAPIKey {
            guard Self.looksLikeKey(key, for: provider) else {
                return ProviderCheckResult(result: .malformed)
            }
        }

        guard let probeURL = Self.modelsProbeURL(for: provider, endpointURL: endpointURL) else {
            return ProviderCheckResult(result: .unreachable("Check the server URL and try again."))
        }

        var request = URLRequest(url: probeURL, timeoutInterval: 15)
        switch provider {
        case .openAIResponses, .openRouter:
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        case .anthropic:
            request.setValue(key, forHTTPHeaderField: "x-api-key")
            request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case .gemini:
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        case .customCompatible:
            if !key.isEmpty {
                request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            }
        case .offlineRehearsal:
            return ProviderCheckResult(result: .connected)
        }

        let name = provider.shortName
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200:
                let models = Self.parseModelIDs(from: data, provider: provider)
                if provider == .openAIResponses {
                    let required = targetModel.isEmpty ? Self.requiredModel : targetModel
                    return ProviderCheckResult(
                        result: models.contains(required) ? .connected : .noModelAccess,
                        discoveredModels: models
                    )
                }
                if provider != .openRouter && provider != .customCompatible && models.isEmpty {
                    return ProviderCheckResult(result: .unreachable("No models returned. Check your account access and try again."))
                }
                if provider == .anthropic, !targetModel.isEmpty, !models.isEmpty, !models.contains(targetModel) {
                    return ProviderCheckResult(result: .noModelAccess, discoveredModels: models)
                }
                if provider == .gemini, !targetModel.isEmpty, !models.isEmpty {
                    let norm = targetModel.replacingOccurrences(of: "^models/", with: "", options: .regularExpression)
                    let matched = models.contains { $0 == norm || $0 == "models/\(norm)" }
                    return ProviderCheckResult(result: matched ? .connected : .noModelAccess, discoveredModels: models)
                }
                return ProviderCheckResult(result: .connected, discoveredModels: models)
            case 401, 403:
                return ProviderCheckResult(result: .rejected)
            case 429:
                return ProviderCheckResult(result: .unreachable("\(name) is rate limiting this key right now. Try again in a minute."))
            default:
                return ProviderCheckResult(result: .unreachable("\(name) answered with an error (\(status)). Try again shortly."))
            }
        } catch {
            if provider == .customCompatible {
                return ProviderCheckResult(result: .unreachable("Couldn't reach the server. Check that it is running and the URL is right."))
            }
            return ProviderCheckResult(result: .unreachable("Couldn't reach \(name). Check your connection and try again."))
        }
    }

    static func modelsProbeURL(for provider: ModelProviderKind, endpointURL: String) -> URL? {
        switch provider {
        case .openAIResponses:
            return Self.endpoint
        case .anthropic:
            return URL(string: "https://api.anthropic.com/v1/models")
        case .gemini:
            return URL(string: "https://generativelanguage.googleapis.com/v1beta/models")
        case .openRouter:
            return URL(string: "https://openrouter.ai/api/v1/auth/key")
        case .customCompatible:
            let trimmed = endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            let base = trimmed.hasSuffix("/") ? String(trimmed.dropLast()) : trimmed
            let modelsPath: String
            if base.hasSuffix("/chat/completions") {
                modelsPath = String(base.dropLast("/chat/completions".count)) + "/models"
            } else if base.hasSuffix("/v1") {
                modelsPath = base + "/models"
            } else {
                modelsPath = base + "/v1/models"
            }
            guard let url = URL(string: modelsPath), let host = url.host, !host.isEmpty,
                  url.scheme == "http" || url.scheme == "https",
                  url.query == nil, url.fragment == nil, url.user == nil, url.password == nil else { return nil }
            return url
        case .offlineRehearsal:
            return nil
        }
    }

    static func listsRequiredModel(_ data: Data) -> Bool {
        parseModelIDs(from: data, provider: .openAIResponses).contains(requiredModel)
    }

    static func parseModelIDs(from data: Data, provider: ModelProviderKind) -> [String] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        if provider == .gemini, let models = obj["models"] as? [[String: Any]] {
            return models.compactMap { ($0["name"] as? String)?.replacingOccurrences(of: "^models/", with: "", options: .regularExpression) }
        }
        if let list = obj["data"] as? [[String: Any]] {
            return list.compactMap { $0["id"] as? String }
        }
        return []
    }
}
