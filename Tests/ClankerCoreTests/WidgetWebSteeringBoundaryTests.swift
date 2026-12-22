import AppKit
import SwiftUI
import WebKit
import XCTest
@testable import ClankerCore
@testable import ClankerUI

/// Web content inside a widget must never reach the controller's steering path.
/// Only deliberate native actions may steer.
final class WidgetWebSteeringBoundaryTests: XCTestCase {
    private static let page = """
    <p>Private fixture</p>
    <script>
      window.__fixtureRan = true;
      window.computah && window.computah.send({ action: "fixture-auto" });
      try { window.webkit.messageHandlers.computah.postMessage("fixture-direct"); } catch (_) {}
    </script>
    """

    @MainActor
    func testHTMLOnlyWidgetScriptCannotSteer() async throws {
        let widget = OverlayWidgetState(id: "fixture-html", title: "Fixture", html: Self.page,
                                        anchorCG: .zero, phase: .ready)
        try await assertScriptsCannotSteer(widget)
    }

    @MainActor
    func testHTMLBlockInsideNativeWidgetScriptCannotSteer() async throws {
        let widget = OverlayWidgetState(id: "fixture-block", title: "Fixture",
                                        blocks: [.text(body: "Native", icon: nil), .html(source: Self.page, height: 160)],
                                        anchorCG: .zero, phase: .ready)
        try await assertScriptsCannotSteer(widget)
    }

    @MainActor
    private func assertScriptsCannotSteer(_ widget: OverlayWidgetState) async throws {
        var received: [String] = []
        let card = GlassWidgetCardView(widget: widget, reduceMotion: true, onMessage: { received.append($0) })
        let host = NSHostingView(rootView: card)
        // Never ordered front: the window stays hidden.
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 400, height: 420),
                              styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.contentView = nil; window.close() }

        let webView = try await loadedWebView(in: host)
        _ = try? await webView.evaluateJavaScript(
            "window.computah && window.computah.send('fixture-later'); "
            + "try { window.webkit.messageHandlers.computah.postMessage('fixture-later-direct'); } catch (_) {} true")
        // A reply to a later script arrives after every message posted before it.
        for _ in 0..<2 {
            _ = try await webView.callAsyncJavaScript("await new Promise(r => setTimeout(r, 0)); return 1", contentWorld: .page)
            await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
        }

        XCTAssertEqual(received, [], "web content reached the steering callback")
    }

    @MainActor
    private func loadedWebView(in host: NSView) async throws -> WKWebView {
        let deadline = Date().addingTimeInterval(15)
        while Date() < deadline {
            host.layoutSubtreeIfNeeded()
            if let web = Self.find(WKWebView.self, in: host), !web.isLoading,
               (try? await web.evaluateJavaScript("window.__fixtureRan === true")) as? Bool == true {
                return web
            }
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTFail("fixture page never loaded")
        throw CancellationError()
    }

    private static func find<T: NSView>(_ type: T.Type, in view: NSView) -> T? {
        if let match = view as? T { return match }
        for sub in view.subviews { if let match = find(type, in: sub) { return match } }
        return nil
    }
}
