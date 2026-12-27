import AppKit
import ClankerCore
import SwiftUI

/// Provider, model and key as rows. The buttons that act on it belong to the window around it.
struct KeyPanel: View {
    @ObservedObject var setup: KeySetup
    let ready: Bool
    var raised = false
    @FocusState private var focus: Field?
    private enum Field { case key, model, server }

    var body: some View {
        SetupGroup(raised: raised) {
            SetupRow(label: "Provider") {
                Spacer(minLength: 0)
                menu(setup.name) {
                    ForEach(ModelProviderKind.configurableLiveProviders) { item in
                        Toggle(KeySetup.name(item), isOn: Binding(get: { item == setup.provider }, set: { _ in setup.choose(item) }))
                    }
                }
                .accessibilityLabel("Provider: \(setup.name)")
            }
            if setup.isLocal { serverRow }
            if setup.showsModel { modelRow }
            keyRow
            if let note = setup.note { noteRow(note) }
        }
        .disabled(setup.check.checking)
        // A task, not onAppear: focus set before the field is in its window is dropped.
        .task(id: setup.asksForKey) {
            if setup.asksForKey, focus != .model, focus != .server { focus = .key }
        }
        // Explicitly clicking Replace or switching to a provider needing a key always focuses Key so ⌘V never lands in Model.
        .task(id: setup.replacing) {
            if setup.replacing { focus = .key }
        }
        .task(id: setup.provider) {
            if setup.asksForKey { focus = .key }
        }
        // A key can be turned down while this is open.
        .onChange(of: setup.keyRefused) { _, refused in if refused { setup.startReplacing() } }
        // A failed check hands back the field that needs attention (yield once so a newly-mounted modelRow is in the window).
        .onChange(of: setup.check.checking) { _, checking in
            guard !checking else { return }
            let target: Field? = setup.check.result == .noModelAccess ? .model : (setup.asksForKey ? .key : nil)
            guard let target else { return }
            Task { @MainActor in
                await Task.yield()
                focus = target
            }
        }
    }

    private var serverRow: some View {
        SetupRow(label: "Server") {
            TextField("http://127.0.0.1:11434/v1", text: setup.binding(\.endpointURL, clearModels: true))
                .focused($focus, equals: .server)
                .setupField(focused: focus == .server)
                .onSubmit(setup.submit)
                .accessibilityLabel("Server address")
            menu("Presets") {
                Button("Ollama") { setup.chooseServer(port: 11434) }
                Button("LM Studio") { setup.chooseServer(port: 1234) }
                Button("vLLM") { setup.chooseServer(port: 8000) }
            }
        }
    }

    private var modelRow: some View {
        SetupRow(label: "Model") {
            TextField("Model ID", text: setup.binding(\.modelID))
                .focused($focus, equals: .model)
                .setupField(focused: focus == .model, problem: setup.check.result == .noModelAccess || setup.modelRefused)
                .onSubmit(setup.submit)
            if !setup.modelChoices.isEmpty {
                menu("Choose") {
                    ForEach(setup.modelChoices, id: \.self) { id in
                        Button(id) { setup.binding(\.modelID).wrappedValue = id }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var keyRow: some View {
        if setup.asksForKey || setup.isLocal {
            SetupRow(label: "Key") {
                SecureField(setup.isLocal ? "Optional" : "Paste your \(setup.name) key", text: setup.binding(\.entry, clearModels: true))
                    .focused($focus, equals: .key)
                    .setupField(focused: focus == .key, problem: setup.check.result == .rejected || setup.check.result == .malformed)
                    .onSubmit(setup.submit)
                    .accessibilityLabel("\(setup.name) key")
                if let page = setup.provider.apiKeyPageURL {
                    Button("Get a key") { NSWorkspace.shared.open(page) }
                        .buttonStyle(.setup(.secondary, small: true))
                        .help("Opens \(page.host ?? "the provider’s site")")
                }
            }
        } else {
            SetupRow(label: "Key") {
                Text(setup.saved ?? "Set when Clanker was opened")
                    .font(.system(size: 13).monospaced())
                    .foregroundStyle(.quiet)
                    .accessibilityLabel(setup.saved.map { $0 == "••••" ? "Saved key" : "Saved key ending \($0.suffix(4))" } ?? "Set when Clanker was opened")
                if ready {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel("Connected")
                }
                Spacer(minLength: 0)
                Button("Replace") { setup.startReplacing() }
                    .buttonStyle(.setup(.secondary, small: true))
                    .accessibilityLabel("Replace key")
            }
        }
    }

    private func noteRow(_ note: KeySetup.Note) -> some View {
        let (text, symbol, color): (String, String, Color) = switch note {
        case .info(let text): (text, "info.circle", .secondary)
        case .good(let text): (text, "checkmark.circle.fill", .green)
        case .problem(let text): (text, "exclamationmark.circle.fill", .orange)
        }
        return HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: symbol).foregroundStyle(color).accessibilityHidden(true)
            Text(text).foregroundStyle(color == .orange ? .primary : .secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func menu(_ title: String, @ViewBuilder items: () -> some View) -> some View {
        Menu(content: items) {
            HStack(spacing: 5) {
                Text(title)
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(.quiet)
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.setup(.secondary, small: true))
        .fixedSize()
    }
}

/// The key on its own, from Settings, the composer's menu, or a refused key: only as big as it needs to be.
@MainActor
package final class KeyWindowController: NSObject, NSWindowDelegate {
    let setup: KeySetup
    private let controller: LiveCompanionController
    private let onClose: () -> Void
    package private(set) var window: NSWindow?

    package init(controller: LiveCompanionController, setup: KeySetup? = nil, onClose: @escaping () -> Void) {
        self.controller = controller
        self.setup = setup ?? KeySetup(controller: controller)
        self.onClose = onClose
        super.init()
    }

    package func show(hidden: Bool = false) {
        let win = window ?? SetupWindow.make("Model and Key", KeyWindowView(controller: controller, setup: setup) { [weak self] in
            self?.window?.close()
        })
        win.delegate = self
        window = win
        SetupWindow.present(win, hidden: hidden)
    }

    package func windowWillClose(_ notification: Notification) {
        setup.cancelCheck()
        window = nil
        onClose()
    }
}

struct KeyWindowView: View {
    @ObservedObject var controller: LiveCompanionController
    @ObservedObject var setup: KeySetup
    let close: () -> Void

    var body: some View {
        SetupSheet(title: title, subtitle: setup.destination) {
            KeyPanel(setup: setup, ready: setup.ready)
        } actions: {
            if setup.ready {
                Button("Done", action: close).buttonStyle(.setup(.primary)).keyboardShortcut(.defaultAction)
            } else {
                // Back to the key that works, or out if there isn't one.
                Button("Cancel") { if setup.canKeepKey { setup.keepKey() } else { close() } }
                    .buttonStyle(.setup(.secondary))
                    .keyboardShortcut(.cancelAction)
                Button(setup.actionTitle, action: setup.submit)
                    .buttonStyle(.setup(.primary, busy: setup.check.checking))
                    .disabled(!setup.canCheck)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .onExitCommand { if setup.ready { close() } }
    }

    private var title: String {
        if setup.ready { return "\(setup.name) is connected" }
        return setup.replacing ? "Replace your \(setup.name) key" : "Connect \(setup.isLocal ? "a local server" : setup.name)"
    }
}
