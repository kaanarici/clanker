// Independent read-back for the bench: AX + CGWindowList + NSWorkspace, never the driver.
import AppKit
import ApplicationServices

func out(_ v: Any) {
    let d = try! JSONSerialization.data(withJSONObject: v, options: [.sortedKeys])
    print(String(data: d, encoding: .utf8)!)
}
func attr(_ e: AXUIElement, _ n: String) -> AnyObject? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, n as CFString, &v) == .success ? v : nil
}
func frame(_ w: AXUIElement) -> [String: Double] {
    var p = CGPoint.zero, s = CGSize.zero
    if let pv = attr(w, kAXPositionAttribute) { AXValueGetValue(pv as! AXValue, .cgPoint, &p) }
    if let sv = attr(w, kAXSizeAttribute) { AXValueGetValue(sv as! AXValue, .cgSize, &s) }
    return ["x": p.x, "y": p.y, "width": s.width, "height": s.height]
}
func windows(_ pid: pid_t) -> [AXUIElement] { (attr(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement]) ?? [] }
func children(_ e: AXUIElement) -> [AXUIElement] { (attr(e, kAXChildrenAttribute) as? [AXUIElement]) ?? [] }
func find(_ e: AXUIElement, role: String, depth: Int = 0) -> AXUIElement? {
    if (attr(e, kAXRoleAttribute) as? String) == role { return e }
    if depth > 12 { return nil }
    for c in children(e) { if let f = find(c, role: role, depth: depth + 1) { return f } }
    return nil
}
func texts(_ e: AXUIElement, depth: Int = 0) -> [String] {
    var r: [String] = []
    if let v = attr(e, kAXValueAttribute) as? String, (attr(e, kAXRoleAttribute) as? String) == "AXTextField" { r.append(v) }
    if depth < 4 { for c in children(e) { r += texts(c, depth: depth + 1) } }
    return r
}

let a = CommandLine.arguments
let pid = a.count > 2 ? (pid_t(a[2]) ?? 0) : 0
switch a[1] {
case "front":
    let f = NSWorkspace.shared.frontmostApplication
    out(["name": f?.localizedName ?? "", "pid": Int(f?.processIdentifier ?? 0)])
case "wins":
    out(windows(pid).map { w -> [String: Any] in
        ["title": (attr(w, kAXTitleAttribute) as? String) ?? "", "frame": frame(w),
         "fullscreen": (attr(w, "AXFullScreen") as? Bool) ?? false, "main": (attr(w, kAXMainAttribute) as? Bool) ?? false]
    })
case "setframe":
    guard let w = windows(pid).first(where: { (attr($0, kAXTitleAttribute) as? String) == a[3] }) else { out(["error": "no window"]); break }
    var p = CGPoint(x: Double(a[4])!, y: Double(a[5])!), s = CGSize(width: Double(a[6])!, height: Double(a[7])!)
    AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, AXValueCreate(.cgPoint, &p)!)
    AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, AXValueCreate(.cgSize, &s)!)
    out(frame(w))
case "fullscreen":
    guard let w = windows(pid).first(where: { (attr($0, kAXTitleAttribute) as? String) == a[3] }) else { out(["error": "no window"]); break }
    out(["err": AXUIElementSetAttributeValue(w, "AXFullScreen" as CFString, (a[4] == "1") as CFBoolean).rawValue])
case "close":
    guard let w = windows(pid).first(where: { (attr($0, kAXTitleAttribute) as? String) == a[3] }) else { out(["error": "no window"]); break }
    if let b = attr(w, kAXCloseButtonAttribute) { out(["err": AXUIElementPerformAction(b as! AXUIElement, kAXPressAction as CFString).rawValue]) }
case "finder-selection":
    // Selected items of the icon view in the Finder window titled a[3].
    guard let w = windows(pid).first(where: { (attr($0, kAXTitleAttribute) as? String) == a[3] }),
          let list = find(w, role: "AXList") else { out(["error": "no icon view"]); break }
    let sel = (attr(list, kAXSelectedChildrenAttribute) as? [AXUIElement]) ?? []
    out(["selected": sel.map { g -> String in
        children(g).compactMap { attr($0, kAXTitleAttribute) as? String }.first ?? "?"
    }])
case "onscreen":
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    out(list.filter { ($0[kCGWindowOwnerPID as String] as? Int) == Int(pid) && ($0[kCGWindowLayer as String] as? Int) == 0 }
        .map { ["id": $0[kCGWindowNumber as String] as? Int ?? 0, "bounds": $0[kCGWindowBounds as String] ?? [:]] })
case "waitswitch":
    // Poll every 5 ms (spinning the run loop so NSWorkspace stays current) until the frontmost app is pid and
    // its window a[3] is on screen; print CLOCK_UPTIME_RAW ns of that moment.
    let wid = Int(a[3])!, deadline = clock_gettime_nsec_np(CLOCK_UPTIME_RAW) + UInt64(a[4])! * 1_000_000
    var fp: pid_t = 0
    while clock_gettime_nsec_np(CLOCK_UPTIME_RAW) < deadline {
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.005))
        fp = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
        if fp == pid {
            let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
            if list.contains(where: { ($0[kCGWindowNumber as String] as? Int) == wid }) {
                out(["ok": true, "t_ns": clock_gettime_nsec_np(CLOCK_UPTIME_RAW)]); exit(0)
            }
        }
    }
    out(["ok": false, "front_pid": Int(fp)])
case "foreign":
    // Windows on the built-in display (0,0,1800,1169) other than the bench windows named in the arguments.
    let mine: Set<String> = Set(a.dropFirst(2))
    let skipOwners: Set<String> = ["Window Server", "Dock", "SystemUIServer", "Control Center", "Notification Center", "WindowManager", "Spotlight", "TextInputMenuAgent", "Wallpaper"]
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    var hits: [String] = []
    for w in list {
        let layer = w[kCGWindowLayer as String] as? Int ?? 0, owner = w[kCGWindowOwnerName as String] as? String ?? ""
        let name = w[kCGWindowName as String] as? String ?? ""
        guard layer >= 0, layer < 1000, !skipOwners.contains(owner), !mine.contains(name) else { continue }
        guard let bd = w[kCGWindowBounds as String] as? NSDictionary, let r = CGRect(dictionaryRepresentation: bd),
              r.width > 40, r.height > 40, r.intersects(CGRect(x: 0, y: 0, width: 1800, height: 1169)) else { continue }
        if owner == "Safari" || owner == "TextEdit", name.isEmpty { continue }
        hits.append("\(owner):\(name)")
    }
    out(hits)
case "activate":
    _ = NSRunningApplication(processIdentifier: pid)?.activate(options: [])
    out(["ok": true])
default:
    out(["error": "unknown"])
}
