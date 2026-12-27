import AppKit

/// Where Computah's own windows open: on the display the composer is on (which is the display
/// under the pointer when it was summoned), so onboarding, permissions, the key step and the
/// practice studio never appear on a different monitor from the composer.
@MainActor
package enum AppDisplay {
    /// Under the desktop picture, where checks and pictures of the app put windows: drawn, but never seen.
    package nonisolated static let hiddenLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)) - 1)

    /// The composer's current frame while it is on screen, provided by the composer controller.
    static var composerFrame: () -> CGRect? = { nil }

    static func target() -> NSScreen? {
        let screens = NSScreen.screens
        let visible = pick(composerFrame: composerFrame(), pointer: NSEvent.mouseLocation,
                           screens: screens.map { ($0.frame, $0.visibleFrame) })
        return screens.first { $0.visibleFrame == visible } ?? ComposerPanelController.screenUnderPointer()
    }

    /// Pure placement: the visible frame to use, given the composer's frame (if any), the pointer
    /// and all visible frames. Prefers the display holding the composer, then the pointer.
    nonisolated static func pick(composerFrame: CGRect?, pointer: CGPoint, visibleFrames: [CGRect]) -> CGRect? {
        pick(composerFrame: composerFrame, pointer: pointer,
             screens: visibleFrames.map { ($0.insetBy(dx: -1, dy: -40), $0) })
    }

    nonisolated static func pick(composerFrame: CGRect?, pointer: CGPoint,
                                 screens: [(frame: CGRect, visible: CGRect)]) -> CGRect? {
        if let c = composerFrame,
           let byComposer = screens.max(by: { $0.visible.intersection(c).area < $1.visible.intersection(c).area }),
           byComposer.visible.intersection(c).area > 0 {
            return byComposer.visible
        }
        return screens.first { $0.frame.contains(pointer) }?.visible ?? screens.first?.visible
    }

    /// Centred horizontally; `fromTop` points below the top of the visible frame, or centred vertically when nil.
    nonisolated static func origin(for size: CGSize, in visible: CGRect, fromTop: CGFloat? = nil) -> CGPoint {
        let x = visible.midX - size.width / 2
        let y = fromTop.map { visible.maxY - size.height - $0 } ?? visible.midY - size.height / 2
        return CGPoint(x: x, y: max(visible.minY, y))
    }

    /// Move `window` onto the composer's display.
    static func place(_ window: NSWindow, fromTop: CGFloat? = nil) {
        guard let visible = target()?.visibleFrame else { return }
        window.setFrameOrigin(origin(for: window.frame.size, in: visible, fromTop: fromTop))
    }
}

private extension CGRect {
    var area: CGFloat { isNull || isEmpty ? 0 : width * height }
}
