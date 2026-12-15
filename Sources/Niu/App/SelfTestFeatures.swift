import Foundation

/// Checks of the query log (recording, password masking), pending changes (order, transactional save, rollback) and
/// completion (schema catalog, suggestion engine). Part of `--selftest`, on SQLite files in the self-test's folder.
/// With `NIU_MCP_TEST=1` and `NIU_MCP_{PG,MYSQL,MARIADB}_URL`: catalog, save and rollback against those
/// servers too (they create and drop a table named `niu_feat_t`).
enum SelfTestFeatures {
    @MainActor
    static func run(_ dir: URL, _ check: (Bool, String) -> Void) {
        masker(check)
        recorder(check)
        tap(dir, check)
        order(check)
        completion(check)
        SelfTestValues.run(check)
        SelfTestTabs.run(check)
        SelfTestFormat.run(check)
        SelfTestViewDefinition.run(dir, check)
        SelfTestRowIdentity.run(dir, check)
        catalog(dir, check)
        workspace(dir, check)
        queryTab(dir, check)
        SelfTestServerAdmin.run(dir, check)
        let env = ProcessInfo.processInfo.environment
        if env["NIU_MCP_TEST"] == "1" {
            for (key, kind) in [("NIU_MCP_PG_URL", DBKind.postgres), ("NIU_MCP_MYSQL_URL", .mysql), ("NIU_MCP_MARIADB_URL", .mariadb)] {
                if let u = env[key] { live(kind, u, check) }
            }
        }
    }

    /// The SQLite driver opens existing files only.
    private static func newFile(_ dir: URL, _ name: String) -> String {
        let p = dir.appendingPathComponent(name).path
        FileManager.default.createFile(atPath: p, contents: nil)
        return p
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }

    // MARK: masking

    private static func masker(_ check: (Bool, String) -> Void) {
        let hidden: [(String, String)] = [
            ("CREATE USER bob WITH PASSWORD 'hunter2'", "hunter2"),
            ("ALTER ROLE app LOGIN PASSWORD 'it''s-me'", "it''s-me"),
            ("alter user app password 'lower-case'", "lower-case"),
            ("ALTER USER u PASSWORD $$dollar'secret$$", "dollar'secret"),
            ("ALTER USER u PASSWORD $pw$tagged$pw$", "tagged"),
            ("CREATE USER 'bob'@'%' IDENTIFIED BY 'pa;ss'", "pa;ss"),
            ("CREATE USER x IDENTIFIED WITH mysql_native_password BY 'native-pw'", "native-pw"),
            ("ALTER USER 'bob'@'localhost' IDENTIFIED BY \"double-quoted\"", "double-quoted"),
            ("SET PASSWORD FOR 'bob'@'localhost' = 'set-pw'", "set-pw"),
            ("SET PASSWORD = PASSWORD('old-style')", "old-style"),
            ("ALTER LOGIN sa WITH PASSWORD = N'Str0ng!pw'", "Str0ng!pw"),
            ("CREATE LOGIN app WITH PASSWORD = 'mssql-pw' MUST_CHANGE, CHECK_POLICY = ON", "mssql-pw"),
            ("CREATE USER bob WITH ENCRYPTED PASSWORD 'enc-pw' VALID UNTIL '2030-01-01'", "enc-pw"),
            ("ALTER USER bob PASSWORD 'escaped\\'quote'", "quote"),
            ("CREATE SERVER s FOREIGN DATA WRAPPER w OPTIONS (password 'fdw-pw')", "fdw-pw"),
            ("CREATE USER MAPPING FOR bob SERVER s OPTIONS (user 'bob', password 'map-pw')", "map-pw"),
        ]
        var leaks: [String] = []
        for (sql, secret) in hidden {
            let m = SecretMask.mask(sql).text
            if m.contains(secret) || !m.contains(SecretMask.placeholder) { leaks.append("\(sql) → \(m)") }
        }
        check(leaks.isEmpty, "mask: \(hidden.count) password forms are hidden" + (leaks.isEmpty ? "" : ": " + leaks.joined(separator: " | ")))
        let kept = ["SELECT * FROM secrets WHERE name = 'bob'", "SELECT 'hello', password_hash FROM users", "SELECT 1",
                    "UPDATE t SET note = 'no secret here'"]
        let changed = kept.filter { s in
            let m = SecretMask.mask(s).text
            // A quoted value after a trigger word may be masked (harmless); the statement must stay readable.
            return !m.hasPrefix(String(s.prefix(10)))
        }
        check(changed.isEmpty && SecretMask.mask("SELECT * FROM secrets WHERE name = 'bob'").text == "SELECT * FROM secrets WHERE name = 'bob'",
              "mask: statements without passwords stay as they are")
        let two = SecretMask.mask("ALTER USER a PASSWORD 'p-one'; SELECT 'visible'")
        check(!two.text.contains("p-one") && two.text.contains("'visible'") && two.secrets == ["p-one"],
              "mask: the statement after ';' is not masked (\(two.text))")
        let hiddenTrigger = SecretMask.mask("SELECT 'x # password', 'leak' FROM t").text
        check(!hiddenTrigger.contains("leak") || hiddenTrigger.contains(SecretMask.placeholder),
              "mask: a password word the scanner can't place masks the rest (\(hiddenTrigger))")
        check(SecretMask.scrub("role \"bob\" rejected password 'hunter2'", secrets: ["hunter2"]) == "role \"bob\" rejected password '********'",
              "mask: the secret is also taken out of the server's error")
        check(SecretMask.redis(["AUTH", "user", "pw"]) == ["AUTH", "********", "********"]
              && SecretMask.redis(["HELLO", "3", "AUTH", "u", "p"]) == ["HELLO", "3", "AUTH", "********", "********"]
              && SecretMask.redis(["GET", "k"]) == ["GET", "k"],
              "mask: Redis AUTH and HELLO arguments")
    }

    // MARK: recorder

    private static func recorder(_ check: (Bool, String) -> Void) {
        // Every connection's statements in one list, as each recorder kept them (masked).
        do {
            let all = QueryActivity(), one = UUID(), two = UUID()
            let first = QueryRecorder(connection: one, activity: all), second = QueryRecorder(connection: two, activity: all)
            let at = Date()
            first.append(text: "SELECT 1", database: "a", origin: .user, started: at, rows: 1, affected: nil, error: nil)
            second.append(text: "ALTER USER x PASSWORD 'hunter2'", database: "b", origin: .mcp, started: at, rows: nil, affected: nil, error: nil)
            first.append(text: "SELECT 2", database: "a", origin: .app, started: at, rows: 1, affected: nil, error: nil)
            QueryRecorder().append(text: "SELECT 3", database: "", origin: .user, started: at, rows: nil, affected: nil, error: nil)
            let got = all.entries(after: 0)
            check(got.map(\.connection) == [one, two, one] && got.map(\.id) == [1, 2, 3] && got[1].entry.origin == .mcp
                  && !got[1].entry.text.contains("hunter2") && all.entries(after: 2).map(\.entry.text) == ["SELECT 2"],
                  "activity: the statements of every connection in one list, in order, masked, and none from a recorder that stands alone")
            first.clear()
            check(all.entries(after: 0).count == 3, "activity: clearing one connection's log leaves the list of all")
            all.clear()
            check(all.entries(after: 0).isEmpty && first.entries(after: 0).isEmpty && second.entries(after: 0).count == 1,
                  "activity: clearing the list of all leaves each connection's log")
        }
        let r = QueryRecorder.shared(for: UUID())
        let now = Date()
        r.append(text: "ALTER USER x PASSWORD 'hunter2'", database: "db", origin: .user, started: now, rows: nil, affected: nil,
                 error: "password 'hunter2' is too short")
        let e = r.entries(after: 0)
        check(e.count == 1 && !e[0].text.contains("hunter2") && e[0].error?.contains("hunter2") == false && e[0].origin == .user,
              "log: stored masked, error included")
        for i in 0..<(QueryRecorder.capacity + 5) {
            r.append(text: "SELECT \(i)", database: "", origin: .app, started: now, rows: 1, affected: nil, error: nil)
        }
        let all = r.entries(after: 0)
        check(all.count == QueryRecorder.capacity && all.first?.text == "SELECT 5" && all.last?.text == "SELECT \(QueryRecorder.capacity + 4)",
              "log: keeps the newest \(QueryRecorder.capacity), oldest first")
        check(r.entries(after: all[all.count - 3].id).count == 2, "log: entries after an id")
        r.append(text: String(repeating: "x", count: QueryRecorder.textLimit * 3), database: "", origin: .user, started: now, rows: nil, affected: nil, error: nil)
        let long = r.entries(after: all.last!.id).first
        check((long?.text.count ?? .max) < QueryRecorder.textLimit + 100 && long?.preview.contains("\n") == false, "log: a long statement is cut")
        r.clear()
        check(r.count == 0, "log: clear")
    }

    @MainActor
    private static func tap(_ dir: URL, _ check: (Bool, String) -> Void) {
        let r = QueryRecorder.shared(for: UUID())
        let tap = QueryTap()
        tap.recorder = r
        tap.origin = .user
        let d = SQLiteDriver(path: newFile(dir, "tap.sqlite"), tap: tap)
        do {
            try d.connect()
            _ = try d.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, name TEXT)")
            _ = try d.execute("INSERT INTO t (name) VALUES ('a'), ('b')")
            _ = try? d.execute("SELECT nope FROM t")
            tap.origin = .app
            _ = try d.query("SELECT * FROM t")
            _ = try d.tables(schema: nil)
        } catch { check(false, "log: driver setup (\(error))"); return }
        let e = r.entries(after: 0)
        let insert = e.first { $0.text.hasPrefix("INSERT") }, bad = e.first { $0.text.contains("nope") }
        let select = e.first { $0.text == "SELECT * FROM t" }
        check(insert?.affected == 2 && insert?.origin == .user, "log: the driver records each statement with rows affected")
        check(bad?.ok == false && bad?.error?.isEmpty == false, "log: a failed statement is recorded with its error")
        check(select?.rows == 2 && select?.origin == .app, "log: rows returned, and the origin at the time")
        check(e.count >= 5, "log: catalog reads go through the same point (\(e.count) entries)")
        d.close()
    }

    // MARK: order

    private static func order(_ check: (Bool, String) -> Void) {
        struct C { let id: String; let seq: Int }
        func ids(_ cs: [C], _ custom: [String]) -> [String] { PendingOrder.arrange(cs, custom: custom, id: \.id, seq: \.seq).map(\.id) }
        let base = [C(id: "a", seq: 1), C(id: "b", seq: 2), C(id: "c", seq: 3)]
        check(ids(base, []) == ["a", "b", "c"], "order: by when each change was made")
        check(ids(base, ["c", "a", "b"]) == ["c", "a", "b"], "order: the custom order")
        check(ids(base + [C(id: "d", seq: 4)], ["c", "a", "b"]) == ["c", "a", "b", "d"], "order: new changes go after the custom order")
        check(ids([C(id: "a", seq: 1), C(id: "c", seq: 3)], ["c", "b", "a"]) == ["c", "a"], "order: a change that is gone leaves no hole")
    }

    // MARK: completion

    private static func completion(_ check: (Bool, String) -> Void) {
        var cat = SchemaCatalog()
        cat.defaultSchema = "public"
        cat.schemas = ["public", "sales"]
        cat.tables = [
            .init(schema: "public", name: "customers", isView: false, columns: ["id", "name", "email", "city"]),
            .init(schema: "public", name: "orders", isView: false, columns: ["id", "customer_id", "total", "status"]),
            .init(schema: "public", name: "order_summary", isView: true, columns: ["customer", "orders"]),
            .init(schema: "sales", name: "Order Items", isView: false, columns: ["qty", "Unit Price"]),
        ]
        func at(_ s: String, _ d: SQLDialect = .postgres) -> SQLCompletion.Result? {
            let parts = s.components(separatedBy: "|")
            return SQLCompletion.suggest(text: parts.joined(), cursor: (parts[0] as NSString).length, catalog: cat, dialect: d)
        }
        func texts(_ r: SQLCompletion.Result?) -> [String] { r?.items.map(\.text) ?? [] }

        let from = at("SELECT * FROM cu|")
        check(texts(from).first == "customers" && from?.range == NSRange(location: 14, length: 2), "complete: a table after FROM, replacing the word")
        let alias = at("SELECT c.| FROM customers c")
        check(texts(alias) == ["id", "name", "email", "city"] && alias?.qualified == true && alias?.range.length == 0,
              "complete: after alias. the alias's columns (\(texts(alias)))")
        check(texts(at("SELECT o.to| FROM orders o JOIN customers c ON c.id = o.customer_id")) .first == "total", "complete: a column prefix after alias.")
        check(texts(at("SELECT orders.cu| FROM orders")) == ["customer_id"], "complete: after table. its columns")
        let cols = texts(at("SELECT | FROM orders"))
        check(cols.prefix(4).allSatisfy { ["id", "customer_id", "total", "status"].contains($0) }, "complete: columns of the statement's tables first (\(cols.prefix(6)))")
        let join = at("SELECT * FROM customers c JOIN |")
        check(join?.items.first.map { $0.kind == .table || $0.kind == .view } == true, "complete: tables first after JOIN")
        check(texts(at("SELECT * FROM sales.|")) == ["\"Order Items\""], "complete: after schema. its tables, quoted (\(texts(at("SELECT * FROM sales.|"))))")
        check(texts(at("SELECT * FROM sales.|", .mysql)) == ["`Order Items`"], "complete: MySQL quotes with backticks")
        check(texts(at("SELECT i.| FROM sales.\"Order Items\" i")) == ["qty", "\"Unit Price\""], "complete: alias of a quoted table, quoted column")
        check(texts(at("SELECT [Order Items].| FROM sales.[Order Items]", .sqlserver)).contains("[Unit Price]"), "complete: SQL Server brackets")
        check(texts(at("UPDATE orders SET st|")).first == "status", "complete: a column after UPDATE … SET")
        check(texts(at("INSERT INTO o|")).contains("orders") && texts(at("INSERT INTO o|")).contains("order_summary"), "complete: tables after INTO")
        check(texts(at("sel|")).contains { $0.caseInsensitiveCompare("SELECT") == .orderedSame }, "complete: keywords")
        check(texts(at("select * fr|")).first == "from", "complete: keywords in the case being typed (\(texts(at("select * fr|"))))")
        check(at("SELECT 'cu|'") == nil && at("SELECT 1 -- cu|") == nil && at("/* cu| */") == nil, "complete: nothing inside a string or a comment")
        check(texts(at("SELECT 1 FROM customers; SELECT x.| FROM orders x")) == ["id", "customer_id", "total", "status"], "complete: only the statement under the cursor")
        check(texts(at("SELECT * FROM public.ord|")).contains("orders"), "complete: schema.prefix")
        // Matching beyond the start of the name, and only the statement's tables.
        var wide = cat
        wide.tables.append(.init(schema: "public", name: "invoices", isView: false,
                                 columns: ["id", "recorded", "extCollectionNo", "ext_order_type", "ordinal"]))
        wide.tables.append(.init(schema: "public", name: "collectors", isView: false, columns: ["id", "collectorName"]))
        func wideAt(_ s: String) -> SQLCompletion.Result? {
            let parts = s.components(separatedBy: "|")
            return SQLCompletion.suggest(text: parts.joined(), cursor: (parts[0] as NSString).length, catalog: wide, dialect: .postgres)
        }
        let hump = wideAt("select * from invoices where coll| like 'x%'")
        check(texts(hump).first == "\"extCollectionNo\"", "complete: a word inside a camel-case column name (\(texts(hump).prefix(3)))")
        check(hump?.items.contains { $0.kind == .column && $0.detail != "invoices" } == false,
              "complete: no columns of tables the statement does not name")
        check(texts(wideAt("select coll|")).contains("\"collectorName\""), "complete: with no table named, any table's columns")
        let order = texts(wideAt("select * from invoices where ord|"))
        check(Array(order.prefix(3)) == ["ordinal", "ext_order_type", "recorded"],
              "complete: start of the name, then start of a word, then inside (\(order.prefix(4)))")
        check(texts(wideAt("select * from invoices where ecn|")).first == "\"extCollectionNo\"", "complete: letters in order, in the statement's tables")
        check(texts(wideAt("select i.xcn| from invoices i")) == ["\"extCollectionNo\""], "complete: letters in order after alias.")
        check(SQLCompletion.matchTier("ext_order_type", typed: Array("x".utf16), loose: true) == 2
              && SQLCompletion.matchTier("ordinal", typed: Array("oa".utf16), loose: false) == nil, "complete: one letter is not matched loosely")

        // WITH queries and query blocks.
        let cte = texts(wideAt("WITH recent AS (SELECT o.id, total AS amount, c.name, count(*) FROM orders o JOIN customers c ON c.id = o.customer_id) SELECT | FROM recent"))
        check(Array(cte.prefix(3)) == ["id", "amount", "name"] && !cte.contains("status") && !cte.contains("email"),
              "complete: a WITH query's columns, not those of the tables inside it (\(cte.prefix(5)))")
        check(texts(wideAt("WITH r AS (SELECT * FROM customers) SELECT r.| FROM r")) == ["id", "name", "email", "city"], "complete: a WITH query that selects *")
        check(Array(texts(wideAt("WITH r (a, b) AS (SELECT 1, 2) SELECT | FROM r")).prefix(2)) == ["a", "b"], "complete: a WITH query's written column list")
        check(texts(wideAt("WITH r AS (SELECT id FROM orders) SELECT * FROM |")).first == "r", "complete: a WITH query's name after FROM")
        let inner = texts(wideAt("SELECT * FROM orders WHERE customer_id IN (SELECT | FROM customers)"))
        check(Array(inner.prefix(4)) == ["id", "name", "email", "city"] && inner.contains("status"),
              "complete: the subquery's tables first, then those of the query around it (\(inner.prefix(6)))")
        let outer = texts(wideAt("SELECT | FROM orders WHERE customer_id IN (SELECT id FROM customers)"))
        check(outer.contains("status") && !outer.contains("email"), "complete: not the tables of a subquery the cursor is outside of")
        check(EditorHandle.statementInsertion("select 1", before: "") == "select 1;\n"
              && EditorHandle.statementInsertion(" select 1; \n", before: "select 0;") == "\nselect 1;\n"
              && EditorHandle.statementInsertion("select 1", before: "select 0;\n") == "select 1;\n",
              "history: an inserted statement ends in ; on a line of its own")

        let big = String(repeating: "SELECT a, b, c FROM customers WHERE id = 1;\n", count: 3000) + "SELECT c. FROM customers c"
        let t0 = Date()
        let r = SQLCompletion.suggest(text: big, cursor: (big as NSString).length - 17, catalog: cat, dialect: .postgres)
        let ms = Date().timeIntervalSince(t0) * 1000
        check(texts(r) == ["id", "name", "email", "city"] && ms < 200, String(format: "complete: a 130 KB script answers in %.0f ms", ms))
    }

    // MARK: catalog

    private static func catalog(_ dir: URL, _ check: (Bool, String) -> Void) {
        let d = SQLiteDriver(path: newFile(dir, "catalog.sqlite"))
        do {
            try d.connect()
            _ = try d.execute("""
                CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT, email TEXT);
                CREATE TABLE "Order Items" (qty INTEGER, "Unit Price" REAL);
                CREATE VIEW names AS SELECT name FROM customers;
                """)
            let c = try SchemaLoader.load(d)
            let cust = c.tables.first { $0.name == "customers" }, items = c.tables.first { $0.name == "Order Items" }
            check(cust?.columns == ["id", "name", "email"] && items?.columns == ["qty", "Unit Price"] && c.tables.first { $0.name == "names" }?.isView == true
                  && !c.partial, "catalog: SQLite tables, views and columns in order")
        } catch { check(false, "catalog: SQLite (\(error))") }
        d.close()
    }

    // MARK: workspace: order, save, rollback

    @MainActor
    private static func workspace(_ dir: URL, _ check: (Bool, String) -> Void) {
        let path = newFile(dir, "pending.sqlite")
        let setup = SQLiteDriver(path: path)
        do {
            try setup.connect()
            _ = try setup.execute("""
                CREATE TABLE people (id INTEGER PRIMARY KEY, name TEXT NOT NULL, email TEXT UNIQUE);
                INSERT INTO people VALUES (1, 'Ada', 'ada@x'), (2, 'Bob', 'bob@x'), (3, 'Cy', 'cy@x'), (4, 'Di', 'di@x');
                CREATE TABLE pets (id INTEGER PRIMARY KEY, name TEXT);
                INSERT INTO pets VALUES (1, 'Rex');
                """)
        } catch { check(false, "pending: setup (\(error))"); return }
        func db(_ sql: String) -> [String] { ((try? setup.query(sql).rows) ?? []).map { $0.compactMap { $0 }.joined(separator: "|") } }

        var cfg = ConnectionConfig()
        cfg.name = "Pending"; cfg.kind = .sqlite; cfg.filePath = path
        let session = DBSession(config: cfg)
        final class Flag { var on = false }
        let connected = Flag()
        Task { try? await session.connect(); connected.on = true }
        guard spin(10, until: { connected.on }), session.sql != nil else { check(false, "pending: connect"); return }
        let ws = WorkspaceModel(session: session)
        ws.state = .ready
        ws.items = [TableRef(schema: nil, name: "people"), TableRef(schema: nil, name: "pets")]
        ws.openTable(ws.items[0])
        guard case .table(let people)? = ws.activeTab?.content else { check(false, "pending: table tab"); return }
        ws.openTable(ws.items[1])
        guard case .table(let pets)? = ws.activeTab?.content else { check(false, "pending: second tab"); return }
        people.reload(); pets.reload()
        guard spin(10, until: { !people.loading && people.grid.rows.count == 4 && !pets.loading && pets.grid.rows.count == 1 }) else {
            check(false, "pending: rows load"); return
        }
        // Without a sort the rows come in primary-key order; a sort keeps the key as tie-breaker; no key, no ORDER BY.
        let pageSQL = session.recorder.entries(after: 0).map(\.text).filter { $0.hasPrefix("SELECT * FROM \"people\"") }
        check(pageSQL.last?.contains("ORDER BY \"id\" ASC LIMIT 300 OFFSET 0") == true, "table: rows ordered by the primary key when not sorted (\(pageSQL.last ?? "none"))")
        check(TableTabModel.orderClause(.postgres, sort: ("name", false), primaryKey: ["id"]) == "\"name\" DESC, \"id\" ASC"
              && TableTabModel.orderClause(.mysql, sort: nil, primaryKey: ["a", "b"]) == "`a` ASC, `b` ASC"
              && TableTabModel.orderClause(.sqlserver, sort: ("id", false), primaryKey: ["id"]) == "[id] DESC"
              && TableTabModel.orderClause(.sqlite, sort: nil, primaryKey: []) == nil
              && TableTabModel.orderClause(.sqlite, sort: ("x", true), primaryKey: []) == "\"x\" ASC",
              "table: ORDER BY is the sort, then the key's other columns; the key alone; nothing without either")
        let nameCol = people.grid.columns.firstIndex { $0.name == "name" } ?? 1
        let emailCol = people.grid.columns.firstIndex { $0.name == "email" } ?? 2
        people.edit(row: 0, col: nameCol, value: "Ada L")
        people.edit(row: 1, col: nameCol, value: "Bobby")
        pets.edit(row: 0, col: 1, value: "Rexy")
        people.deleteRows(IndexSet(integer: 3))
        var list = ws.pendingChanges
        check(list.map(\.label) == ["people", "people", "pets", "people"] && list.count == 4, "pending: every tab's changes, in the order made")
        // Drag the pet's change to the top.
        ws.movePending(from: IndexSet(integer: 2), to: 0)
        let custom = ws.pendingChanges.map(\.id)
        check(ws.pendingChanges.first?.label == "pets", "pending: reordered")
        // Move Up / Move Down (buttons, context menu, ⌥↑ ⌥↓): one place, never off either end.
        let first = custom[0], second = custom[1], last = custom[custom.count - 1]
        check(!ws.canMovePending(first, by: -1) && ws.canMovePending(first, by: 1) && !ws.canMovePending(last, by: 1)
              && ws.canMovePending(last, by: -1) && !ws.canMovePending(nil, by: 1) && !ws.canMovePending("no-such-change", by: 1),
              "pending: Move Up is off for the first, Move Down for the last and without a selection")
        check(!ws.movePending(first, by: -1) && !ws.movePending(last, by: 1) && ws.pendingChanges.map(\.id) == custom,
              "pending: moving off either end changes nothing")
        check(ws.movePending(first, by: 1) && ws.pendingChanges.map(\.id) == [second, first] + custom.dropFirst(2),
              "pending: Move Down runs it one place later")
        check(ws.movePending(last, by: -1) && ws.pendingChanges.map(\.id).suffix(2) == [last, custom[custom.count - 2]],
              "pending: Move Up on the last runs it one place earlier")
        check(ws.movePending(last, by: 1) && ws.movePending(first, by: -1) && ws.pendingChanges.map(\.id) == custom && ws.pendingOrder == custom,
              "pending: moving back restores the order, kept as the custom order")
        check(PendingOrder.moving(["a", "b", "c"], id: "a", by: 2) == ["b", "c", "a"] && PendingOrder.moving(["a"], id: "a", by: 1) == nil
              && PendingOrder.moving(["a", "b"], id: "b", by: 0) == nil,
              "pending: PendingOrder.moving by more than one place, a single change, no move")
        check(PendingChangesSheet.statementCount(1) == L("1 statement") && PendingChangesSheet.statementCount(3) == String(format: L("%d statements"), 3),
              "pending: the footer says 1 statement, 3 statements")
        people.edit(row: 0, col: nameCol, value: "Ada Lovelace")   // the same row again
        people.edit(row: 2, col: nameCol, value: "Cyrus")          // a new change
        list = ws.pendingChanges
        check(Array(list.map(\.id).prefix(4)) == custom && list.count == 5 && list[4].statement.contains("Cyrus")
              && list.first { $0.id == custom[1] }?.statement.contains("Ada Lovelace") == true,
              "pending: the order survives more edits (same row keeps its place, new change at the end)")
        // Discard one change from the list: the grid shows the original again.
        let bobby = list.first { $0.statement.contains("Bobby") }!.id
        ws.revertPending(bobby)
        check(people.grid.rows[1][nameCol] == "Bob" && ws.pendingChanges.count == 4 && !ws.pendingChanges.contains { $0.id == bobby },
              "pending: discarding one change reverts its cell")

        // A save that fails at the last statement: nothing is kept, every change stays in the grids.
        people.edit(row: 2, col: emailCol, value: "ada@x")          // breaks UNIQUE
        let before = ws.pendingChanges.count
        let failingID = ws.pendingChanges.last!.id
        let rec = session.recorder
        // Whatever the session still has queued (a tab's count) runs before the mark, so the log after it is the save's.
        let idle = Flag()
        Task { _ = try? await session.perform { 0 }; idle.on = true }
        _ = spin(10, until: { idle.on })
        let mark = rec.entries(after: 0).last?.id ?? 0
        var done: Bool?
        ws.applyPending { done = $0 }
        _ = spin(10, until: { done != nil })
        check(done == false && db("SELECT name FROM people ORDER BY id") == ["Ada", "Bob", "Cy", "Di"] && db("SELECT name FROM pets") == ["Rex"],
              "pending: a failing save rolls everything back (\(db("SELECT name FROM people ORDER BY id")))")
        check(ws.pendingChanges.count == before && people.grid.rows[0][nameCol] == "Ada Lovelace" && pets.grid.rows[0][1] == "Rexy"
              && ws.applyFailure?.changeID == failingID && ws.applyFailure?.message.contains("UNIQUE") == true,
              "pending: after the rollback the edits stay and the failing change is named")
        let logged = rec.entries(after: mark).map(\.text)
        check(logged.first == "BEGIN" && logged.last == "ROLLBACK" && logged.count == before + 2, "pending: the log shows BEGIN … ROLLBACK (\(logged.count)\(logged.count == before + 2 ? "" : ": " + logged.map { String($0.prefix(40)) }.joined(separator: " | ")))")

        // Fixed and saved, in the custom order.
        people.edit(row: 2, col: emailCol, value: "cy@x")
        done = nil
        let mark2 = rec.entries(after: 0).last?.id ?? 0
        let order = ws.pendingChanges.map(\.statement)
        ws.applyPending { done = $0 }
        _ = spin(10, until: { done != nil && !people.loading && !pets.loading })
        _ = spin(3, until: { people.grid.rows.count == 3 })
        let ran = rec.entries(after: mark2).map(\.text).filter { $0 != "BEGIN" && $0 != "COMMIT" && !$0.hasPrefix("SELECT") }
        check(done == true && db("SELECT name FROM people ORDER BY id") == ["Ada Lovelace", "Bob", "Cyrus"] && db("SELECT name FROM pets") == ["Rexy"],
              "pending: the save keeps every change (\(db("SELECT name FROM people ORDER BY id")))")
        check(ran == order && ran.first?.contains("pets") == true, "pending: statements ran in the order shown")
        check(ws.pendingChanges.isEmpty && ws.pendingOrder.isEmpty && people.grid.rows.count == 3, "pending: after saving the list is empty and the grid reloaded")

        // Closing a tab with changes asks; without the question answered, the tab stays.
        pets.edit(row: 0, col: 1, value: "Max")
        var asked: Confirmation?
        ws.ask = { asked = $0 }
        let petsTab = ws.tabs.first { $0.title == "pets" }!.id
        ws.closeTab(petsTab)
        check(asked != nil && ws.tabs.contains { $0.id == petsTab }, "pending: closing a tab with unsaved changes asks first")
        asked?.action()
        check(!ws.tabs.contains { $0.id == petsTab } && ws.pendingChanges.isEmpty, "pending: and closes it when confirmed")
        session.close()
        setup.close()
    }

    // MARK: query tab

    /// Result chips for an index the list no longer has (the out-of-range crash), the DDL check, and the sidebar
    /// refresh after a statement that creates a table (tabs and selection left alone).
    @MainActor
    private static func queryTab(_ dir: URL, _ check: (Bool, String) -> Void) {
        let two = [ResultSet(columns: [ColumnInfo(name: "a", typeName: "int")], rows: [["1"], ["2"]]), ResultSet(affectedRows: 3)]
        check(QueryTabModel.resultLabel(two, 0) == String(format: L("Result %d: %d rows"), 1, 2)
              && QueryTabModel.resultLabel(two, 1) == String(format: L("Result %d: %d affected"), 2, 3)
              && QueryTabModel.resultLabel(two, 2) == "" && QueryTabModel.resultLabel([], 0) == "" && QueryTabModel.resultLabel(two, -1) == "",
              "query tab: a result chip for an index the new list no longer has is empty, not a crash")
        let ddl = ["CREATE TABLE t (a int)", "  drop view v", "select 1; ALTER TABLE t ADD b int", "-- note\nRENAME TABLE a TO b",
                   "comment on table t is 'x'", "/* c */ create index i on t(a)", "CREATE(x)"]
        let notDDL = ["SELECT 'create table x'", "-- drop table t\nselect 1", "/* drop table t */ select 1", "update t set a = 1",
                      "insert into t values (1)", "comment", "", "select created from t", "with x as (select 1) select * from x"]
        let wrongDDL = ddl.filter { !QueryTabModel.changesObjects($0) }, wrongOther = notDDL.filter { QueryTabModel.changesObjects($0) }
        check(wrongDDL.isEmpty && wrongOther.isEmpty, "query tab: CREATE/ALTER/DROP/RENAME/COMMENT ON are seen, not words in strings, comments or other statements (\(wrongDDL) \(wrongOther))")

        let path = newFile(dir, "querytab.sqlite")
        var cfg = ConnectionConfig()
        cfg.name = "QueryTab"; cfg.kind = .sqlite; cfg.filePath = path
        let session = DBSession(config: cfg)
        final class Flag { var on = false }
        let connected = Flag()
        Task { try? await session.connect(); connected.on = true }
        guard spin(10, until: { connected.on }), session.sql != nil else { check(false, "query tab: connect"); return }
        defer { session.close() }
        let ws = WorkspaceModel(session: session)
        ws.state = .ready
        ws.openQueryTab("CREATE TABLE niu_test_qt (id INTEGER PRIMARY KEY)")
        guard case .query(let q)? = ws.activeTab?.content else { check(false, "query tab: open"); return }
        ws.openQueryTab("SELECT 1")
        let tabs = ws.tabs.map(\.id), selectedBefore = ws.selectedTab
        q.run(all: true)
        let refreshed = spin(10) { !q.running && ws.items.contains { $0.name == "niu_test_qt" } }
        check(refreshed && q.error == nil && ws.tabs.map(\.id) == tabs && ws.selectedTab == selectedBefore,
              "query tab: after CREATE TABLE the sidebar lists the table; tabs and the selected tab stay (\(ws.items.map(\.name)))")
        let count = ws.items.count
        q.text = "SELECT 1"
        q.run(all: true)
        _ = spin(5) { !q.running }
        check(q.error == nil && ws.items.count == count, "query tab: a SELECT leaves the sidebar as it is")
    }

    // MARK: live servers

    @MainActor
    private static func live(_ kind: DBKind, _ text: String, _ check: (Bool, String) -> Void) {
        let name = kind.rawValue
        guard let u = URLComponents(string: text), let host = u.host else { check(false, "\(name): bad URL"); return }
        var c = ConnectionConfig()
        c.name = "Features \(name)"; c.kind = kind; c.host = host; c.port = u.port ?? kind.defaultPort
        c.user = u.user ?? ""; c.password = u.password ?? ""; c.database = String(u.path.dropFirst())
        let rec = QueryRecorder.shared(for: UUID())
        let d: SQLDriver = kind == .postgres ? PostgresDriver(config: c) : MySQLDriver(config: c)
        d.tap.recorder = rec
        d.tap.origin = .user
        let q = d.dialect.quoteIdent
        let t = q("niu_feat_t")
        do {
            try d.connect()
            _ = try d.execute("DROP TABLE IF EXISTS \(t)")
            _ = try d.execute("CREATE TABLE \(t) (id INT PRIMARY KEY, name VARCHAR(40) NOT NULL, \(q("Odd Name")) VARCHAR(10) UNIQUE)")
            _ = try d.execute("INSERT INTO \(t) (id, name, \(q("Odd Name"))) VALUES (1, 'a', 'x'), (2, 'b', 'y')")
        } catch { check(false, "\(name): setup (\(error))"); d.close(); return }
        defer { _ = try? d.execute("DROP TABLE IF EXISTS \(t)"); d.close() }
        func names() -> [String] { ((try? d.query("SELECT name FROM \(t) ORDER BY id").rows) ?? []).map { $0.first.flatMap { $0 } ?? "" } }

        do {
            let schema = kind == .postgres ? ((try? d.query("SELECT current_schema()").rows.first?.first) ?? nil) : nil
            let cat = try SchemaLoader.load(d, currentSchema: schema)
            let mine = cat.tables.first { $0.name == "niu_feat_t" }
            check(mine?.columns == ["id", "name", "Odd Name"] && cat.defaultSchema != nil && !cat.schemas.isEmpty,
                  "\(name): catalog has the table with its columns in order (\(mine?.columns ?? []), default \(cat.defaultSchema ?? "-"))")
            let r = SQLCompletion.suggest(text: "SELECT f. FROM niu_feat_t f", cursor: 9, catalog: cat, dialect: d.dialect)
            check(r?.items.map(\.text) == ["id", "name", q("Odd Name")], "\(name): completion from the real catalog quotes as the server does")
        } catch { check(false, "\(name): catalog (\(error))") }

        let kindTx = PendingApply.run(d, kind: kind, statements: [
            "UPDATE \(t) SET name = 'changed' WHERE id = 1",
            "UPDATE \(t) SET \(q("Odd Name")) = 'x' WHERE id = 2",   // breaks UNIQUE
        ])
        check(kindTx.failedIndex == 1 && kindTx.atomic && names() == ["a", "b"], "\(name): a failing save is rolled back (\(names()))")
        let ok = PendingApply.run(d, kind: kind, statements: ["UPDATE \(t) SET name = 'one' WHERE id = 1", "DELETE FROM \(t) WHERE id = 2",
                                                              "INSERT INTO \(t) (id, name) VALUES (3, 'three')"])
        check(ok.ok && ok.affected == [1, 1, 1] && names() == ["one", "three"], "\(name): a save keeps every change, rows affected each (\(ok.affected))")
        let mark = rec.entries(after: 0).last?.id ?? 0
        let user = kind == .postgres ? "ALTER USER niu_no_such_user PASSWORD 'hunter2-live'"
                                     : "ALTER USER 'niu_no_such_user'@'%' IDENTIFIED BY 'hunter2-live'"
        _ = try? d.execute(user)
        let e = rec.entries(after: mark).first
        check(e?.ok == false && e?.text.contains("hunter2") == false && e?.error?.contains("hunter2") == false && e?.text.contains(SecretMask.placeholder) == true,
              "\(name): a password statement is logged masked, with the server's error (\(e?.error.map { QueryRecorder.oneLine($0) } ?? "-"))")
        check(e?.database.isEmpty == false, "\(name): the log has the database in use (\(e?.database ?? "-"))")
    }
}
