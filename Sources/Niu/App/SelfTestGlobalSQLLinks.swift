import AppKit

/// Global SQL blocks that use another block's values (`GlobalSQLLinks`): what counts as a use, how the values are
/// written for each engine, and runs on temporary SQLite files (and DuckDB when its library is there). Invented data.
enum SelfTestGlobalSQLLinks {
    typealias Links = GlobalSQLLinks
    typealias Local = GlobalSQLValues.Local

    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        finding(check)
        order(check)
        writing(check)
        roundTrips(check)
        mongoFields(check)
        mongoCollections(check)
        runs(check)
        duck(check)
    }

    private static let pg = GlobalSQLListStyle.sql(.postgres, .postgres), my = GlobalSQLListStyle.sql(.mysql, .mysql)

    private static func finding(_ check: (Bool, String) -> Void) {
        func found(_ body: String, _ style: GlobalSQLListStyle = pg, name: String = "customers") -> [String] {
            Links.refs(body, name: name, blocks: ["signups", "customers", "web"], style: style).map {
                ($0.negated ? "!" : "") + $0.block + "." + $0.column + "=" + (body as NSString).substring(with: $0.range)
            }
        }
        check(found("SELECT * FROM customers WHERE id IN (signups.user_id)") == ["signups.user_id=IN (signups.user_id)"], "links: x IN (block.column)")
        check(found("SELECT * FROM t WHERE id not in ( Signups . user_id ) AND a IN (web.\"customer.email\")")
              == ["!Signups.user_id=not in ( Signups . user_id )", "web.customer.email=IN (web.\"customer.email\")"], "links: NOT IN, blanks, quoted names")
        check(found("SELECT * FROM t WHERE id IN (signups.user_id, 3) OR id IN (SELECT signups.user_id) OR id IN (other.user_id)").isEmpty,
              "links: a list, a subquery and a name that is not a block are left alone")
        check(found("SELECT 'id IN (signups.user_id)' -- id IN (signups.user_id)\n/* IN (signups.user_id) */ FROM t").isEmpty, "links: not in strings or comments")
        for own in ["SELECT * FROM signups WHERE id IN (signups.user_id)", "SELECT * FROM t AS signups WHERE id IN (signups.user_id)",
                    "SELECT * FROM a, shop.signups WHERE id IN (signups.user_id)", "SELECT * FROM a JOIN b ON a.x = b.x, signups WHERE id IN (signups.user_id)",
                    "WITH signups AS (SELECT 1 AS user_id) SELECT * FROM (SELECT 2) x WHERE id IN (signups.user_id)",
                    "SELECT * FROM (SELECT 1 AS user_id) signups WHERE id IN (signups.user_id)"] {
            check(found(own).isEmpty, "links: a table of the body's own is never the block (\(own))")
        }
        check(found("SELECT * FROM `proj.data.signups` WHERE id IN (signups.user_id)", .sql(.bigquery, .bigquery)).isEmpty, "links: BigQuery's quoted path names its table")
        check(found("SELECT * FROM t WHERE id IN (customers.id)").isEmpty, "links: a block never uses its own values")
        check(found("SELECT \"it\\\"s IN (signups.a)\" FROM t WHERE id IN (signups.user_id)", my).count == 1, "links: MySQL's strings in double quotes")
        check(found("db.users.find({ _id: { $in: [signups.user_id] }, b: { $nin: [ web.id ] }, c: '[signups.user_id]' /* [signups.a] */ })", .mongo)
              == ["signups.user_id=[signups.user_id]", "web.id=[ web.id ]"], "links: MongoDB's [block.column]")
        check(found("{ nodes(ids: [signups.user_id]) { id } # [signups.a]\n}", .graphql) == ["signups.user_id=[signups.user_id]"], "links: GraphQL's [block.column]")
        let o = Links.refs("GET customers?$filter=balance gt 0 and number in (signups.code)&$select=number", name: "c", blocks: ["signups"], style: .odata)
        check(o.map(\.field) == ["number"] && o.first?.column == "code", "links: OData's field in (block.column) (\(o))")
        check(GlobalSQLListStyle(.openapi) == nil && GlobalSQLListStyle(.redis) == nil, "links: OpenAPI blocks take no values")
        let p = Links.place("SELECT * FROM t WHERE id IN (sig", cursor: 32, style: pg), q = Links.place("WHERE id in ( signups.us", cursor: 24, style: pg)
        check(p?.block == nil && p?.typed == "sig" && p?.start == 29 && q?.block == "signups" && q?.typed == "us", "links: where completion offers blocks")
        check(Links.place("SELECT COUNT(sig", cursor: 16, style: pg) == nil && Links.place("{ $in: [si", cursor: 10, style: .mongo)?.typed == "si", "links: only after IN ( or [")
    }

    private static func order(_ check: (Bool, String) -> Void) {
        func links(_ text: String) -> Result<[String: Links.Link], Error> {
            Result { try Links.links(try GlobalSQLParser.parse(text, rules: { _ in .sql(.sqlite) }), style: { _ in .sql(.sqlite, .sqlite) }) }
        }
        let a = try? links("""
            WITH c AT @x AS (SELECT * FROM customers WHERE id IN (active.id)), s AT @y AS (SELECT * FROM signups),
            big AS (SELECT user_id AS id FROM s WHERE n > 3), active AS (SELECT id FROM big), other AS (SELECT 1)
            SELECT 1
            """).get()
        check(a?["c"]?.needs == ["s"] && a?["c"]?.locals.count == 2 && a?["s"] == nil, "links: through local blocks, to the block with a database (\(String(describing: a)))")
        if case .failure(let e) = links("WITH a AT @x AS (SELECT * FROM t WHERE id IN (b.id)), b AT @x AS (SELECT * FROM t WHERE id IN (l.id)), l AS (SELECT * FROM a) SELECT 1") {
            check((e as? GlobalSQLError)?.message.contains(" a ") == true && (e as? GlobalSQLError)?.offset == 5, "links: blocks that wait for each other are refused (\(e.localizedDescription))")
        } else { check(false, "links: blocks that wait for each other are refused") }
    }

    private static func use(_ values: [Local], _ type: SQLTypeClass? = nil, negated: Bool = false, field: String = "") -> Links.Use {
        Links.Use(ref: .init(block: "s", column: "v", range: NSRange(location: 0, length: 0), negated: negated, field: field),
                  list: GlobalSQLList(values: values, type: type))
    }

    /// Values that try to close their literal, or that an engine may read in another way.
    private static let nasty = ["a'b", "a\\", "a\\'; DROP TABLE t; --", "'; DELETE FROM t; --", "x\u{0}y", "line\nbreak\ttab", "\"q\"", "/* c", "#", "$$", "",
                                "ñ 漢 🙂", "]] `", "\\\\'"]

    private static func writing(_ check: (Bool, String) -> Void) {
        func sql(_ u: Links.Use, _ d: SQLDialect, _ k: DBKind) -> String { Links.sql(u, dialect: d, kind: k) }
        let ints = use([.integer(1), .integer(-2)], .integer)
        check(sql(ints, .postgres, .postgres) == "IN ('1', '-2')" && sql(ints, .mysql, .mysql) == "IN (1, -2)" && sql(ints, .sqlserver, .sqlserver) == "IN ('1', '-2')"
              && sql(ints, .bigquery, .bigquery) == "IN (1, -2)", "links: integers, quoted where a quoted value takes the other side's type")
        check(sql(use([.integer(1), .integer(0)], .boolean), .postgres, .postgres) == "IN (TRUE, FALSE)" && sql(use([.integer(1)], .boolean), .mysql, .mysql) == "IN (1)", "links: booleans")
        check(sql(use([.real(10.5), .real(3), .text("12345678901234567890.12")], .decimal), .postgres, .postgres) == "IN (10.5, 3, 12345678901234567890.12)",
              "links: numbers keep their digits")
        check(sql(use([.text("x")], .text, negated: true), .sqlserver, .sqlserver) == "NOT IN (N'x')", "links: NOT IN")
        for (d, k) in [(SQLDialect.postgres, DBKind.postgres), (.postgres, .steampipe), (.postgres, .duckdb), (.postgres, .pawrly), (.mysql, .mysql), (.mysql, .mariadb),
                       (.sqlserver, .sqlserver), (.sqlite, .sqlite), (.sqlite, .csv), (.bigquery, .bigquery)] {
            var why = ""
            func reads(_ u: Links.Use, _ what: String) {
                let verdict = SQLReadOnly.check("SELECT * FROM t WHERE a " + sql(u, d, k), dialect: d)
                if !verdict.readOnly { why += what + ": " + verdict.reason + " " }
            }
            for n in [false, true] {
                // PostgreSQL's text holds no NUL: its server refuses one.
                for v in nasty where !(v.contains("\0") && d == .postgres) { reads(use([.text(v), .text("z")], .text, negated: n), v.debugDescription) }
                reads(use([], .text, negated: n), "no values")
            }
            check(why.isEmpty, "links: whatever a value holds, the statement is one that only reads, on \(k.title) (\(why))")
        }
        // Too many values, and how long checking the longest text takes.
        let uuids = (0..<90_000).map { Local.text(String(format: "00000000-0000-4000-8000-%012d", $0)) }
        let body = "SELECT * FROM t WHERE id IN (s.v)"
        let big = Links.refs(body, name: "c", blocks: ["s"], style: pg).map { Links.Use(ref: $0, list: GlobalSQLList(values: uuids, type: .text)) }
        let t0 = Date()
        let ok = (try? Links.sent(body, big, style: pg)).map { SQLReadOnly.check($0, dialect: .postgres, maxLength: pg.maxBytes).readOnly } ?? false
        let secs = Date().timeIntervalSince(t0)
        check(ok && secs < 30, "links: 90,000 UUIDs in one statement, written and checked in \(String(format: "%.1f", secs)) s")
        check((try? Links.sent(body, big, style: .sql(.postgres, .duckdb))) == nil, "links: a statement longer than its engine takes is refused")
        // MongoDB: read back by the shell's parser, each value as it was.
        let m = "db.c.find({ v: { $in: [s.v] } })"
        let values = nasty.map { Local.text($0) } + [.integer(7), .text("65a1b2c3d4e5f60718293a4b"), .text("2024-01-31T10:00:00.000Z")]
        let mu = Links.refs(m, name: "c", blocks: ["s"], style: .mongo).map { Links.Use(ref: $0, list: GlobalSQLList(values: values, type: .text)) }
        var back: [BSON] = []
        do {
            if case .collection(_, _, let call, _) = try MongoShell.parse(try Links.sent(m, mu, style: .mongo), readOnly: true), case .document(let f)? = call.args.first,
               case .document(let v)? = f["v"], case .array(let list)? = v["$in"] { back = list }
        } catch { check(false, "links: MongoDB's list reads back (\(error.localizedDescription))") }
        check(Array(back.prefix(nasty.count)) == nasty.map { .string($0) } && back.count == nasty.count + 5,
              "links: MongoDB reads each value back as it was, an id and a date also as such (\(back.count))")
        let g = "{ nodes(ids: [s.v]) { id } }"
        let gu = Links.refs(g, name: "c", blocks: ["s"], style: .graphql).map { Links.Use(ref: $0, list: GlobalSQLList(values: [.integer(3), .text("a\"b\n")], type: nil)) }
        check((try? Links.sent(g, gu, style: .graphql)) == "{ nodes(ids: [3, \"a\\\"b\\u000a\"]) { id } }", "links: GraphQL's values")
        // OData.
        let cols = [FilterColumn(name: "number", type: "String"), FilterColumn(name: "line", type: "Int32"), FilterColumn(name: "id", type: "Guid")]
        func odata(_ u: Links.Use) -> String { do { return try Links.odata(u, columns: cols, enums: [:]) } catch { return "error: " + error.localizedDescription } }
        check(odata(use([.text("O'1"), .integer(5)], field: "number")) == "(number eq 'O''1' or number eq '5')" && odata(use([.integer(5)], field: "line")) == "(line eq 5)",
              "links: OData's or, typed by the field")
        check(odata(use([], field: "line")) == "(line eq 0 and line eq 1)" && odata(use([], field: "number")) == "(number eq '0' and number eq '1')",
              "links: OData's empty list matches nothing")
        check(odata(use([.integer(1)], field: "nope")).hasPrefix("error") && odata(use([.text("x")], field: "line")).hasPrefix("error"), "links: OData says what does not fit")
        let encoded = Links.urlEncoded("a eq 'x&$top=1%26+#'")
        check(encoded == "a%20eq%20'x%26$top%3D1%2526%2B%23'", "links: nothing in a value ends its option (\(encoded))")
    }

    /// What SQLite itself makes of the literals, the empty lists included.
    private static func roundTrips(_ check: (Bool, String) -> Void) {
        let d = SQLiteDriver(path: ":memory:")
        defer { d.close() }
        do {
            try d.connect()
            _ = try d.send("CREATE TABLE t(a TEXT); INSERT INTO t VALUES ('k'), ('5')")
            func count(_ u: Links.Use) throws -> String? { try d.send("SELECT COUNT(*) FROM t WHERE a " + Links.sql(u, dialect: .sqlite, kind: .sqlite)).last?.rows.first?.first ?? nil }
            for v in nasty {
                let lit = Links.literal(.text(v), .text, .sqlite, .sqlite)
                let r = try d.send("SELECT typeof(\(lit)), hex(\(lit))").last?.rows.first
                check(r?[0] == "text" && r?[1]?.lowercased() == Array(v.utf8).hex, "links: SQLite reads \(v.debugDescription) back")
            }
            let none = try count(use([])), all = try count(use([], negated: true)), five = try count(use([.integer(5)]))
            check(none == "0" && all == "2" && five == "1", "links: empty lists and an integer against text on SQLite (\(none ?? "-") \(all ?? "-") \(five ?? "-"))")
        } catch { check(false, "links: SQLite round trip (\(error.localizedDescription))") }
    }

    private static func mongoFields(_ check: (Bool, String) -> Void) {
        func f(_ s: String) -> [String] { (try? MongoShell.parse(s, readOnly: true)).map(MongoShell.fields) ?? ["error"] }
        check(f("db.a.find({}, { _id: 0, user_id: 1, at: 1 })") == ["user_id", "at"] && f("db.a.find({}, { user_id: 1 })") == ["_id", "user_id"]
              && f("db.a.find({}).projection({ x: 1 })") == ["_id", "x"] && f("db.a.find({}, { secret: 0 })").isEmpty && f("db.a.find()").isEmpty, "links: the fields a find asks for")
        check(f("db.a.aggregate([{ $group: { _id: '$u', n: { $sum: 1 } } }, { $sort: { n: -1 } }])") == ["_id", "n"]
              && f("db.a.aggregate([{ $project: { _id: 0, u: '$user' } }])") == ["u"] && f("db.a.aggregate([{ $project: { u: 1 } }, { $unwind: '$u' }])").isEmpty,
              "links: the fields an aggregation gives")
    }

    /// A collection that is not there, and a list inside the documents filtered by another block's values. With
    /// NIU_GSQL_MONGO_PORT (a test server without users on 127.0.0.1) also against a server.
    @MainActor
    private static func mongoCollections(_ check: (Bool, String) -> Void) {
        let names = ["elastic-data", "orders"]
        let near = GlobalSQLReader.missing("order", in: "shop", among: names) ?? "", far = GlobalSQLReader.missing("collection", in: "shop", among: names) ?? ""
        check(near.contains("db.orders") && far.contains("elastic-data, orders") && far.contains("collection"), "links: a collection that does not exist (\(near) | \(far))")
        check(GlobalSQLReader.missing("orders", in: "shop", among: names) == nil && GlobalSQLReader.missing("x", in: "shop", among: []) == nil,
              "links: nothing to say when it is there, or the list is not known")
        let body = """
            db.getCollection("elastic-data").aggregate([
              { $match: { _id: { $gte: ObjectId("6b36ec800000000000000000") }, "data.@found-orders.no": { $in: [s.no] } } },
              { $unwind: "$data.@found-orders" },
              { $match: { "data.@found-orders.no": { $in: [s.no] } } },
              { $project: { _id: 0, date: 1, no: "$data.@found-orders.no" } }
            ])
            """
        let uses = Links.refs(body, name: "m", blocks: ["s"], style: .mongo).map { Links.Use(ref: $0, list: GlobalSQLList(values: [.text("A-1")], type: .text)) }
        let sent = (try? Links.sent(body, uses, style: .mongo)) ?? ""
        check(uses.count == 2 && (try? MongoShell.parse(sent, readOnly: true)).map(MongoShell.fields) == ["date", "no"], "links: the same values twice in a pipeline")
        guard let port = ProcessInfo.processInfo.environment["NIU_GSQL_MONGO_PORT"].flatMap(Int.init) else { return }
        var c = ConnectionConfig()
        c.name = "mongo"; c.kind = .mongo; c.host = "127.0.0.1"; c.port = port; c.database = "niu_test_gsql_links"
        let s = DBSession(config: c)
        let ok: Bool? = SelfTestBackup.wait(30) {
            do {
                try await s.connect()
                try await s.perform { () throws -> Void in
                    guard case .mongo(let d) = s.backend else { return }
                    _ = try d.insert(db: "niu_test_gsql_links", coll: "orders", docs: [BSONDocument([("_id", .int32(1)), ("no", .string("A-1"))])])
                }
                return true
            } catch { print("links mongo: \(error)"); return false }
        }
        guard ok == true else { check(false, "links: the MongoDB test server"); return }
        defer { s.close() }
        let src = GlobalSQLSource(alias: "m", connectionName: "mongo", database: "niu_test_gsql_links", kind: .mongo, tag: .local, session: s, catalog: .empty)
        func read(_ body: String) -> String {
            let box = LockedValue<String?>(nil)
            Task { @MainActor in
                do { box.set(String(try await GlobalSQLReader.read(body, on: src, limit: 10, cancelled: { false }).rows.count)) } catch { box.set(error.localizedDescription) }
            }
            _ = SelfTestForeignKeys.spin(20) { box.get() != nil }
            return box.get() ?? "timeout"
        }
        let there = read("db.orders.find({ no: 'A-1' })"), none = read("db.orders.find({ no: 'B' })"), absent = read("db.collection.find({ no: 'A-1' })")
        check(there == "1" && none == "0" && absent.contains("collection") && absent.contains("orders"), "links: no rows is not a missing collection (\(there) \(none) \(absent))")
    }

    @MainActor
    private static func open(_ name: String, kind: DBKind, path: String) -> DBSession? {
        var c = ConnectionConfig()
        c.name = name; c.kind = kind; c.filePath = path
        let s = DBSession(config: c)
        let ok: Bool? = SelfTestBackup.wait(30) { do { try await s.connect(); return true } catch { print("links connect \(name): \(error)"); return false } }
        return ok == true ? s : nil
    }

    @MainActor
    private static func runs(_ check: (Bool, String) -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("niu-gsql-links-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func make(_ name: String, _ sql: String) -> DBSession? {
            let path = dir.appendingPathComponent(name + ".sqlite").path
            FileManager.default.createFile(atPath: path, contents: nil)
            let d = SQLiteDriver(path: path)
            do { try d.connect(); _ = try d.send(sql) } catch { print("links \(name): \(error)"); return nil }
            d.close()
            return open(name, kind: .sqlite, path: path)
        }
        // 20,000 customers; 200 signups, and two more rows (a user twice, one without user).
        guard let shop = make("shop", """
                CREATE TABLE customers(id INTEGER PRIMARY KEY, name TEXT, city TEXT);
                INSERT INTO customers WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 20000) SELECT i, 'Customer ' || i, 'City ' || (i % 7) FROM n;
                CREATE TABLE orders(id INTEGER PRIMARY KEY, customer_id INTEGER, total NUMERIC);
                INSERT INTO orders WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 9000) SELECT i, i, i * 1.5 FROM n;
                """),
              let logs = make("logs", """
                CREATE TABLE signups(user_id INTEGER, plan TEXT);
                INSERT INTO signups WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < 200) SELECT i * 50, CASE WHEN i % 10 = 0 THEN 'pro' ELSE 'free' END FROM n;
                INSERT INTO signups VALUES (50, 'free'), (NULL, 'free');
                """) else { check(false, "links: the demo databases"); return }
        defer { shop.close(); logs.close() }
        let sources = [
            GlobalSQLSource(alias: "shop", connectionName: "shop", database: "", kind: .sqlite, tag: .local, session: shop, catalog: .empty),
            GlobalSQLSource(alias: "logs", connectionName: "logs", database: "", kind: .sqlite, tag: .local, session: logs, catalog: .empty),
        ]
        let m = GlobalSQLModel(sources: { sources }, store: ConnectionStore())
        defer { m.close() }
        /// Runs it and gives the error ("" when none).
        func run(_ text: String, all: Bool = false) -> String {
            m.text = text
            m.run(reloadAll: all)
            _ = SelfTestForeignKeys.spin(30, until: { !m.running })
            return m.error ?? ""
        }
        func block(_ name: String) -> GlobalSQLModel.BlockStatus? { m.blocks.first { $0.name == name } }
        /// Its rows, and whether this run read them.
        func rows(_ name: String) -> (n: Int, read: Bool)? {
            switch block(name)?.state {
            case .loaded(let n, _, _)?: return (n, true)
            case .reused(let n, _)?: return (n, false)
            default: return nil
            }
        }
        m.rowLimit = 1000   // far fewer than the customers: without the filter the run stops
        let c = "c AT @shop AS (SELECT id, name FROM customers WHERE id IN (s.user_id))"
        let text = "WITH \(c),\n s AT @logs AS (SELECT user_id, plan FROM signups)\nSELECT COUNT(*), COUNT(DISTINCT c.id) FROM s JOIN c ON c.id = s.user_id"
        var e = run(text)
        check(e.isEmpty && rows("c")?.n == 200 && m.result?.rows.first == ["201", "200"],
              "links: only the rows that match are read, by a block written before the one it waits for (\(e) \(String(describing: rows("c"))))")
        let note = String(format: L("%@ values from %@"), "200", "s")
        check(block("c")?.used == [.init(block: "s", count: 200)] && m.lineNotes(now: Date()).contains { $0.text.hasSuffix(note) }, "links: the note says how many values")
        e = run(text)
        check(e.isEmpty && rows("c")?.read == false && rows("s")?.read == false && block("c")?.used.first?.count == 200, "links: nothing changed, nothing is read again")
        e = run(text.replacingOccurrences(of: "FROM signups)", with: "FROM signups WHERE plan = 'pro')"))
        check(e.isEmpty && rows("c")?.n == 20 && rows("c")?.read == true, "links: the values changed, so the block is read again (\(e) \(String(describing: rows("c"))))")
        // The other block alone is read in a run of its own; the next run reuses it, and not what was read before it.
        let few = "s AT @logs AS (SELECT user_id, plan FROM signups WHERE user_id < 300)"
        e = run("WITH \(few) SELECT COUNT(*) FROM s")
        e += run("WITH \(c), \(few) SELECT COUNT(*) FROM c")
        check(e.isEmpty && rows("s")?.read == false && rows("c")?.n == 5 && rows("c")?.read == true,
              "links: a block read in another run since counts as changed (\(e) \(String(describing: rows("c"))))")
        // Through a local block, and a chain of three.
        let chain = """
            WITH s AT @logs AS (SELECT user_id, plan FROM signups),
             pro AS (SELECT DISTINCT user_id AS id FROM s WHERE plan = 'pro'),
             c AT @shop AS (SELECT id, name FROM customers WHERE id IN (pro.id) AND city NOT IN (s.plan)),
             o AT @shop AS (SELECT customer_id, total FROM orders WHERE customer_id IN (c.id))
            SELECT COUNT(*) FROM o JOIN c ON c.id = o.customer_id
            """
        e = run(chain, all: true)
        check(e.isEmpty && rows("c")?.n == 20 && rows("o")?.n == 18 && block("c")?.used.map(\.count) == [20, 2],
              "links: a local block's values, and a chain of three (\(e) \(String(describing: rows("c"))) \(String(describing: rows("o"))))")
        e = run(chain.replacingOccurrences(of: "plan = 'pro'", with: "plan = 'pro' AND user_id > 9000"))
        check(e.isEmpty && rows("s")?.read == false && rows("c")?.n == 2 && rows("o")?.read == true, "links: a local block changed: what uses it is read again (\(e))")
        // No values.
        e = run("WITH s AT @logs AS (SELECT user_id FROM signups WHERE plan = 'none'), \(c), n AT @shop AS (SELECT id FROM customers WHERE id < 9 AND id NOT IN (s.user_id)) SELECT COUNT(*) FROM c")
        check(e.isEmpty && rows("c")?.n == 0 && rows("n")?.n == 8, "links: no values: IN finds nothing, NOT IN everything (\(e))")
        // Errors that say what to do.
        e = run("WITH s AT @logs AS (SELECT user_id FROM signups), c AT @shop AS (SELECT id FROM customers WHERE id IN (s.userid)) SELECT 1")
        check(e.contains("userid") && e.contains("user_id") && !m.running, "links: a column the block does not have (\(e))")
        if case .failed? = block("c")?.state { check(true, "links: the block that failed is the one that uses it") } else { check(false, "links: the block that failed is the one that uses it") }
        e = run("WITH a AT @logs AS (SELECT user_id FROM signups WHERE user_id IN (b.id)), b AT @shop AS (SELECT id FROM customers WHERE id IN (a.user_id)) SELECT 1")
        check(!e.isEmpty && !m.running, "links: two blocks that wait for each other (\(e))")
        // Stopped while one waits.
        m.text = text; m.run(reloadAll: true); m.stop()
        _ = SelfTestForeignKeys.spin(0.5, until: { false })
        check(!m.running && m.blocks.allSatisfy { $0.state == .stopped }, "links: Stop also stops a block that waits")
        e = run(text)
        check(e.isEmpty && rows("c")?.n == 200, "links: and it runs again (\(e))")
        // Completion.
        func offered(_ text: String) -> [String] { m.complete(text, (text as NSString).length)?.items.map(\.text) ?? [] }
        let head = "WITH s AT @logs AS (SELECT user_id, plan FROM signups), c AT @shop AS (SELECT id FROM customers WHERE id IN ("
        check(offered(head) == ["s.user_id", "s.plan"] && offered(head + "s.us") == ["user_id"] && offered(head + "us") == ["s.user_id"],
              "links: IN ( offers the other blocks' columns (\(offered(head)) \(offered(head + "s.us")) \(offered(head + "us")))")
        check(!offered(head.replacingOccurrences(of: "FROM customers", with: "FROM s") + "s.").contains("plan"), "links: not those of a block whose name its own table has")
    }

    /// DuckDB, when its library is there: the literals and empty lists it is sent.
    @MainActor
    private static func duck(_ check: (Bool, String) -> Void) {
        guard DuckDriver.isHere else { print("  links: DuckDB's library is not here, its checks are skipped"); return }
        guard let duck = open("duck", kind: .duckdb, path: "") else { check(false, "links: DuckDB opens"); return }
        defer { duck.close() }
        let src = GlobalSQLSource(alias: "duck", connectionName: "duck", database: "", kind: .duckdb, tag: .local, session: duck, catalog: .empty)
        func count(_ body: String, _ values: [Local], _ type: SQLTypeClass?) -> String {
            let uses = Links.refs(body, name: "d", blocks: ["s"], style: .sql(.postgres, .duckdb)).map { Links.Use(ref: $0, list: GlobalSQLList(values: values, type: type)) }
            let box = LockedValue<String?>(nil)
            Task { @MainActor in
                do { box.set(String(try await GlobalSQLReader.read(body, uses: uses, on: src, limit: 1000, cancelled: { false }).rows.count)) } catch { box.set(error.localizedDescription) }
            }
            _ = SelfTestForeignKeys.spin(20) { box.get() != nil }
            return box.get() ?? "timeout"
        }
        check(count("SELECT * FROM range(100) r(i) WHERE i IN (s.v)", [.integer(3), .integer(99), .integer(500)], .integer) == "2", "links: DuckDB finds integers")
        check(count("SELECT * FROM range(100) r(i) WHERE CAST(i AS VARCHAR) IN (s.v)", [.integer(3)], .integer) == "1", "links: DuckDB finds an integer in a text column")
        check(count("SELECT * FROM range(100) r(i) WHERE i IN (s.v)", [], .integer) == "0" && count("SELECT * FROM range(100) r(i) WHERE i NOT IN (s.v)", [], nil) == "100",
              "links: DuckDB's empty lists")
        for v in nasty where !v.contains("\0") {
            let n = count("SELECT * FROM (SELECT decode(from_hex('\(Array(v.utf8).hex)')) AS a) WHERE a IN (s.v)", [.text(v)], .text)
            check(n == "1", "links: DuckDB reads \(v.debugDescription) back (\(n))")
        }
    }
}
