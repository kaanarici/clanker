import AppKit
import Combine
import ClankerCore
import ClankerUI
import Foundation

// MARK: - AppKit Application Delegate (Native macOS Companion)

@MainActor
final class ClankerAppDelegate: NSObject, NSApplicationDelegate {
    private let controller: LiveCompanionController
    private var overlayManager: OverlayStageManager?
    private var widgetManager: WidgetPanelManager?
    private var composerController: ComposerPanelController?
    private var studioController: PracticeStudioWindowController?
    private var inputMonitor: PhysicalInputMonitor?
    private var confirmLocalMonitor: Any?
    private var composerShown = false
    private var voiceWatch: AnyCancellable?
    private var cursorLogTimer: Timer?
    private let permissions = PermissionsWindowController()
    private let updates = UpdateFlow()

    /// The app in front when Clanker was opened over a full screen one.
    private let openedOver: pid_t?

    init(preferences: CompanionPreferences, openedOver: pid_t?) {
        self.openedOver = openedOver
        self.controller = AppLaunch.makeController(preferences, key: resolvedAPIKey, openAIKey: resolvedOpenAIKey)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let overlays = OverlayStageManager(controller: controller)
        overlays.start()
        self.overlayManager = overlays

        let widgets = WidgetPanelManager(controller: controller)
        widgets.start()
        self.widgetManager = widgets

        let studio = PracticeStudioWindowController(controller: controller)
        self.studioController = studio

        let composer = ComposerPanelController(controller: controller)
        composer.onOpenPracticeStudio = { [weak studio] in
            studio?.show()
        }
        composer.show()
        self.composerController = composer
        // Asked while Clanker is still starting, macOS would switch desktops after all.
        if let openedOver { DispatchQueue.main.async { [weak self] in self?.comeForward(over: openedOver) } }

        // Exclude our composer + overlays + floating widgets from ScreenCaptureKit capture
        // across launch, display reconfiguration, and widget open/close.
        overlays.additionalExcludedWindowNumbers = { [weak composer, weak widgets] in
            var ids = widgets?.widgetWindowNumbers ?? []
            if let compWin = composer?.windowNumber {
                ids.insert(compWin)
            }
            return ids
        }
        widgets.onPanelsChanged = { [weak overlays] in
            overlays?.syncExcludedWindows()
        }
        overlays.syncExcludedWindows()

        NSApp.mainMenu = buildMainMenu()
        NotificationCenter.default.addObserver(forName: Updater.checkRequest, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.updates.check(userAsked: true) }
        }
        updates.isQuiet = { [weak self] in self.map { !$0.controller.isSessionRunning && $0.controller.userIdleSeconds() > 60 } ?? false }
        updates.start()
        NotificationCenter.default.addObserver(forName: APIKeyStore.didChange, object: nil, queue: .main) { [weak self] note in
            let key = note.object as? String ?? ""
            let info = note.userInfo
            MainActor.assumeIsolated {
                guard let self else { return }
                if let rawProvider = info?["provider"] as? String,
                   let provider = ModelProviderKind(rawValue: rawProvider) {
                    var cfg = ModelConfiguration.defaultConfiguration(for: provider)
                    if let modelID = info?["modelID"] as? String, !modelID.isEmpty {
                        cfg.modelID = modelID
                    }
                    if let endpoint = info?["endpointURL"] as? String, !endpoint.isEmpty {
                        cfg.endpointURL = endpoint
                    }
                    self.controller.setProviderConfiguration(cfg, apiKey: key)
                } else {
                    self.controller.setAPIKey(key)
                }
            }
        }
        // "Computer": bring the composer out of the Dock and start listening. The wake engine has
        // already let go of the microphone by the time this runs.
        NotificationCenter.default.addObserver(forName: .wakeWordSummonVoice, object: nil, queue: nil) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.composerController?.show()
                if self.controller.voiceState != .listening && self.controller.voiceState != .muted {
                    self.controller.toggleVoice()
                }
            }
        }
        NotificationCenter.default.addObserver(forName: PermissionsWindowController.openRequest, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.permissions.show() }
        }
        // Only show the standalone Permissions window on launch for returning users;
        // first-run onboarding already walks through permissions in one window.
        if OnboardingWindowController.isCompleted && !PermissionsWindowController.allGranted {
            permissions.show()
        }
        controller.agentVisibleOwnWindowNumbers = { PracticeSurfaces.windowNumbers }
        controller.displayForNewTask = { [weak self] in
            if let id = self?.composerController?.displayID { return id }
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
            return (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
        }
        if controller.preferences.model.allowNetworkTransmission {
            Task { @MainActor in
                await controller.startLiveSession()
                controller.warmUpModelConnection()
            }
        }

        let monitor = PhysicalInputMonitor(controller: controller)
        monitor.start()
        self.inputMonitor = monitor

        confirmLocalMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .leftMouseDown]) { [weak self] event in
            guard let self, self.controller.hasWaitingConfirm else { return event }
            if event.type == .keyDown, event.keyCode == 48 { // Tab
                if self.controller.handleConfirmTabKey() {
                    return nil
                }
            } else if event.type == .leftMouseDown {
                var ownControls = self.widgetManager?.widgetWindowNumbers ?? []
                if let compWin = self.composerController?.windowNumber {
                    ownControls.insert(compWin)
                }
                guard LiveCompanionController.shouldInterceptConfirmClick(
                    windowNumber: event.window?.windowNumber,
                    excludedControlWindowNumbers: ownControls
                ) else { return event }
                let loc = NSEvent.mouseLocation
                let primaryH = NSScreen.screens.first?.frame.height ?? self.controller.primaryDisplayHeight
                let cgPt = CGPoint(x: loc.x, y: primaryH - loc.y)
                if self.controller.handleConfirmClick(atCGPoint: cgPt) {
                    return nil
                }
            }
            return event
        }

        // Where the pointer is matters for "this one" and for marks left on another display: while the composer is on
        // screen or the mic is on. In the Dock nothing wakes the processor.
        composerController?.onScreen = { [weak self] shown in self?.composerShown = shown; self?.watchCursor() }
        voiceWatch = controller.$voiceState.sink { [weak self] _ in DispatchQueue.main.async { self?.watchCursor() } }

        if !controller.preferences.model.allowNetworkTransmission {
            Task {
                await controller.checkComputahHealth()
            }
        }
    }

    /// Comes forward as if opened once more, which leaves the full screen app in view. Not if the person has moved on.
    private func comeForward(over opened: pid_t) {
        NSApp.setActivationPolicy(.regular)
        guard let front = NSWorkspace.shared.frontmostApplication, front == .current || front.processIdentifier == opened else { return }
        let how = NSWorkspace.OpenConfiguration()
        // Without an event of its own it would be the one for a click on the Dock icon, which folds the composer away.
        how.appleEvent = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEOpenApplication),
                                                targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                                transactionID: AETransactionID(kAnyTransactionID))
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: how)
    }

    private func watchCursor() {
        let on = composerShown || controller.voiceState == .listening || controller.voiceState == .muted
        guard on != (cursorLogTimer != nil) else { return }
        cursorLogTimer?.invalidate()
        cursorLogTimer = nil
        guard on else { return }
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let loc = NSEvent.mouseLocation
                let primaryHeight = NSScreen.screens.first?.frame.height ?? self.controller.primaryDisplayHeight
                let screen = NSScreen.screens.first { $0.frame.contains(loc) } ?? NSScreen.main
                let displayID = (screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()
                self.controller.recordUserCursor(cgPoint: CGPoint(x: loc.x, y: primaryHeight - loc.y), displayID: displayID)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        cursorLogTimer = timer
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        composerController?.show()
        return true
    }

    private func buildMainMenu() -> NSMenu {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let menu = NSMenu()
        menu.addItem(withTitle: "About Clanker", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        menu.addItem(item("Check for Updates…", #selector(checkForUpdates), ""))
        menu.addItem(.separator())
        menu.addItem(item("Show Composer", #selector(showComposer), "k"))
        menu.addItem(item("Settings…", #selector(showSettings), ","))
        menu.addItem(item("Permissions…", #selector(showPermissions), ""))
        menu.addItem(item("Practice Studio", #selector(showPractice), ""))
        menu.addItem(item("Copy Bug Report", #selector(copyBugReport), ""))
        menu.addItem(.separator())
        menu.addItem(withTitle: "Hide Clanker", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        menu.addItem(withTitle: "Quit Clanker", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = menu

        // Standard Edit menu so Cmd+V/C/X/A/Z work in SwiftUI TextFields and SecureFields.
        let editItem = NSMenuItem()
        main.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu

        return main
    }

    private func item(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    @objc private func showComposer() { composerController?.show() }
    @objc private func showSettings() {
        composerController?.show()
        // Settings hangs from the open composer.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { NotificationCenter.default.post(name: .openClankerSettings, object: nil) }
    }
    @objc private func showPermissions() { permissions.show() }
    @objc private func showPractice() { studioController?.show() }
    @objc private func copyBugReport() { BugReport.copy(for: controller) }
    @objc private func checkForUpdates() { updates.check(userAsked: true) }

    func applicationWillTerminate(_ notification: Notification) {
        cursorLogTimer?.invalidate()
        cursorLogTimer = nil
        if let local = confirmLocalMonitor {
            NSEvent.removeMonitor(local)
            confirmLocalMonitor = nil
        }
        inputMonitor?.stop()
        widgetManager?.stop()
        overlayManager?.stop()
        controller.audioPipeline.stopMicrophone(playCue: false)
        controller.computahClient?.terminate()
    }
}

// MARK: - Entry Point

let args = CommandLine.arguments
if args.contains("--help") || args.contains("-h") {
    print("""
    Clanker: a voice and text companion that sees your screen and acts on it.

    Usage: Clanker [options]
      --practice              Offline practice mode: no network, a scripted model
      --voice <transcribe|native>
                              transcribe (default): your words are transcribed, then the model acts;
                              native: a speech model hears you directly
      --exclude-app <id>      Hide an app’s windows and lock Guide only (repeatable)
      --share-app <bundle-id> Show only this app’s windows in Guide only mode for this launch
      --read-only             Draw and point only; never click or type
      --api-key-file <path>   Save an OpenAI API key from a file, then start
      -h, --help              Show this help
    """)
    exit(0)
}

if let bad = AppLaunch.unknownOption(args) {
    fputs("unknown option: \(bad)\nRun with --help to see the options.\n", stderr)
    exit(1)
}

// One copy at a time: a second launch brings the running one forward and quits.
let ownExecutable = Bundle.main.executableURL?.lastPathComponent ?? "clanker"
if let other = AppLaunch.otherInstance(
    bundleID: Bundle.main.bundleIdentifier, executable: ownExecutable, ownPID: ProcessInfo.processInfo.processIdentifier,
    running: NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0.bundleIdentifier, $0.executableURL?.lastPathComponent) }) {
    if args.contains("--share-app") || args.contains("--exclude-app") {
        fputs("Quit the running copy of Clanker before changing sharing.\n", stderr)
        exit(1)
    }
    NSRunningApplication(processIdentifier: other)?.activate()
    exit(0)
}

let savedPreferences = PreferencesStore.load()
let startupProvider: ModelProviderKind = {
    if let saved = savedPreferences?.model.provider, saved != .offlineRehearsal {
        return saved
    }
    return .openAIResponses
}()
let useKeylessServer = startupProvider == .customCompatible && savedPreferences?.compatibleServerIsKeyless == true
let offline = args.contains("--practice") || savedPreferences?.useOfflinePractice == true
let resolvedAPIKey = offline || useKeylessServer ? nil : AppLaunch.resolveAPIKey(args, for: startupProvider)
let resolvedOpenAIKey = startupProvider == .openAIResponses ? resolvedAPIKey
    : (offline || savedPreferences?.model.isLocalEndpoint == true ? nil : AppLaunch.resolveAPIKey(args, for: .openAIResponses))

let prefs = AppLaunch.parsePreferences(
    args,
    hasKey: resolvedAPIKey != nil,
    saved: savedPreferences,
    hasOpenAIKey: resolvedOpenAIKey != nil
)
MainActor.assumeIsolated {
    let app = NSApplication.shared
    // A normal app that opens over a full screen one takes the person to the first desktop. One without a Dock icon doesn't.
    // Over a full screen app there is no menu bar.
    let onScreen = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
    let menuBarShows = onScreen.contains {
        $0[kCGWindowLayer as String] as? Int == Int(CGWindowLevelForKey(.mainMenuWindow)) && $0[kCGWindowOwnerName as String] as? String == "Window Server"
    }
    // Its owner is asked for by its window: macOS names us as the front app already.
    let openedOver = menuBarShows ? nil : onScreen.first { $0[kCGWindowLayer as String] as? Int == 0 }?[kCGWindowOwnerPID as String] as? pid_t
    app.setActivationPolicy(openedOver == nil ? .regular : .accessory)
    let delegate = ClankerAppDelegate(preferences: prefs, openedOver: openedOver)
    app.delegate = delegate
    app.run()
}
