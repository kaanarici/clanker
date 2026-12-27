import ClankerCore
import Foundation

/// Validates provider credentials and endpoint reachability without sending prompts or screenshots.
/// Messages never contain the key.
public struct APIKeyValidator: Sendable {
    public static let requiredModel = "gpt-6.1-terra"
    public static let endpoint = URL(string: "https://api.openai.com/v1/models")!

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

    private static let defaultSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.httpShouldSetCookies = false
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: cfg)
    }()

    let session: URLSession

    public init(session: URLSession? = nil) {
        self.session = session ?? Self.defaultSession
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
        for prefix in ["sk-ant-", "sk-or-", "sk-"] where key.hasPrefix(prefix) {
            guard key.count >= prefix.count + 12 else { return "••••" }
            return "\(prefix)…" + String(key.suffix(4))
        }
        guard key.count >= 12 else { return "••••" }
        return "••••" + String(key.suffix(4))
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
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.httpShouldHandleCookies = false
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
            if error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                return ProviderCheckResult(result: .unreachable("Check cancelled."))
            }
            if provider == .customCompatible {
                return ProviderCheckResult(result: .unreachable("Couldn’t reach the server. Check that it is running and the URL is right."))
            }
            return ProviderCheckResult(result: .unreachable("Couldn’t reach \(name). Check your connection and try again."))
        }
    }

    static func modelsProbeURL(for provider: ModelProviderKind, endpointURL: String) -> URL? {
        switch provider {
        case .openAIResponses:
            return Self.endpoint
        case .anthropic:
            return URL(string: "https://api.anthropic.com/v1/models?limit=1000")
        case .gemini:
            return URL(string: "https://generativelanguage.googleapis.com/v1beta/models?pageSize=1000")
        case .openRouter:
            return URL(string: "https://openrouter.ai/api/v1/auth/key")
        case .customCompatible:
            var base = endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
            while base.hasSuffix("/") { base.removeLast() }
            guard !base.isEmpty else { return nil }
            let modelsPath: String
            if base.hasSuffix("/chat/completions") {
                modelsPath = String(base.dropLast("/chat/completions".count)) + "/models"
            } else if base.hasSuffix("/v1") {
                modelsPath = base + "/models"
            } else {
                modelsPath = base + "/v1/models"
            }
            guard let url = URL(string: modelsPath), let host = url.host, !host.isEmpty,
                  let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
                  url.query == nil, url.fragment == nil, url.user == nil, url.password == nil else { return nil }
            return url
        case .offlineRehearsal:
            return nil
        }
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
