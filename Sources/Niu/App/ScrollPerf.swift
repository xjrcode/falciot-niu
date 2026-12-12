import AppKit
import QuartzCore
import SwiftUI

/// How the front grid (`shared`) and the Row panel (`rowPanel`) scroll, kept from launch for Help ▸ Copy Performance
/// Report: numbers only.
/// - Every scroll-wheel event the grid's scroll view handles (`GridScrollView`): when, which way, and how long its
///   handling took on the main thread.
/// - While the grid scrolls (from its first event to 0.4 s after its last), the interval of every frame, from a display
///   link on the grid's window: a frame later than the display's own interval is one the main thread made late.
/// - Meanwhile: row views made new (not reused), cell texts changed, selection changes of the grid, and the rows and
///   columns in view.
/// The buffers keep the last `window` seconds, at most `limit` entries each. A scroll view that is not the grid's
/// reports its moves through `follow`, and its events from its own `scrollWheel` when it is ours.
@MainActor
final class ScrollPerf: NSObject {
    static let shared = ScrollPerf(title: "grid scrolling")
    static let rowPanel = ScrollPerf(title: "row panel scrolling")

    /// The report block's name.
    let title: String
    init(title: String) { self.title = title }

    enum Axis: String { case horizontal, vertical }
    struct Event { var at: CFTimeInterval; var axis: Axis; var ms: Double }
    struct Frame { var at: CFTimeInterval; var axis: Axis; var ms: Double }

    nonisolated static let window: CFTimeInterval = 30
    static let limit = 6000
    /// A scroll is over when no event came for this long.
    static let idle: CFTimeInterval = 0.4

    private(set) var events: [Event] = []
    private(set) var frames: [Frame] = []
    /// While scrolling: seconds scrolled, and what happened in them.
    private(set) var scrollSeconds: Double = 0
    private(set) var rowViewsMade = 0
    private(set) var cellTexts = 0
    private(set) var selectionChanges = 0
    /// Rows × columns in view at the last event.
    private(set) var inView: (rows: Int, columns: Int) = (0, 0)

    private var axis: Axis = .vertical
    private var lastEvent: CFTimeInterval = 0
    private var scrollStart: CFTimeInterval = 0
    private var link: CADisplayLink?
    private var lastFrame: CFTimeInterval = 0
    private var stopper: Timer?

    var scrolling: Bool { link != nil }

    /// One scroll-wheel event handled by `scroll` in `ms` (events a scroll view tracks on its own, such as a
    /// trackpad's momentum, may never reach it one by one: `moved` sees what they do).
    func scrolled(_ scroll: NSScrollView, event e: NSEvent, ms: Double) {
        let now = CACurrentMediaTime()
        if e.scrollingDeltaX != 0 || e.scrollingDeltaY != 0 { axis = abs(e.scrollingDeltaX) > abs(e.scrollingDeltaY) ? .horizontal : .vertical }
        append(&events, Event(at: now, axis: axis, ms: ms), now: now)
        active(scroll, now: now)
    }

    /// The grid's visible area moved (any cause: wheel, momentum, the scroller, keys) from `old` to `new`.
    func moved(_ scroll: NSScrollView, from old: NSPoint, to new: NSPoint) {
        guard old != new else { return }
        axis = abs(new.x - old.x) > abs(new.y - old.y) ? .horizontal : .vertical
        active(scroll, now: CACurrentMediaTime())
    }

    /// Reports the moves of `scroll` (a scroll view the app does not subclass for this): once per scroll view.
    func follow(_ scroll: NSScrollView) {
        let clip = scroll.contentView
        guard !followed.contains(ObjectIdentifier(clip)) else { return }
        followed.insert(ObjectIdentifier(clip))
        followedView = scroll
        clip.postsBoundsChangedNotifications = true
        var origin = clip.bounds.origin
        NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: nil) { [weak self, weak scroll, weak clip] _ in
            MainActor.assumeIsolated {
                guard let self, let scroll, let clip else { return }
                let now = clip.bounds.origin
                self.moved(scroll, from: origin, to: now)
                origin = now
            }
        }
    }
    private var followed: Set<ObjectIdentifier> = []
    /// The scroll view last followed (scenes scroll it).
    private(set) weak var followedView: NSScrollView?

    private func active(_ scroll: NSScrollView, now: CFTimeInterval) {
        if let t = scroll.documentView as? NSTableView {
            let vis = t.visibleRect
            inView = (t.rows(in: vis).length, t.columnIndexes(in: vis).count)
        }
        lastEvent = now
        if link == nil, let window = scroll.window {
            scrollStart = now
            lastFrame = 0
            let l = window.displayLink(target: self, selector: #selector(frame(_:)))
            l.add(to: .main, forMode: .common)
            link = l
        }
        if stopper == nil {
            let t = Timer(timeInterval: Self.idle / 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkIdle() }
            }
            RunLoop.main.add(t, forMode: .common)
            stopper = t
        }
    }

    @objc private func frame(_ l: CADisplayLink) {
        let t = l.timestamp
        if lastFrame > 0 { append(&frames, Frame(at: CACurrentMediaTime(), axis: axis, ms: (t - lastFrame) * 1000), now: CACurrentMediaTime()) }
        lastFrame = t
    }

    private func checkIdle() {
        let now = CACurrentMediaTime()
        guard now - lastEvent > Self.idle else { return }
        link?.invalidate(); link = nil
        stopper?.invalidate(); stopper = nil
        scrollSeconds += max(0, lastEvent - scrollStart) + 1.0 / 60
    }

    func rowViewMade() { if scrolling { rowViewsMade += 1 } }
    func cellTextChanged() { if scrolling { cellTexts += 1 } }
    func selectionChanged() { if scrolling { selectionChanges += 1 } }

    private func append<T>(_ list: inout [T], _ x: T, now: CFTimeInterval) where T: Timed {
        list.append(x)
        if list.count > Self.limit { list.removeFirst(list.count - Self.limit) }
        if let first = list.first, now - first.at > Self.window * 2 { list.removeAll { now - $0.at > Self.window } }
    }

    /// Clears everything (a scene's new measurement).
    func reset() {
        events = []; frames = []; scrollSeconds = 0; rowViewsMade = 0; cellTexts = 0; selectionChanges = 0
    }

    /// The report's lines for the last `window` seconds.
    func report(now: CFTimeInterval = CACurrentMediaTime()) -> [String] {
        Self.lines(title: title, events: events.filter { now - $0.at <= Self.window }, frames: frames.filter { now - $0.at <= Self.window },
                   seconds: scrollSeconds + (scrolling ? now - scrollStart : 0), rowViews: rowViewsMade, cellTexts: cellTexts,
                   selections: selectionChanges, inView: inView, refresh: NSScreen.main?.maximumFramesPerSecond ?? 60)
    }

    nonisolated static func stats(_ ms: [Double]) -> String {
        let s = ms.sorted()
        guard !s.isEmpty else { return "none" }
        return String(format: "%d, median %.1f ms, p95 %.1f ms, max %.1f ms, over 16.7 ms %d, over 33 ms %d", s.count, s[s.count / 2],
                      s[min(s.count - 1, Int(Double(s.count) * 0.95))], s.last ?? 0, s.filter { $0 > 16.7 }.count, s.filter { $0 > 33.4 }.count)
    }

    /// The block's lines. A scroll view whose events are not timed one by one (`follow` only) has frames without
    /// events: its frames are listed all the same.
    nonisolated static func lines(title: String = "grid scrolling", events: [Event], frames: [Frame], seconds: Double, rowViews: Int, cellTexts: Int,
                                  selections: Int, inView: (rows: Int, columns: Int), refresh: Int) -> [String] {
        var out = [String(format: "%@, last %.0f s (display %d Hz): %d scroll events, %d frames, %.1f s scrolling", title, window, refresh, events.count, frames.count, seconds)]
        guard !events.isEmpty || !frames.isEmpty else { return out }
        for a in [Axis.horizontal, .vertical] {
            let e = events.filter { $0.axis == a }.map(\.ms), f = frames.filter { $0.axis == a }.map(\.ms)
            guard !e.isEmpty || !f.isEmpty else { continue }
            out.append("  \(a.rawValue): frame intervals \(stats(f))")
            out.append("  \(a.rawValue): scroll event handling \(stats(e))")
        }
        let per = max(seconds, 0.001)
        guard inView.rows > 0 || rowViews > 0 || cellTexts > 0 else { return out }
        out.append(String(format: "  in view %d rows × %d columns; while scrolling, per second: row views made %.0f, cell texts changed %.0f; selection changes %d",
                          inView.rows, inView.columns, Double(rowViews) / per, Double(cellTexts) / per, selections))
        return out
    }
}

protocol Timed { var at: CFTimeInterval { get } }

/// Hands the scroll view it is inside (a SwiftUI ScrollView's own) to `found` when it comes into a window.
struct EnclosingScrollViewTap: NSViewRepresentable {
    let found: @MainActor (NSScrollView) -> Void
    func makeNSView(context: Context) -> TapView { let v = TapView(); v.found = found; return v }
    func updateNSView(_ v: TapView, context: Context) { v.found = found }

    final class TapView: NSView {
        var found: (@MainActor (NSScrollView) -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, let s = enclosingScrollView { found?(s) }
        }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }
    }
}
extension ScrollPerf.Event: Timed {}
extension ScrollPerf.Frame: Timed {}
