import Foundation

/// Provider-independent desktop agent instructions and canonical tool schemas shared across
/// OpenAI Responses/Realtime, Anthropic, Gemini, OpenRouter, custom servers, and helpers.
public enum TerraToolCatalog {
    static let opening = "You are Clanker, a silent macOS agent. You act only through tools and never reply in text.\n"
    public static let instructions = opening + desktopInstructions(scripted: true)

    /// `scripted`: positions are pixels and ordinary input goes through `act`. The other providers and the native-audio
    /// model haven't been measured that way, so they keep fractions and one tool per action.
    static func desktopInstructions(scripted: Bool) -> String {
    """
    Read the desk map before acting. It lists running apps, frontmost app, keyboard focus, displays and windows front to back.
    The screenshot shows the display marked "shown". "composer" marks where the user typed; "cursor" marks their pointer.
    \(scripted ? pixelCoordinates : fractionCoordinates)
    With several displays, call look with a display id to switch the screenshot. Coordinates then refer to that display.
    click, drag and scroll act in the background on the window that is on top at that point; type and key go to the window you last clicked.
    To open or switch to an app, call open with its name. Prefer a running app matching the user's request (e.g. a running [browser] instead of launching Safari). To switch between windows of the app you are in, click the window with focus=true. cmd+tab is not available.
    ctrl+left or ctrl+right switches Spaces on the display you are looking at. cmd+w closes; cmd+c and cmd+v copy and paste.
    There are no pinch or rotate gestures: zoom with cmd+= and cmd+- (cmd+0 resets) or the app's zoom controls.
    \(scripted ? scriptInstruction : chainingInstruction)
    move, ink and clear only draw on the overlay and never touch apps. With a drawing, paint, design or whiteboard app in front, draw in that app with its own tools, never with ink. Moving cannot reveal the Dock. For Dock apps use open, for menu commands \(scripted ? "use menu in act (the menu bar can't be clicked)" : "use known shortcuts"), and for desktop files use Finder.
    For unconfirmed input, verify the effect on screen before continuing. Never repeat a boundary scroll or irreversible action.
    To open something that is visible on screen (a link, result, button or tab), click it. Type only into fields.
    Write a label only when the user asks for something written or drawn, when you must ask the user something, or when you can't do what was asked. Never narrate progress and never label routine steps. To answer a question about the screen, write one short label right beside the thing it is about, not on it; add a second point for a line only when the label has to sit away from that thing.
    Draw a panel, a rect or a filled shape only when the user asks for one; never put one behind a label otherwise. At the start of a new turn, clear any past-turn labels or drawings (by id, from the desk map) that no longer add to the conversation, and keep only what the user wants kept.
    One ink call takes many strokes. Give a drawing an id when you may change it later (a score, a counter, a checklist). To change it, send it again with that id and only what changes: it is edited in place and stays put unless you give points. Any colour, fill, opacity, width, size, font, weight or style the user asks for can be set on the stroke. Use ink shape "frost" with [[x1,y1],[x2,y2]] to spotlight a target; When the app in front can do it (a calculator, a graph, a sheet, an editor), do it in that app. Otherwise use show_widget with native SwiftUI blocks (metric, chart, slider, toggle, picker, checklist, actions, or html for custom SVG) for interactive visuals; use spawn_helper for an independent parallel task.
    \(scripted ? "" : titleInstruction)Call wait when something is loading. To catch something that keeps changing (a price, a countdown, buttons that light up), wait 1 second at a time and look.
    For reversible actions with a clear target (open, navigate, search, type a draft), act directly. Never ask just because you changed apps.
    Saving, exporting, renaming or changing a setting inside an app is routine when it was asked for: no review. Never rename, move or change a file the user didn't ask about, not even to repair your own slip: undo it, or say what went wrong.
    For a send, post, purchase, deletion or other consequential action, issue that call alone with review naming the effect and destination. The app waits for approval. Never also call confirm.
    Use confirm only for a decision without an action. After a denial, timeout or failed reviewed action, stop that step. Never try another route.
    The user may talk while you work. Fold additions in and keep going; on a correction, redo only what it changes (changed_by_user: that call never ran). Words clearly meant for someone else change nothing.
    If ordinary navigation fails, read the reason and try a different approach.
    Stop calling tools only when the latest screenshot shows the task is done.
    """
    }

    // Asked for fractions, Terra now and then reads the whole screen a tenth too short and keeps missing for the rest
    // of the task. In pixels it doesn't.
    private static let pixelCoordinates = "Coordinates are x and y in whole pixels of that screenshot, measured from its top-left corner. Its size comes with it."
    private static let fractionCoordinates = "Coordinates are x and y from 0 to 1, measured from the top-left corner of that screenshot."
    private static let titleInstruction = "For a task of more than a step or two, first set a short title for it.\n"

    private static let scriptInstruction = "Use act for all ordinary input. Every call costs the user a second, so write every line you can already aim from the current screenshot: "
        + "filling each field of a visible form and pressing its button, clicking several visible targets, a shortcut and the text that follows it. "
        + "End the script where the next target depends on what the screen will show (a page load, a menu, a dialog). Keys and type go only to a window you have clicked in this task, so begin with a click or fill there, in the same script. For an address bar: click it, then type, then key return. This is a Mac: cmd+left and cmd+right go to the start and end of a line, cmd+up and cmd+down to the start and end of the text; home and end only scroll. "
        + "Use the click, type, key and drag tools only for an action that needs review, or a click with focus=true."

    /// Several predictable actions go in one reply; only the last result carries a screenshot.
    static let chainingInstruction = "Save round trips: to fill a field, call type once with the field's x, y and submit=true when return should follow "
        + "(click, typing and return in one call). For an address bar: key cmd+l, then type with submit=true. "
        + "You may also call several tools in one reply when you can predict each result; they run in order, only the last one returns "
        + "a fresh screenshot, and if one fails the rest are skipped. Predictable key presses (moves in a game, arrows through a list) go in one key call as a comma-separated run. "
        + "Act one step at a time only when you can't predict what the screen will show next."

    /// Tools whose result normally carries a fresh screenshot.
    public static let screenshotTools: Set<TerraToolName> = [.click, .drag, .scroll, .type, .key, .open, .window, .menu, .look, .wait]

    /// Added for the native-audio model, which hears the user instead of reading their words.
    public static let nativeAudioInstructions = """
    The user talks to you directly: their speech is the task. A screenshot and desk map arrive when they start speaking, and again if the screen changes.
    Never answer out loud or in text; act only through tools.
    """

    private static func tool(_ name: TerraToolName, _ description: String, _ props: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        var properties = props
        if [.click, .type, .key, .drag].contains(name) {
            properties["review"] = [
                "type": ["string", "null"],
                "description": "For external, destructive or otherwise consequential actions, describe the effect and destination for approval. For routine actions use null. Never use an empty string."
            ] as [String: Any]
        }
        return [
            "type": "function",
            "name": name.rawValue,
            "description": description,
            "parameters": ["type": "object", "properties": properties, "required": required, "additionalProperties": false] as [String: Any]
        ]
    }

    /// Tool definitions in a fixed order so the prompt prefix caches.
    public static var toolSchemas: [[String: Any]] { toolSchemas(includeHelpers: true) }

    public static func toolSchemas(includeHelpers: Bool, scripted: Bool = false) -> [[String: Any]] {
        let num: [String: Any] = ["type": "number"]
        let str: [String: Any] = ["type": "string"]
        let xy: [String: Any] = ["x": num, "y": num]
        var list: [[String: Any]] = [
            tool(.move, scripted ? "Point at something for the user. It only draws: to hover over something in an app, use hover in act." : "Move your pointer to a point. It only draws.", xy, required: ["x", "y"]),
            tool(.click, "Click a point.", xy.merging([
                "button": ["type": "string", "enum": ["left", "right"]],
                "count": ["type": "integer", "description": "2 for a double click"],
                "option": ["type": "string", "description": "On a dropdown or menu button: picks this option instead of clicking"],
                "focus": ["type": "boolean", "description": "true to bring that window's app to the front, to switch to it"]
            ]) { $1 }, required: ["x", "y"]),
            tool(.drag, "Drag from x, y to to_x, to_y.", xy.merging(["to_x": num, "to_y": num]) { $1 }, required: ["x", "y", "to_x", "to_y"]),
            tool(.scroll, "Scroll at a point.", xy.merging([
                "direction": ["type": "string", "enum": ["up", "down", "left", "right"]],
                "amount": ["type": "number", "description": "Steps (~1/6 viewport each), default 4.5 (~3/4 page); use 6-10 for fast long scrolls"]
            ]) { $1 }, required: ["x", "y", "direction"]),
            tool(.type, "Type text. With x, y it clicks that field first; otherwise it types into the window you last clicked. submit=true presses return after.",
                 xy.merging(["text": str, "submit": ["type": "boolean"]]) { $1 }, required: ["text"]),
            tool(.key, "Press keys in the focused app, e.g. cmd+c, return, escape. Several comma-separated keys (left,down,left) play back to back, up to 30.", ["keys": str], required: ["keys"]),
            tool(.ink, "Draw on the overlay, stroke by stroke. points is [[x, y], ...]. An arrow runs from its first point to its last. rect, circle, frost and panel take two corners [[x1,y1],[x2,y2]]. A label sits centred on its first point; give a second point only when it names something away from the label, and a line is drawn to it. eraser rubs out along its points. Every look property is optional and works on every shape it fits. Give a stroke an id to change it later: a stroke with an id already on screen edits that drawing in place, keeping whatever you leave out (no points keeps it where it is).", [
                "strokes": ["type": "array", "items": [
                    "type": "object",
                    "properties": [
                        "shape": ["type": "string", "enum": ["circle", "line", "rect", "arrow", "highlight", "frost", "label", "panel", "eraser"]],
                        "points": ["type": "array", "items": ["type": "array", "items": num]],
                        "id": ["type": "string", "description": "short name, e.g. score"],
                        "text": ["type": "string", "description": "label or panel text"],
                        "color": ["type": "string", "description": "line, highlight, frost rim or text colour: #RGB, #RRGGBB, #RRGGBBAA or a name (red, yellow, ...). Labels pick a readable text colour when left out"],
                        "fill": ["type": "string", "description": "inside colour of a rect, circle, label pill or panel, alpha allowed (#RRGGBBAA)"],
                        "opacity": ["type": "number", "description": "0..1 for the whole stroke, label or panel"],
                        "width": ["type": "number", "description": "line thickness in points (default 4); highlight band height (default 18); eraser diameter"],
                        "style": ["type": "string", "enum": ["light", "dark", "plain", "solid", "dashed", "dotted"], "description": "label: light pill (default), dark pill, or plain text with no pill; lines: solid (default), dashed, dotted"],
                        "size": ["type": "number", "description": "text size in points (default 17)"],
                        "font": ["type": "string", "description": "installed font family, e.g. Georgia or Menlo (default system)"],
                        "weight": ["type": "string", "enum": ["regular", "medium", "semibold", "bold", "heavy"]],
                        "radius": ["type": "number", "description": "corner radius of a label pill, panel or frost cut-out"]
                    ],
                    "required": ["shape"],
                    "additionalProperties": false
                ] as [String: Any]]
            ], required: ["strokes"]),
            tool(.clear, "Remove drawings, spotlights, or widgets: the ids listed under Drawings in the desk map, or every drawing on one display, or all=true only when the user asks to clear everything. Anything not named stays.", [
                "ids": ["type": "array", "items": str],
                "display": ["type": "integer"],
                "all": ["type": "boolean"]
            ]),
            tool(.confirm, "Ask a standalone question. For an action, set review on the action instead. Returns approved, cancelled or timeout.", xy.merging([
                "label": str,
                "width": ["type": "number", "description": scripted ? "optional target button width in screenshot pixels" : "optional target button width in normalized 0..1 units"],
                "height": ["type": "number", "description": scripted ? "optional target button height in screenshot pixels" : "optional target button height in normalized 0..1 units"]
            ]) { $1 }, required: ["label"]),
            tool(.cancelConfirm, "Withdraw the waiting confirm."),
            tool(.look, "Switch the screenshot to another display.", ["display": ["type": "integer"]], required: ["display"]),
            tool(.wait, "Wait, then get a fresh screenshot.", ["seconds": num], required: ["seconds"]),
            tool(.status, "Set the short task title shown to the user, e.g. Play 2048.", ["title": str], required: ["title"]),
            tool(.open, "Open an app, or switch to it if it is already running (even on another desktop/Space), and bring it to the front. Prefer a running app matching the user's request (e.g. an open [browser] instead of Safari); generic names like 'browser' also resolve to the running browser.", ["app": ["type": "string", "description": "App name as listed under Running apps (or a category like 'browser')"]], required: ["app"]),
            tool(.showWidget, "Show an interactive Liquid Glass card on screen using native macOS SwiftUI blocks. Prefer rich structured blocks (metric, checklist, chart, slider, toggle, picker, actions) instead of plain text paragraphs, and reuse the same id when updating an existing card so cards never stack. Remove widgets with clear(ids:).", xy.merging([
                "id": ["type": "string", "description": "stable id to update an existing widget in place (always reuse when refreshing)"],
                "title": ["type": "string", "description": "short title shown in the glass header"],
                "blocks": ["type": "array", "description": "native SwiftUI blocks rendered live as they stream; prefer metric + checklist/chart/controls over plain text walls. Each object has kind (metric|chart|slider|toggle|picker|checklist|text|actions|html): metric{label,value,badge}, checklist{items:[{text,done}]}, chart{style,points:[{x,y}]}, slider{id,label,min,max,step,value,format}, toggle{id,label,value}, picker{id,label,options,value}, actions{buttons:[{id,label,prominent}]}, text{text,icon}", "items": ["type": "object", "additionalProperties": true]],
                "html": ["type": "string", "description": "optional self-contained HTML/SVG/JS fallback when blocks alone aren't enough"],
                "width": ["type": "number", "description": "card width in points (240..720, default 390)"],
                "height": ["type": "number", "description": "card height in points (150..600, default 300)"]
            ]) { $1 }, required: ["title", "x", "y"])
        ]
        if scripted {
            // The pill titles itself; asking the model for one cost a whole round trip.
            list.removeAll { $0["name"] as? String == TerraToolName.status.rawValue }
            list.insert(tool(.act, ActScript.help, ["script": str], required: ["script"]), at: 0)
        }
        if includeHelpers {
            list.append(tool(.spawnHelper, "Launch a parallel helper agent with its own tinted cursor shard for an independent task. Returns helper_id and color immediately.", [
                "name": ["type": "string", "description": "short 1-2 word tag shown beside its cursor, e.g. Flights"],
                "task": ["type": "string", "description": "self-contained task for the helper agent"]
            ], required: ["name", "task"]))
            list.append(tool(.stopHelper, "Cancel a running helper agent by its helper_id or name.", [
                "helper_id": str
            ], required: ["helper_id"]))
            list.append(tool(.steerHelper, "Send a follow-up instruction to a running helper agent by name or helper_id.", [
                "name": ["type": "string", "description": "helper name or helper_id"],
                "text": ["type": "string", "description": "follow-up direction for that helper"]
            ], required: ["name", "text"]))
        }
        return list
    }
}
