// One of the three apps in helpers.py: a window with a button and a text field that writes down what reaches it.
//   Pad <title> <x> <y> <file>     the file then reads: <times the button was pressed>|<text in the field>|<times it lost the front>|<points the pointer moved>
// Prints the middles of the button and the field as shares of the screen: 0.2 0.3 0.2 0.4
// A line on stdin starts the last two counts over.
import AppKit
let words = CommandLine.arguments, file = URL(fileURLWithPath: words[4]), screen = NSScreen.screens[0].frame
let app = NSApplication.shared; app.setActivationPolicy(.regular)
let window = NSWindow(contentRect: NSRect(x: Double(words[2])!, y: screen.height - Double(words[3])! - 170, width: 290, height: 170), styleMask: [.titled], backing: .buffered, defer: false)
window.title = words[1]
final class Pad: NSObject, NSTextFieldDelegate {
    let button = NSButton(title: "Count", target: nil, action: nil), field = NSTextField(frame: NSRect(x: 20, y: 40, width: 250, height: 26))
    var pressed = 0, lost = 0, moved = 0.0, pointer = NSEvent.mouseLocation, wasFront = false
    func note() { try? "\(pressed)|\(field.stringValue)|\(lost)|\(Int(moved))".write(to: file, atomically: true, encoding: .utf8) }
    @objc func press() { pressed += 1; note() }
    func controlTextDidChange(_ n: Notification) { note() }
    func look() {
        let front = NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid(), now = NSEvent.mouseLocation
        if wasFront && !front { lost += 1; note() }
        if now != pointer { moved += hypot(now.x - pointer.x, now.y - pointer.y); pointer = now; note() }
        wasFront = front
    }
}
let pad = Pad(), seen = file.appendingPathExtension("log")
// Every press that arrives, for when one had no effect: time, what, click count, whether the app and its window were active.
FileManager.default.createFile(atPath: seen.path, contents: nil)
let log = try! FileHandle(forWritingTo: seen)
NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .appKitDefined]) { e in
    let kind = e.type == .appKitDefined ? "app\(e.subtype.rawValue)" : e.type == .leftMouseDown ? "down" : "up"
    let at = e.type == .appKitDefined ? "" : " x\(e.clickCount) at \(Int(e.locationInWindow.x)),\(Int(e.locationInWindow.y))"
    log.write(Data("\(Date().timeIntervalSince1970) \(kind)\(at) active=\(NSApp.isActive) key=\(window.isKeyWindow) pressed=\(pad.pressed)\n".utf8)); return e
}
pad.button.frame = NSRect(x: 85, y: 100, width: 120, height: 32); pad.button.target = pad; pad.button.action = #selector(Pad.press); pad.field.delegate = pad
for view in [pad.button, pad.field] as [NSView] { window.contentView!.addSubview(view) }
window.makeKeyAndOrderFront(nil); window.makeFirstResponder(pad.field); app.activate(ignoringOtherApps: true); pad.note()
let spots = [pad.button, pad.field].flatMap { (view: NSView) -> [CGFloat] in
    let box = window.convertToScreen(view.convert(view.bounds, to: nil))
    return [box.midX / screen.width, (screen.height - box.midY) / screen.height]
}
print(spots.map { "\($0)" }.joined(separator: " ")); fflush(stdout)
Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in pad.look() }
Thread.detachNewThread { while readLine() != nil { DispatchQueue.main.async { pad.lost = 0; pad.moved = 0; pad.pointer = NSEvent.mouseLocation; pad.note() } }; exit(0) }
app.run()
