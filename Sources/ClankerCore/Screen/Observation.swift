import AppKit
import CoreGraphics
import Foundation

/// Immutable local observation bound to a specific capture frame, session epoch, display transform,
/// Computah lease/snapshot, and what the picture shows.
public struct Observation: Equatable, Codable, Sendable {
    public let frameID: UInt64
    public let epoch: UInt64
    public let displayGeneration: UInt64
    public let captureNTPMS: Int64
    public let windowID: UInt64
    public let windowTitle: String
    public let windowBoundsCG: CGRect
    public let transform: CoordinateTransform
    public let leaseID: String?
    public let leaseGeneration: UInt64?
    public let snapshotID: String
    /// Two observations with the same number show the same thing. It catches a change in place,
    /// which window-bounds pinning alone misses.
    public let contentID: UInt64
    public let elementToken: String?
    /// Accessibility elements returned by `computah` for this snapshot.
    public let computahElements: [ComputahElementSummary]
    /// Screenshot-to-window-point calibration returned by `computah` `observe`.
    public let computahScaleX: Double
    public let computahScaleY: Double
    public let computahImageWidth: UInt32?
    public let computahImageHeight: UInt32?
    /// Compact summary of all displays and on-screen windows across the desktop.
    public let desktopContext: String?

    public init(
        frameID: UInt64,
        epoch: UInt64,
        displayGeneration: UInt64,
        captureNTPMS: Int64 = LiveClock.ntpMilliseconds(),
        windowID: UInt64,
        windowTitle: String = "",
        windowBoundsCG: CGRect,
        transform: CoordinateTransform,
        leaseID: String? = nil,
        leaseGeneration: UInt64? = nil,
        snapshotID: String,
        contentID: UInt64,
        elementToken: String? = nil,
        computahElements: [ComputahElementSummary] = [],
        computahScaleX: Double = 1.0,
        computahScaleY: Double = 1.0,
        computahImageWidth: UInt32? = nil,
        computahImageHeight: UInt32? = nil,
        desktopContext: String? = nil
    ) {
        self.frameID = frameID
        self.epoch = epoch
        self.displayGeneration = displayGeneration
        self.captureNTPMS = captureNTPMS
        self.windowID = windowID
        self.windowTitle = windowTitle
        self.windowBoundsCG = windowBoundsCG
        self.transform = transform
        self.leaseID = leaseID
        self.leaseGeneration = leaseGeneration
        self.snapshotID = snapshotID
        self.contentID = contentID
        self.elementToken = elementToken
        self.computahElements = computahElements
        self.computahScaleX = computahScaleX
        self.computahScaleY = computahScaleY
        self.computahImageWidth = computahImageWidth
        self.computahImageHeight = computahImageHeight
        self.desktopContext = desktopContext
    }

    /// Finds an element summary in this snapshot matching `token`.
    public func element(forToken token: String) -> ComputahElementSummary? {
        computahElements.first { $0.elementToken == token }
    }

    /// Center of an AX element in CoreGraphics global desktop coordinates, if known.
    public func elementCenterCG(forToken token: String) -> CGPoint? {
        guard let bounds = element(forToken: token)?.bounds else { return nil }
        return CGPoint(x: bounds.x + bounds.width * 0.5, y: bounds.y + bounds.height * 0.5)
    }

    /// Finds an editable AX element whose bounds contain `cgPoint`, preferring text fields/areas.
    public func editableElement(atCGPoint cgPoint: CGPoint) -> ComputahElementSummary? {
        let candidates = computahElements.filter { el in
            guard !el.secure, !el.sensitive, let b = el.bounds, b.contains(x: cgPoint.x, y: cgPoint.y) else {
                return false
            }
            return el.verbs.contains("type") || el.verbs.contains("set_value") || el.flags.contains("settable")
        }
        return candidates.min { ($0.bounds?.area ?? .infinity) < ($1.bounds?.area ?? .infinity) }
    }

    /// Converts a CoreGraphics global desktop point inside this window into `computah`'s
    /// screenshot-space pixel coordinates expected by `ActionTarget::Point`.
    public func screenshotPoint(fromCGDesktopPoint cgPoint: CGPoint) -> CGPoint {
        let sx = computahScaleX.isFinite && computahScaleX > 0 ? computahScaleX : 1.0
        let sy = computahScaleY.isFinite && computahScaleY > 0 ? computahScaleY : 1.0
        var px = (Double(cgPoint.x) - Double(windowBoundsCG.origin.x)) / sx
        var py = (Double(cgPoint.y) - Double(windowBoundsCG.origin.y)) / sy
        if let w = computahImageWidth {
            let maxW = Double(w)
            if px > maxW && px <= maxW + 1.0 { px = maxW }
            if px < 0 && px >= -1.0 { px = 0 }
        }
        if let h = computahImageHeight {
            let maxH = Double(h)
            if py > maxH && py <= maxH + 1.0 { py = maxH }
            if py < 0 && py >= -1.0 { py = 0 }
        }
        return CGPoint(x: px, y: py)
    }

    public func matchesLiveTarget(_ live: Observation, boundsTolerance: CGFloat = 2.0) -> Bool {
        guard epoch == live.epoch,
              displayGeneration == live.displayGeneration,
              windowID == live.windowID,
              contentID == live.contentID
        else { return false }

        if let expectedLease = leaseID, expectedLease != live.leaseID {
            return false
        }
        if let expectedGen = leaseGeneration, expectedGen != live.leaseGeneration {
            return false
        }
        if let expectedToken = elementToken, let liveToken = live.elementToken, expectedToken != liveToken {
            return false
        }

        let moved = abs(windowBoundsCG.origin.x - live.windowBoundsCG.origin.x) > boundsTolerance
            || abs(windowBoundsCG.origin.y - live.windowBoundsCG.origin.y) > boundsTolerance
            || abs(windowBoundsCG.size.width - live.windowBoundsCG.size.width) > boundsTolerance
            || abs(windowBoundsCG.size.height - live.windowBoundsCG.size.height) > boundsTolerance
        return !moved
    }
}

/// Maps normalized source coordinates [0, 1] or source image pixels through a saved crop, scale,
/// and display transform into both CoreGraphics (y-down) and AppKit (y-up) desktop points,
/// flipping the vertical axis exactly once.
public struct CoordinateTransform: Equatable, Codable, Sendable {
    public let displayGeneration: UInt64
    public let displayID: UInt32
    /// Height of the primary display in points, used for exact single-flip CG <-> AppKit conversion.
    public let primaryDisplayHeight: CGFloat
    /// Capture target window/region rect in CoreGraphics top-left desktop points.
    public let targetBoundsCG: CGRect
    /// Optional crop within the captured image in normalized [0, 1] space.
    public let normalizedCrop: CGRect
    /// Source image dimensions in pixels.
    public let imagePixelSize: CGSize
    public let backingScaleFactor: CGFloat

    public init(
        displayGeneration: UInt64,
        displayID: UInt32,
        primaryDisplayHeight: CGFloat,
        targetBoundsCG: CGRect,
        normalizedCrop: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
        imagePixelSize: CGSize,
        backingScaleFactor: CGFloat = 2.0
    ) {
        self.displayGeneration = displayGeneration
        self.displayID = displayID
        self.primaryDisplayHeight = primaryDisplayHeight
        self.targetBoundsCG = targetBoundsCG
        self.normalizedCrop = normalizedCrop
        self.imagePixelSize = imagePixelSize
        self.backingScaleFactor = max(1.0, backingScaleFactor)
    }

    /// Map a normalized point (0...1, top-left origin) to CoreGraphics desktop points (y-down).
    public func normalizedToCGDesktop(_ normalized: CGPoint) -> CGPoint {
        let croppedX = normalizedCrop.origin.x + normalized.x * normalizedCrop.size.width
        let croppedY = normalizedCrop.origin.y + normalized.y * normalizedCrop.size.height
        return CGPoint(
            x: targetBoundsCG.origin.x + croppedX * targetBoundsCG.size.width,
            y: targetBoundsCG.origin.y + croppedY * targetBoundsCG.size.height
        )
    }

    /// Single-flip conversion from CoreGraphics desktop points (y-down from primary top-left)
    /// to AppKit global desktop points (y-up from primary bottom-left).
    /// Works identically for displays left of or below the primary screen (negative x/y)
    /// and for rotated portrait displays.
    public func cgDesktopToAppKitDesktop(_ cgPoint: CGPoint) -> CGPoint {
        CGPoint(x: cgPoint.x, y: primaryDisplayHeight - cgPoint.y)
    }

    /// Single-flip inverse from AppKit global desktop points back to CoreGraphics desktop points.
    public func appKitDesktopToCGDesktop(_ appKitPoint: CGPoint) -> CGPoint {
        CGPoint(x: appKitPoint.x, y: primaryDisplayHeight - appKitPoint.y)
    }

    /// Current pointer location in CoreGraphics desktop coordinates (y-down from primary top-left).
    @MainActor
    public static func currentMouseCG(fallbackPrimaryHeight: CGFloat) -> CGPoint {
        let loc = NSEvent.mouseLocation
        let primaryHeight = NSScreen.screens.first?.frame.height ?? fallbackPrimaryHeight
        return CGPoint(x: loc.x, y: primaryHeight - loc.y)
    }

    /// Map a normalized rect (top-left origin) into CoreGraphics desktop rect.
    public func normalizedRectToCGDesktop(_ normalizedRect: CGRect) -> CGRect {
        let tl = normalizedToCGDesktop(normalizedRect.origin)
        let br = normalizedToCGDesktop(
            CGPoint(x: normalizedRect.maxX, y: normalizedRect.maxY)
        )
        return CGRect(x: tl.x, y: tl.y, width: br.x - tl.x, height: br.y - tl.y)
    }
}
