import ApplicationServices
import Foundation

/// What an app says is at a point on its window.
public struct ControlUnderPoint: Equatable, Sendable {
    public var role: String
    public var name: String
    public var frame: CGRect
    /// What a text field holds, or a dropdown shows.
    public var value: String
    /// Clicking here does something the app knows about: a button, a field, a row, a link.
    public var isControl: Bool

    /// Chrome and apps built on it answer from memory, then look: right after a page moves, the first answer is what
    /// used to be there, and one asked 10 to 30 ms later is right.
    public var answersLate: Bool

    public init(role: String, name: String, frame: CGRect, isControl: Bool, value: String = "", answersLate: Bool = false) {
        self.role = role; self.name = name; self.frame = frame; self.isControl = isControl; self.value = value; self.answersLate = answersLate
    }

    private static let controls: Set<String> = ["AXButton", "AXMenuItem", "AXMenuBarItem", "AXMenuButton", "AXPopUpButton", "AXLink", "AXCheckBox",
                                                "AXRadioButton", "AXTextField", "AXTextArea", "AXComboBox", "AXSlider", "AXDisclosureTriangle",
                                                "AXRow", "AXCell", "AXTab", "AXIncrementor", "AXColorWell", "AXImage", "AXCanvas"]

    private static let oneLine: Set<String> = ["AXTextField", "AXComboBox", "AXSearchField"]

    /// A name, a search, an address: typing into it means this instead of what is there. A page of text is added to.
    var isFilledOneLineField: Bool { Self.oneLine.contains(role) && !value.isEmpty }

    /// Asks the app itself; a few milliseconds. Nil when it doesn't answer.
    public static func read(pid: UInt32, at point: CGPoint) -> ControlUnderPoint? {
        let app = AXUIElementCreateApplication(pid_t(pid))
        AXUIElementSetMessagingTimeout(app, 0.15)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(app, Float(point.x), Float(point.y), &hit) == .success, let deepest = hit else { return nil }
        func text(_ e: AXUIElement, _ names: String...) -> String {
            for n in names {
                var v: CFTypeRef?
                if AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success, let s = v as? String, !s.isEmpty { return s }
            }
            return ""
        }
        func frame(_ e: AXUIElement) -> CGRect {
            var v: CFTypeRef?, r = CGRect.zero
            if AXUIElementCopyAttributeValue(e, "AXFrame" as CFString, &v) == .success, let v, CFGetTypeID(v) == AXValueGetTypeID() {
                AXValueGetValue(v as! AXValue, .cgRect, &r)
            }
            return r
        }
        var id: CFTypeRef?
        let late = AXUIElementCopyAttributeValue(deepest, "ChromeAXNodeId" as CFString, &id) == .success
        // The words of a button are often a label inside it.
        var element = deepest
        let words = text(deepest, kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute)
        for _ in 0..<4 {
            let role = text(element, kAXRoleAttribute)
            if ["AXWindow", "AXApplication", "AXWebArea", "AXSheet"].contains(role) { break }
            var actions: CFArray?
            AXUIElementCopyActionNames(element, &actions)
            if controls.contains(role) || (actions as? [String])?.contains(kAXPressAction) == true {
                let name = text(element, kAXTitleAttribute, kAXDescriptionAttribute)
                return ControlUnderPoint(role: role, name: name.isEmpty ? words : name, frame: frame(element), isControl: true,
                                         value: oneLine.contains(role) || role == "AXPopUpButton" ? text(element, kAXValueAttribute) : "", answersLate: late)
            }
            var parent: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXParentAttribute as CFString, &parent) == .success,
                  let parent, CFGetTypeID(parent) == AXUIElementGetTypeID() else { break }
            element = parent as! AXUIElement
        }
        return ControlUnderPoint(role: text(deepest, kAXRoleAttribute), name: words, frame: frame(deepest), isControl: false, answersLate: late)
    }

    /// The field an app's keys go to, named by its title, description and hint. Nil for anything that isn't text.
    public static func focused(pid: UInt32) -> ControlUnderPoint? {
        let app = AXUIElementCreateApplication(pid_t(pid))
        AXUIElementSetMessagingTimeout(app, 0.15)
        func value(_ e: AXUIElement, _ name: String) -> CFTypeRef? {
            var v: CFTypeRef?
            return AXUIElementCopyAttributeValue(e, name as CFString, &v) == .success ? v : nil
        }
        guard let v = value(app, kAXFocusedUIElementAttribute), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        let field = v as! AXUIElement, role = value(field, kAXRoleAttribute) as? String ?? ""
        guard ["AXTextArea", "AXTextField", "AXComboBox"].contains(role) else { return nil }
        var names: [String] = []
        for n in [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue", kAXHelpAttribute] {
            if let s = value(field, n) as? String, !s.isEmpty, !names.contains(s) { names.append(s) }
        }
        let name = names.joined(separator: " ")
        return ControlUnderPoint(role: role, name: name, frame: .zero, isControl: true, value: value(field, kAXValueAttribute) as? String ?? "")
    }

    /// For the model: which control its click landed on. Nil when that says nothing the picture doesn't.
    var inWords: String? {
        isControl && !name.isEmpty ? "the \(role.replacingOccurrences(of: "AX", with: "", options: .anchored).lowercased()) “\(name.prefix(40))”" : nil
    }

    /// Pressing it sends, buys, posts or deletes.
    var isConsequential: Bool {
        ["AXButton", "AXMenuItem", "AXLink", "AXMenuButton"].contains(role) && LiveSessionCoordinator.isConsequential(label: name)
    }

    /// What is there now: asks again until the answer stops changing. Blocks for some 35 ms, and only with a browser that needs it.
    static func settled(_ point: CGPoint, reading read: (CGPoint) -> ControlUnderPoint?) -> ControlUnderPoint? {
        var seen = read(point)
        for _ in 0..<4 {
            guard seen?.answersLate == true else { break }
            usleep(35_000)
            let again = read(point)
            if again == seen { break }
            seen = again
        }
        return seen
    }

    /// Where a click meant for `point` should land, and on what.
    static func aim(_ point: CGPoint, reading read: (CGPoint) -> ControlUnderPoint?) -> (nudged: CGPoint?, pressed: ControlUnderPoint?) {
        let here = settled(point, reading: read)
        guard here?.isControl == false, let near = nearMiss(point, reading: read),
              let there = settled(near, reading: read), there.isControl else { return (nil, here) }
        return (near, there)
    }

    static let nearMissPoints: CGFloat = 8

    /// A click on nothing, a few points beside exactly one control, was meant for that control: the nearest point
    /// inside it. Nil when two controls are as close.
    static func nearMiss(_ point: CGPoint, reading read: (CGPoint) -> ControlUnderPoint?) -> CGPoint? {
        let d = nearMissPoints
        var near: [CGRect] = []
        for (dx, dy) in [(-d, 0), (d, 0), (0, -d), (0, d), (-d, -d), (d, -d), (-d, d), (d, d)] {
            guard let c = read(CGPoint(x: point.x + dx, y: point.y + dy)), c.isControl, !near.contains(c.frame) else { continue }
            near.append(c.frame)
        }
        guard near.count == 1, let box = near.first, !box.isEmpty, !box.contains(point) else { return nil }
        let inside = box.insetBy(dx: min(4, box.width / 2), dy: min(4, box.height / 2))
        return CGPoint(x: min(max(point.x, inside.minX), inside.maxX), y: min(max(point.y, inside.minY), inside.maxY))
    }
}
