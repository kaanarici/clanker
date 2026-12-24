import AppKit
import CoreGraphics
import Foundation

/// A display as the model sees it in the desk map: a readable name, rotation, built-in and mirroring.
public struct ComputahDisplayDescriptor: Equatable, Sendable {
    public let info: ComputahDisplayInfo
    public let name: String
    public let rotationDegrees: Int
    public let isBuiltIn: Bool
    public let mirrorsDisplayID: UInt32?

    public init(
        info: ComputahDisplayInfo,
        name: String,
        rotationDegrees: Int = 0,
        isBuiltIn: Bool = false,
        mirrorsDisplayID: UInt32? = nil
    ) {
        self.info = info
        self.name = name
        self.rotationDegrees = ((rotationDegrees % 360) + 360) % 360
        self.isBuiltIn = isBuiltIn
        self.mirrorsDisplayID = mirrorsDisplayID
    }
}

public enum ComputahDesktopContext {
    /// Enriches `computah` display bounds with human names (`"Laptop"` for built-in, else `NSScreen.localizedName`),
    /// rotation (`CGDisplayRotation`), and mirror state (`CGDisplayMirrorsDisplay`), collapsing mirrors into one.
    public static func describeLiveDisplays(_ displays: [ComputahDisplayInfo]) -> [ComputahDisplayDescriptor] {
        var screenNames: [UInt32: String] = [:]
        if Thread.isMainThread {
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                    screenNames[num.uint32Value] = screen.localizedName
                }
            }
        }
        return collapseMirrors(displays.map { d in
            let builtIn = CGDisplayIsBuiltin(d.displayID) != 0
            let rawName = screenNames[d.displayID]?.trimmingCharacters(in: .whitespacesAndNewlines)
            let name: String = builtIn ? "Laptop" : ((rawName?.isEmpty == false ? rawName! : "Display \(d.displayID)"))
            let rot = Int(CGDisplayRotation(d.displayID).rounded())
            let mirror = CGDisplayMirrorsDisplay(d.displayID)
            let mirrorID: UInt32? = (mirror != kCGNullDirectDisplay && mirror != d.displayID) ? mirror : nil
            return ComputahDisplayDescriptor(info: d, name: name, rotationDegrees: rot, isBuiltIn: builtIn, mirrorsDisplayID: mirrorID)
        })
    }

    /// Removes secondary displays that mirror another display in the list.
    public static func collapseMirrors(_ descriptors: [ComputahDisplayDescriptor]) -> [ComputahDisplayDescriptor] {
        descriptors.filter { $0.mirrorsDisplayID == nil }
    }

    /// Finds which display contains `cgPoint` (falling back to nearest display).
    public static func displayID(containingCGPoint cgPoint: CGPoint, displays: [ComputahDisplayInfo]) -> UInt32? {
        guard !displays.isEmpty else { return nil }
        if let hit = displays.first(where: { $0.bounds.contains(x: Double(cgPoint.x), y: Double(cgPoint.y)) }) {
            return hit.displayID
        }
        return displays.min { a, b in
            let da = hypot(Double(cgPoint.x) - Double(a.bounds.center.x), Double(cgPoint.y) - Double(a.bounds.center.y))
            let db = hypot(Double(cgPoint.x) - Double(b.bounds.center.x), Double(cgPoint.y) - Double(b.bounds.center.y))
            return da < db
        }?.displayID
    }

    /// Human-readable spatial relation of `display` relative to `reference` (e.g. `"right of Laptop"`, `"above Laptop"`).
    public static func relativePosition(of display: ComputahRect, to reference: ComputahRect, referenceName: String) -> String {
        let dx = Double(display.center.x) - Double(reference.center.x)
        let dy = Double(display.center.y) - Double(reference.center.y)
        let horizThreshold = (display.width + reference.width) * 0.25
        let vertThreshold = (display.height + reference.height) * 0.25

        let horiz: String? = dx > horizThreshold ? "right" : (dx < -horizThreshold ? "left" : nil)
        let vert: String? = dy < -vertThreshold ? "above" : (dy > vertThreshold ? "below" : nil)

        switch (vert, horiz) {
        case (let v?, let h?): return "\(v)-\(h) of \(referenceName)"
        case (let v?, nil): return "\(v) \(referenceName)"
        case (nil, let h?): return "\(h) of \(referenceName)"
        case (nil, nil): return "overlapping \(referenceName)"
        }
    }

    /// The text desk map sent with every screenshot: each display (name, id, position relative to the
    /// composer's display, rotation, scale, which one is shown) and its windows front to back.
    /// Callers drop windows Terra must not see before calling.
    public static func format(
        displays: [ComputahDisplayInfo],
        descriptors: [ComputahDisplayDescriptor]? = nil,
        windows: [ComputahWindowInfo],
        apps: [ComputahAppInfo],
        focusedWindowID: UInt64? = nil,
        shownDisplayID: UInt32? = nil,
        composerDisplayID: UInt32? = nil,
        cursorDisplayID: UInt32? = nil,
        maxWindowsPerDisplay: Int = 12
    ) -> String {
        let collapsed = collapseMirrors(descriptors ?? describeLiveDisplays(displays))
        let displayInfos = collapsed.map(\.info)
        let appNameByPID = Dictionary(apps.map { ($0.pid, $0.name) }, uniquingKeysWith: { first, _ in first })
        let reference = collapsed.first(where: { $0.info.displayID == composerDisplayID })
            ?? collapsed.first(where: { $0.info.isMain })
            ?? collapsed.first

        var windowsByDisplay: [UInt32: [ComputahWindowInfo]] = [:]
        for w in windows where w.onScreen && w.selectable && !w.minimized && !w.offSpace && w.bounds.width >= 48 && w.bounds.height >= 48 {
            if let owner = ComputahWindowSelector.ownerDisplayID(for: w, displays: displayInfos) {
                windowsByDisplay[owner, default: []].append(w)
            }
        }

        var lines = ["desk_map:"]
        for desc in collapsed {
            let d = desc.info
            var meta = ["id=\(d.displayID)"]
            if d.isMain { meta.append("main") }
            if let ref = reference, ref.info.displayID != d.displayID {
                meta.append(relativePosition(of: d.bounds, to: ref.info.bounds, referenceName: ref.name))
            }
            let rot = desc.rotationDegrees != 0 ? desc.rotationDegrees : (d.bounds.height > d.bounds.width ? 90 : 0)
            if rot != 0 { meta.append("rot=\(rot)°") }
            meta.append(String(format: "%.0fx", d.scale))
            if composerDisplayID == d.displayID { meta.append("composer") }
            if cursorDisplayID == d.displayID { meta.append("cursor") }
            if shownDisplayID == d.displayID { meta.append("shown") }
            lines.append("- Display \"\(desc.name)\" [\(meta.joined(separator: ", "))]:")

            let dispWins = windowsByDisplay[d.displayID] ?? []
            if dispWins.isEmpty { lines.append("    (no windows)") }
            for w in dispWins.prefix(maxWindowsPerDisplay) {
                let title = w.title.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                let clipped = title.count > 48 ? String(title.prefix(47)) + "…" : title
                let focus = focusedWindowID == w.windowID ? " (focused)" : ""
                lines.append("    \(appNameByPID[w.pid] ?? "pid \(w.pid)") — \"\(clipped)\"\(focus)")
            }
        }
        return lines.joined(separator: "\n")
    }
}
