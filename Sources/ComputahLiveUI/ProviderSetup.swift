import ComputahLiveCore
import Foundation

/// A model list is discovery only. A check applies to one unchanged selection.
struct ProviderSetup {
    private(set) var result: APIKeyValidator.Result?
    private(set) var models: [String] = []
    private var pending: UUID?
    var checking: Bool { pending != nil }

    mutating func edit(clearModels: Bool = false) {
        pending = nil
        result = nil
        if clearModels { models = [] }
    }

    mutating func begin() -> UUID {
        let id = UUID()
        pending = id
        result = nil
        return id
    }

    mutating func finish(_ id: UUID, _ response: APIKeyValidator.ProviderCheckResult,
                         provider: ModelProviderKind, model: String) -> Bool {
        guard pending == id else { return false }
        pending = nil
        models = response.discoveredModels
        result = response.result
        guard result == .connected else { return false }
        if provider == .customCompatible {
            guard !models.isEmpty else {
                result = .unreachable("No models found. Load a vision model on the server and check again.")
                return false
            }
            guard !model.isEmpty else { return false }
            guard models.contains(model) else {
                result = .noModelAccess
                return false
            }
        }
        return !model.isEmpty
    }

    mutating func fail(_ message: String) {
        pending = nil
        result = .unreachable(message)
    }
}
