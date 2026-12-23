// The other app in launch_check.py: a window with a text field that takes the front at a set moment and lets go of it again.
//   OtherApp <typed.txt> <bundle id>     then one line a round on stdin: <take after ms, -1 never> <hold ms, -1 for good> <hide|switch>
import AppKit
let typed = URL(fileURLWithPath: CommandLine.arguments[1]), target = CommandLine.arguments[2]
let app = NSApplication.shared; app.setActivationPolicy(.regular)
let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 360, height: 120), styleMask: [.titled], backing: .buffered, defer: false)
window.title = "Other App"
let field = NSTextField(frame: NSRect(x: 20, y: 40, width: 320, height: 26))
window.contentView!.addSubview(field)
func say(_ s: String) { print(s); fflush(stdout) }
// What a click on a window does, whoever is in front now: `activate` alone may be turned down.
let setFront = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "SetFrontProcessWithOptions"), forPID = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "GetProcessForPID")
func front(_ pid: pid_t) {
    var psn = [UInt32](repeating: 0, count: 2)
    _ = unsafeBitCast(forPID, to: (@convention(c) (pid_t, UnsafeMutableRawPointer) -> OSStatus).self)(pid, &psn)
    _ = unsafeBitCast(setFront, to: (@convention(c) (UnsafeRawPointer, UInt32) -> OSStatus).self)(&psn, 0)
}
func other() -> NSRunningApplication? { NSRunningApplication.runningApplications(withBundleIdentifier: target).first }
func after(_ ms: Int, _ body: @escaping () -> Void) { DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(ms), execute: body) }
func take() { app.unhide(nil); window.makeKeyAndOrderFront(nil); window.makeFirstResponder(field); front(getpid()) }
var plan: (take: Int, hold: Int, how: String)?
NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
    guard (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.bundleIdentifier == target, let p = plan else { return }
    plan = nil; say("opened")
    guard p.take >= 0 else { return say("done") }
    after(p.take) {
        take()
        guard p.hold >= 0 else { return after(300) { say("done") } }
        after(p.hold) {
            if p.how == "hide" { app.hide(nil) }
            // Hidden before Clanker was ever in front, macOS may pick a third app: then the person clicks Clanker.
            after(p.how == "hide" ? 200 : 0) { if let o = other(), !o.isActive { front(o.processIdentifier) }; after(300) { say("done") } }
        }
    }
}
NotificationCenter.default.addObserver(forName: NSControl.textDidChangeNotification, object: field, queue: .main) { _ in try? field.stringValue.write(to: typed, atomically: true, encoding: .utf8) }
Thread.detachNewThread {
    while let line = readLine() {
        let w = line.split(separator: " ").map(String.init)
        DispatchQueue.main.async { field.stringValue = ""; try? "".write(to: typed, atomically: true, encoding: .utf8); take(); plan = (Int(w[0])!, Int(w[1])!, w[2]); after(400) { say("ready") } }
    }
    exit(0)
}
app.run()
