import AppKit
import Foundation

/// `NIU_SELFTEST_ONLY=bench`: times the app's CPU-bound paths on large, invented inputs and prints one
/// `BENCH <name> <ms>` line each (the best of three runs), for comparing builds. Run it from a release build.
/// With `NIU_BENCH_PG_URL` (a test server) it also times reading rows from PostgreSQL. Nothing is checked but that
/// each path gives an answer: speed is compared by hand, run against run.
@MainActor
enum SelfTestBench {
    static func run(_ check: (Bool, String) -> Void) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let sql = sqlScript(bytes: 100_000)
        time("highlight SQL 100 KB") { CodeEditor.Coordinator.spans(sql, language: .sql, globalSQL: true).count }
        let json = jsonText(objects: 6_000)
        time("highlight JSON 1 MB") { JSONHighlight.spans(json).count }
        time("pretty-print JSON 1 MB") { JSONFormat.pretty(json).utf8.count }
        time("parse MongoDB JSON 1 MB") { (try? MongoJSON.parse(json)) == nil ? 0 : 1 }
        let csv = csvText(rows: 100_000)
        time("parse CSV 100,000 rows") { CSVParser.parse(csv, delimiter: ",").count }
        let script = sqlScript(bytes: 30_000)
        time("format SQL 30 KB") { SQLFormatter.format(script, dialect: .postgres).utf8.count }
        var cat = SchemaCatalog()
        for i in 0..<20_000 {
            cat.appendTable(.init(schema: "s\(i % 20)", name: "table_\(i)", isView: false, columns: (0..<20).map { "col_\($0)_\(i % 50)" }))
        }
        cat.schemas = (0..<20).map { "s\($0)" }
        cat.defaultSchema = "s0"
        time("complete after FROM, 20,000 tables") {
            SQLCompletion.suggest(text: "SELECT * FROM ta", cursor: 16, catalog: cat, dialect: .postgres)?.items.count ?? 0
        }
        let q = "SELECT  FROM s0.table_100 t JOIN s1.table_101 u ON u.col_1_1 = t.col_1_0 WHERE t."
        time("complete columns, 20,000 tables") {
            SQLCompletion.suggest(text: q, cursor: (q as NSString).length, catalog: cat, dialect: .postgres)?.items.count ?? 0
        }
        let blocks = "WITH " + (0..<3_000).map { "b\($0) AT @pg AS (SELECT id, name FROM t\($0) WHERE id > \($0))" }.joined(separator: ",\n")
            + "\nSELECT * FROM b0"
        time("read Global SQL, 3,000 blocks") { GlobalSQLParser.script(blocks) { _ in .sql(.postgres) }.statements.count }
        let built: [[String: Any]] = (0..<20_000).map { i in
            var o: [String: Any] = ["id": "gid://shop/Order/\(i)", "total": Double(i) * 1.25, "paid": i % 2 == 0]
            for f in 0..<12 { o["field\(f)"] = "value \(i) \(f)" }
            o["customer"] = ["id": "gid://shop/Customer/\(i % 300)", "name": "Customer \(i % 300)"]
            return o
        }
        // As an answer reads: through JSONSerialization (Foundation strings and numbers).
        let answer = (try? JSONSerialization.data(withJSONObject: built)) ?? Data()
        let objects = (try? JSONSerialization.jsonObject(with: answer)) as? [[String: Any]] ?? []
        time("GraphQL rows, 20,000 objects") { GraphQLAPI.flatten(objects, maxRows: 20_000).1.count }
        let pageColumns = (0..<20).map { ColumnInfo(name: "c\($0)") }
        let page: [[Cell]] = (0..<500).map { r in (0..<20).map { "v\(r)-\($0)" } }
        time("API pages, 200 × 500 rows") {
            var columns: [ColumnInfo] = [], rows: [[Cell]] = []
            for _ in 0..<200 { BusinessCentralDriver.appendPage(&columns, &rows, pageColumns, page) }
            return rows.count
        }
        let before = String(sql.prefix(20_000)), after = before.replacingOccurrences(of: "status", with: "state")
        time("diff two 20 KB values") { TextDiff.diff(before, after).after.count }
        let wide: [[Cell]] = (0..<100_000).map { r in (0..<10).map { c in c == 0 ? "\(r)" : c == 1 ? "\(Double(r) / 3)" : "text \(r) \(c)" } }
        let defs: [(name: String, type: SQLTypeClass)] = (0..<10).map { ("c\($0)", $0 == 0 ? .integer : $0 == 1 ? .float : .text) }
        time("Global SQL loads 100,000 rows") {
            let d = SQLiteDriver(path: ":memory:")
            guard (try? d.connect()) != nil else { return 0 }
            defer { d.close() }
            return (try? GlobalSQLStore.load(d, table: "b", columns: defs, rows: wide, cancelled: { false })) == nil ? 0 : 1
        }
        duck()
        postgres()
        check(true, "bench: every path ran")
    }

    // MARK: drivers

    private static func duck() {
        var c = ConnectionConfig()
        c.kind = .duckdb
        let d = DuckDriver(config: c)
        guard (try? d.connect()) != nil else { print("BENCH DuckDB not loaded in this build"); return }
        defer { d.close() }
        time("DuckDB 1,000,000 rows") {
            var n = 0
            _ = try? d.stream("SELECT i, i * 2.5 AS f, 'name ' || i AS s, i % 7 = 0 AS b FROM range(1000000) t(i)", batch: 1000) { n += $0.count }
            return n
        }
        time("DuckDB 100,000 rows with UUID and lists") {
            var n = 0
            _ = try? d.stream("SELECT i, uuid() AS u, [i, i + 1] AS l, {'a': i} AS s FROM range(100000) t(i)", batch: 1000) { n += $0.count }
            return n
        }
    }

    private static func postgres() {
        guard let u = ProcessInfo.processInfo.environment["NIU_BENCH_PG_URL"], let c = SelfTestBackupLive.config(.postgres, u) else { return }
        let d = PostgresDriver(config: c)
        guard (try? d.connect()) != nil else { print("BENCH PostgreSQL not reached"); return }
        defer { d.close() }
        time("PostgreSQL 200,000 rows") {
            var n = 0
            _ = try? d.stream("""
                SELECT g AS id, md5(g::text) AS code, g * 1.5 AS amount, now() AS at, g % 3 = 0 AS flag,
                       'customer ' || (g % 977) AS name, (g % 100)::numeric(10,2) AS price, NULL::text AS note
                FROM generate_series(1, 200000) g
                """, batch: 1000) { n += $0.count }
            return n
        }
    }

    // MARK: inputs (invented)

    private static func sqlScript(bytes: Int) -> String {
        var s = ""
        var i = 0
        while s.utf8.count < bytes {
            s += """
                -- order \(i)
                SELECT o.id, o.status, c.name, SUM(l.amount * 1.21) AS total, 'it''s \(i)' AS note
                FROM orders o JOIN customers c ON c.id = o.customer_id LEFT JOIN lines l ON l.order_id = o.id
                WHERE o.created_at >= '2026-01-01' AND o.status IN ('paid', 'sent') /* \(i) */
                GROUP BY o.id, o.status, c.name HAVING COUNT(*) > \(i % 9) ORDER BY total DESC LIMIT 50;

                """
            i += 1
        }
        return s
    }

    private static func jsonText(objects: Int) -> String {
        let items = (0..<objects).map { i in
            #"{"_id": "\#(i)", "name": "Item \#(i)", "price": \#(Double(i) / 7), "tags": ["a", "b", "c"], "ok": true, "#
                + #""nested": {"x": \#(i), "y": null, "label": "text with \"quotes\" and é"}, "list": [1, 2, 3, 4.5]}"#
        }
        return "[" + items.joined(separator: ", ") + "]"
    }

    private static func csvText(rows: Int) -> String {
        var s = "id,name,amount,date,note,a,b,c,d,e\n"
        for r in 0..<rows { s += "\(r),\"Name \(r)\",\(Double(r) / 3),2026-01-\(r % 28 + 1),\"say \"\"hi\"\"\",1,2,3,4,5\n" }
        return s
    }

    // MARK: timing

    @discardableResult
    private static func time(_ name: String, _ body: () -> Int) -> Double {
        // NIU_BENCH_ONLY=<part of a name> runs only those; NIU_BENCH_RUNS=<n> runs each n times (to profile one).
        let env = ProcessInfo.processInfo.environment
        if let only = env["NIU_BENCH_ONLY"], !name.localizedCaseInsensitiveContains(only) { return 0 }
        var best = Double.infinity
        var answer = 0
        for _ in 0..<(env["NIU_BENCH_RUNS"].flatMap(Int.init) ?? 3) {
            let t0 = DispatchTime.now().uptimeNanoseconds
            answer = autoreleasepool { body() }
            best = min(best, Double(DispatchTime.now().uptimeNanoseconds - t0) / 1_000_000)
        }
        print(String(format: "BENCH %-44@ %10.2f ms  (%d)", name as NSString, best, answer))
        return best
    }
}
