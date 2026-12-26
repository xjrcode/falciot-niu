// What the app does in the film, and its recording. film.sh compiles this file with a patched copy of Sources/Niu
// (film.patch calls `Film.scene` and `Film.record`); it is never part of the product. README.md says what to change.
//
// Every time below is a second of the film, the same clock film.swift draws with.
import AppKit
import AVFoundation
import FalciotBusinessCentral
import ScreenCaptureKit

@MainActor final class Film: NSObject, SCRecordingOutputDelegate {
    /// The seconds of the film the recording covers: from the end of the cover to a little past the closing card.
    static let start = 4.5, end = 47.5
    /// The MongoDB of this take, given by film.sh: each language has its own, so the database is called "sales" in both.
    static let mongoPort = Int(ProcessInfo.processInfo.environment["FILM_MONGO"] ?? "") ?? 39872
    /// Called over and over with the time while it records; set once everything is ready.
    static var tick: ((Double) -> Void)?

    // MARK: recording

    static func record(_ w: NSWindow, _ path: String) {
        Task { @MainActor in
            do {
                w.setFrame(NSRect(x: 40, y: 70, width: 1360, height: 850), display: true)
                for _ in 0..<300 where tick == nil { try await Task.sleep(for: .milliseconds(100)) }
                guard let tick else { print("the scene did not get ready"); exit(3) }
                // The sidebar at its narrowest: the rest is for what the film shows.
                func splits(_ v: NSView) -> [NSSplitView] { (v as? NSSplitView).map { [$0] } ?? v.subviews.flatMap(splits) }
                if let s = w.contentView.map(splits)?.first(where: { $0.isVertical && $0.arrangedSubviews.count > 1 }) { s.setPosition(230, ofDividerAt: 0) }
                w.makeFirstResponder(nil)   // the search field would keep its blue ring all along
                try await Task.sleep(for: .seconds(1.5))
                let list = try await SCShareableContent.currentProcess
                guard let win = list.windows.first(where: { $0.windowID == CGWindowID(w.windowNumber) }) else { print("no window"); exit(2) }
                let conf = SCStreamConfiguration()
                conf.ignoreShadowsSingleWindow = true
                conf.includeChildWindows = true   // the Review Changes sheet
                conf.width = Int(win.frame.width) * 2
                conf.height = Int(win.frame.height) * 2
                conf.showsCursor = false
                conf.minimumFrameInterval = CMTime(value: 1, timescale: 30)
                let stream = SCStream(filter: SCContentFilter(desktopIndependentWindow: win), configuration: conf, delegate: nil)
                let file = SCRecordingOutputConfiguration()
                file.outputURL = URL(fileURLWithPath: path)
                file.outputFileType = .mp4
                file.videoCodecType = .h264
                let delegate = Film()
                let out = SCRecordingOutput(configuration: file, delegate: delegate)
                try stream.addRecordingOutput(out)
                try await stream.startCapture()
                let base = CACurrentMediaTime()
                while true {
                    let t = CACurrentMediaTime() - base + start
                    tick(t)
                    if t > end { break }
                    try await Task.sleep(for: .milliseconds(15))
                }
                try await stream.stopCapture()
                try await Task.sleep(for: .seconds(1))
                print("recorded", out.recordedDuration.seconds, delegate)
                ScreenshotRunner.runCleanups()
                ScreenshotRunner.removeThrowawayFolder()
                exit(0)
            } catch { print("error", error); exit(1) }
        }
    }

    // MARK: data

    /// With the demo's customers, products and orders, twenty tables in four layers. The path of the film crosses them
    /// all: cities, customers, orders, invoices.
    nonisolated static let schema = """
        CREATE TABLE cities (id INTEGER PRIMARY KEY, name TEXT NOT NULL);
        INSERT INTO cities (name) SELECT DISTINCT city FROM customers ORDER BY city;
        ALTER TABLE customers ADD COLUMN city_id INTEGER REFERENCES cities(id);
        UPDATE customers SET city_id = (SELECT id FROM cities WHERE cities.name = customers.city);
        CREATE TABLE invoices (id INTEGER PRIMARY KEY, order_id INTEGER UNIQUE REFERENCES orders(id), number TEXT);
        INSERT INTO invoices SELECT id, id, 'INV-' || id FROM orders WHERE status IN ('paid', 'shipped');
        CREATE TABLE categories (id INTEGER PRIMARY KEY, name TEXT);
        CREATE TABLE suppliers (id INTEGER PRIMARY KEY, name TEXT);
        CREATE TABLE carriers (id INTEGER PRIMARY KEY, name TEXT);
        CREATE TABLE coupons (id INTEGER PRIMARY KEY, code TEXT);
        ALTER TABLE products ADD COLUMN category_id INTEGER REFERENCES categories(id);
        CREATE TABLE warehouses (id INTEGER PRIMARY KEY, city_id INTEGER REFERENCES cities(id), name TEXT);
        CREATE TABLE stores (id INTEGER PRIMARY KEY, city_id INTEGER REFERENCES cities(id), name TEXT);
        CREATE TABLE contracts (id INTEGER PRIMARY KEY, supplier_id INTEGER REFERENCES suppliers(id), signed_at TEXT);
        CREATE TABLE stock (id INTEGER PRIMARY KEY, product_id INTEGER REFERENCES products(id), warehouse_id INTEGER REFERENCES warehouses(id));
        CREATE TABLE reviews (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers(id), product_id INTEGER REFERENCES products(id));
        CREATE TABLE addresses (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers(id), street TEXT);
        CREATE TABLE purchases (id INTEGER PRIMARY KEY, contract_id INTEGER REFERENCES contracts(id), product_id INTEGER REFERENCES products(id));
        CREATE TABLE order_items (id INTEGER PRIMARY KEY, order_id INTEGER REFERENCES orders(id), product_id INTEGER REFERENCES products(id));
        CREATE TABLE order_coupons (id INTEGER PRIMARY KEY, order_id INTEGER REFERENCES orders(id), coupon_id INTEGER REFERENCES coupons(id));
        CREATE TABLE shipments (id INTEGER PRIMARY KEY, order_id INTEGER REFERENCES orders(id), carrier_id INTEGER REFERENCES carriers(id));
        CREATE TABLE refunds (id INTEGER PRIMARY KEY, order_id INTEGER REFERENCES orders(id), amount REAL);
        """

    /// What the history shows, oldest first: row of orders, status (nil: as it was) and total. The last one is the
    /// slip the film takes back: 15.49 for 154.90, in order 1006.
    static let edits: [(row: Int, status: String?, total: String)] = [
        (0, "processing", "42.90"), (1, "processing", "89.50"), (5, "processing", "124.90"),
        (0, "shipped", "47.90"), (1, "shipped", "95.50"), (5, "shipped", "154.90"), (5, nil, "15.49"),
    ]

    /// The checkout of an order. Closed, its card has nine plain fields at the left and, at the right, three objects
    /// opened one level; open, it shows what is inside those too.
    static func checkout(_ i: Int) -> BSONDocument {
        func doc(_ f: [(String, BSON)]) -> BSON { .document(BSONDocument(f)) }
        let names = ["Anna Puig", "Marc Soler", "Laia Vidal", "Anna Puig", "Júlia Roca", "Oriol Mas", "Clara Font", "Jordi Camps", "Pau Ferrer", "Marc Soler"]
        let totals = [47.90, 95.50, 19, 29, 89.50, 154.90, 9.90, 48.90, 59, 24.90]
        let app = [2, 6, 8, 10].contains(i)
        return BSONDocument([
            ("order_id", .int32(Int32(1000 + i))),
            ("channel", .string(app ? "App" : "Web")),
            ("total", .double(totals[i - 1])),
            ("currency", .string("EUR")),
            ("gift", .bool(i % 3 == 0)),
            ("language", .string("ca")),
            ("created_at", .datetime(1_777_716_000_000 + Int64(i) * 86_400_000)),
            ("version", .int32(3)),
            ("customer", doc([("name", .string(names[i - 1])),
                              ("loyalty", doc([("tier", .string(i % 2 == 0 ? "Gold" : "Silver")), ("points", .int32(Int32(180 + i * 210)))]))])),
            ("session", doc([("device", .string(app ? "iPhone" : "Mac")),
                             ("campaign", doc([("source", .string("newsletter")), ("name", .string("spring-2026"))]))])),
            ("items", .array((i == 6 ? [("Rain jacket", 89.50), ("Knit sweater", 65.40)] : [("Canvas tote", totals[i - 1] - 5), ("Gift wrap", 5)])
                .map { doc([("title", .string($0.0)), ("price", .double(($0.1 * 100).rounded() / 100))]) })),
        ])
    }

    // MARK: the scene

    private static func loaded(_ m: TableTabModel) -> Bool { !m.loading && !m.grid.rows.isEmpty }

    private static func open(_ ws: WorkspaceModel, _ name: String) -> TableTabModel? {
        guard let t = ws.items.first(where: { $0.name == name }) else { return nil }
        ws.openTable(t)
        if case .table(let m)? = ws.activeTab?.content { return m }
        return nil
    }

    static func scene(_ ws: WorkspaceModel) {
        guard let orders = open(ws, "orders") else { return }
        func save(_ i: Int) {
            guard i < edits.count else { connect(ws); return }
            let e = edits[i]
            func col(_ name: String) -> Int { orders.grid.columns.firstIndex { $0.name == name } ?? 0 }
            if let s = e.status { orders.edit(row: e.row, col: col("status"), value: s) }
            orders.edit(row: e.row, col: col("total"), value: e.total)
            ws.applyPending { ok in
                print("saved", i, ok)
                let until = Date().addingTimeInterval(0.18)
                ScreenshotRunner.after({ Date() > until && loaded(orders) }) { save(i + 1) }
            }
        }
        ScreenshotRunner.after({ loaded(orders) }) { save(0) }
    }

    /// The other two sources: the MongoDB and the payments API that film.sh started on this Mac.
    private static func connect(_ ws: WorkspaceModel) {
        guard let app = NSApp.delegate as? AppDelegate, let shop = ws.session.sql else { return }
        let main = app.main, store = app.store
        store.settings.globalSQL.guideHidden = true
        store.settings.pivotTinted = true
        var channels = ConnectionConfig()
        channels.kind = .mongo; channels.name = "Events"; channels.host = "127.0.0.1"; channels.port = mongoPort
        channels.database = "sales"; channels.tag = .local
        do {
            let driver = MongoDriver(config: channels)
            try driver.connect()
            _ = try driver.insert(db: channels.database, coll: "checkout", docs: [6, 1, 2, 3, 4, 5, 7, 8, 9, 10].map(checkout))
            driver.close()
        } catch { print("mongo failed", error); return }
        var pay = ConnectionConfig()
        pay.kind = .graphql; pay.name = "Payments"; pay.tag = .local
        pay.options["service.url"] = "http://127.0.0.1:38192/graphql"
        pay.options[GraphQLAPI.tokenHeaderOption] = "X-Access-Token"
        store.upsert(channels); main.connect(channels, password: "", sshPassword: nil, save: false)
        store.upsert(pay); main.connect(pay, password: "niu-demo-only", sshPassword: nil, save: false)
        main.resort()
        Task {
            do { try await ws.session.perform { try shop.execute(schema) } } catch { print("sql error", error) }
            await ws.loadItems()
            ScreenshotRunner.after({
                main.globalSQLSources().count >= 3
                    && main.workspaces[pay.id]?.items.contains { $0.name == "orders" } == true
                    && main.workspaces[channels.id]?.items.contains { $0.name == "checkout" } == true
            }) { play(ws, main: main, store: store, mongo: channels.id, api: pay.id) }
        }
    }

    private static func play(_ ws: WorkspaceModel, main: MainModel, store: ConnectionStore, mongo: UUID, api: UUID) {
        let shop = ws.session.config.id
        func alias(_ k: DBKind) -> String { main.globalSQLSources().first { $0.kind == k }?.alias ?? "" }
        func show(_ id: UUID) { main.sidebarSelection = .connection(id); main.select(.connection(id)) }
        guard let api = main.workspaces[api], let payments = open(api, "orders"), let mw = main.workspaces[mongo] else { return }
        ScreenshotRunner.after({ loaded(payments) && !payments.columns.isEmpty }) {
            let names = payments.columns.map(\.name)
            let wanted = ["name", "financialStatus", "total.amount", "total.currencyCode", "createdAt"].filter(names.contains)
            payments.setGridChoice(GridColumnChoice(hidden: names.filter { !wanted.contains($0) }))
            payments.showDetail = false
            let ready = Date().addingTimeInterval(0.7)
            ScreenshotRunner.after({ Date() >= ready && loaded(payments) }) { payments.columnsMoved(wanted) }
        }
        mw.openCollection("checkout")
        guard case .mongoCollection(let checkout)? = mw.activeTab?.content else { return }
        checkout.viewMode = .cards
        let query = """
            WITH sales AT @\(alias(.sqlite)) AS (
              SELECT i.number, o.id, t.name AS city, o.total FROM cities t
              JOIN customers c ON c.city_id = t.id
              JOIN orders o ON o.customer_id = c.id JOIN invoices i ON i.order_id = o.id
            ),
            source AT @\(alias(.mongo)) AS (
              db.checkout.find({}, { _id: 0, order_id: 1, channel: 1 })
            ),
            payments AT @\(alias(.graphql)) AS (
              { orders(first: 10) { nodes { name financialStatus } } }
            )
            SELECT s.number, s.city, m.channel, s.total FROM sales s
            JOIN source m ON m.order_id = s.id JOIN payments p ON p.name = s.number
            WHERE p.financialStatus = 'PAID' ORDER BY s.number
            """
        show(shop)
        // Twenty tables would push the payments API out of sight: the shop's folders are closed, and the sidebar shows the
        // three connections from beginning to end.
        for folder in ["tables", "views"] { main.collapsed.insert("f:\(shop.uuidString):\(folder)") }
        ws.openSchemaMap(focus: nil)
        guard case .schemaMap(let map)? = ws.activeTab?.content else { return }
        map.whole = true
        ScreenshotRunner.after({ map.loaded && map.columns.count >= map.graph.tables.count }) {
            map.selection = nil
            map.fit()
            print("tables", map.graph.tables.count)
            var history: ChangeHistoryTabModel?
            var global: GlobalSQLModel?
            var steps: [(at: Double, run: () -> Void)] = [
                (6.8, { map.setPath(from: "cities") }),
                (8.5, {
                    map.setPath(to: "invoices")
                    print("path", map.paths.first.map { map.graph.describe($0, columns: false) } ?? "none", "of", map.paths.count)
                }),
                (13.5, {
                    ws.openChangeHistory()
                    if case .changes(let h)? = ws.activeTab?.content { history = h; h.database = nil; h.select(h.entries.first?.id) }
                }),
                (15.9, { if let h = history, let e = h.selected { h.restore(e) } }),
                (18.0, { ws.applyPending { ok in ws.reviewing = false; print("restored", ok) } }),
                (19.3, { history?.select(history?.entries.first?.id) }),
                (20.5, { show(mongo) }),
                (23.0, {
                    if let c = checkout.cardActions.controller as? DocumentCardsController, let first = c.roots.first { c.setOpen(first, true) }
                }),
                (26.0, { show(api.session.config.id) }),
                (27.2, { payments.selection = IndexSet(integer: 3) }),
                (28.7, { payments.selection = IndexSet(integer: 5) }),
                (30.0, {
                    show(shop)
                    ws.openGlobalSQL(main: main, store: store, text: query)
                    if case .globalSQL(let g)? = ws.activeTab?.content { global = g }
                }),
                (33.7, { global?.run(at: 0) }),
                (37.6, {
                    guard let g = global else { return }
                    print("rows", g.result?.rows as Any, g.error as Any)
                    g.rows?.showDetail = false
                    g.summary.chosen = SummarySpec(rows: ["city"], column: "channel", value: "total", function: .sum, sort: .value)
                    g.summary.view = .pivot
                }),
                (41.9, { global?.summary.chart = .bars; global?.summary.view = .chart }),
            ]
            tick = { t in
                while let s = steps.first, t >= s.at { steps.removeFirst(); s.run() }
            }
        }
    }
}
