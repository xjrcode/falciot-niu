import AppKit
import CoreGraphics
import QuartzCore

/// `table-perf` (needs NIU_MCP_PG_URL, the PostgreSQL test server): wide tables of invented rows, made in the test
/// database and dropped at exit, opened as a table tab, and measured. Printing `perf:` lines (numbers only).
/// - `niu_perf_orders`: 50 columns (enums, foreign keys, varchar, numeric, timestamptz, boolean; the right half
///   mostly NULL), 12,000 rows, 300 a page; four tables reference it (the Row panel's "Referenced by").
/// - `niu_perf_wide`: 250 columns of mixed types (long text, JSONB of about 1.5 KB, arrays, NULL-heavy columns,
///   numerics, timestamps), 1,000 rows, 1,000 a page.
/// - `niu_perf_erp`: an ERP record as an API returns it (a Business Central entity), 300 columns, 500 rows, all on one
///   page: dates, long text, booleans, numbers of every kind, and a foreign key on every other column (to three
///   lookup tables); two tables reference it.
/// NIU_TABLE_PERF picks them ("orders", "wide", "erp", comma-separated; "orders,wide" the default).
/// For each: horizontal and vertical scroll steps (one per run-loop turn, each timed to the drawn window), cells in view
/// missing or drawn without their text after a step; a horizontal and a vertical trackpad fling (scroll-wheel events
/// with gesture and momentum phases, one per frame, handled by the grid's scroll view itself), counting the turns where
/// a cell in view has no text drawn; selecting a row with the Row panel open; scrolling the panel; and vertical steps
/// with a row selected, the panel open and then closed, with how often the panel's views were evaluated meanwhile.
extension ScreenshotRunner {
    static func tablePerfScene(app: AppDelegate, path: String) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let env = ProcessInfo.processInfo.environment
        guard let text = env["NIU_MCP_PG_URL"], let u = URLComponents(string: text), let host = u.host else {
            print("perf: FAIL needs NIU_MCP_PG_URL"); finishNow = true; return
        }
        let main = app.main
        main.screenshot = false
        var c = ConnectionConfig()
        c.kind = .postgres; c.name = "Invented perf"; c.tag = .staging
        c.host = host; c.port = u.port ?? DBKind.postgres.defaultPort
        c.user = u.user ?? ""; c.database = String(u.path.dropFirst())
        let password = u.password ?? ""
        var cc = c
        cc.password = password
        let d = PostgresDriver(config: cc)
        guard (try? d.connect()) != nil else { print("perf: FAIL cannot reach the test server"); finishNow = true; return }
        let which = (env["NIU_TABLE_PERF"] ?? "orders,wide").split(separator: ",").map(String.init)
        let drop = "DROP TABLE IF EXISTS " + (1...4).map { "niu_perf_child_\($0)" }.joined(separator: ", ")
            + ", niu_perf_erp_child_1, niu_perf_erp_child_2, niu_perf_erp, niu_perf_orders, niu_perf_wide, " + (1...3).map { "niu_perf_lookup_\($0)" }.joined(separator: ", ") + " CASCADE;"
            + "DROP TYPE IF EXISTS niu_perf_state, niu_perf_level CASCADE;"
        _ = try? d.execute(drop)
        let t0 = Date()
        if which.contains("orders") {
            _ = try? d.execute("CREATE TYPE niu_perf_state AS ENUM ('draft', 'open', 'packed', 'shipped', 'delivered', 'returned', 'cancelled')")
            _ = try? d.execute("CREATE TYPE niu_perf_level AS ENUM ('low', 'medium', 'high', 'urgent')")
            for k in 1...3 {
                _ = try? d.execute("CREATE TABLE niu_perf_lookup_\(k) (id serial PRIMARY KEY, label text)")
                _ = try? d.execute("INSERT INTO niu_perf_lookup_\(k) (label) SELECT 'invented label ' || g FROM generate_series(1, 200) g")
            }
            // 49 columns after the id, in a repeating pattern: enum, varchar, foreign key, numeric, timestamptz,
            // boolean, varchar. The right half (from column 26) is mostly NULL.
            let pattern = ["e", "v", "f", "n", "t", "b", "v"]
            var defs: [String] = [], exprs: [String] = [], names: [String] = []
            for i in 1...49 {
                let kind = pattern[(i - 1) % pattern.count], name = "c\(i)_\(kind)"
                names.append(name)
                switch kind {
                case "e":
                    let level = i % 2 == 0
                    defs.append("\(name) \(level ? "niu_perf_level" : "niu_perf_state")")
                    exprs.append(level ? "(ARRAY['low','medium','high','urgent'])[1 + (g + \(i)) % 4]::niu_perf_level"
                                       : "(ARRAY['draft','open','packed','shipped','delivered','returned','cancelled'])[1 + (g + \(i)) % 7]::niu_perf_state")
                case "f":
                    defs.append("\(name) integer REFERENCES niu_perf_lookup_\(1 + i % 3)(id)")
                    exprs.append("1 + (g * \(i)) % 200")
                case "n": defs.append("\(name) numeric(12,2)"); exprs.append("((g * \(i)) % 100000) / 100.0")
                case "t": defs.append("\(name) timestamptz"); exprs.append("timestamptz '2026-01-01 00:00:00+00' + ((g * \(i)) % 500000) * interval '1 minute'")
                case "b": defs.append("\(name) boolean"); exprs.append("(g + \(i)) % 2 = 0")
                default: defs.append("\(name) varchar(120)"); exprs.append("'invented ' || left(md5((g * \(i))::text), 18 + \(i) % 20)")
                }
                if i > 25 { exprs[exprs.count - 1] = "CASE WHEN (g + \(i)) % 10 = 0 THEN \(exprs[exprs.count - 1]) END" }
            }
            _ = try? d.execute("CREATE TABLE niu_perf_orders (id serial PRIMARY KEY, \(defs.joined(separator: ", ")))")
            _ = try? d.execute("INSERT INTO niu_perf_orders (\(names.joined(separator: ", "))) SELECT \(exprs.joined(separator: ", ")) FROM generate_series(1, 12000) g")
            for k in 1...4 {
                _ = try? d.execute("CREATE TABLE niu_perf_child_\(k) (id serial PRIMARY KEY, order_id integer REFERENCES niu_perf_orders(id), note text)")
                _ = try? d.execute("INSERT INTO niu_perf_child_\(k) (order_id, note) SELECT 1 + g % 12000, 'invented note ' || g FROM generate_series(1, 3000) g")
                _ = try? d.execute("CREATE INDEX ON niu_perf_child_\(k) (order_id)")
            }
        }
        if which.contains("erp") {
            for k in 1...3 {
                _ = try? d.execute("CREATE TABLE IF NOT EXISTS niu_perf_lookup_\(k) (id serial PRIMARY KEY, label text)")
                _ = try? d.execute("INSERT INTO niu_perf_lookup_\(k) (label) SELECT 'invented label ' || g FROM generate_series(1, 200) g")
            }
            // 299 columns after the id. Every other one is a foreign key; the rest, a pattern of eight: date, long
            // text (200 to 1,200 characters), boolean, decimal, integer, timestamptz, code, short text.
            var defs: [String] = [], exprs: [String] = [], names: [String] = []
            for i in 1...299 {
                let name = "f\(i)"
                names.append(name)
                if i % 2 == 0 {
                    defs.append("\(name) integer REFERENCES niu_perf_lookup_\(1 + i % 3)(id)"); exprs.append("1 + (g * \(i)) % 200")
                    continue
                }
                switch (i / 2) % 8 {
                case 0: defs.append("\(name) date"); exprs.append("date '2026-01-01' + (g * \(i)) % 900")
                case 1: defs.append("\(name) text"); exprs.append("repeat('invented words of a long description ', 5 + (g + \(i)) % 30)")
                case 2: defs.append("\(name) boolean"); exprs.append("(g + \(i)) % 2 = 0")
                case 3: defs.append("\(name) numeric(38,20)"); exprs.append("(g * \(i)) / 7.0")
                case 4: defs.append("\(name) integer"); exprs.append("g * \(i)")
                case 5: defs.append("\(name) timestamptz"); exprs.append("timestamptz '2026-01-01 00:00:00+00' + (g * \(i)) * interval '1 minute'")
                case 6: defs.append("\(name) varchar(20)"); exprs.append("'C' || lpad(((g * \(i)) % 99999)::text, 5, '0')")
                default: defs.append("\(name) varchar(100)"); exprs.append("'invented ' || left(md5((g * \(i))::text), 10 + \(i) % 20)")
                }
            }
            _ = try? d.execute("CREATE TABLE niu_perf_erp (id serial PRIMARY KEY, \(defs.joined(separator: ", ")))")
            _ = try? d.execute("INSERT INTO niu_perf_erp (\(names.joined(separator: ", "))) SELECT \(exprs.joined(separator: ", ")) FROM generate_series(1, 500) g")
            for k in 1...2 {
                _ = try? d.execute("CREATE TABLE niu_perf_erp_child_\(k) (id serial PRIMARY KEY, erp_id integer REFERENCES niu_perf_erp(id), note text)")
                _ = try? d.execute("INSERT INTO niu_perf_erp_child_\(k) (erp_id, note) SELECT 1 + g % 500, 'invented note ' || g FROM generate_series(1, 2000) g")
            }
        }
        if which.contains("wide") {
            // 250 columns, a pattern of ten: long text, JSONB, integer array, text array, numeric, timestamptz,
            // boolean, NULL-heavy text, short varchar, bigint.
            var defs: [String] = [], exprs: [String] = [], names: [String] = []
            for i in 1...250 {
                let k = (i - 1) % 10, name = "w\(i)"
                names.append(name)
                switch k {
                case 0: defs.append("\(name) text"); exprs.append("repeat(md5((g + \(i))::text), 20)")
                case 1: defs.append("\(name) jsonb"); exprs.append("(SELECT jsonb_agg(jsonb_build_object('k', s, 'v', md5((g * s + \(i))::text))) FROM generate_series(1, 25) s)")
                case 2: defs.append("\(name) integer[]"); exprs.append("ARRAY[g, g + \(i), g * 2, \(i)]")
                case 3: defs.append("\(name) text[]"); exprs.append("ARRAY['invented', left(md5(g::text), 8), 'value \(i)']")
                case 4: defs.append("\(name) numeric(14,4)"); exprs.append("(g * \(i)) / 7.0")
                case 5: defs.append("\(name) timestamptz"); exprs.append("timestamptz '2026-01-01 00:00:00+00' + (g * \(i)) * interval '1 minute'")
                case 6: defs.append("\(name) boolean"); exprs.append("(g + \(i)) % 3 = 0")
                case 7: defs.append("\(name) text"); exprs.append("CASE WHEN (g + \(i)) % 15 = 0 THEN 'rare invented value' END")
                case 8: defs.append("\(name) varchar(40)"); exprs.append("'v' || (g % 1000)")
                default: defs.append("\(name) bigint"); exprs.append("g::bigint * \(i)")
                }
            }
            _ = try? d.execute("CREATE TABLE niu_perf_wide (id serial PRIMARY KEY, \(defs.joined(separator: ", ")))")
            _ = try? d.execute("INSERT INTO niu_perf_wide (\(names.joined(separator: ", "))) SELECT \(exprs.joined(separator: ", ")) FROM generate_series(1, 1000) g")
        }
        _ = try? d.execute("ANALYZE")
        print(String(format: "perf: invented tables made in %.1f s", Date().timeIntervalSince(t0)))
        d.close()
        cleanups.append {
            guard (try? d.connect()) != nil else { return }
            _ = try? d.execute(drop)
            d.close()
        }

        app.store.upsert(c)
        main.resort()
        main.connect(c, password: password, sshPassword: nil, save: false)
        let watch = MainStallWatch.shared
        watch.start()

        func at(_ seconds: Double, _ run: @escaping () -> Void) {
            let t = Date().addingTimeInterval(seconds)
            after({ Date() >= t }, run)
        }
        func stats(_ ms: [Double]) -> String {
            let s = ms.sorted()
            guard !s.isEmpty else { return "no steps" }
            return String(format: "%d steps, median %.1f ms, p95 %.1f ms, max %.1f ms, over 16.7 ms: %d", s.count, s[s.count / 2],
                          s[min(s.count - 1, Int(Double(s.count) * 0.95))], s.last ?? 0, s.filter { $0 > 16.7 }.count)
        }
        func grid() -> GridTableView? {
            var found: [GridTableView] = []
            func walk(_ v: NSView) { if let t = v as? GridTableView, !t.isHiddenOrHasHiddenAncestor { found.append(t) }; v.subviews.forEach(walk) }
            if let content = app.window?.contentView { walk(content) }
            return found.max { $0.visibleRect.width * $0.visibleRect.height < $1.visibleRect.width * $1.visibleRect.height }
        }
        /// Cells in view: missing (no view), and shown without their text (a view whose text is not drawn yet), with
        /// which cells those are (a cell still without its text a turn later went through a commit without it).
        func blank(_ t: NSTableView) -> (missing: Int, blank: Int, checked: Int, ids: Set<ObjectIdentifier>) {
            let vis = t.visibleRect
            let rows = t.rows(in: vis)
            var missing = 0, blank = 0, checked = 0, ids = Set<ObjectIdentifier>()
            // The row shows its cells (`GridRowView`); `ids` are the rows with a cell not drawn yet.
            for col in t.columnIndexes(in: vis) {
                let id = t.tableColumns[col].identifier.rawValue
                for r in rows.location..<(rows.location + rows.length) {
                    checked += 1
                    guard let rv = t.rowView(atRow: r, makeIfNecessary: false) as? GridRowView, let cell = rv.cellState(id) else { missing += 1; continue }
                    if !cell.string.isEmpty && (cell.drawn != cell.string || cell.pending) { blank += 1; ids.insert(ObjectIdentifier(rv)) }
                }
            }
            return (missing, blank, checked, ids)
        }
        /// Responsive scrolling: whether the grid takes part, its prepared area against what is in view, and the cells
        /// made but not drawn: in view, and in the prepared area out of view (a scroll that the system moves without the
        /// main thread shows those as they are).
        func prepared(_ t: NSTableView) -> String {
            let vis = t.visibleRect, prep = t.preparedContentRect
            var made = 0, undrawnIn = 0, undrawnOut = 0, outside = 0
            let rows = t.rows(in: prep.union(vis)), cols = t.columnIndexes(in: prep.union(vis))
            for r in rows.location..<(rows.location + rows.length) {
                for col in cols {
                    guard let rv = t.rowView(atRow: r, makeIfNecessary: false) as? GridRowView,
                          let cell = rv.cellState(t.tableColumns[col].identifier.rawValue) else { continue }
                    made += 1
                    let inView = t.frameOfCell(atColumn: col, row: r).intersects(vis)
                    if !inView { outside += 1 }
                    if !cell.string.isEmpty && (cell.drawn != cell.string || cell.pending) { if inView { undrawnIn += 1 } else { undrawnOut += 1 } }
                }
            }
            return String(format: "responsive scrolling %@; in view %.0f×%.0f at %.0f,%.0f; prepared %.0f×%.0f at %.0f,%.0f; cells made %d (out of view %d), not drawn in view %d, out of view %d",
                          type(of: t).isCompatibleWithResponsiveScrolling ? "allowed" : "off", vis.width, vis.height, vis.minX, vis.minY,
                          prep.width, prep.height, prep.minX, prep.minY, made, outside, undrawnIn, undrawnOut)
        }
        func panelScroll(besides t: NSTableView) -> NSScrollView? {
            guard let content = app.window?.contentView, let gridScroll = t.enclosingScrollView else { return nil }
            let gridFrame = gridScroll.convert(gridScroll.bounds, to: nil)
            var found: [NSScrollView] = []
            func walk(_ v: NSView) {
                if let s = v as? NSScrollView, s !== gridScroll, !s.isHiddenOrHasHiddenAncestor {
                    let f = s.convert(s.bounds, to: nil)
                    if f.minX >= gridFrame.maxX - 2, !(s.documentView is NSTableView) { found.append(s) }
                }
                v.subviews.forEach(walk)
            }
            walk(content)
            return found.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
        }

        /// Steps through `points`, one per run-loop turn, each timed to the drawn window.
        func steps(_ t: NSTableView, _ clip: NSClipView, _ points: [NSPoint], _ label: String, _ then: @escaping ([Double], Int, Int, Int) -> Void) {
            PerfProbe.scrollSteps(clip, points, label: label, check: nil) { ms, _, _ in then(ms, 0, 0, 0) }
        }
        /// Steps through `points` like `steps`, counting cells in view that are missing or show no text: right after
        /// the step's display, and after every run-loop turn once Core Animation has committed it (what is on screen).
        func stepsChecked(_ t: NSTableView, _ clip: NSClipView, _ points: [NSPoint], _ label: String, _ then: @escaping ([Double], Int, Int, Int, String) -> Void) {
            var ms: [Double] = [], missing = 0, blanks = 0, checked = 0
            var turns = 0, blankTurns = 0, worst = 0, stayed = 0, stayedMost = 0, prev = Set<ObjectIdentifier>()
            let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { _, _ in
                MainActor.assumeIsolated {
                    turns += 1
                    let b = blank(t)
                    if b.blank > 0 { blankTurns += 1; worst = max(worst, b.blank) }
                    let kept = b.ids.intersection(prev).count
                    if kept > 0 { stayed += 1; stayedMost = max(stayedMost, kept) }
                    prev = b.ids
                }
            }
            if let observer { CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes) }
            let w = clip.window
            watch.label = label
            watch.threshold = 0
            @MainActor func step(_ k: Int) {
                guard k < points.count else {
                    if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
                    let turnsMs = watch.stalls.filter { $0.label == label }.map(\.ms)
                    watch.threshold = 0.1
                    watch.label = "idle"
                    return then(ms, missing, blanks, checked, "at the end of a turn: \(blankTurns) of \(turns) turns with a cell in view whose text is not rendered yet (most at once \(worst)), \(stayed) turns with such a cell still so from the turn before, through a commit (most \(stayedMost)); whole run-loop turns (layout, drawing, commit) \(stats(turnsMs))")
                }
                let t0 = CFAbsoluteTimeGetCurrent()
                clip.scroll(to: points[k])
                clip.enclosingScrollView?.reflectScrolledClipView(clip)
                w?.contentView?.layoutSubtreeIfNeeded()
                w?.displayIfNeeded()
                ms.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                let b = blank(t)
                missing += b.missing; blanks += b.blank; checked += b.checked
                DispatchQueue.main.async { MainActor.assumeIsolated { step(k + 1) } }
            }
            step(0)
        }

        /// A trackpad fling over the grid: scroll-wheel events with gesture phases (a short drag), then momentum
        /// (decaying), one every 16 ms, handed to the grid's scroll view. After every run-loop turn (once Core
        /// Animation has committed it), the cells in view whose text is not drawn are counted.
        let phases = env["NIU_FLING_PHASES"] == "1"
        func fling(_ t: NSTableView, horizontal: Bool, label: String, _ then: @escaping () -> Void) {
            guard let scroll = t.enclosingScrollView else { return then() }
            var events: [(delta: Double, phase: Int64, momentum: Int64)] = [(0, 1, 0)]
            events += Array(repeating: (-45.0, 2, 0), count: 8)
            events.append((0, 4, 0))
            var v = -140.0
            events.append((v, 0, 1))
            while abs(v) > 1 { v *= 0.95; events.append((v, 0, 2)) }
            events.append((0, 0, 3))
            var turns = 0, blankTurns = 0, worstBlank = 0, missingTurns = 0, stayed = 0, stayedMost = 0, prev = Set<ObjectIdentifier>()
            let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, CFIndex.max) { _, _ in
                MainActor.assumeIsolated {
                    turns += 1
                    let b = blank(t)
                    if b.blank > 0 { blankTurns += 1; worstBlank = max(worstBlank, b.blank) }
                    if b.missing > 0 { missingTurns += 1 }
                    let kept = b.ids.intersection(prev).count
                    if kept > 0 { stayed += 1; stayedMost = max(stayedMost, kept) }
                    prev = b.ids
                }
            }
            if let observer { CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes) }
            watch.reset()
            watch.threshold = 0.0167
            watch.label = label
            let start = horizontal ? scroll.contentView.bounds.minX : scroll.contentView.bounds.minY
            // One event a frame (the scene's frame steps).
            @MainActor func send(_ k: Int) {
                guard k < events.count else {
                    at(0.3) {
                        if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
                        let end = horizontal ? scroll.contentView.bounds.minX : scroll.contentView.bounds.minY
                        let long = watch.stalls.filter { $0.label == label }.map(\.ms).sorted()
                        print(String(format: "perf: %@: %d events, moved %.0f pt; turns %d, ending with a cell in view whose text is not rendered yet %d (most cells at once %d), with such a cell still so from the turn before, through a commit, %d (most %d), with a cell missing %d; main-thread stretches over 16.7 ms: %d (longest %.1f ms)",
                                     label, events.count, end - start, turns, blankTurns, worstBlank, stayed, stayedMost, missingTurns, long.count, long.last ?? 0))
                        watch.threshold = 0.1
                        print("perf: \(label): after: \(prepared(t))")
                        then()
                    }
                    return
                }
                let e = events[k]
                // NIU_TABLE_PERF_SHOTS=1: the window as the screen shows it, in the middle of the fling (slows it).
                if env["NIU_TABLE_PERF_SHOTS"] == "1", [12, 25, 45].contains(k), let w = t.window {
                    _ = photograph(w, to: path.replacingOccurrences(of: ".png", with: "-\(label.replacingOccurrences(of: ": ", with: "-").replacingOccurrences(of: " ", with: "-"))-\(k).png"))
                }
                let d = Int32(e.delta.rounded())
                if let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                    wheel1: horizontal ? 0 : d, wheel2: horizontal ? d : 0, wheel3: 0) {
                    cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                    // With gesture phases the scroll view waits for a real gesture and moves nothing (seen: 0 pt); without
                    // them it scrolls by each event's delta, at the speeds a trackpad fling sends them.
                    if phases {
                        cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: e.phase)
                        cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: e.momentum)
                    }
                    // Handed to the grid's scroll view, as the window does with a scroll over it.
                    if let ns = NSEvent(cgEvent: cg) { scroll.scrollWheel(with: ns) }
                }
                at(0.012) { send(k + 1) }
            }
            send(0)
        }

        func measure(_ name: String, limit: Int, _ then: @escaping () -> Void) {
            guard let ws = main.workspaces[c.id], let t = ws.space.items.first(where: { $0.name == name }) else {
                print("perf: FAIL \(name) not listed"); return then()
            }
            let label = name == "niu_perf_orders" ? "orders" : name == "niu_perf_erp" ? "erp" : "wide"
            let key = ws.space.key("table:\(t.id)")
            main.sidebarSelection = .item(c.id, key)
            main.select(.item(c.id, key))
            guard let tab = ws.tabs.first(where: { $0.key == key }), case .table(let m) = tab.content else { print("perf: FAIL \(label): no tab"); return then() }
            m.showDetail = false
            let opened = Date()
            after({ m.pageStarted == nil && !m.grid.rows.isEmpty || m.error != nil }) {
                if m.limit != limit { m.changeLimit(limit) }
                after({ m.pageStarted == nil && m.grid.rows.count == min(limit, m.grid.rows.count) && (m.grid.rows.count >= limit || m.total.map { $0 < limit } == true) || m.error != nil }) {
                    print(String(format: "perf: %@: %d columns, %d rows on the page, opened in %.1f s", label, m.grid.columns.count, m.grid.rows.count, Date().timeIntervalSince(opened)))
                    at(1.0) {
                        guard let g = grid(), let scroll = g.enclosingScrollView else { print("perf: FAIL \(label): no grid"); return then() }
                        let clip = scroll.contentView
                        let doc = g.frame.size, view = clip.bounds.size
                        print("perf: \(label): grid \(g.numberOfColumns) columns × \(g.numberOfRows) rows, document \(Int(doc.width))×\(Int(doc.height)) pt, view \(Int(view.width))×\(Int(view.height)) pt")
                        print("perf: \(label): \(prepared(g))")
                        if let w = app.window { _ = photograph(w, to: path.replacingOccurrences(of: ".png", with: "-\(label).png")) }
                        let maxX = max(0, doc.width - view.width), maxY = max(0, doc.height - view.height)
                        var h: [NSPoint] = [], x: CGFloat = 0
                        while x < maxX && h.count < (label != "orders" ? 40 : 150) { x = min(maxX, x + 60); h.append(NSPoint(x: x, y: 0)) }
                        while x > 0 { x = max(0, x - 60); h.append(NSPoint(x: x, y: 0)) }
                        var v: [NSPoint] = [], y: CGFloat = 0
                        while y < maxY && v.count < (label != "orders" ? 40 : 120) { y = min(maxY, y + g.rowHeight * 3); v.append(NSPoint(x: 0, y: y)) }
                        while y > 0 { y = max(0, y - g.rowHeight * 3); v.append(NSPoint(x: 0, y: y)) }
                        watch.clearSections()
                        // NIU_TABLE_PERF_SAMPLE=1: the horizontal steps go back and forth for about 8 s, for a sample
                        // taken from outside (the line below says when).
                        if env["NIU_TABLE_PERF_SAMPLE"] == "1" { h = Array(repeating: h, count: 8).flatMap { $0 }; print("perf: SAMPLE NOW") }
                        // NIU_TABLE_PERF_SAMPLE=v: the vertical steps instead.
                        if env["NIU_TABLE_PERF_SAMPLE"] == "v" { v = Array(repeating: v, count: 12).flatMap { $0 }; print("perf: SAMPLE NOW") }
                        stepsChecked(g, clip, h, "\(label): horizontal steps") { ms, miss, blanks, n, after in
                            print("perf: \(label): horizontal 60 pt steps \(stats(ms)); cells in view missing \(miss), without their text right after the step's display \(blanks), of \(n); \(after)")
                            for line in watch.sectionReport().prefix(5) { print("perf:     " + line) }
                            watch.clearSections()
                            stepsChecked(g, clip, v, "\(label): vertical steps") { ms, miss, blanks, n, after in
                                print("perf: \(label): vertical 3-row steps \(stats(ms)); cells in view missing \(miss), without their text right after the step's display \(blanks), of \(n); \(after)")
                                for line in watch.sectionReport().prefix(5) { print("perf:     " + line) }
                                watch.clearSections()
                                // Down a page of rows, then at once (no idle time between) across: the rows just filled.
                                let down = (1...12).map { NSPoint(x: 0, y: min(maxY, CGFloat($0) * g.rowHeight * 3)) }
                                let across = (1...12).map { NSPoint(x: min(maxX, CGFloat($0) * 60), y: down.last?.y ?? 0) }
                                stepsChecked(g, clip, down + across, "\(label): down then across") { ms, miss, blanks, n, after in
                                print("perf: \(label): 12 steps down then 12 across with no pause \(stats(ms)); cells in view missing \(miss); \(after)")
                                for line in watch.sectionReport().prefix(5) { print("perf:     " + line) }
                                watch.clearSections()
                                clip.scroll(to: .zero); scroll.reflectScrolledClipView(clip)
                                at(0.5) {
                                    fling(g, horizontal: true, label: "\(label): horizontal fling") {
                                        clip.scroll(to: .zero); scroll.reflectScrolledClipView(clip)
                                        at(0.5) {
                                            fling(g, horizontal: false, label: "\(label): vertical fling") {
                                                clip.scroll(to: .zero); scroll.reflectScrolledClipView(clip)
                                                at(0.5) { panel(m, g, label: label, then) }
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
        }

        /// The Row panel: selecting a row with it open, scrolling it, and vertical grid steps with a row selected, the
        /// panel open and then closed.
        func panel(_ m: TableTabModel, _ g: GridTableView, label: String, _ then: @escaping () -> Void) {
            m.showDetail = true
            at(0.8) {
                watch.clearSections()
                var selectMs: [Double] = []
                // NIU_TABLE_PERF_SELECTS: how many selections (default 6), more for a profiler to sample.
                let selects = max(6, Int(env["NIU_TABLE_PERF_SELECTS"] ?? "") ?? 6)
                @MainActor func select(_ k: Int, _ done: @escaping () -> Void) {
                    guard k < selects else { return done() }
                    if k == 6 { print("perf: SAMPLE SELECT NOW") }
                    let t0 = CFAbsoluteTimeGetCurrent()
                    g.selectRowIndexes(IndexSet(integer: [1, 2, 3][k % 3]), byExtendingSelection: false)
                    app.window?.contentView?.layoutSubtreeIfNeeded()
                    app.window?.displayIfNeeded()
                    selectMs.append((CFAbsoluteTimeGetCurrent() - t0) * 1000)
                    at(0.4) { select(k + 1, done) }
                }
                select(0) {
                    print("perf: \(label): selecting a row with the panel open \(stats(selectMs))")
                    for line in watch.sectionReport().prefix(6) { print("perf:     " + line) }
                    watch.clearSections()
                    guard let p = panelScroll(besides: g), let gridScroll = g.enclosingScrollView else { print("perf: FAIL \(label): no row panel"); return then() }
                    let clip = p.contentView
                    let doc = p.documentView?.frame.size ?? .zero, view = clip.bounds.size
                    var pts: [NSPoint] = [], y: CGFloat = 0
                    let maxY = max(0, doc.height - view.height)
                    while y < maxY { y = min(maxY, y + 40); pts.append(NSPoint(x: 0, y: y)) }
                    while y > 0 { y = max(0, y - 40); pts.append(NSPoint(x: 0, y: y)) }
                    print("perf: \(label): row panel document \(Int(doc.width))×\(Int(doc.height)) pt, view \(Int(view.width))×\(Int(view.height)) pt")
                    steps(g, clip, pts, "\(label): panel scroll") { ms, _, _, _ in
                        print("perf: \(label): row panel 40 pt steps \(stats(ms))")
                        for line in watch.sectionReport().prefix(6) { print("perf:     " + line) }
                        watch.clearSections()
                        let gclip = gridScroll.contentView
                        var v: [NSPoint] = [], yy: CGFloat = 0
                        let maxGY = max(0, g.frame.height - gclip.bounds.height)
                        while yy < maxGY && v.count < 60 { yy = min(maxGY, yy + g.rowHeight * 3); v.append(NSPoint(x: 0, y: yy)) }
                        while yy > 0 { yy = max(0, yy - g.rowHeight * 3); v.append(NSPoint(x: 0, y: yy)) }
                        steps(g, gclip, v, "\(label): vertical, panel open") { ms, _, _, _ in
                            let panelBodies = watch.sections.filter { $0.key.hasPrefix("row panel:") }.sorted { $0.key < $1.key }.map { "\($0.key.dropFirst(11)) \($0.value.count)×" }
                            print("perf: \(label): vertical 3-row steps, a row selected, panel open \(stats(ms)); panel evaluations meanwhile: \(panelBodies.isEmpty ? "none" : panelBodies.joined(separator: ", "))")
                            m.showDetail = false
                            watch.clearSections()
                            at(0.8) {
                                steps(g, gclip, v, "\(label): vertical, panel closed") { ms, _, _, _ in
                                    print("perf: \(label): vertical 3-row steps, a row selected, panel closed \(stats(ms))")
                                    at(0.3) { then() }
                                }
                            }
                        }
                    }
                }
            }
        }

        after({ main.workspaces[c.id]?.state == .ready && !(main.workspaces[c.id]?.space.items.isEmpty ?? true) }) {
            print("perf: connected")
            let names = which.map { "niu_perf_" + $0 }
            @MainActor func run(_ i: Int) {
                guard i < names.count else { watch.stop(); print("perf: done"); finishNow = true; return }
                measure(names[i], limit: ["niu_perf_orders": 300, "niu_perf_erp": 500][names[i]] ?? 1000) { at(0.5) { run(i + 1) } }
            }
            at(1.0) { run(0) }
        }
    }
}
