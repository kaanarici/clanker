import AppKit

/// A normal quit request bound to one running process. Never redirects to the front window.
@MainActor
struct NamedAppQuit {
    let name: String
    let pid: UInt32
    let request: () -> Bool
    let exited: () -> Bool

    static func running() -> [Self] {
        NSWorkspace.shared.runningApplications.compactMap { app in
            app.activationPolicy == .regular ? bound(to: app) : nil
        }
    }

    static func bound(to app: NSRunningApplication) -> Self? {
        guard app.processIdentifier > 0, !app.isTerminated, app.isFinishedLaunching,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier,
              app.bundleIdentifier != "com.apple.finder", let name = app.localizedName else { return nil }
        return Self(name: name, pid: UInt32(app.processIdentifier),
                    request: { app.terminate() }, exited: { app.isTerminated })
    }

    /// Only the person's complete instruction can take this path. No app roles, partial matches,
    /// window titles or model-supplied shortcut labels.
    static func match(_ text: String, running: () -> [Self]) -> Self? {
        let words = text.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard let parsed = words.wholeMatch(of: #/^(?:(?:can|could|would) you )?(?:please )?(?:close|quit) (.+?)(?: for me)?(?:,? please)?[.!?]?$/#)
        else { return nil }
        let subject = String(parsed.1)
        let matches = running().filter {
            let name = $0.name.lowercased()
            return subject == name || subject == "the \(name) app" || subject == "\(name) app"
                || subject == "my \(name)" || subject == "my \(name) app"
        }
        return matches.count == 1 ? matches[0] : nil
    }
}

extension LiveCompanionController {
    func requestQuit(_ app: NamedAppQuit, epoch: UInt64, revision: UInt64) async {
        guard isCurrent(epoch), coordinator.steeringRevision == revision else { return }
        defer {
            if !Task.isCancelled, !stoppedByUser, coordinator.steeringRevision == revision {
                localQuitTask = nil
                observingQuit = false
                finishTask()
                if lastProblem != nil { taskLabel = "Paused" }
            }
        }
        if issue?.kind == .appStillOpen { clearBriefIssue() }
        timeline.firstToolCallNS = LiveClock.monotonicNanoseconds()
        let health = await computahClient?.health()
        guard isCurrent(epoch), coordinator.steeringRevision == revision else { return }
        guard let health, health.ok, let permissions = health.permissions else {
            lastProblem = "Couldn’t check the desktop driver."
            Self.log("quit result=driver_unavailable")
            return
        }
        guard isLive, !preferences.useOfflinePractice, !preferences.guideOnly, activeConfirm == nil,
              coordinator.allowsNamedAppQuit,
              !permissions.screenLocked, !permissions.secureInputActive else {
            lastProblem = preferences.guideOnly ? "Guide only is on." : "Input is paused."
            Self.log("quit result=blocked")
            return
        }
        lastVoiceSubmit?.hasVisibleAction = true
        let sent = !app.exited() && app.request()
        // Acceptance isn't proof of exit. Leave any save prompt and its decision with the person.
        if sent {
            observingQuit = true
            markFirstActionDone()
            for _ in 0..<30 {
                if app.exited() { break }
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, !stoppedByUser, coordinator.steeringRevision == revision else { return }
            }
        }
        if app.exited() {
            if keyboardTarget?.pid == app.pid { keyboardTarget = nil }
            if offSpaceWorkWindow?.pid == app.pid { offSpaceWorkWindow = nil }
            Self.log("quit result=exited")
        } else {
            Self.log(sent ? "quit result=still_running" : "quit result=declined")
            lastProblem = "\(app.name) is still open."
            showBriefly(LiveIssue(kind: .appStillOpen, title: "\(app.name) is still open",
                                  detail: "Check the app for a save prompt.", dismissible: true))
        }
    }
}
