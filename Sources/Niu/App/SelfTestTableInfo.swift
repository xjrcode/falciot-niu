import Foundation

/// The Info panel (`TableInfo`, `TableInfoReader`, `TableInfoModel`).
///
/// Always: BigQuery's `tables.get` resource read from an invented fixture (no network, no query job), MongoDB
/// statistics, a Redis key, the helpers, the panel model (a failed read with Retry, the exact count only on request,
/// Stop Waiting), and SQLite on a file in the run's folder.
///
/// Live, gated like the other live suites: PostgreSQL, MySQL and MariaDB (`NIU_MCP_TEST=1` and their
/// `NIU_MCP_*_URL`), MongoDB and Redis (`NIU_TLS_TEST=1`, `NIU_TLS_MONGO_URL`, `NIU_TLS_REDIS_URL`,
/// database 13). Every object is named `niu_test_info*` and dropped at the start and at the end.
enum SelfTestTableInfo {
    static let table = "niu_test_info"

    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        bigQuery(check)
        mongoAndRedis(check)
        helpers(check)
        panelModel(check)
        sqlite(root, check)
        let env = ProcessInfo.processInfo.environment
        if env["NIU_MCP_TEST"] == "1" {
            if let u = env["NIU_MCP_PG_URL"], let c = SelfTestBackupLive.config(.postgres, u) { postgres(c, check) }
            if let u = env["NIU_MCP_MYSQL_URL"], let c = SelfTestBackupLive.config(.mysql, u) { mysql(c, tag: "info mysql", check) }
            if let u = env["NIU_MCP_MARIADB_URL"], let c = SelfTestBackupLive.config(.mariadb, u) { mysql(c, tag: "info mariadb", check) }
        }
        if env["NIU_TLS_TEST"] == "1" {
            if let u = env["NIU_TLS_MONGO_URL"] { mongoLive(u, check) }
            if let u = env["NIU_TLS_REDIS_URL"] { redisLive(u, check) }
        }
    }

    // MARK: pure

    /// An invented `tables.get` answer, shaped like BigQuery's (strings for the int64 numbers, ms since 1970).
    static let bigQueryFixture = """
    {"kind": "bigquery#table", "id": "demo-project:shop.orders", "type": "TABLE", "location": "EU",
     "tableReference": {"projectId": "demo-project", "datasetId": "shop", "tableId": "orders"},
     "schema": {"fields": [{"name": "id", "type": "INTEGER", "mode": "REQUIRED"}, {"name": "created_at", "type": "TIMESTAMP"},
                           {"name": "region", "type": "STRING"}, {"name": "lines", "type": "RECORD", "mode": "REPEATED",
                            "fields": [{"name": "sku", "type": "STRING"}]}]},
     "tableConstraints": {"primaryKey": {"columns": ["id"]}},
     "timePartitioning": {"type": "DAY", "field": "created_at", "expirationMs": "7776000000"},
     "requirePartitionFilter": true,
     "clustering": {"fields": ["region", "id"]},
     "numRows": "1234567", "numBytes": "987654321", "numLongTermBytes": "123456789", "numTotalPhysicalBytes": "222222222",
     "numPartitions": "90",
     "streamingBuffer": {"estimatedRows": "42", "estimatedBytes": "4096", "oldestEntryTime": "1765400000000"},
     "creationTime": "1700000000000", "lastModifiedTime": "1765400000000",
     "labels": {"team": "demo", "env": "test"}, "description": "Invented orders"}
    """

    @MainActor
    private static func bigQuery(_ check: (Bool, String) -> Void) {
        guard let j = try? JSONSerialization.jsonObject(with: Data(bigQueryFixture.utf8)) as? [String: Any] else {
            check(false, "info bigquery: the fixture parses"); return
        }
        let i = TableInfoReader.bigQuery(j)
        check(i.rows == .count(1_234_567) && i.rowsExact, "info bigquery: rows from numRows, exact (no Count Exactly, no query job)")
        check(i.fact(L("Logical size")) == .bytes(987_654_321) && i.fact(L("Long-term storage")) == .bytes(123_456_789)
              && i.fact(L("Physical size")) == .bytes(222_222_222), "info bigquery: logical, long-term and physical sizes")
        check(i.fact(L("Streaming buffer rows (estimated)")) == .count(42) && i.fact(L("Streaming buffer (estimated)")) == .bytes(4096),
              "info bigquery: the streaming buffer's estimate")
        check(i.fact(L("Columns")) == .count(4) && i.fact(L("Primary key")) == .text("id"), "info bigquery: top-level columns and primary key")
        if case .text(let p)? = i.fact(L("Partitioning")) {
            check(p.contains("DAY") && p.contains("created_at") && p.contains("90 d"), "info bigquery: time partitioning with its field and expiry (\(p))")
        } else { check(false, "info bigquery: partitioning shown") }
        check(i.fact(L("Partitions")) == .count(90) && i.fact(L("Partition filter")) == .text(L("Required"))
              && i.fact(L("Clustering")) == .text("region, id"), "info bigquery: partitions, required filter, clustering")
        check(i.fact(L("Created")) == .date(Date(timeIntervalSince1970: 1_700_000_000)) && i.fact(L("Expires")) == .text(L("Never"))
              && i.fact(L("Labels")) == .text("env=test, team=demo") && i.fact(L("Location")) == .text("EU"),
              "info bigquery: created, no expiry, labels (sorted), location")
        // A view: no numRows; range partitioning.
        let view = TableInfoReader.bigQuery(["type": "VIEW", "schema": ["fields": [["name": "a"]]]])
        check(view.rows == nil && view.fact(L("Partitioning")) == .text(L("None")), "info bigquery: a view has no row count and no partitioning")
        let ranged = TableInfoReader.bigQuery(["numRows": "5", "rangePartitioning": ["field": "customer_id", "range": ["start": "0", "end": "100", "interval": "10"]]])
        if case .text(let p)? = ranged.fact(L("Partitioning")) {
            check(p.contains("customer_id") && p.contains("0") && p.contains("100") && p.contains("10"), "info bigquery: range partitioning (\(p))")
        } else { check(false, "info bigquery: range partitioning shown") }
    }

    @MainActor
    private static func mongoAndRedis(_ check: (Bool, String) -> Void) {
        let stats = BSONDocument([("ns", .string("shop.orders")), ("count", .int64(1200)), ("size", .int64(480_000)), ("avgObjSize", .int32(400)),
                                  ("storageSize", .int64(200_704)), ("nindexes", .int32(2)), ("totalIndexSize", .int64(65_536)),
                                  ("indexSizes", .document(BSONDocument([("_id_", .int64(40_960)), ("region_1", .int64(24_576))]))),
                                  ("capped", .bool(true)), ("maxSize", .int64(1_048_576)), ("max", .int32(5000))])
        let m = TableInfoReader.mongo(stats: stats, statsError: nil, type: "collection")
        check(m.rows == .count(1200) && !m.rowsExact && m.rowsLabel == L("Documents"), "info mongo: documents from the statistics, estimated")
        check(m.fact(L("Data size")) == .bytes(480_000) && m.fact(L("Storage size")) == .bytes(200_704) && m.fact(L("Average document")) == .bytes(400)
              && m.fact("region_1") == .bytes(24_576) && m.fact(L("Capped")) == .text(L("Yes")) && m.fact(L("Maximum documents")) == .count(5000),
              "info mongo: sizes, each index's size, capped with its limits")
        let failed = TableInfoReader.mongo(stats: nil, statsError: "not authorized on shop to execute command { collStats }", type: "view")
        check(failed.rows == .unavailable("not authorized on shop to execute command { collStats }") && failed.fact(L("Type")) == .text("view"),
              "info mongo: statistics refused: the documents say why, the type is still shown")

        let r = TableInfoReader.redis(RedisKeyFacts(key: "k", type: "list", length: 3, memory: 120, ttlMs: 90_000, encoding: "listpack", idleSeconds: 4))
        check(r.rows == .count(3) && r.rowsExact && r.rowsLabel == L("Elements") && r.fact(L("Memory")) == .bytes(120)
              && r.fact(L("Expires")) == .duration(90_000) && r.fact(L("Encoding")) == .text("listpack"),
              "info redis: elements, memory, TTL, encoding")
        let refused = TableInfoReader.redis(RedisKeyFacts(key: "k", type: "string", length: 5, memoryError: "NOPERM", ttlMs: -1))
        check(refused.fact(L("Memory")) == .unavailable("NOPERM") && refused.fact(L("Expires")) == .text(L("Never")) && refused.rows == .count(5),
              "info redis: MEMORY USAGE refused costs only the memory line")
        check(RedisKeyFacts.lengthCommand(type: "zset", key: "z") == ["ZCARD", "z"] && RedisKeyFacts.lengthCommand(type: "none", key: "z") == nil,
              "info redis: the length command follows the type")
        for cmd in [["TYPE", "k"], ["PTTL", "k"], ["MEMORY", "USAGE", "k"], ["OBJECT", "ENCODING", "k"], ["OBJECT", "IDLETIME", "k"],
                    ["STRLEN", "k"], ["LLEN", "k"], ["HLEN", "k"], ["SCARD", "k"], ["ZCARD", "k"], ["XLEN", "k"]] {
            check(ReadOnlyRun.refusal(redis: cmd.map { Data($0.utf8) }) == nil, "info redis: \(cmd.prefix(2).joined(separator: " ")) is a read a probe run allows")
        }
    }

    @MainActor
    private static func helpers(_ check: (Bool, String) -> Void) {
        check(TableInfoReader.sqliteOptions("CREATE TABLE t (a INTEGER PRIMARY KEY, b TEXT) WITHOUT ROWID, STRICT") == ["WITHOUT ROWID", "STRICT"]
              && TableInfoReader.sqliteOptions("CREATE TABLE t (a TEXT DEFAULT 'strict')") == [],
              "info: SQLite options are read after the column list only")
        check(TableInfoReader.shortTime("2026-12-11 02:00:00.123456+01") == "2026-12-11 02:00:00" && TableInfoReader.shortTime("2026-12-11 02:00:00+00") == "2026-12-11 02:00:00"
              && TableInfoReader.shortTime("2026-12-11 02:00:00") == "2026-12-11 02:00:00", "info: catalog times without fractions or offset")
        check(TableInfoReader.durationText(45_000) == "45 s" && TableInfoReader.durationText(7_200_000) == "2 h" && TableInfoReader.durationText(2_592_000_000) == "30 d",
              "info: durations")
        // The JSON view's "show the progress at once" weight.
        let small = (0..<50).map { BSONDocument([("_id", .int32(Int32($0))), ("v", .string("x"))]) }
        let big = [BSONDocument([("a", .array((0..<250_000).map { .int32(Int32($0)) }))])]
        check(!JSONFoldController.heavy(small) && JSONFoldController.heavy(big), "json view: a page over 200,000 values shows its progress at once, a small one waits")
    }

    /// The panel's model with invented readers: a failure, Retry, the count only on request, Stop Waiting.
    @MainActor
    private static func panelModel(_ check: (Bool, String) -> Void) {
        final class Calls: @unchecked Sendable { var reads = 0; var counts = 0; var failNext = true; var slow = false }
        let calls = Calls()
        let model = TableInfoModel(read: {
            calls.reads += 1
            if calls.failNext { calls.failNext = false; throw DBError("permission denied for table invented") }
            var i = TableInfo(); i.rows = .count(10); i.rowsSource = "test"
            return i
        }, count: {
            calls.counts += 1
            if calls.slow { try await Task.sleep(nanoseconds: 3_000_000_000) }
            return 12
        })
        func spin(_ s: TimeInterval, _ done: () -> Bool) -> Bool {
            let end = Date().addingTimeInterval(s)
            while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
            return done()
        }
        model.loadIfNeeded()
        _ = spin(5) { !model.loading }
        check(model.error == "permission denied for table invented" && model.info == nil, "info panel: a failed read shows its error (Retry offered)")
        model.loadIfNeeded()
        check(calls.reads == 1, "info panel: after a failure it reads again only on Retry")
        model.load()
        _ = spin(5) { !model.loading }
        check(model.info?.rows == .count(10) && model.error == nil && calls.counts == 0, "info panel: Retry reads it; nothing has been counted")
        check(model.canCount, "info panel: an estimate offers Count Exactly")
        model.countExactly()
        _ = spin(5) { model.countStarted == nil }
        check(model.exact == 12 && calls.counts == 1, "info panel: Count Exactly counts once and shows the exact number")
        calls.slow = true
        model.countExactly()
        _ = spin(0.3) { false }
        model.stopCounting()
        _ = spin(4) { false }
        check(model.countStarted == nil && model.countLeft && model.exact == 12, "info panel: Stop Waiting drops the late count and says so")
        model.load()
        _ = spin(5) { !model.loading }
        check(model.exact == nil && calls.reads == 3, "info panel: Reload reads it again and drops the old exact count")
        let exact = TableInfoModel(read: { var i = TableInfo(); i.rows = .count(3); i.rowsExact = true; return i }, count: { 3 })
        exact.load()
        _ = spin(5) { !exact.loading }
        check(!exact.canCount, "info panel: an exact number offers no count")
    }

    @MainActor
    private static func sqlite(_ root: URL, _ check: (Bool, String) -> Void) {
        let path = root.appendingPathComponent("table-info.sqlite").path
        try? FileManager.default.removeItem(atPath: path)
        _ = SelfTestBackup.sqliteExec(path, "CREATE TABLE niu_test_placeholder (x INTEGER); DROP TABLE niu_test_placeholder;")
        let d = SQLiteDriver(path: path)
        do {
            try d.connect()
            _ = try d.send("CREATE TABLE \(table) (id INTEGER PRIMARY KEY, n INTEGER, note TEXT)")
            _ = try d.send("CREATE TABLE \(table)_kids (id INTEGER PRIMARY KEY, parent INTEGER REFERENCES \(table)(id), k TEXT NOT NULL) WITHOUT ROWID")
            _ = try d.send("CREATE INDEX \(table)_n ON \(table) (n)")
            _ = try d.send("WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 250) INSERT INTO \(table) (n, note) SELECT x, 'invented ' || x FROM c")
        } catch { check(false, "info sqlite: set up (\(error))"); return }
        defer { d.close(); try? FileManager.default.removeItem(atPath: path) }
        let t = TableRef(schema: nil, name: table)
        guard let before = try? TableInfoReader.read(d, kind: .sqlite, table: t) else { check(false, "info sqlite: read"); return }
        check(before.rows == nil, "info sqlite: before ANALYZE there is no row count to show (Count Exactly is offered)")
        _ = try? d.send("ANALYZE")
        guard let i = try? TableInfoReader.read(d, kind: .sqlite, table: t) else { check(false, "info sqlite: read after ANALYZE"); return }
        check(i.rows == .count(250), "info sqlite: rows from sqlite_stat1 after ANALYZE (\(String(describing: i.rows)))")
        let sized: Bool = {
            if case .bytes(let b)? = i.fact(L("Total size")) { return b > 0 }
            if case .bytes(let b)? = i.fact(L("Database file (every table)")) { return b > 0 }
            return false
        }()
        check(sized, "info sqlite: a size (per table with dbstat, else the file)")
        check(i.fact(L("Columns")) == .count(3) && i.fact(L("Primary key")) == .text("id") && i.fact(L("Indexes")) == .count(1),
              "info sqlite: columns, primary key, indexes")
        check((try? TableInfoReader.exactCount(d, table: t)) == 250, "info sqlite: exact count")
        let kids = try? TableInfoReader.read(d, kind: .sqlite, table: TableRef(schema: nil, name: table + "_kids"))
        check(kids?.fact(L("Options")) == .text("WITHOUT ROWID") && kids?.fact(L("Foreign keys")) == .count(1),
              "info sqlite: WITHOUT ROWID and the foreign key")
    }

    // MARK: live

    @MainActor
    private final class Live {
        let s: DBSession
        let d: SQLDriver
        init(_ s: DBSession, _ d: SQLDriver) { self.s = s; self.d = d }
        @discardableResult func exec(_ sql: String) -> String? {
            let d = d
            let r: String?? = SelfTestBackup.wait(60) {
                do { _ = try await self.s.perform { d.tap.muted = true; defer { d.tap.muted = false }; return try d.send(sql) }; return nil }
                catch { return error.localizedDescription }
            }
            return r ?? "timed out"
        }
        func info(_ kind: DBKind, _ t: TableRef) -> TableInfo? {
            let d = d
            let r: TableInfo?? = SelfTestBackup.wait(60) { try? await self.s.perform { try TableInfoReader.read(d, kind: kind, table: t) } }
            return r ?? nil
        }
        func count(_ t: TableRef) -> Int64? {
            let d = d
            let r: Int64?? = SelfTestBackup.wait(60) { try? await self.s.perform { try TableInfoReader.exactCount(d, table: t) } }
            return r ?? nil
        }
    }

    private static func positive(_ v: TableInfo.Value?) -> Bool { if case .bytes(let b)? = v { return b > 0 }; return false }

    @MainActor
    private static func postgres(_ c: ConnectionConfig, _ check: (Bool, String) -> Void) {
        let tag = "info pg"
        guard let s: DBSession = SelfTestBackup.wait(30, { try? await BackupJob.open(c, database: c.database) }) ?? nil, let d = s.sql else {
            check(false, "\(tag): connected"); return
        }
        let lv = Live(s, d)
        func cleanUp() { lv.exec("DROP TABLE IF EXISTS public.\(table), public.\(table)_p CASCADE") }
        cleanUp()
        defer { cleanUp(); s.close() }
        guard lv.exec("CREATE TABLE public.\(table) (id serial PRIMARY KEY, n integer UNIQUE, note text)") == nil else { check(false, "\(tag): table created"); return }
        lv.exec("INSERT INTO public.\(table) (n, note) SELECT g, repeat('x', 50) FROM generate_series(1, 2000) g")
        lv.exec("ANALYZE public.\(table)")
        let t = TableRef(schema: "public", name: table)
        guard let i = lv.info(.postgres, t) else { check(false, "\(tag): read"); return }
        check(i.rows == .count(2000) && !i.rowsExact, "\(tag): rows estimated from pg_class after ANALYZE (\(String(describing: i.rows)))")
        check(positive(i.fact(L("Total size"))) && positive(i.fact(L("Table data"))) && positive(i.fact(L("Index size"))) && i.fact(L("Indexes")) == .count(2),
              "\(tag): total, data and index sizes; two indexes")
        check(i.fact(L("Columns")) == .count(3) && i.fact(L("Primary key")) == .text("id") && i.fact(L("Constraints")) == .count(2)
              && i.fact(L("Partitioning")) == .text(L("None")), "\(tag): columns, primary key, constraints, no partitioning")
        if case .text(let a)? = i.fact(L("Last analyzed")) { check(a != L("Never"), "\(tag): last analyzed is shown") } else { check(false, "\(tag): last analyzed is shown") }
        check(i.fact(L("Owner")) != nil && i.fact(L("Database collation")) != nil, "\(tag): owner and database collation")
        check(lv.count(t) == 2000, "\(tag): exact count on request")
        lv.exec("CREATE TABLE public.\(table)_p (id integer, d date) PARTITION BY RANGE (d)")
        lv.exec("CREATE TABLE public.\(table)_p1 PARTITION OF public.\(table)_p FOR VALUES FROM ('2026-01-01') TO ('2026-07-01')")
        lv.exec("CREATE TABLE public.\(table)_p2 PARTITION OF public.\(table)_p FOR VALUES FROM ('2026-07-01') TO ('2027-01-01')")
        let p = lv.info(.postgres, TableRef(schema: "public", name: table + "_p"))
        if case .text(let k)? = p?.fact(L("Partitioning")) {
            check(k.uppercased().contains("RANGE") && p?.fact(L("Partitions")) == .count(2), "\(tag): a partitioned table: its key and partitions (\(k))")
        } else { check(false, "\(tag): a partitioned table shows its partitioning") }
        // The panel in a table tab: Info reads it when shown.
        let tab = TableTabModel(session: s, driver: d, table: t)
        tab.mode = .info
        tab.info.loadIfNeeded()
        let end = Date().addingTimeInterval(30)
        while (tab.info.info == nil && tab.info.error == nil) && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        check(tab.modes == [.data, .structure, .info] && tab.info.info?.rows == .count(2000) && tab.info.canCount,
              "\(tag): a table tab has Data, Structure and Info; Info reads the estimate and offers the exact count")
    }

    @MainActor
    private static func mysql(_ c: ConnectionConfig, tag: String, _ check: (Bool, String) -> Void) {
        guard let s: DBSession = SelfTestBackup.wait(30, { try? await BackupJob.open(c, database: c.database) }) ?? nil, let d = s.sql else {
            check(false, "\(tag): connected"); return
        }
        let lv = Live(s, d)
        let user = "niu_test_info_ro"
        func cleanUp() {
            lv.exec("DROP TABLE IF EXISTS \(table)")
            lv.exec("DROP TABLE IF EXISTS \(table)_p")
            lv.exec("DROP USER IF EXISTS '\(user)'@'%'")
        }
        cleanUp()
        defer { cleanUp(); s.close() }
        guard lv.exec("CREATE TABLE \(table) (id INT AUTO_INCREMENT PRIMARY KEY, n INT, note VARCHAR(60), KEY n_idx (n)) ENGINE=InnoDB") == nil else {
            check(false, "\(tag): table created"); return
        }
        lv.exec("INSERT INTO \(table) (n, note) WITH RECURSIVE c(x) AS (SELECT 1 UNION ALL SELECT x + 1 FROM c WHERE x < 300) SELECT x, CONCAT('invented ', x) FROM c")
        lv.exec("ANALYZE TABLE \(table)")
        let t = TableRef(schema: nil, name: table)
        guard let i = lv.info(c.kind, t) else { check(false, "\(tag): read"); return }
        if case .count(let n)? = i.rows { check(n > 0 && !i.rowsExact, "\(tag): rows estimated from information_schema (\(n))") } else { check(false, "\(tag): rows estimated") }
        check(i.fact(L("Engine")) == .text("InnoDB") && i.fact(L("Collation")) != nil && positive(i.fact(L("Table data"))),
              "\(tag): engine, collation, data size")
        check(i.fact(L("Columns")) == .count(3) && i.fact(L("Primary key")) == .text("id") && i.fact(L("Next auto-increment")) != nil
              && i.fact(L("Partitioning")) == .text(L("None")), "\(tag): columns, primary key, next auto-increment, no partitioning")
        check(i.fact(L("Created")) != nil && i.fact(L("Last analyzed")) != nil, "\(tag): created and last analyzed")
        check(lv.count(t) == 300, "\(tag): exact count on request")
        lv.exec("CREATE TABLE \(table)_p (id INT NOT NULL, PRIMARY KEY (id)) PARTITION BY HASH (id) PARTITIONS 3")
        let p = lv.info(c.kind, TableRef(schema: nil, name: table + "_p"))
        check(p?.fact(L("Partitions")) == .count(3), "\(tag): a partitioned table shows its 3 partitions")

        // A user who may only read the table: what it may not read is "Not available", the rest is still there.
        let pw = "niu-\(UUID().uuidString.prefix(8))"
        guard lv.exec("CREATE USER '\(user)'@'%' IDENTIFIED BY '\(pw)'") == nil,
              lv.exec("GRANT SELECT ON \(c.database).\(table) TO '\(user)'@'%'") == nil else {
            check(false, "\(tag): a read-only test user is created"); return
        }
        var rc = c
        rc.user = user; rc.password = pw
        guard let rs: DBSession = SelfTestBackup.wait(30, { try? await BackupJob.open(rc, database: rc.database) }) ?? nil, let rd = rs.sql else {
            check(false, "\(tag): connected as the read-only user"); return
        }
        defer { rs.close() }
        let ro = Live(rs, rd).info(c.kind, t)
        let analyzedRefused: Bool = { if case .unavailable(let why)? = ro?.fact(L("Last analyzed")) { return !why.isEmpty }; return false }()
        check(analyzedRefused && ro?.fact(L("Engine")) == .text("InnoDB") && ro?.fact(L("Primary key")) == .text("id"),
              "\(tag): without SELECT on mysql.innodb_table_stats only Last analyzed is Not available (with the reason); engine and keys are still read")
    }

    @MainActor
    private static func mongoLive(_ url: String, _ check: (Bool, String) -> Void) {
        let db = "niu_test_info_check"
        var c = ConnectionConfig()
        c.name = "selftest info mongo"; c.kind = .mongo; c.options["mongo.uri"] = url
        let s = DBSession(config: c)
        final class Box: @unchecked Sendable { var info: TableInfo?; var capped: TableInfo?; var exact: Int?; var problem: String?; var dropped = false }
        let box: Box? = SelfTestBackup.wait(120) { () -> Box in
            let box = Box()
            do {
                try await s.connect()
                guard let d = s.mongo else { throw DBError("no MongoDB driver") }
                (box.info, box.capped, box.exact) = try await s.perform {
                    _ = try? d.dropDatabase(db)
                    _ = try d.insert(db: db, coll: "orders", docs: (0..<400).map { BSONDocument([("n", .int32(Int32($0))), ("note", .string("invented \($0)"))]) })
                    _ = try d.runCommand(BSONDocument([("create", .string("log")), ("capped", .bool(true)), ("size", .int64(65_536))]), db: db)
                    _ = try d.insert(db: db, coll: "log", docs: [BSONDocument([("m", .string("invented"))])])
                    let a = TableInfoReader.mongo(stats: try d.collStats(db: db, coll: "orders"), statsError: nil, type: "collection")
                    let b = TableInfoReader.mongo(stats: try d.collStats(db: db, coll: "log"), statsError: nil, type: "collection")
                    return (a, b, try d.count(db: db, coll: "orders", filter: BSONDocument()))
                }
            } catch { box.problem = error.localizedDescription }
            if let d = s.mongo {
                let left = try? await s.perform { () -> [String] in try d.dropDatabase(db); return try d.listDatabases().map(\.name) }
                box.dropped = left.map { !$0.contains(db) } ?? false
            }
            return box
        }
        s.close()
        guard let box, box.problem == nil, let i = box.info else { check(false, "info mongo live: read (\(box?.problem ?? "timed out"))"); return }
        check(i.rows == .count(400) && positive(i.fact(L("Data size"))) && positive(i.fact(L("Storage size"))) && i.fact(L("Indexes")) == .count(1)
              && i.fact("_id_") != nil, "info mongo live: documents, data and storage size, the _id index and its size")
        check(box.capped?.fact(L("Capped")) == .text(L("Yes")) && box.capped?.fact(L("Maximum size")) != nil, "info mongo live: a capped collection and its maximum size")
        check(box.exact == 400, "info mongo live: exact count on request")
        check(box.dropped, "info mongo live: the test database is dropped at the end")
    }

    @MainActor
    private static func redisLive(_ url: String, _ check: (Bool, String) -> Void) {
        guard let u = URLComponents(string: url), let host = u.host,
              let port = u.queryItems?.first(where: { $0.name == "plain" })?.value.flatMap(Int.init) else { return }
        var c = ConnectionConfig()
        c.name = "selftest info redis"
        c.kind = .redis; c.host = host; c.port = port; c.database = "13"
        c.password = u.password?.removingPercentEncoding ?? ""
        let d = RedisDriver(config: c)
        let keys = ["niu_test_info:s", "niu_test_info:l", "niu_test_info:h", "niu_test_info:q:wait", "niu_test_info:q:meta"]
        do {
            try d.connect()
            try d.select(13)
            _ = try d.command(["DEL"] + keys)
            _ = try d.command(["SET", keys[0], "hello", "PX", "600000"])
            _ = try d.command(["RPUSH", keys[1], "a", "b", "c"])
            _ = try d.command(["HSET", keys[2], "f1", "1", "f2", "2"])
            _ = try d.command(["RPUSH", keys[3], "1", "2"])
            _ = try d.command(["HSET", keys[4], "opts.maxLenEvents", "10000"])
        } catch { check(false, "info redis live: set up (\(error))"); return }
        defer { _ = try? d.command(["DEL"] + keys); d.close() }
        let s = try? d.keyFacts(keys[0]), l = try? d.keyFacts(keys[1]), h = try? d.keyFacts(keys[2])
        check(s?.type == "string" && s?.length == 5 && (s?.ttlMs ?? 0) > 0 && (s?.memory ?? 0) > 0 && s?.encoding != nil,
              "info redis live: a string: length, TTL, MEMORY USAGE, encoding")
        check(l?.length == 3 && h?.length == 2 && l?.ttlMs == -1, "info redis live: a list's and a hash's lengths; no expiry")
        let i = l.map(TableInfoReader.redis)
        check(i?.rows == .count(3) && i?.fact(L("Expires")) == .text(L("Never")), "info redis live: the key's Info")
        var queue: [RedisKeyFacts] = []
        for suffix in BullQueueModel.ownKeys { if let f = try? d.keyFacts("niu_test_info:q:" + suffix), f.type != "none" { queue.append(f) } }
        let q = TableInfoReader.redisQueue(queue)
        check(q.rows == .count(2) && positive(q.fact(L("Memory of these keys"))) && q.fact("niu_test_info:q:wait") == .count(2),
              "info redis live: a queue's own keys, their lengths and memory")
        let missing = try? d.keyFacts("niu_test_info:none")
        check(missing?.type == "none" && missing?.length == nil, "info redis live: a missing key reads as none")
    }
}
