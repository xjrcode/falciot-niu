import AppKit

/// Global SQL without servers: the parser (blocks, aliases, each source's quoting), the aliases, how values are
/// kept in the local database, MongoDB documents as rows, the local database (load, final statement, spill to disk),
/// and the MongoDB read-only guard. Demo names only.
enum SelfTestGlobalSQL {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        parser(check)
        aliases(check)
        values(check)
        mongoRows(check)
        store(check)
        columns(check)
        thanks(check)
        endToEnd(check)
    }

    /// The thank-you note's cadence, and the settings it reads.
    private static func thanks(_ check: (Bool, String) -> Void) {
        let shown = (1...35).filter { GlobalSQLThanks.due(runs: $0, donateClicked: false) }
        check(shown == [10, 20, 30], "globalsql thanks: every 10th run until Make a Donation (\(shown))")
        check(!(0...40).contains { GlobalSQLThanks.due(runs: $0, donateClicked: true) }, "globalsql thanks: never after Make a Donation")
        let old = try? JSONDecoder().decode(GlobalSQLSettings.self, from: Data(#"{"runs": 4, "thanksShown": true}"#.utf8))
        check(old?.runs == 4 && old?.donateClicked == false, "globalsql thanks: an earlier version's note seen once is not a click")
        var g = GlobalSQLSettings(); g.donateClicked = true
        let back = (try? JSONEncoder().encode(g)).flatMap { try? JSONDecoder().decode(GlobalSQLSettings.self, from: $0) }
        check(back?.donateClicked == true, "globalsql thanks: the click is kept in the settings")
    }

    private static func columns(_ check: (Bool, String) -> Void) {
        var cat = SchemaCatalog()
        cat.tables = [SchemaCatalog.Table(schema: "public", name: "orders", isView: false, columns: ["id", "customer_id", "total"]),
                      SchemaCatalog.Table(schema: "public", name: "customers", isView: false, columns: ["id", "name"])]
        let g = GlobalSQLColumns.guess
        check(g("SELECT id, o.total AS amount, COUNT(*) n, \"Ship To\" FROM orders o", cat) == ["id", "amount", "n", "Ship To"], "globalsql: columns named by the select list (\(g("SELECT id, o.total AS amount, COUNT(*) n, \"Ship To\" FROM orders o", cat)))")
        check(g("select * from public.orders", cat) == ["id", "customer_id", "total"], "globalsql: * takes the table's columns")
        var my = SchemaCatalog()
        my.defaultSchema = "shop"
        my.tables = [SchemaCatalog.Table(schema: "shop", name: "variants", isView: false, columns: ["id", "sku", "ean"])]
        check(g("select *\nfrom variants", my) == ["id", "sku", "ean"], "globalsql: * on a MySQL catalog, lowercase, over two lines")
        check(g("SELECT c.*, o.total FROM customers c JOIN orders o ON o.customer_id = c.id", cat) == ["id", "name", "total"], "globalsql: t.* takes that table's columns")
        check(g("SELECT DISTINCT `name`, (SELECT 1 FROM x) AS one, a + b FROM customers", cat) == ["name", "one"], "globalsql: an expression without alias is left out")
    }

    /// The model as the tab drives it: two SQLite files, Run, the final SELECT joining them.
    @MainActor
    private static func endToEnd(_ check: (Bool, String) -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("niu-gsql-e2e-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func make(_ name: String, _ sql: String) -> DBSession? {
            let path = dir.appendingPathComponent(name + ".sqlite").path
            FileManager.default.createFile(atPath: path, contents: nil)
            let d = SQLiteDriver(path: path)
            do { try d.connect(); _ = try d.send(sql) } catch { print("e2e \(name): \(error)"); return nil }
            d.close()
            var c = ConnectionConfig()
            c.name = name; c.kind = .sqlite; c.filePath = path
            let s = DBSession(config: c)
            let ok: Bool? = SelfTestBackup.wait(30) { do { try await s.connect(); return true } catch { print("e2e connect \(name): \(error)"); return false } }
            return ok == true ? s : nil
        }
        guard let shop = make("shop", "CREATE TABLE orders(id INTEGER PRIMARY KEY, customer_code TEXT, total NUMERIC); INSERT INTO orders VALUES (1,'C-1',10.5),(2,'C-2',7),(3,'C-1',2.25);"),
              let crm = make("crm", "CREATE TABLE customers(code TEXT, name TEXT); INSERT INTO customers VALUES ('C-1','Ada'),('C-2','Bo');") else {
            check(false, "globalsql e2e: the demo databases"); return
        }
        defer { shop.close(); crm.close() }
        let sources = [
            GlobalSQLSource(alias: "shop", connectionName: "shop", database: "", kind: .sqlite, tag: .local, session: shop, catalog: .empty),
            GlobalSQLSource(alias: "crm", connectionName: "crm", database: "", kind: .sqlite, tag: .local, session: crm, catalog: .empty),
        ]
        let m = GlobalSQLModel(sources: { sources }, store: ConnectionStore())
        defer { m.close() }
        m.text = "WITH o AT @shop AS (SELECT customer_code, total FROM orders),\n c AT @crm AS (SELECT code, name FROM customers)\nSELECT c.name, SUM(o.total) AS t FROM o JOIN c ON c.code = o.customer_code GROUP BY c.name ORDER BY c.name"
        m.run()
        let done = SelfTestForeignKeys.spin(30, until: { !m.running })
        check(done, "globalsql e2e: the run ends")
        check(m.error == nil, "globalsql e2e: no error (\(m.error ?? ""))")
        check(m.result?.rows.map { $0.compactMap { $0 } } == [["Ada", "12.75"], ["Bo", "7"]], "globalsql e2e: the join's rows (\(String(describing: m.result?.rows)))")
        let t = m.totals
        check(t.rows == 5 && t.bytes > 0, "globalsql e2e: the totals count the rows and bytes read (\(t))")
        check(m.finalState.map { if case .done(2, _) = $0 { return true }; return false } ?? false, "globalsql e2e: the final statement is done")
        m.text = m.text.replacingOccurrences(of: "ORDER BY c.name", with: "ORDER BY c.name DESC")
        m.run()
        _ = SelfTestForeignKeys.spin(10, until: { !m.running })
        let reused = m.blocks.allSatisfy { if case .reused = $0.state { return true }; return false }
        check(m.error == nil && reused && m.result?.rows.first?.first == "Bo", "globalsql e2e: a second Run reuses the rows read (\(m.error ?? ""))")
        // The Row panel has the result; a click on a column title sorts by it through the final statement.
        check(m.rows?.grid.rows.count == 2, "globalsql e2e: the Row panel's model holds the result")
        m.sort(column: 1, ascending: true)
        _ = SelfTestForeignKeys.spin(10, until: { !m.running })
        check(m.note == nil && m.result?.rows.first?.first == "Bo" && m.rows?.grid.sorted == GridSort(column: 1, ascending: true),
              "globalsql e2e: sorting by a column rewrites the final ORDER BY and runs (\(m.note ?? m.text))")
        let reusedAgain = m.blocks.allSatisfy { if case .reused = $0.state { return true }; return false }
        check(reusedAgain, "globalsql e2e: sorting does not read the blocks again")
        // Completion in the final statement: the blocks' columns, as read.
        let typed = m.text + "\nWHERE c."
        let items = m.complete(typed, (typed as NSString).length)?.items.map(\.text) ?? []
        check(items.contains("name") && items.contains("code"), "globalsql e2e: the final statement completes a block's columns (\(items))")
        // The SQL tab's completion too: a two-letter column typed in full comes first, before longer ones with it.
        var cat = SchemaCatalog()
        cat.tables.append(SchemaCatalog.Table(schema: nil, name: "lines", isView: false, columns: ["ref_no", "qty", "no", "batch_no"]))
        let plain = "SELECT * FROM lines l WHERE l.no"
        let plainItems = SQLCompletion.suggest(text: plain, cursor: (plain as NSString).length, catalog: cat, dialect: .postgres)?.items.map(\.text) ?? []
        check(plainItems == ["no", "ref_no", "batch_no"], "completion: a column typed in full is offered first (\(plainItems))")
        // The editor: choosing a column after `x.` closes the list, also when other columns contain the word chosen;
        // typing on reopens it.
        do {
            let window = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 600, height: 200), styleMask: [.borderless], backing: .buffered, defer: true)
            window.isReleasedWhenClosed = false
            let tv = CompletingTextView(frame: NSRect(x: 0, y: 0, width: 600, height: 200))
            window.contentView = tv
            window.makeFirstResponder(tv)
            defer { tv.close(); window.close() }
            tv.completer = { m.complete($0, $1) }
            tv.string = "WITH o AT @shop AS (SELECT customer_code, total FROM orders), x AS (SELECT 1 AS no, 2 AS ref_no, 3 AS batch_no)\nSELECT * FROM o JOIN x ON o.total = "
            tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
            func type(_ t: String) { for ch in t { tv.insertText(String(ch), replacementRange: tv.selectedRange()) } }
            type("x.")
            let offered = tv.listItems.map(\.text)
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                        characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) { tv.keyDown(with: e) }
            _ = SelfTestForeignKeys.spin(0.3, until: { false })
            check(offered.first == "no" && tv.string.hasSuffix("= x.no") && !tv.listOpen,
                  "globalsql editor: choosing a column closes the list (\(offered) \(tv.string.suffix(8)) open: \(tv.listOpen))")
            tv.string = String(tv.string.dropLast(2))
            tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
            type("r")
            check(tv.listItems.map(\.text).contains("ref_no"), "globalsql editor: typing after a choice opens the list again")
            // Two letters typed that name a column, among longer ones that contain them: the column is offered first, and
            // Return takes it and closes the list (not a longer one).
            tv.string = String(tv.string.dropLast(1))
            tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
            type("no")
            let twoLetters = tv.listItems.map(\.text)
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                        characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36) { tv.keyDown(with: e) }
            check(twoLetters.first == "no" && tv.string.hasSuffix("= x.no") && !tv.listOpen,
                  "globalsql editor: a two-letter column typed in full is offered first and Return keeps it (\(twoLetters) \(tv.string.suffix(8).debugDescription) open: \(tv.listOpen))")
        }
        // A block that reads `*`: after it is read, its real columns (not taken for a CTE with no known columns).
        m.text = "WITH o AT @shop AS (SELECT * FROM orders)\nSELECT * FROM o"
        m.run()
        _ = SelfTestForeignKeys.spin(10, until: { !m.running })
        let star = m.text + " WHERE o."
        let starItems = m.complete(star, (star as NSString).length)?.items.map(\.text) ?? []
        check(starItems.contains("customer_code") && starItems.contains("total"), "globalsql e2e: the final statement completes a SELECT * block (\(starItems))")
        // A run that fails on a block ends at once, with the block named.
        m.text = "WITH o AT @shop AS (SELECT nope FROM orders), c AT @crm AS (SELECT code FROM customers) SELECT * FROM o"
        m.run()
        _ = SelfTestForeignKeys.spin(10, until: { !m.running })
        check(m.error?.contains("o (@shop") == true, "globalsql e2e: a failing block is named (\(m.error ?? "no error"))")
    }

    private static func rules(_ map: [String: GlobalSQLParser.Rules]) -> (String) -> GlobalSQLParser.Rules? {
        { map[$0.lowercased()] }
    }

    private static func parser(_ check: (Bool, String) -> Void) {
        let r = rules(["shop": .sql(.mysql), "erp": .sql(.postgres), "logs": .mongo, "crm": .sql(.sqlserver)])
        let text = """
        -- monthly totals
        WITH clients AT @shop AS (
          SELECT id, `name` FROM customers WHERE note <> 'a ) b' # not ) closed
        ),
        orders @erp AS (SELECT customer_id, total, $$ ) $$ AS x FROM orders /* ) */),
        events AT @logs AS ( db.events.find({ kind: "a)b" }) // )
        ),
        totals (cid, total) AS MATERIALIZED (SELECT customer_id, SUM(total) FROM orders GROUP BY customer_id)
        SELECT c.name, t.total FROM clients c JOIN totals t ON t.cid = c.id;
        """
        do {
            let q = try GlobalSQLParser.parse(text, rules: r)
            check(q.blocks.map(\.name) == ["clients", "orders", "events", "totals"], "globalsql: four blocks in order")
            check(q.blocks.map(\.alias) == ["shop", "erp", "logs", nil], "globalsql: AT @alias, bare @alias and a local block")
            check(q.blocks[0].body.contains("'a ) b'") && q.blocks[0].body.contains("# not ) closed"),
                  "globalsql: a MySQL body keeps ) inside a string and a # comment")
            check(q.blocks[1].body.contains("$$ ) $$") && q.blocks[1].body.contains("/* ) */"),
                  "globalsql: a PostgreSQL body keeps ) inside $$ and /* */")
            check(q.blocks[2].body.contains("\"a)b\"") && q.blocks[2].body.contains("// )"),
                  "globalsql: a MongoDB body keeps ) inside a string and a // comment")
            check(q.blocks[3].columns == ["cid", "total"], "globalsql: a block's column list")
            check(q.final == "SELECT c.name, t.total FROM clients c JOIN totals t ON t.cid = c.id", "globalsql: the final statement without its ;")
            check(q.localSQL.hasPrefix("WITH totals (cid, total) AS MATERIALIZED (") && q.localSQL.hasSuffix(q.final),
                  "globalsql: the local SQL keeps only the local block")
            let ns = text as NSString
            check(ns.substring(with: NSRange(location: q.blocks[1].bodyStart, length: q.blocks[1].body.utf16.count)) == q.blocks[1].body,
                  "globalsql: a body's offset points at it in the text")
        } catch {
            check(false, "globalsql: the sample parses (\(error.localizedDescription))")
        }
        let brackets = "WITH a AT @crm AS (SELECT [x)y] FROM t WHERE n = 'it''s )'), b AT @shop AS (SELECT 1) SELECT * FROM a, b"
        check((try? GlobalSQLParser.parse(brackets, rules: r))?.blocks.first?.body == "SELECT [x)y] FROM t WHERE n = 'it''s )'",
              "globalsql: a SQL Server body keeps ) inside [..] and doubled quotes")
        func fails(_ t: String, _ what: String) {
            do { _ = try GlobalSQLParser.parse(t, rules: r); check(false, what) } catch { check(error is GlobalSQLError, what) }
        }
        fails("WITH a AS (SELECT 1) SELECT * FROM a", "globalsql: a WITH without any @alias is refused")
        fails("SELECT 1", "globalsql: text without WITH is refused")
        fails("WITH a AT @shop AS (SELECT 'x) SELECT 1", "globalsql: an open string in a block is refused")
        fails("WITH a AT @shop AS (SELECT 1), A AT @erp AS (SELECT 2) SELECT 1", "globalsql: two blocks with one name are refused")
        fails("WITH a AT @shop AS (SELECT 1) SELECT 1; SELECT 2", "globalsql: two final statements are refused")
        fails("WITH a AT @shop AS (SELECT 1)", "globalsql: a missing final SELECT is refused")
        fails("WITH a AT shop AS (SELECT 1) SELECT 1", "globalsql: AT without @ is refused")
        fails("WITH a AT @shop AS (   ) SELECT 1", "globalsql: an empty source block is refused")
        check(GlobalSQLParser.line(of: 32, in: "WITH a AT @shop AS (SELECT 1)\n\nX") == 3, "globalsql: an offset's line")
        let comp = GlobalSQLParser.plainForCompletion("WITH a AT @shop AS (SELECT 1), b @erp AS (SELECT 2) SELECT")
        check(comp == "WITH a          AS (SELECT 1), b      AS (SELECT 2) SELECT", "globalsql: completion reads the WITH without its aliases")
        let typing = "WITH a AT @erp AS (SELECT * FROM ord"
        if let (body, start, alias) = GlobalSQLModel.block(at: typing.utf16.count, in: typing, rules: r) {
            check(body == "SELECT * FROM ord" && start == 19 && alias == "erp", "globalsql: the block being typed is found for completion")
        } else {
            check(false, "globalsql: the block being typed is found for completion")
        }
        check(GlobalSQLModel.block(at: 3, in: typing, rules: r) == nil, "globalsql: outside a block completion is SQLite's")
    }

    private static func aliases(_ check: (Bool, String) -> Void) {
        check(GlobalSQLAlias.slug("Tienda Online (prod)") == "tienda_online_prod", "globalsql: an alias from a connection's name")
        check(GlobalSQLAlias.slug("Cafè Àvila") == "cafe_avila", "globalsql: an alias without accents")
        check(GlobalSQLAlias.slug("2024 data") == "db_2024_data" && GlobalSQLAlias.slug("—") == "db",
              "globalsql: an alias never starts with a digit and is never empty")
        let made = GlobalSQLAlias.make([("Shop", "shop", false), ("Warehouse", "stock", true), ("Warehouse", "orders", true), ("Shop", "shop", false)])
        check(made == ["shop", "warehouse_stock", "warehouse_orders", "shop_2"], "globalsql: aliases per database, with _2 for a repeated one")
    }

    private static func values(_ check: (Bool, String) -> Void) {
        typealias V = GlobalSQLValues
        check(V.declared(.decimal) == "ANY" && V.declared(.boolean) == "ANY" && V.declared(.text) == "TEXT" && V.declared(.timestamp) == "TEXT",
              "globalsql: numbers in ANY columns, the rest in TEXT")
        check(V.local("12345678901234567890.123", .decimal) == .text("12345678901234567890.123"), "globalsql: a long decimal keeps its digits")
        check(V.local("12.50", .decimal) == .real(12.5) && V.local("42", .decimal) == .integer(42), "globalsql: a short decimal is a number")
        check(V.local("18446744073709551615", .integer) == .text("18446744073709551615"), "globalsql: an unsigned 64-bit number keeps its digits")
        check(V.local("007", .text) == .text("007"), "globalsql: text that looks like a number stays text")
        check(V.local("t", .boolean) == .integer(1) && V.local("false", .boolean) == .integer(0), "globalsql: booleans are 1 and 0")
        check(V.local(nil, .integer) == .null, "globalsql: NULL stays NULL")
        check(V.local("2026-01-02 03:04:05+01", .timestamp) == .text("2026-01-02 03:04:05+01:00"), "globalsql: a +HH offset becomes +HH:00")
        check(V.local("2026-01-02 03:04:05", .timestamp) == .text("2026-01-02 03:04:05"), "globalsql: a time without offset is unchanged")
    }

    private static func mongoRows(_ check: (Bool, String) -> Void) {
        let docs = [
            BSONDocument([("_id", .int32(1)), ("name", .string("Ana")), ("score", .double(9.5))]),
            BSONDocument([("_id", .int32(2)), ("name", .null), ("city", .string("Vic"))]),
        ]
        if let r = try? GlobalSQLReader.flat(.documents(docs), limit: 10) {
            check(r.columns.map(\.name) == ["_id", "name", "score", "city"], "globalsql: MongoDB fields become columns in the order met")
            check(r.columns.map(\.type) == [.integer, .text, .float, .text], "globalsql: a MongoDB column's type from its first value")
            check(r.rows[1][1] == nil && r.rows[1][2] == nil && r.rows[1][3] == "Vic", "globalsql: missing and null fields are NULL")
        } else {
            check(false, "globalsql: flat MongoDB documents become rows")
        }
        let nested = [BSONDocument([("_id", .int32(1)), ("address", .document(BSONDocument([("city", .string("Vic"))])))])]
        do { _ = try GlobalSQLReader.flat(.documents(nested), limit: 10); check(false, "globalsql: a nested document is refused") }
        catch { check(error.localizedDescription.contains("address"), "globalsql: a nested document is refused, naming its field") }
        let array = [BSONDocument([("tags", .array([.string("a")]))])]
        do { _ = try GlobalSQLReader.flat(.documents(array), limit: 10); check(false, "globalsql: an array is refused") }
        catch { check(error.localizedDescription.contains("tags"), "globalsql: an array is refused, naming its field") }
        do { _ = try GlobalSQLReader.flat(.documents(docs), limit: 1); check(false, "globalsql: the row limit stops a MongoDB block") }
        catch { check(error is GlobalSQLReader.LimitExceeded, "globalsql: the row limit stops a MongoDB block") }
    }

    @MainActor
    private static func store(_ check: (Bool, String) -> Void) {
        do {
            let s = try GlobalSQLStore()
            let cols: [(name: String, type: SQLTypeClass)] = [("id", .integer), ("amount", .decimal), ("code", .text), ("paid", .boolean)]
            try s.runNow { d in
                try GlobalSQLStore.load(d, table: "orders", columns: cols,
                                        rows: [["1", "12345678901234567890.123", "007", "t"], ["2", "10.25", "010", "f"], ["3", nil, nil, nil]],
                                        cancelled: { false })
            }
            let r = try s.runNow { d in try d.send("SELECT id, amount, code, paid, typeof(amount) FROM orders ORDER BY id") }.last
            check(r?.rows.first == ["1", "12345678901234567890.123", "007", "1", "text"], "globalsql: the local table keeps long decimals and leading zeros")
            check(r?.rows[1][1] == "10.25" && r?.rows[1][4] == "real", "globalsql: a short decimal is a real in the local table")
            let sum = try s.runNow { d in try d.send("SELECT SUM(paid), COUNT(*) FROM orders") }.last
            check(sum?.rows.first == ["1", "3"], "globalsql: booleans add up in the final SELECT")
            try s.runNow { d in try GlobalSQLStore.load(d, table: "orders", columns: [("x", .text)], rows: [["a"]], cancelled: { false }) }
            let again = try s.runNow { d in try d.send("SELECT * FROM orders") }.last
            check(again?.columns.map(\.name) == ["x"] && again?.rows.count == 1, "globalsql: reading a block again replaces its table")
            do {
                try s.runNow { d in try GlobalSQLStore.load(d, table: "t", columns: [("a", .text)], rows: [["1"]], cancelled: { true }) }
                check(false, "globalsql: a cancelled load stops")
            } catch { check(error is CancellationError, "globalsql: a cancelled load stops") }
            s.close()

            let big = try GlobalSQLStore(spillBytes: 1)
            try big.runNow { d in
                try GlobalSQLStore.load(d, table: "t", columns: [("a", .integer)], rows: (1...500).map { [String($0)] }, cancelled: { false })
            }
            try big.runNow { _ in try big.spillIfLarge() }
            let url = big.fileURL
            check(url.map { FileManager.default.fileExists(atPath: $0.path) } ?? false, "globalsql: a large local database moves to a file")
            let perms = url.flatMap { (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.posixPermissions] as? Int }
            check(perms == 0o600, "globalsql: the file is the owner's only")
            let n = try big.runNow { d in try d.send("SELECT COUNT(*) FROM t") }.last?.rows.first?.first ?? nil
            check(n == "500", "globalsql: the rows are there after the move")
            big.close()
            _ = big.isOnDisk   // waits for close on the store's queue
            check(url.map { !FileManager.default.fileExists(atPath: $0.path) } ?? false, "globalsql: closing removes the file")
        } catch {
            check(false, "globalsql: the local database (\(error.localizedDescription))")
        }
        check(MongoShell.readOnlyRefusal.contains("find()"), "globalsql: the MongoDB read-only refusal names what may run")
    }
}
