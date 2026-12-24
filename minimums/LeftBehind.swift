// The app in desktops.py: a full screen window, so on a desktop of its own, that writes down what reaches it.
//   LeftBehind <file>     the file then reads: <times the button was pressed>|<text in the field>|<ticked>|<colour picked>|<scrolled>
// Once it fills the screen it prints the middles of the button, field, tick box, pop-up and list as shares of it: 0.5 0.4 0.5 0.6 …
import AppKit
let file = URL(fileURLWithPath: CommandLine.arguments[1])
let app = NSApplication.shared; app.setActivationPolicy(.regular)
let window = NSWindow(contentRect: NSRect(x: 80, y: 80, width: 700, height: 460), styleMask: [.titled, .resizable, .closable], backing: .buffered, defer: false)
window.title = "Left behind"; window.collectionBehavior = .fullScreenPrimary
final class Desk: NSObject, NSTextFieldDelegate {
    let field = NSTextField(string: ""), button = NSButton(title: "Count", target: nil, action: nil)
    let tick = NSButton(checkboxWithTitle: "Remember me", target: nil, action: nil), colour = NSPopUpButton()
    let list = NSTextView.scrollableTextView()
    var pressed = 0
    func note() { try? "\(pressed)|\(field.stringValue)|\(tick.state == .on)|\(colour.titleOfSelectedItem ?? "")|\(list.contentView.bounds.minY > 1)".write(to: file, atomically: true, encoding: .utf8) }
    @objc func press() { pressed += 1; note() }
    @objc func change(_ sender: Any) { note() }
    func controlTextDidChange(_ n: Notification) { note() }
}
let desk = Desk(), stack = NSStackView(views: [desk.button, desk.field, desk.tick, desk.colour, desk.list])
desk.button.target = desk; desk.button.action = #selector(Desk.press); desk.field.delegate = desk
desk.colour.addItems(withTitles: ["Red", "Green", "Blue"])
for control in [desk.tick, desk.colour] as [NSControl] { control.target = desk; control.action = #selector(Desk.change) }
(desk.list.documentView as! NSTextView).string = (1...200).map { "Line \($0)" }.joined(separator: "\n")
desk.list.contentView.postsBoundsChangedNotifications = true
NotificationCenter.default.addObserver(desk, selector: #selector(Desk.change), name: NSView.boundsDidChangeNotification, object: desk.list.contentView)
stack.orientation = .vertical; stack.spacing = 40
stack.translatesAutoresizingMaskIntoConstraints = false; window.contentView!.addSubview(stack)
NSLayoutConstraint.activate([stack.centerXAnchor.constraint(equalTo: window.contentView!.centerXAnchor), stack.centerYAnchor.constraint(equalTo: window.contentView!.centerYAnchor),
                             desk.field.widthAnchor.constraint(equalToConstant: 320), desk.button.widthAnchor.constraint(equalToConstant: 160),
                             desk.list.widthAnchor.constraint(equalToConstant: 320), desk.list.heightAnchor.constraint(equalToConstant: 160)])
window.makeKeyAndOrderFront(nil); app.activate(ignoringOtherApps: true); desk.note()
NotificationCenter.default.addObserver(forName: NSWindow.didEnterFullScreenNotification, object: window, queue: .main) { _ in
    let spots = [desk.button, desk.field, desk.tick, desk.colour, desk.list].flatMap { (view: NSView) -> [CGFloat] in
        let box = window.convertToScreen(view.convert(view.bounds, to: nil)), screen = window.screen!.frame
        return [(box.midX - screen.minX) / screen.width, (screen.maxY - box.midY) / screen.height]
    }
    print(spots.map { "\($0)" }.joined(separator: " ")); fflush(stdout)
}
DispatchQueue.main.asyncAfter(deadline: .now() + 1) { window.toggleFullScreen(nil) }
app.run()
