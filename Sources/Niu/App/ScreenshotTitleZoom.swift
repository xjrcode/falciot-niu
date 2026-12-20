import AppKit

/// `title-zoom`: a double-click on the empty top band does the title bar's action (`TitleBarDoubleClick`), checked
/// with real mouse events posted to the app's own queue (`NSApp.postEvent`, so they pass through the same local
/// monitor a click does) on the demo database with three tabs. Run it with the system setting injected for this run
/// only, never written: `-AppleActionOnDoubleClick Maximize|Fill|Minimize|None` (argument domain). Prints
/// `titlezoom: OK|FAIL <what>` per check and `titlezoom: all passed` or `titlezoom: <n> failed` at the end.
///
/// 1. The reference: what `performZoom` does to this window (the frame a zoom must give). AppKit's own title-bar
///    double-click cannot be the reference: posted events never start it (on a bare window AppKit logs "Window move
///    completed without beginning" and nothing happens, whatever the setting), and the one point of this window where
///    the frame view gets a click, the top-left corner, is the resize corner, whose double-click moves the top and
///    left edges to the screen's (a feature of its own). That double-click must be left to AppKit: the monitor does
///    not take it.
/// 2. Horizontal tabs, sidebar shown (falciot-core's `WorkspaceTabs`, equal widths, so no empty strip after them): the
///    row under the tabs' track, the toolbar's empty space beside the traffic lights and the sidebar's top do it; a tab
///    (which is selected), the console button (which opens a console), the query-log button, the sidebar toggle, the search field
///    and the content below the band do not.
/// 3. Vertical tabs: the band's title text (over the tab column, whose scroll view reaches up under the title bar)
///    and its empty middle do it; its buttons and a tab of the column do not.
/// 4. Both layouts with the sidebar hidden: the room beside the traffic lights (over the column with vertical tabs)
///    and the band's empty middle or the empty strip do it.
/// At every step a grid over the band checks that an ordinary hit test never reaches a `TitleBarAreaView` (single
/// clicks, drags and the window's drag region go where they went before).
extension ScreenshotRunner {
    static func titleZoomScene(app: AppDelegate, path: String) {
        let main = app.main
        setvbuf(stdout, nil, _IOLBF, 0)
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("titlezoom: \(ok ? "OK  " : "FAIL") \(what)"); if !ok { fails += 1 } }
        let injected = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[TitleBarAction.preferenceKey] as? String
        guard let value = injected else {
            print("titlezoom: FAIL run it with -\(TitleBarAction.preferenceKey) <value> (the setting is never read from the system here)")
            finishNow = true
            return
        }
        let action = TitleBarAction.from(preference: value)
        guard let demo = app.store.connections.first(where: { $0.kind == .sqlite }) else { print("titlezoom: FAIL no demo"); finishNow = true; return }
        main.connect(demo.id)
        main.sidebarSelection = .connection(demo.id)
        after({ main.workspaces[demo.id]?.state == .ready }) {
            guard let ws = main.workspaces[demo.id] else { return }
            ws.openQueryTab()
            ws.openQueryTab()
            ws.openQueryTab()
            Task { @MainActor in
                await runTitleZoom(app: app, ws: ws, value: value, action: action, check: check)
                print("titlezoom: " + (fails == 0 ? "all passed" : "\(fails) failed"))
                finishNow = true
            }
        }
    }

    /// One double-click as the mouse sends it: down and up, then down and up again with a click count of 2.
    /// `p` in points from the window's top left.
    private static func doubleClick(_ p: NSPoint, in w: NSWindow) async {
        let q = NSPoint(x: p.x, y: w.frame.height - p.y)
        post(.leftMouseDown, at: q, in: w, clicks: 1)
        post(.leftMouseUp, at: q, in: w, clicks: 1)
        try? await Task.sleep(for: .milliseconds(150))
        post(.leftMouseDown, at: q, in: w, clicks: 2)
        post(.leftMouseUp, at: q, in: w, clicks: 2)
        try? await Task.sleep(for: .seconds(1.1))
    }

    /// What a double-click did to the window: its frame after it, and whether it was minimised. The window is put
    /// back as it was afterwards.
    private static func outcome(of p: NSPoint, in w: NSWindow) async -> (frame: NSRect, minimized: Bool, before: NSRect) {
        let before = w.frame
        await doubleClick(p, in: w)
        let result = (w.frame, w.isMiniaturized, before)
        if w.isMiniaturized { w.deminiaturize(nil); try? await Task.sleep(for: .seconds(1.2)) }
        if w.frame != before { w.setFrame(before, display: true); try? await Task.sleep(for: .seconds(0.4)) }
        return result
    }

    private static func describe(_ o: (frame: NSRect, minimized: Bool, before: NSRect)) -> String {
        o.minimized ? "minimised" : o.frame == o.before ? "unchanged" : "frame \(NSStringFromRect(o.frame))"
    }

    @MainActor
    private static func runTitleZoom(app: AppDelegate, ws: WorkspaceModel, value: String, action: TitleBarAction,
                                     check: (Bool, String) -> Void) async {
        try? await Task.sleep(for: .seconds(1.5))
        guard let w = app.window, let frameView = w.contentView?.superview else { check(false, "no window"); return }
        let handler = TitleBarDoubleClick.shared
        print("titlezoom: injected \(TitleBarAction.preferenceKey)=\(value) → \(action)")

        // 1. The frame a zoom gives, and the frame view's own corner left to AppKit.
        let start = w.frame
        w.performZoom(nil)
        try? await Task.sleep(for: .seconds(1.1))
        let reference = (frame: w.frame, minimized: false, before: start)
        w.setFrame(start, display: true)
        try? await Task.sleep(for: .seconds(0.4))
        check(reference.frame != start, "performZoom changes the frame (\(describe(reference)))")
        let corner = NSPoint(x: 6, y: 4)
        let cornerHit = frameView.hitTest(NSPoint(x: corner.x, y: w.frame.height - corner.y))
        check(cornerHit === frameView, "the top-left corner is the frame view's (\(cornerHit.map { "\(type(of: $0))" } ?? "nil"))")
        let countBefore = handler.handled
        let cornerOutcome = await outcome(of: corner, in: w)
        check(handler.handled == countBefore, "the monitor leaves the frame view's corner to AppKit (it did: \(describe(cornerOutcome)))")

        /// What an ordinary hit test finds at `p` (for the report).
        func hitName(_ p: NSPoint) -> String {
            let v = frameView.hitTest(NSPoint(x: p.x, y: w.frame.height - p.y))
            return " [hit \(v.map { String(describing: type(of: $0)).prefix(30) + " " + NSStringFromRect($0.convert($0.bounds, to: nil)) } ?? "nil")]"
        }
        /// Points in window coordinates from the top left.
        func hitIsArea(_ p: NSPoint) -> Bool { frameView.hitTest(NSPoint(x: p.x, y: w.frame.height - p.y)) is TitleBarAreaView }
        func gridCheck(_ step: String) {
            var reached = 0
            for y in stride(from: 2.0, through: 60, by: 4) {
                for x in stride(from: 2.0, to: w.frame.width, by: 12) where hitIsArea(NSPoint(x: x, y: y)) { reached += 1 }
            }
            check(reached == 0, "\(step): an ordinary hit test never reaches the band markers (\(reached) points did)")
        }
        func expectAction(_ o: (frame: NSRect, minimized: Bool, before: NSRect)) -> Bool {
            switch action {
            case .zoom: return !o.minimized && o.frame != o.before
            case .minimize: return o.minimized
            case .none: return !o.minimized && o.frame == o.before
            }
        }
        func yes(_ p: NSPoint, _ what: String) async {
            let n = handler.handled
            let o = await outcome(of: p, in: w)
            let same = action != .zoom || o.frame == reference.frame
            check(handler.handled == n + 1 && expectAction(o) && same,
                  "\(what) at \(Int(p.x)),\(Int(p.y)) does the title bar's action: \(describe(o))\(same ? "" : " (performZoom: \(describe(reference)))")\(hitName(p))")
        }
        func no(_ p: NSPoint, _ what: String) async {
            let n = handler.handled
            let o = await outcome(of: p, in: w)
            check(handler.handled == n && !o.minimized && o.frame == o.before, "\(what) at \(Int(p.x)),\(Int(p.y)) does not: \(describe(o))\(hitName(p))")
        }
        /// Controls along a row of the band, left to right (x of each control's middle).
        func controls(atY y: CGFloat, from x0: CGFloat) -> [CGFloat] {
            var out: [CGFloat] = []
            var x = x0
            while x < w.frame.width {
                if let v = frameView.hitTest(NSPoint(x: x, y: w.frame.height - y)), let c = v as? NSControl ?? v.superview as? NSControl {
                    let r = c.convert(c.bounds, to: nil)
                    out.append(r.midX)
                    x = r.maxX + 1
                } else {
                    x += 2
                }
            }
            return out
        }
        /// Where the content starts (the sidebar's right edge, or 0 with the sidebar hidden).
        func detailStart() -> CGFloat {
            var minX = w.frame.width
            func walk(_ v: NSView) {
                if let s = v as? NSSplitView, s.subviews.count >= 2 {
                    let shown = s.subviews.filter { !$0.isHidden && $0.frame.width > 1 }
                    if shown.count >= 2 { minX = min(minX, shown[1].convert(shown[1].bounds, to: nil).minX) } else { minX = 0 }
                    return
                }
                v.subviews.forEach(walk)
            }
            if let c = w.contentView { walk(c) }
            return minX == w.frame.width ? 0 : minX
        }
        func layout(vertical: Bool, sidebar: Bool) async {
            app.store.settings.tabLayout = vertical ? "vertical" : "horizontal"
            app.main.columnVisibility = sidebar ? .all : .detailOnly
            try? await Task.sleep(for: .seconds(1.5))
        }

        // 2. Horizontal tabs, sidebar shown.
        await layout(vertical: false, sidebar: true)
        gridCheck("horizontal, sidebar shown")
        var x0 = detailStart()
        let tabY: CGFloat = 26
        await yes(NSPoint(x: x0 + 80, y: 48), "the row under a tab")
        await no(NSPoint(x: x0 + 80, y: tabY), "first tab")
        check(ws.selectedTab == ws.tabs.first?.id, "the first tab was selected")
        await no(NSPoint(x: w.frame.width - 30, y: 25), "query log")
        let count = ws.tabs.count
        // The console button ("SQL") comes before the reload and query-log buttons (the demo has one database, so no
        // Global SQL button).
        await no(NSPoint(x: w.frame.width - 101, y: tabY), "the console button")
        check(ws.tabs.count > count, "the console button opened a query")
        await yes(NSPoint(x: 150, y: 26), "the toolbar's empty space beside the traffic lights")
        await yes(NSPoint(x: 40, y: 46), "the sidebar's top under the traffic lights")
        if let toggle = controls(atY: 26, from: 200).first(where: { $0 < x0 }) {
            await no(NSPoint(x: toggle, y: 26), "the sidebar toggle")
            if app.main.columnVisibility != .all { app.main.columnVisibility = .all; try? await Task.sleep(for: .seconds(1)) }
        } else {
            // The toggle is a toolbar item's view: a SwiftUI host, not an NSControl.
            await no(NSPoint(x: x0 - 26, y: 26), "the sidebar toggle")
            try? await Task.sleep(for: .seconds(0.5))
        }
        await no(NSPoint(x: 140, y: 70), "sidebar search")
        await no(NSPoint(x: x0 + 300, y: 140), "the content below the band")

        // 3. Vertical tabs, sidebar shown.
        await layout(vertical: true, sidebar: true)
        gridCheck("vertical, sidebar shown")
        x0 = detailStart()
        let row = controls(atY: 23, from: x0)
        // The tab column's scroll view reaches up under the title bar, over the band's left part, and still takes
        // the clicks there (the grid above): a marker in front of it makes that part band for the double-click.
        await yes(NSPoint(x: x0 + 30, y: 23), "the band's title text, over the tab column")
        await yes(NSPoint(x: x0 + (w.frame.width - x0) / 2, y: 23), "the band's empty middle")
        if let b = row.last { await no(NSPoint(x: b, y: 23), "a button of the band") }
        await no(NSPoint(x: x0 + 60, y: 70), "a tab of the column")

        // 4. Sidebar hidden, both layouts.
        await layout(vertical: true, sidebar: false)
        gridCheck("vertical, sidebar hidden")
        await yes(NSPoint(x: MainView.hiddenSidebarClearance - 4, y: 40), "the room beside the traffic lights, over the tab column (vertical)")
        await yes(NSPoint(x: w.frame.width / 2, y: 23), "the band's empty middle (vertical, sidebar hidden)")
        await layout(vertical: false, sidebar: false)
        gridCheck("horizontal, sidebar hidden")
        await yes(NSPoint(x: MainView.hiddenSidebarClearance - 4, y: 40), "the row's room beside the traffic lights")
        await no(NSPoint(x: MainView.hiddenSidebarClearance + 60, y: tabY), "first tab with sidebar hidden")
        await yes(NSPoint(x: 180, y: 48), "empty margin below tabs with sidebar hidden")
        await layout(vertical: false, sidebar: true)
    }
}
