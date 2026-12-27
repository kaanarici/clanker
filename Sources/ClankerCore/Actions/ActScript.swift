import Foundation

/// The `act` tool's language: one action a line, few words, so several actions cost the model little more than one.
enum ActScript {
    static let help = """
    Do one or more actions, one per line, in order. Each line runs as soon as you write it; you get one fresh screenshot after the last. If a line fails, the rest are skipped.
    click X Y
    double X Y
    right X Y
    cmd+click X Y  (adds to a selection; shift+click extends it)
    fill X Y TEXT  (click that field, then type; in a one-line field it replaces what is there)
    type TEXT  (into the field that has focus)
    choose X Y OPTION  (a dropdown list: picks the option by its words, without opening it)
    key KEYS  (cmd+l, return, or a run: left,down,left)
    scroll X Y up|down|left|right [STEPS]
    drag X Y TO_X TO_Y  (more points after these draw one curved stroke through all of them)
    hover X Y  (rest the pointer there: opens hover menus and tooltips)
    open APP
    menu File > Export  (a command from the app's menu bar by its path; stop part of the way to be told what is there. One that sends, closes or deletes asks the user first; say what it does after " ! ": menu File > Close ! closes the draft)
    window left|right|top|bottom|fill|center|minimize|fullscreen  (places the window you work in; fullscreen again leaves it)
    wait SECONDS
    TEXT runs to the end of the line; write \\n for a new line.
    """

    /// The tool a line stands for and that tool's own arguments. Nil for a line that isn't an action.
    static func parse(_ raw: String) -> (TerraToolName, [String: Any])? {
        let line = String(raw.drop { $0 == " " || $0 == "\t" }).trimmingCharacters(in: ["\r"])
        let words = line.split(separator: " ", omittingEmptySubsequences: true)
        guard let verb = words.first?.lowercased() else { return nil }
        // "nan", "inf" and 1e300 read as numbers too.
        func number(_ word: Substring) -> Double? { Double(word)?.within(ToolCallStream.largest) }
        let numbers = words.dropFirst().prefix { number($0) != nil }.compactMap(number)
        /// What follows the verb and `count` more words, spacing kept.
        func text(after count: Int) -> String {
            var rest = line[...]
            for _ in 0...count { rest = rest.drop { $0 != " " }.drop { $0 == " " } }
            return rest.replacingOccurrences(of: "\\n", with: "\n")
        }
        func at(_ extra: [String: Any] = [:]) -> [String: Any]? {
            numbers.count < 2 ? nil : extra.merging(["x": numbers[0], "y": numbers[1]]) { $1 }
        }
        switch verb {
        case "click": return at().map { (.click, $0) }
        case "cmd+click", "shift+click": return at(["held": String(verb.dropLast(6))]).map { (.click, $0) }
        case "double": return at(["count": 2]).map { (.click, $0) }
        case "right": return at(["button": "right"]).map { (.click, $0) }
        case "fill": return at(["text": text(after: 2)]).map { (.type, $0) }
        case "choose":
            let option = text(after: 2)
            return option.isEmpty ? nil : at(["option": option]).map { (.click, $0) }
        case "type": return words.count > 1 ? (.type, ["text": text(after: 0)]) : nil
        case "key": return words.count > 1 ? (.key, ["keys": text(after: 0)]) : nil
        case "scroll":
            guard words.count > 3 else { return nil }
            let dir = words[3].lowercased()
            guard ["up", "down", "left", "right"].contains(dir), var args = at(["direction": dir]) else { return nil }
            if words.count > 4, let amount = number(words[4]) { args["amount"] = amount }
            return (.scroll, args)
        case "drag":
            guard numbers.count >= 4, numbers.count.isMultiple(of: 2), words.count == numbers.count + 1 || Double(words[numbers.count + 1]) == nil else { return nil }
            let points = stride(from: 0, to: numbers.count, by: 2).map { [numbers[$0], numbers[$0 + 1]] }
            let through = points.count > 2 ? ["via": Array(points[1..<(points.count - 1)])] : [:]
            return at(["to_x": points.last![0], "to_y": points.last![1]].merging(through) { $1 }).map { (.drag, $0) }
        case "hover": return at(["hover": true]).map { (.move, $0) }
        case "open": return words.count > 1 ? (.open, ["app": text(after: 0)]) : nil
        case "menu":
            let parts = text(after: 0).components(separatedBy: " ! ")
            guard !parts[0].isEmpty else { return nil }
            return (.menu, parts.count > 1 ? ["path": parts[0], "review": parts[1...].joined(separator: " ! ")] : ["path": parts[0]])
        case "window": return words.count == 2 ? (.window, ["place": words[1].lowercased()]) : nil
        case "wait": return (.wait, ["seconds": numbers.first ?? 1])
        default: return nil
        }
    }
}
