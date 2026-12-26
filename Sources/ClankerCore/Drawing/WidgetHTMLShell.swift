import Foundation

/// Wraps optional custom HTML/SVG/JS blocks in a strict-CSP, zero-network document styled to match
/// Clanker's Liquid Glass design system.
public enum WidgetHTMLShell {
    public static let contentSecurityPolicy =
        "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; font-src -apple-system;"

    private static let stripRegexes: [NSRegularExpression] = [
        #"(?is)<iframe\b[^>]*>.*?</iframe>"#,
        #"(?is)<iframe\b[^>]*>"#,
        #"(?is)<object\b[^>]*>.*?</object>"#,
        #"(?is)<object\b[^>]*>"#,
        #"(?is)<embed\b[^>]*>"#,
        #"(?is)<script\b[^>]*\bsrc\s*=[^>]*>.*?</script\s*>"#,
        #"(?is)<script\b[^>]*\bsrc\s*=[^>]*>"#,
        #"(?is)<link\b[^>]*\bhref\s*=\s*['\"]?(?:https?:)?//[^>]*>"#
    ].compactMap { try? NSRegularExpression(pattern: $0) }

    private static let styleRegex = try? NSRegularExpression(pattern: #"(?is)<style\b[^>]*>.*?</style>"#)

    private static func isValidHexAccent(_ value: String) -> Bool {
        guard (value.count == 7 || value.count == 9), value.first == "#" else { return false }
        return value.dropFirst().allSatisfy { ch in
            ("0"..."9").contains(ch) || ("a"..."f").contains(ch) || ("A"..."F").contains(ch)
        }
    }

    public static func sanitize(_ raw: String) -> String {
        var html = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for _ in 0..<4 {
            let before = html
            for regex in stripRegexes {
                let range = NSRange(html.startIndex..<html.endIndex, in: html)
                html = regex.stringByReplacingMatches(in: html, range: range, withTemplate: "")
            }
            if html == before { break }
        }
        return html
    }

    public static func wrap(html rawHTML: String, title: String, accentHex: String = AgentColor.cobalt.hex) -> String {
        let bodyContent = extractBody(from: sanitize(rawHTML))
        let safeAccent = isValidHexAccent(accentHex) ? accentHex : "#2B6AF5"
        let escapedTitle = title
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
        return """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1.0">
        <meta http-equiv="Content-Security-Policy" content="\(contentSecurityPolicy)">
        <title>\(escapedTitle)</title>
        <style>
          :root {
            color-scheme: light dark;
            --cl-accent: \(safeAccent);
            --cl-ink: rgba(15, 20, 30, 0.92);
            --cl-muted: rgba(15, 20, 30, 0.56);
            --cl-surface: rgba(255, 255, 255, 0.52);
            --cl-surface-strong: rgba(255, 255, 255, 0.78);
            --cl-border: rgba(15, 23, 42, 0.11);
            --cl-track: rgba(15, 23, 42, 0.12);
            --cl-radius: 12px;
            --cl-font: -apple-system, BlinkMacSystemFont, "SF Pro Text", "SF Pro Display", system-ui, sans-serif;
            --cl-mono: ui-monospace, "SF Mono", Menlo, monospace;
          }
          @media (prefers-color-scheme: dark) {
            :root {
              --cl-ink: rgba(248, 250, 252, 0.94);
              --cl-muted: rgba(226, 232, 240, 0.62);
              --cl-surface: rgba(255, 255, 255, 0.08);
              --cl-surface-strong: rgba(255, 255, 255, 0.14);
              --cl-border: rgba(255, 255, 255, 0.16);
              --cl-track: rgba(255, 255, 255, 0.18);
            }
          }
          * { box-sizing: border-box; }
          html, body {
            margin: 0;
            padding: 0;
            width: 100%;
            height: 100%;
            background: transparent;
            color: var(--cl-ink);
            font-family: var(--cl-font);
            font-size: 13.5px;
            line-height: 1.45;
            -webkit-font-smoothing: antialiased;
            font-variant-numeric: tabular-nums;
            overflow: auto;
          }
          body { padding: 10px 12px; }
          svg { max-width: 100%; height: auto; display: block; }
        </style>
        </head>
        <body>
        \(bodyContent)
        </body>
        </html>
        """
    }

    private static func extractBody(from html: String) -> String {
        guard html.range(of: "<html", options: .caseInsensitive) != nil,
              let bodyOpen = html.range(of: #"<body\b[^>]*>"#, options: [.regularExpression, .caseInsensitive]),
              let bodyClose = html.range(of: "</body>", options: [.caseInsensitive, .backwards]),
              bodyOpen.upperBound <= bodyClose.lowerBound
        else { return html }
        var styles = ""
        if let regex = styleRegex {
            let headRange = NSRange(html.startIndex..<bodyOpen.lowerBound, in: html)
            for m in regex.matches(in: html, range: headRange) {
                if let r = Range(m.range, in: html) { styles += String(html[r]) + "\n" }
            }
        }
        return styles + String(html[bodyOpen.upperBound..<bodyClose.lowerBound])
    }
}
