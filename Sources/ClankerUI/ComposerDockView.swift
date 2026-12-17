import AppKit
import ClankerCore
import SwiftUI

// MARK: - Composer Dock (glass capsule, status pill, listening lens)

public struct ComposerDockView: View {
    /// Asks the composer to expand and put the caret in its field.
    static let focusRequest = Notification.Name("ComputahLive.composer.focus")
    /// Opens (object `true`) or folds away (`false`) the expanded editor.
    static let editorRequest = Notification.Name("ComputahLive.composer.editor")

    @ObservedObject public var controller: LiveCompanionController
    @State private var isEditingPrompt: Bool
    @State private var showSettingsPopover = false
    @State private var modeWhileSettings: Mode?
    @ObservedObject private var cursorHome = CursorHome.shared
    @FocusState private var fieldFocused: Bool
    @State private var dismissedIssue: LiveIssue?
    @State private var speakingHeld = false
    @State private var speakToken = 0
    @State private var barHeight: CGFloat = 0
    /// The expanded editor: the bar's own glass opened up into a card.
    @State private var editing = false
    @State private var editorMounted = false
    /// Which words show inside the glass. They hand over in turn, never overlapping: the old ones are gone
    /// before the new ones arrive.
    @State private var showsBarWords = true
    @State private var showsEditorWords = false
    @Namespace private var glassNS
    @ObservedObject private var flight: ComposerFlight
    @Environment(\.renderingSnapshotPNG) private var renderingSnapshotPNG
    public var isStaticSnapshot: Bool
    public var onRequestFocus: ((Bool) -> Void)?
    public var onOpenPracticeStudio: (() -> Void)?
    public var onHide: (() -> Void)?
    private let onClose: (() -> Void)?
    /// Design captures only: stand-in helpers (and one hovered) without running real helper sessions.
    var previewHelpers: [HelperSummary]?
    var previewHover: String?
    private var helpers: [HelperSummary] { previewHelpers ?? controller.activeHelpers }

    /// Expanded: the glass capsule (plus a working pill while a task runs).
    /// Docked: the capsule folds into the lens orb over a pill with the task and Stop.
    /// Listening: the same orb-and-pill form, reading "Listening".
    private enum Mode: Equatable { case expanded, docked, listening }

    @Environment(\.colorScheme) private var colorScheme
    /// Light mode gets a softer, lighter cyan halo; dark mode the deeper accent blue.
    private var haloColor: Color {
        colorScheme == .light ? Color(red: 0.42, green: 0.78, blue: 1.0) : LiveVisualTokens.focusHalo
    }

    public init(
        controller: LiveCompanionController,
        initialEditing: Bool = false,
        isStaticSnapshot: Bool = false,
        flight: ComposerFlight = ComposerFlight(),
        onRequestFocus: ((Bool) -> Void)? = nil,
        onOpenPracticeStudio: (() -> Void)? = nil,
        onHide: (() -> Void)? = nil,
        onClose: (() -> Void)? = nil
    ) {
        self.controller = controller
        self._isEditingPrompt = State(initialValue: initialEditing)
        self.isStaticSnapshot = isStaticSnapshot
        self._flight = ObservedObject(wrappedValue: flight)
        self.onRequestFocus = onRequestFocus
        self.onOpenPracticeStudio = onOpenPracticeStudio
        self.onHide = onHide
        self.onClose = onClose ?? onHide
    }

    private var mode: Mode {
        // While Settings is open the composer holds still, so clicking a control can't fold it away.
        if let held = modeWhileSettings { return held }
        // Talking into a focused composer keeps the capsule (with live bars); otherwise voice folds into the orb.
        if controller.voiceState == .listening && !isEditingPrompt || controller.isCompactVoiceMode && !controller.isSessionRunning { return .listening }
        if controller.isCompactVoiceMode || controller.isSessionRunning && !isEditingPrompt { return .docked }
        return .expanded
    }

    private var motion: Animation? { controller.effectiveReduceMotion ? nil : .spring(response: 0.36, dampingFraction: 0.72) }

    public var body: some View {
        VStack(spacing: 12) {
            // No glass container: the shell morphs on its own, and the orb must stay a separate
            // piece of glass in front of the pill rather than fusing with it.
            Group {
                VStack(spacing: mode == .expanded ? 6 : -4) {
                    // The orb is always the orb: it flies out of the Dock, lands, and stays. The pill, or
                    // the field while typing, slides out from under it.
                    // Helpers rest beside it as marbles: an overlay, so the orb never moves off the pill's centre.
                    morphingShell
                        .overlay {
                            TeammateMarbles(
                                helpers: helpers,
                                animated: !isStaticSnapshot && !controller.effectiveReduceMotion,
                                externalHover: flight.hoveredHelperID,
                                useExternalHover: flight.pollsMarbleHover && previewHover == nil,
                                initialHover: previewHover
                            ) { id in
                                controller.stopHelper(id: id)
                            }
                        }
                        // Out of the Dock the orb leaves at the icon's size and swells to full size at once,
                        // then flies at full size, overshooting a touch as the flight spring settles.
                        .scaleEffect(orbFlightScale, anchor: .center)
                        .zIndex(1)
                    if mode == .expanded {
                        composerCapsule
                            .modifier(Emerge(scale: 0.7 + 0.3 * pillArrival, blur: 6 * (1 - pillArrival),
                                             offsetY: -14 * (1 - pillArrival), anchor: .top, opacity: Double(pillArrival)))
                            .transition(.asymmetric(
                                insertion: .modifier(active: Emerge(scale: 0.85, blur: 6, offsetY: -14, anchor: .top), identity: Emerge.identity)
                                    .animation(.spring(response: 0.42, dampingFraction: 0.8)),
                                removal: .modifier(active: Emerge(scale: 0.9, blur: 6, offsetY: -10, anchor: .top), identity: Emerge.identity)
                                    .animation(.easeIn(duration: 0.12))
                            ))
                        if controller.isSessionRunning && flight.progress > 0.9 { statusPill }
                    } else {
                        dockedPill
                            // Only once the orb has arrived does the pill slide out from under it;
                            // closing, it tucks away first and the orb flies back alone.
                            .modifier(Emerge(scale: 0.7 + 0.3 * pillArrival, blur: 6 * (1 - pillArrival),
                                             offsetY: -14 * (1 - pillArrival), anchor: .top, opacity: Double(pillArrival)))
                            // The pill slides out from under the orb a beat later, coming into focus.
                            .transition(.asymmetric(
                                insertion: .modifier(active: Emerge(scale: 0.85, blur: 6, offsetY: -14, anchor: .top), identity: Emerge.identity)
                                    .animation(.spring(response: 0.42, dampingFraction: 0.8).delay(0.1)),
                                removal: .modifier(active: Emerge(scale: 0.9, blur: 6, offsetY: -10, anchor: .top), identity: Emerge.identity)
                                    .animation(.easeIn(duration: 0.12))
                            ))
                    }
                }
            }
            // A whisper of motion blur at top speed; the orb stays crisp enough to read as the orb.
            .blur(radius: min(1.5, abs(flight.velocity) * 0.25))
            .opacity(flight.inPlace ? Double(min(1, max(0, flight.progress))) : Double(min(1, max(0, flight.progress) / 0.03)))
            // The AppKit menu anchor has no pixels and cannot be rendered by ImageRenderer.
            .background { if !renderingSnapshotPNG { menuAnchor } }

            if let issue = shownIssue, flight.progress > 0.9, !flight.onboardingVisible {
                IssueBanner(issue: issue, perform: { action in
                    switch action {
                    case .openScreenRecordingSettings: PermissionKind.screen.request()
                    case .openAccessibilitySettings: PermissionKind.accessibility.request()
                    case .openMicrophoneSettings: PermissionKind.microphone.request()
                    case .openSpeechSettings: PermissionKind.speech.request()
                    default: controller.perform(action)
                    }
                }, dismiss: { dismissedIssue = issue })
                    .transition(.opacity)
            }

            if let review = controller.pendingReview {
                ActionReviewCardView(
                    review: review,
                    onApprove: { controller.approvePendingReview() },
                    onCancel: { controller.denyPendingReview() }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            Spacer(minLength: 0)
        }
        .padding(.top, 18)
        .frame(width: ComposerPanelController.panelSize.width - 28)
        // Settings hangs from a fixed spot under the composer that never morphs, blurs or moves.
        .overlay(alignment: .top) {
            Color.clear
                .frame(width: ComposerPanelController.orbSize, height: ComposerPanelController.orbSize)
                .padding(.top, 18)
                .allowsHitTesting(false)
                .popover(isPresented: $showSettingsPopover, arrowEdge: .bottom) {
                    SettingsPopover(controller: controller)
                }
        }
        // The orb never leaves the composer now, so the cursor always has its home to rest in.
        .onAppear { if !isStaticSnapshot { cursorHome.orbVisible = true } }
        // A request that couldn't be sent comes back to the field, ready to edit and send again.
        .onChange(of: controller.unsentText) { _, text in
            guard let text, !text.isEmpty else { return }
            controller.promptText = text
            expand()
        }
        .onReceive(NotificationCenter.default.publisher(for: .liveIssueOpenSpendLimit)) { _ in showSettingsPopover = true }
        .onReceive(NotificationCenter.default.publisher(for: Self.focusRequest)) { _ in expand() }
        .onReceive(NotificationCenter.default.publisher(for: Self.editorRequest)) { note in
            (note.object as? Bool) == false ? closeEditor() : openEditor()
        }
        .onChange(of: controller.isSessionRunning) { _, running in if running { taskStarted() } }
        .onChange(of: controller.isUserSpeaking) { _, speaking in holdSpeaking(speaking) }
        // A big paste goes straight to the expanded editor, where there's room to read it.
        .onChange(of: controller.promptText) { old, new in
            if new.count - old.count > 160, isEditingPrompt, !editing { openEditor() }
        }
        .animation(controller.effectiveReduceMotion ? nil : .easeOut(duration: 0.15), value: shownIssue)
        .onChange(of: showSettingsPopover) { _, open in
            modeWhileSettings = open ? mode : nil
            if open { onRequestFocus?(true) }
        }
        .environment(\.liveStaticRender, isStaticSnapshot)
        .animation(motion, value: mode)
        // At the top, so the pill's centring animates with its width: both ends move together around the orb.
        .animation(pillMotion, value: pillContent.motionKey)
        .animation(pillMotion, value: controller.voiceState)
        .animation(pillMotion, value: flight.hovering)
        .animation(pillMotion, value: composerWidth)
        // Wrapping onto a new line grows the glass on the same calm spring instead of snapping.
        .animation(isEditingPrompt ? pillMotion : nil, value: controller.promptText)
        .animation(motion, value: controller.isSessionRunning)
        .animation(motion, value: controller.pendingReview?.id)
    }

    private func expand() {
        controller.isCompactVoiceMode = false
        isEditingPrompt = true
        onRequestFocus?(true)
        fieldFocused = true
    }

    // MARK: Morphing shell (orb <-> capsule)

    /// The composer and the orb are the same glass. Folding, it narrows and lifts into a circle while
    /// the field, bars and Stop blur out and the orb's light blurs in; unfolding is the reverse,
    /// with a little overshoot as the capsule reaches full width. In Dock flight the open capsule
    /// also resizes from a small blob.
    private var isOpen: Bool { mode == .expanded }

    /// Orb size along the Dock flight: the icon's orb at the tile, swelling to full size in the first
    /// stretch out of the Dock so it travels at full size, a few percent over on the spring's overshoot.
    /// Flying home it keeps full size until the last stretch, then shrinks into the icon's well.
    private var orbFlightScale: CGFloat {
        if flight.inPlace { return 0.9 + 0.1 * min(1, max(0, flight.progress)) }
        return Self.orbScale(progress: flight.progress, startScale: flight.startScale)
    }

    static func orbScale(progress p: CGFloat, startScale s0: CGFloat) -> CGFloat {
        let g = min(1, max(0, p / 0.22))
        let swell = 1 - pow(1 - g, 3)
        return (s0 + (1 - s0) * swell) * (1 + min(0.06, max(0, p - 1)))
    }

    /// 0 for most of the flight, then eases to 1 while the orb is still slowing into its spot, so the
    /// pill or field grows out from under it as it arrives rather than after.
    private var pillArrival: CGFloat {
        let t = min(1, max(0, (flight.progress - 0.68) / 0.32))
        return t * t * (3 - 2 * t)
    }


    /// The focus ring: shown only while the field really has the keyboard.
    private var menuAnchor: some View {
        ComposerMenuAnchor {
            Button("Settings…") { showSettingsPopover = true }
            Button("Clear Drawings") { controller.clearOverlay() }
            Toggle("Guide Only (No Clicks)", isOn: $controller.preferences.guideOnly)
                .disabled(controller.preferences.readOnlyGuidanceOnly)
            Button("Permissions…") { NotificationCenter.default.post(name: PermissionsWindowController.openRequest, object: nil) }
            Button("Practice Studio") { onOpenPracticeStudio?() }
            ShowInRecordingsToggle()
            Button("Model & API Key…") { NotificationCenter.default.post(name: OnboardingWindowController.apiKeyRequest, object: nil) }
            Button("Set Up Again…") { NotificationCenter.default.post(name: OnboardingWindowController.openRequest, object: nil) }
            if let onHide { Button("Hide Composer", action: onHide) }
            Button(controller.isCompactVoiceMode ? "Show Composer" : "Fold to Orb") {
                controller.isCompactVoiceMode.toggle()
            }
        }
    }

    private var showsHalo: Bool { isOpen && !editorMounted && (isStaticSnapshot ? isEditingPrompt : fieldFocused) }

    /// The field, as its own capsule of glass that slides out from under the orb while typing.
    /// A few words in, the field widens; a longer request wraps onto more lines, the ends staying round.
    private var composerWidth: CGFloat {
        let text = controller.promptText
        return text.split(whereSeparator: \.isWhitespace).count > 2 || text.count > 18 ? 336 : 256
    }


    /// Three lines is a lot for the bar: offer the expanded editor, in the right-hand column above the mic.
    private var offersEditor: Bool { barHeight >= 80 && !editing }

    private var composerShape: RoundedRectangle {
        RoundedRectangle(cornerRadius: editing ? ExpandedComposerView.cornerRadius : 18, style: .continuous)
    }

    /// The bar's first line sits 10pt down (row and field padding); the editor centres its first line on its
    /// 32pt corner control. This lines the two up so the words stay put as the bar opens.
    private static let editorLineShift: CGFloat = 10 + 8.5 - (ExpandedComposerView.textTop + MarkdownTheme.lineHeight / 2)

    /// One piece of glass that is the bar and, opened up, the expanded editor. It never leaves or comes
    /// back: the same glass resizes (top edge fixed, widening evenly) and rounds its corners, while the
    /// bar's words crossfade into the editor's in the same place. Nothing is recreated, so nothing flashes.
    private var composerCapsule: some View {
        composerContents
            .frame(width: editing ? ExpandedComposerView.size.width : composerWidth,
                   height: editing ? ExpandedComposerView.size.height : nil, alignment: .topLeading)
            .frame(minHeight: 36)
            .opacity(showsBarWords ? 1 : 0)
            .overlay(alignment: .topLeading) {
                if editorMounted {
                    ExpandedComposerView(text: $controller.promptText, onSend: {
                        controller.submitOrSteerPrompt()
                        closeEditor()
                    }, onCollapse: closeEditor, chrome: false)
                    .frame(width: ExpandedComposerView.size.width, height: ExpandedComposerView.size.height)
                    .offset(y: editing ? 0 : Self.editorLineShift)
                    .opacity(showsEditorWords ? 1 : 0)
                    .allowsHitTesting(editing)
                }
            }
            // Above the mic, on the centre of the field's top round end: the same column, the same circle.
            .overlay(alignment: .topTrailing) {
                if offersEditor {
                    Button(action: openEditor) {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.primary.opacity(0.7))
                            .frame(width: 24, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Expand")
                    .accessibilityLabel("Expand the composer")
                    .padding(.top, 5)
                    .padding(.trailing, 6)
                    .transition(.blurReplace)
                }
            }
            // Text never shows outside the glass, even while the glass is still catching up.
            .clipShape(composerShape)
            .liveGlass(composerShape, interactive: true, id: "composer", in: glassNS)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { if !editing { barHeight = $0 } }
            .background { shellHalo }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Composer")
            .hoverClose(enabled: onClose != nil, hovering: flight.hovering) { onClose?() }
    }

    private var editorMotion: Animation {
        controller.effectiveReduceMotion ? .easeInOut(duration: 0.2) : .spring(response: 0.46, dampingFraction: 0.9)
    }

    private func openEditor() {
        guard !editing else { return }
        editorMounted = true
        onRequestFocus?(true)
        let still = controller.effectiveReduceMotion
        withAnimation(editorMotion) { editing = true }
        withAnimation(.easeOut(duration: still ? 0.2 : 0.07)) { showsBarWords = false }
        withAnimation(.easeOut(duration: 0.2).delay(still ? 0 : 0.05)) { showsEditorWords = true }
    }

    /// Folds back into the bar. The caret moves to the bar first, at the end of the text (never selecting
    /// it all), so the bar is already laid out as it will be when the glass reaches it.
    private func closeEditor() {
        guard editing else { return }
        if !controller.promptText.isEmpty {
            fieldFocused = true
            DispatchQueue.main.async {
                let panel = NSApp.windows.first { $0 is NonActivatingComposerPanel && $0.isKeyWindow }
                if let field = panel?.firstResponder as? NSTextView {
                    field.setSelectedRange(NSRange(location: (field.string as NSString).length, length: 0))
                }
            }
        }
        let still = controller.effectiveReduceMotion
        withAnimation(.easeIn(duration: still ? 0.2 : 0.07)) { showsEditorWords = false }
        withAnimation(.easeOut(duration: 0.2).delay(still ? 0 : 0.05)) { showsBarWords = true }
        withAnimation(editorMotion) { editing = false } completion: {
            // The focus ring comes back softly once the glass is a bar again.
            withAnimation(.easeOut(duration: 0.15)) { editorMounted = false }
        }
    }


    private var shellOrbLayer: some View {
        LuminousVoiceOrbView(
            voiceLevel: mode == .listening ? max(controller.voiceLevel, 0.25) : 0.1,
            isListening: mode == .listening,
            phase: 0.8,
            size: ComposerPanelController.orbSize,
            animated: !isStaticSnapshot && !controller.effectiveReduceMotion,
            bare: true
        )
        // The agent cursor rests inside the orb; the orb swells a little as it leaves or lands.
        // The cursor rests on the orb like a sheet on glass, its shadow falling on the surface.
        .overlay { ResidentCursorMark(orbSize: ComposerPanelController.orbSize, animated: !isStaticSnapshot && !controller.effectiveReduceMotion) }
        .keyframeAnimator(initialValue: 1.0, trigger: cursorHome.isHome) { [still = controller.effectiveReduceMotion] orb, scale in
            orb.scaleEffect(still ? 1 : scale)
        } keyframes: { _ in
            SpringKeyframe(1.1, duration: 0.14, spring: .snappy)
            SpringKeyframe(1.0, duration: 0.4, spring: .bouncy)
        }
        .saturation(muted ? 0.25 : 1)
        .opacity(muted ? 0.75 : 1)
    }

    private var shellHalo: some View {
        RoundedRectangle(cornerRadius: (editing ? ExpandedComposerView.cornerRadius : 18) + 3, style: .continuous)
            .strokeBorder(haloColor.opacity(0.8), lineWidth: 2)
            .padding(-3)
            .shadow(color: haloColor.opacity(0.35), radius: 4)
            .opacity(showsHalo ? 1 : 0)
            .scaleEffect(showsHalo ? 1 : 0.97)
    }

    /// The orb: one piece of glass that flies out of the Dock and stays. Tapping it opens the field.
    private var morphingShell: some View {
        shellOrbLayer
            .frame(width: ComposerPanelController.orbSize, height: ComposerPanelController.orbSize)
            .clipShape(Circle())
            .contentShape(Circle())
            .gesture(TapGesture().onEnded { expand() })
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Clanker")
            .accessibilityHint("Opens the composer")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { expand() }
            .liveGlass(Circle(), interactive: true, id: "orb", in: glassNS)
    }

    private var composerContents: some View {
        HStack(alignment: .bottom, spacing: 12) {
            promptField
            micButton
            if controller.isSessionRunning {
                LiveStopButton(diameter: 26) { controller.triggerPhysicalTakeover(reason: .stopButton) }
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
            }
        }
        .padding(.leading, 16)
        // The last control sits on the centre of the field's round end, whichever one it is.
        .padding(.trailing, controller.isSessionRunning ? 5 : 6)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var promptField: some View {
        let placeholder = "Ask Clanker"
        if isStaticSnapshot {
            HStack(spacing: 1) {
                if isEditingPrompt {
                    Capsule().fill(LiveVisualTokens.accent).frame(width: 2, height: 17)
                }
                Text(controller.promptText.isEmpty ? placeholder : controller.promptText)
                    .foregroundStyle(controller.promptText.isEmpty ? AnyShapeStyle(.primary.opacity(0.7)) : AnyShapeStyle(.primary))
                Spacer(minLength: 0)
            }
            .font(.system(size: 14))
            .lineLimit(1...4)
            .padding(.vertical, 6)
        } else {
            // Return still sends; Option-Return starts a new line.
            TextField("", text: $controller.promptText, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                .padding(.vertical, 6)
                .background(alignment: .leading) {
                    if controller.promptText.isEmpty {
                        Text(placeholder).foregroundStyle(.primary.opacity(0.7)).allowsHitTesting(false)
                    }
                }
                // The placeholder goes with the first keystroke, never lingering as a ghost.
                .transaction { $0.animation = nil }
                .font(.system(size: 14))
                .foregroundStyle(.primary)
                .tint(LiveVisualTokens.accent)
                .focused($fieldFocused)
                .accessibilityLabel("Ask Clanker")
                .accessibilityHint("Type a request and press Return")
                .onAppear { if isEditingPrompt && controller.promptText.isEmpty { fieldFocused = true } }
                .onChange(of: fieldFocused) { _, focused in
                    // Clicking into Settings moves focus to the popover; that must not fold the composer.
                    if !focused && showSettingsPopover { return }
                    isEditingPrompt = focused
                    onRequestFocus?(focused)
                }
                .onSubmit {
                    controller.submitOrSteerPrompt()
                    fieldFocused = false
                }
                // Esc leaves the field and hands the keyboard back to the app you were in.
                .onExitCommand {
                    fieldFocused = false
                    NSWorkspace.shared.frontmostApplication.map { if $0 != .current { $0.activate() } }
                }
                // Clicking into another app takes the keyboard away; the ring goes with it.
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
                    guard note.object is NonActivatingComposerPanel, !showSettingsPopover else { return }
                    fieldFocused = false
                }
        }
    }

    private var micButton: some View {
        Button { controller.toggleVoice() } label: {
            Image(systemName: controller.voiceState == .muted ? "mic.slash" : controller.voiceState == .listening ? "mic.fill" : "mic")
                .font(.system(size: 15, weight: .light))
                .foregroundStyle(controller.voiceState == .listening ? AnyShapeStyle(LiveVisualTokens.accent) : AnyShapeStyle(.primary))
                .contentTransition(.symbolEffect(.replace))
            // As tall as Stop, so it shares the round end's centre on the last line of text.
            .frame(width: 24, height: 28)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(controller.voiceState == .listening ? "Stop talking" : "Talk")
        .accessibilityLabel(controller.voiceState == .listening ? "Stop voice" : "Start voice")
    }

    // MARK: Pills

    private var pillContent: PillContent {
        StatusLine.content(
            listening: controller.voiceState == .listening,
            muted: controller.voiceState == .muted,
            speaking: controller.isUserSpeaking || speakingHeld,
            running: controller.isSessionRunning,
            taskLabel: controller.taskLabel,
            liveTranscript: controller.liveTranscript,
        )
    }

    private var pillText: String { StatusLine.text(pillContent) }

    /// No bounce: the glass glides to its new width and settles.
    private var pillMotion: Animation {
        controller.effectiveReduceMotion ? .easeOut(duration: 0.18) : .spring(response: 0.5, dampingFraction: 0.9)
    }

    private func pillLabel(fontSize: CGFloat) -> some View {
        PillLabel(
            content: pillContent,
            fontSize: fontSize,
            shimmer: controller.isSessionRunning && !muted,
            reduceMotion: controller.effectiveReduceMotion,
            animated: !isStaticSnapshot && !controller.effectiveReduceMotion
        )
    }

    /// A new task starts fresh: whatever speech was being held belongs to the request just sent.
    private func taskStarted() {
        speakToken += 1
        speakingHeld = false
    }

    /// Speech detection flickers between words; the pill keeps hearing for a moment so it never ping-pongs.
    private func holdSpeaking(_ speaking: Bool) {
        speakToken += 1
        if speaking {
            speakingHeld = true
            return
        }
        let token = speakToken
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            if token == speakToken && !controller.isUserSpeaking { speakingHeld = false }
        }
    }

    /// Offline or reconnecting: the orb and pill go quiet rather than alarming.
    private var muted: Bool { StatusLine.muted(controller.issue) }

    /// The issue to show, unless the user dismissed this very one.
    private var shownIssue: LiveIssue? {
        guard let issue = controller.issue, issue != dismissedIssue else { return nil }
        return issue
    }

    private var statusPill: some View {
        pillLabel(fontSize: 13)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Status: \(pillText)")
            .accessibilityAddTraits(.updatesFrequently)
            .padding(.horizontal, 15)
            .frame(height: 30)
            .clipShape(Capsule())
            .liveGlass(Capsule(), id: "status", in: glassNS)
            .transition(.scale(scale: 0.6, anchor: .top).combined(with: .opacity))
    }

    private var dockedPill: some View {
        HStack(spacing: 9) {
            // Nothing on the left in voice mode: the slashed mic only while muted, or the mic to mute with
            // while the pointer is over the pill (like the hover ×).
            if let mic = StatusLine.mic(controller.voiceState, speaking: controller.isUserSpeaking || speakingHeld),
               mic == .muted || flight.hovering {
                PillMicButton(mic: mic, fontSize: 12) {
                    controller.toggleMicMute()
                }
                // Centred on the pill's round end, mirroring Stop on the other side.
                .padding(.leading, 12 - 11 - 12 * 0.8)
                .transition(.blurReplace)
            }
            // Only the text expands the composer; Stop and the mic must always win their own taps.
            pillLabel(fontSize: 12)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Status: \(pillText)")
                .accessibilityHint("Opens the composer")
                .accessibilityAddTraits([.updatesFrequently, .isButton])
                .contentShape(Rectangle())
                .onTapGesture(perform: expand)
            LiveStopButton(diameter: 16) { controller.triggerPhysicalTakeover(reason: .stopButton) }
        }
        .padding(.leading, 11)
        .padding(.trailing, 4)
        .frame(height: 24)
        .clipShape(Capsule())
        .liveGlass(Capsule(), interactive: true, id: "pill", in: glassNS)
        .hoverClose(enabled: onClose != nil, hovering: flight.hovering) { onClose?() }
    }
}

/// The standard panel close: a small glass × in the top-left corner that appears only while the
/// pointer is over the panel. It folds the composer into the Dock; it never stops the task, and it
/// sits opposite Stop so it can't take Stop's tap.
private struct HoverClose: ViewModifier {
    let enabled: Bool
    let hovering: Bool
    let action: () -> Void

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .topLeading) {
                if enabled && hovering {
                    Button(action: action) {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.primary)
                            .frame(width: 20, height: 20)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .liveGlass(Circle(), interactive: true)
                    .help("Close")
                    .accessibilityLabel("Close composer")
                    .offset(x: -6, y: -6)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

private extension View {
    func hoverClose(enabled: Bool, hovering: Bool, action: @escaping () -> Void) -> some View {
        modifier(HoverClose(enabled: enabled, hovering: hovering, action: action))
    }
}
