import ClankerCore
import Combine
import Foundation
import SwiftUI

/// Choosing a provider and giving it a key, for onboarding and the key window alike.
/// Nothing the person has working changes until a new choice passes its check.
@MainActor
package final class KeySetup: ObservableObject {
    /// Asks the provider about a key: provider, key, server address, model.
    package typealias Checker = (ModelProviderKind, String, String, String) async -> APIKeyValidator.ProviderCheckResult
    /// Reads a saved key for a provider. Tests and design shots inject a stub so no real key is ever read.
    package typealias KeyLoader = (ModelProviderKind) -> String?

    @Published private(set) var provider: ModelProviderKind
    @Published var modelID = ""
    @Published var endpointURL = ""
    @Published package var entry = ""
    /// The saved key, masked.
    @Published private(set) var saved: String?
    @Published private(set) var replacing = false
    @Published private(set) var check = ProviderSetup()
    private var request: Task<Void, Never>?
    private var cancellables: Set<AnyCancellable> = []
    private let controller: LiveCompanionController
    private let checker: Checker
    private let loadKey: KeyLoader

    package init(
        controller: LiveCompanionController,
        loadKey: @escaping KeyLoader = { APIKeyStore.load(for: $0) },
        checker: @escaping Checker = {
            await APIKeyValidator().check(provider: $0, rawKey: $1, endpointURL: $2, modelID: $3)
        }
    ) {
        self.controller = controller
        self.loadKey = loadKey
        self.checker = checker
        let active = controller.preferences.model.provider
        provider = active == .offlineRehearsal ? .openAIResponses : active
        loadSelection()
        controller.modelPublisher
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        controller.$issue
            .removeDuplicates()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
    }

    isolated deinit {
        request?.cancel()
    }

    // MARK: State

    private var active: ModelConfiguration { controller.preferences.model }
    private var isActive: Bool { active.provider == provider }
    var isLocal: Bool { provider == .customCompatible }
    /// The provider turned the saved key down, so it has to be replaced.
    var keyRefused: Bool { isActive && controller.issue?.kind == .keyRejected }
    /// The saved key is fine but the model isn't.
    var modelRefused: Bool { isActive && controller.issue?.kind == .modelUnavailable }

    /// What's on screen is what the app is using, and it works.
    var ready: Bool {
        isActive && active.allowNetworkTransmission && !check.checking && !replacing && entry.isEmpty
            && !keyRefused && !modelRefused
            && !modelID.trimmed.isEmpty && modelID.trimmed == active.modelID
            && (!isLocal || endpointURL.trimmed == active.endpointURL)
    }

    /// There's a working key to go back to.
    var canKeepKey: Bool { replacing && !keyRefused }
    var asksForKey: Bool { !isLocal && (replacing || (saved == nil && !ready)) }
    var showsModel: Bool { provider != .openAIResponses || modelRefused || check.result == .noModelAccess }

    var modelChoices: [String] {
        Array((check.models.isEmpty || provider == .openRouter ? provider.suggestedModelIDs : check.models).prefix(20))
    }

    // MARK: Words

    static func name(_ provider: ModelProviderKind) -> String {
        provider == .customCompatible ? "Local server" : provider.shortName
    }

    var name: String { Self.name(provider) }

    /// Where your screen and voice go, said plainly before anything is sent.
    var destination: String {
        switch provider {
        case .openAIResponses: "Screenshots and your voice go to OpenAI."
        case .customCompatible: "Screenshots go to the server you choose."
        default: "Screenshots go to \(name). Your voice stays on this Mac."
        }
    }

    var actionTitle: String {
        if isLocal { return modelID.trimmed.isEmpty && check.models.isEmpty ? "Find models" : "Use server" }
        if asksForKey { return saved == nil ? "Connect" : "Replace key" }
        return "Use \(name)"
    }

    var canCheck: Bool {
        guard !check.checking else { return false }
        if isLocal { return !endpointURL.trimmed.isEmpty && (check.models.isEmpty || !modelID.trimmed.isEmpty) }
        return !asksForKey || !entry.trimmed.isEmpty
    }

    enum Note: Equatable { case info(String), good(String), problem(String) }

    /// One line under the rows: what went wrong, or what happens to the key.
    var note: Note? {
        switch check.result {
        case .noModelAccess?:
            return .problem(isLocal ? "Model not found. Choose one from the list."
                            : "This account can’t use \(modelID.trimmed). Choose another model or key.")
        case .rejected?: return .problem("\(name) didn’t accept this key. Check it was copied in full.")
        case .malformed?: return .problem(malformed)
        case .unreachable(let message)?: return .problem(message)
        case .connected?: return ready ? nil : .good(modelID.isEmpty ? "Server found. Choose a model." : "Model found.")
        case nil: break
        }
        if isLocal {
            guard !ready else { return nil }
            return ModelProviderKind.isLocalEndpoint(endpointURL)
                ? .info("Start the server first. The model must read images and use tools.")
                : .problem("This server is outside your Mac. Check the address first.")
        }
        if keyRefused, let saved { return .problem("\(name) didn’t accept \(saved). Paste a new key.") }
        if modelRefused { return .problem("This model can’t be used. Choose another one.") }
        guard asksForKey else { return nil }
        return .info(saved == nil ? "Your key is saved only on this Mac." : "Your current key stays until the new one works.")
    }

    private var malformed: String {
        switch provider {
        case .openAIResponses: "That doesn’t look like an OpenAI key. Keys start with “sk-”."
        case .anthropic: "That doesn’t look like an Anthropic key. Keys start with “sk-ant-”."
        case .openRouter: "That doesn’t look like an OpenRouter key. Keys start with “sk-or-”."
        default: "Check that the \(name) key was copied in full."
        }
    }

    // MARK: Changes

    /// Edits made by typing. Setting the same text again (as fields do on focus) must not drop a running check.
    func binding(_ path: ReferenceWritableKeyPath<KeySetup, String>, clearModels: Bool = false) -> Binding<String> {
        Binding(get: { self[keyPath: path] }, set: { value in
            guard self[keyPath: path] != value else { return }
            self.cancelCheck(clearModels: clearModels)
            self[keyPath: path] = value
        })
    }

    package func choose(_ next: ModelProviderKind) {
        guard next != provider else { return }
        cancelCheck(clearModels: true)
        provider = next
        loadSelection()
    }

    func chooseServer(port: Int) {
        cancelCheck(clearModels: true)
        endpointURL = "http://127.0.0.1:\(port)/v1"
        modelID = ""
        entry = ""
    }

    package func startReplacing() {
        cancelCheck()
        replacing = true
    }

    func keepKey() {
        cancelCheck()
        replacing = false
        entry = ""
    }

    func cancelCheck(clearModels: Bool = false) {
        request?.cancel()
        check.edit(clearModels: clearModels)
    }

    private func loadSelection() {
        // Coming back to the provider in use brings back what works, not its defaults.
        let start = isActive ? active : .defaultConfiguration(for: provider)
        modelID = start.modelID
        endpointURL = start.endpointURL
        saved = loadKey(provider).map(APIKeyValidator.masked)
        entry = ""
        replacing = keyRefused
    }

    package func submit() {
        guard canCheck else { return }
        let selection = provider
        let endpoint = endpointURL.trimmed
        let entered = entry.trimmed
        // Only carry forward a saved local key when staying on the same endpoint; never send it to a different server.
        let sameLocalServer = isLocal && isActive && endpoint == active.endpointURL
        let reuseSavedLocal = sameLocalServer && entered.isEmpty
        let typed = asksForKey || (isLocal && !entered.isEmpty)
        let key: String
        if isLocal {
            key = reuseSavedLocal ? (loadKey(selection) ?? "").trimmed : entered
        } else {
            key = typed ? entered : (loadKey(selection) ?? "").trimmed
        }
        guard !selection.requiresAPIKey || !key.isEmpty else {
            check.fail("No key found. Paste a key and try again.")
            return
        }
        let model = modelID.trimmed.isEmpty ? selection.defaultModelID : modelID.trimmed
        let id = check.begin()
        let checker = self.checker
        let isLocal = selection == .customCompatible
        request = Task { [weak self] in
            let response = await checker(selection, key, endpoint, model)
            guard let self, !Task.isCancelled, self.check.finish(id, response, provider: selection, model: model) else { return }
            if typed, !key.isEmpty {
                guard APIKeyStore.save(key, for: selection) else {
                    self.check.fail("Couldn’t save the key on this Mac. Check there’s free disk space and try again.")
                    return
                }
                self.saved = APIKeyValidator.masked(key)
            } else if isLocal, key.isEmpty, self.saved != nil {
                _ = APIKeyStore.save("", for: selection)
                self.saved = nil
            }
            self.modelID = model
            self.replacing = false
            self.entry = ""
            NotificationCenter.default.post(name: APIKeyStore.didChange, object: key, userInfo: [
                "provider": selection.rawValue, "modelID": model, "endpointURL": endpoint
            ])
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
