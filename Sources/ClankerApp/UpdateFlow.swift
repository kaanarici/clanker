import AppKit
import ClankerCore

/// "Check for Updates…" and a quiet daily check, also in an app left open for weeks. Installs on your say-so.
@MainActor
final class UpdateFlow {
    private static let lastCheckKey = "ComputahLive.updates.lastCheck"
    private static let skippedKey = "ComputahLive.updates.skippedVersion"
    private static let skippedAtKey = "ComputahLive.updates.skippedAt"
    private var checking = false
    private var installing: NSPanel?
    private var timer: Timer?
    /// Nobody is at the Mac and nothing is running: a question can wait on screen without interrupting.
    var isQuiet: () -> Bool = { false }

    func start() {
        if isQuiet() { checkQuietly() }
        let timer = Timer(timeInterval: 3_600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { if let self, self.isQuiet() { self.checkQuietly() } }
        }
        timer.tolerance = 600
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// At most once a day, and only speaks up about a version you haven't already declined.
    func checkQuietly() {
        if UpdateSchedule.isDue(lastCheck: UserDefaults.standard.object(forKey: Self.lastCheckKey) as? Date) { check(userAsked: false) }
    }

    func check(userAsked: Bool) {
        guard !checking, installing == nil, let current = AppVersion.current else { return }
        if !userAsked && !isQuiet() { return }
        if Updater.isSourceBuild() {
            if userAsked {
                alert("This copy was built from source",
                      "To update it, run scripts/update.sh in your Clanker folder. It pulls the latest code, rebuilds and relaunches.")
            }
            return
        }
        checking = true
        Task {
            defer { checking = false }
            do {
                let found = try await Updater.newerRelease(than: current)
                guard let release = found else {
                    UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)
                    if userAsked { alert("Clanker is up to date", "You have version \(current), the latest.") }
                    return
                }
                let defaults = UserDefaults.standard
                if !userAsked {
                    guard isQuiet() else { return }
                    UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)
                    guard UpdateSchedule.mayOffer(release.version.description, declined: defaults.string(forKey: Self.skippedKey),
                                                  at: defaults.object(forKey: Self.skippedAtKey) as? Date) else { return }
                } else {
                    UserDefaults.standard.set(Date(), forKey: Self.lastCheckKey)
                }
                offer(release, current: current)
            } catch {
                if userAsked { alert("Couldn’t check for updates", error.localizedDescription) }
            }
        }
    }

    private func offer(_ release: Updater.Release, current: AppVersion) {
        let prompt = NSAlert()
        prompt.messageText = "Clanker \(release.version) is available"
        prompt.informativeText = "You have \(current). Clanker downloads the new version, checks it, and relaunches. Your key and settings stay."
        prompt.addButton(withTitle: "Install and Relaunch")
        prompt.addButton(withTitle: "Later")
        if release.pageURL != nil { prompt.addButton(withTitle: "What’s New") }
        NSApp.activate()
        switch prompt.runModal() {
        case .alertFirstButtonReturn: install(release)
        case .alertThirdButtonReturn: release.pageURL.map { _ = NSWorkspace.shared.open($0) }
        default:
            UserDefaults.standard.set(release.version.description, forKey: Self.skippedKey)
            UserDefaults.standard.set(Date(), forKey: Self.skippedAtKey)
        }
    }

    private func install(_ release: Updater.Release) {
        installing = progress("Downloading Clanker \(release.version)…")
        Task {
            defer { installing?.close(); installing = nil }
            do {
                let app = try await Updater.install(release)
                try Updater.relaunch(app)
                NSApp.terminate(nil)
            } catch {
                installing?.close()
                installing = nil
                alert("Couldn’t install the update", error.localizedDescription)
            }
        }
    }

    private func progress(_ title: String) -> NSPanel {
        let label = NSTextField(labelWithString: title), bar = NSProgressIndicator()
        bar.isIndeterminate = true
        bar.startAnimation(nil)
        let stack = NSStackView(views: [label, bar])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 10
        stack.edgeInsets = NSEdgeInsets(top: 18, left: 20, bottom: 20, right: 20)
        bar.widthAnchor.constraint(equalToConstant: 260).isActive = true
        let panel = NSPanel(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "Updating"
        panel.isReleasedWhenClosed = false
        panel.contentView = stack
        panel.setContentSize(stack.fittingSize)
        panel.center()
        panel.orderFrontRegardless()
        return panel
    }

    private func alert(_ title: String, _ detail: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = detail
        NSApp.activate()
        a.runModal()
    }
}
