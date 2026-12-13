import AppKit
import SwiftUI

/// A double-click on the empty parts of the window's top band does what a double-click on a title bar does: the
/// window has no drawn title bar of the system's (the tab strip, the sidebar's top and the toolbar's empty space are
/// where a person expects it), and there AppKit's own handling only reaches the few points where nothing of the
/// content lies over the title bar.
///
/// How: `TitleBarArea` views sit behind the band's content and say where the band is. They never take a click
/// (`hitTest` is nil), so clicks, drags, tooltips and the window's drag region stay exactly as they were. One local
/// monitor looks at the clicks of a window that has such a view, and takes a double-click only when both its clicks
/// land on empty band (a first click that closes a tab or hides the sidebar leaves the second on what moved there):
/// - over the window's own chrome in the title bar area (the toolbar's flexible space, the title bar itself), it is
///   empty unless it lands on a control (the window buttons, the sidebar toggle or any other toolbar item);
/// - over the content, a control the click would reach (an AppKit button or field) is never band; otherwise the window
///   is asked once more what is under the point with the `TitleBarArea` views taking clicks (`probing`): if one of
///   them is what would get it, nothing of the content in front of it (a tab, a button, a field, a divider) wants the
///   click, so the point is empty band;
/// - where the hit is the frame view itself (AppKit's own title bar handling), it is left to AppKit.
/// An empty point does the system's action (`TitleBarAction`) and the click is used up, so nothing does it twice.
enum TitleBarAction: Equatable {
    case zoom, minimize, none

    /// The defaults key of System Settings › Desktop & Dock › "Double-click a window's title bar to".
    static let preferenceKey = "AppleActionOnDoubleClick"

    /// "Maximize" (Zoom) and "Fill" zoom (`performZoom`), "Minimize" minimises, "None" does nothing. No value, or one
    /// this code does not know, is the system's default: zoom. "Fill" is AppKit's own fill on a real title bar, which
    /// has no public API; whether it differs from a zoom could not be told with posted events (they never start
    /// AppKit's title-bar double-click), so it zooms (see MECHANICS.md).
    static func from(preference value: String?) -> TitleBarAction {
        switch value {
        case "Minimize": return .minimize
        case "None": return .none
        default: return .zoom
        }
    }

    /// Read at each double-click, so a change in System Settings counts at once.
    static func current(_ defaults: UserDefaults = .standard) -> TitleBarAction {
        from(preference: defaults.string(forKey: preferenceKey))
    }
}

/// Marks the view it backs as empty top band (put it in a `.background`, behind the band's controls).
/// `titleBarOnly`: only the part of it inside the window's title bar area counts (a sidebar's background, which
/// runs the column's whole height).
struct TitleBarArea: NSViewRepresentable {
    var titleBarOnly = false

    func makeNSView(context: Context) -> TitleBarAreaView {
        let v = TitleBarAreaView()
        v.titleBarOnly = titleBarOnly
        return v
    }

    func updateNSView(_ v: TitleBarAreaView, context: Context) { v.titleBarOnly = titleBarOnly }
}

final class TitleBarAreaView: NSView {
    /// True only while `TitleBarDoubleClick` asks what is under a point.
    @MainActor static var probing = false
    var titleBarOnly = false

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard Self.probing, !isHiddenOrHasHiddenAncestor, frame.contains(point) else { return nil }
        if titleBarOnly, let w = window, let s = superview, s.convert(point, to: nil).y < w.contentLayoutRect.maxY { return nil }
        return self
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { TitleBarDoubleClick.shared.register(self) }
    }
}

@MainActor
final class TitleBarDoubleClick {
    static let shared = TitleBarDoubleClick()
    private var monitor: Any?
    private let areas = NSHashTable<TitleBarAreaView>.weakObjects()
    /// Test aid: the action to use instead of the system setting (the checks never write the setting).
    var actionOverride: TitleBarAction?
    /// Test aid: how many double-clicks were taken as the title bar's (`lastAction` is the last of them).
    private(set) var handled = 0
    private(set) var lastAction: TitleBarAction?

    /// The window of the last first click, when it landed on empty band.
    private var emptyFirstClick: Int?
    /// The time and window of the last mouse-down looked at. A double-click the monitor lets through (setting "None")
    /// came back to it as two more mouse-downs with the same timestamp, counted 1 and 2 (seen with posted events), and
    /// was taken twice; anything with the timestamp already seen is let through untouched.
    private var lastSeen: (time: TimeInterval, window: Int)?

    func register(_ area: TitleBarAreaView) {
        areas.add(area)
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { e in
            let used = MainActor.assumeIsolated { TitleBarDoubleClick.shared.mouseDown(e, in: e.window) }
            return used ? nil : e
        }
    }

    /// True: the event was the title bar's and is used up. `window` is the event's (apart so the self-test can give it).
    func mouseDown(_ e: NSEvent, in window: NSWindow?) -> Bool {
        guard let w = window, e.clickCount == 1 || e.clickCount == 2 else { emptyFirstClick = nil; return false }
        let seen = (time: e.timestamp, window: w.windowNumber)
        if let l = lastSeen, l == seen { return false }
        lastSeen = seen
        let empty = Self.isEmptyBand(at: e.locationInWindow, in: w)
        if e.clickCount == 1 {
            emptyFirstClick = empty ? w.windowNumber : nil
            return false
        }
        defer { emptyFirstClick = nil }
        guard empty, emptyFirstClick == w.windowNumber else { return false }
        let action = actionOverride ?? TitleBarAction.current()
        handled += 1
        lastAction = action
        switch action {
        case .zoom: w.performZoom(nil)
        case .minimize: w.performMiniaturize(nil)
        case .none: return false   // as a title bar: nothing happens, and the click goes on as any other
        }
        return true
    }

    /// Whether `point` (window coordinates) is empty top band of `window`, as the double-click sees it.
    static func isEmptyBand(at point: NSPoint, in window: NSWindow) -> Bool {
        guard window.attachedSheet == nil, !window.styleMask.contains(.fullScreen),
              let content = window.contentView, let frameView = content.superview,
              shared.areas.allObjects.contains(where: { $0.window === window }) else { return false }
        let p = frameView.convert(point, from: nil)
        guard let hit = frameView.hitTest(p), hit !== frameView else { return false }
        if !hit.isDescendant(of: content) {
            // The window's chrome: empty in the title bar area unless it is a control.
            return point.y >= window.contentLayoutRect.maxY && !isControl(hit, at: point, in: window)
        }
        // A control the click would reach is never band, whatever marker lies in front of it.
        if isControl(hit, at: point, in: window) { return false }
        probing = true
        defer { probing = false }
        return frameView.hitTest(p) is TitleBarAreaView
    }

    private static var probing: Bool {
        get { TitleBarAreaView.probing }
        set { TitleBarAreaView.probing = newValue }
    }

    /// A button, field or other control (the window buttons among them), or a toolbar item's view (with a few points
    /// around it: its holder is a little larger than the view).
    private static func isControl(_ hit: NSView, at point: NSPoint, in window: NSWindow) -> Bool {
        var v: NSView? = hit
        while let c = v {
            if c is NSControl { return true }
            v = c.superview
        }
        for item in window.toolbar?.items ?? [] {
            guard let view = item.view, view.window === window, !view.isHiddenOrHasHiddenAncestor else { continue }
            if view.convert(view.bounds, to: nil).insetBy(dx: -4, dy: -4).contains(point) { return true }
        }
        return false
    }
}
