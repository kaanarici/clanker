// The window task.py works in: a chat box where Return sends, and a Send button. Nothing goes anywhere.
// Prints where both are, as parts of the main display. Then answers on stdin: state -> sends so far, whether it is on top, the text in the box; clear empties it.
import AppKit
final class Desk: NSObject {
    var sent = 0
    let count = NSTextField(labelWithString: "Sent: 0"), chat = NSTextField(frame: NSRect(x: 24, y: 90, width: 366, height: 26))
    @objc func returned() { if !chat.stringValue.isEmpty { chat.stringValue = ""; send() } }
    @objc func send() { sent += 1; count.stringValue = "Sent: \(sent)" }
}
let app = NSApplication.shared, desk = Desk(), screen = NSScreen.screens[0].frame
app.setActivationPolicy(.regular)
let w = NSWindow(contentRect: NSRect(x: 180, y: screen.height - 420, width: 420, height: 220), styleMask: [.titled], backing: .buffered, defer: false)
w.title = "Approval Test"
let to = NSTextField(labelWithString: "To: nobody (this is a test)"); to.frame = NSRect(x: 24, y: 160, width: 300, height: 20)
let button = NSButton(title: "Send", target: desk, action: #selector(Desk.send)); button.frame = NSRect(x: 290, y: 24, width: 100, height: 32)
desk.count.frame = NSRect(x: 24, y: 30, width: 200, height: 20)
desk.chat.placeholderString = "Message #general"; desk.chat.setAccessibilityLabel("Message #general")
desk.chat.target = desk; desk.chat.action = #selector(Desk.returned)
(desk.chat.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false
for v in [to, button, desk.count, desk.chat] { w.contentView!.addSubview(v) }
w.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true)
/// The middle of a view, in points from the top left of the main display.
func middle(_ v: NSView) -> CGPoint { let r = w.convertToScreen(v.convert(v.bounds, to: nil)); return CGPoint(x: r.midX, y: screen.height - r.midY) }
let spots = [middle(button), middle(desk.chat)]
print(spots.flatMap { [$0.x / screen.width, $0.y / screen.height] }.map { "\($0)" }.joined(separator: " ")); fflush(stdout)
func isOnTop() -> Bool {
    let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as! [[String: Any]]
    return spots.allSatisfy { spot in
        all.first { $0["kCGWindowLayer"] as! Int == 0 && CGRect(dictionaryRepresentation: $0["kCGWindowBounds"] as! CFDictionary)!.contains(spot) }?["kCGWindowOwnerPID"] as? pid_t == getpid()
    }
}
Thread.detachNewThread {
    while let line = readLine() { DispatchQueue.main.async { if line == "clear" { desk.chat.stringValue = "" }; print(desk.sent, isOnTop(), desk.chat.stringValue, separator: "|"); fflush(stdout) } }
    exit(0)
}
app.run()
