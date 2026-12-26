import ApplicationServices
import Foundation

/// Whether a window's web content is still arriving, and which page it shows.
public struct PageState: Equatable, Sendable {
    public var busy: Bool
    public var title: String
    public var url: String
    public init(busy: Bool, title: String = "", url: String = "") { (self.busy, self.title, self.url) = (busy, title, url) }
}

/// Reads `PageState` for one app's focused window through accessibility: the first web area under the window,
/// busy while it reports `AXElementBusy` or not `AXLoaded`. Nil for windows without web content.
final class PageWatcher: @unchecked Sendable {
    private let app: AXUIElement
    /// The web area found last time; reads run one at a time.
    private let lock = NSLock()
    private var cachedWindow: AXUIElement?
    private var web: AXUIElement?
    private var lastWebProbeNS: UInt64 = 0
    private static let nonWebRetryNS: UInt64 = 2_000_000_000

    init(pid: UInt32) {
        app = AXUIElementCreateApplication(pid_t(pid))
        AXUIElementSetMessagingTimeout(app, 0.05)
    }

    func read() -> PageState? {
        lock.withLock { readLocked() }
    }

    private func readLocked() -> PageState? {
        guard let window = app.element(kAXFocusedWindowAttribute) ?? app.element(kAXMainWindowAttribute) else { return nil }
        let sameWindow = cachedWindow.map { CFEqual($0, window) } ?? false
        let now = LiveClock.monotonicNanoseconds()
        let shouldProbe: Bool
        if !sameWindow {
            shouldProbe = true
        } else if let web {
            shouldProbe = web.value("AXURL") == nil && web.role.isEmpty
        } else {
            shouldProbe = now >= lastWebProbeNS && now - lastWebProbeNS >= Self.nonWebRetryNS
        }
        if shouldProbe {
            cachedWindow = window
            web = Self.webArea(in: window)
            lastWebProbeNS = now
        }
        guard let web else { return nil }
        let busy = web.value("AXElementBusy") as? Bool == true || web.value("AXLoaded") as? Bool == false
        let url = (web.value("AXURL") as? URL)?.absoluteString ?? ""
        return PageState(busy: busy, title: window.text(kAXTitleAttribute), url: url)
    }

    /// Breadth-first, a few levels and a few hundred nodes deep: web content sits under the window's groups.
    private static func webArea(in window: AXUIElement) -> AXUIElement? {
        var level = [window], seen = 0
        for _ in 0..<8 {
            var next: [AXUIElement] = []
            for e in level {
                if e.role == "AXWebArea" { return e }
                seen += 1
                if seen > 400 { return nil }
                next += e.elements(kAXChildrenAttribute)
            }
            level = next
        }
        return nil
    }
}

/// The target window's pixels and page just before an action.
struct ActionBaseline {
    let displayID: UInt32
    /// The target window in the display's normalized space, or the whole display.
    let region: CGRect
    let grid: [UInt8]
    /// Reads the target's page; nil when it shows no web content.
    let readPage: (@Sendable () -> PageState?)?
    let page: PageState?
}

extension LiveCompanionController {
    /// Records the target window's pixels and page before an action, so the wait after it can tell when the
    /// change it set off begins. The frame rate goes up so a change shows within a frame.
    /// `checkWebPage` is true only for actions that can trigger navigation/page loads (clicks, keys, submit);
    /// scrolling, dragging, and plain typing skip the expensive AX web-area walk completely.
    func actionBaseline(for window: ComputahWindowInfo, checkWebPage: Bool = true) async -> ActionBaseline? {
        guard isLive, let displayID = shownDisplayID,
              let display = cachedDisplays.first(where: { $0.displayID == displayID })?.bounds.cgRect, !display.isEmpty else { return nil }
        let pipeline = capturePipeline
        Task { await pipeline.setActiveFrameRateBoost(true) }
        let w = window.bounds.cgRect.intersection(display)
        let region = w.isEmpty ? CGRect(x: 0, y: 0, width: 1, height: 1)
            : CGRect(x: (w.minX - display.minX) / display.width, y: (w.minY - display.minY) / display.height,
                     width: w.width / display.width, height: w.height / display.height)
        let pid = window.pid
        let read: (@Sendable () -> PageState?)?
        let page: PageState?
        if checkWebPage {
            if let override = pageState {
                let reader: @Sendable () -> PageState? = { override(pid) }
                page = reader()
                read = page == nil ? nil : reader
            } else {
                let watcher: PageWatcher
                if let cached = pageWatchers[pid] {
                    watcher = cached
                } else {
                    if pageWatchers.count > 16 { pageWatchers.removeAll() }
                    watcher = PageWatcher(pid: pid)
                    pageWatchers[pid] = watcher
                }
                let reader: @Sendable () -> PageState? = { watcher.read() }
                page = await Task.detached { reader() }.value
                read = page == nil ? nil : reader
            }
        } else {
            page = nil
            read = nil
        }
        var grid = await regionGrid(displayID, region)
        if grid == nil, regionLuma == nil, displayScreenshotProvider == nil, (try? await captureScreen(displayID)) != nil {
            grid = await regionGrid(displayID, region)
        }
        guard let grid else { return nil }
        return ActionBaseline(displayID: displayID, region: region, grid: grid, readPage: read, page: page)
    }

    /// The window being worked in, or without one the display below its menu bar, whose clock moves by itself.
    func waitBaseline() async -> ActionBaseline? {
        if let window = keyboardTarget { return await actionBaseline(for: window) }
        guard isLive, let displayID = shownDisplayID else { return nil }
        let region = CGRect(x: 0, y: 0.05, width: 1, height: 0.95)
        return await regionGrid(displayID, region).map { ActionBaseline(displayID: displayID, region: region, grid: $0, readPage: nil, page: nil) }
    }

    /// Mean luma of a 64×48 grid over `region` of the display, from the warm stream's latest frame.
    func regionGrid(_ displayID: UInt32, _ region: CGRect) async -> [UInt8]? {
        if let regionLuma { return await regionLuma(displayID, region) }
        return capturePipeline.latestWarmROILumaGrid(displayID: displayID, normalizedRect: region, columns: 64, rows: 48)?.grid
    }

    nonisolated static func differs(_ a: [UInt8]?, _ b: [UInt8]?) -> Bool {
        guard let a, let b, a.count == b.count else { return a != nil && b != nil }
        return zip(a, b).contains { abs(Int($0) - Int($1)) > 16 }
    }

    /// After an action, waits until what it set off has shown. The change has a short window to begin: the target
    /// window's pixels move, its page goes busy, or its title or address changes. A click first lights its button up,
    /// so what it opened counts only once the pixels hold still. Otherwise, without web content, the first changed
    /// frame is the result. Web content gets a longer window, since a link's page starts loading a moment
    /// after the click lands, and is done once it is no longer busy and its pixels have held still (its last image
    /// paints a moment after). Never longer than `motionCapMS` of motion without a page load (video, spinners)
    /// or `loadCapMS` in all. Where the pointer rests, the item lights up at once but its menu opens a third of a second later.
    static let clickQuietMS = 120.0, hoverMS = 500.0

    @discardableResult
    func awaitActionOutcome(_ baseline: ActionBaseline, doneNS: UInt64, epoch: UInt64, click: Bool = false, hover: Bool = false) async -> Bool {
        let web = baseline.page != nil
        let startMS = (hover ? Self.hoverMS : web ? 400.0 : 110.0) * outcomeTimeScale
        let quietMS = (click ? Self.clickQuietMS : web ? 24.0 : 0) * outcomeTimeScale
        let loadedQuietMS = 100.0 * outcomeTimeScale
        let motionCapMS = outcomeMotionCapMS, loadCapMS = 6_000.0
        var began = false, loading = false, busy = false, last: [UInt8]? = baseline.grid, lastChangeNS = doneNS
        var lastPagePollNS: UInt64 = 0
        var cachedPage: PageState? = baseline.page
        var trace: [String] = []
        let ms = { (ns: UInt64) in Double(ns &- doneNS) / 1e6 }
        while isCurrent(epoch), !Task.isCancelled {
            let grid = await regionGrid(baseline.displayID, baseline.region)
            let now = LiveClock.monotonicNanoseconds()
            // Poll AX web state at most every 24 ms instead of every 4 ms to avoid choking browser IPC.
            if let read = baseline.readPage, (lastPagePollNS == 0 || now &- lastPagePollNS >= 24_000_000) {
                cachedPage = await Task.detached { read() }.value
                lastPagePollNS = LiveClock.monotonicNanoseconds()
            }
            let page = cachedPage
            let t = ms(now)
            if Self.differs(grid, last) { lastChangeNS = now; last = grid; trace.append(String(format: "frame@%.0f", t)) }
            let wasBusy = busy
            busy = page?.busy == true
            if busy, !loading { loading = true; trace.append(String(format: "busy@%.0f", t)) }
            if wasBusy, !busy { lastChangeNS = now; trace.append(String(format: "loaded@%.0f", t)) }
            let navigated = page.map { $0.title != baseline.page?.title || $0.url != baseline.page?.url } ?? false
            if !began, Self.differs(grid, baseline.grid) || busy || navigated {
                began = true
                trace.append(String(format: "began@%.0f", t))
            }
            let still = t - ms(lastChangeNS) >= (loading ? loadedQuietMS : quietMS)
            let mayStillStart = (web || hover) && !loading && !navigated && t < startMS
            if began, !busy, still, !mayStillStart { break }
            if !began, t >= startMS { break }
            if t >= (loading ? loadCapMS : motionCapMS) { trace.append("cap"); break }
            try? await Task.sleep(nanoseconds: 8_000_000)
        }
        Self.log(String(format: "outcome changed=%@ waited=%.0fms %@", began ? "true" : "false",
                        ms(LiveClock.monotonicNanoseconds()), trace.joined(separator: " ")))
        return began
    }
}
