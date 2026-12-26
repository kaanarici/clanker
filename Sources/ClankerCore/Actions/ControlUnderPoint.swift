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

    /// The Replace of an alert that says a file has this name already.
    public var overwrites = false

    public init(role: String, name: String, frame: CGRect, isControl: Bool, value: String = "", answersLate: Bool = false) {
        self.role = role; self.name = name; self.frame = frame; self.isControl = isControl; self.value = value; self.answersLate = answersLate
    }

    private static let controls: Set<String> = ["AXButton", "AXMenuItem", "AXMenuBarItem", "AXMenuButton", "AXPopUpButton", "AXLink", "AXCheckBox",
                                                "AXRadioButton", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXSlider", "AXDisclosureTriangle",
                                                "AXRow", "AXCell", "AXTab", "AXIncrementor", "AXColorWell", "AXImage", "AXCanvas"]

    /// A number box in a web page is an incrementor.
    private static let oneLine: Set<String> = ["AXTextField", "AXComboBox", "AXSearchField", "AXIncrementor"]

    /// A name, a search, an address: typing into it means this instead of what is there. A page of text is added to.
    var isFilledOneLineField: Bool { Self.oneLine.contains(role) && !value.isEmpty }

    /// Asks the app itself; a few milliseconds. Nil when it doesn't answer.
    public static func read(pid: UInt32, at point: CGPoint) -> ControlUnderPoint? {
        var hit: AXUIElement?
        guard ask(pid, { AXUIElementCopyElementAtPosition($0, Float(point.x), Float(point.y), &hit) }), var deepest = hit else { return nil }
        // macOS draws Open and Save panels for an app, which only knows that a sheet is there. The system knows what is on it.
        if ["AXSheet", "AXWindow"].contains(deepest.role) {
            var inside: AXUIElement?, owner: pid_t = 0
            if AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &inside) == .success,
               let inside, AXUIElementGetPid(inside, &owner) == .success, owner == pid_t(pid) { deepest = inside }
        }
        /// What it holds, unless it is the day in a date: typing there replaces it anyway, and select-all would leave it.
        func held(_ e: AXUIElement) -> String {
            guard !["AXDateField", "AXTimeField"].contains(e.parent?.role), let v = e.value(kAXValueAttribute) else { return "" }
            return v as? String ?? (v as? NSNumber)?.stringValue ?? ""
        }
        let late = deepest.value("ChromeAXNodeId") != nil
        // The words of a button are often a label inside it.
        var element = deepest
        let words = deepest.text(kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute)
        for _ in 0..<4 {
            let role = element.role
            if ["AXWindow", "AXApplication", "AXWebArea", "AXSheet"].contains(role) { break }
            var actions: CFArray?
            AXUIElementCopyActionNames(element, &actions)
            if controls.contains(role) || (actions as? [String])?.contains(kAXPressAction) == true {
                // The red one in the corner has no name of its own.
                let closes = role == "AXButton" && element.text(kAXSubroleAttribute) == kAXCloseButtonSubrole
                let label = closes ? "Close window" : element.text(kAXTitleAttribute, kAXDescriptionAttribute)
                let name = textRoles.contains(role) ? fieldName(element) : label.isEmpty ? words : label
                var control = ControlUnderPoint(role: role, name: name, frame: element.frame ?? .zero, isControl: true,
                                                value: oneLine.contains(role) || role == "AXPopUpButton" ? held(element) : "", answersLate: late)
                control.overwrites = !late && role == "AXButton" && overwrites(element, named: name)
                return control
            }
            guard let parent = element.parent else { break }
            element = parent
        }
        return ControlUnderPoint(role: deepest.role, name: words, frame: deepest.frame ?? .zero, isControl: false, answersLate: late)
    }

    /// The field an app's keys go to, named by its title, description and hint. Nil for anything that isn't text.
    public static func focused(pid: UInt32) -> ControlUnderPoint? {
        guard let field = element(kAXFocusedUIElementAttribute, of: pid) else { return nil }
        let role = field.role
        guard textRoles.contains(role) else { return nil }
        return ControlUnderPoint(role: role, name: fieldName(field), frame: .zero, isControl: true, value: field.text(kAXValueAttribute))
    }

    /// What keys act on: Space the control with the focus, Return that one or, outside a page of text, the window's
    /// default button, Delete the rows selected in a list.
    public struct UnderKeys: Sendable {
        var focused, byDefault: ControlUnderPoint?
        var hasSelectedRows = false
    }

    /// The same, as the app has it now.
    public static func underKeys(pid: UInt32) -> UnderKeys {
        func named(_ e: AXUIElement) -> ControlUnderPoint {
            let name = e.text(kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute)
            var control = ControlUnderPoint(role: e.role, name: name, frame: .zero, isControl: true)
            control.overwrites = control.role == "AXButton" && overwrites(e, named: name)
            return control
        }
        let focused = element(kAXFocusedUIElementAttribute, of: pid), window = element(kAXFocusedWindowAttribute, of: pid)
        // A spreadsheet is a table as well, but its selection is cells, and clearing those is ordinary work.
        let isList = ["AXTable", "AXOutline", "AXList"].contains(focused?.role) && focused?.elements(kAXSelectedCellsAttribute).isEmpty == true
        let hasRows = isList && [kAXSelectedRowsAttribute, kAXSelectedChildrenAttribute].contains { focused?.elements($0).isEmpty == false }
        // Some web lists put the focus on the row itself.
        let onRow = focused?.role == "AXRow"
        return UnderKeys(focused: focused.flatMap { textRoles.contains($0.role) ? nil : named($0) },
                         byDefault: window?.element(kAXDefaultButtonAttribute).map(named), hasSelectedRows: hasRows || onRow)
    }

    private static let replace: Set<String> = ["replace", "replace all", "değiştir", "tümünü değiştir", "reemplazar", "sustituir", "substituir",
                                               "remplacer", "ersetzen", "sostituisci", "置き換える", "替换", "取代", "대치"]

    private static func overwrites(_ button: AXUIElement, named name: String) -> Bool {
        guard saysReplace(name), let parent = button.parent else { return false }
        return replacesFile(in: parent.role, beside: parent.elements(kAXChildrenAttribute).map(\.role))
    }

    static func saysReplace(_ name: String) -> Bool { replace.contains(name.lowercased()) }

    /// An alert is a sheet or a window of its own with a way out beside it. Find and Replace sits in a bar or has
    /// fields to type in, and can be undone.
    static func replacesFile(in parent: String, beside roles: [String]) -> Bool {
        ["AXSheet", "AXWindow"].contains(parent) && roles.count { $0 == "AXButton" } > 1 && textRoles.isDisjoint(with: roles)
    }

    /// Whether an Open or Save panel has the keyboard. Its shortcuts are its own: ⇧⌘D is the Desktop.
    static func isInFilePanel(pid: UInt32) -> Bool {
        let deadline = LiveClock.monotonicNanoseconds() + 250_000_000
        var at = element(kAXFocusedUIElementAttribute, of: pid, timeout: 0.15)
        for _ in 0..<12 {
            guard let here = at, LiveClock.monotonicNanoseconds() < deadline else { return false }
            AXUIElementSetMessagingTimeout(here, 0.15)
            if ["save-panel", "open-panel", "SavePanel", "OpenPanel"].contains(here.text(kAXIdentifierAttribute)) { return true }
            at = here.parent
        }
        return false
    }

    private static func element(_ name: String, of pid: UInt32, timeout: Float = 0.6) -> AXUIElement? {
        var found: CFTypeRef?
        let patience = timeout < 0.6 ? [timeout] : [Float(0.15), timeout]
        guard ask(pid, patience: patience, { AXUIElementCopyAttributeValue($0, name as CFString, &found) }),
              let found, CFGetTypeID(found) == AXUIElementGetTypeID() else { return nil }
        let element = found as! AXUIElement
        AXUIElementSetMessagingTimeout(element, timeout)
        return element
    }

    /// Puts a question to an app. A busy one gets a second, longer moment: what it doesn't say can't be checked.
    private static func ask(_ pid: UInt32, patience: [Float] = [0.15, 0.6], _ question: (AXUIElement) -> AXError) -> Bool {
        let app = AXUIElementCreateApplication(pid_t(pid))
        for timeout in patience {
            AXUIElementSetMessagingTimeout(app, timeout)
            let answer = question(app)
            if answer != .cannotComplete { return answer == .success }
        }
        return false
    }

    private static let textRoles: Set<String> = ["AXTextArea", "AXTextField", "AXSearchField", "AXComboBox"]

    /// Everything a field is called. The grey hint in an empty chat box is often the only thing that says "message".
    private static func fieldName(_ field: AXUIElement) -> String {
        var names: [String] = []
        for n in [kAXTitleAttribute, kAXDescriptionAttribute, "AXPlaceholderValue", kAXHelpAttribute] {
            let s = field.text(n)
            if !s.isEmpty, !names.contains(s) { names.append(s) }
        }
        return names.joined(separator: " ")
    }

    /// The same control in the same place, whatever colour it has now or what it holds.
    func isSame(as other: ControlUnderPoint) -> Bool {
        isControl && role == other.role && name == other.name
            && abs(frame.midX - other.frame.midX) < 3 && abs(frame.midY - other.frame.midY) < 3
    }

    /// For the model: which control its click landed on. Nil when that says nothing the picture doesn't.
    var inWords: String? {
        isControl && !name.isEmpty ? "the \(role.replacingOccurrences(of: "AX", with: "", options: .anchored).lowercased()) “\(name.prefix(40))”" : nil
    }

    /// The button, or the `option` picked in its menu, that sends, buys, posts or deletes: the person decides about
    /// that. A list in a web page only fills in a form.
    func needsYes(picking option: String? = nil) -> String? {
        if overwrites { return name }
        if let option { return !(role == "AXPopUpButton" && answersLate) && LiveSessionCoordinator.isConsequential(label: option) ? option : nil }
        return ["AXButton", "AXMenuItem", "AXLink", "AXMenuButton"].contains(role) && LiveSessionCoordinator.isConsequential(label: name) ? name : nil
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
