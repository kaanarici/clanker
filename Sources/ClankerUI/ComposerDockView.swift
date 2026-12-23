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
    /// Bumped by every open and fold, so a late step of one never lands on the other.
    @State private var editorGen = 0
    /// How far the glass has opened into the editor, 0 to 1, on the same spring as its size.
    @State private var editorOpen: CGFloat = 0
    @State private var host = HostWindow.Ref()
    /// Whether the bar's field has more of the draft above or below the lines it shows.
    @State private var barOverflow = HostWindow.Overflow()
    @Namespace private var glassNS
    @ObservedObject private var flight: ComposerFlight
    @Environment(\.renderingSnapshotPNG) private var renderingSnapshotPNG
    public var isStaticSnapshot: Bool
    public var onRequestFocus: (() -> Void)?
    public var onOpenPracticeStudio: (() -> Void)?
    public var onHide: (() -> Void)?
    private let onClose: (() -> Void)?
    /// Design captures only: stand-in helpers (and one hovered) without running real helper sessions.
    var previewHelpers: [HelperSummary]?
    var previewHover: String?
    /// Design captures only: open the expanded editor as the view appears.
    var previewEditorOpen = false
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
        onRequestFocus: (() -> Void)? = nil,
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

    private var still: Bool { controller.effectiveReduceMotion }
    /// The orb is on screen only while the mic is on.
    private var showsOrb: Bool { VoiceOrb.shows(controller.voiceState) }
    private var orbWeight: CGFloat { showsOrb ? 1 : 0 }
    /// The orb grows in with the mic and melts away after it; with Reduce Motion it only fades.
    private var orbMotion: Animation { still ? .easeOut(duration: 0.18) : .spring(response: 0.42, dampingFraction: 0.82) }
    /// How long the orb waits for the bar to clear its spot when the mic comes on.
    private static let orbWait = 0.16
    /// The bar slides out from under the orb's spot quickly; moving back it waits for the orb to melt.
    private var barShift: Animation {
        let move: Animation = still ? .easeOut(duration: 0.16) : .spring(response: 0.28, dampingFraction: 0.92)
        return showsOrb ? move : move.delay(still ? 0.18 : 0.1)
    }

    public var body: some View {
        VStack(spacing: 12) {
            // No glass container: the shell morphs on its own, and the orb must stay a separate
            // piece of glass in front of the pill rather than fusing with it.
            ZStack(alignment: .top) {
                // The bar, or the pill, sits under the orb with voice and in the orb's own spot without it.
                VStack(spacing: 6) {
                    if mode == .expanded {
                        let a = barArrival
                        composerCapsule
                            .padding(.top, editing ? VoiceOrb.editorDrop : 0)
                            .modifier(Emerge(scale: 0.7 + 0.3 * a, blur: 6 * (1 - a),
                                             offsetY: -14 * (1 - a), anchor: .top, opacity: Double(a)))
                            .transition(.asymmetric(
                                // A beat late, so a melting orb is gone before the bar takes its spot.
                                insertion: .modifier(active: Emerge(scale: 0.85, blur: 6, offsetY: -14, anchor: .top), identity: Emerge.identity)
                                    .animation(.spring(response: 0.42, dampingFraction: 0.8).delay(0.1)),
                                removal: .modifier(active: Emerge(scale: 0.9, blur: 6, offsetY: -10, anchor: .top), identity: Emerge.identity)
                                    .animation(.easeIn(duration: 0.12))
                            ))
                        if controller.isSessionRunning && flight.progress > 0.9 { statusPill }
                    } else {
                        dockedPill
                            // Only once the orb has arrived does the pill slide out from under it;
                            // closing, it tucks away first and the orb flies back alone.
                            // Typed, like the bar, it waits for the orb from the Dock to go.
                            .modifier(Emerge(scale: 0.7 + 0.3 * barArrival, blur: 6 * (1 - barArrival),
                                             offsetY: -14 * (1 - barArrival), anchor: .top, opacity: Double(barArrival)))
                            // The pill slides out from under the orb a beat later, coming into focus.
                            .transition(.asymmetric(
                                insertion: .modifier(active: Emerge(scale: 0.85, blur: 6, offsetY: -14, anchor: .top), identity: Emerge.identity)
                                    .animation(.spring(response: 0.42, dampingFraction: 0.8).delay(0.1)),
                                removal: .modifier(active: Emerge(scale: 0.9, blur: 6, offsetY: -10, anchor: .top), identity: Emerge.identity)
                                    .animation(.easeIn(duration: 0.12))
                            ))
                    }
                }
                .padding(.top, VoiceOrb.contentTop(orb: showsOrb, expanded: mode == .expanded))
                // The bar clears the orb's spot before the orb grows in, and waits for it to melt before
                // moving back, so the two are never drawn on top of each other.
                .animation(barShift, value: showsOrb)
                // The orb is the voice. Typed, it stays mounted, unseen, so it can grow in when the mic comes on.
                morphingShell
                    .modifier(Emerge(scale: still ? 1 : 0.6 + 0.4 * orbWeight, blur: still ? 0 : 6 * (1 - orbWeight),
                                     offsetY: 0, anchor: .center, opacity: Double(orbWeight)))
                    // Leaving, it is gone before the bar's words slide under it, so no blur crosses them.
                    .animation(showsOrb ? orbMotion.delay(Self.orbWait) : .easeOut(duration: still ? 0.18 : 0.1), value: showsOrb)
                    .allowsHitTesting(orbWeight > 0.5)
                    .accessibilityHidden(orbWeight < 0.5)
                    .scaleEffect(orbFlightScale, anchor: .center)
                    .opacity(flight.inPlace ? 1 : Double(OrbFlight.live(flight.progress)))
                // Helpers rest on the orb's shoulders, or beside the bar's ends when typing. An overlay on the
                // orb's spot, so neither the orb nor the bar ever shifts for them.
                Color.clear
                    .frame(width: ComposerPanelController.orbSize, height: ComposerPanelController.orbSize)
                    .overlay {
                        TeammateMarbles(
                            helpers: helpers,
                            animated: !isStaticSnapshot && !still,
                            externalHover: flight.hoveredHelperID,
                            useExternalHover: flight.pollsMarbleHover && previewHover == nil,
                            initialHover: previewHover,
                            offset: { [orb = showsOrb, width = flight.contentWidth] i, n in
                                VoiceOrb.marbleOffset(index: i, count: n, orb: orb, contentWidth: width)
                            }
                        ) { id in
                            controller.stopHelper(id: id)
                        }
                    }
                    .scaleEffect(showsOrb ? orbFlightScale : 1, anchor: .center)
                    .opacity(Double(wordsShown))
                    // They ride the bar's ends as it resizes instead of jumping ahead of it.
                    .animation(still ? nil : motion, value: flight.contentWidth)
            }
            .animation(orbMotion, value: showsOrb)
            // Only fade when no Dock position is available.
            .opacity(flight.inPlace ? Double(min(1, max(0, flight.progress))) : 1)
            // The AppKit menu anchor has no pixels and cannot be rendered by ImageRenderer.
            .background { if !renderingSnapshotPNG { menuAnchor; HostWindow(ref: host) } }

            if let issue = shownIssue, flight.progress > 0.9, !flight.onboardingVisible {
                IssueBanner(issue: issue, perform: { action in
                    switch action {
                    case .openScreenRecordingSettings: PermissionKind.screen.request()
                    case .openAccessibilitySettings: PermissionKind.accessibility.request()
                    case .openMicrophoneSettings: PermissionKind.microphone.request()
                    case .openSpeechSettings: PermissionKind.speech.request()
                    default: controller.perform(action)
                    }
                }, dismiss: { controller.dismissIssue() })
                    .takesPointer(in: flight)
                    .transition(.opacity)
            }

            if let review = shownReview {
                ActionReviewCardView(
                    review: review,
                    initialDetail: .fullWhenClipped,
                    onApprove: { controller.approvePendingReview(expected: review) },
                    onCancel: { controller.denyPendingReview(expected: review) },
                    onScroll: { controller.notePendingReviewScrolled(expected: review) }
                )
                .takesPointer(in: flight)
                .id(review.id)
                .padding(.top, 8)
                .transition(.opacity)
            }

            Spacer(minLength: 0)
        }
        .offset(flight.nudge)
        .overlay(alignment: .top) { flightPicture }
        .padding(.top, 18)
        .padding(.horizontal, 14)
        .frame(width: ComposerPanelController.panelSize.width)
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
        .onAppear {
            if !isStaticSnapshot { cursorHome.orbVisible = true }
            if previewEditorOpen { openEditor() }
        }
        // A request that couldn't be sent comes back to the field, ready to edit and send again.
        .onChange(of: controller.unsentText) { _, text in
            // Never over a draft begun since, and never taking the keyboard from the app they are typing in.
            guard let text, !text.isEmpty, controller.promptText.isEmpty || controller.promptText == text else { return }
            controller.promptText = text
            if hasKeyboard { expand() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .openClankerSettings)) { _ in showSettingsPopover = true }
        .onReceive(NotificationCenter.default.publisher(for: Self.focusRequest)) { _ in expand() }
        .onReceive(NotificationCenter.default.publisher(for: Self.editorRequest)) { note in
            (note.object as? Bool) == false ? closeEditor() : openEditor()
        }
        .onChange(of: controller.isSessionRunning) { _, running in
            if running { taskStarted() } else { takeNextWords() }
        }
        .onChange(of: controller.isUserSpeaking) { _, speaking in holdSpeaking(speaking) }
        // A big paste goes straight to the expanded editor, where there's room to read it.
        .onChange(of: controller.promptText) { old, new in
            // The bar never shows the pasted text: its field hasn't wrapped it yet.
            if new.count - old.count > 160, isEditingPrompt, !editing { openEditor(pasted: true) }
        }
        .animation(controller.effectiveReduceMotion ? nil : .easeOut(duration: 0.15), value: shownIssue)
        .onChange(of: showSettingsPopover) { _, open in
            modeWhileSettings = open ? mode : nil
            if open { onRequestFocus?() }
        }
        .environment(\.liveStaticRender, isStaticSnapshot)
        .animation(motion, value: mode)
        // At the top, so the pill's centring animates with its width: both ends move together around the orb.
        .animation(pillMotion, value: pillContent.motionKey)
        .animation(pillMotion, value: controller.voiceState)
        .animation(pillMotion, value: flight.hovering)
        .animation(motion, value: controller.isSessionRunning)
        .animation(motion, value: controller.pendingReview?.id)
        // The overlay leaves out its strip exactly while this card is drawn, so one surface always shows.
        .onChange(of: shownReview?.id, initial: true) { _, id in if !isStaticSnapshot { ConfirmPill.composerShowsCard = id != nil } }
        .onDisappear { if !isStaticSnapshot { ConfirmPill.composerShowsCard = false } }
    }

    /// The review shown as this composer's card: only once its confirmation is live, never over the editor,
    /// and only while the composer is open and landed. Otherwise the overlay's strip asks instead.
    var shownReview: ActionReviewRequest? {
        guard flight.isOpen, flight.progress > 0.9, !editing, let review = controller.pendingReview,
              controller.activeConfirm?.id == review.commandID else { return nil }
        return review
    }

    private func expand() {
        controller.isCompactVoiceMode = false
        isEditingPrompt = true
        onRequestFocus?()
        fieldFocused = true
    }

    /// While the keyboard is ours and the field is open, typing goes in it.
    private func takeNextWords() {
        guard hasKeyboard, isOpen, !editorMounted, !showSettingsPopover else { return }
        fieldFocused = true
    }

    // MARK: Morphing shell (orb <-> capsule)

    /// The composer and the orb are the same glass. Folding, it narrows and lifts into a circle while
    /// the field, bars and Stop blur out and the orb's light blurs in; unfolding is the reverse,
    /// with a little overshoot as the capsule reaches full width. In Dock flight the open capsule
    /// also resizes from a small blob.
    private var isOpen: Bool { mode == .expanded }

    /// Share one interpolation for the sphere and its cursor, even on reversal.
    private static func tileWeight(_ progress: CGFloat) -> CGFloat {
        pow(1 - min(1, max(0, progress / 0.22)), 3)
    }

    private var orbFlightScale: CGFloat {
        if flight.inPlace { return still ? 1 : 0.9 + 0.1 * min(1, max(0, flight.progress)) }
        return Self.orbScale(progress: flight.progress, startScale: flight.startScale)
    }

    static func orbScale(progress p: CGFloat, startScale s0: CGFloat) -> CGFloat {
        return (1 + (s0 - 1) * tileWeight(p)) * (1 + min(0.06, max(0, p - 1)))
    }

    /// With voice the bar or pill grows out from under the orb as it arrives. Typed, the orb is the bar.
    private var barArrival: CGFloat { widens || flight.inPlace ? 1 : VoiceOrb.arrival(flight.progress) }

    // MARK: The orb becoming the bar

    /// Typed and flying to or from the Dock: one piece of glass, a circle at the Dock and the bar at rest.
    private var widens: Bool { !showsOrb && !flight.inPlace }
    private var glassShown: Double { widens ? Double(OrbFlight.glass(flight.progress)) : 1 }
    private var wordsShown: CGFloat { widens ? OrbFlight.words(flight.progress) : 1 }

    private func glassShape(radius: CGFloat, firstLine: CGFloat) -> WideningOrb {
        WideningOrb(open: widens ? OrbFlight.widen(flight.progress) : 1, radius: radius,
                    diameter: OrbFlight.sphere * orbFlightScale, centre: firstLine / 2)
    }

    /// The tile's own picture of the orb. Typed, it spreads with the glass and drains into it.
    @ViewBuilder private var flightPicture: some View {
        let p = flight.progress, shown = OrbFlight.picture(p, typed: widens), open = widens ? OrbFlight.widen(p) : 0
        if !flight.inPlace, shown > 0, let icon = flight.icon {
            let scale = OrbFlight.sphere * orbFlightScale / (icon.side * EmptyDockIconArt.orbFraction)
            let height = mode == .expanded ? VoiceOrb.barHeight : VoiceOrb.pill(orb: false).height
            let bar = (width: flight.contentWidth, height: height, shape: glassShape(radius: height / 2, firstLine: height))
            Group {
                if open == 0 {
                    TilePicture(art: icon, scale: scale, nudge: flight.nudge)
                } else {
                    Image(decorative: icon.image, scale: CGFloat(icon.image.width) / icon.side)
                        .resizable().interpolation(.high)
                        .frame(width: icon.side, height: icon.side)
                        // The pointer melts first, so it is never seen stretched.
                        .blur(radius: 11 * OrbFlight.ramp(open, 0, 0.45))
                        .scaleEffect(x: scale * (1 + (bar.width / OrbFlight.sphere - 1) * open), y: scale,
                                     anchor: UnitPoint(x: 0.5, y: 0.5 - DockGeometry.orbRise))
                        .offset(y: icon.side * DockGeometry.orbRise)
                        .frame(width: bar.width, height: bar.height)
                        // Its colour stays in the glass; the clip closes in as the shadow goes.
                        .clipShape(bar.shape.inset(by: -8 * (1 - OrbFlight.ramp(open, 0, 0.07))))
                        .offset(flight.nudge)
                }
            }
            .opacity(Double(shown))
            .frame(width: ComposerPanelController.orbSize, height: ComposerPanelController.orbSize)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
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
            Button("Check for Updates…") { NotificationCenter.default.post(name: Updater.checkRequest, object: nil) }
            if let onHide { Button("Hide Composer", action: onHide) }
            Button(controller.isCompactVoiceMode ? "Show Composer" : showsOrb ? "Fold to Orb" : "Fold to Pill") {
                controller.isCompactVoiceMode.toggle()
            }
        }
    }

    private var showsHalo: Bool { isOpen && !editorMounted && (isStaticSnapshot ? isEditingPrompt : fieldFocused) }

    /// The field, as its own capsule of glass. One measure, empty or full: a longer request wraps onto
    /// whole new lines (the glass steps with the text, like a native field, so no line is ever half shown)
    /// and the caret and both edges stay put.
    private var composerWidth: CGFloat { VoiceOrb.barWidth }


    /// Three lines is a lot for the bar: offer the expanded editor, in the right-hand column above the mic.
    /// Only once the editor has fully folded away, so the expand and collapse controls are never both shown.
    private var offersEditor: Bool { barHeight >= VoiceOrb.barHeight + 26 && !editorMounted }

    private var composerShape: WideningOrb {
        glassShape(radius: editing ? ExpandedComposerView.cornerRadius : VoiceOrb.barHeight / 2, firstLine: VoiceOrb.barHeight)
    }

    /// The bar's first line sits 11.5pt down (row and field padding); the editor centres its first line on its
    /// 32pt corner control. This lines the two up so the words stay put as the bar opens.
    private static let editorLineShift: CGFloat = 11.5 + 8.5 - (ExpandedComposerView.textTop + MarkdownTheme.lineHeight / 2)

    /// One piece of glass that is the bar and, opened up, the expanded editor. It never leaves or comes
    /// back: the same glass resizes (top edge fixed, widening evenly) and rounds its corners, while the
    /// bar's words crossfade into the editor's in the same place. Nothing is recreated, so nothing flashes.
    private var composerCapsule: some View {
        // The bar's words keep the bar's measure while the glass opens round them, so they never reflow
        // or reach past its edge.
        composerContents
            .frame(width: composerWidth)
            .frame(minHeight: VoiceOrb.barHeight)
            .opacity(showsBarWords ? 1 : 0)
            .modifier(Emerge(scale: 1, blur: 5 * (1 - wordsShown), offsetY: 0, anchor: .center, opacity: Double(wordsShown)))
            .frame(width: editing ? ExpandedComposerView.size.width : composerWidth,
                   height: editing ? ExpandedComposerView.size.height : nil, alignment: .top)
            .overlay(alignment: .topLeading) {
                if editorMounted {
                    ExpandedComposerView(text: $controller.promptText, onSend: {
                        controller.submitOrSteerPrompt()
                        closeEditor()
                    }, onCollapse: closeEditor, chrome: false)
                    .frame(width: ExpandedComposerView.size.width, height: ExpandedComposerView.size.height)
                    .offset(y: editing ? 0 : Self.editorLineShift)
                    .opacity(showsEditorWords ? 1 : 0)
                    .modifier(FitsEditor(open: editorOpen, from: CGSize(width: composerWidth, height: max(VoiceOrb.barHeight, barHeight))))
                    .allowsHitTesting(editing)
                }
            }
            // Above the mic, on the centre of the field's top round end: the same column, the same circle.
            .overlay(alignment: .topTrailing) {
                if offersEditor {
                    Button { openEditor() } label: {
                        Image(systemName: "arrow.up.left.and.arrow.down.right")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.primary.opacity(0.7))
                            .frame(width: 24, height: 26)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Expand")
                    .accessibilityLabel("Expand the composer")
                    .padding(.top, 7)
                    .padding(.trailing, 8)
                    .transition(.blurReplace)
                }
            }
            // Text never shows outside the glass, even while the glass is still catching up.
            .clipShape(composerShape)
            .liveGlass(composerShape, interactive: true, id: "composer", in: glassNS)
            .takesPointer(in: flight)
            .opacity(glassShown)
            .onGeometryChange(for: CGFloat.self, of: { $0.size.height }) { if !editing { barHeight = $0 } }
            .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { flight.contentWidth = $0 }
            // Over the glass, never behind it: glass bends what is behind it, and smeared the ring across the bar.
            .overlay { shellHalo.allowsHitTesting(false) }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Composer")
            .hoverClose(enabled: onClose != nil && !helperTagOpen, in: flight) { onClose?() }
    }

    /// A hovered helper's tag lifts over the glass's top edge; the panel's × steps aside for it.
    private var helperTagOpen: Bool { (flight.pollsMarbleHover ? flight.hoveredHelperID : previewHover) != nil }

    private var editorMotion: Animation { .spring(response: 0.3, dampingFraction: 1) }
    /// When the glass has (all but) reached its new size: words are only shown in glass that fits them.
    private static let editorSettle = 0.24

    /// The editor's words arrive as the opening glass comes to hold their column and toolbar, read from
    /// the glass's size frame by frame, so no line is ever cut at its right edge and none waits on a timer.
    private struct FitsEditor: ViewModifier, Animatable {
        var open: CGFloat
        let from: CGSize
        var animatableData: CGFloat {
            get { open }
            set { open = newValue }
        }
        func body(content: Content) -> some View {
            let e = ExpandedComposerView.size, inset = ExpandedComposerView.inset
            let room = min(from.width + (e.width - from.width) * open - (e.width - inset),
                           from.height + (e.height - from.height) * open - (e.height - inset))
            content.opacity(Double(min(1, max(0, room / (inset - 4)))))
        }
    }

    private func after(_ seconds: Double, _ gen: Int, _ body: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { if gen == editorGen { body() } }
    }

    /// The bar's words fade, the glass opens up empty, and the editor's words arrive once it is the
    /// editor's size, so no line or control is ever cut at its edges. The caret goes with the text.
    /// With Reduce Motion the glass doesn't morph: the editor fades in where the bar was.
    private func openEditor(pasted: Bool = false) {
        guard !editing else { return }
        editorGen += 1
        let gen = editorGen
        let selection = HostWindow.barField(in: host.window)?.selectedRange()
        editorMounted = true
        onRequestFocus?()
        if still || pasted { showsBarWords = false }
        if still {
            editing = true
            editorOpen = 1
            withAnimation(.easeOut(duration: 0.2)) { showsEditorWords = true }
        } else {
            withAnimation(.easeOut(duration: 0.07)) { showsBarWords = false }
            showsEditorWords = true
            withAnimation(editorMotion) { editing = true; editorOpen = 1 }
        }
        HostWindow.focus(editor: true, in: { host.window }, text: { controller.promptText }, selection: selection) { gen == editorGen }
    }

    /// Folds back into the bar: the editor's words go first, then the glass closes and the bar's words
    /// come back. The bar takes the keyboard with the editor's caret or selection, scrolled into view.
    private func closeEditor() {
        guard editing else { return }
        editorGen += 1
        let gen = editorGen
        let selection = HostWindow.editor(in: host.window)?.selectedRange()
        if !controller.promptText.isEmpty { fieldFocused = true }
        let done = {
            // The focus ring comes back softly once the glass is a bar again.
            withAnimation(.easeOut(duration: 0.15)) { editorMounted = false }
            // Unmounting the editor can hand the field its select-all back; the caret stays where it was.
            HostWindow.keepSelection(selection, in: host.window)
        }
        if still {
            showsEditorWords = false
            editing = false
            editorOpen = 0
            withAnimation(.easeOut(duration: 0.2)) { showsBarWords = true }
            after(0.2, gen, done)
        } else {
            withAnimation(.easeIn(duration: 0.07)) { showsEditorWords = false }
            withAnimation(editorMotion.delay(0.07)) { editing = false; editorOpen = 0 }
            after(0.07 + Self.editorSettle - 0.04, gen) { withAnimation(.easeOut(duration: 0.14)) { showsBarWords = true } }
            after(0.07 + Self.editorSettle + 0.12, gen, done)
        }
        if !controller.promptText.isEmpty {
            HostWindow.focus(editor: false, in: { host.window }, text: { controller.promptText }, selection: selection) { gen == editorGen }
        }
    }

    private var shellOrbLayer: some View {
        var orb = LuminousVoiceOrbView(
            voiceLevel: mode == .listening ? max(controller.voiceLevel, 0.25) : 0.1,
            isListening: mode == .listening,
            phase: 0.8,
            size: ComposerPanelController.orbSize,
            animated: !isStaticSnapshot && !controller.effectiveReduceMotion,
            bare: true,
            // Hidden, the orb's light stops drawing.
            isVisible: (isStaticSnapshot || cursorHome.orbVisible) && orbWeight > 0
        )
        // The orb is the same glass as the pill under it, holding our colour; only the colour is drawn.
        orb.colourOnly = true
        return orb
        // The agent cursor rests inside the orb; the orb swells a little as it leaves or lands.
        // The cursor rests on the orb like a sheet on glass, its shadow falling on the surface.
        .overlay {
            // The Dock artwork uses a larger mark (54 px vs 42 px on a 120 px sphere).
            ResidentCursorMark(orbSize: ComposerPanelController.orbSize, animated: !isStaticSnapshot && !controller.effectiveReduceMotion)
                .scaleEffect(flight.inPlace ? 1 : 1 + (54.0 / 42 - 1) * OrbFlight.picture(flight.progress, typed: false))
        }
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
        // A thin ring on the glass's own edge.
        RoundedRectangle(cornerRadius: (editing ? ExpandedComposerView.cornerRadius : VoiceOrb.barHeight / 2) + 2, style: .continuous)
            .strokeBorder(haloColor.opacity(0.85), lineWidth: 1.5)
            .padding(-2)
            // Clear of the ×, whose glass would bend the ring.
            .mask {
                Rectangle().padding(-6).overlay(alignment: .topLeading) {
                    if flight.hovering, onClose != nil { Circle().frame(width: 25, height: 25).offset(x: -11.5, y: -11.5).blendMode(.destinationOut) }
                }
                .compositingGroup()
            }
            .opacity(showsHalo ? Double(wordsShown) : 0)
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
            .takesPointer(in: flight, showsOrb)
    }

    private var composerContents: some View {
        HStack(alignment: .bottom, spacing: 12) {
            promptField
            micButton
            if controller.isSessionRunning {
                LiveStopButton(diameter: 26) { controller.triggerPhysicalTakeover(reason: .stopButton) }
                    .frame(height: 28)   // a line of text and the mic are as tall, so all three share a centre
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
            }
        }
        .padding(.leading, 15)
        // The last control sits on the centre of the field's round end, whichever one it is.
        .padding(.trailing, controller.isSessionRunning ? 7 : 8)
        .padding(.vertical, 6)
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
            .padding(.vertical, 5.5)
        } else {
            // Return still sends; Option-Return starts a new line.
            TextField("", text: $controller.promptText, axis: .vertical)
                .lineLimit(1...4)
                .textFieldStyle(.plain)
                // Only whole lines show: where more of the draft runs on, that edge fades out, which also
                // hides the sliver of the next line the field would otherwise cut through.
                .mask { HostWindow.OverflowMask(overflow: barOverflow) }
                .onChange(of: controller.promptText, initial: true) { refreshOverflow() }
                .onReceive(NotificationCenter.default.publisher(for: NSView.boundsDidChangeNotification)) { note in
                    if let clip = note.object as? NSView, clip.window === host.window, clip.subviews.first === HostWindow.barField(in: host.window) {
                        refreshOverflow()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSTextView.didChangeSelectionNotification)) { note in
                    if let tv = note.object as? NSTextView, tv === HostWindow.barField(in: host.window) { refreshOverflow() }
                }
                .padding(.vertical, 5.5)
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
                // Back from the running pill: if the keyboard is still ours, a follow-up can be typed right away.
                .onAppear { if hasKeyboard || isEditingPrompt && controller.promptText.isEmpty { fieldFocused = true } }
                .onChange(of: fieldFocused) { _, focused in
                    // Clicking into Settings moves focus to the popover; that must not fold the composer.
                    // Nor may the expanded editor taking the keyboard: the composer is still being edited.
                    if !focused && (showSettingsPopover || editorMounted) { return }
                    // The field follows the keyboard and never takes it: by now they may be typing in another app.
                    isEditingPrompt = focused
                }
                .onSubmit {
                    controller.submitOrSteerPrompt()
                    // Nothing was sent: the field stays ready.
                    guard controller.isSessionRunning else { return }
                    fieldFocused = false
                    // A quick task is over while the field is still on its way out, or before anything was drawn.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { if !controller.isSessionRunning { takeNextWords() } }
                }
                // Esc leaves the field and hands the keyboard back to the app you were in.
                .onExitCommand {
                    fieldFocused = false
                    NSWorkspace.shared.frontmostApplication.map { if $0 != .current { $0.activate() } }
                }
                // The keyboard is back, as when another app cut in for a moment: the words go in the field again.
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
                    if note.object as? NSWindow === host.window { takeNextWords() }
                }
                // Clicking into another app takes the keyboard away; the ring goes with it.
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { note in
                    guard note.object is NonActivatingComposerPanel, !showSettingsPopover else { return }
                    fieldFocused = false
                }
        }
    }

    /// The composer has the keyboard, whether or not a field is there to take it.
    private var hasKeyboard: Bool { (host.window as? NonActivatingComposerPanel)?.hasKeyboard == true }

    private func refreshOverflow() {
        DispatchQueue.main.async {
            let now = HostWindow.overflow(in: host.window, text: controller.promptText, width: composerWidth - 58)
            if now != barOverflow { barOverflow = now }
        }
    }

    private var micButton: some View {
        Button { controller.toggleVoice() } label: {
            Group {
                if controller.voiceState == .listening {
                    VoiceBars(bands: controller.voiceBands, still: still || isStaticSnapshot).transition(.opacity)
                } else {
                    Image(systemName: controller.voiceState == .muted ? "mic.slash" : "mic")
                        .font(.system(size: 15, weight: .light))
                        .contentTransition(.symbolEffect(.replace))
                        .transition(.opacity)
                }
            }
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
            liveTranscript: controller.spokenText,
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
            animated: !isStaticSnapshot && !controller.effectiveReduceMotion,
            rewrites: controller.spokenRewrites
        )
        .animation(pillMotion, value: controller.spokenRewrites)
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

    private var shownIssue: LiveIssue? { controller.issue }

    private var statusPill: some View {
        pillLabel(fontSize: 13)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Status: \(pillText)")
            .accessibilityAddTraits(.updatesFrequently)
            .padding(.horizontal, 15)
            .frame(height: 30)
            .clipShape(Capsule())
            .liveGlass(Capsule(), id: "status", in: glassNS)
            .takesPointer(in: flight)
            .transition(.scale(scale: 0.6, anchor: .top).combined(with: .opacity))
    }

    private var liveMic: PillMic? { StatusLine.mic(controller.voiceState, speaking: controller.isUserSpeaking || speakingHeld) }
    /// The pill rests without a mic. It comes out while the pointer is over the composer, and stays while muted.
    private var shownMic: PillMic? { StatusLine.shownMic(liveMic, hovering: flight.hovering) }

    private var dockedPill: some View {
        let m = VoiceOrb.pill(orb: showsOrb)
        let shape = glassShape(radius: m.height / 2, firstLine: m.height)
        return HStack(spacing: m.gap) {
            // Only the text expands the composer; Stop must always win its own taps.
            pillLabel(fontSize: m.font)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Status: \(pillText)")
                .accessibilityHint("Opens the composer")
                .accessibilityAddTraits([.updatesFrequently, .isButton])
                .contentShape(Rectangle())
                .onTapGesture(perform: expand)
                .accessibilityActions {
                    if let mic = liveMic {
                        Button(mic == .muted ? "Unmute microphone" : "Mute microphone") { controller.toggleMicMute() }
                    }
                }
            // Typed, Stop is there only while there is something to stop.
            if showsOrb || controller.isSessionRunning {
                LiveStopButton(diameter: m.stop) { controller.triggerPhysicalTakeover(reason: .stopButton) }
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
            }
        }
        .padding(.leading, m.inset)
        .padding(.trailing, showsOrb || controller.isSessionRunning ? (m.height - m.stop) / 2 : m.inset)
        .frame(height: m.height)
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { flight.contentWidth = $0 }
        .modifier(Emerge(scale: 1, blur: 5 * (1 - wordsShown), offsetY: 0, anchor: .center, opacity: Double(wordsShown)))
        .clipShape(shape)
        .liveGlass(shape, interactive: true, id: "pill", in: glassNS)
        .takesPointer(in: flight)
        .opacity(glassShown)
        // Beside the pill, not in it: nothing inside moves when it appears, and it is a pill's width from the ×.
        .overlay(alignment: .trailing) {
            if let mic = shownMic {
                PillMicButton(mic: mic, fontSize: m.font, side: m.height) { controller.toggleMicMute() }
                    .liveGlass(Circle(), interactive: true)
                    .takesPointer(in: flight)
                    .offset(x: m.height + 5)
                    .transition(still ? .opacity : .modifier(active: Emerge(scale: 0.5, blur: 3, offsetY: 0, anchor: .center, offsetX: -m.height * 0.7),
                                                             identity: .identity))
            }
        }
        .animation(still ? .easeOut(duration: 0.15) : .spring(response: 0.3, dampingFraction: 0.86), value: shownMic != nil)
        .hoverClose(enabled: onClose != nil && !helperTagOpen, in: flight) { onClose?() }
    }
}

/// The standard panel close: a small glass × in the top-left corner that appears only while the
/// pointer is over the panel. It ends the session and folds the composer into the Dock; it
/// sits opposite Stop so it can't take Stop's tap.
private struct HoverClose: ViewModifier {
    let enabled: Bool
    let flight: ComposerFlight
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
                    .takesPointer(in: flight)
                    .help("Close")
                    .accessibilityLabel("Close composer")
                    .offset(x: -9, y: -9)
                    .transition(.scale(scale: 0.6).combined(with: .opacity))
                }
            }
            .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

private extension View {
    func hoverClose(enabled: Bool, in flight: ComposerFlight, action: @escaping () -> Void) -> some View {
        modifier(HoverClose(enabled: enabled, flight: flight, hovering: flight.hovering, action: action))
    }
}
