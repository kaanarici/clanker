import AppKit
import ComputahLiveCore
import SwiftUI

/// Checks an OpenAI API key with the free model-list endpoint and confirms the live model is
/// available to the account. Messages never contain the key.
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

    let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public static func looksLikeKey(_ key: String) -> Bool {
        key.hasPrefix("sk-") && key.count >= 20 && !key.contains(where: \.isWhitespace)
    }

    /// "sk-…ab12": enough to recognise the key, never enough to use it.
    public static func masked(_ key: String) -> String {
        "sk-…" + String(key.suffix(4))
    }

    public func check(_ rawKey: String) async -> Result {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.looksLikeKey(key) else { return .malformed }
        var request = URLRequest(url: Self.endpoint, timeoutInterval: 15)
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        do {
            let (data, response) = try await session.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            switch status {
            case 200:
                return Self.listsRequiredModel(data) ? .connected : .noModelAccess
            case 401, 403:
                return .rejected
            case 429:
                return .unreachable("OpenAI is rate limiting this key right now. Try again in a minute.")
            default:
                return .unreachable("OpenAI answered with an error (\(status)). Try again shortly.")
            }
        } catch {
            return .unreachable("Couldn't reach OpenAI. Check your connection and try again.")
        }
    }

    static func listsRequiredModel(_ data: Data) -> Bool {
        struct List: Decodable { struct Model: Decodable { let id: String }; let data: [Model] }
        guard let list = try? JSONDecoder().decode(List.self, from: data) else { return false }
        return list.data.contains { $0.id == requiredModel }
    }
}

/// Where the UI reads the saved key. Design shots swap in a fake one so no real key is ever read or shown.
@MainActor
enum KeySource {
    static var load: () -> String? = { APIKeyStore.load() }
}

/// The key step: connected state with a masked suffix, or a secure field to paste and check a key.
struct APIKeyPanel: View {
    var validator = APIKeyValidator()
    var onConnected: () -> Void = {}

    @State private var existing: String? = KeySource.load().map(APIKeyValidator.masked)
    @State private var replacing = false
    @State private var entry = ""
    @State private var checking = false
    @State private var result: APIKeyValidator.Result?
    @FocusState private var fieldFocused: Bool

    var isConnected: Bool { existing != nil && !replacing }

    var body: some View {
        VStack(spacing: 12) {
            if let existing, !replacing {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    Text("Connected").font(.system(size: 13.5, weight: .semibold))
                    Text(existing).font(.system(size: 13.5).monospaced()).foregroundStyle(.secondary)
                }
                Button("Replace key") {
                    replacing = true
                    result = nil
                }
                .buttonStyle(.plain)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(.secondary)
            } else {
                HStack(spacing: 8) {
                    // System font for the hint; monospace only for the key itself.
                    SecureField("", text: $entry)
                        .textFieldStyle(.plain)
                        .font(.system(size: 14).monospaced())
                        .focused($fieldFocused)
                        .onAppear { fieldFocused = true }
                        .background(alignment: .leading) {
                            if entry.isEmpty {
                                Text("Paste your OpenAI API key")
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
                    Link("Get a key", destination: APIKeyValidator.getKeyPage)
                    if existing != nil {
                        Button("Keep current key") { replacing = false; entry = ""; result = nil }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 12.5, weight: .medium))
            }
        }
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: result)
        .animation(.spring(response: 0.3, dampingFraction: 0.85), value: replacing)
    }

    @ViewBuilder
    private var statusLine: some View {
        switch result {
        case .none:
            Text("Stored only on this Mac.")
                .font(.system(size: 13)).foregroundStyle(.primary.opacity(0.6))
        case .connected?:
            EmptyView()
        case .noModelAccess?:
            status("This key works, but the account doesn't have access to \(APIKeyValidator.requiredModel) yet.", ok: false)
        case .rejected?:
            status("OpenAI didn't accept this key. Check it was copied in full.", ok: false)
        case .malformed?:
            status("That doesn't look like an OpenAI API key. Keys start with “sk-”.", ok: false)
        case .unreachable(let message)?:
            status(message, ok: false)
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
        let key = entry
        guard !key.isEmpty, !checking else { return }
        checking = true
        result = nil
        Task {
            let outcome = await validator.check(key)
            checking = false
            result = outcome
            if outcome == .connected {
                APIKeyStore.save(key.trimmingCharacters(in: .whitespacesAndNewlines))
                existing = APIKeyValidator.masked(key.trimmingCharacters(in: .whitespacesAndNewlines))
                entry = ""
                replacing = false
                NotificationCenter.default.post(name: APIKeyStore.didChange,
                                                object: key.trimmingCharacters(in: .whitespacesAndNewlines))
                onConnected()
            }
        }
    }
}
