import AppKit

/// Several databases of one connection open at once; BigQuery's dataset requests; the code font and tab layout
/// settings. Offline parts always run; live parts with the MCP containers (PostgreSQL, MySQL) and the TLS MongoDB.
/// Every database made here is named `niu_test_mdb_*` and dropped at the end, also after a failure.
@MainActor
enum SelfTestMultiDB {
    static func run(_ check: (Bool, String) -> Void) {
        bigQuery(check)
        keys(check)
        settings(check)
        metrics(check)
        let env = ProcessInfo.processInfo.environment
        if env["NIU_MCP_TEST"] == "1" {
            if let u = env["NIU_MCP_PG_URL"], let c = SelfTestServerAdmin.config(.postgres, u) { sqlLive(c, check) }
            if let u = env["NIU_MCP_MYSQL_URL"], let c = SelfTestServerAdmin.config(.mysql, u) { sqlLive(c, check) }
        }
        if env["NIU_MONGO_TEST"] == "1" || env["NIU_TLS_TEST"] == "1",
           let url = env["NIU_MONGO_URL"] ?? env["NIU_TLS_MONGO_URL"] {
            mongoLive(url, check)
        }
    }

    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }

    // MARK: offline

    /// What a dataset's connection sends (no server: BigQuery is checked offline only).
    private static func bigQuery(_ check: (Bool, String) -> Void) {
        let body = BigQueryDriver.queryBody(sql: "SELECT * FROM orders", project: "my-proj", dataset: "sales", location: "EU")
        let ds = body["defaultDataset"] as? [String: String]
        check(ds == ["projectId": "my-proj", "datasetId": "sales"] && body["query"] as? String == "SELECT * FROM orders"
              && body["location"] as? String == "EU" && body["useLegacySql"] as? Bool == false,
              "bigquery: a dataset's query names it as defaultDataset (unqualified tables resolve there)")
        check(BigQueryDriver.queryBody(sql: "SELECT 1", project: "p", dataset: nil, location: nil)["defaultDataset"] == nil
              && BigQueryDriver.queryBody(sql: "SELECT 1", project: "p", dataset: "", location: nil)["defaultDataset"] == nil,
              "bigquery: the project's own connection sends no default dataset")
        // Location: before, the connection's Location went on every job ("Not found: Dataset p:ds was not found in
        // location EU" for a dataset elsewhere). Now none without a default dataset (BigQuery routes the job by the
        // datasets it names), the default dataset's own location with one, the Location field only as a fallback.
        check(BigQueryDriver.jobLocation(defaultDataset: nil, datasetLocation: nil, connectionLocation: "EU") == nil
              && BigQueryDriver.queryBody(sql: "select * from Sales.Orders limit 1", project: "p", dataset: nil, location: nil)["location"] == nil,
              "bigquery: a query without a default dataset is sent with no location, whatever the Location field says")
        check(BigQueryDriver.jobLocation(defaultDataset: "sales", datasetLocation: "europe-west1", connectionLocation: "EU") == "europe-west1",
              "bigquery: with a default dataset, the job goes to that dataset's own location, not the Location field")
        check(BigQueryDriver.jobLocation(defaultDataset: "sales", datasetLocation: nil, connectionLocation: "EU") == "EU"
              && BigQueryDriver.jobLocation(defaultDataset: "sales", datasetLocation: nil, connectionLocation: nil) == nil,
              "bigquery: the Location field is the fallback when the dataset's location cannot be read")
        let mis = BigQueryDriver.misplacedDataset("Not found: Dataset shop-analytics:SomeDataset was not found in location EU")
        check(mis?.project == "shop-analytics" && mis?.dataset == "SomeDataset" && mis?.location == "EU"
              && BigQueryDriver.misplacedDataset("Not found: Dataset example.com:proj:sales was not found in location US")?.project == "example.com:proj"
              && BigQueryDriver.misplacedDataset("Not found: Table p:ds.t was not found in location EU") == nil,
              "bigquery: the wrong-location error is recognised (and only it), with the dataset to look up before the one retry")
        var dd = ConnectionConfig(); dd.kind = .bigquery
        check(BigQueryDriver.defaultDataset(dd) == nil, "bigquery: no Default dataset: no default dataset (as before)")
        dd.options[BigQueryDriver.defaultDatasetOption] = " sales "
        check(BigQueryDriver.defaultDataset(dd) == "sales", "bigquery: the connection's Default dataset is the queries' default dataset")
        dd.options[BigQueryDriver.datasetOption] = "events"
        check(BigQueryDriver.defaultDataset(dd) == "events", "bigquery: a dataset's own connection uses that dataset")
        check(WorkspaceModel.firstDataset(["analytics", "sales"], preferred: "sales") == "sales"
              && WorkspaceModel.firstDataset(["analytics", "Sales"], preferred: "sales") == "Sales"
              && WorkspaceModel.firstDataset(["analytics", "sales"], preferred: "gone") == "analytics"
              && WorkspaceModel.firstDataset(["analytics"], preferred: "") == "analytics",
              "bigquery: on connect the Default dataset opens when listed, else the first dataset")
        check(BigQueryDriver.queryPath(project: "my proj") == "/projects/my%20proj/queries"
              && BigQueryDriver.tablesPath(project: "p", dataset: "a/b") == "/projects/p/datasets/a%2Fb/tables?maxResults=1000",
              "bigquery: request paths encode the project and the dataset")
        var c = ConnectionConfig(); c.kind = .bigquery; c.database = "my-proj"
        let one = WorkspaceModel.config(c, database: "sales")
        check(one.options[BigQueryDriver.datasetOption] == "sales" && one.database == "my-proj" && BigQueryDriver(config: one).defaultDataset == "sales",
              "bigquery: a dataset opened beside others gets a connection of its own bound to it")
        var r = ConnectionConfig(); r.kind = .redis
        var p = ConnectionConfig(); p.kind = .postgres; p.database = "shop"
        check(WorkspaceModel.config(r, database: "db3").database == "3" && WorkspaceModel.config(p, database: "crm").database == "crm",
              "multi-db: a Redis database opens by its index, a SQL database by its name")
    }

    private static func keys(_ check: (Bool, String) -> Void) {
        let id = UUID()
        let k = WorkspaceTab.key("table:public.orders", space: id)
        let (sid, local) = WorkspaceTab.split(k)
        let (none, plain) = WorkspaceTab.split("server:roles")
        check(sid == id && local == "table:public.orders" && none == nil && plain == "server:roles",
              "multi-db: a tab key carries its database (space) and splits back; a server tab has none")
    }

    /// Settings written by a build without these keys still load; the new ones round-trip; a bad value keeps its
    /// default alone.
    private static func settings(_ check: (Bool, String) -> Void) {
        let old = #"{"theme":"dark","language":"ca","historyEnabled":false,"mcpPort":7400}"#
        let dec = JSONDecoder(), invalid = AppSettings.InvalidFields()
        dec.userInfo[AppSettings.invalidFieldsKey] = invalid
        let s = try? dec.decode(AppSettings.self, from: Data(old.utf8))
        check(s?.theme == "dark" && s?.language == "ca" && s?.historyEnabled == false && s?.codeFontFamily == "" && s?.codeFontSize == 12
              && s?.tabLayout == "horizontal" && s?.verticalTabs == false && invalid.names.isEmpty,
              "settings: a file from before the font and tab settings loads, with their defaults")
        var n = AppSettings()
        n.codeFontFamily = "Menlo"; n.codeFontSize = 15; n.tabLayout = "vertical"; n.tabColumnWidth = 260
        let back = (try? JSONEncoder().encode(n)).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        check(back?.codeFontFamily == "Menlo" && back?.codeFontSize == 15 && back?.verticalTabs == true && back?.tabColumnWidth == 260,
              "settings: the code font, its size and the tab layout are saved and read back")
        let bad = #"{"theme":"light","codeFontSize":"huge","tabLayout":"vertical"}"#
        let inv2 = AppSettings.InvalidFields(), dec2 = JSONDecoder()
        dec2.userInfo[AppSettings.invalidFieldsKey] = inv2
        let b = try? dec2.decode(AppSettings.self, from: Data(bad.utf8))
        check(b?.codeFontSize == 12 && b?.theme == "light" && b?.tabLayout == "vertical" && inv2.names == ["codeFontSize"],
              "settings: a font size of the wrong type keeps 12 and costs nothing else")
        let unknown = CodeFont.normalized(FontSetting(family: "No Such Font Family 123", face: "", size: 40))
        let fine = CodeFont.normalized(FontSetting(family: "Menlo", face: "", size: 16))
        check(unknown.family == "" && unknown.size == 12 && fine.family == "Menlo" && fine.size == 16,
              "code font: an uninstalled family falls back to the system font, a size out of 9–24 to 12")
    }

    /// Row heights and starting column widths follow the font.
    private static func metrics(_ check: (Bool, String) -> Void) {
        let before = (CodeFont.setting(.table), CodeFont.setting(.code))
        defer { CodeFont.apply(table: before.0, code: before.1) }
        CodeFont.apply(family: "", size: 12)
        let base = GridMetrics.rowHeight(CodeFont.grid)
        check(base == 21 && CodeFont.grid.pointSize == 11.5, "code font: the default gives grid rows of 21 pt, cells at 11.5 pt as before (\(base))")
        let rev = CodeFont.model.revision
        CodeFont.apply(family: "Helvetica", size: 20)
        let big = GridMetrics.rowHeight(CodeFont.grid)
        check(CodeFont.model.revision != rev && CodeFont.setting(.table).family == "Helvetica" && CodeFont.grid.familyName == "Helvetica" && big > base + 6,
              "code font: a larger proportional font is applied at once and makes taller rows (\(big) pt)")
        let samples = ["iiiiiiiiiiiiiiii"], mono = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        let wMono = GridMetrics.columnWidth(name: "x", samples: samples, font: mono)
        let wProp = GridMetrics.columnWidth(name: "x", samples: samples, font: NSFont(name: "Helvetica", size: 11.5)!)
        let wWide = GridMetrics.columnWidth(name: "x", samples: ["MMMMMMMMMMMMMMMM"], font: NSFont(name: "Helvetica", size: 23)!)
        let longest = GridMetrics.columnWidth(name: "x", samples: [String(repeating: "W", count: 400)], font: NSFont(name: "Helvetica", size: 23)!)
        check(wProp < wMono && wWide > wMono && longest <= 420 * 2 && longest > 420,
              "code font: column widths are measured in the cell font (narrow letters narrower, a large font wider, capped by size)")
        check(!CodeFont.families.monospaced.isEmpty && CodeFont.families.monospaced.contains("Menlo") && CodeFont.families.proportional.contains("Helvetica"),
              "code font: installed families are listed, monospaced ones apart")
    }

    // MARK: live SQL

    private static func sqlLive(_ base: ConnectionConfig, _ check: (Bool, String) -> Void) {
        let tag = "multi-db \(base.kind.rawValue)"
        let pg = base.kind == .postgres
        let a = "niu_test_mdb_a", b = "niu_test_mdb_b"
        func driver(_ c: ConnectionConfig) -> SQLDriver { pg ? PostgresDriver(config: c) : MySQLDriver(config: c) }
        let admin = driver(base)
        func cleanup() { for db in [a, b] { _ = try? admin.execute(pg ? "DROP DATABASE IF EXISTS \(db) WITH (FORCE)" : "DROP DATABASE IF EXISTS \(db)") } }
        do {
            try admin.connect()
            cleanup()
            for (db, v) in [(a, "a"), (b, "b")] {
                _ = try admin.execute("CREATE DATABASE \(db)")
                var cc = base; cc.database = db
                let d = driver(cc)
                try d.connect()
                _ = try d.execute("CREATE TABLE t (id INT PRIMARY KEY, v VARCHAR(20))")
                _ = try d.execute("INSERT INTO t VALUES (1, '\(v)')")
                d.close()
            }
        } catch { check(false, "\(tag): setup (\(error.localizedDescription))"); cleanup(); admin.close(); return }
        defer { cleanup(); admin.close() }
        func value(_ db: String) -> String? {
            var cc = base; cc.database = db
            let d = driver(cc)
            guard (try? d.connect()) != nil else { return nil }
            defer { d.close() }
            return (try? d.query("SELECT v FROM t WHERE id = 1"))?.rows.first?.first ?? nil
        }

        var c = base; c.database = a
        let session = DBSession(config: c)
        let ws = WorkspaceModel(session: session)
        defer { ws.closeAll() }
        Task { await ws.connect() }
        guard spin(20, until: { ws.state == .ready && ws.primary.state == .ready && !ws.primary.loadingItems && ws.primary.items.contains { $0.name == "t" } })
        else { check(false, "\(tag): connect to \(a)"); return }
        guard let sb = ws.openDatabase(b), spin(20, until: { sb.state == .ready && !sb.loadingItems && sb.items.contains { $0.name == "t" } })
        else { check(false, "\(tag): open \(b) beside \(a)"); return }
        check(ws.openSpaces.map(\.name) == [a, b] && sb.session !== ws.session && ws.hasSeveralDatabases && ws.showsDatabaseNames,
              "\(tag): \(b) opens beside \(a), on a connection of its own")

        // A table tab in each, one edit in each, saved together: each database keeps its own value.
        guard let ta = ws.primary.items.first(where: { $0.name == "t" }), let tb = sb.items.first(where: { $0.name == "t" }) else { return }
        ws.openTable(ta, in: ws.primary)
        ws.openTable(tb, in: sb)
        func model(_ s: DatabaseSpace) -> (WorkspaceTab, TableTabModel)? {
            for t in ws.tabs(of: s) { if case .table(let m) = t.content { return (t, m) } }
            return nil
        }
        guard let (tabA, ma) = model(ws.primary), let (tabB, mb) = model(sb),
              spin(15, until: { !ma.loading && !mb.loading && !ma.grid.rows.isEmpty && !mb.grid.rows.isEmpty })
        else { check(false, "\(tag): a table tab in each database"); return }
        check(ma.grid.rows.first?[1] == "a" && mb.grid.rows.first?[1] == "b", "\(tag): each tab shows its own database's row")
        check(ws.databaseLabel(of: tabA) == a && ws.databaseLabel(of: tabB) == b,
              "\(tag): with two databases open, tab titles say which database (\(ws.databaseLabel(of: tabA) ?? "-"), \(ws.databaseLabel(of: tabB) ?? "-"))")
        let groups = VerticalTabList.groups(ws)
        check(groups.map(\.title) == [a, b] && groups.map(\.tabs.count) == [1, 1], "\(tag): vertical tabs are grouped under their database")
        ma.edit(row: 0, col: 1, value: "a2")
        mb.edit(row: 0, col: 1, value: "b2")
        let changes = ws.pendingChanges
        check(changes.count == 2 && Set(changes.map(\.database)) == [a, b] && ws.pendingSpansDatabases && !ws.applyIsAtomic,
              "\(tag): Review Changes lists both, each with its database, not as one transaction")
        var done: Bool?
        ws.applyPending { done = $0 }
        _ = spin(20, until: { done != nil })
        check(done == true && value(a) == "a2" && value(b) == "b2" && ws.pendingChanges.isEmpty,
              "\(tag): Apply saves each change in its own database (\(value(a) ?? "-"), \(value(b) ?? "-"))")
        _ = spin(10, until: { !ma.loading && !mb.loading })
        check(ma.grid.rows.first?[1] == "a2" && mb.grid.rows.first?[1] == "b2", "\(tag): after saving, each tab still shows its own database's data")

        // A query tab runs in the database it was opened in; a USE inside it doesn't move it.
        ws.focus(sb)
        ws.openQueryTab(pg ? "SELECT current_database()" : "SELECT DATABASE()")
        guard case .query(let q)? = ws.activeTab?.content else { check(false, "\(tag): query tab"); return }
        check(q.database == b && ws.activeTab?.spaceID == sb.id, "\(tag): a new query tab takes the focused database (\(q.database))")
        q.run(all: true)
        _ = spin(10, until: { !q.running })
        check(q.results.last?.rows.first?.first == b, "\(tag): the query tab's statements run in \(b) (\(q.results.last?.rows.first?.first.flatMap { $0 } ?? "nil"))")
        if !pg {
            q.text = "USE \(a); SELECT DATABASE()"
            q.run(all: true)
            _ = spin(10, until: { !q.running })
            let inside = q.results.last?.rows.first?.first.flatMap { $0 }, said = q.note != nil
            q.text = "SELECT DATABASE()"
            q.run(all: true)
            _ = spin(10, until: { !q.running })
            let after = q.results.last?.rows.first?.first.flatMap { $0 }
            check(inside == a && after == b && said,
                  "\(tag): after a USE in the tab, the tab goes back to its database and says so (in \(inside ?? "nil"), then \(after ?? "nil"), note \(said))")
        }

        // Closing one database: its tabs close, its connection ends, the other keeps its tab and data.
        let bSession = sb.session
        ws.closeDatabase(sb)
        check(ws.openSpaces.map(\.name) == [a] && ws.tabs(of: ws.primary).count == 1 && !ws.tabs.contains { $0.spaceID == sb.id }
              && bSession.isClosed && !session.isClosed && ma.grid.rows.first?[1] == "a2" && !ws.showsDatabaseNames,
              "\(tag): closing \(b) closes its tabs and connection; \(a) and its tab stay")
        _ = bSession.waitUntilClosed(deadline: .now() + 5)
    }

    // MARK: live MongoDB

    private static func mongoLive(_ url: String, _ check: (Bool, String) -> Void) {
        let tag = "multi-db mongo"
        let a = "niu_test_mdb_a", b = "niu_test_mdb_b"
        var c = ConnectionConfig()
        c.name = "selftest multi-db mongo"; c.kind = .mongo; c.options["mongo.uri"] = url
        let session = DBSession(config: c)
        let ws = WorkspaceModel(session: session)
        final class Box { var setup = false; var dropped = false }
        let box = Box()
        Task {
            await ws.connect()
            if let d = session.mongo {
                _ = try? await session.perform {
                    for (db, v) in [(a, "a"), (b, "b")] {
                        try? d.dropDatabase(db)
                        _ = try d.insert(db: db, coll: "c", docs: [BSONDocument([("_id", .int32(1)), ("v", .string(v))])])
                    }
                }
                await ws.loadDatabases()
                box.setup = true
            }
        }
        defer {
            if let d = session.mongo {
                Task { _ = try? await session.perform { for db in [a, b] { try d.dropDatabase(db) } }; box.dropped = true }
                _ = spin(15, until: { box.dropped })
            }
            ws.closeAll()
        }
        guard spin(30, until: { box.setup && ws.state == .ready }),
              let sa = ws.openDatabase(a), let sb = ws.openDatabase(b),
              spin(15, until: { sa.state == .ready && sb.state == .ready && !sa.loadingItems && !sb.loadingItems && !sa.items.isEmpty && !sb.items.isEmpty })
        else { check(false, "\(tag): two databases open"); return }
        check(sa.session === ws.session && sb.session === ws.session, "\(tag): every database uses the one connection (commands name their database)")
        ws.openCollection("c", in: sa)
        ws.openCollection("c", in: sb)
        func model(_ s: DatabaseSpace) -> MongoCollectionModel? {
            for t in ws.tabs(of: s) { if case .mongoCollection(let m) = t.content { return m } }
            return nil
        }
        guard let ma = model(sa), let mb = model(sb), spin(15, until: { !ma.running && !mb.running && !ma.docs.isEmpty && !mb.docs.isEmpty })
        else { check(false, "\(tag): a collection tab in each database"); return }
        check(ma.db == a && mb.db == b && ma.docs.first?["v"] == .string("a") && mb.docs.first?["v"] == .string("b"),
              "\(tag): each tab reads its own database")
        _ = ma.save(MongoCollectionModel.DocEdit(title: "", text: "'a2'", mode: .setField(.int32(1), [.key("v")])))
        check(ws.pendingChanges.count == 1 && ws.pendingChanges.first?.database == a && ws.tabs.contains { $0.unsaved == 1 },
              "\(tag): a staged edit is a pending change of its database, and its tab shows it unsaved")
        ws.applyPending()
        _ = spin(10, until: { !ws.applying && !ma.running && ma.docs.first?["v"] == .string("a2") && ws.pendingChanges.isEmpty })
        mb.find()
        _ = spin(10, until: { !mb.running })
        check(ma.docs.first?["v"] == .string("a2") && mb.docs.first?["v"] == .string("b"),
              "\(tag): an edit saved in \(a) leaves \(b) as it was")
        ws.closeDatabase(sb)
        check(ws.openSpaces.map(\.name).contains(a) && !ws.openSpaces.map(\.name).contains(b) && model(sa) != nil && !session.isClosed,
              "\(tag): closing \(b) closes its tab; the connection and \(a) stay")
    }
}
