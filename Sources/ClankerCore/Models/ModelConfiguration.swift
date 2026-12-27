import Foundation

public struct ModelConfiguration: Equatable, Codable, Sendable {
    public var provider: ModelProviderKind
    public var modelID: String
    public var reasoningEffort: ReasoningEffort
    public var speedTier: ModelSpeedTier
    public var endpointURL: String
    public var streamID: String
    public var promptCacheKey: String
    public var imageMaxSide: Int
    /// Explicitly false by default so no real data is ever sent without user opt-in.
    public var allowNetworkTransmission: Bool

    public init(
        provider: ModelProviderKind = .offlineRehearsal,
        modelID: String = "gpt-6.1-terra",
        reasoningEffort: ReasoningEffort = .low,
        speedTier: ModelSpeedTier = .fast,
        endpointURL: String = "wss://api.openai.com/v1/responses",
        streamID: String = "main",
        promptCacheKey: String = "computah-live-terra-v1",
        imageMaxSide: Int = 1024,
        allowNetworkTransmission: Bool = false
    ) {
        self.provider = provider
        self.modelID = modelID
        self.reasoningEffort = reasoningEffort
        self.speedTier = speedTier
        self.endpointURL = endpointURL
        self.streamID = streamID
        self.promptCacheKey = promptCacheKey
        self.imageMaxSide = imageMaxSide
        self.allowNetworkTransmission = allowNetworkTransmission
    }

    /// Effort none: the step probe measured 495 ms of model time per step against 647 ms at low,
    /// with every click still on target.
    public static let preferredTerraFast = ModelConfiguration(
        provider: .openAIResponses,
        modelID: "gpt-6.1-terra",
        reasoningEffort: .none,
        speedTier: .fast,
        endpointURL: "wss://api.openai.com/v1/responses",
        promptCacheKey: "computah-live-terra-v1"
    )

    /// The native-audio model over a Realtime WebSocket. It hears the mic and calls the same tools.
    public static let realtimeNative = ModelConfiguration(
        provider: .openAIResponses,
        modelID: "gpt-realtime-2.1",
        reasoningEffort: .low,
        speedTier: .default,
        endpointURL: "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1",
        promptCacheKey: "computah-live-realtime-v1"
    )

    public var isRealtime: Bool { provider == .openAIResponses && endpointURL.contains("/v1/realtime") }
    public var isLocalEndpoint: Bool { ModelProviderKind.isLocalEndpoint(endpointURL) }
    public var requiresAPIKey: Bool { provider.requiresAPIKey }

    public static let defaultAnthropic = httpDefault(.anthropic, cacheKey: "computah-live-anthropic-v1")
    public static let defaultGemini = httpDefault(.gemini, cacheKey: "computah-live-gemini-v1")
    public static let defaultOpenRouter = httpDefault(.openRouter, cacheKey: "computah-live-openrouter-v1")
    public static let defaultLocalCompatible = httpDefault(.customCompatible, cacheKey: "computah-live-local-v1")
    public static let defaultOfflineRehearsal = ModelConfiguration(modelID: ModelProviderKind.offlineRehearsal.defaultModelID,
                                                                   endpointURL: ModelProviderKind.offlineRehearsal.defaultEndpointURL,
                                                                   promptCacheKey: "computah-live-rehearsal")

    private static func httpDefault(_ provider: ModelProviderKind, cacheKey: String) -> ModelConfiguration {
        ModelConfiguration(provider: provider, modelID: provider.defaultModelID, reasoningEffort: .none, speedTier: .default,
                           endpointURL: provider.defaultEndpointURL, promptCacheKey: cacheKey)
    }

    public static func defaultConfiguration(for provider: ModelProviderKind) -> ModelConfiguration {
        switch provider {
        case .offlineRehearsal: return .defaultOfflineRehearsal
        case .openAIResponses: return .preferredTerraFast
        case .anthropic: return .defaultAnthropic
        case .gemini: return .defaultGemini
        case .openRouter: return .defaultOpenRouter
        case .customCompatible: return .defaultLocalCompatible
        }
    }
}

public enum ModelProviderKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case offlineRehearsal
    case openAIResponses
    case anthropic
    case gemini
    case openRouter
    case customCompatible

    public var id: String { rawValue }

    /// Live providers shown in onboarding and Settings.
    public static let configurableLiveProviders: [ModelProviderKind] = [
        .openAIResponses,
        .anthropic,
        .gemini,
        .openRouter,
        .customCompatible
    ]

    public var shortName: String {
        switch self {
        case .offlineRehearsal: return "Practice"
        case .openAIResponses: return "OpenAI"
        case .anthropic: return "Anthropic"
        case .gemini: return "Gemini"
        case .openRouter: return "OpenRouter"
        case .customCompatible: return "Local / Compatible"
        }
    }

    public var displayName: String {
        switch self {
        case .offlineRehearsal: return "Offline Practice"
        case .openAIResponses: return "OpenAI (Default)"
        case .anthropic: return "Anthropic (Claude)"
        case .gemini: return "Google Gemini"
        case .openRouter: return "OpenRouter"
        case .customCompatible: return "Local / OpenAI-Compatible"
        }
    }

    public var defaultModelID: String {
        switch self {
        case .offlineRehearsal: return "gpt-6.1-terra (rehearsal)"
        case .openAIResponses: return "gpt-6.1-terra"
        case .anthropic: return "claude-sonnet-5-5"
        case .gemini: return "gemini-3.8-flash"
        case .openRouter: return "anthropic/claude-sonnet-5.5"
        case .customCompatible: return ""
        }
    }

    public var suggestedModelIDs: [String] {
        switch self {
        case .offlineRehearsal:
            return ["gpt-6.1-terra (rehearsal)"]
        case .openAIResponses:
            return ["gpt-6.1-terra"]
        case .anthropic:
            return ["claude-sonnet-5-5", "claude-haiku-5-5", "claude-opus-5-5"]
        case .gemini:
            return ["gemini-3.8-flash", "gemini-4-carbon", "gemini-4-neon"]
        case .openRouter:
            return [
                "anthropic/claude-sonnet-5.5",
                "anthropic/claude-haiku-5.5",
                "google/gemini-3.8-flash",
                "openai/gpt-6.1-terra"
            ]
        case .customCompatible:
            return []
        }
    }

    public var defaultEndpointURL: String {
        switch self {
        case .offlineRehearsal: return "local://rehearsal"
        case .openAIResponses: return "wss://api.openai.com/v1/responses"
        case .anthropic: return "https://api.anthropic.com/v1/messages"
        case .gemini: return "https://generativelanguage.googleapis.com/v1beta/models"
        case .openRouter: return "https://openrouter.ai/api/v1/chat/completions"
        case .customCompatible: return "http://127.0.0.1:11434/v1"
        }
    }

    public var apiKeyPageURL: URL? {
        switch self {
        case .openAIResponses: return URL(string: "https://platform.openai.com/api-keys")
        case .anthropic: return URL(string: "https://console.anthropic.com/settings/keys")
        case .gemini: return URL(string: "https://aistudio.google.com/apikey")
        case .openRouter: return URL(string: "https://openrouter.ai/keys")
        case .offlineRehearsal, .customCompatible: return nil
        }
    }

    public var envVarName: String? {
        switch self {
        case .offlineRehearsal: return nil
        case .openAIResponses: return "OPENAI_API_KEY"
        case .anthropic: return "ANTHROPIC_API_KEY"
        case .gemini: return "GEMINI_API_KEY"
        case .openRouter: return "OPENROUTER_API_KEY"
        case .customCompatible: return "COMPUTAH_COMPATIBLE_API_KEY"
        }
    }

    public var requiresAPIKey: Bool {
        switch self {
        case .offlineRehearsal, .customCompatible: return false
        case .openAIResponses, .anthropic, .gemini, .openRouter: return true
        }
    }

    public var supportsNativeAudio: Bool {
        self == .openAIResponses
    }

    public static func isLocalEndpoint(_ urlString: String, allowWebSocket: Bool = false) -> Bool {
        let trimmed = urlString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" || (allowWebSocket && (scheme == "ws" || scheme == "wss")),
              let host = url.host?.lowercased() else { return false }
        if ["localhost", "::1", "[::1]"].contains(host) { return true }
        let octets = host.split(separator: ".", omittingEmptySubsequences: false)
        return octets.count == 4 && octets.first == "127" && octets.allSatisfy {
            guard let value = UInt8($0) else { return false }
            return String(value) == $0
        }
    }
}

public enum ReasoningEffort: String, Codable, Sendable, CaseIterable, Identifiable {
    case none
    case low
    case medium
    case high

    public var id: String { rawValue }
    public var displayName: String { rawValue.capitalized }
}

public enum ModelSpeedTier: String, Codable, Sendable, CaseIterable, Identifiable {
    case `default`
    case fast

    public var id: String { rawValue }
    public var displayName: String {
        switch self {
        case .default: return "Default"
        case .fast: return "Fast"
        }
    }
}
