import AppKit

/// Which screens there are, where, and how dense: what coordinates and overlays depend on.
public struct ScreenLayout: Equatable {
    struct Screen: Equatable {
        var id: CGDirectDisplayID?
        var frame: CGRect
        var scale: CGFloat
    }

    let screens: [Screen]

    @MainActor public static var now: ScreenLayout {
        ScreenLayout(screens: NSScreen.screens.map {
            Screen(id: $0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID, frame: $0.frame, scale: $0.backingScaleFactor)
        })
    }
}
