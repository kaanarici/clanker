import Foundation
import ImageIO

/// Mean luma per cell of a screenshot: enough to tell a changed screen from an unchanged one. Cells are
/// about 10 px on a 1280 px capture, so one typed character shows.
public struct LumaGrid: Equatable, Sendable {
    static let columns = 128, rows = 80
    /// The menu bar's clock and status icons change on their own, so its rows (up to 40 pt) never count.
    static let skippedRows = 3
    let cells: [UInt8]

    public init?(jpeg: Data?) {
        guard let jpeg, let src = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(src, 0, nil),
              let ctx = CGContext(data: nil, width: Self.columns, height: Self.rows, bitsPerComponent: 8, bytesPerRow: Self.columns,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
        else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: Self.columns, height: Self.rows))
        guard let data = ctx.data else { return nil }
        cells = Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt8.self), count: Self.columns * Self.rows))
    }

    /// Compare the visible part of the reviewed window. Activity in another app outside
    /// the window should not invalidate the decision. Round out to include edge cells.
    func matches(_ other: LumaGrid, inside window: CGRect, on display: CGRect) -> Bool {
        changedCells(other, inside: window, on: display) == 0
    }

    /// How many cells of the window look different; nil when none of it is on this display.
    func changedCells(_ other: LumaGrid, inside window: CGRect, on display: CGRect) -> Int? {
        changes(to: other, inside: window, on: display)?.count
    }

    /// Whether every change since then is where the window is moving by itself, like a video, or right beside it.
    func moved(to last: LumaGrid, onlyIn moving: Set<Int>, inside window: CGRect, on display: CGRect) -> Bool {
        changes(to: last, inside: window, on: display)?.allSatisfy { i in
            (-2...2).contains { row in (-2...2).contains { moving.contains(i + row * Self.columns + $0) } }
        } == true
    }

    /// The cells of the window that look different.
    func changes(to other: LumaGrid, inside window: CGRect, on display: CGRect) -> Set<Int>? {
        let area = window.intersection(display)
        guard !area.isEmpty else { return nil }
        let sx = CGFloat(Self.columns) / display.width, sy = CGFloat(Self.rows) / display.height
        let left = max(0, Int(floor((area.minX - display.minX) * sx)))
        let right = min(Self.columns, Int(ceil((area.maxX - display.minX) * sx)))
        let top = max(0, Int(floor((area.minY - display.minY) * sy)))
        let bottom = min(Self.rows, Int(ceil((area.maxY - display.minY) * sy)))
        var changed = Set<Int>()
        for row in top..<bottom {
            for column in left..<right {
                let i = row * Self.columns + column
                if abs(Int(cells[i]) - Int(other.cells[i])) > 12 { changed.insert(i) }
            }
        }
        return changed
    }

    /// How much of the window looks different, 0 to 1.
    func changedShare(_ other: LumaGrid, inside window: CGRect, on display: CGRect) -> Double {
        let area = window.intersection(display)
        guard !area.isEmpty else { return 1 }
        let columns = Int((area.minX - display.minX) / display.width * CGFloat(Self.columns))..<Int((area.maxX - display.minX) / display.width * CGFloat(Self.columns))
        let rows = Int((area.minY - display.minY) / display.height * CGFloat(Self.rows))..<Int((area.maxY - display.minY) / display.height * CGFloat(Self.rows))
        guard !columns.isEmpty, !rows.isEmpty else { return 1 }
        let changed = rows.reduce(0) { n, r in
            n + columns.filter { abs(Int(cells[r * Self.columns + $0]) - Int(other.cells[r * Self.columns + $0])) > 12 }.count
        }
        return Double(changed) / Double(columns.count * rows.count)
    }

    /// Whether what surrounds `point` (0 to 1) still looks the same: about 50 by 30 px, a button's worth.
    func matches(_ other: LumaGrid, around point: CGPoint) -> Bool {
        // A display that is gone has no size, and a point on it no place.
        guard let x = point.x.within(100), let y = point.y.within(100) else { return false }
        let column = Int(x * CGFloat(Self.columns)), row = Int(y * CGFloat(Self.rows))
        for r in min(Self.rows - 1, max(0, row - 1))...min(Self.rows - 1, max(0, row + 1)) {
            for c in min(Self.columns - 1, max(0, column - 2))...min(Self.columns - 1, max(0, column + 2)) {
                if abs(Int(cells[r * Self.columns + c]) - Int(other.cells[r * Self.columns + c])) > 12 { return false }
            }
        }
        return true
    }

    /// Whether any cell below the menu bar moved by more than `threshold` levels. JPEG noise stays under it;
    /// a typed character, a highlight or a new page don't. A blinking caret can cross it, which only ever
    /// reports a change that didn't happen, never hides one that did.
    public func differs(from other: LumaGrid?, threshold: Int = 12) -> Bool {
        guard let other else { return true }
        return (Self.skippedRows * Self.columns..<cells.count).contains { abs(Int(cells[$0]) - Int(other.cells[$0])) > threshold }
    }
}

/// Recent steps and the screens they led to. A step that lands on the same screen again is called out;
/// after the third time it is refused instead of retried, until the screen or the instruction changes.
struct ActionLoopGuard {
    static let limit = 3
    private var revision: UInt64 = 0
    private var recent: [(step: String, screen: LumaGrid)] = []
    private var pending: [String] = []

    /// An action whose reply continues: it counts as part of the step that ends with the screenshot.
    mutating func add(_ step: String) { pending.append(step) }

    /// Records a step that ended on `screen`; returns how many times it has now led to this screen.
    mutating func record(_ step: String, screen: LumaGrid?, revision: UInt64) -> Int {
        if revision != self.revision { self.revision = revision; recent = [] }
        let step = (pending + [step]).joined(separator: " > ")
        pending = []
        guard let screen else { return 1 }
        let n = 1 + recent.filter { $0.step == step && !$0.screen.differs(from: screen) }.count
        recent = (recent + [(step, screen)]).suffix(8)
        return n
    }

    /// Whether `step` already led from this screen to this same screen `limit` times.
    func isLoop(_ step: String, on screen: LumaGrid?, revision: UInt64) -> Bool {
        guard revision == self.revision, pending.isEmpty, let screen else { return false }
        return recent.filter { $0.step == step && !$0.screen.differs(from: screen) }.count >= Self.limit
    }
}
