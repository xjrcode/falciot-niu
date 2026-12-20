import AppKit

/// `switch-widths`: showing another connection keeps the sidebar's width and the vertical tab column's. Two demo
/// connections (the SQLite shop, and a CSV file whose name is longer than the sidebar is wide), vertical tabs, a table open in each; the scene switches between
/// them and measures the split view's sidebar and the tab column (`WorkspaceView.columnFrame`), then does the same
/// with horizontal tabs. Prints `switchwidths: OK|FAIL <what>` and `switchwidths: all passed` or `<n> failed`.
/// `NIU_SWITCH_SHOTS=<dir>`: also a picture of the window after each switch.
extension ScreenshotRunner {
    @MainActor static func switchWidthsScene(app: AppDelegate, path: String) {
        let main = app.main
        setvbuf(stdout, nil, _IOLBF, 0)
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("switchwidths: \(ok ? "OK  " : "FAIL") \(what)"); if !ok { fails += 1 } }
        // A CSV file whose name is longer than the sidebar is wide: the footer's database picker shows it.
        let longName = "orders-exported-from-the-warehouse-for-the-quarterly-review-2026.csv"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("niu-switch-widths-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(longName)
        try? "id,name\n1,Anna\n2,Marc\n".write(to: file, atomically: true, encoding: .utf8)
        main.openFile(file)
        guard let sqlite = app.store.connections.first(where: { $0.kind == .sqlite }),
              let csv = app.store.connections.first(where: { $0.kind == .csv && $0.filePath == file.path }) else {
            print("switchwidths: FAIL the demo connections are missing"); finishNow = true; return
        }
        app.store.settings.tabLayout = "vertical"
        Task { @MainActor in
            @MainActor func wait(_ ok: @MainActor () -> Bool, _ seconds: Double = 15) async {
                let end = Date().addingTimeInterval(seconds)
                while !ok() && Date() < end { try? await Task.sleep(for: .milliseconds(100)) }
            }
            @MainActor func show(_ id: UUID) async {
                main.connect(id)
                main.sidebarSelection = .connection(id)
                await wait({ main.workspaces[id]?.state == .ready && !(main.workspaces[id]?.items.isEmpty ?? true) })
                if let ws = main.workspaces[id], ws.tabs.isEmpty, let t = ws.items.first {
                    ws.openTable(t)
                    // The SQLite shop also gets a query tab with its history pane: a wider content than a table's.
                    if id == sqlite.id {
                        ws.openQueryTab()
                        if case .query(let m)? = ws.activeTab?.content { m.sidePane = .history }
                    }
                }
                try? await Task.sleep(for: .seconds(1.5))
            }
            @MainActor func splitView() -> NSSplitView? {
                var found: NSSplitView?
                func walk(_ v: NSView) { if found == nil, let s = v as? NSSplitView, s.arrangedSubviews.count >= 2 { found = s }; v.subviews.forEach(walk) }
                if let c = app.window?.contentView { walk(c) }
                return found
            }
            @MainActor func sidebarWidth() -> CGFloat { splitView()?.arrangedSubviews.first?.frame.width ?? -1 }
            let shots = ProcessInfo.processInfo.environment["NIU_SWITCH_SHOTS"]
            var n = 0
            @MainActor func measure(_ label: String) -> (CGFloat, CGFloat) {
                n += 1
                if let shots, let w = app.window { _ = capture(w, to: "\(shots)/\(n)-\(label).png") }
                let s = sidebarWidth(), c = WorkspaceView.columnFrame.width
                print("switchwidths: \(label): sidebar \(s), tab column \(c)")
                return (s, c)
            }
            // Not the defaults: a sidebar dragged wider and a wider tab column, as someone's own window has them.
            app.store.settings.tabColumnWidth = 260
            if let w = ProcessInfo.processInfo.environment["NIU_SWITCH_WIDTH"].flatMap(Double.init), let win = app.window {
                var f = win.frame; f.size.width = w; win.setFrame(f, display: true)
            }
            await show(sqlite.id)
            splitView()?.setPosition(250, ofDividerAt: 0)
            try? await Task.sleep(for: .seconds(1))
            for layout in ["vertical", "horizontal"] {
                app.store.settings.tabLayout = layout
                await show(sqlite.id)
                let a = measure("\(layout) sqlite")
                await show(csv.id)
                let b = measure("\(layout) csv")
                await show(sqlite.id)
                let c = measure("\(layout) sqlite again")
                check(a.0 == b.0 && b.0 == c.0, "\(layout): the sidebar keeps its width across connections (\(a.0), \(b.0), \(c.0))")
                if layout == "vertical" {
                    check(a.1 == b.1 && b.1 == c.1, "vertical: the tab column keeps its width across connections (\(a.1), \(b.1), \(c.1))")
                }
            }
            // A row's disclosure chevron answers a click a little beside its 10 pt glyph, not only on it: the
            // topmost open row's is clicked 5 pt left of the glyph, then 3 pt below it; each click folds it (and a
            // second one opens it again).
            let content = app.window?.contentView
            @MainActor func topChevron() -> CGRect? {
                SidebarIndent.openChevrons.filter { $0.minY > 0 && $0.minX < sidebarWidth() }.min { $0.minY < $1.minY }
            }
            // Posted clicks reach only a key window (`NIU_SCREENSHOT_KEY=1`, which takes the keyboard): otherwise skipped.
            if let win = app.window, !win.isKeyWindow {
                print("switchwidths: SKIP the chevron clicks (the window is not key)")
            } else if let win = app.window, let content, let glyph = topChevron() {
                for (name, x, y) in [("on", glyph.midX, glyph.midY), ("left of", glyph.minX - 5, glyph.midY), ("below", glyph.midX, glyph.maxY + 3)] {
                    let p = NSPoint(x: x, y: content.bounds.height - y)
                    let before = main.toggleCount
                    clickAt(p, in: win)
                    try? await Task.sleep(for: .seconds(0.8))
                    let folded = main.toggleCount > before
                    check(folded, "a click \(name) the chevron's glyph folds the row")
                    if folded { clickAt(p, in: win); try? await Task.sleep(for: .seconds(0.8)) }
                }
            } else {
                check(false, "an open row's chevron is found")
            }
            print("switchwidths: " + (fails == 0 ? "all passed" : "\(fails) failed"))
            finishNow = true
        }
    }
}
