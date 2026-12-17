import AppKit
import ComputahLiveCore
import SwiftUI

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
    let validator: APIKeyValidator
    let onProviderChanged: (ModelProviderKind) -> Void
    let onConnected: () -> Void

    @State private var provider: ModelProviderKind
    @State private var modelID: String
    @State private var endpointURL: String
    @State private var existing: String?
    @State private var replacing = false
    @State private var entry = ""
    @State private var setup = ProviderSetup()
    @State private var request: Task<Void, Never>?
    private var checking: Bool { setup.checking }
    private var result: APIKeyValidator.Result? { setup.result }
    private var discoveredModels: [String] { setup.models }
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
        self.onProviderChanged = onProviderChanged
        self.onConnected = onConnected
        let active = initialProvider == .offlineRehearsal ? .openAIResponses : initialProvider
        let defaults = ModelConfiguration.defaultConfiguration(for: active)
        _provider = State(initialValue: active)
        _modelID = State(initialValue: initialModelID ?? defaults.modelID)
        _endpointURL = State(initialValue: initialEndpointURL ?? defaults.endpointURL)
        _existing = State(initialValue: KeySource.loadProvider(active).map(APIKeyValidator.masked))
    }

    private func edit(clearModels: Bool = false) {
        request?.cancel()
        setup.edit(clearModels: clearModels)
        onProviderChanged(provider)
    }

    private func draft(_ value: Binding<String>, clearModels: Bool = false) -> Binding<String> {
        Binding(get: { value.wrappedValue }, set: { updated in
            edit(clearModels: clearModels)
            value.wrappedValue = updated
        })
    }

    var body: some View {
        VStack(spacing: 10) {
            Picker("Provider", selection: $provider) {
                ForEach(ModelProviderKind.configurableLiveProviders) { item in
                    Text(item == .customCompatible ? "Local" : item.shortName).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.large)
            .frame(width: 440)
            .onChange(of: provider) { _, next in
                let defaults = ModelConfiguration.defaultConfiguration(for: next)
                modelID = defaults.modelID
                endpointURL = defaults.endpointURL
                existing = KeySource.loadProvider(next).map(APIKeyValidator.masked)
                replacing = false
                entry = ""
                edit(clearModels: true)
            }

            if provider == .customCompatible {
                localServerPanel
            } else if let existing, !replacing {
                connectedHostedPanel(maskedKey: existing)
            } else {
                hostedKeyEntryPanel
            }
        }
        .onDisappear { request?.cancel(); setup.edit() }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: replacing)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: provider)
    }

    private func connectedHostedPanel(maskedKey: String) -> some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "key.fill").foregroundStyle(.secondary)
                Text("Saved key").font(.system(size: 14, weight: .semibold))
                Text(maskedKey).font(.system(size: 14).monospaced()).foregroundStyle(.secondary)
            }
            if provider != .openAIResponses {
                modelPickerRow
            }
            HStack(spacing: 14) {
                Button(action: check) {
                    Text(checking ? "Checking…" : "Use \(provider.shortName)")
                        .font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 20)
                        .frame(height: 36)
                }
                .disabled(checking)
                .buttonStyle(OnboardingPrimaryStyle())
                Button("Replace key") {
                    replacing = true
                    edit()
                }
                .buttonStyle(.plain)
                .font(.system(size: 13.5, weight: .medium))
                .foregroundStyle(.secondary)
            }
            if result != nil { statusLine }
        }
    }

    private var hostedKeyEntryPanel: some View {
        VStack(spacing: 10) {
            if provider != .openAIResponses {
                modelPickerRow
            }
            HStack(spacing: 8) {
                // The same height as the Connect button beside it, so the row reads as one control.
                SecureField("Paste your \(provider.shortName) API key", text: draft($entry, clearModels: true))
                    .textFieldStyle(.plain)
                    .font(.system(size: 14))
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.06)))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(fieldFocused ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.12), lineWidth: 1))
                    .focused($fieldFocused)
                    .onAppear { fieldFocused = true }
                    .frame(width: 354)
                    .onSubmit(check)
                    .disabled(checking)
                Button(action: check) {
                    Group {
                        if checking { ProgressView().controlSize(.small) } else { Text("Connect") }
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
                    Button("Keep current key") { replacing = false; entry = ""; edit() }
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
                Menu {
                    Button("Ollama") { selectServer(port: 11434) }
                    Button("LM Studio") { selectServer(port: 1234) }
                    Button("vLLM") { selectServer(port: 8000) }
                } label: {
                    Label("Server presets", systemImage: "server.rack")
                        .labelStyle(.iconOnly)
                }
                .fixedSize()
                .help("Fill in a local server address")
                TextField("Server URL", text: draft($endpointURL, clearModels: true))
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .font(.system(size: 13).monospaced())
                Button(action: check) {
                    Group {
                        if checking { ProgressView().controlSize(.small) } else { Text(modelID.isEmpty ? "Find" : "Use") }
                    }
                    .font(.system(size: 13.5, weight: .semibold))
                    .frame(width: 78, height: 36)
                }
                .buttonStyle(OnboardingPrimaryStyle())
                .disabled(endpointURL.trimmingCharacters(in: .whitespaces).isEmpty || checking)
            }
            .frame(width: 440)
            HStack(spacing: 8) {
                TextField("Model ID", text: draft($modelID))
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .font(.system(size: 13).monospaced())
                    .frame(maxWidth: .infinity)
                if !discoveredModels.isEmpty {
                    Menu("Pick") {
                        ForEach(discoveredModels, id: \.self) { id in
                            Button(id) { edit(); modelID = id }
                        }
                    }
                    .controlSize(.large)
                }
                SecureField("Optional key", text: draft($entry, clearModels: true))
                    .textFieldStyle(.roundedBorder)
                    .controlSize(.large)
                    .font(.system(size: 13).monospaced())
                    .frame(width: 130)
            }
            .frame(width: 440)
            statusLine
        }
    }

    private func selectServer(port: Int) {
        edit(clearModels: true)
        endpointURL = "http://127.0.0.1:\(port)/v1"
        entry = ""
        modelID = ""
    }

    private var modelPickerRow: some View {
        HStack(spacing: 8) {
            Text("Model").font(.system(size: 13, weight: .medium)).foregroundStyle(.secondary)
            TextField("Model ID", text: draft($modelID))
                .textFieldStyle(.roundedBorder)
                .controlSize(.large)
                .font(.system(size: 13).monospaced())
                .frame(maxWidth: .infinity)
            let choices = discoveredModels.isEmpty || provider == .openRouter ? provider.suggestedModelIDs : discoveredModels
            if !choices.isEmpty {
                Menu("Presets") {
                    ForEach(choices.prefix(20), id: \.self) { id in
                        Button(id) { edit(); modelID = id }
                    }
                }
                .controlSize(.large)
                .fixedSize()
            }
        }
        .frame(width: 440)
    }

    @ViewBuilder
    private var statusLine: some View {
        switch result {
        case .none:
            if provider == .customCompatible {
                Text(ModelProviderKind.isLocalEndpoint(endpointURL)
                     ? "Choose a server preset or enter an address."
                     : "This server is outside your Mac. Check the address before connecting.")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("Saved in your login Keychain.").font(.callout).foregroundStyle(.secondary)
            }
        case .connected?:
            if provider == .customCompatible {
                status(modelID.isEmpty ? "Choose a model, then click Use." : "Model found. Check that it handles images and tools.", ok: true)
            } else {
                status("Key works.", ok: true)
            }
        case .noModelAccess?:
            let target = modelID.isEmpty ? provider.defaultModelID : modelID
            status(provider == .customCompatible ? "Model not found. Choose one from the list." : "This account can’t access \(target). Choose another model or key.", ok: false)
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

    private func check() {
        guard !checking else { return }
        let useSaved = provider.requiresAPIKey && existing != nil && !replacing
        let key = (useSaved ? KeySource.loadProvider(provider) ?? "" : entry)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !provider.requiresAPIKey || !key.isEmpty else {
            setup.fail("No key found. Enter a key and try again.")
            return
        }
        let selection = provider
        let endpoint = endpointURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let typedModel = modelID.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = typedModel.isEmpty ? selection.defaultModelID : typedModel
        let id = setup.begin()
        onProviderChanged(selection)
        request = Task {
            let response = await validator.check(provider: selection, rawKey: key, endpointURL: endpoint, modelID: model)
            guard !Task.isCancelled, setup.finish(id, response, provider: selection, model: model) else { return }
            if !useSaved && !key.isEmpty {
                guard APIKeyStore.save(key, for: selection) else {
                    setup.fail("Couldn’t save the key. Unlock your login Keychain and try again.")
                    return
                }
                existing = APIKeyValidator.masked(key)
            }
            modelID = model
            replacing = false
            entry = ""
            NotificationCenter.default.post(name: APIKeyStore.didChange, object: key, userInfo: [
                "provider": selection.rawValue, "modelID": model, "endpointURL": endpoint
            ])
            onConnected()
        }
    }
}
