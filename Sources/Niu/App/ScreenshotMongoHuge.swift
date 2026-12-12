import AppKit

/// `mongo-huge`: how the collection views cope with very large documents. Two invented documents of about 11 MB each
/// (`niu_test_huge.reports`, dropped at the end) on the server in `NIU_MONGO_URL` / `NIU_TLS_MONGO_URL`;
/// the collection opened, then shown as JSON (the first document unfolded, scrolled page by page, everything
/// unfolded), as a Tree (the first document and its large array opened) and as a Table. A thread outside the main one
/// measures how long the main thread keeps the events waiting. Prints `mongo-huge: time …` and `mongo-huge: stall …`
/// lines, `mongo-huge: PASS|FAIL …`, and quits by itself.
extension ScreenshotRunner {
    /// Above this the main thread is said to be blocked (a dropped frame or two is not; a beachball is).
    nonisolated static let hugeStallLimit = 250.0

    /// The invented document: a report with one large array of readings and a long log. `entries` sets its size.
    nonisolated static func hugeDocument(_ n: Int, entries: Int) -> BSONDocument {
        let sensors = ["north-01", "north-02", "dock-07", "cold-room", "roof-east"]
        var readings: [BSON] = []
        readings.reserveCapacity(entries)
        for i in 0..<entries {
            var r: [(String, BSON)] = [
                ("ts", .datetime(1_733_011_200_000 + Int64(i) * 60_000)),
                ("sensor", .string(sensors[i % sensors.count])),
                ("value", .double(Double((i * 37) % 1000) / 10)),
                ("ok", .bool(i % 11 != 0)),
                ("tags", .array([.string("zone-\(i % 4)"), .string(i % 2 == 0 ? "even" : "odd")])),
                ("batch", .objectId(ObjectId(hex: String(format: "65f2%020x", i))!)),
            ]
            if i % 7 == 0 { r.append(("note", .string("Checked by the night shift, reading \(i) of the \"\(sensors[i % sensors.count])\" probe"))) }
            if i % 13 == 0 { r.append(("fault", .null)) }
            if i % 50 == 0 { r.append(("detail", .document(BSONDocument([("count", .int64(Int64(i) * 1_000)), ("ratio", .double(0.25)),
                                                                          ("checked", .bool(true))])))) }
            readings.append(.document(BSONDocument(r)))
        }
        return BSONDocument([
            ("_id", .objectId(ObjectId(hex: String(format: "65f3000000000000000000%02x", n))!)),
            ("title", .string("Warehouse sensor report \(n)")),
            ("site", .document(BSONDocument([("name", .string("North warehouse")), ("city", .string("Girona")), ("zip", .string("17001"))]))),
            ("created", .datetime(1_733_011_200_000)),
            ("total", .int32(Int32(entries))),
            ("final", .bool(n % 2 == 0)),
            ("reviewer", .null),
            ("readings", .array(readings)),
        ])
    }

    /// An invented document with the shape measured on a real stock-snapshot collection (sizes and types only): a few
    /// fields and one array of about 24,500 small objects, mostly 32-bit integers, short strings (14 to 20 bytes) and
    /// some nulls, one object in six holding a nested object of 17 integers; about 11 MB of BSON, depth 4.
    nonisolated static func stockDocument(_ n: Int, entries: Int) -> BSONDocument {
        var lines: [BSON] = []
        lines.reserveCapacity(entries)
        for i in 0..<entries {
            var r: [(String, BSON)] = [
                ("productReferenceCodeForThisStore", .string(String(format: "SKU-%06d-%05d", n, i))),
                ("warehouseLocationCodeAtSnapshot", .string(String(format: "WH%02d-AISLE-%04d-B", i % 7, i % 997))),
                ("lotIdentifierTextFromSupplier", i % 5 == 0 ? .null : .string(String(format: "LOT-%08d", i * 13))),
                ("availableQuantityInStoreNow", .int32(Int32((i * 37) % 500))),
                ("reservedQuantityForOpenOrders", .int32(Int32((i * 11) % 40))),
                ("incomingQuantityFromTransfers", .int32(Int32((i * 7) % 90))),
                ("minimumStockLevelForReorder", .int32(Int32(i % 25))),
                ("lastPhysicalCountDayNumber", .int32(Int32(20_000 + i % 365))),
            ]
            if i % 6 == 0 {
                r.append(("quantityBySizeCodeAtSnapshot", .document(BSONDocument((1...17).map { (String(format: "quantityForSizeCode%02d", $0), .int32(Int32((i + $0) % 60))) }))))
            } else {
                r.append(("quantityBySizeCodeAtSnapshot", .int32(Int32(i % 60))))
            }
            lines.append(.document(BSONDocument(r)))
        }
        return BSONDocument([
            ("_id", .objectId(ObjectId(hex: String(format: "65f4000000000000000000%02x", n))!)),
            ("snapshotLabel", .string(String(format: "snapshot-%03d", n))),
            ("storeNumber", .int32(Int32(n))),
            ("previousSnapshot", .null),
            ("stockLines", .array(lines)),
        ])
    }

    static func mongoHugeScene(app: AppDelegate) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let env = ProcessInfo.processInfo.environment
        let entries = Int(env["NIU_HUGE_ENTRIES"] ?? "") ?? 40_000
        var fails = 0
        @MainActor func check(_ ok: Bool, _ what: String) { print("mongo-huge: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        @MainActor func after(_ ready: @escaping () -> Bool, timeout: Double = 120, _ run: @escaping () -> Void) {
            let end = Date().addingTimeInterval(timeout)
            ScreenshotRunner.after({ ready() || Date() > end }, run)
        }
        @MainActor func later(_ s: Double, _ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { run() } }
        }
        guard let text = env["NIU_MONGO_URL"] ?? env["NIU_TLS_MONGO_URL"], let u = URLComponents(string: text), let host = u.host else {
            print("mongo-huge: needs NIU_MONGO_URL or NIU_TLS_MONGO_URL"); exit(1)
        }
        let dbName = "niu_test_huge"
        var c = ConnectionConfig()
        c.kind = .mongo
        c.name = "Sensors (Mongo)"
        c.host = host; c.port = u.port ?? 27017
        c.user = u.user?.removingPercentEncoding ?? ""
        c.database = dbName
        let password = u.password?.removingPercentEncoding ?? ""

        // The documents, written before the window connects.
        var cc = c
        cc.password = password
        let d = MongoDriver(config: cc)
        guard (try? d.connect()) != nil else { print("mongo-huge: cannot reach the MongoDB server"); exit(1) }
        try? d.dropDatabase(dbName)
        var t0 = Date()
        // NIU_HUGE_SHAPE=stock: the measured stock-snapshot shape, NIU_HUGE_DOCS of them (50 by default, a page).
        let stock = env["NIU_HUGE_SHAPE"] == "stock"
        let count = Int(env["NIU_HUGE_DOCS"] ?? "") ?? (stock ? 50 : 2)
        let lineCount = Int(env["NIU_HUGE_ENTRIES"] ?? "") ?? 24_500
        let docs = (1...count).map { stock ? stockDocument($0, entries: lineCount) : hugeDocument($0, entries: entries) }
        let bytes = docs.map { $0.encode().count }
        print("mongo-huge: time generate \(ms(t0)) ms, BSON sizes \(bytes.map { String(format: "%.1f MB", Double($0) / 1_048_576) })")
        t0 = Date()
        for doc in docs {
            do { _ = try d.insert(db: dbName, coll: "reports", docs: [doc]) } catch { print("mongo-huge: insert failed: \(error)"); exit(1) }
        }
        print("mongo-huge: shape " + DocShape.report(docs).joined(separator: " | "))
        print("mongo-huge: time insert \(ms(t0)) ms")
        d.close()
        cleanups.append {
            guard (try? d.connect()) != nil else { return }
            try? d.dropDatabase(dbName)
            d.close()
        }
        // Off the main thread: how long building the JSON text and its colours takes (it never blocks the window).
        if stock, env["NIU_HUGE_LAYOUT"] == "1" {
            // Where the JSON view's preparation spends its time, step by step (off the main thread there too).
            t0 = Date()
            let l = EJSONLayout.make(docs)
            print("mongo-huge: time json make (documents at once) \(ms(t0)) ms (\(l.lineCount) lines, \(l.length / 1_048_576) M characters, \(l.tokens.count) tokens)")
            t0 = Date()
            let full = EJSONLayout.textStore(l.text)
            print("mongo-huge: time json text store \(ms(t0)) ms (\(full.length))")
            t0 = Date()
            let p = JSONFoldController.prepareTimed(docs)
            print("mongo-huge: time json prepare in all \(ms(t0)) ms; \(p)")
            if env["NIU_HUGE_ONEPASS"] == "1" {
                t0 = Date()
                _ = EJSONLayout.makeInOnePass(docs)
                print("mongo-huge: time json make (one pass) \(ms(t0)) ms")
            }
        }
        if !stock {
            t0 = Date()
            let layout = EJSONLayout.make(docs)
            print("mongo-huge: time json-layout \(ms(t0)) ms (\(layout.lineCount) lines, \(layout.length / 1_048_576) M characters, \(layout.tokens.count) tokens)")
        }

        let monitor = StallMonitor()
        monitor.start()
        app.store.upsert(c)
        app.main.resort()
        app.main.connect(c, password: password, sshPassword: nil, save: false)
        app.main.sidebarSelection = .connection(c.id)
        let main = app.main
        @MainActor func phase(_ name: String, _ since: Date) {
            let s = monitor.take()
            print("mongo-huge: time \(name) \(ms(since)) ms")
            print("mongo-huge: stall \(name) longest \(Int(s.longest)) ms, \(s.over) wait(s) over \(Int(hugeStallLimit)) ms")
            check(s.longest < hugeStallLimit, "\(name): the main thread is never blocked for \(Int(hugeStallLimit)) ms or more (longest \(Int(s.longest)) ms)")
        }
        @MainActor func finish() {
            monitor.stop()
            print("mongo-huge: done, \(fails) failure(s)")
            app.store.connections.forEach { main.disconnect($0.id) }
            runCleanups()
            removeThrowawayFolder()
            exit(fails == 0 ? 0 : 1)
        }
        @MainActor func textView() -> NSTextView? { NSApp.windows.lazy.compactMap { $0.contentView.flatMap(Self.findTextView) }.first }

        after({ main.workspaces[c.id].map { $0.state == .ready && $0.items.contains { $0.name == "reports" } } ?? false }) {
            guard let ws = main.workspaces[c.id] else { print("mongo-huge: no workspace"); return finish() }
            _ = monitor.take()
            var t = Date()
            ws.openCollection("reports")
            guard case .mongoCollection(let m)? = ws.activeTab?.content else { print("mongo-huge: no collection tab"); return finish() }
            after({ !m.running && m.docs.count == count }) {
                phase("open (find, tree shown)", t)
                // The stock shape: the switches the probe makes on the real collection, measured the same way.
                if stock {
                    let watch = MainStallWatch.shared
                    watch.start()
                    watch.reset()
                    // The JSON view's progress shows within 100 ms of the switch while the page is laid out: the
                    // time the model was switched to JSON against the time the progress was set to show (both
                    // stamped where they happen; a poll alone would start late when the switch blocks the main thread).
                    @MainActor final class Seen { var started: Date?; var at: Double? }
                    let seen = Seen()
                    let progress = m.json.progress
                    let poll = Timer(timeInterval: 0.01, repeats: true) { _ in
                        MainActor.assumeIsolated {
                            if seen.started == nil, m.viewMode == .json { seen.started = m.viewModeSince }
                            if let s = seen.started, seen.at == nil, let shown = progress.shownAt, shown >= s {
                                seen.at = shown.timeIntervalSince(s) * 1000
                            }
                        }
                    }
                    RunLoop.main.add(poll, forMode: .common)
                    PerfProbe.switchViews(m, label: "collection") {
                        poll.invalidate()
                        let ms = seen.at ?? -1
                        check(ms >= 0 && ms < 100, "the JSON view shows its progress \(Int(ms)) ms after the switch to JSON (under 100 ms)")
                        print("mongo-huge: stalls over 100 ms: \(watch.stalls.count)")
                        for st in watch.stalls.sorted(by: { $0.ms > $1.ms }).prefix(20) { print("mongo-huge:   stall \(Int(st.ms)) ms (running \(Int(st.cpu)) ms) — \(st.label)") }
                        check(watch.stalls.isEmpty, "no main-thread stretch over 100 ms while switching views")
                        finish()
                    }
                    return
                }
                // JSON: shown, the first document unfolded, scrolled, everything unfolded.
                t = Date()
                m.viewMode = .json
                after({ m.json.layout != nil && !m.json.building && (textView()?.textStorage?.length ?? 0) > 0 }) {
                    textView()?.displayIfNeeded()
                    phase("json shown", t)
                    let tv = textView()
                    check(tv != nil, "json: the text view is there")
                    t = Date()
                    if let first = m.json.layout?.documentLines.first, m.json.collapsed.contains(first) { m.json.toggle(line: first) }
                    after({ !m.json.building }) {
                        textView()?.displayIfNeeded()
                        phase("json unfold the first document", t)
                        var steps: [Double] = []
                        @MainActor func scrollStep(_ k: Int) {
                            guard k < 40, let tv = textView(), let clip = tv.enclosingScrollView?.contentView else {
                                let sorted = steps.sorted()
                                let p95 = sorted.isEmpty ? 0 : sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
                                print("mongo-huge: time json scroll 40 pages: median \(Int(sorted.isEmpty ? 0 : sorted[sorted.count / 2])) ms, p95 \(Int(p95)) ms, longest \(Int(sorted.last ?? 0)) ms")
                                phase("json scroll", t)
                                t = Date()
                                print("mongo-huge: begin json unfold everything")
                                let topBefore = m.json.visibleTopLine
                                m.json.expandAll()
                                after({ !m.json.building }) { later(0.3) {
                                    // Expand All keeps the line that was at the top there (the scroll after the render).
                                    let topAfter = m.json.visibleTopLine
                                    // Far into a text this large the place is AppKit's estimate (JSONFoldController.scroll(toLine:)).
                                    let off = abs((topBefore ?? -9) - (topAfter ?? 9))
                                    check(off <= 1, "unfold everything keeps the top line in place, within a line this far into 45 M characters (\(topBefore ?? -1) → \(topAfter ?? -1))")
                                    textView()?.displayIfNeeded()
                                    phase("json unfold everything", t)
                                    begin("json jump", pause: false) {
                                        let end = (textView()?.textStorage?.length ?? 0)
                                        t = Date()
                                        textView()?.scrollRangeToVisible(NSRange(location: max(0, end - 1), length: 0))
                                        textView()?.enclosingScrollView?.displayIfNeeded()
                                        phase("json jump to the end", t)
                                        t = Date()
                                        later(2) {
                                            phase("json idle 2 s after the jump", t)
                                            tree()
                                        }
                                    }
                                } 
                                }
                                return
                            }
                            let s = Date()
                            let y = clip.bounds.minY + clip.bounds.height * (k < 30 ? 1 : 400)
                            tv.scroll(NSPoint(x: 0, y: y))
                            tv.enclosingScrollView?.displayIfNeeded()
                            steps.append(Date().timeIntervalSince(s) * 1000)
                            later(0.02) { scrollStep(k + 1) }
                        }
                        t = Date()
                        _ = monitor.take()
                        scrollStep(0)
                    }
                }
            }

            /// With NIU_HUGE_SAMPLE_PAUSE=1, a pause after each "begin" line, so a sampler started by it is
            /// running when the work starts (the pause is not timed).
            @MainActor func begin(_ name: String, pause: Bool = true, _ then: @escaping @MainActor () -> Void) {
                print("mongo-huge: begin \(name)")
                guard pause, env["NIU_HUGE_SAMPLE_PAUSE"] == "1" else { return then() }
                later(1.5) { _ = monitor.take(); then() }
            }
            @MainActor func tree() {
                print("mongo-huge: begin tree")
                t = Date()
                m.viewMode = .tree
                after({ m.treeActions.controller != nil }) {
                    later(0.3) {
                        phase("tree shown", t)
                        begin("tree reveal") {
                        t = Date()
                        _ = m.treeActions.reveal(doc: 0, steps: [.key("readings"), .index(entries - 1), .key("sensor")])
                        print("mongo-huge: time tree reveal call \(ms(t)) ms")
                        later(0.5) {
                            phase("tree open the large array", t)
                            t = Date()
                            m.viewMode = .table
                            after({ !m.table.paths.isEmpty }) {
                                later(0.3) {
                                    phase("table shown", t)
                                    finish()
                                }
                            }
                        }
                        }
                    }
                }
            }
        }
    }

    nonisolated private static func ms(_ since: Date) -> Int { Int(Date().timeIntervalSince(since) * 1000) }

    private static func findTextView(_ v: NSView) -> NSTextView? {
        if let t = v as? JSONTextView, !t.isHiddenOrHasHiddenAncestor { return t }
        for s in v.subviews { if let t = findTextView(s) { return t } }
        return nil
    }
}

/// Measures, from a thread of its own, how late the main thread runs a block sent to it every 5 ms: the longest wait
/// since the last `take()` and how many waits were over `ScreenshotRunner.hugeStallLimit`.
final class StallMonitor: @unchecked Sendable {
    private let lock = NSLock()
    private var longest = 0.0
    private var over = 0
    private var running = false

    func start() {
        lock.withLock { running = true }
        Thread.detachNewThread { [self] in
            while lock.withLock({ running }) {
                let sent = DispatchTime.now().uptimeNanoseconds
                let done = DispatchSemaphore(value: 0)
                DispatchQueue.main.async { [self] in
                    let wait = Double(DispatchTime.now().uptimeNanoseconds - sent) / 1_000_000
                    lock.withLock {
                        longest = max(longest, wait)
                        if wait >= ScreenshotRunner.hugeStallLimit { over += 1 }
                    }
                    done.signal()
                }
                done.wait()
                usleep(5_000)
            }
        }
    }

    func stop() { lock.withLock { running = false } }

    func take() -> (longest: Double, over: Int) {
        lock.withLock {
            defer { longest = 0; over = 0 }
            return (longest, over)
        }
    }
}
