import AppKit
import SwiftUI

/// The composer's own window, found without it being key (a non-activating panel often isn't), and the
/// keyboard hand-off between the bar's field and the expanded editor: whichever takes over gets the
/// other's caret or selection, scrolled into view, so nothing is ever left all selected or out of sight.
struct HostWindow: NSViewRepresentable {
    final class Ref {
        weak var window: NSWindow?
    }

    let ref: Ref

    func makeNSView(context: Context) -> NSView { Reader(ref: ref) }
    func updateNSView(_ view: NSView, context: Context) {}

    private final class Reader: NSView {
        let ref: Ref
        init(ref: Ref) {
            self.ref = ref
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { ref.window = window }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    /// The expanded editor's text view, while it is mounted.
    @MainActor
    static func editor(in window: NSWindow?) -> ComposerTextView? {
        func find(_ v: NSView) -> ComposerTextView? {
            (v as? ComposerTextView) ?? v.subviews.lazy.compactMap(find).first
        }
        return window?.contentView.flatMap(find)
    }

    /// The bar's field editor, while the bar has the keyboard.
    @MainActor
    static func barField(in window: NSWindow?) -> NSTextView? {
        guard let tv = window?.firstResponder as? NSTextView, !(tv is ComposerTextView) else { return nil }
        return tv
    }

    /// Gives the keyboard to the editor or the bar once it is in the window and showing the draft, with
    /// `selection` (or the end of the text) selected and scrolled into view. Retries over a few frames
    /// while SwiftUI mounts the view or moves focus; stops as soon as `current()` says a newer open or
    /// fold has taken over.
    @MainActor
    static func focus(editor toEditor: Bool, in window: @escaping () -> NSWindow?, text: @escaping () -> String,
                      selection: NSRange?, tries: Int = 12, expectedText: String? = nil, current: @escaping () -> Bool) {
        let expected = expectedText ?? text()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.016) {
            guard current() else { return }
            let w = window()
            let target: NSTextView? = toEditor ? editor(in: w) : barField(in: w)
            let liveText = text()
            let typedMidHandoff = liveText != expected
            guard let w, let target, target.string == liveText else {
                if tries > 0 { focus(editor: toEditor, in: window, text: text, selection: selection, tries: tries - 1, expectedText: expected, current: current) }
                return
            }
            // If the user is already typing inside `target`, never snap their caret backward.
            if typedMidHandoff && w.firstResponder === target { return }
            let effectiveSelection: NSRange?
            if typedMidHandoff, toEditor, let bar = barField(in: w) {
                effectiveSelection = bar.selectedRange()
            } else if typedMidHandoff {
                effectiveSelection = nil
            } else {
                effectiveSelection = selection
            }
            if toEditor, w.firstResponder !== target { w.makeFirstResponder(target) }
            let r = clamp(effectiveSelection, to: target)
            target.setSelectedRange(r)
            reveal(r, in: target)
            if let p = w as? NonActivatingComposerPanel { p.takeoversAtHandoff = p.fieldTakeovers }
        }
    }

    /// Puts back `selection` if the bar's field has since selected the whole draft on its own, by taking
    /// the keyboard again; a select-all the person made in the meantime stays.
    @MainActor
    static func keepSelection(_ selection: NSRange?, in window: NSWindow?) {
        guard let field = barField(in: window) else { return }
        if let p = window as? NonActivatingComposerPanel, p.fieldTakeovers == p.takeoversAtHandoff { return }
        let length = (field.string as NSString).length
        let now = field.selectedRange()
        guard length > 0, now.location == 0, now.length == length, selection?.length != length else { return }
        let r = clamp(selection, to: field)
        field.setSelectedRange(r)
        reveal(r, in: field)
    }

    /// Scrolls only if the caret's line is out of view, so a field that already shows it never shifts.
    @MainActor
    private static func reveal(_ r: NSRange, in view: NSTextView) {
        let length = (view.string as NSString).length
        if let lm = view.layoutManager, let container = view.textContainer, length > 0 {
            lm.ensureLayout(for: container)
            var line: CGRect
            if r.location == length, !lm.extraLineFragmentRect.isEmpty {
                line = lm.extraLineFragmentRect
            } else {
                let at = NSRange(location: min(r.location, length - 1), length: 1)
                line = lm.boundingRect(forGlyphRange: lm.glyphRange(forCharacterRange: at, actualCharacterRange: nil), in: container)
            }
            line.origin.y += view.textContainerOrigin.y
            if view.visibleRect.insetBy(dx: -1, dy: -0.5).contains(CGRect(x: view.visibleRect.midX, y: line.minY, width: 0, height: line.height)) { return }
        }
        view.scrollRangeToVisible(r)
    }

    /// `selection` within the view's text, or the end of the text without one.
    @MainActor
    private static func clamp(_ selection: NSRange?, to view: NSTextView) -> NSRange {
        let length = (view.string as NSString).length
        guard let s = selection else { return NSRange(location: length, length: 0) }
        let at = min(s.location, length)
        return NSRange(location: at, length: min(s.length, length - at))
    }

    struct Overflow: Equatable {
        var above = false
        var below = false
    }

    /// Where the bar's field hides part of the draft: read from its field editor's scroll while it has the
    /// keyboard; otherwise the field shows the draft from the top, so only lines past the fourth are hidden.
    @MainActor
    static func overflow(in window: NSWindow?, text: String, width: CGFloat) -> Overflow {
        if let field = barField(in: window), let lm = field.layoutManager, let container = field.textContainer {
            let visible = field.visibleRect
            let used = lm.usedRect(for: container).maxY + field.textContainerInset.height
            return Overflow(above: visible.minY > 1, below: visible.maxY < used - 1)
        }
        let font = NSFont.systemFont(ofSize: 14)
        let height = (text as NSString).boundingRect(with: CGSize(width: width, height: .greatestFiniteMagnitude),
                                                     options: [.usesLineFragmentOrigin], attributes: [.font: font]).height
        return Overflow(above: false, below: height > 4.5 * ceil(font.ascender - font.descender + font.leading))
    }

    /// Opaque where whole lines show; fading out over the edge where more of the draft runs on.
    struct OverflowMask: View {
        let overflow: Overflow
        var height: CGFloat = 16
        var body: some View {
            VStack(spacing: 0) {
                LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom)
                    .frame(height: overflow.above ? height : 0)
                Color.black
                LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: overflow.below ? height : 0)
            }
        }
    }
}
