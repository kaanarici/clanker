// Finds something in an app's front window, panel or open list by role and name, for panels.py.
//   Where <bundle id> <role> <pattern>     prints its middle as shares of the screen: 0.41 0.52
import AppKit
import ApplicationServices
let (bundle, role, pattern) = (CommandLine.arguments[1], CommandLine.arguments[2], CommandLine.arguments[3])
func value(_ e: AXUIElement, _ n: String) -> CFTypeRef? { var v: CFTypeRef?; return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil }
guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first,
      let window = value(AXUIElementCreateApplication(app.processIdentifier), kAXFocusedWindowAttribute) else { print("no window"); exit(1) }
var queue = [window as! AXUIElement], looked = 0, seen: [String] = []
while !queue.isEmpty, looked < 3000 {
    let e = queue.removeFirst(); looked += 1
    let names = [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute].compactMap { value(e, $0) as? String }
    if value(e, kAXRoleAttribute) as? String == role {
        seen.append(names.joined(separator: "/"))
        if (names.isEmpty ? [""] : names).contains(where: { $0.range(of: pattern, options: .regularExpression) != nil }), let f = value(e, "AXFrame") {
            var box = CGRect.zero; AXValueGetValue(f as! AXValue, .cgRect, &box)
            let screen = CGDisplayBounds(CGMainDisplayID())
            print(box.midX / screen.width, box.midY / screen.height); exit(0)
        }
    }
    queue += value(e, kAXChildrenAttribute) as? [AXUIElement] ?? []
}
print("no \(role) like \(pattern) among", seen); exit(1)
