import AppKit
import SQLite3

/// `sidebar-jump`: a single click on a connection that is not connected, while another one is connected with its tree
/// open and a tab of it on screen, must change nothing in the sidebar's list but the selection band and the "current"
/// mark. 94 invented connections in six sections (Connected, then the five environments; the last, Production, holds
/// 43), connection A (an invented SQLite file with 60 tables) connected, its tree open and a table tab open. For
/// vertical and horizontal tabs, with the list scrolled to its end, to its middle and to its top, one disconnected row
/// in view is clicked (in the last section when the list is at its end) the way a click on it does
/// (`MainModel.rowClicked`, the list taking the focus), and the list is read before the click and on the next turn,
/// 100 ms and 700 ms after it: the rows drawn and where each is in the window, the row count, the document height,
/// the scroll offset, the clicked row's place, and what is open. Printing `jump: PASS|FAIL <what>` lines.
/// Run once per density (NIU_SCREENSHOT_SIDEBAR_DENSITY). NIU_SIDEBAR_JUMP_STAY=1 only sets it up, for clicking by hand.
extension ScreenshotRunner {
    /// Ends the run on the next frame (a scene that knows when it is done).
    static var finishNow = false

    static func sidebarJumpScene(app: AppDelegate, path: String) {
        let main = app.main
        setvbuf(stdout, nil, _IOLBF, 0)
        main.screenshot = false
        guard let dir = Paths.profile else { print("jump: FAIL no profile folder"); finishNow = true; return }
        // The invented connections: never opened (no connect is ever started for them).
        inventConnections(app)
        let file = dir.appendingPathComponent("jump-a.sqlite").path
        var db: OpaquePointer?
        if sqlite3_open(file, &db) == SQLITE_OK {
            let sql = (1...60).map { String(format: "CREATE TABLE IF NOT EXISTS invented_table_%02d (id INTEGER PRIMARY KEY, label TEXT);", $0) }.joined()
            sqlite3_exec(db, sql, nil, nil, nil)
            sqlite3_close(db)
        }
        var a = ConnectionConfig()
        a.name = "Invented archive"; a.kind = .sqlite; a.tag = .production; a.filePath = file
        // NIU_SIDEBAR_JUMP_PG=1: A is the PostgreSQL test server of NIU_MCP_PG_URL instead (several databases,
        // so a database section with Tables, Views and Functions folders, and the footer's database and schema
        // pickers), with 44 invented tables, 3 views and 12 functions added to its public schema (`niu_jump_…`), dropped at exit.
        var password: String?
        let env = ProcessInfo.processInfo.environment
        if env["NIU_SIDEBAR_JUMP_PG"] == "1", let text = env["NIU_MCP_PG_URL"], let u = URLComponents(string: text), let host = u.host {
            a = ConnectionConfig()
            a.kind = .postgres; a.name = "Invented shop"; a.tag = .production
            a.host = host; a.port = u.port ?? DBKind.postgres.defaultPort
            a.user = u.user ?? ""; a.database = String(u.path.dropFirst())
            password = u.password ?? ""
            var cc = a
            cc.password = password ?? ""
            let d = PostgresDriver(config: cc)
            guard (try? d.connect()) != nil else { print("jump: FAIL cannot reach the test server"); finishNow = true; return }
            let drop = (1...12).map { String(format: "DROP FUNCTION IF EXISTS public.niu_jump_fn_%02d(integer);", $0) }.joined()
                + (1...3).map { "DROP VIEW IF EXISTS public.niu_jump_view_\($0);" }.joined()
                + (1...44).map { String(format: "DROP TABLE IF EXISTS public.niu_jump_table_%02d;", $0) }.joined()
            _ = try? d.execute(drop)
            for i in 1...44 { _ = try? d.execute(String(format: "CREATE TABLE public.niu_jump_table_%02d (id serial PRIMARY KEY, label text)", i)) }
            for i in 1...3 { _ = try? d.execute(String(format: "CREATE VIEW public.niu_jump_view_%d AS SELECT id FROM public.niu_jump_table_%02d", i, i)) }
            for i in 1...12 { _ = try? d.execute(String(format: "CREATE FUNCTION public.niu_jump_fn_%02d(x integer) RETURNS integer LANGUAGE sql AS 'SELECT x + %d'", i, i)) }
            d.close()
            cleanups.append {
                guard (try? d.connect()) != nil else { return }
                _ = try? d.execute(drop)
                d.close()
            }
        }
        app.store.upsert(a)
        main.resort()
        let aRow = SidebarSelection.connection(a.id)
        let aKey = "c:" + a.id.uuidString
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("jump: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        func at(_ seconds: Double, _ run: @escaping () -> Void) {
            let t = Date().addingTimeInterval(seconds)
            after({ Date() >= t }, run)
        }
        func name(_ s: SidebarSelection) -> String {
            switch s {
            case .connection(let id): return id == a.id ? "A" : (app.store.connections.first { $0.id == id }?.name ?? "?")
            case .item(let id, let key): return (id == a.id ? "A" : "?") + "/" + (key.split(separator: "|").last.map(String.init) ?? key)
            }
        }

        /// What the list shows: the rows drawn (top to bottom, each with its middle's y in the window), the row count,
        /// the document height, the scroll offset, the list's frame in the window and what is open.
        struct Look: Equatable {
            var rows: [String]
            var count: Int
            var height: CGFloat
            var offset: CGFloat
            var frame: CGRect
            var insets: String
            var clickedY: CGFloat?
            var aOpen: Bool
            var collapsed: Int
            var aConnected: Bool
        }
        func look(_ clicked: SidebarSelection?) -> Look {
            // The rows wholly in view (what the person sees; the list also keeps a few made rows out of view, which it
            // may drop or make at any time).
            let order = (main.sidebarRowsInOrder?() ?? []).filter { main.sidebarRowVisible?($0) == true }
            let rows = order.map { r in "\(name(r))@\(main.sidebarRowY?(r).map { String(format: "%.1f", $0) } ?? "-")" }
            let o = main.sidebarOutline?()
            let sv = o?.enclosingScrollView
            return Look(rows: rows, count: o?.numberOfRows ?? -1, height: main.sidebarDocumentHeight?() ?? -1,
                        offset: main.sidebarScroll?.get()?.y ?? -9999, frame: sv.map { $0.convert($0.bounds, to: nil) } ?? .zero,
                        insets: sv.map { "\($0.contentInsets.top)/\($0.contentInsets.bottom)" } ?? "-",
                        clickedY: clicked.flatMap { main.sidebarRowY?($0) }, aOpen: main.isOpen(aKey), collapsed: main.collapsed.count,
                        aConnected: main.workspaces[a.id] != nil)
        }
        func describe(_ l: Look) -> String {
            "rows in view \(l.rows.count), list rows \(l.count), height \(l.height), offset \(l.offset), list frame y \(l.frame.minY) h \(l.frame.height), "
                + "insets \(l.insets), clicked y \(l.clickedY.map { String(format: "%.1f", $0) } ?? "not drawn"), A open \(l.aOpen), collapsed \(l.collapsed), A connected \(l.aConnected)"
        }
        func diff(_ x: Look, _ y: Look) -> String {
            var out: [String] = []
            if x.rows != y.rows {
                let first = (0..<min(x.rows.count, y.rows.count)).first { x.rows[$0] != y.rows[$0] } ?? min(x.rows.count, y.rows.count)
                out.append("rows in view differ from #\(first) (\(x.rows.count) → \(y.rows.count); first: \(x.rows.first ?? "-") → \(y.rows.first ?? "-"))")
            }
            if x.count != y.count { out.append("list rows \(x.count) → \(y.count)") }
            if abs(x.height - y.height) >= 0.01 { out.append("height \(x.height) → \(y.height)") }
            if x.offset != y.offset { out.append("offset \(x.offset) → \(y.offset)") }
            if x.frame != y.frame { out.append("list frame \(x.frame) → \(y.frame)") }
            if x.insets != y.insets { out.append("insets \(x.insets) → \(y.insets)") }
            if x.clickedY != y.clickedY { out.append("clicked y \(x.clickedY.map { "\($0)" } ?? "-") → \(y.clickedY.map { "\($0)" } ?? "-")") }
            if x.aOpen != y.aOpen || x.collapsed != y.collapsed { out.append("open: A \(x.aOpen) → \(y.aOpen), collapsed \(x.collapsed) → \(y.collapsed)") }
            if x.aConnected != y.aConnected { out.append("A connected \(x.aConnected) → \(y.aConnected)") }
            return out.isEmpty ? "identical" : out.joined(separator: "; ")
        }

        let cases: [(tabs: String, place: String)] = ["vertical", "horizontal"].flatMap { t in ["end", "middle", "top"].map { (t, $0) } }
        @MainActor func run(_ i: Int) {
            guard i < cases.count else {
                print("jump: opened or closed from the model \(main.toggleCount) time(s); sidebar health reports \(SidebarHealth.reports); rows the list could fold \(main.sidebarOutline?().map { SidebarHealth.expandableRows($0) } ?? -1)")
                print("jump: \(fails == 0 ? "all passed" : "\(fails) failed")")
                finishNow = true
                return
            }
            let (tabs, place) = cases[i]
            let label = "\(app.store.settings.sidebarDensity) \(tabs) tabs, list at its \(place)"
            app.store.settings.tabLayout = tabs
            // Working in A: its row selected, a table of it open.
            main.sidebarSelection = aRow
            main.select(aRow)
            if let ws = main.workspaces[a.id], ws.tabs.isEmpty, let t = ws.space.items.first { main.openItem(a.id, ws.space.key("table:\(t.id)")) }
            at(1.0) {
                guard let scroll = main.sidebarScroll else { check(false, "\(label): no list"); run(i + 1); return }
                switch place {
                case "end": scroll.set(CGPoint(x: 0, y: 1_000_000))
                case "middle": scroll.set(CGPoint(x: 0, y: ((main.sidebarDocumentHeight?() ?? 0) - (main.sidebarOutline?()?.enclosingScrollView?.contentView.bounds.height ?? 0)) / 2))
                default: scroll.set(CGPoint(x: 0, y: -1_000_000))
                }
                // At the top only A's tree may be in view: then the list goes down, 20 pt a step, just far enough to
                // show a connection that is not connected ("top" is then as near the top as such a click can be).
                @MainActor func disconnectedInView() -> Bool {
                    (main.sidebarRowsInOrder?() ?? []).contains { r in
                        if case .connection(let id) = r, main.workspaces[id] == nil, main.sidebarRowVisible?(r) == true { return true }
                        return false
                    }
                }
                @MainActor func nearTop(_ tries: Int) {
                    guard place == "top", tries > 0, !disconnectedInView(), let now = scroll.get() else { return }
                    scroll.set(CGPoint(x: 0, y: now.y + 20))
                    at(0.03) { nearTop(tries - 1) }
                }
                at(0.3) { nearTop(300) }
                at(place == "top" ? 4.0 : 1.0) {
                    // The row to click: a connection that is not connected, wholly in view, nearest the middle of the
                    // list (in the last section when the list is at its end).
                    let sv = main.sidebarOutline?()?.enclosingScrollView
                    let midY = sv.map { $0.convert($0.bounds, to: nil).midY } ?? 0
                    let last = Set(app.store.connections.filter { $0.tag == .production && $0.id != a.id }.map(\.id))
                    let candidates = (main.sidebarRowsInOrder?() ?? []).filter { r in
                        guard case .connection(let id) = r, main.workspaces[id] == nil, main.sidebarRowVisible?(r) == true else { return false }
                        return place != "end" || last.contains(id)
                    }
                    guard let target = candidates.min(by: { abs((main.sidebarRowY?($0) ?? 0) - midY) < abs((main.sidebarRowY?($1) ?? 0) - midY) }) else {
                        check(false, "\(label): no disconnected row in view to click"); run(i + 1); return
                    }
                    // Working in A's grid: the focus there, as after a click in a table (a click on the sidebar then
                    // moves the focus to the list).
                    var grid: GridTableView?
                    @MainActor func findGrid(_ v: NSView) { if grid == nil, let g = v as? GridTableView, !g.isHiddenOrHasHiddenAncestor { grid = g }; v.subviews.forEach(findGrid) }
                    if let c = app.window?.contentView { findGrid(c) }
                    if let g = grid { app.window?.makeFirstResponder(g) }
                    let before = look(target)
                    print("jump: \(label): before the click on \(name(target)) (focus in \(app.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nothing")): \(describe(before))")
                    if i == 0, let w = app.window { _ = photograph(w, to: path.replacingOccurrences(of: ".png", with: "-before.png")) }
                    if env["NIU_SIDEBAR_JUMP_REAL"] == "1", let w = app.window, let y = main.sidebarRowY?(target) {
                        // A real click, sent to the window (as the window server's events are), on the row's name.
                        let p = NSPoint(x: 90, y: y)
                        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                            if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                          windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                                          pressure: type == .leftMouseDown ? 1 : 0) { w.sendEvent(e) }
                        }
                    } else {
                        // What a click on the row does (SidebarRow's tap), without the event.
                        main.sidebarTakeFocus?()
                        main.rowTapped(target, clickCount: 1)
                    }
                    var looks: [(String, Look)] = []
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { looks.append(("next turn", look(target))) }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                        MainActor.assumeIsolated { looks.append(("100 ms", look(target))) }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
                        MainActor.assumeIsolated {
                            looks.append(("700 ms", look(target)))
                            check(main.sidebarSelection == target && main.selectedConnection == target.connectionID,
                                  "\(label): the click selects the row and makes it the current connection")
                            for (when, l) in looks {
                                let d = diff(before, l)
                                // The list's own rows and place: what must not change. (The list's frame and insets are
                                // reported apart: they are the window's, and explain a change of the rows' window y.)
                                let same = l.rows == before.rows && l.count == before.count && abs(l.height - before.height) < 0.01
                                    && l.offset == before.offset && l.clickedY == before.clickedY && l.aOpen && l.collapsed == before.collapsed
                                check(same, "\(label): \(when) after the click the list is as it was: \(d)")
                                if !same { print("jump:   \(when): \(describe(l))") }
                            }
                            if i == 0, let w = app.window { _ = photograph(w, to: path.replacingOccurrences(of: ".png", with: "-after.png")) }
                            run(i + 1)
                        }
                    }
                }
            }
        }

        if let password { main.connect(a, password: password, sshPassword: nil, save: false) } else { main.connect(a.id) }
        var readyAt: Date?
        after({ main.workspaces[a.id]?.state == .ready && { if readyAt == nil { readyAt = Date() }; return Date().timeIntervalSince(readyAt!) > 1.5 }() }) {
            print("jump: A connected, \(main.workspaces[a.id]?.space.items.count ?? -1) objects, \(app.store.connections.count) connections, \(main.workspaces[a.id]?.databases.count ?? 0) databases, schema \(main.workspaces[a.id]?.space.currentSchema ?? "-")")
            // NIU_SIDEBAR_JUMP_STAY=1: set up only (A selected, a table of it open) and leave the window to the person,
            // to click by hand; the run ends when the app is quit.
            if env["NIU_SIDEBAR_JUMP_STAY"] == "1" {
                main.sidebarSelection = aRow
                main.select(aRow)
                if let ws = main.workspaces[a.id], ws.tabs.isEmpty, let t = ws.space.items.first { main.openItem(a.id, ws.space.key("table:\(t.id)")) }
                print("jump: ready for clicks by hand; quit the app (⌘Q) when done")
                return
            }
            run(0)
        }
    }
}
