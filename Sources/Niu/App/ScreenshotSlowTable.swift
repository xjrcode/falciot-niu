import AppKit

/// `slow-table-pg` (needs NIU_MCP_PG_URL): opening slow tables the way a sidebar click does, with the main thread
/// watched by a 10 ms heartbeat. On the server, dropped at exit: `niu_test_slow`, a view whose every read sleeps
/// 4 s (its page and its count), and `niu_test_wide`, 200 text columns by 2,000 rows. Prints `slow: …` lines (the
/// longest main-thread stall of each step, PASS/FAIL checks) and pictures `<path>-loading.png` (the running panel)
/// and `<path>-cancelled.png`; the run's own picture is the wide table.
extension ScreenshotRunner {
    static let slowTableViews: Set<String> = ["slow-table-pg"]

    static func slowTableScene(app: AppDelegate, path: String) {
        setvbuf(stdout, nil, _IOLBF, 0)
        guard let text = ProcessInfo.processInfo.environment["NIU_MCP_PG_URL"], let u = URLComponents(string: text), let host = u.host else {
            print("slow: FAIL needs NIU_MCP_PG_URL"); return
        }
        let main = app.main
        main.screenshot = false
        var c = ConnectionConfig()
        c.kind = .postgres
        c.name = "Shop"
        c.tag = .staging
        c.host = host; c.port = u.port ?? DBKind.postgres.defaultPort
        c.user = u.user ?? ""; c.database = String(u.path.dropFirst())
        let password = u.password ?? ""
        var cc = c
        cc.password = password
        let d = PostgresDriver(config: cc)
        guard (try? d.connect()) != nil else { print("slow: FAIL cannot reach the server"); return }
        _ = try? d.execute("DROP VIEW IF EXISTS public.niu_test_slow")
        _ = try? d.execute("DROP TABLE IF EXISTS public.niu_test_wide")
        _ = try? d.execute("""
            CREATE VIEW public.niu_test_slow AS SELECT g AS id, 'item ' || g AS name, g * 1.5 AS price
            FROM generate_series(1, 200) g, (SELECT pg_sleep(4)) s
            """)
        let cols = (1...200).map { "c\($0) text" }.joined(separator: ", ")
        _ = try? d.execute("CREATE TABLE public.niu_test_wide (id serial PRIMARY KEY, \(cols))")
        let vals = (1...200).map { "'value ' || g || '-\($0)'" }.joined(separator: ", ")
        _ = try? d.execute("INSERT INTO public.niu_test_wide (\((1...200).map { "c\($0)" }.joined(separator: ", "))) SELECT \(vals) FROM generate_series(1, 2000) g")
        d.close()
        cleanups.append {
            guard (try? d.connect()) != nil else { return }
            _ = try? d.execute("DROP VIEW IF EXISTS public.niu_test_slow")
            _ = try? d.execute("DROP TABLE IF EXISTS public.niu_test_wide")
            d.close()
        }

        app.store.upsert(c)
        main.resort()
        main.connect(c, password: password, sshPassword: nil, save: false)
        main.sidebarSelection = .connection(c.id)

        // The heartbeat: the longest gap between two 10 ms ticks since the last reset, less the 10 ms.
        var last = Date(), worst = 0.0
        let beat = Timer(timeInterval: 0.01, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = Date()
                let gap = now.timeIntervalSince(last) - 0.01
                if gap > 0.25 { print("slow: main thread stalled \(Int(gap * 1000)) ms (until \(now.timeIntervalSince1970))") }
                worst = max(worst, gap)
                last = now
            }
        }
        RunLoop.main.add(beat, forMode: .common)
        func reset() { last = Date(); worst = 0 }
        func ms(_ s: Double) -> String { "\(Int(s * 1000)) ms" }
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("slow: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        func at(_ seconds: Double, _ run: @escaping () -> Void) {
            let t = Date().addingTimeInterval(seconds)
            after({ Date() >= t }, run)
        }

        after({ main.workspaces[c.id].map { $0.state == .ready && !$0.loadingItems && !$0.items.isEmpty } ?? false }) {
            guard let ws = main.workspaces[c.id], let s = ws.openSpaces.first,
                  let slow = ws.items.first(where: { $0.name == "niu_test_slow" }),
                  let wide = ws.items.first(where: { $0.name == "niu_test_wide" }) else { print("slow: FAIL test objects not listed"); return }
            @MainActor func model(_ t: TableRef) -> TableTabModel? {
                for tab in ws.tabs { if case .table(let m) = tab.content, m.table.id == t.id { return m } }
                return nil
            }
            // 1. The slow view, as a click on its sidebar row does.
            print("slow: pid \(getpid()) opening the slow view")
            reset()
            let clicked = Date()
            let row = SidebarSelection.item(c.id, s.key("table:\(slow.id)"))
            main.sidebarSelection = row
            main.select(row)
            let m = model(slow)
            check(m != nil && ws.activeTab?.key == s.key("table:\(slow.id)"), "the tab is created and selected at once (\(ms(Date().timeIntervalSince(clicked))) after the click)")
            check(m?.pageStarted != nil, "the running panel is up at once (\(m?.pagePhase ?? "-"))")
            at(1.5) {
                check(m?.pageStarted != nil, "after 1.5 s the panel still shows the read under way")
                if let w = app.window { _ = photograph(w, to: path.replacingOccurrences(of: ".png", with: "-loading.png")) }
                // Taking the picture is the check's own work on the main thread: not counted.
                reset()
            }
            after({ m?.pageStarted == nil }) {
                print("slow: page on screen \(ms(Date().timeIntervalSince(clicked))) after the click; longest main-thread stall \(ms(worst))")
                check(worst < 0.25, "no main-thread stall of 250 ms or more while the page was read")
                check(m?.counting == true, "the rows are being counted (\"counting…\")")
                reset()
                after({ m?.loading == false }) {
                    print("slow: count done \(ms(Date().timeIntervalSince(clicked))) after the click (total \(m?.total.map(String.init) ?? "nil")); longest stall \(ms(worst))")
                    check(worst < 0.25, "no main-thread stall of 250 ms or more while counting")
                    // 2. Cancel: the slow view read again, then Cancel after a second.
                    reset()
                    m?.reload()
                    at(1.0) {
                        m?.cancelLoad()
                        check(m?.pageStarted == nil && m?.loading == false && m?.notice != nil, "Cancel takes the panel away and says why")
                        if let w = app.window { _ = photograph(w, to: path.replacingOccurrences(of: ".png", with: "-cancelled.png")) }
                        reset()
                        let rowsBefore = m?.grid.rows.count ?? -1
                        // 3. The wide table, while the server still runs the cancelled read: it waits its turn.
                        at(0.3) {
                            print("slow: opening the wide table")
                            reset()
                            let clicked2 = Date()
                            let row2 = SidebarSelection.item(c.id, s.key("table:\(wide.id)"))
                            main.sidebarSelection = row2
                            main.select(row2)
                            let w2 = model(wide)
                            check(w2?.pageStarted != nil, "the wide table's tab shows the panel at once")
                            after({ w2?.pageStarted == nil }) {
                                print("slow: wide table page on screen \(ms(Date().timeIntervalSince(clicked2))) after the click (\(w2?.grid.rows.count ?? -1) rows × \(w2?.columns.count ?? -1) columns); longest stall \(ms(worst))")
                                // Before GridCell was made cheap: 16 s here and 17 s more after the page (a second reload).
                                check(worst < 3, "the wide table's page costs the main thread under 3 s (cells for 30 rows × 202 columns)")
                                check(m?.grid.rows.count == rowsBefore, "the cancelled read did not land in the slow view's tab")
                                // How much of the grid AppKit thinks is on screen, and how many cell views it made.
                                if let c = app.window?.contentView {
                                    var grids: [GridTableView] = []
                                    @MainActor func walk(_ v: NSView) { if let g = v as? GridTableView, !g.isHiddenOrHasHiddenAncestor { grids.append(g) }; v.subviews.forEach(walk) }
                                    walk(c)
                                    for g in grids {
                                        var cells = 0
                                        g.enumerateAvailableRowViews { rv, _ in cells += (rv as? GridRowView)?.cellCount ?? 0 }
                                        print("slow: grid columns in view \(g.columnIndexes(in: g.visibleRect).count), rows in view \(g.rows(in: g.visibleRect).length), row views \({ var n = 0; g.enumerateAvailableRowViews { _, _ in n += 1 }; return n }())")
                                        print("slow: grid \(g.numberOfRows) rows × \(g.numberOfColumns) cols, frame \(g.frame.size), scroll \(g.enclosingScrollView?.frame.size ?? .zero), visible \(g.visibleRect.size), cells shown by rows \(cells)")
                                    }
                                }
                                reset()
                                after({ w2?.loading == false }) {
                                    at(1.0) {
                                        print("slow: wide table settled; longest stall after the page \(ms(worst))")
                                        check(worst < 0.25, "no second reload of the wide grid after its page (no foreign keys changed)")
                                        print("slow: \(fails == 0 ? "all passed" : "\(fails) failed")")
                                        beat.invalidate()
                                        // Done: the picture, the server's objects dropped, the profile removed.
                                        if let w = app.window { _ = photograph(w, to: path) }
                                        runCleanups()
                                        removeThrowawayFolder()
                                        exit(fails == 0 ? 0 : 1)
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
