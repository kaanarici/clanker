import AppKit
import SwiftUI

struct RGB: Hashable {
    let r, g, b: Int
    var hex: String { String(format: "%02X%02X%02X", r, g, b) }
    var luminance: Double {
        func lin(_ v: Int) -> Double { let c = Double(v) / 255; return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }
    func contrast(_ o: RGB) -> Double { let a = luminance, b = o.luminance; return (max(a, b) + 0.05) / (min(a, b) + 0.05) }
    func differs(_ o: RGB) -> Bool { max(abs(r - o.r), abs(g - o.g), abs(b - o.b)) > 10 }
}

struct InkRun { let rect: CGRect; let fill: RGB; let ink: RGB; let ratio: Double; let isMark: Bool }

/// Finds runs of ink in `region` (points) from pixels alone: rows that differ from the region's
/// commonest colour form lines; within a line, columns split at gaps over 7 pt. For each run the fill
/// is the commonest colour in its box (the card, or a button's own fill) and the ink is the commonest
/// colour among its pixels within 85% of the strongest contrast there: the solid core of the glyphs.
func inkRuns(_ source: NSBitmapImageRep, points: CGFloat, region: CGRect, ignoring skip: CGRect = .null) -> [InkRun] {
    let rep = source.converting(to: .sRGB, renderingIntent: .default)!
    let s = CGFloat(rep.pixelsWide) / points
    let x0 = Int(region.minX * s), x1 = Int(region.maxX * s), y0 = Int(region.minY * s), y1 = min(rep.pixelsHigh, Int(region.maxY * s))
    let hole = CGRect(x: skip.minX * s, y: skip.minY * s, width: skip.width * s, height: skip.height * s)
    func at(_ x: Int, _ y: Int) -> RGB { var p = [Int](repeating: 0, count: 4); rep.getPixel(&p, atX: x, y: y); return RGB(r: p[0], g: p[1], b: p[2]) }
    func mode(_ xs: Range<Int>, _ ys: Range<Int>) -> RGB {
        var counts: [RGB: Int] = [:]
        for y in ys { for x in xs { counts[at(x, y), default: 0] += 1 } }
        return counts.max { $0.value < $1.value }!.key
    }
    guard x1 > x0, y1 > y0 else { return [] }
    let base = mode(x0..<x1, y0..<y1)
    func inked(_ x: Int, _ y: Int) -> Bool { !hole.contains(CGPoint(x: x, y: y)) && at(x, y).differs(base) }
    var lines: [Range<Int>] = [], start: Int?
    for y in y0...y1 {
        let inked = y < y1 && (x0..<x1).contains { inked($0, y) }
        if inked, start == nil { start = y }
        if !inked, let s0 = start { lines.append(s0..<y); start = nil }
    }
    let gap = Int(7 * s)
    var runs: [InkRun] = []
    for line in lines {
        let cols = (x0..<x1).filter { x in line.contains { inked(x, $0) } }
        var groups: [[Int]] = []
        for x in cols { if let last = groups.last?.last, x - last <= gap { groups[groups.count - 1].append(x) } else { groups.append([x]) } }
        for g in groups {
            let xs = g.first!..<(g.last! + 1)
            let fill = mode(xs, line)
            var best = 1.0, pixels: [(RGB, Double)] = []
            for y in line { for x in xs { let c = at(x, y); let k = c.contrast(fill); pixels.append((c, k)); best = max(best, k) } }
            var counts: [RGB: Int] = [:]
            for (c, k) in pixels where c.differs(fill) && k >= 1 + (best - 1) * 0.85 { counts[c, default: 0] += 1 }
            guard let ink = counts.max(by: { $0.value < $1.value })?.key else { continue }
            let rect = CGRect(x: CGFloat(xs.lowerBound) / s, y: CGFloat(line.lowerBound) / s, width: CGFloat(xs.count) / s, height: CGFloat(line.count) / s)
            // Specks under 2 pt are antialiasing at a fill's edge, not marks anyone reads.
            if rect.width < 2 || rect.height < 2 { continue }
            runs.append(InkRun(rect: rect, fill: fill, ink: ink, ratio: ink.contrast(fill), isMark: rect.width <= 18 && rect.height <= 18))
        }
    }
    return runs
}

/// Draws each measured run's box and number straight into a copy of the render, at the bitmap's own scale.
func annotate(_ url: URL, runs: [InkRun], points: CGFloat, to dest: URL) {
    guard let src = NSBitmapImageRep(data: (try? Data(contentsOf: url)) ?? Data()) else { return }
    let w = src.pixelsWide, h = src.pixelsHigh, s = CGFloat(w) / points
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let all = CGRect(x: 0, y: 0, width: w, height: h)
    NSColor.white.setFill(); all.fill()
    src.draw(in: all, from: .zero, operation: .sourceOver, fraction: 0.35, respectFlipped: false, hints: nil)
    for (i, r) in runs.enumerated() {
        let box = CGRect(x: r.rect.minX * s, y: CGFloat(h) - r.rect.maxY * s, width: r.rect.width * s, height: r.rect.height * s)
        (r.ratio < (r.isMark ? 3 : 4.5) ? NSColor.systemRed : NSColor(srgbRed: 0, green: 0.55, blue: 0.2, alpha: 1)).setStroke()
        let path = NSBezierPath(rect: box.insetBy(dx: 0.5, dy: 0.5)); path.lineWidth = 1.5; path.stroke()
        let tag = "\(i + 1)" as NSString
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 9 * s), .foregroundColor: NSColor.white,
                                                    .backgroundColor: NSColor(srgbRed: 0, green: 0.4, blue: 0.15, alpha: 1)]
        tag.draw(at: CGPoint(x: box.maxX + 1, y: box.maxY - 11 * s), withAttributes: attrs)
    }
    NSGraphicsContext.restoreGraphicsState()
    try? rep.representation(using: .png, properties: [:])?.write(to: dest)
}

/// One row per state: the clean render, the same render with every measured run boxed and numbered, and the readings.
struct LegibilitySheet: View {
    let rows: [(String, URL, URL, [InkRun])]
    let dark: Bool
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(rows, id: \.0) { name, url, marked, runs in
                HStack(alignment: .top, spacing: 12) {
                    Image(nsImage: NSImage(contentsOf: url)!).resizable().frame(width: 400, height: 240)
                    Image(nsImage: NSImage(contentsOf: marked)!).resizable().frame(width: 400, height: 240)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("\(name) · \(dark ? "dark" : "light")").font(.system(size: 12, weight: .semibold))
                        ForEach(Array(runs.enumerated()), id: \.0) { i, r in
                            Text(String(format: "%2d  %5.2f:1  #%@ on #%@%@", i + 1, r.ratio, r.ink.hex, r.fill.hex, r.isMark ? "  mark" : ""))
                                .font(.system(size: 11).monospaced())
                                .foregroundStyle(r.ratio < (r.isMark ? 3 : 4.5) ? Color.red : Color.primary)
                        }
                    }
                    .frame(width: 400, alignment: .leading)
                }
                .frame(height: 240)
            }
        }
        .padding(10)
    }
}
