import AppKit
import SQLite3

/// `sidebar-click`: a click on another connection's row while working in one. Connection A (an invented SQLite file
/// with 45 tables, connected, a table of it open and the focus in its grid) is the one being worked in; B is a
/// connection further down (the last section), not connected. Printing `click: PASS|FAIL <what>` lines.
/// Posted clicks are acted on only by a window that is really key, which a run started in the background does not get
/// (`NIU_SIDEBAR_CLICK_FRONT=1`, launched through LaunchServices, asks for it; the system usually refuses). Then:
/// 1. a single real click on B selects it, and nothing opens or closes: A stays open, B's row stays where it was (its y
///    in the window), and the list does not scroll; 2. a double-click on B connects B, not another connection.
/// Otherwise (the usual case) the click is what the row's tap does, without the event (`MainModel.rowTapped`, the
/// list taking the focus), and: nothing opens or closes, the list does not scroll, B stays where it was; the list
/// has no row it could open or close by itself; a click counted 2 on another row only selects it; and a double-click on
/// B (the row's tap with click counts 1 then 2, `MainModel.rowTapped`) connects B, which moves to Connected and is kept
/// under the pointer while it moves.
extension ScreenshotRunner {
    static func sidebarClickScene(app: AppDelegate, path: String) {
        let main = app.main
        setvbuf(stdout, nil, _IOLBF, 0)
        addFakeConnections(app)
        main.screenshot = false
        guard let dir = Paths.profile else { print("click: FAIL no profile folder"); return }
        func database(_ name: String, tables: Int) -> String {
            let file = dir.appendingPathComponent(name).path
            var db: OpaquePointer?
            guard sqlite3_open(file, &db) == SQLITE_OK else { return file }
            defer { sqlite3_close(db) }
            let sql = (1...tables).map { String(format: "CREATE TABLE IF NOT EXISTS invented_table_%02d (id INTEGER PRIMARY KEY, label TEXT);", $0) }.joined()
            sqlite3_exec(db, sql, nil, nil, nil)
            return file
        }
        var a = ConnectionConfig(), b = ConnectionConfig()
        a.name = "Aa invented archive"; a.kind = .sqlite; a.tag = .local; a.filePath = database("click-a.sqlite", tables: 45)
        b.name = "Zz invented notes"; b.kind = .sqlite; b.tag = .production; b.filePath = database("click-b.sqlite", tables: 3)
        app.store.upsert(a)
        app.store.upsert(b)
        main.resort()
        let aRow = SidebarSelection.connection(a.id), bRow = SidebarSelection.connection(b.id)
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("click: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }

        func outline() -> NSOutlineView? {
            guard let w = app.window else { return nil }
            var all: [NSOutlineView] = []
            func walk(_ v: NSView) { if let o = v as? NSOutlineView, !o.isHiddenOrHasHiddenAncestor { all.append(o) }; v.subviews.forEach(walk) }
            if let c = w.contentView { walk(c) }
            return all.min { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
        }
        func anchor(_ value: SidebarSelection) -> RowAnchorView? {
            guard let c = app.window?.contentView else { return nil }
            var found: RowAnchorView?
            func walk(_ v: NSView) {
                if found == nil, let r = v as? RowAnchorView, r.value == value, r.window != nil, !r.isHiddenOrHasHiddenAncestor { found = r }
                v.subviews.forEach(walk)
            }
            walk(c)
            return found
        }
        func y(_ value: SidebarSelection) -> CGFloat? { anchor(value).map { $0.convert($0.bounds, to: nil).midY } }
        func offset() -> CGFloat { outline()?.enclosingScrollView?.contentView.bounds.origin.y ?? -1 }
        func rows() -> Int { outline()?.numberOfRows ?? -1 }
        func at(_ seconds: Double, _ run: @escaping () -> Void) {
            let t = Date().addingTimeInterval(seconds)
            after({ Date() >= t }, run)
        }
        func point(_ value: SidebarSelection) -> NSPoint? {
            guard let r = anchor(value).map({ $0.convert($0.bounds, to: nil) }) else { return nil }
            return NSPoint(x: r.minX + min(60, r.width / 2), y: r.midY)
        }
        // NIU_SIDEBAR_CLICK_SEND=1: the events go straight to the application (`NSApp.sendEvent`), not through the
        // window server's queue.
        let send = ProcessInfo.processInfo.environment["NIU_SIDEBAR_CLICK_SEND"] == "1"
        func click(at p: NSPoint, count: Int) {
            guard let w = app.window else { return }
            if send {
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                  windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: count,
                                                  pressure: type == .leftMouseDown ? 1 : 0) {
                        // Through the application, as the event queue hands it over (the row's tap reads the click
                        // count from `NSApp.currentEvent`); printed so a run says what the tap could read.
                        NSApp.sendEvent(e)
                        if type == .leftMouseUp { print("click: sent count \(count); current event after it: \(NSApp.currentEvent.map { "\($0.type.rawValue) count \($0.type == .leftMouseUp || $0.type == .leftMouseDown ? $0.clickCount : -1)" } ?? "none")") }
                    }
                }
                return
            }
            post(.leftMouseDown, at: p, in: w, clicks: count)
            post(.leftMouseUp, at: p, in: w, clicks: count)
        }
        func ready(_ id: UUID) -> Bool { main.workspaces[id]?.state == .ready }
        func tablesUnderA() -> Int {
            guard let o = outline() else { return -1 }
            // The rows drawn for A's tables (their anchors carry A's id).
            var n = 0
            func walk(_ v: NSView) {
                if let r = v as? RowAnchorView, case .item(let id, _) = r.value, id == a.id, r.window != nil { n += 1 }
                v.subviews.forEach(walk)
            }
            walk(o)
            return n
        }

        // Posted clicks are acted on only in a window that is really key: launched in front through LaunchServices
        // (`open`, with NIU_SIDEBAR_CLICK_FRONT=1) the app takes the focus for the clicks; otherwise they are not
        // judged.
        let front = ProcessInfo.processInfo.environment["NIU_SIDEBAR_CLICK_FRONT"] == "1"
        if front { at(0.3) { NSApp.activate(ignoringOtherApps: true); app.window?.makeKeyAndOrderFront(nil) } }
        // A: connected and worked in (selected, a table of it open).
        main.connect(a.id)
        var readyAt: Date?
        after({ ready(a.id) && { if readyAt == nil { readyAt = Date() }; return Date().timeIntervalSince(readyAt!) > 1.5 }() }) {
            main.sidebarSelection = aRow
            main.select(aRow)
            if let ws = main.workspaces[a.id], let t = ws.space.items.first { main.openItem(a.id, ws.space.key("table:\(t.id)")) }
            at(1.0) {
                print("click: sidebar rows \(rows()), A's tables in the list: \(main.workspaces[a.id]?.space.items.count ?? -1)")
                // B in view, low in the list, with A's tables above it on screen: scroll down half a screen at a
                // time until B's row is drawn, then put it three quarters down.
                @MainActor func place(_ tries: Int) {
                    guard let o = outline(), let scroll = o.enclosingScrollView else { return }
                    let visible = scroll.contentView.bounds.height
                    if let p = anchor(bRow) {
                        let rowY = p.convert(p.bounds, to: o).midY
                        scroll.contentView.scroll(to: NSPoint(x: 0, y: max(0, rowY - visible * 0.75)))
                        scroll.reflectScrolledClipView(scroll.contentView)
                        return
                    }
                    guard tries > 0 else { return }
                    scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.contentView.bounds.minY + visible * 0.5))
                    scroll.reflectScrolledClipView(scroll.contentView)
                    at(0.15) { place(tries - 1) }
                }
                place(30)
                at(5.0) {
                    let before = (y: y(bRow), offset: offset(), rows: rows(), open: main.isOpen("c:" + a.id.uuidString))
                    check(before.y != nil && before.open && (main.workspaces[a.id]?.space.items.count ?? 0) >= 40,
                          "before: B's row is in view, A (above it) is open with its tables (\(tablesUnderA()) of them on screen)")
                    if let w = app.window { _ = photograph(w, to: path.replacingOccurrences(of: ".png", with: "-before.png")) }
                    guard point(bRow) != nil else { print("click: \(fails + 1) failed"); return }
                    if front { NSApp.activate(ignoringOtherApps: true); app.window?.makeKeyAndOrderFront(nil) }
                    let asked = Date()
                    after({ (NSApp.isActive && app.window?.isKeyWindow == true) || Date().timeIntervalSince(asked) > 3 || !front }) {
                    guard let w = app.window, (NSApp.isActive && w.isKeyWindow) || ProcessInfo.processInfo.environment["NIU_SIDEBAR_CLICK_ANYWAY"] == "1",
                          let p = point(bRow) else {
                        print("click: INFO real clicks not judged: the app is not active with its window key (front \(front))")
                        // What a click on B's row does (SidebarRow's tap), without the event.
                        let toggles = main.toggleCount
                        // Working in A: the focus in its grid, as after a click in a table.
                        var grid: GridTableView?
                        @MainActor func findGrid(_ v: NSView) { if grid == nil, let g = v as? GridTableView { grid = g }; v.subviews.forEach(findGrid) }
                        if let c = app.window?.contentView { findGrid(c) }
                        if let g = grid { app.window?.makeFirstResponder(g) }
                        print("click: focus before: \(app.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "none")")
                        if let o = outline() { app.window?.makeFirstResponder(o) }
                        main.sidebarTakeFocus?()
                        main.rowTapped(bRow, clickCount: 1)
                        let expandable = outline().map { SidebarHealth.expandableRows($0) } ?? -1
                        let firstResponder = app.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "none"
                        at(0.8) {
                            print("click: first responder after the focus: \(firstResponder)")
                            check(main.isOpen("c:" + a.id.uuidString) && rows() == before.rows && main.toggleCount == toggles,
                                  "selecting B (as a click does) closes nothing: A open, rows \(before.rows) → \(rows()), \(main.toggleCount - toggles) toggle(s)")
                            check(offset() == before.offset, "…the list did not scroll (\(before.offset) → \(offset()))")
                            let afterY = y(bRow)
                            check(afterY != nil && abs((afterY ?? 0) - (before.y ?? 0)) < 0.5,
                                  "…B's row is where it was (y \(before.y.map { Int($0) } ?? -1) → \(afterY.map { Int($0) } ?? -1))")
                            check(expandable == 0, "the list's outline view has no row it could open or close by itself (\(expandable))")
                            if let w = app.window { _ = photograph(w, to: path.replacingOccurrences(of: ".png", with: "-selected.png")) }
                            // A double-click on B (its second click counted 2): B connects, and once connected moves
                            // to Connected, where it is in view.
                            // A second click (click count 2) on another row is a click on that row: it selects it.
                            main.rowTapped(aRow, clickCount: 2)
                            check(main.sidebarSelection == aRow && main.workspaces.count == 1, "a click counted 2 on a row other than the first click's only selects it")
                            main.rowTapped(bRow, clickCount: 1)
                            main.rowTapped(bRow, clickCount: 2)
                            after({ main.workspaces[b.id]?.state != .connecting }) {
                              at(0.8) {
                                check(main.workspaces[b.id] != nil && main.isOpen("c:" + a.id.uuidString),
                                      "a double-click on B connects it (moved to Connected) and A stays open")
                                check(main.sidebarRowVisible?(bRow) == true && main.sidebarSelection == bRow,
                                      "…and B, connected, is in view and selected")
                                if let w = app.window { _ = photograph(w, to: path.replacingOccurrences(of: ".png", with: "-held.png")) }
                                print("click: \(fails == 0 ? "all passed" : "\(fails) failed")")
                              }
                            }
                        }
                        return
                    }
                    // 1. One click on B.
                    let name: @MainActor @Sendable (SidebarSelection?) -> String = { s in s.map { $0 == aRow ? "A" : $0 == bRow ? "B" : "A's table" } ?? "nothing" }
                    let clickedAt = Date()
                    var seen: [String] = []
                    let watch = Timer(timeInterval: 0.01, repeats: true) { _ in
                        MainActor.assumeIsolated {
                            let now = "\(name(main.sidebarSelection))/\(main.selectedConnection == a.id ? "A" : main.selectedConnection == b.id ? "B" : "-")"
                            if seen.last?.hasSuffix(now) != true { seen.append("\(Int(Date().timeIntervalSince(clickedAt) * 1000)) ms \(now)") }
                        }
                    }
                    RunLoop.main.add(watch, forMode: .common)
                    if let w = app.window {
                        var chain: [String] = []
                        var v = w.contentView?.superview?.hitTest(p)
                        while let x = v, chain.count < 8 { chain.append(String(describing: type(of: x))); v = x.superview }
                        print("click: under the pointer: \(chain.joined(separator: " < ")); first responder \(w.firstResponder.map { String(describing: type(of: $0)) } ?? "none"); key \(w.isKeyWindow)")
                    }
                    click(at: p, count: 1)
                    at(2.5) {
                        watch.invalidate()
                        print("click: selection/current connection after the click: \(seen.joined(separator: ", ")); first responder \(app.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "none"), outline selected row \(outline()?.selectedRow ?? -9)")
                        let afterY = y(bRow)
                        check(main.sidebarSelection == bRow, "one click selects B (selected: \(main.sidebarSelection.map { $0 == aRow ? "A" : $0 == bRow ? "B" : "\($0)" } ?? "nothing"))")
                        check(main.isOpen("c:" + a.id.uuidString) && rows() == before.rows,
                              "…and closes nothing: A is still open, the list has the same rows (\(before.rows) → \(rows()))")
                        check(offset() == before.offset, "…the list did not scroll (\(before.offset) → \(offset()))")
                        check(afterY != nil && abs((afterY ?? 0) - (before.y ?? 0)) < 0.5,
                              "…B's row is where it was (y \(before.y.map { Int($0) } ?? -1) → \(afterY.map { Int($0) } ?? -1))")
                        check(main.workspaces[b.id] == nil, "…and B is not connected by one click")
                        if let w = app.window { _ = photograph(w, to: path.replacingOccurrences(of: ".png", with: "-clicked.png")) }
                        // 2. A double-click on the same point.
                        at(0.6) {
                            let before2 = y(bRow)
                            check(before2 != nil && abs((before2 ?? 0) - p.y) < 0.5, "B's row is still under the pointer before the double-click")
                            click(at: p, count: 1)
                            at(0.12) {
                                click(at: p, count: 2)
                                var bReadyAt: Date?
                                after({ ready(b.id) && { if bReadyAt == nil { bReadyAt = Date() }; return Date().timeIntervalSince(bReadyAt!) > 1.5 }() }) {
                                    let others = main.workspaces.keys.filter { $0 != a.id && $0 != b.id }.count
                                    check(ready(b.id) && others == 0, "a double-click on B connects B and no other connection (\(others) other)")
                                    check(main.isOpen("c:" + a.id.uuidString), "…and A is still open")
                                    check(main.sidebarSelection == bRow, "…and B is the selected row")
                                    if let w = app.window { _ = photograph(w, to: path.replacingOccurrences(of: ".png", with: "-connected.png")) }
                                    print("click: \(fails == 0 ? "all passed" : "\(fails) failed")")
                                }
                            }
                        }
                    }
                    }
                }
            }
        }
    }
}
