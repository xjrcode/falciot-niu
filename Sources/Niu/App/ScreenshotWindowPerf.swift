import AppKit
import CoreGraphics
import QuartzCore

/// `window-perf` (needs NIU_MCP_PG_URL, the PostgreSQL test server): the window as the person works in it, not
/// only the table. 94 invented connections in the sidebar plus connection A (the test server) connected with its tree
/// open (about 80 invented objects in its public schema: `niu_win_…`, dropped at exit), vertical tabs, a
/// 2400 × 1400 pt window, the Row panel open with a row selected, and a table tab of one of two invented tables:
/// - `niu_win_short`: 30 short columns (codes, names up to 44 characters, numbers, dates, one boolean, one JSON
///   of about 34 characters), almost no NULLs;
/// - `niu_win_long`: 50 columns with two long multi-line texts (300–1500 characters, 3–10 line breaks), 8 enum
///   columns, 6 foreign keys, timestamps with microseconds, the right half mostly NULL.
/// Both 12,222 rows, 300 a page. NIU_WINDOW_PERF picks them ("short", "long", or "short,long", the default).
///
/// For each: trackpad-like scrolls (a short gesture then momentum, events at 120 Hz with decaying deltas), horizontal
/// and vertical, delivered through the event system: posted to this process as Quartz scroll events (the window server's
/// route: the app's event queue, `NSApplication.sendEvent`, the window, the view under the pointer). Per scroll: the
/// frame intervals and event handling times (`ScrollPerf`, what the performance report keeps), the main thread's
/// stretches over 16.7 ms with where they went (`StallSampler`), and the SwiftUI bodies and window layouts evaluated per
/// frame (sidebar, tab column, table tab, Row panel). Then: a drag on the horizontal scroller (where the window would send
/// a press there, and what a drag from it does to the selection), and selection changes with the Row panel open (one
/// row, 2, 3, … rows, all 300). Printing `wperf:` lines (numbers only). Ends on its own, or with
/// NIU_WINDOW_PERF_STAY=1 stays open on the first table for scrolling by hand (⌘Q drops the invented objects).
extension ScreenshotRunner {
    static func windowPerfScene(app: AppDelegate, path: String) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let env = ProcessInfo.processInfo.environment
        guard let text = env["NIU_MCP_PG_URL"], let u = URLComponents(string: text), let host = u.host else {
            print("wperf: FAIL needs NIU_MCP_PG_URL"); finishNow = true; return
        }
        let main = app.main
        main.screenshot = false
        inventConnections(app)
        var a = ConnectionConfig()
        a.kind = .postgres; a.name = "Invented shop"; a.tag = .production
        a.host = host; a.port = u.port ?? DBKind.postgres.defaultPort
        a.user = u.user ?? ""; a.database = String(u.path.dropFirst())
        let password = u.password ?? ""
        var cc = a
        cc.password = password
        let d = PostgresDriver(config: cc)
        guard (try? d.connect()) != nil else { print("wperf: FAIL cannot reach the test server"); finishNow = true; return }
        let which = (env["NIU_WINDOW_PERF"] ?? "short,long").split(separator: ",").map(String.init)
        let drop = (1...12).map { String(format: "DROP FUNCTION IF EXISTS public.niu_win_fn_%02d(integer);", $0) }.joined()
            + (1...3).map { "DROP VIEW IF EXISTS public.niu_win_view_\($0);" }.joined()
            + (1...60).map { String(format: "DROP TABLE IF EXISTS public.niu_win_t%02d;", $0) }.joined()
            + "DROP TABLE IF EXISTS niu_win_real_ref, niu_win_real, niu_win_short, niu_win_long, niu_win_lookup_1, niu_win_lookup_2, niu_win_lookup_3 CASCADE;"
            + "DROP TYPE IF EXISTS niu_win_state, niu_win_level CASCADE;"
        _ = try? d.execute(drop)
        let t0 = Date()
        for i in 1...60 { _ = try? d.execute(String(format: "CREATE TABLE public.niu_win_t%02d (id serial PRIMARY KEY, label text)", i)) }
        for i in 1...3 { _ = try? d.execute(String(format: "CREATE VIEW public.niu_win_view_%d AS SELECT id FROM public.niu_win_t%02d", i, i)) }
        for i in 1...12 { _ = try? d.execute(String(format: "CREATE FUNCTION public.niu_win_fn_%02d(x integer) RETURNS integer LANGUAGE sql AS 'SELECT x + %d'", i, i)) }
        let rows = 12_222
        if which.contains("short") {
            // 29 columns after the id, all short: codes, names (up to 44 characters, most under 15), integers, decimals,
            // dates, timestamps, one boolean, one JSON of about 34 characters. Almost no NULLs.
            var defs: [String] = [], exprs: [String] = []
            for i in 1...29 {
                let name = "s\(i)"
                switch i {
                case 7: defs.append("\(name) boolean"); exprs.append("(g % 3) = 0")
                case 13: defs.append("\(name) jsonb"); exprs.append(#"jsonb_build_object('size', (ARRAY['S','M','L'])[1 + g % 3], 'colour', 'invented')"#)
                case 2: defs.append("\(name) varchar(60)"); exprs.append("'invented product ' || left(md5(g::text), 4 + g % 24)")
                default:
                    switch i % 6 {
                    case 0: defs.append("\(name) integer"); exprs.append("(g * \(i)) % 10000")
                    case 1: defs.append("\(name) varchar(20)"); exprs.append("'SKU-' || ((g * \(i)) % 100000)")
                    case 2: defs.append("\(name) numeric(10,2)"); exprs.append("((g * \(i)) % 100000) / 100.0")
                    case 3: defs.append("\(name) date"); exprs.append("date '2026-01-01' + ((g + \(i)) % 400)")
                    case 4: defs.append("\(name) timestamptz"); exprs.append("timestamptz '2026-01-01 00:00:00+00' + ((g * \(i)) % 500000) * interval '1 minute'")
                    default: defs.append("\(name) varchar(12)"); exprs.append("upper(left(md5((g + \(i))::text), 2 + g % 8))")
                    }
                }
                if i == 29 { exprs[exprs.count - 1] = "CASE WHEN g % 50 = 0 THEN NULL ELSE \(exprs[exprs.count - 1]) END" }
            }
            _ = try? d.execute("CREATE TABLE niu_win_short (id serial PRIMARY KEY, \(defs.joined(separator: ", ")))")
            _ = try? d.execute("INSERT INTO niu_win_short (\((1...29).map { "s\($0)" }.joined(separator: ", "))) SELECT \(exprs.joined(separator: ", ")) FROM generate_series(1, \(rows)) g")
        }
        if which.contains("long") || which.contains("real") {
            _ = try? d.execute("CREATE TYPE niu_win_state AS ENUM ('draft', 'open', 'packed', 'shipped', 'delivered', 'returned', 'cancelled')")
            _ = try? d.execute("CREATE TYPE niu_win_level AS ENUM ('low', 'medium', 'high', 'urgent')")
            for k in 1...3 {
                _ = try? d.execute("CREATE TABLE niu_win_lookup_\(k) (id serial PRIMARY KEY, label text)")
                _ = try? d.execute("INSERT INTO niu_win_lookup_\(k) (label) SELECT 'invented label ' || g FROM generate_series(1, 200) g")
            }
            // Columns 1 and 2 after the id: long texts of 4 to 10 lines; then, in a repeating pattern, enum, varchar,
            // foreign key, numeric, timestamp with microseconds, boolean, varchar — 8 enums and 6 foreign keys in all,
            // the right half mostly NULL.
            var defs = ["description text", "care text"], exprs: [String] = []
            for _ in 0..<2 {
                exprs.append("(SELECT string_agg('invented line ' || s || ' ' || repeat(md5((g * s)::text), 1 + (g + s) % 4), E'\\n') FROM generate_series(1, 4 + g % 7) s)")
            }
            let pattern = ["e", "v", "f", "n", "t", "b", "v"]
            var enums = 0, fks = 0
            for i in 3...49 {
                var kind = pattern[(i - 3) % pattern.count]
                if kind == "e" { if enums >= 8 { kind = "v" } else { enums += 1 } }
                if kind == "f" { if fks >= 6 { kind = "n" } else { fks += 1 } }
                let name = "c\(i)_\(kind)"
                switch kind {
                case "e":
                    let level = i % 2 == 0
                    defs.append("\(name) \(level ? "niu_win_level" : "niu_win_state")")
                    exprs.append(level ? "(ARRAY['low','medium','high','urgent'])[1 + (g + \(i)) % 4]::niu_win_level"
                                       : "(ARRAY['draft','open','packed','shipped','delivered','returned','cancelled'])[1 + (g + \(i)) % 7]::niu_win_state")
                case "f": defs.append("\(name) integer REFERENCES niu_win_lookup_\(1 + i % 3)(id)"); exprs.append("1 + (g * \(i)) % 200")
                case "n": defs.append("\(name) numeric(12,2)"); exprs.append("((g * \(i)) % 100000) / 100.0")
                case "t":
                    defs.append("\(name) timestamptz(6)")
                    exprs.append("timestamptz '2026-01-01 00:00:00+00' + ((g * \(i)) % 500000) * interval '1 second' + ((g * 7919 + \(i)) % 1000000) * interval '1 microsecond'")
                case "b": defs.append("\(name) boolean"); exprs.append("(g + \(i)) % 2 = 0")
                default: defs.append("\(name) varchar(120)"); exprs.append("'invented ' || left(md5((g * \(i))::text), 8 + \(i) % 20)")
                }
                if i > 26 { exprs[exprs.count - 1] = "CASE WHEN (g + \(i)) % 8 = 0 THEN \(exprs[exprs.count - 1]) END" }
            }
            let names = defs.map { String($0.split(separator: " ")[0]) }
            if which.contains("long") {
                _ = try? d.execute("CREATE TABLE niu_win_long (id serial PRIMARY KEY, \(defs.joined(separator: ", ")))")
                _ = try? d.execute("INSERT INTO niu_win_long (\(names.joined(separator: ", "))) SELECT \(exprs.joined(separator: ", ")) FROM generate_series(1, \(rows)) g")
            }
        }
        if which.contains("real") {
            // The mix of the person's report: 50 columns; 7 foreign keys (arrows), the id referenced by another table
            // (its mark), 10 value lists (7 enums, 3 booleans), two single-line texts of about 145 characters (at most
            // 266 and 192), and the last 20 columns 87–100% NULL.
            let plan = ["x1", "e", "f", "v", "b", "n", "x2", "e", "f", "t", "e", "v", "f", "b", "n", "e", "f", "v", "t", "e", "f",
                        "b", "e", "f", "v", "n", "i", "v", "t"]
                + ["v", "n", "t", "i", "v", "n", "t", "v", "i", "n", "v", "t", "n", "v", "i", "t", "v", "n", "v", "t"]
            var defs: [String] = [], exprs: [String] = []
            for (k, kind) in plan.enumerated() {
                let i = k + 1, name = "r\(i)_\(kind)"
                switch kind {
                case "x1":
                    defs.append("\(name) text")
                    exprs.append("left('invented note ' || repeat(md5((g * 7)::text) || ' ', 9), 100 + (g * 37) % 167)")
                case "x2":
                    defs.append("\(name) text")
                    exprs.append("left('invented remark ' || repeat(md5((g * 11)::text) || ' ', 7), 105 + (g * 29) % 88)")
                case "e":
                    let level = i % 2 == 0
                    defs.append("\(name) \(level ? "niu_win_level" : "niu_win_state")")
                    exprs.append(level ? "(ARRAY['low','medium','high','urgent'])[1 + (g + \(i)) % 4]::niu_win_level"
                                       : "(ARRAY['draft','open','packed','shipped','delivered','returned','cancelled'])[1 + (g + \(i)) % 7]::niu_win_state")
                case "f": defs.append("\(name) integer REFERENCES niu_win_lookup_\(1 + i % 3)(id)"); exprs.append("1 + (g * \(i)) % 200")
                case "b": defs.append("\(name) boolean"); exprs.append("(g + \(i)) % 2 = 0")
                case "n": defs.append("\(name) numeric(12,2)"); exprs.append("((g * \(i)) % 100000) / 100.0")
                case "i": defs.append("\(name) integer"); exprs.append("(g * \(i)) % 5000")
                case "t":
                    defs.append("\(name) timestamptz(6)")
                    exprs.append("timestamptz '2026-01-01 00:00:00+00' + ((g * \(i)) % 500000) * interval '1 second' + ((g * 7919 + \(i)) % 1000000) * interval '1 microsecond'")
                default: defs.append("\(name) varchar(80)"); exprs.append("'invented ' || left(md5((g * \(i))::text), 6 + \(i) % 18)")
                }
                // The last 20: NULL in 87% to 100% of the rows.
                if k >= 29 { exprs[exprs.count - 1] = "CASE WHEN (g + \(i)) % \(k % 3 == 0 ? 1000000 : k % 3 == 1 ? 8 : 20) = 0 THEN \(exprs[exprs.count - 1]) END" }
            }
            let names = defs.map { String($0.split(separator: " ")[0]) }
            _ = try? d.execute("CREATE TABLE niu_win_real (id serial PRIMARY KEY, \(defs.joined(separator: ", ")))")
            _ = try? d.execute("INSERT INTO niu_win_real (\(names.joined(separator: ", "))) SELECT \(exprs.joined(separator: ", ")) FROM generate_series(1, \(rows)) g")
            _ = try? d.execute("CREATE TABLE niu_win_real_ref (id serial PRIMARY KEY, real_id integer REFERENCES niu_win_real(id))")
            _ = try? d.execute("INSERT INTO niu_win_real_ref (real_id) SELECT 1 + g % 500 FROM generate_series(1, 1000) g")
        }
        _ = try? d.execute("ANALYZE")
        print(String(format: "wperf: invented objects made in %.1f s", Date().timeIntervalSince(t0)))
        d.close()
        cleanups.append {
            guard (try? d.connect()) != nil else { return }
            _ = try? d.execute(drop)
            d.close()
        }

        app.store.upsert(a)
        main.resort()
        app.store.settings.tabLayout = "vertical"
        // The window as large as the person's: 2400 × 1400 pt, at the bottom-left of the largest screen.
        if let w = app.window, let screen = NSScreen.screens.max(by: { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }) {
            w.setFrame(NSRect(x: screen.frame.minX, y: screen.frame.minY, width: min(2400, screen.frame.width), height: min(1400, screen.frame.height)), display: true)
        }
        main.connect(a, password: password, sshPassword: nil, save: false)
        let watch = MainStallWatch.shared
        watch.start()
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("wperf: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        func at(_ seconds: Double, _ run: @escaping () -> Void) {
            let t = Date().addingTimeInterval(seconds)
            after({ Date() >= t }, run)
        }
        func grid() -> GridTableView? {
            var found: [GridTableView] = []
            func walk(_ v: NSView) { if let t = v as? GridTableView, !t.isHiddenOrHasHiddenAncestor { found.append(t) }; v.subviews.forEach(walk) }
            if let content = app.window?.contentView { walk(content) }
            return found.max { $0.visibleRect.width * $0.visibleRect.height < $1.visibleRect.width * $1.visibleRect.height }
        }
        // "window" (the default): each event handed to the window, which sends it to the view under the pointer, as
        // NSApplication does with a scroll event for it. "pid": posted to this process as Quartz events (seen: none
        // arrive while the app is not the active one). NIU_SCROLL_PHASES=1: with gesture and momentum phases
        // (seen: the scroll view takes the gesture's events and drops the posted momentum ones); without (the default),
        // every event is a plain continuous scroll the scroll view moves by.
        let stay = env["NIU_WINDOW_PERF_STAY"] == "1"
        // NIU_WINDOW_PERF_SAMPLE=1: per table, 7 s of horizontal streams (right and back in turn) then 7 s of
        // vertical ones, each announced with a `wperf: SAMPLE <axis> pid <pid>` line (for `sample` run from outside),
        // the frame intervals kept over the whole 7 s.
        let sampling = env["NIU_WINDOW_PERF_SAMPLE"] == "1"
        var aggregate = false
        if stay {
            NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { runCleanups() }
            }
        }
        let delivery = env["NIU_SCROLL_DELIVERY"] ?? "window"
        let phases = env["NIU_SCROLL_PHASES"] == "1"

        /// `run` once `w` is on screen and not covered (`occlusionState`): a covered window is not drawn as one in view
        /// is, so what is measured while it is covered says nothing. Brought to the front, then waited for (up to 60 s,
        /// printing `wperf: waiting for the window to be visible (<what>)` once); `run` goes ahead after that anyway,
        /// and the stream's own line says the window was not visible.
        func whenVisible(_ w: NSWindow?, _ what: String, _ run: @escaping @MainActor () -> Void) {
            guard let w, !w.occlusionState.contains(.visible) else { return DispatchQueue.main.async { MainActor.assumeIsolated { run() } } }
            print("wperf: waiting for the window to be visible (\(what))")
            w.orderFrontRegardless()
            NSApp.activate(ignoringOtherApps: true)
            let end = CACurrentMediaTime() + 60
            @MainActor func poll() {
                if w.occlusionState.contains(.visible) || CACurrentMediaTime() > end { at(0.3) { run() }; return }
                at(0.25) { poll() }
            }
            poll()
        }

        /// A trackpad scroll: a gesture (began, 10 changes, ended) then momentum (decaying 3.5% an event to under half a
        /// point), events 1/120 s apart, `sign` the direction. Posted from a background queue at that pace whatever the
        /// main thread is doing (as the trackpad sends them), to this process (`delivery` "pid"), or handed to the window
        /// on the main thread ("window").
        /// `over`: another scroll view than the grid's (the Row panel's, the sidebar's), measured by `perf`; the events
        /// handed to the window are timed here for it (its own `scrollWheel` is not ours to time).
        func stream(_ g: GridTableView, horizontal: Bool, sign: Double, label: String, over: NSScrollView? = nil, perf: ScrollPerf = .shared,
                    waited: Bool = false, _ then: @escaping () -> Void) {
            guard let scroll = over ?? g.enclosingScrollView, let w = scroll.window ?? g.window else { return then() }
            guard waited || w.occlusionState.contains(.visible) else {
                return whenVisible(w, label) { stream(g, horizontal: horizontal, sign: sign, label: label, over: over, perf: perf, waited: true, then) }
            }
            // Events without phases never end a gesture, so the scroll view's lock on the first axis it moved along
            // would hold for good and every later stream on the other axis would move nothing (measured: 0 pt). A
            // real trackpad's events end each gesture; here the lock is turned off for the bench (restored after).
            let lock = scroll.usesPredominantAxisScrolling
            if env["NIU_SCROLL_AXIS_LOCK"] == "0" || (delivery == "window" && !phases) { scroll.usesPredominantAxisScrolling = false }
            if env["NIU_SCROLL_DEBUG"] == "1" {
                print("wperf: debug scroll view: predominant axis \(scroll.usesPredominantAxisScrolling), document \(scroll.documentView.map { "\($0.frame.size)" } ?? "-"), clip \(scroll.contentView.bounds), insets \(scroll.contentInsets.top) automatic \(scroll.automaticallyAdjustsContentInsets), vertical elasticity \(scroll.verticalScrollElasticity.rawValue), has vertical scroller \(scroll.hasVerticalScroller)")
            }
            var events: [(delta: Double, phase: Int64, momentum: Int64)] = [(0, 1, 0)]
            for k in 0..<10 { events.append((Double(6 + k * 2), 2, 0)) }
            events.append((0, 4, 0))
            var v = 30.0
            events.append((v, 0, 1))
            while v > 0.5 { v *= 0.965; events.append((v, 0, 2)) }
            events.append((0, 0, 3))
            // The pointer over the middle of the grid, in global display coordinates (top-left origin).
            let mid = scroll.convert(NSPoint(x: scroll.bounds.midX, y: scroll.bounds.midY), to: nil)
            let onScreen = w.convertPoint(toScreen: mid)
            let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
            let cgPoint = CGPoint(x: onScreen.x, y: primaryHeight - onScreen.y)
            let windowNumber = w.windowNumber
            func make(_ e: (delta: Double, phase: Int64, momentum: Int64)) -> CGEvent? {
                let dd = Int32((e.delta * sign).rounded())
                guard let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                       wheel1: horizontal ? 0 : dd, wheel2: horizontal ? dd : 0, wheel3: 0) else { return nil }
                cg.location = cgPoint
                cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                if phases {
                    cg.setIntegerValueField(.scrollWheelEventScrollPhase, value: e.phase)
                    cg.setIntegerValueField(.scrollWheelEventMomentumPhase, value: e.momentum)
                }
                cg.setIntegerValueField(.mouseEventWindowUnderMousePointer, value: Int64(windowNumber))
                cg.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent, value: Int64(windowNumber))
                return cg
            }
            let start = horizontal ? scroll.contentView.bounds.minX : scroll.contentView.bounds.minY
            if !aggregate { perf.reset() }
            watch.reset()
            watch.threshold = 0.0167
            watch.label = label
            watch.clearSections()
            let pid = getpid()
            let began = CACurrentMediaTime()
            if delivery == "pid" {
                let list = events.compactMap(make)
                let box = UncheckedBox(list)
                DispatchQueue.global(qos: .userInteractive).async {
                    let t0 = CACurrentMediaTime()
                    for (k, e) in box.value.enumerated() {
                        let due = t0 + Double(k) / 120
                        let wait = due - CACurrentMediaTime()
                        if wait > 0 { usleep(useconds_t(wait * 1_000_000)) }
                        e.postToPid(pid)
                    }
                }
            } else {
                @MainActor func send(_ k: Int) {
                    guard k < events.count else { return }
                    if let cg = make(events[k]), let ns = NSEvent(cgEvent: cg) {
                        if k == 5 && env["NIU_SCROLL_DEBUG"] == "1" {
                            let hit = w.contentView?.superview?.hitTest(ns.locationInWindow)
                            print("wperf: debug event: delta \(ns.scrollingDeltaX),\(ns.scrollingDeltaY) precise \(ns.hasPreciseScrollingDeltas) phase \(ns.phase.rawValue) momentum \(ns.momentumPhase.rawValue) at \(ns.locationInWindow) window \(ns.windowNumber) hit \(hit.map { "\(type(of: $0))" } ?? "-"); clip \(scroll.contentView.bounds.origin)")
                        }
                        let t0 = CACurrentMediaTime()
                        // Sent straight to the window, past the app's event monitors: tell the pause as they would.
                        if env["NIU_NO_DRAG_PAUSE"] != "1" { WindowDragPause.scrolled(in: w) }
                        w.sendEvent(ns)
                        if over != nil { perf.scrolled(scroll, event: ns, ms: (CACurrentMediaTime() - t0) * 1000) }
                    }
                    let due = began + Double(k + 1) / 120
                    DispatchQueue.main.asyncAfter(deadline: .now() + max(0, due - CACurrentMediaTime())) { MainActor.assumeIsolated { send(k + 1) } }
                }
                send(0)
            }
            let duration = Double(events.count) / 120
            at(duration + 0.8) {
                scroll.usesPredominantAxisScrolling = lock
                let end = horizontal ? scroll.contentView.bounds.minX : scroll.contentView.bounds.minY
                let frames = perf.frames.count
                print(String(format: "wperf: %@: %d events over %.2f s (%@%@), moved %.0f pt, window visible %@", label, events.count, duration, delivery, phases ? ", with phases" : "",
                             end - start, w.occlusionState.contains(.visible) ? "yes" : "no"))
                for line in perf.report() { print("wperf:   " + line) }
                check(w.isMovable && !WindowDragPause.isPaused, "\(label): the window is movable again after the scroll")
                if over == nil {
                    // The alternating backgrounds follow the rows' parity after the scroll (rows reused for other rows).
                    let stripes = g.stripeMismatches()
                    check(stripes.checked > 0 && stripes.wrong.isEmpty,
                          "\(label): every row in view shows its parity's background (\(stripes.checked) rows, \(stripes.wrong.count) wrong\(stripes.wrong.isEmpty ? "" : ": " + stripes.wrong.prefix(12).map { "row \($0.row) filled \($0.filled) shows \($0.shows)" }.joined(separator: ", ")))")
                }
                let long = watch.stalls.filter { $0.label == label }
                print(String(format: "wperf:   main-thread stretches over 16.7 ms: %d, longest %.1f ms, total %.0f ms", long.count, long.map(\.ms).max() ?? 0, long.map(\.ms).reduce(0, +)))
                if long.contains(where: { !$0.stacks.isEmpty }) {
                    for line in StallSampler.lines(long.map { $0.stacks.map { $0.map(StallSampler.name) } }) { print("wperf: " + line) }
                }
                // Bodies and layouts per frame: anything but the grid's own work, while only the grid scrolls.
                let per = max(1, frames)
                let lines = watch.sections.sorted { $0.key < $1.key }.map { k, v in
                    String(format: "%@ %d× (%.2f a frame)%@", k, v.count, Double(v.count) / Double(per), v.total > 0 ? String(format: ", %.0f ms", v.total) : "")
                }
                print("wperf:   evaluated during the scroll (\(frames) frames): " + (lines.isEmpty ? "nothing counted" : lines.joined(separator: "; ")))
                watch.threshold = 0.1
                watch.label = "idle"
                then()
            }
        }

        /// A drag on the horizontal scroller: what the window's hit test finds where the scroller is (over the last rows
        /// in view), and a press there with a drag to the right handed to that view, as the window would.
        func scrollerDrag(_ m: TableTabModel, _ g: GridTableView, _ then: @escaping () -> Void) {
            guard let scroll = g.enclosingScrollView, let w = g.window, let content = w.contentView else { return then() }
            scroll.scrollerStyle = .overlay
            at(1.5) {
                let clip = scroll.contentView
                clip.scroll(to: NSPoint(x: 0, y: 0)); scroll.reflectScrolledClipView(clip)
                g.selectRowIndexes(IndexSet(integer: 2), byExtendingSelection: false)
                let selected = g.selectedRowIndexes
                let x0 = clip.bounds.minX
                let bar = scroll.horizontalScroller
                let barFrame = bar.map { scroll.convert($0.frame, from: $0.superview) } ?? .zero
                // On the scroller's track, a third of the way across, a little below its middle (nearer the rows'
                // side is where a press most often lands).
                let local = NSPoint(x: barFrame.minX + barFrame.width / 3, y: barFrame.midY)
                let p = scroll.convert(local, to: nil)
                print("wperf: scroller drag: scroll view flipped \(scroll.isFlipped), bounds \(scroll.bounds), press at \(local) in it")
                let hit = content.superview?.hitTest(content.superview!.convert(p, from: nil)) ?? content.hitTest(content.convert(p, from: nil))
                print("wperf: scroller drag: scroller \(bar.map { "\(type(of: $0))" } ?? "none") frame \(barFrame), alpha \(bar?.alphaValue ?? -1), hidden \(bar?.isHidden ?? true), style \(scroll.scrollerStyle == .overlay ? "overlay" : "legacy"); the window's hit test at the scroller gives \(hit.map { "\(type(of: $0))" } ?? "nothing")")
                guard let target = hit else { check(false, "scroller drag: something under the scroller"); return then() }
                let wn = w.windowNumber
                @MainActor func ev(_ type: NSEvent.EventType, _ dx: CGFloat) -> NSEvent? {
                    NSEvent.mouseEvent(with: type, location: NSPoint(x: p.x + dx, y: p.y), modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: wn, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
                }
                // The drag and the release wait in the queue for the press's tracking loop.
                for k in 1...20 { if let e = ev(.leftMouseDragged, CGFloat(k) * 15) { NSApp.postEvent(e, atStart: false) } }
                if let e = ev(.leftMouseUp, 300) { NSApp.postEvent(e, atStart: false) }
                if let down = ev(.leftMouseDown, 0) { target.mouseDown(with: down) }
                at(0.5) {
                    let x1 = clip.bounds.minX
                    print("wperf: scroller drag: selection \(Array(selected)) → \(Array(g.selectedRowIndexes).prefix(12)) (\(g.selectedRowIndexes.count) rows), the grid moved \(Int(x1 - x0)) pt across, panel says \(m.selection.count > 1 ? "\(m.selection.count) rows selected" : "one row")")
                    check(g.selectedRowIndexes == selected && !(target is NSTableView) && !(target.isDescendant(of: g)),
                          "scroller drag: a press on the horizontal scroller goes to the scroller, and a drag from it leaves the selection alone (hit \(type(of: target)), selected \(g.selectedRowIndexes.count))")
                    clip.scroll(to: .zero); scroll.reflectScrolledClipView(clip)
                    then()
                }
            }
        }

        /// The bodies of the window around the table tab counted since the watch's sections were cleared: the sidebar's,
        /// the window's (its toolbar is the main body's), the tab column's.
        /// `window`: the main body (its toolbar with it) and the workspace body; `layout`: the root hosting view's layout
        /// passes (count, ms).
        func chromeBodies() -> (sidebar: Int, window: Int, tabs: Int, layouts: Int, layoutMs: Double) {
            func n(_ prefix: String) -> Int { watch.sections.filter { $0.key.hasPrefix(prefix) }.map(\.value.count).reduce(0, +) }
            let root = watch.sections["window: root layout"]
            return (n("sidebar:"), n("window: main body") + n("window: workspace body"), n("tabs:"), root?.count ?? 0, root?.total ?? 0)
        }

        /// The whole main-thread stretch an action ran in (up to the next point the run loop could take an event,
        /// the drawing of its frame included): the action runs at the start of a turn, and the stretch is read from the
        /// watch a moment later. `sync`: the time to the window drawn, measured around the action.
        func timedStretch(_ name: String, _ action: @escaping () -> Void,
                          _ done: @escaping (_ sync: Double, _ stretch: Double, _ bodies: (sidebar: Int, window: Int, tabs: Int, layouts: Int, layoutMs: Double), _ panelBodies: Int) -> Void) {
            whenVisible(app.window, name) {
                MainActor.assumeIsolated {
                    watch.reset()
                    watch.threshold = 0
                    watch.label = name
                    let t0 = CACurrentMediaTime()
                    action()
                    app.window?.contentView?.layoutSubtreeIfNeeded()
                    app.window?.displayIfNeeded()
                    let sync = (CACurrentMediaTime() - t0) * 1000
                    at(0.6) {
                        let stretch = watch.stalls.filter { $0.label == name }.map(\.ms).max() ?? 0
                        let b = chromeBodies()
                        let panel = watch.sections.filter { $0.key.hasPrefix("row panel:") }.map(\.value.count).reduce(0, +)
                        watch.threshold = 0.1
                        watch.label = "idle"
                        done(sync, stretch, b, panel)
                    }
                }
            }
        }

        /// The Row panel (NIU_WINDOW_PERF_ONLY=panel runs only this): with a row selected, momentum scrolls of the panel
        /// itself (down and back, `ScrollPerf.rowPanel`; with NIU_WINDOW_PERF_SAMPLE=1 7 s of them after a `wperf:
        /// SAMPLE panel pid` line); then the panel hidden and shown 3 times, and single-row selection changes with it
        /// open, each timed (the drawn window and the whole stretch) with the sidebar, window and tab-column bodies.
        func panelStage(_ m: TableTabModel, _ g: GridTableView, _ then: @escaping () -> Void) {
            m.showDetail = true
            g.selectRowIndexes(IndexSet(integer: 5), byExtendingSelection: false)
            at(1.2) {
                guard let panel = ScrollPerf.rowPanel.followedView, panel.window === g.window else {
                    check(false, "row panel: its scroll view is found"); return then()
                }
                print("wperf: row panel: scroll view \(Int(panel.contentView.bounds.width))×\(Int(panel.contentView.bounds.height)) pt, content \(Int(panel.documentView?.frame.height ?? 0)) pt, \(m.grid.columns.count) fields")
                @MainActor func streams(_ k: Int, _ n: Int, _ done: @escaping () -> Void) {
                    guard k < n else { return done() }
                    stream(g, horizontal: false, sign: k % 2 == 0 ? -1 : 1, label: "row panel: scroll \(k % 2 == 0 ? "down" : "up") \(k)", over: panel, perf: .rowPanel) {
                        at(0.4) { streams(k + 1, n, done) }
                    }
                }
                @MainActor func sampled(_ done: @escaping () -> Void) {
                    print("wperf: SAMPLE panel pid \(getpid())")
                    at(2.2) {
                        ScrollPerf.rowPanel.reset()
                        aggregate = true
                        let end = Date().addingTimeInterval(7)
                        @MainActor func next(_ k: Int) {
                            guard Date() < end else {
                                aggregate = false
                                print("wperf: row panel: 7 s of streams, all of them:")
                                for line in ScrollPerf.rowPanel.report() { print("wperf:   " + line) }
                                return at(1.0, done)
                            }
                            stream(g, horizontal: false, sign: k % 2 == 0 ? -1 : 1, label: "row panel: sampled \(k)", over: panel, perf: .rowPanel) { next(k + 1) }
                        }
                        next(0)
                    }
                }
                @MainActor func toggles(_ k: Int, _ out: [String], _ done: @escaping () -> Void) {
                    guard k < 6 else {
                        print("wperf: row panel: hide / show: " + out.joined(separator: "; "))
                        return done()
                    }
                    let showing = !m.showDetail
                    timedStretch("row panel: \(showing ? "show" : "hide")", { m.showDetail = showing }) { sync, stretch, b, _ in
                        check(stretch <= 50 && b.sidebar == 0 && b.window == 0,
                              String(format: "row panel: %@ in %.1f ms (window drawn %.1f ms), sidebar bodies %d, main and workspace bodies %d, tab column bodies %d; root layouts %d, %.1f ms", showing ? "shown" : "hidden", stretch, sync, b.sidebar, b.window, b.tabs, b.layouts, b.layoutMs))
                        at(0.3) { toggles(k + 1, out + [String(format: "%@ %.1f ms", showing ? "show" : "hide", stretch)], done) }
                    }
                }
                @MainActor func selects(_ list: [Int], _ done: @escaping () -> Void) {
                    guard let r = list.first else { return done() }
                    timedStretch("row panel: select a row") { g.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false) } _: { sync, stretch, b, panelBodies in
                        check(stretch <= 16.7 && b.sidebar == 0 && b.window == 0,
                              String(format: "row panel: selecting row %d with the panel open in %.1f ms (window drawn %.1f ms), panel bodies %d, sidebar bodies %d, main and workspace bodies %d; root layouts %d, %.1f ms", r, stretch, sync, panelBodies, b.sidebar, b.window, b.layouts, b.layoutMs))
                        at(0.3) { selects(Array(list.dropFirst()), done) }
                    }
                }
                /// With the panel hidden: selecting rows does no work in it (it stays made, on the rows it had).
                @MainActor func hiddenSelects(_ list: [Int], _ done: @escaping () -> Void) {
                    guard let r = list.first else { m.showDetail = true; return at(0.8, done) }
                    timedStretch("row panel hidden: select a row") { g.selectRowIndexes(IndexSet(integer: r), byExtendingSelection: false) } _: { sync, stretch, b, panelBodies in
                        check(panelBodies == 0,
                              String(format: "row panel: selecting row %d with the panel hidden in %.1f ms (window drawn %.1f ms), panel bodies %d", r, stretch, sync, panelBodies))
                        at(0.3) { hiddenSelects(Array(list.dropFirst()), done) }
                    }
                }
                /// NIU_WINDOW_PERF_SAMPLE=1: 7 s of `action` every 0.3 s after a `wperf: SAMPLE <name> pid` line.
                @MainActor func sampledLoop(_ name: String, _ action: @escaping (Int) -> Void, _ done: @escaping () -> Void) {
                    guard sampling else { return done() }
                    print("wperf: SAMPLE \(name) pid \(getpid())")
                    at(2.2) {
                        let end = Date().addingTimeInterval(7)
                        @MainActor func next(_ k: Int) {
                            guard Date() < end else { return at(1.0, done) }
                            action(k)
                            at(0.3) { next(k + 1) }
                        }
                        next(0)
                    }
                }
                let afterScrolls = {
                    toggles(0, []) {
                        m.showDetail = true
                        at(0.8) {
                            selects([6, 7, 30, 8, 9, 120, 10]) { m.showDetail = false; at(0.8) { hiddenSelects([11, 12, 40]) {
                                sampledLoop("toggle", { _ in m.showDetail.toggle() }) {
                                    m.showDetail = true
                                    at(0.8) {
                                        sampledLoop("select", { k in g.selectRowIndexes(IndexSet(integer: 6 + (k * 7) % 40), byExtendingSelection: false) }) { then() }
                                    }
                                }
                            } } }
                        }
                    }
                }
                if sampling { sampled { afterScrolls() } } else { streams(0, 4) { afterScrolls() } }
            }
        }

        /// The other side panels, scrolled as the Row panel is (measured; NIU_WINDOW_PERF_ONLY=panel runs these after
        /// it): the sidebar's list (about 170 rows: the invented connections and A's tree), and the table's Info view.
        func sidePanels(_ m: TableTabModel, _ g: GridTableView, _ then: @escaping () -> Void) {
            let sidebarPerf = ScrollPerf(title: "sidebar scrolling"), infoPerf = ScrollPerf(title: "info panel scrolling")
            guard let outline = main.sidebarOutline?(), let side = outline.enclosingScrollView else {
                check(false, "sidebar: its scroll view is found"); return then()
            }
            sidebarPerf.follow(side)
            print("wperf: sidebar: \(outline.numberOfRows) rows, scroll view \(Int(side.contentView.bounds.width))×\(Int(side.contentView.bounds.height)) pt, content \(Int(side.documentView?.frame.height ?? 0)) pt")
            @MainActor func streams(_ over: NSScrollView, _ perf: ScrollPerf, _ name: String, _ k: Int, _ n: Int, _ done: @escaping () -> Void) {
                guard k < n else { return done() }
                stream(g, horizontal: false, sign: k % 2 == 0 ? -1 : 1, label: "\(name): scroll \(k % 2 == 0 ? "down" : "up") \(k)", over: over, perf: perf) {
                    at(0.4) { streams(over, perf, name, k + 1, n, done) }
                }
            }
            // NIU_WINDOW_PERF_SAMPLE=1: a `wperf: SAMPLE sidebar pid` line, then 6 streams (about 9 s) for `sample`.
            if sampling { print("wperf: SAMPLE sidebar pid \(getpid())") }
            at(sampling ? 2.2 : 0) { streams(side, sidebarPerf, "sidebar", 0, sampling ? 6 : 4) {
                // The Info view has less than a screen of content in the 1400 pt window: a lower window makes it scroll.
                let frame = app.window?.frame ?? .zero
                if let w = app.window { w.setFrame(NSRect(x: frame.minX, y: frame.minY, width: 1400, height: 620), display: true) }
                m.mode = .info
                m.info.load()
                at(2.5) {
                    // The Info view's scroll view: the largest one in view that is neither the grid's, the sidebar's nor
                    // the Row panel's.
                    var found: [NSScrollView] = []
                    @MainActor func walk(_ v: NSView) {
                        if let s = v as? NSScrollView, !s.isHiddenOrHasHiddenAncestor, s !== side, s !== g.enclosingScrollView,
                           s !== ScrollPerf.rowPanel.followedView, s.bounds.height > 200 { found.append(s) }
                        v.subviews.forEach(walk)
                    }
                    if let c = app.window?.contentView { walk(c) }
                    guard let info = found.max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }) else {
                        check(false, "info panel: its scroll view is found"); m.mode = .data; app.window?.setFrame(frame, display: true); return then()
                    }
                    infoPerf.follow(info)
                    print("wperf: info panel: scroll view \(Int(info.contentView.bounds.width))×\(Int(info.contentView.bounds.height)) pt, content \(Int(info.documentView?.frame.height ?? 0)) pt")
                    streams(info, infoPerf, "info panel", 0, 4) {
                        m.mode = .data
                        app.window?.setFrame(frame, display: true)
                        at(1.0, then)
                    }
                }
            } }
        }

        /// Selection changes with the Row panel open: one row, then 2, 3, 4, 6, 10 rows (a drag selecting downwards),
        /// then all 300; each timed to the drawn window, with the panel's bodies evaluated.
        func selections(_ m: TableTabModel, _ g: GridTableView, _ then: @escaping () -> Void) {
            let sizes = [1, 2, 3, 4, 6, 10, 300]
            var lines: [String] = []
            @MainActor func step(_ k: Int) {
                guard k < sizes.count else {
                    print("wperf: selection with the Row panel open: " + lines.joined(separator: "; "))
                    g.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
                    return at(0.5, then)
                }
                watch.clearSections()
                let n = min(sizes[k], g.numberOfRows)
                let t0 = CACurrentMediaTime()
                g.selectRowIndexes(IndexSet(integersIn: 5..<(5 + min(n, g.numberOfRows - 5))), byExtendingSelection: false)
                if n >= g.numberOfRows - 5 { g.selectAll(nil) }
                g.window?.contentView?.layoutSubtreeIfNeeded()
                g.window?.displayIfNeeded()
                let ms = (CACurrentMediaTime() - t0) * 1000
                let bodies = watch.sections.filter { $0.key.hasPrefix("row panel:") }.map(\.value.count).reduce(0, +)
                lines.append(String(format: "%d rows %.1f ms (panel bodies %d)", g.selectedRowIndexes.count, ms, bodies))
                at(0.4) { step(k + 1) }
            }
            step(0)
        }

        /// The alternating backgrounds as the screen shows them (the window captured as the system composites it): per
        /// unselected row in view, the most common colour at the right edge of each column in view (inside the cell,
        /// left of the line between columns, where text seldom reaches); row r must differ from r + 1 and match r + 2.
        /// `checked` -1 when the window cannot be captured.
        var keptCaptures = 0
        var edgeRows = 0
        func pixelStripes(_ g: GridTableView) -> (checked: Int, wrong: [Int]) {
            guard let w = g.window else { return (-1, []) }
            let file = (NSTemporaryDirectory() as NSString).appendingPathComponent("niu-stripes-\(getpid()).png")
            defer {
                // NIU_STRIPES_KEEP=<folder>: the captures are kept there (debugging the check).
                if let keep = env["NIU_STRIPES_KEEP"] {
                    keptCaptures += 1
                    try? FileManager.default.copyItem(atPath: file, toPath: (keep as NSString).appendingPathComponent("stripes-\(keptCaptures).png"))
                }
                try? FileManager.default.removeItem(atPath: file)
            }
            guard ScreenshotRunner.capture(w, to: file), let rep = NSBitmapImageRep(data: (try? Data(contentsOf: URL(fileURLWithPath: file))) ?? Data()) else { return (-1, []) }
            let scale = CGFloat(rep.pixelsWide) / w.frame.width
            let range = g.rows(in: g.visibleRect)
            let cols = g.columnIndexes(in: g.visibleRect)
            var colour: [Int: UInt32] = [:]
            for r in range.location..<(range.location + range.length) where !g.isRowSelected(r) {
                let rowRect = g.rect(ofRow: r)
                guard g.visibleRect.contains(NSPoint(x: g.visibleRect.midX, y: rowRect.minY + 2)), g.visibleRect.contains(NSPoint(x: g.visibleRect.midX, y: rowRect.maxY - 2)) else { continue }
                var counts: [UInt32: Int] = [:]
                for c in cols {
                    let cr = g.rect(ofColumn: c)
                    for dy in [3.0, rowRect.height - 3] {
                        let pt = NSPoint(x: cr.maxX - 4, y: rowRect.minY + dy)
                        guard g.visibleRect.contains(pt) else { continue }
                        let inWindow = g.convert(pt, to: nil)
                        let px = Int(inWindow.x * scale), py = Int((w.frame.height - inWindow.y) * scale)
                        guard px >= 0, py >= 0, px < rep.pixelsWide, py < rep.pixelsHigh, let col = rep.colorAt(x: px, y: py)?.usingColorSpace(.sRGB) else { continue }
                        let key = (UInt32(col.redComponent * 255) << 16) | (UInt32(col.greenComponent * 255) << 8) | UInt32(col.blueComponent * 255)
                        counts[key, default: 0] += 1
                    }
                }
                if let best = counts.max(by: { $0.value < $1.value })?.key { colour[r] = best }
                if env["NIU_STRIPES_DEBUG"] != nil, r % 10 < 3 {
                    let first = g.convert(NSPoint(x: g.rect(ofColumn: cols.first ?? 0).maxX - 4, y: rowRect.minY + 3), to: nil)
                    print("wperf: debug row \(r) rect \(rowRect) first sample window \(first) px \(Int(first.x * scale)),\(Int((w.frame.height - first.y) * scale)) counts \(counts.map { String(format: "%06x×%d", $0.key, $0.value) }.sorted())")
                }
            }
            func near(_ a: UInt32, _ b: UInt32) -> Bool {
                // A plain loop: as one expression an older compiler (Swift 6.3) gave up type-checking it.
                for shift: UInt32 in [16, 8, 0] {
                    let x = Int((a >> shift) & 0xff), y = Int((b >> shift) & 0xff)
                    if abs(x - y) > 2 { return false }
                }
                return true
            }
            // The two band colours are the two most common ones; a row showing neither is under something translucent
            // (the scroll edge effect under the column titles blurs the row at the top edge): left out, and counted.
            var tally: [UInt32: Int] = [:]
            for c in colour.values { tally[c, default: 0] += 1 }
            let bands = tally.sorted { $0.value > $1.value }.prefix(2).map(\.key)
            let covered = colour.filter { c in !bands.contains { near($0, c.value) } }.map(\.key)
            covered.forEach { colour[$0] = nil }
            if covered.count > 2 { return (colour.count, covered.sorted()) }
            var wrong: [Int] = []
            for (r, c) in colour {
                if let n = colour[r + 1], near(c, n) { wrong.append(r) }
                if let n = colour[r + 2], !near(c, n) { wrong.append(r) }
            }
            edgeRows = covered.count
            return (colour.count, Array(Set(wrong)).sorted())
        }

        /// The alternating backgrounds after everything that changes which row a row view shows: big jumps of the visible
        /// area (a fast fling reuses most row views), AppKit's preparation of rows outside the view (what responsive
        /// scrolling does during a trackpad's momentum), selection and deselection, staged changes, an added and a
        /// deleted row, sort, filter, another page, reload, light and dark, and a horizontal scroll. PASS / FAIL each.
        func stripesStage(_ m: TableTabModel, _ g: GridTableView, _ then: @escaping () -> Void) {
            guard let scroll = g.enclosingScrollView else { return then() }
            let clip = scroll.contentView
            func verify(_ what: String) {
                g.window?.contentView?.layoutSubtreeIfNeeded()
                g.window?.displayIfNeeded()
                let s = g.stripeMismatches()
                check(s.checked > 0 && s.wrong.isEmpty, "stripes after \(what): \(s.checked) rows in view, \(s.wrong.count) wrong\(s.wrong.isEmpty ? "" : ": " + s.wrong.prefix(10).map { "row \($0.row) (filled for \($0.filled)) shows \($0.shows)" }.joined(separator: ", "))")
                if env["NIU_STRIPES_DEBUG"] != nil {
                    let range = g.rows(in: g.visibleRect)
                    var withContents: [Int] = [], extra: [String] = []
                    for r in range.location..<(range.location + range.length) {
                        guard let v = g.rowView(atRow: r, makeIfNecessary: false), let l = v.layer else { continue }
                        if l.contents != nil { withContents.append(r) }
                        let others = (l.sublayers ?? []).filter { $0 !== v.subviews.first?.layer }
                        if !others.isEmpty { extra.append("\(r):\(others.map { "\(type(of: $0)) bg \($0.backgroundColor.map { "\($0.components ?? [])" } ?? "-") contents \($0.contents != nil)" }.joined(separator: "/"))") }
                    }
                    print("wperf: debug after \(what): row layers with contents \(withContents.count) \(withContents.prefix(20)); other sublayers \(extra.prefix(6))")
                }
                let p = pixelStripes(g)
                if p.checked < 0 { print("wperf: stripes on screen after \(what): no screen capture") }
                else {
                    check(p.checked > 10 && p.wrong.isEmpty, "stripes on screen after \(what): \(p.checked) rows (\(edgeRows) under the edge effect left out), \(p.wrong.count) not alternating\(p.wrong.isEmpty ? "" : ": rows " + p.wrong.prefix(16).map(String.init).joined(separator: ", "))")
                }
            }
            func scrollTo(_ y: CGFloat) {
                let top = max(0, (scroll.documentView?.frame.height ?? 0) - clip.bounds.height)
                clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(top, max(0, y)))); scroll.reflectScrolledClipView(clip)
            }
            let rowH = g.rowHeight
            var steps: [(String, () -> Void)] = []
            // Jumps of odd and even numbers of rows, forwards and back.
            for (k, rows) in [7, 33, 61, 1, 120, 3, 200, 59].enumerated() {
                steps.append(("a jump of \(rows) rows \(k % 2 == 0 ? "down" : "up")", {
                    // From the top when a jump down would pass the end.
                    let target = clip.bounds.minY + CGFloat(k % 2 == 0 ? rows : -rows) * rowH
                    scrollTo(target > (scroll.documentView?.frame.height ?? 0) - clip.bounds.height ? CGFloat(rows) * rowH / 3 : target)
                }))
            }
            // A momentum-like scroll as responsive scrolling does it: rows prepared around the view, then many small moves.
            steps.append(("prepared rows around the view and 90 small moves", {
                for i in 0..<90 {
                    let r = clip.bounds.offsetBy(dx: 0, dy: CGFloat(i % 2 == 0 ? 37 : 11))
                    g.prepareContent(in: r.insetBy(dx: 0, dy: -r.height))
                    scrollTo(r.minY)
                    g.window?.contentView?.layoutSubtreeIfNeeded()
                }
            }))
            steps.append(("selecting rows 3–6", { g.selectRowIndexes(IndexSet(integersIn: 3...6), byExtendingSelection: false) }))
            steps.append(("deselecting", { g.deselectAll(nil) }))
            steps.append(("a staged change in the second row", {
                if m.grid.rows.count > 1, m.grid.columns.count > 2 { m.edit(row: 1, col: 2, value: "invented change") }
            }))
            steps.append(("an added row", { m.addRow() }))
            steps.append(("deleting the added row", { m.deleteRows(IndexSet(integer: m.grid.rows.count - 1)) }))
            steps.append(("a row marked for deletion", { m.deleteRows(IndexSet(integer: 4)) }))
            steps.append(("discarding the changes", { m.discard() }))
            steps.append(("a horizontal scroll", { clip.scroll(to: NSPoint(x: clip.bounds.minX + 900, y: clip.bounds.minY)); scroll.reflectScrolledClipView(clip) }))
            steps.append(("dark appearance", { NSApp.appearance = NSAppearance(named: .darkAqua) }))
            steps.append(("light appearance", { NSApp.appearance = NSAppearance(named: .aqua) }))
            steps.append(("the system appearance again", { NSApp.appearance = nil }))
            var model: [(String, () -> Void)] = []
            model.append(("sorting by the second column", { m.sort(column: 1, asc: false) }))
            model.append(("a filter", {
                var r = FilterRule(); r.target = .any; r.op = .contains; r.value = "1"
                m.filters = [r]; m.applyAll()
            }))
            model.append(("removing the filter", { m.filters = []; m.applyAll() }))
            model.append(("the next page", { m.nextPage() }))
            model.append(("the previous page", { m.prevPage() }))
            model.append(("a reload", { m.reload() }))
            @MainActor func next(_ k: Int) {
                if k < 0 {
                    // First: scrolls through the event system (as a trackpad's), down then up, then the checks.
                    return stream(g, horizontal: false, sign: -1, label: "stripes: stream down") {
                        verify("a scroll down through the event system")
                        stream(g, horizontal: false, sign: 1, label: "stripes: stream up") {
                            verify("a scroll up through the event system"); next(0)
                        }
                    }
                }
                if k < steps.count {
                    steps[k].1()
                    return at(0.35) { verify(steps[k].0); next(k + 1) }
                }
                let j = k - steps.count
                guard j < model.count else { return then() }
                model[j].1()
                after({ m.pageStarted == nil }) {
                    at(0.6) {
                        verify(model[j].0)
                        // After each reload of rows, a jump too: rows views move to new rows after the data changed.
                        scrollTo(clip.bounds.minY + 45 * rowH > (scroll.documentView?.frame.height ?? 0) - clip.bounds.height ? 0 : clip.bounds.minY + 45 * rowH)
                        at(0.35) { verify(model[j].0 + " and a jump of 45 rows"); next(k + 1) }
                    }
                }
            }
            next(-1)
        }

        func measure(_ name: String, _ then: @escaping () -> Void) {
            guard let ws = main.workspaces[a.id], let t = ws.space.items.first(where: { $0.name == name }) else {
                print("wperf: FAIL \(name) not listed"); return then()
            }
            let label = String(name.dropFirst("niu_win_".count))
            let key = ws.space.key("table:\(t.id)")
            main.sidebarSelection = .item(a.id, key)
            main.select(.item(a.id, key))
            guard let tab = ws.tabs.first(where: { $0.key == key }), case .table(let m) = tab.content else { print("wperf: FAIL \(label): no tab"); return then() }
            m.showDetail = true
            after({ m.pageStarted == nil && !m.grid.rows.isEmpty || m.error != nil }) {
                if m.limit != 300 { m.changeLimit(300) }
                after({ m.pageStarted == nil && (m.grid.rows.count >= 300 || m.error != nil) }) {
                    m.selection = IndexSet(integer: 1)
                    at(2.0) {
                        guard let g = grid(), let scroll = g.enclosingScrollView else { print("wperf: FAIL \(label): no grid"); return then() }
                        let vis = g.visibleRect
                        print("wperf: \(label): \(m.grid.columns.count) columns, \(m.grid.rows.count) rows on the page; window \(Int(app.window?.frame.width ?? 0))×\(Int(app.window?.frame.height ?? 0)) pt; grid view \(Int(scroll.contentView.bounds.width))×\(Int(scroll.contentView.bounds.height)) pt, \(g.rows(in: vis).length) rows × \(g.columnIndexes(in: vis).count) columns in view, row height \(g.rowHeight) pt; sidebar rows \(main.sidebarOutline?()?.numberOfRows ?? -1); tabs \(app.store.settings.tabLayout); Row panel \(m.showDetail ? "open" : "closed")")
                        if let w = app.window { _ = photograph(w, to: path.replacingOccurrences(of: ".png", with: "-\(label).png")) }
                        // NIU_WINDOW_PERF_STAY=1: set up only and leave the window to the person; quitting (⌘Q)
                        // drops the invented objects. Copy Performance Report then gives what the person's scrolls did.
                        if stay {
                            ScrollPerf.shared.reset()
                            print("wperf: ready for scrolling by hand; quit the app (⌘Q) when done")
                            return
                        }
                        if env["NIU_WINDOW_PERF_ONLY"] == "stripes" { return stripesStage(m, g) { at(0.5, then) } }
                        if env["NIU_WINDOW_PERF_ONLY"] == "panel" { return panelStage(m, g) { sidePanels(m, g) { at(0.5, then) } } }
                        if sampling {
                            @MainActor func axis(_ horizontal: Bool, _ then: @escaping () -> Void) {
                                let name = horizontal ? "horizontal" : "vertical"
                                // The sampler attaches about 1 s after this line and stops the process for about a second
                                // while it does: the streams start after that, so the pause is not one of their frames.
                                print("wperf: SAMPLE \(name) pid \(getpid())")
                                at(2.2) { streams(horizontal, name, then) }
                            }
                            @MainActor func streams(_ horizontal: Bool, _ name: String, _ then: @escaping () -> Void) {
                                ScrollPerf.shared.reset()
                                aggregate = true
                                let end = Date().addingTimeInterval(7)
                                @MainActor func next(_ k: Int) {
                                    guard Date() < end else {
                                        aggregate = false
                                        print("wperf: \(label): \(name), 7 s of streams, all of them:")
                                        for line in ScrollPerf.shared.report() { print("wperf:   " + line) }
                                        var views = 0, cells = 0
                                        func count(_ v: NSView) { views += 1; if v is GridCell { cells += 1 }; v.subviews.forEach(count) }
                                        count(g)
                                        print("wperf:   views under the grid \(views), of them cell views \(cells)")
                                        return at(1.0, then)
                                    }
                                    stream(g, horizontal: horizontal, sign: k % 2 == 0 ? -1 : 1, label: "\(label): \(name) \(k)") { next(k + 1) }
                                }
                                next(0)
                            }
                            return at(1.0) { axis(true) { axis(false) { then() } } }
                        }
                        stream(g, horizontal: true, sign: -1, label: "\(label): horizontal scroll right") {
                            at(0.6) {
                                stream(g, horizontal: true, sign: 1, label: "\(label): horizontal scroll back") {
                                    at(0.6) {
                                        stream(g, horizontal: false, sign: -1, label: "\(label): vertical scroll down") {
                                            at(0.6) {
                                                stream(g, horizontal: false, sign: 1, label: "\(label): vertical scroll up") {
                                                    at(0.6) {
                                                        stripesStage(m, g) { scrollerDrag(m, g) {
                                                            selections(m, g) { panelStage(m, g) { sidePanels(m, g) { at(0.5, then) } } }
                                                        } }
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
        }

        var readyAt: Date?
        after({ main.workspaces[a.id]?.state == .ready && !(main.workspaces[a.id]?.space.items.isEmpty ?? true)
                && { if readyAt == nil { readyAt = Date() }; return Date().timeIntervalSince(readyAt!) > 1.5 }() }) {
            guard let ws = main.workspaces[a.id] else { return }
            // A's tree open as the person has it: the connection, its database, the Tables, Views and Functions folders.
            for f in ["tables", "views", "routines"] {
                let key = "f:\(a.id.uuidString):\(ws.space.isPrimary ? "" : ws.space.id.uuidString + ":")\(f)"
                if !main.isOpen(key) { main.toggle(key) }
            }
            print("wperf: A connected, \(ws.space.items.count) objects and \(ws.space.routines.count) functions; \(app.store.connections.count) connections")
            let names = which.map { "niu_win_" + $0 }
            @MainActor func run(_ i: Int) {
                guard i < names.count else {
                    watch.stop()
                    // The window's SwiftUI root is made at launch and again only when the language changes: opening
                    // tables, panels and rows never makes it again.
                    let made = AppDelegate.contentMade
                    if made != 1 { fails += 1 }
                    print("wperf: \(made == 1 ? "PASS" : "FAIL") the window's content was made \(made) time(s) in the whole scene (at launch only)")
                    print("wperf: done, \(fails) failure(s)")
                    finishNow = true
                    return
                }
                measure(names[i]) { at(0.5) { run(i + 1) } }
            }
            at(1.5) { run(0) }
        }
    }

    /// 94 invented connections in five environments (never connected): the sidebar the person has.
    static func inventConnections(_ app: AppDelegate) {
        let plan: [(EnvTag, Int)] = [(.local, 8), (.development, 12), (.testing, 14), (.staging, 16), (.production, 43)]
        let kinds: [DBKind] = [.postgres, .mysql, .mongo, .redis, .mariadb]
        var n = 0
        for (tag, count) in plan {
            for i in 1...count {
                n += 1
                var c = ConnectionConfig()
                c.name = String(format: "Invented %@ %02d", tag.rawValue, i)
                c.kind = kinds[n % kinds.count]
                c.tag = tag
                c.host = "db\(n).example.internal"
                c.port = c.kind.defaultPort
                c.user = c.kind == .redis ? "" : "app"
                app.store.upsert(c)
            }
        }
    }
}

/// Hands a value to another queue when it is only read there (the scene's prepared events).
struct UncheckedBox<T>: @unchecked Sendable { let value: T; init(_ v: T) { value = v } }
