import AppKit
import ClankerCore

/// "Check for Updates…" and a quiet daily check: tells you once per version, installs on your say-so.
@MainActor
final class UpdateFlow {
    private static let lastCheckKey = "ComputahLive.updates.lastCheck"
    private static let skippedKey = "ComputahLive.updates.skippedVersion"
    private var checking = false

    /// At most once a day, and only speaks up about a version you haven't already declined.
    func checkQuietly() {
        let defaults = UserDefaults.standard
        if let last = defaults.object(forKey: Self.lastCheckKey) as? Date, Date().timeIntervalSince(last) < 86_400 { return }
        defaults.set(Date(), forKey: Self.lastCheckKey)
        check(userAsked: false)
    }

    func check(userAsked: Bool) {
        guard !checking, let current = AppVersion.current else { return }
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
                guard let release = try await Updater.newerRelease(than: current) else {
                    if userAsked { alert("Clanker is up to date", "You have version \(current), the latest.") }
                    return
                }
                if !userAsked, UserDefaults.standard.string(forKey: Self.skippedKey) == release.version.description { return }
                offer(release, current: current)
            } catch {
                if userAsked { alert("Couldn't check for updates", error.localizedDescription) }
            }
        }
    }

    private func offer(_ release: Updater.Release, current: AppVersion) {
        let prompt = NSAlert()
        prompt.messageText = "Clanker \(release.version) is available"
        prompt.informativeText = "You have \(current). Clanker downloads the new version, checks it, and relaunches. Your key and settings stay."
        prompt.addButton(withTitle: "Install and Relaunch")
        prompt.addButton(withTitle: "Later")
        if release.pageURL != nil { prompt.addButton(withTitle: "What's New") }
        NSApp.activate()
        switch prompt.runModal() {
        case .alertFirstButtonReturn: install(release)
        case .alertThirdButtonReturn: release.pageURL.map { _ = NSWorkspace.shared.open($0) }
        default: UserDefaults.standard.set(release.version.description, forKey: Self.skippedKey)
        }
    }

    private func install(_ release: Updater.Release) {
        checking = true
        Task {
            defer { checking = false }
            do {
                let app = try await Updater.install(release)
                try Updater.relaunch(app)
                NSApp.terminate(nil)
            } catch {
                alert("Couldn't install the update", error.localizedDescription)
            }
        }
    }

    private func alert(_ title: String, _ detail: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = detail
        NSApp.activate()
        a.runModal()
    }
}
