import AppKit
import SwiftUI

// Shared by onboarding, the key window and the permissions window: one set of buttons, rows and small windows.

/// Every button in setup. Primary is the one thing to do next, secondary a real alternative, quiet a way out.
struct SetupButtonStyle: ButtonStyle {
    enum Role { case primary, secondary, quiet }
    var role: Role = .primary
    /// For buttons inside a row.
    var small = false
    /// Shows a spinner in place of the title without changing the button's width.
    var busy = false

    func makeBody(configuration: Configuration) -> some View {
        Face(configuration: configuration, role: role, small: small, busy: busy)
    }

    private struct Face: View {
        let configuration: Configuration
        let role: Role
        let small: Bool
        let busy: Bool
        @State private var hovering = false
        @Environment(\.isEnabled) private var enabled
        @Environment(\.colorScheme) private var scheme
        @Environment(\.accessibilityReduceMotion) private var reduceMotion

        var body: some View {
            configuration.label
                .font(.system(size: small ? 12.5 : 13.5, weight: role == .primary ? .semibold : .medium))
                .lineLimit(1)
                .fixedSize()
                .opacity(busy ? 0 : 1)
                .overlay { if busy { ProgressView().controlSize(.small) } }
                .padding(.horizontal, role == .quiet ? 12 : small ? 13 : 20)
                .frame(height: small ? 28 : 36)
                .foregroundStyle(text)
                .background(Capsule().fill(fill))
                .contentShape([.interaction, .focusEffect], Capsule())
                .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
                .animation(reduceMotion ? nil : LiveVisualTokens.press, value: configuration.isPressed)
                .animation(.easeOut(duration: 0.12), value: hovering)
                .onHover { hovering = $0 }
        }

        private var text: Color {
            guard enabled else { return .primary.opacity(0.35) }
            switch role {
            case .primary: return scheme == .dark ? .black : .white
            case .secondary: return .primary
            case .quiet: return .primary.opacity(hovering ? 0.95 : 0.65)
            }
        }

        private var fill: Color {
            let lit = configuration.isPressed ? 2.0 : hovering ? 1.0 : 0
            guard enabled else { return role == .quiet ? .clear : .primary.opacity(0.08) }
            switch role {
            case .primary: return (scheme == .dark ? Color.white : Color(white: 0.08)).opacity(1 - lit * 0.1)
            case .secondary: return .primary.opacity(0.1 + lit * 0.04)
            case .quiet: return .primary.opacity(lit * 0.06)
            }
        }
    }
}

extension ButtonStyle where Self == SetupButtonStyle {
    static func setup(_ role: SetupButtonStyle.Role, small: Bool = false, busy: Bool = false) -> SetupButtonStyle {
        SetupButtonStyle(role: role, small: small, busy: busy)
    }
}

/// A group of rows. `raised` is the solid version that floats on onboarding's sky.
package struct SetupGroup<Content: View>: View {
    var raised = false
    let content: Content

    package init(raised: Bool = false, @ViewBuilder content: () -> Content) {
        self.raised = raised
        self.content = content()
    }

    package var body: some View {
        let shape = RoundedRectangle(cornerRadius: raised ? 18 : 14, style: .continuous)
        VStack(spacing: 0) {
            // A hairline between rows, never above the first.
            Group(subviews: content) { rows in
                ForEach(rows) { row in
                    if row.id != rows.first?.id {
                        Rectangle().fill(Color.primary.opacity(0.08)).frame(height: 1).padding(.leading, 16)
                    }
                    row
                }
            }
        }
        // The shadow belongs to the surface; on the whole group it would also fall from every button.
        .background {
            shape.fill(raised ? Color(nsColor: .windowBackgroundColor) : Color.primary.opacity(0.05))
                .shadow(color: .black.opacity(raised ? 0.25 : 0), radius: 18, y: 8)
        }
    }
}

/// A label on the left and its control filling the rest.
struct SetupRow<Control: View>: View {
    let label: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 10) {
            Text(label).font(.system(size: 13, weight: .medium)).frame(width: 62, alignment: .leading)
            control
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .frame(minHeight: 48)
    }
}

extension View {
    func setupField(focused: Bool = false, problem: Bool = false) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return textFieldStyle(.plain)
            .font(.system(size: 13))
            .padding(.horizontal, 10)
            .frame(height: 32)
            .frame(maxWidth: .infinity)
            .background(shape.fill(Color.primary.opacity(0.06)))
            .overlay(shape.strokeBorder(problem ? Color.orange.opacity(0.8) : focused ? Color.accentColor.opacity(0.8) : Color.primary.opacity(0.1),
                                        lineWidth: focused || problem ? 1.5 : 1))
    }
}

/// The body of a small setup window: what it is, the rows, then buttons on the right.
struct SetupSheet<Content: View, Actions: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let content: Content
    @ViewBuilder let actions: Actions

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.system(size: 20, weight: .semibold))
                Text(subtitle).font(.system(size: 13)).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.leading, 4)
            content
            HStack(spacing: 8) {
                Spacer()
                actions
            }
            .padding(.top, 2)
        }
        .padding(20)
        // Clear of the close button.
        .padding(.top, 22)
        .frame(width: 440)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

/// A small window with only a close button that is always exactly as tall as what's in it.
@MainActor
package enum SetupWindow {
    static func make(_ title: String, _ root: some View) -> NSWindow {
        let host = NSHostingController(rootView: root)
        host.sizingOptions = .preferredContentSize
        host.safeAreaRegions = []
        let win = NSWindow(contentViewController: host)
        win.styleMask = [.titled, .closable, .fullSizeContentView]
        win.title = title
        win.titlebarAppearsTransparent = true
        win.titleVisibility = .hidden
        win.isMovableByWindowBackground = true
        win.isReleasedWhenClosed = false
        win.standardWindowButton(.miniaturizeButton)?.isHidden = true
        win.standardWindowButton(.zoomButton)?.isHidden = true
        win.setContentSize(host.view.fittingSize)
        return win
    }

    /// `hidden` (design shots and tests) keeps the window under the desktop picture and never takes focus.
    package static func present(_ window: NSWindow, hidden: Bool) {
        AppDisplay.place(window, fromTop: 110)
        if hidden {
            window.level = AppDisplay.hiddenLevel
            window.orderFrontRegardless()
        } else {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
    }
}

/// Opens a fresh copy of the app and quits this one, or says it couldn't.
@MainActor
func relaunchApp(onFailure: @escaping @MainActor () -> Void) {
    let config = NSWorkspace.OpenConfiguration()
    config.createsNewApplicationInstance = true
    config.arguments = Array(CommandLine.arguments.dropFirst())
    NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: config) { app, error in
        DispatchQueue.main.async {
            if app != nil && error == nil { NSApp.terminate(nil) } else { onFailure() }
        }
    }
}
