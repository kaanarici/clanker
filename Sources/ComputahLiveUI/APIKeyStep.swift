import AppKit
import ComputahLiveCore
import SwiftUI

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
            guard let url = URL(string: modelsPath), url.scheme == "http" || url.scheme == "https" else { return nil }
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

/// Where the UI reads saved keys. Design shots swap in a fake one so no real key is ever read or shown.
@MainActor
enum KeySource {
    static var load: () -> String? = { APIKeyStore.load() }
    static var loadProvider: (ModelProviderKind) -> String? = { provider in
        provider == .openAIResponses ? KeySource.load() : APIKeyStore.load(for: provider)
    }
}

/// The model & key step: defaults to OpenAI, with a clean provider picker for Anthropic, Gemini,
/// OpenRouter, or a local OpenAI-compatible server (Ollama, LM Studio, vLLM).
struct APIKeyPanel: View {
    var validator = APIKeyValidator()
    var initialProvider: ModelProviderKind = .openAIResponses
    var initialModelID: String? = nil
    var initialEndpointURL: String? = nil
    var onProviderChanged: (ModelProviderKind) -> Void = { _ in }
    var onConnected: () -> Void = {}

    @State private var provider: ModelProviderKind
    @State private var modelID: String
    @State private var endpointURL: String
    @State private var existing: String?
    @State private var replacing = false
    @State private var entry = ""
    @State private var checking = false
    @State private var result: APIKeyValidator.Result?
    @State private var discoveredModels: [String] = []
    @FocusState private var fieldFocused: Bool

    init(
        validator: APIKeyValidator = APIKeyValidator(),
        initialProvider: ModelProviderKind = .openAIResponses,
        initialModelID: String? = nil,
        initialEndpointURL: String? = nil,
        onProviderChanged: @escaping (ModelProviderKind) -> Void = { _ in },
        onConnected: @escaping () -> Void = {}
    ) {
        self.validator = validator
        self.initialProvider = initialProvider
        self.initialModelID = initialModelID
        self.initialEndpointURL = initialEndpointURL
        self.onProviderChanged = onProviderChanged
        self.onConnected = onConnected
        let active = initialProvider == .offlineRehearsal ? .openAIResponses : initialProvider
        let defaults = ModelConfiguration.defaultConfiguration(for: active)
        _provider = State(initialValue: active)
        _modelID = State(initialValue: initialModelID ?? defaults.modelID)
        _endpointURL = State(initialValue: initialEndpointURL ?? defaults.endpointURL)
        _existing = State(initialValue: KeySource.loadProvider(active).map(APIKeyValidator.masked))
    }

    var isConnected: Bool {
        if provider == .customCompatible { return result == .connected && !modelID.trimmingCharacters(in: .whitespaces).isEmpty }
        return existing != nil && !replacing
    }

    var body: some View {
        VStack(spacing: 10) {
            Picker("Provider", selection: $provider) {
                ForEach(ModelProviderKind.configurableLiveProviders) { item in
                    Text(item.shortName).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .controlSize(.small)
            .frame(width: 416)
            .onChange(of: provider) { _, next in
                let defaults = ModelConfiguration.defaultConfiguration(for: next)
                modelID = defaults.modelID
                endpointURL = defaults.endpointURL
                existing = KeySource.loadProvider(next).map(APIKeyValidator.masked)
                replacing = false
                entry = ""
                result = nil
                discoveredModels = []
                onProviderChanged(next)
            }

            if provider == .customCompatible {
                localServerPanel
            } else if let existing, !replacing {
                connectedHostedPanel(maskedKey: existing)
            } else {
                hostedKeyEntryPanel
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: result)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: replacing)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: provider)
    }

    private func connectedHostedPanel(maskedKey: String) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Connected").font(.system(size: 13.5, weight: .semibold))
                Text(maskedKey).font(.system(size: 13.5).monospaced()).foregroundStyle(.secondary)
            }
            if provider != .openAIResponses {
                modelPickerRow
            }
            HStack(spacing: 14) {
                Button("Use \(provider.shortName)") {
                    applySavedHostedProvider()
                }
                .buttonStyle(OnboardingPrimaryStyle())
                .font(.system(size: 12.5, weight: .semibold))
                .controlSize(.small)
                Button("Replace key") {
                    replacing = true
                    result = nil
                }
                .buttonStyle(.plain)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)
            }
        }
    }

    private var hostedKeyEntryPanel: some View {
        VStack(spacing: 10) {
            if provider != .openAIResponses {
                modelPickerRow
            }
            HStack(spacing: 8) {
                // System font for the hint; monospace only for the key itself.
                SecureField("", text: $entry)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14).monospaced())
                    .focused($fieldFocused)
                    .onAppear { fieldFocused = true }
                    .background(alignment: .leading) {
                        if entry.isEmpty {
                            Text("Paste your \(provider.shortName) API key")
                                .font(.system(size: 14))
                                .foregroundStyle(.primary.opacity(0.5))
                                .allowsHitTesting(false)
                        }
                    }
                    .padding(.horizontal, 14)
                    .frame(width: 330, height: 36)
                    .liveGlass(Capsule())
                    .onSubmit(check)
                    .disabled(checking)
                Button(action: check) {
                    Group {
                        if checking { ProgressView().controlSize(.small) } else { Text("Check") }
                    }
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 78, height: 36)
                }
                .buttonStyle(OnboardingPrimaryStyle())
                .opacity(entry.isEmpty && !checking ? 0.45 : 1)
                .disabled(entry.isEmpty || checking)
            }
            statusLine
            HStack(spacing: 14) {
                if let page = provider.apiKeyPageURL {
                    Link("Get a key", destination: page)
                }
                if existing != nil {
                    Button("Keep current key") { replacing = false; entry = ""; result = nil }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                }
            }
            .font(.system(size: 12.5, weight: .medium))
        }
    }

    private var localServerPanel: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                TextField("http://127.0.0.1:11434/v1/chat/completions", text: $endpointURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5).monospaced())
                    .frame(width: 330)
                Button(action: check) {
                    Group {
                        if checking { ProgressView().controlSize(.small) } else { Text("Check") }
                    }
                    .font(.system(size: 13.5, weight: .semibold))
                    .frame(width: 78, height: 32)
                }
                .buttonStyle(OnboardingPrimaryStyle())
                .disabled(endpointURL.trimmingCharacters(in: .whitespaces).isEmpty || checking)
            }
            HStack(spacing: 8) {
                TextField("Model ID (e.g. qwen2.5vl)", text: $modelID)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5).monospaced())
                    .frame(width: 246)
                if !discoveredModels.isEmpty {
                    Menu("Pick") {
                        ForEach(discoveredModels.prefix(20), id: \.self) { id in
                            Button(id) { modelID = id }
                        }
                    }
                    .controlSize(.small)
                }
                SecureField("Optional key", text: $entry)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12).monospaced())
                    .frame(width: 112)
            }
            .frame(width: 416)
            statusLine
        }
    }

    private var modelPickerRow: some View {
        HStack(spacing: 8) {
            Text("Model").font(.system(size: 12.5, weight: .medium)).foregroundStyle(.secondary)
            TextField("Model ID", text: $modelID)
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12.5).monospaced())
                .frame(width: 270)
            let choices = discoveredModels.isEmpty ? provider.suggestedModelIDs : discoveredModels
            if !choices.isEmpty {
                Menu("Presets") {
                    ForEach(choices.prefix(20), id: \.self) { id in
                        Button(id) { modelID = id }
                    }
                }
                .controlSize(.small)
            }
        }
        .frame(width: 416)
    }

    @ViewBuilder
    private var statusLine: some View {
        switch result {
        case .none:
            Text(provider == .customCompatible ? "No key needed for Ollama or LM Studio on localhost." : "Stored only on this Mac.")
                .font(.system(size: 13)).foregroundStyle(.primary.opacity(0.6))
        case .connected?:
            status(provider == .customCompatible ? "Server reachable." : "Connected to \(provider.shortName).", ok: true)
        case .noModelAccess?:
            let target = modelID.isEmpty ? provider.defaultModelID : modelID
            status("This key works, but the account doesn't have access to \(target) yet.", ok: false)
        case .rejected?:
            status("\(provider.shortName) didn't accept this key. Check it was copied in full.", ok: false)
        case .malformed?:
            status(malformedHint(for: provider), ok: false)
        case .unreachable(let message)?:
            status(message, ok: false)
        }
    }

    private func malformedHint(for provider: ModelProviderKind) -> String {
        switch provider {
        case .openAIResponses: return "That doesn't look like an OpenAI API key. Keys start with “sk-”."
        case .anthropic: return "That doesn't look like an Anthropic API key. Keys start with “sk-ant-”."
        case .openRouter: return "That doesn't look like an OpenRouter API key. Keys start with “sk-or-”."
        default: return "Check that the \(provider.shortName) API key was copied in full."
        }
    }

    private func status(_ text: String, ok: Bool) -> some View {
        Label(text, systemImage: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
            .font(.system(size: 13))
            .foregroundStyle(ok ? Color.green : Color.orange)
            .multilineTextAlignment(.center)
            .transition(.opacity)
    }

    private func applySavedHostedProvider() {
        guard let saved = KeySource.loadProvider(provider) else { return }
        let chosenModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveModel = chosenModel.isEmpty ? provider.defaultModelID : chosenModel
        NotificationCenter.default.post(
            name: APIKeyStore.didChange,
            object: saved,
            userInfo: [
                "provider": provider.rawValue,
                "modelID": effectiveModel,
                "endpointURL": endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
            ]
        )
        onConnected()
    }

    private func check() {
        let key = entry.trimmingCharacters(in: .whitespacesAndNewlines)
        if provider.requiresAPIKey && key.isEmpty { return }
        guard !checking else { return }
        checking = true
        result = nil
        let activeProvider = provider
        let activeEndpoint = endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        Task {
            let checkOutcome = await validator.check(
                provider: activeProvider,
                rawKey: key,
                endpointURL: activeEndpoint,
                modelID: activeModel
            )
            checking = false
            result = checkOutcome.result
            discoveredModels = checkOutcome.discoveredModels
            if checkOutcome.result == .connected {
                let resolvedModel: String
                if !activeModel.isEmpty {
                    resolvedModel = activeModel
                } else if let first = checkOutcome.discoveredModels.first {
                    modelID = first
                    resolvedModel = first
                } else {
                    resolvedModel = activeProvider.defaultModelID
                }
                if !key.isEmpty {
                    APIKeyStore.save(key, for: activeProvider)
                    existing = APIKeyValidator.masked(key)
                }
                entry = ""
                replacing = false
                NotificationCenter.default.post(
                    name: APIKeyStore.didChange,
                    object: key,
                    userInfo: [
                        "provider": activeProvider.rawValue,
                        "modelID": resolvedModel,
                        "endpointURL": activeEndpoint
                    ]
                )
                onConnected()
            }
        }
    }
}
