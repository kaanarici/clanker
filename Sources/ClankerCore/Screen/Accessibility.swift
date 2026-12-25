import ApplicationServices

/// Reading what an app says about itself. Nil or empty when it doesn't answer, whatever the reason.
extension AXUIElement {
    func value(_ name: String) -> CFTypeRef? {
        var v: CFTypeRef?
        return AXUIElementCopyAttributeValue(self, name as CFString, &v) == .success ? v : nil
    }

    func element(_ name: String) -> AXUIElement? {
        guard let v = value(name), CFGetTypeID(v) == AXUIElementGetTypeID() else { return nil }
        return (v as! AXUIElement)
    }

    func elements(_ name: String) -> [AXUIElement] { value(name) as? [AXUIElement] ?? [] }

    /// The first of these that says something.
    func text(_ names: String...) -> String {
        names.lazy.compactMap { self.value($0) as? String }.first { !$0.isEmpty } ?? ""
    }

    func isTrue(_ name: String) -> Bool { value(name) as? Bool == true }

    var role: String { text(kAXRoleAttribute) }
    var parent: AXUIElement? { element(kAXParentAttribute) }

    var frame: CGRect? {
        var r = CGRect.zero
        guard let v = value("AXFrame"), CFGetTypeID(v) == AXValueGetTypeID(), AXValueGetValue(v as! AXValue, .cgRect, &r),
              [r.origin.x, r.origin.y, r.width, r.height].allSatisfy({ $0.within(1e9) != nil }) else { return nil }
        return r
    }
}
