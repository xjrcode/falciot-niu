import AppKit

/// `redis-sidebar-two`: two Redis connections whose database is db0 (the server in `NIU_TLS_REDIS_URL`, plain port),
/// with an invented Bull / BullMQ keyspace of about 50,000 keys in db0 (queues `niu-*`, removed at the end):
/// - `niu-mail`: BullMQ with meta, id, wait, completed and its job hashes;
/// - `niu-thumbs`: only numbered job hashes and their `:logs` lists (jobs removed from every list, no meta);
/// - `niu-reports`: Bull 3 with id, completed and its job hashes.
/// Connects A, then B, switches between them, disconnects and reconnects A, and at each step prints what each
/// connection holds (model) and what the sidebar's outline shows under it (rows, levels, disclosure triangles).
/// Prints `redis-sidebar: PASS|FAIL …` and quits by itself.
/// `NIU_SIDEBAR_TWO_STRESS=1`: like the person's window instead: 94 saved connections in groups, 40 more invented
/// queues with failed jobs, A and B in "Local" with B sorting above A and connected through the SSH server of
/// `NIU_SSH_TEST_ALIAS` while A's queues are still being found (slowed to 2.5 s), the reveal-after-connect scroll,
/// a failed connect that moves A back to its group, and the server dropping every connection.
extension ScreenshotRunner {
    nonisolated static let redisTestQueues = ["niu-mail", "niu-thumbs", "niu-reports"]

    /// The invented keyspace (`thumbs` job hashes with logs: `jobs`; the others a tenth of it each).
    nonisolated static func seedBull(_ d: RedisDriver, jobs: Int) throws {
        var batch: [[String]] = []
        func flush(_ force: Bool = false) throws {
            if batch.count >= 2_000 || (force && !batch.isEmpty) { _ = try d.pipeline(batch); batch.removeAll() }
        }
        func job(_ queue: String, _ id: Int, finished: Bool) -> [String] {
            ["HSET", "bull:\(queue):\(id)", "name", "render", "data", "{\"file\":\"demo-\(id).png\"}", "opts", "{\"attempts\":3}",
             "timestamp", String(1_733_011_200_000 + id * 1_000), "processedOn", String(1_733_011_201_000 + id * 1_000)]
                + (finished ? ["finishedOn", String(1_733_011_202_000 + id * 1_000), "returnvalue", "{\"ok\":true}"] : [])
        }
        // BullMQ, with its lists.
        let small = max(10, jobs / 10)
        batch.append(["HSET", "bull:niu-mail:meta", "opts.maxLenEvents", "10000", "version", "bullmq:5.12.0"])
        batch.append(["SET", "bull:niu-mail:id", String(small)])
        for i in 1...small {
            batch.append(job("niu-mail", i, finished: i % 3 != 0))
            batch.append(i % 3 == 0 ? ["RPUSH", "bull:niu-mail:wait", String(i)] : ["ZADD", "bull:niu-mail:completed", String(i), String(i)])
            try flush()
        }
        // Only job hashes and logs.
        for i in 1...jobs {
            batch.append(job("niu-thumbs", i, finished: true))
            batch.append(["RPUSH", "bull:niu-thumbs:\(i):logs", "resized", "uploaded"])
            try flush()
        }
        // Bull 3.
        batch.append(["SET", "bull:niu-reports:id", String(small)])
        for i in 1...small {
            batch.append(job("niu-reports", i, finished: true))
            batch.append(["ZADD", "bull:niu-reports:completed", String(i), String(i)])
            try flush()
        }
        try flush(true)
    }

    nonisolated static let manyTestQueues = (1...40).map { String(format: "niu-q%02d", $0) }

    /// Forty small BullMQ queues, some with failed and waiting jobs.
    nonisolated static func seedManyQueues(_ d: RedisDriver) throws {
        var batch: [[String]] = []
        for (n, q) in manyTestQueues.enumerated() {
            batch.append(["HSET", "bull:\(q):meta", "version", "bullmq:5.12.0"])
            batch.append(["SET", "bull:\(q):id", "20"])
            for j in 0..<(n % 7) { batch.append(["ZADD", "bull:\(q):failed", String(j), String(j + 1)]) }
            for j in 0..<(n % 3) { batch.append(["RPUSH", "bull:\(q):wait", String(j + 10)]) }
        }
        _ = try d.pipeline(batch)
    }

    /// Every invented queue key (`bull:niu-*`).
    nonisolated static func unseedBull(_ d: RedisDriver) {
        guard let keys = try? d.scanAll(match: "bull:niu-*", limit: 2_000_000, type: nil) else { return }
        var i = 0
        while i < keys.count {
            _ = try? d.command(["DEL"] + keys[i..<min(keys.count, i + 1_000)])
            i += 1_000
        }
    }

    /// The selection a sidebar row view stands for (its `RowAnchorView`).
    static func rowValue(_ v: NSView) -> SidebarSelection? {
        if let a = v as? RowAnchorView, let value = a.value { return value }
        for s in v.subviews { if let f = rowValue(s) { return f } }
        return nil
    }

    typealias SidebarDrawnRow = (level: Int, expandable: Bool, expanded: Bool, value: SidebarSelection?, text: String)

    /// The sidebar's rows as the outline view has them: level, a disclosure triangle or not, expanded, and what the row
    /// stands for (its `RowAnchorView`'s selection: `connection <name>` or `<name> · <local key>`; "-" for a row without
    /// one, such as "Loading…"). Read a screen at a time, scrolling the list through and back: a row view made for a
    /// row out of view can still hold another row's content until it is shown, so only rows on screen are trusted.
    static func readSidebarRows(_ done: @escaping @MainActor ([SidebarDrawnRow]) -> Void) {
        guard let app = NSApp.delegate as? AppDelegate, let o = app.main.sidebarOutline?(), let sv = o.enclosingScrollView else {
            done([]); return
        }
        let start = sv.contentView.bounds.origin
        let page = max(40, sv.contentView.bounds.height * 0.7)
        var values: [Int: SidebarSelection] = [:]
        // Each row's level and triangle as the app draws them (the list's own outline is flat: every row at its top level).
        var shapes: [Int: (level: Int, disclosure: Bool?)] = [:]
        var y: CGFloat = 0
        func name(_ id: UUID) -> String { app.store.connections.first { $0.id == id }?.name ?? id.uuidString }
        @MainActor func finish() {
            sv.contentView.scroll(to: start)
            sv.reflectScrolledClipView(sv.contentView)
            done((0..<o.numberOfRows).map { r in
                let item = o.item(atRow: r)
                let value = values[r]
                let text: String
                switch value {
                case .connection(let id)?: text = "connection " + name(id)
                case .item(let id, let key)?: text = name(id) + " · " + WorkspaceTab.split(key).1
                case nil: text = "-"
                }
                _ = item
                let shape = shapes[r]
                return (shape?.level ?? 0, shape?.disclosure != nil, shape?.disclosure == true, value, text)
            })
        }
        @MainActor func step() {
            sv.contentView.scroll(to: NSPoint(x: start.x, y: y))
            sv.reflectScrolledClipView(sv.contentView)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                MainActor.assumeIsolated {
                    let vis = o.rows(in: o.visibleRect)
                    for r in vis.location..<(vis.location + vis.length) {
                        if let v = o.rowView(atRow: r, makeIfNecessary: false) {
                            if let value = rowValue(v) { values[r] = value }
                            if let l = levelView(v) { shapes[r] = (l.level, l.disclosure) }
                        }
                    }
                    if y + sv.contentView.bounds.height >= o.frame.height { finish() } else { y += page; step() }
                }
            }
        }
        step()
    }

    static func redisSidebarScene(app: AppDelegate, path: String) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let env = ProcessInfo.processInfo.environment
        var fails = 0
        @MainActor func check(_ ok: Bool, _ what: String) { print("redis-sidebar: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        @MainActor func after(_ ready: @escaping () -> Bool, timeout: Double = 30, _ run: @escaping () -> Void) {
            let end = Date().addingTimeInterval(timeout)
            ScreenshotRunner.after({ ready() || Date() > end }, run)
        }
        @MainActor func later(_ s: Double, _ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { run() } }
        }
        // NIU_SIDEBAR_TWO_KIND=mongo: the same steps with two Mongo connections to the same database.
        let mongo = env["NIU_SIDEBAR_TWO_KIND"] == "mongo"
        let stress = !mongo && env["NIU_SIDEBAR_TWO_STRESS"] == "1"
        SidebarHealth.echo = true
        if stress, let cfg = env["NIU_SSH_TEST_CONFIG"] {
            setenv("NIU_SSH_CONFIG", cfg, 1)
            if let kh = env["NIU_SSH_TEST_KNOWN_HOSTS"] { setenv("NIU_SSH_KNOWN_HOSTS", kh, 1) }
        }
        let password: String
        var seederBox: RedisDriver?
        func config(_ name: String, ssh: Bool = false) -> ConnectionConfig? {
            var c = ConnectionConfig()
            c.name = name; c.tag = .staging
            if stress { c.tag = .local; c.group = "Local" }
            if mongo {
                guard let text = env["NIU_MONGO_URL"] ?? env["NIU_TLS_MONGO_URL"], let u = URLComponents(string: text), let host = u.host else { return nil }
                c.kind = .mongo; c.host = host; c.port = u.port ?? 27017; c.user = u.user?.removingPercentEncoding ?? ""
                c.database = mongoShopDB
            } else {
                guard let text = env["NIU_TLS_REDIS_URL"], let u = URLComponents(string: text), let host = u.host,
                      let port = u.queryItems?.first(where: { $0.name == "plain" })?.value.flatMap(Int.init) else { return nil }
                c.kind = .redis; c.host = host; c.port = port; c.database = "0"
                if ssh {
                    // The SSH server reaches the Redis server's published port on the Docker host.
                    guard let alias = env["NIU_SSH_TEST_ALIAS"] else { return nil }
                    c.ssh.enabled = true; c.ssh.host = alias; c.host = "host.docker.internal"
                }
            }
            return c
        }
        guard let a = config(mongo ? "Shop A" : stress ? "Queues Two" : "Queues A"),
              let b = config(mongo ? "Shop B" : stress ? "Queues One" : "Queues B", ssh: stress) else {
            print("redis-sidebar: needs NIU_TLS_REDIS_URL (or, for mongo, NIU_MONGO_URL / NIU_TLS_MONGO_URL)"); exit(1)
        }
        let url = URLComponents(string: (mongo ? env["NIU_MONGO_URL"] ?? env["NIU_TLS_MONGO_URL"] : env["NIU_TLS_REDIS_URL"]) ?? "")
        password = url?.password?.removingPercentEncoding ?? ""
        if mongo {
            seedShop(a, password: password)
        } else {
            var seedConfig = a
            seedConfig.password = password
            let seeder = RedisDriver(config: seedConfig)
            do {
                try seeder.connect()
                unseedBull(seeder)
                let t0 = Date()
                try seedBull(seeder, jobs: Int(env["NIU_BULL_JOBS"] ?? "") ?? 20_000)
                if stress { try seedManyQueues(seeder) }
                let n = (try? seeder.command(["DBSIZE"]))?.int ?? -1
                print("redis-sidebar: seeded db0 in \(Int(Date().timeIntervalSince(t0) * 1000)) ms, \(n) keys in db0")
            } catch { print("redis-sidebar: cannot seed: \(error)"); exit(1) }
            cleanups.append { unseedBull(seeder); seeder.close() }
            seederBox = seeder
        }
        // Every listing / discovery a little slow, so switching and reconnecting happen while loads are in flight.
        let delay = LockedValue(stress ? 2.5 : 0.6)
        let failNext = LockedValue(false)
        MongoDriver.testHook.set { _, _ in Thread.sleep(forTimeInterval: delay.get()) }
        BullService.testHook.set {
            Thread.sleep(forTimeInterval: delay.get())
            if failNext.get() { failNext.set(false); throw DBError("injected: the server closed the connection") }
        }
        /// A still of the window beside the scene's picture (`<name>-<suffix>.png`).
        @MainActor func still(_ suffix: String) {
            guard let w = app.window else { return }
            let file = path.replacingOccurrences(of: ".png", with: "-\(suffix).png")
            print("redis-sidebar: still \(suffix): \(photograph(w, to: file) ? "saved" : "FAILED")")
        }
        if stress {
            // 94 saved connections in all: the invented fixtures, never opened, and sixty-six more.
            addFakeConnections(app)
            let tags = EnvTag.allCases
            for i in 1...66 {
                var f = ConnectionConfig()
                f.name = String(format: "Fixture %02d", i); f.kind = [.postgres, .mysql, .redis, .mongo][i % 4]
                f.tag = tags[i % tags.count]; f.group = "Fixtures \(i % 6 + 1)"
                f.host = "db-fixture-\(i).example.internal"; f.port = f.kind.defaultPort
                app.store.upsert(f)
            }
        }
        cleanups.append { MongoDriver.testHook.set(nil); BullService.testHook.set(nil) }
        app.store.upsert(a)
        app.store.upsert(b)
        app.main.resort()
        let main = app.main

        @MainActor func describe(_ c: ConnectionConfig) -> String {
            guard let ws = main.workspaces[c.id] else { return "\(c.name): not connected" }
            let p = ws.primary
            return "\(c.name): ws \(ws.state) dbs \(ws.databases.count) several \(ws.hasSeveralDatabases) open \(ws.openSpaces.map(\.name)) "
                + "primary '\(p.name)' isOpen \(p.isOpen) space \(p.state) loaded \(p.itemsLoaded) loading \(p.loadingItems) queues \(p.queues.map(\.name)) "
                + "row c open \(main.isOpen("c:" + c.id.uuidString)) s open \(main.isOpen("s:" + p.id.uuidString)) selected \(main.selectedConnection == c.id)"
        }
        /// The sidebar rows under connection `c` (up to the next row at its level), as `level ▸/▾/· text`.
        var lastRows: [SidebarDrawnRow] = []
        @MainActor func branch(_ c: ConnectionConfig) -> [SidebarDrawnRow] {
            let rows = lastRows
            guard let i = rows.firstIndex(where: { $0.value == .connection(c.id) }) else {
                print("redis-sidebar: no row for \(c.name) among \(rows.count): \(rows.map(\.text))")
                return []
            }
            var out = [rows[i]]
            var j = i + 1
            while j < rows.count, rows[j].level > rows[i].level { out.append(rows[j]); j += 1 }
            return out
        }
        @MainActor func observe(_ tag: String) {
            for c in [a, b] {
                print("redis-sidebar: \(tag): model \(describe(c))")
                for r in branch(c) {
                    print("redis-sidebar: \(tag):   \(String(repeating: "  ", count: r.level))\(r.expandable ? (r.expanded ? "▾" : "▸") : "·") \(r.text)")
                }
            }
        }
        /// What a connected, opened connection must show: db0 with a triangle, open, with Keys, Console and the queues.
        let expected = Set(redisTestQueues + (stress ? manyTestQueues : []))
        @MainActor func healthy(_ c: ConnectionConfig, _ tag: String, withQueues: Bool = true) {
            let rows = branch(c)
            let db = rows.first { $0.text.hasSuffix(" · space") }
            if mongo {
                let shell = rows.contains { $0.text.hasSuffix(" · action:shell") }
                let colls = rows.filter { $0.text.contains(" · coll:") }.count
                check(db?.expandable == true && shell && colls >= 2, "\(tag): \(c.name) shows its database with its triangle, Shell and the collections (\(colls))")
                return
            }
            let keys = rows.contains { $0.text.hasSuffix(" · redis:keys") }
            let queues = main.workspaces[c.id]?.primary.queues.map(\.name) ?? []
            check(db?.expandable == true && keys, "\(tag): \(c.name) shows db0 with its triangle and its rows (Keys…)")
            guard withQueues else { print("redis-sidebar: \(tag): \(c.name) queues \(queues.count), error \(main.workspaces[c.id]?.primary.itemsError ?? "-")"); return }
            check(Set(queues) == expected, "\(tag): \(c.name) found the \(expected.count) invented queues (\(queues.count))")
        }
        @MainActor func ready(_ c: ConnectionConfig) -> Bool {
            guard let ws = main.workspaces[c.id] else { return false }
            let p = ws.primary
            return ws.state == .ready && p.isOpen && !p.loadingItems && (mongo ? !p.items.isEmpty : !p.queues.isEmpty)
        }
        @MainActor func select(_ c: ConnectionConfig) {
            main.sidebarSelection = .connection(c.id)
            main.select(.connection(c.id))
        }
        @MainActor func finish() {
            print("redis-sidebar: done, \(fails) failure(s)")
            app.store.connections.forEach { main.disconnect($0.id) }
            runCleanups()
            removeThrowawayFolder()
            exit(fails == 0 ? 0 : 1)
        }
        @MainActor func connect(_ c: ConnectionConfig) { main.connect(c, password: password, sshPassword: nil, save: false); select(c) }

        /// The steps: what to do, then (once `until` holds, and a second more for the list to settle) what is checked:
        /// nothing (a search is showing), A, or both.
        @MainActor func ws(_ c: ConnectionConfig) -> WorkspaceModel? { main.workspaces[c.id] }
        @MainActor func idle(_ c: ConnectionConfig) -> Bool { ws(c).map { $0.state != .connecting && !$0.primary.loadingItems } ?? false }
        let stressSteps: [(name: String, act: @MainActor () -> Void, until: @MainActor () -> Bool, checks: Int)] = [
            ("S1 A connected from the sidebar, B (over SSH, listed above A) connected while A's queues are still being found", {
                main.sidebarScroll?.set(CGPoint(x: 0, y: 100_000))
                main.revealConnection = a.id
                connect(a)
                later(0.8) { main.revealConnection = b.id; connect(b) }
            }, { ready(a) && ready(b) }, 2),
            ("S2 A selected", { select(a) }, { true }, 2),
            ("S3 B selected", { select(b) }, { true }, 2),
            ("S4 B reconnected over SSH while A finds its queues again", {
                if let p = ws(a)?.primary { Task { await p.loadItems() } }
                main.disconnect(b.id)
                later(0.3) { main.revealConnection = b.id; connect(b) }
            }, { ready(a) && ready(b) }, 2),
            ("S5 A fails to connect (back in Local, open, with its error), then connects", {
                var bad = a; bad.port = 1
                app.store.upsert(bad)
                main.disconnect(a.id)
                later(0.3) {
                    main.connect(bad, password: password, sshPassword: nil, save: false)
                    after({ if case .failed = ws(a)?.state { return true }; return false }, timeout: 30) {
                        later(1) {
                            readSidebarRows { rows in
                                lastRows = rows
                                observe("S5 while failed")
                                app.store.upsert(a)
                                main.revealConnection = a.id
                                connect(a)
                            }
                        }
                    }
                }
            }, { ready(a) && ready(b) }, 2),
            ("S6 the server drops every connection, then the queues are read again", {
                _ = try? seederBox?.command(["CLIENT", "KILL", "TYPE", "normal", "SKIPME", "yes"])
                later(0.5) {
                    if let p = ws(a)?.primary { Task { await p.loadItems() } }
                    if let p = ws(b)?.primary { Task { await p.loadItems() } }
                }
            }, { idle(a) && idle(b) }, -2),
            ("S7 Retry after the drop", {
                if let p = ws(a)?.primary { Task { await p.loadItems() } }
                if let p = ws(b)?.primary { Task { await p.loadItems() } }
            }, { idle(a) && idle(b) }, -2),
            ("S8 A selected", { select(a) }, { true }, -2),
        ]
        let plainSteps: [(name: String, act: @MainActor () -> Void, until: @MainActor () -> Bool, checks: Int)] = [
            ("1 A connected", {
                connect(a)
                // While its queues are being found: "Loading…" under Keys and Console.
                if !mongo {
                    after({ ws(a).map { $0.state == .ready && $0.primary.loadingItems && SidebarSpaceStatus.of($0.primary, in: $0) == .loading } ?? false }) {
                        later(0.2) { still("loading") }
                    }
                }
            }, { ready(a) }, 1),
            ("2 B connected", { connect(b) }, { ready(b) }, 2),
            ("3 A selected", { select(a) }, { true }, 2),
            ("4 B selected", { select(b) }, { true }, 2),
            ("5 search typed in This Connection", { main.search = "niu-th" }, { true }, 0),
            ("6 search cleared", { main.search = "" }, { true }, 2),
            ("7 search in All Connections", { main.search = "niu-"; main.searchScope = .all }, { true }, 0),
            ("8 search cleared", { main.search = "" }, { true }, 2),
            ("9 A's db0 closed and opened", {
                if let s = main.workspaces[a.id]?.primary { main.toggle("s:" + s.id.uuidString); main.toggle("s:" + s.id.uuidString) }
            }, { true }, 2),
            ("10 A disconnected and reconnected, B connected while A finds its queues", {
                main.disconnect(a.id)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                    MainActor.assumeIsolated {
                        connect(a)
                        main.disconnect(b.id)
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { MainActor.assumeIsolated { connect(b) } }
                    }
                }
            }, { ready(a) && ready(b) }, 2),
            ("11 A selected", { select(a) }, { true }, 2),
            ("12 A's queues cannot be read (injected): the error in place, with Retry", {
                failNext.set(!mongo)
                if let p = ws(a)?.primary { Task { await p.loadItems() } }
            }, { idle(a) }, -2),
            ("13 Retry", {
                if !mongo {
                    let p = ws(a)?.primary
                    check(p.map { $0.itemsError?.contains("injected") == true && SidebarSpaceStatus.of($0, in: ws(a)!) == .failed($0.itemsError!) } ?? false,
                          "a failed discovery shows its error where the queues go (\(p?.itemsError ?? "-"))")
                    still("error")
                }
                if let p = ws(a)?.primary { Task { await p.loadItems() } }
            }, { idle(a) }, 2),
        ]
        /// A's branch closed and opened again through the model (what a person folding and unfolding it does): it opens
        /// with the same rows.
        @MainActor func rebuildCheck() {
            guard main.sidebarOutline?() != nil else { check(false, "the health check finds the sidebar's list"); return finish() }
            check(true, "the health check finds the sidebar's list (the one holding its rows)")
            let shape: ([SidebarDrawnRow]) -> [String] = { rows in
                let saved = lastRows; lastRows = rows; defer { lastRows = saved }
                return branch(a).map { "\($0.level) \($0.expandable) \($0.expanded) \($0.text)" }
            }
            readSidebarRows { rows in
                let before = shape(rows)
                let reports = SidebarHealth.reports
                let key = "c:" + a.id.uuidString
                main.toggle(key)
                later(0.15) { if !main.isOpen(key) { main.toggle(key) } }
                later(0.05) {
                    let closed = !main.isOpen("c:" + a.id.uuidString)
                    later(1.5) {
                        readSidebarRows { rows in
                            lastRows = rows
                            observe("redrawn")
                            let after = shape(rows)
                            check(closed && main.isOpen("c:" + a.id.uuidString) && before == after && before.count > 3,
                                  "folding A's branch and opening it again gives the same \(before.count) rows")
                            healthy(a, "after a redraw", withQueues: false)
                            healthy(b, "after a redraw", withQueues: false)
                            print("redis-sidebar: health reports \(SidebarHealth.reports) (\(SidebarHealth.reports - reports) after the redraw)")
                            check(SidebarHealth.reports == 0, "the drawn sidebar matched the model after every change (\(SidebarHealth.reports) mismatch report(s))")
                            // The whole path on the real list: A's Keys (Shell) row, a leaf, expected to have rows under it.
                            guard let p = ws(a)?.primary else { return finish() }
                            let keys = SidebarSelection.item(a.id, p.key(mongo ? "action:shell" : "redis:keys"))
                            main.sidebarScroll?.set(.zero)
                            main.revealRow = keys
                            later(0.8) {
                                SidebarHealth.testWanted = [keys]
                                let found = SidebarHealth.check(main)
                                SidebarHealth.testWanted = []
                                check(found.count == 1 && found.first?.connection == a.id && SidebarHealth.reports == 1,
                                      "the health check reports a row drawn without rows under it, from the real list (\(found.count))")
                                later(1) { finish() }
                            }
                        }
                    }
                }
            }
        }
        let steps = stress ? stressSteps : plainSteps
        @MainActor func run(_ i: Int) {
            guard i < steps.count else { return rebuildCheck() }
            let st = steps[i]
            let t0 = Date()
            st.act()
            after({ Date().timeIntervalSince(t0) > 0.3 && st.until() }, timeout: 120) {
                later(1) { readSidebarRows { rows in
                    lastRows = rows
                    observe(st.name)
                    // Negative: the drawn rows only (the queues may rightly be an error after a drop).
                    if abs(st.checks) >= 1 { healthy(a, st.name, withQueues: st.checks > 0) }
                    if abs(st.checks) >= 2 { healthy(b, st.name, withQueues: st.checks > 0) }
                    run(i + 1)
                } }
            }
        }
        run(0)
    }
}
