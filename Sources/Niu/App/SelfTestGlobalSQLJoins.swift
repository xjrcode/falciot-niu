import Foundation

/// Global SQL's join check (`GlobalSQLJoins`) and the collation that ignores case and accents. Invented data.
enum SelfTestGlobalSQLJoins {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        collation(check)
        reports(check)
        large(check)
        tab(check)
    }

    private typealias Table = (name: String, columns: [(name: String, type: SQLTypeClass)], rows: [[Cell]])

    private static let tables: [Table] = [
        ("orders", [("id", .integer), ("total", .decimal), ("email", .text)],
         [["1", "100", "Ada@example.com"], ["2", "50", "bo@example.com"], ["3", "70", "zoë@example.com"]]),
        ("payments", [("order_id", .integer), ("amount", .decimal), ("kind", .text)],
         [["1", "60", "card"], ["1", "40", "cash"], ["2", "50", "card"]]),
        ("people", [("email", .text), ("city", .text), ("rowid", .integer)],
         [["ada@example.com", "Girona", "7"], ["bo@example.com", "Vic", "7"], ["Zoe@example.com ", "Reus", "7"]]),
        ("lines", [("order_id", .integer), ("product", .integer), ("qty", .integer)], [["1", "1", "2"], ["2", "1", "1"], ["3", "1", "4"]]),
        ("products", [("id", .integer), ("price", .decimal)], [["1", "10"]]),
    ]

    private static func store() throws -> GlobalSQLStore {
        let s = try GlobalSQLStore()
        try s.runNow { d in for t in tables { try GlobalSQLStore.load(d, table: t.name, columns: t.columns, rows: t.rows, cancelled: { false }) } }
        return s
    }

    private static func query(_ final: String, local: String = "") throws -> GlobalSQLQuery {
        let blocks = tables.map { "\($0.name) AT @x AS (SELECT 1)" }.joined(separator: ", ") + (local.isEmpty ? "" : ", " + local)
        return try GlobalSQLParser.parse("WITH \(blocks) \(final)", rules: { _ in .sql(.sqlite) })
    }

    private static func collation(_ check: (Bool, String) -> Void) {
        do {
            let s = try GlobalSQLStore()
            defer { s.close() }
            let words = ["a", "A ", "Á", "b", "B", "é", "E", "z", "Zoë", "zoe", "", " ", "ñ", "N", "a b", "A B"]
            let r: [[Cell]] = try s.runNow { d in
                _ = try d.send("CREATE TABLE w(x TEXT); CREATE INDEX i ON w(x COLLATE AI_CI); INSERT INTO w VALUES " + words.map { "('\($0)')" }.joined(separator: ","))
                return try d.send("SELECT (SELECT count(*) FROM w a JOIN w b ON a.x = b.x COLLATE AI_CI), (SELECT count(*) FROM w a JOIN w b ON +a.x = +b.x COLLATE AI_CI)").last?.rows ?? []
            }
            let want = words.reduce(0) { n, a in n + words.filter { GlobalSQLCollation.key($0) == GlobalSQLCollation.key(a) }.count }
            check(r.first?.compactMap { $0 } == ["\(want)", "\(want)"], "joins: AI_CI ignores case, accents and trailing spaces, with an index and without (\(r), \(want))")
            check(GlobalSQLCollation.key("Zoë ") == "zoe" && GlobalSQLCollation.key("a") != GlobalSQLCollation.key("b"), "joins: the key two texts share")
        } catch { check(false, "joins: collation (\(error.localizedDescription))") }
    }

    private static func reports(_ check: (Bool, String) -> Void) {
        do {
            let s = try store()
            defer { s.close() }
            func report(_ final: String, local: String = "") throws -> GlobalSQLJoins.Report {
                let q = try query(final, local: local)
                // What is checked runs first: a statement SQLite refuses would say nothing and pass.
                return try s.runNow { d in _ = try d.send(q.localSQL); return GlobalSQLJoins.check(q.final, query: q, driver: d) }
            }
            func repeats(_ r: GlobalSQLJoins.Report) -> [String] { r.repeats.map { "\($0.one)>\($0.many) \($0.rows)x\($0.most)" } }
            func sums(_ r: GlobalSQLJoins.Report) -> [String] { r.sums.map { "\($0.expression)|\($0.of.joined(separator: "+"))|\($0.cause ?? "-")|\($0.rows)x\($0.most)" } }

            let final = "SELECT SUM(o.total), SUM(p.amount) FROM orders o\nJOIN payments p ON p.order_id = o.id"
            let a = try report(final)
            check(repeats(a) == ["orders>payments 1x2"] && a.repeats.first?.examples == [.init(key: "1", rows: 2)] && a.repeats.first?.key == "id",
                  "joins: 1 order, 2 payments (\(a.repeats))")
            check(sums(a) == ["SUM(o.total)|orders|payments|1x2"], "joins: the order's total is counted twice, the payments' is not (\(sums(a)))")
            check(a.sums.first?.place == .init(block: nil, offset: (final as NSString).range(of: "payments p").location), "joins: at the JOIN that repeats it")
            check(a.joins == 1 && a.complete && a.nears.isEmpty, "joins: numbers are not compared as text")

            for (what, sql, local, want) in [
                ("payments first", "SELECT SUM(total) FROM payments p JOIN orders o ON p.order_id = o.id", "", ["SUM(total)|orders|payments|1x2"]),
                ("joined in the WHERE", "SELECT SUM(o.total) FROM orders o, payments p WHERE p.order_id = o.id", "", ["SUM(o.total)|orders|payments|1x2"]),
                ("USING", "SELECT SUM(l.qty) FROM lines l JOIN payments USING (order_id)", "", ["SUM(l.qty)|lines|payments|1x2"]),
                ("a condition that leaves one payment", "SELECT SUM(o.total) FROM orders o JOIN payments p ON p.order_id = o.id AND p.kind = 'card'", "", []),
                ("the same in the WHERE", "SELECT SUM(o.total) FROM orders o LEFT JOIN payments p ON p.order_id = o.id WHERE p.kind = 'card' OR p.kind IS NULL", "", []),
                ("payments added up first, in a local block", "SELECT SUM(o.total) FROM orders o JOIN paid ON paid.order_id = o.id",
                 "paid AS (SELECT order_id, SUM(amount) AS amount FROM payments GROUP BY order_id)", []),
                ("added up first, in a subquery", "SELECT SUM(o.total) FROM orders o JOIN (SELECT order_id FROM payments GROUP BY order_id) p ON p.order_id = o.id", "", []),
                ("added up first, in the statement's own WITH", "WITH paid AS (SELECT order_id FROM payments GROUP BY order_id) SELECT SUM(o.total) FROM orders o JOIN paid p ON p.order_id = o.id", "", []),
                ("DISTINCT", "SELECT COUNT(DISTINCT o.id), MAX(o.total) FROM orders o JOIN payments p ON p.order_id = o.id", "", []),
                ("a price times its quantity", "SELECT SUM(l.qty * p.price) FROM lines l JOIN products p ON p.id = l.product", "", []),
                ("the price alone", "SELECT SUM(p.price) FROM lines l JOIN products p ON p.id = l.product", "", ["SUM(p.price)|products|lines|1x3"]),
                ("each payment's kind a group", "SELECT p.kind, SUM(o.total) FROM orders o JOIN payments p ON p.order_id = o.id GROUP BY p.kind", "", []),
                ("the group by its number", "SELECT p.kind AS k, SUM(o.total) FROM orders o JOIN payments p ON p.order_id = o.id GROUP BY 1", "", []),
                ("the group by its new name", "SELECT upper(p.kind) AS k, SUM(o.total) FROM orders o JOIN payments p ON p.order_id = o.id GROUP BY k", "", []),
                ("a group of several", "SELECT o.email, SUM(o.total) FROM orders o JOIN payments p ON p.order_id = o.id GROUP BY o.email", "", ["SUM(o.total)|orders|payments|1x2"]),
                ("a sum in a subquery of the list", "SELECT o.id, (SELECT SUM(amount) FROM payments x WHERE x.order_id = o.id) FROM orders o JOIN payments p ON p.order_id = o.id", "", []),
                ("in a local block", "SELECT * FROM t", "t AS (SELECT SUM(o.total) AS s FROM orders o JOIN payments p ON p.order_id = o.id)", ["SUM(o.total)|orders|payments|1x2"]),
                ("a list's items", "SELECT SUM(o.total) FROM orders o JOIN json_each('[1,2]') j", "", ["SUM(o.total)|orders|-|3x2"]),
                ("comments", "SELECT SUM(o.total) -- SUM(p.amount)\nFROM orders o -- the orders\nJOIN payments p /* , x */ ON p.order_id = o.id -- end", "", ["SUM(o.total)|orders|payments|1x2"]),
            ] {
                let r = try report(sql, local: local)
                check(sums(r) == want && r.complete, "joins: \(what) (\(sums(r)))")
            }
            let b = try report("SELECT * FROM t", local: "t AS (SELECT SUM(o.total) AS s FROM orders o JOIN payments p ON p.order_id = o.id)")
            check(b.sums.first?.place.block == "t", "joins: a local block's place is in its body")
            check(try report("SELECT * FROM orders").joins == 0, "joins: no JOIN, nothing to say")

            func nears(_ r: GlobalSQLJoins.Report) -> [String] { r.nears.map { "\($0.left)=\($0.right) \($0.count)" } }
            let n = "SELECT * FROM orders o JOIN people p ON p.email = o.email"
            let c = try report(n)
            check(nears(c) == ["o.email=p.email 2"] && c.nears.first?.examples == [.init(left: "Ada@example.com", right: "ada@example.com"), .init(left: "zoë@example.com", right: "Zoe@example.com ")],
                  "joins: the keys that differ only in case, accents or trailing spaces (\(c.nears))")
            check(c.repeats.isEmpty, "joins: a column called rowid does not stand for the row (\(repeats(c)))")
            for (sql, want) in [
                ("SELECT * FROM orders o JOIN people p ON p.email = o.email COLLATE NOCASE", ["o.email=p.email 1"]),
                ("SELECT * FROM orders o JOIN people p ON p.email COLLATE AI_CI = o.email", []),
                ("SELECT * FROM orders o JOIN people p ON lower(p.email) = lower(o.email)", []),
                ("SELECT * FROM orders o JOIN people p USING (email)", ["orders.email=people.email 2"]),
                ("SELECT * FROM orders o JOIN people p ON p.email = o.email OR p.city = 'Vic'", []),
                ("SELECT * FROM orders o JOIN people p ON (p.email = o.email AND city <> 'x')", ["o.email=p.email 2"]),
            ] as [(String, [String])] {
                let r = try report(sql)
                check(nears(r) == want, "joins: \(sql.components(separatedBy: " JOIN ")[1]) (\(nears(r)))")
                guard let fix = r.nears.first?.fix else { continue }
                let fixed = (sql as NSString).replacingCharacters(in: NSRange(location: fix.at.offset, length: fix.length), with: fix.text)
                let q = try query(fixed)
                let count = try s.runNow { d in try d.send(q.localSQL).last?.rows.count }
                let left = nears(try report(fixed))
                check(count == 3 && left.isEmpty, "joins: with the collation put in, they match (\(fixed))")
            }
        } catch { check(false, "joins: reports (\(error.localizedDescription))") }
    }

    /// A join too large to look at ends in time, and a stop ends it at once.
    private static func large(_ check: (Bool, String) -> Void) {
        do {
            let s = try GlobalSQLStore()
            defer { s.close() }
            let q = try query("SELECT SUM(o.total) FROM orders o JOIN payments p ON p.kind = o.email")
            try s.runNow { d in
                let n = 6000
                try GlobalSQLStore.load(d, table: "orders", columns: [("total", .integer), ("email", .text)], rows: (0..<n).map { ["\($0)", "x"] }, cancelled: { false })
                try GlobalSQLStore.load(d, table: "payments", columns: [("amount", .integer), ("kind", .text)], rows: (0..<n).map { ["\($0)", "x"] }, cancelled: { false })
                var t = Date()
                let r = GlobalSQLJoins.check(q.final, query: q, driver: d, seconds: 0.3)
                let took = Date().timeIntervalSince(t)
                check(!r.complete && took < 2, String(format: "joins: one too large ends in time (%.2f s)", took))
                t = Date()
                let none = GlobalSQLJoins.check(q.final, query: q, driver: d, seconds: 30, stopped: { true })
                check(!none.complete && Date().timeIntervalSince(t) < 1, "joins: a new run stops it")
                check(try d.send("SELECT count(*) FROM orders").last?.rows.first?.first == "\(n)", "joins: the next statement is not stopped")
            }
            let many = try query("SELECT SUM(o.total), count(p.city) FROM orders o JOIN people p ON p.email = o.email")
            try s.runNow { d in
                let n = 50_000
                try GlobalSQLStore.load(d, table: "orders", columns: [("total", .integer), ("email", .text)], rows: (0..<n).map { ["\($0)", "User\($0)@example.com"] }, cancelled: { false })
                try GlobalSQLStore.load(d, table: "people", columns: [("email", .text), ("city", .text)], rows: (0..<n).map { ["\($0 % 10 == 0 ? "u" : "U")ser\($0)@example.com", "é"] }, cancelled: { false })
                var t = Date()
                let r = GlobalSQLJoins.check(many.final, query: many, driver: d, seconds: 30)
                let took = Date().timeIntervalSince(t)
                t = Date()
                let rows = try d.send(many.localSQL + " COLLATE AI_CI").last?.rows.first?.last ?? nil
                check(r.complete && r.nears.first?.count == n / 10 && rows == "\(n)",
                      String(format: "joins: 50,000 rows with 50,000 checked in %.2f s, joined with AI_CI in %.2f s", took, Date().timeIntervalSince(t)))
            }
        } catch { check(false, "joins: large (\(error.localizedDescription))") }
    }

    /// The tab: its notes, and the comparison changed by Match Them.
    @MainActor
    private static func tab(_ check: (Bool, String) -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("niu-selftest-joins-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("shop.sqlite").path
        FileManager.default.createFile(atPath: path, contents: nil)
        let d = SQLiteDriver(path: path)
        do {
            try d.connect()
            _ = try d.send("""
                CREATE TABLE orders(id INTEGER, total NUMERIC, email TEXT); INSERT INTO orders VALUES (1, 100, 'Ada@example.com'), (2, 50, 'bo@example.com');
                CREATE TABLE payments(order_id INTEGER, amount NUMERIC); INSERT INTO payments VALUES (1, 60), (1, 40), (2, 50);
                CREATE TABLE people(email TEXT, city TEXT); INSERT INTO people VALUES ('ada@example.com', 'Girona'), ('bo@example.com', 'Vic');
                """)
        } catch { check(false, "joins tab: \(error.localizedDescription)"); return }
        d.close()
        var c = ConnectionConfig()
        c.name = "Shop"; c.kind = .sqlite; c.filePath = path
        let source = GlobalSQLSource(alias: "shop", connectionName: "shop", database: "", kind: .sqlite, tag: .local, session: DBSession(config: c), catalog: .empty)
        let m = GlobalSQLModel(sources: { [source] }, store: ConnectionStore())
        defer { m.close() }
        func wait(_ done: () -> Bool) { let end = Date().addingTimeInterval(20); while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) } }
        m.text = """
            WITH orders AT @shop AS (SELECT * FROM orders),
                 payments AT @shop AS (SELECT * FROM payments),
                 people AT @shop AS (SELECT * FROM people)
            SELECT SUM(o.total) AS total
            FROM orders o
            JOIN payments p ON p.order_id = o.id
            JOIN people q ON q.email = o.email
            """
        m.run(at: 0)
        wait { m.joins != nil || m.error != nil }
        check(m.result?.rows.first?.first == "50" && m.joins?.nears.count == 1, "joins tab: Ada is lost for a capital letter (\(m.error ?? ""), \(String(describing: m.result?.rows)))")
        let text = m.text as NSString
        func notes() -> [String] { m.lineNotes(now: Date()).map { $0.text } }
        check(m.lineNotes(now: Date()).contains { $0.offset == text.range(of: "people q").location }, "joins tab: a note beside the JOIN (\(notes()))")
        guard let fix = m.joins?.nears.first?.fix else { return }
        m.matchKeys(fix)
        wait { !m.running && m.joins != nil || m.error != nil }
        check(m.text.contains("q.email = o.email COLLATE AI_CI") && m.result?.rows.first?.first == "250", "joins tab: Match Them (\(m.error ?? ""), \(m.text.suffix(60)), \(String(describing: m.result?.rows)))")
        var reused = true
        for b in m.blocks { if case .reused = b.state { continue }; reused = false }
        check(reused, "joins tab: the blocks are not read again")
        let causes: [String] = m.joins?.sums.map { $0.cause ?? "-" } ?? []
        check(m.joins?.nears.isEmpty == true && causes == ["payments"], "joins tab: now the order is counted twice (\(String(describing: m.joins?.sums)))")
        m.text = "-- changed\n" + m.text
        check(notes().filter { $0.contains("→") }.count == 1, "joins tab: a note stays with its statement (\(notes()))")
        m.text = m.text.replacingOccurrences(of: "AS total", with: "AS t")
        check(!notes().contains { $0.contains("→") }, "joins tab: and goes when it changes")
        m.clearData()
        check(m.joins == nil, "joins tab: Forget Data forgets them")
    }
}
