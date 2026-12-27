import AppKit

public extension NSScreen {
    var displayID: CGDirectDisplayID? {
        (deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }
}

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
            Screen(id: $0.displayID, frame: $0.frame, scale: $0.backingScaleFactor)
        })
    }
}
