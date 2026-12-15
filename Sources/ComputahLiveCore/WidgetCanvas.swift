import CoreGraphics
import Foundation

// MARK: - Frost Spotlight State

/// An inverse spotlight: the rest of the display frosts over while a crystal-clear window
/// irises onto `targetRectCG` with a luminous glass rim.
public struct FrostSpotlightState: Equatable, Identifiable, Sendable {
    public let id: String
    public var targetRectCG: CGRect
    public var createdAtSec: Double
    public var isCancelled: Bool
    public var cancelFade: CGFloat
    public var ownerID: String?
    public var accentColor: AgentColor

    public init(
        id: String,
        targetRectCG: CGRect,
        createdAtSec: Double,
        isCancelled: Bool = false,
        cancelFade: CGFloat = 1.0,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt
    ) {
        self.id = id
        self.targetRectCG = targetRectCG
        self.createdAtSec = createdAtSec
        self.isCancelled = isCancelled
        self.cancelFade = cancelFade
        self.ownerID = ownerID
        self.accentColor = accentColor
    }

    /// Cubic ease-out iris progress (0 = full screen, 1 = focused around targetRectCG).
    public func irisProgress(at nowSec: Double, reduceMotion: Bool = false) -> Double {
        if reduceMotion { return Double(cancelFade) }
        let t = min(1, max(0, (nowSec - createdAtSec) / 0.38))
        let eased = 1 - pow(1 - t, 3)
        return eased * Double(cancelFade)
    }
}

// MARK: - Interactive On-Screen Glass Widget State

public enum WidgetPhase: String, Codable, Equatable, Sendable {
    /// Streaming arguments from the model: shows a frosted Liquid Glass shimmer card, never raw HTML.
    case building
    /// HTML is complete and rendered in the sandboxed Liquid Glass webview.
    case ready
    /// Fading out cleanly before panel teardown.
    case dismissing
}

public struct OverlayWidgetState: Equatable, Identifiable, Sendable {
    public let id: String
    public var title: String
    public var html: String
    public var anchorCG: CGPoint
    public var size: CGSize
    public var phase: WidgetPhase
    public var createdAtSec: Double
    public var readyAtSec: Double?
    public var ownerID: String?
    public var accentColor: AgentColor

    public static let minSize = CGSize(width: 240, height: 150)
    public static let maxSize = CGSize(width: 720, height: 580)
    public static let defaultSize = CGSize(width: 380, height: 280)

    public init(
        id: String,
        title: String,
        html: String = "",
        anchorCG: CGPoint,
        size: CGSize = OverlayWidgetState.defaultSize,
        phase: WidgetPhase = .building,
        createdAtSec: Double = LiveClock.monotonicSeconds(),
        readyAtSec: Double? = nil,
        ownerID: String? = nil,
        accentColor: AgentColor = .cobalt
    ) {
        self.id = id
        self.title = title
        self.html = html
        self.anchorCG = anchorCG
        self.size = Self.clampedSize(size)
        self.phase = phase
        self.createdAtSec = createdAtSec
        self.readyAtSec = readyAtSec
        self.ownerID = ownerID
        self.accentColor = accentColor
    }

    public static func clampedSize(_ raw: CGSize) -> CGSize {
        CGSize(
            width: min(maxSize.width, max(minSize.width, raw.width.isFinite ? raw.width : defaultSize.width)),
            height: min(maxSize.height, max(minSize.height, raw.height.isFinite ? raw.height : defaultSize.height))
        )
    }
}

// MARK: - Sandboxed Liquid Glass HTML Shell

/// Wraps model-authored HTML/CSS/SVG/JS in a strict-CSP, zero-network document styled to match
/// Computah Live's Liquid Glass design system (SF Pro typography, native sliders, glass controls,
/// automatic light/dark appearance, and a `window.computah.send(payload)` bridge).
public enum WidgetHTMLShell {
    public static let contentSecurityPolicy =
        "default-src 'none'; style-src 'unsafe-inline'; script-src 'unsafe-inline'; img-src data:; font-src -apple-system;"

    /// Removes external resource loaders (`<script src>`, `<link href>`, `<iframe>`) while keeping
    /// inline styles, scripts, SVGs, canvases, and interactive controls intact.
    public static func sanitize(_ raw: String) -> String {
        var html = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"(?is)<iframe\b[^>]*>.*?</iframe>"#,
            #"(?is)<iframe\b[^>]*/>"#,
            #"(?is)<object\b[^>]*>.*?</object>"#,
            #"(?is)<embed\b[^>]*>"#,
            #"(?is)<script\b[^>]*\bsrc\s*=[^>]*>.*?</script>"#,
            #"(?is)<link\b[^>]*\bhref\s*=\s*['\"]?https?://[^>]*>"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern) {
                let range = NSRange(html.startIndex..<html.endIndex, in: html)
                html = regex.stringByReplacingMatches(in: html, range: range, withTemplate: "")
            }
        }
        return html
    }

    /// Produces a complete, self-contained HTML document ready for a transparent `WKWebView`.
    public static func wrap(html rawHTML: String, title: String, accentHex: String = AgentColor.cobalt.hex) -> String {
        let bodyContent = extractBody(from: sanitize(rawHTML))
        let safeAccent = accentHex.hasPrefix("#") ? accentHex : "#2B6AF5"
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
          body { padding: 14px 16px 16px; }
          h1, h2, h3 { margin: 0 0 8px; font-weight: 600; letter-spacing: -0.02em; }
          h1 { font-size: 18px; }
          h2 { font-size: 15px; }
          h3 { font-size: 13.5px; }
          p { margin: 0 0 10px; color: var(--cl-muted); }
          .card {
            background: var(--cl-surface);
            border: 1px solid var(--cl-border);
            border-radius: var(--cl-radius);
            padding: 12px;
          }
          button {
            appearance: none;
            font: inherit;
            font-weight: 500;
            color: var(--cl-ink);
            background: var(--cl-surface-strong);
            border: 1px solid var(--cl-border);
            border-radius: 999px;
            padding: 6px 13px;
            cursor: pointer;
            transition: transform 0.12s ease, background 0.15s ease, opacity 0.15s ease;
          }
          button:hover { opacity: 0.9; }
          button:active { transform: scale(0.96); }
          button.primary {
            background: var(--cl-accent);
            border-color: transparent;
            color: #fff;
          }
          input[type="range"] {
            -webkit-appearance: none;
            appearance: none;
            width: 100%;
            height: 5px;
            border-radius: 999px;
            background: var(--cl-track);
            outline: none;
          }
          input[type="range"]::-webkit-slider-thumb {
            -webkit-appearance: none;
            width: 18px;
            height: 18px;
            border-radius: 50%;
            background: #fff;
            border: 1px solid rgba(15, 23, 42, 0.14);
            box-shadow: 0 2px 6px rgba(0, 0, 0, 0.22);
            cursor: grab;
          }
          input[type="range"]::-webkit-slider-thumb:active { cursor: grabbing; transform: scale(1.06); }
          input[type="text"], input[type="number"], select {
            font: inherit;
            color: var(--cl-ink);
            background: var(--cl-surface-strong);
            border: 1px solid var(--cl-border);
            border-radius: 8px;
            padding: 5px 9px;
            outline: none;
          }
          svg { max-width: 100%; height: auto; display: block; }
          .row { display: flex; align-items: center; gap: 10px; }
          .col { display: flex; flex-direction: column; gap: 8px; }
          .muted { color: var(--cl-muted); font-size: 12px; }
          .value { font-family: var(--cl-mono); font-weight: 600; color: var(--cl-accent); }
        </style>
        <script>
          window.computah = {
            send(payload) {
              try {
                if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.computah) {
                  window.webkit.messageHandlers.computah.postMessage(
                    typeof payload === 'string' ? payload : JSON.stringify(payload)
                  );
                }
              } catch (_) {}
            }
          };
        </script>
        </head>
        <body>
        \(bodyContent)
        </body>
        </html>
        """
    }

    /// If the model passed a full `<html>...<body>...</body></html>`, preserve its `<style>`, `<body>`,
    /// and `<script>` content without duplicating outer HTML chrome.
    private static func extractBody(from html: String) -> String {
        guard html.range(of: "<html", options: .caseInsensitive) != nil,
              let bodyOpen = html.range(of: #"<body\b[^>]*>"#, options: [.regularExpression, .caseInsensitive]),
              let bodyClose = html.range(of: "</body>", options: [.caseInsensitive, .backwards]),
              bodyOpen.upperBound <= bodyClose.lowerBound
        else { return html }
        var styles = ""
        if let regex = try? NSRegularExpression(pattern: #"(?is)<style\b[^>]*>.*?</style>"#) {
            let headRange = NSRange(html.startIndex..<bodyOpen.lowerBound, in: html)
            for m in regex.matches(in: html, range: headRange) {
                if let r = Range(m.range, in: html) { styles += String(html[r]) + "\n" }
            }
        }
        return styles + String(html[bodyOpen.upperBound..<bodyClose.lowerBound])
    }
}
