import AppKit
import ClankerCore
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
    /// The chosen provider already works: show only the saved key, nothing to press here.
    let ready: Bool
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
        ready: Bool = false,
        initialProvider: ModelProviderKind = .openAIResponses,
        initialModelID: String? = nil,
        initialEndpointURL: String? = nil,
        onProviderChanged: @escaping (ModelProviderKind) -> Void = { _ in },
        onConnected: @escaping () -> Void = {}
    ) {
        self.validator = validator
        self.ready = ready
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
        VStack(spacing: 14) {
            if provider == .customCompatible {
                localServerPanel
            } else if let existing, !replacing {
                savedKeyPanel(maskedKey: existing)
            } else {
                hostedKeyEntryPanel
            }
            footer
        }
        .onChange(of: provider) { _, next in
            let defaults = ModelConfiguration.defaultConfiguration(for: next)
            modelID = defaults.modelID
            endpointURL = defaults.endpointURL
            existing = KeySource.loadProvider(next).map(APIKeyValidator.masked)
            replacing = false
            entry = ""
            edit(clearModels: true)
        }
        .onDisappear { request?.cancel(); setup.edit() }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: replacing)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: provider)
    }

    /// One quiet row of ways to change course: replace or get a key, keep the old one, or switch provider.
    private var footer: some View {
        HStack(spacing: 18) {
            if provider != .customCompatible {
                if let existing, !replacing {
                    Label(existing, systemImage: "key")
                        .font(.system(size: 12.5).monospaced())
                        .accessibilityLabel("Saved key ending \(existing.suffix(4))")
                    Button("Replace key") { replacing = true; edit() }
                } else {
                    if let page = provider.apiKeyPageURL { Link("Get a key", destination: page) }
                    if existing != nil {
                        Button("Keep current key") { replacing = false; entry = ""; edit() }
                    }
                }
            }
            Menu {
                ForEach(ModelProviderKind.configurableLiveProviders.filter { $0 != provider }) { item in
                    Button(Self.name(item)) { provider = item }
                }
            } label: {
                HStack(spacing: 3) {
                    Text("Other provider")
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .buttonStyle(.plain)
        .font(.system(size: 13, weight: .medium))
        .foregroundStyle(.secondary)
    }

    static func name(_ provider: ModelProviderKind) -> String {
        provider == .customCompatible ? "Local server" : provider.shortName
    }

    @ViewBuilder
    private func savedKeyPanel(maskedKey: String) -> some View {
        if !ready {
            VStack(spacing: 10) {
                if provider != .openAIResponses { modelPickerRow }
                Button(action: check) {
                    Text(checking ? "Checking…" : "Use \(provider.shortName)")
                        .font(.system(size: 14, weight: .semibold))
                        .padding(.horizontal, 22)
                        .frame(height: 38)
                }
                .disabled(checking)
                .buttonStyle(OnboardingPrimaryStyle())
                .keyboardShortcut(.defaultAction)
                if let result, result != .connected { statusLine }
            }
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
            if result != nil { statusLine }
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
                EmptyView()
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
                    setup.fail("Couldn’t save the key on this Mac. Check there's free disk space and try again.")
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
