import AppKit
import SwiftUI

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
        statements(check)
        selection(check)
        format(check)
        globalTabs(check)
        apiExample(check)
        origins(check)
        colours(check)
        totals(check)
        endToEnd(check)
        SelfTestGlobalSQLLinks.run(check)
        SelfTestGlobalSQLJoins.run(check)
    }

    /// Which blocks each result column comes from (`GlobalSQLOrigins`): plain columns, expressions, local blocks,
    /// subqueries and unions, on tables loaded as a run loads them.
    private static func origins(_ check: (Bool, String) -> Void) {
        let head = "WITH customers AT @shop AS (SELECT 1), billing AT @erp AS (SELECT 1), web AT @store AS (SELECT 1)"
        func of(_ rest: String) -> [String] {
            do {
                let s = try GlobalSQLStore()
                defer { s.close() }
                let q = try GlobalSQLParser.parse(head + rest, rules: { _ in .sql(.sqlite) })
                return try s.runNow { d in
                    try GlobalSQLStore.load(d, table: "customers", columns: [("id", .integer), ("name", .text), ("country", .text)], rows: [["1", "Ada", "ES"]], cancelled: { false })
                    try GlobalSQLStore.load(d, table: "billing", columns: [("customer_id", .integer), ("total", .decimal)], rows: [["1", "10.5"]], cancelled: { false })
                    try GlobalSQLStore.load(d, table: "web", columns: [("name", .text), ("customer.email", .text), ("customer_id", .integer)], rows: [["#1", "a@example.com", "1"]], cancelled: { false })
                    _ = try d.send(q.localSQL)
                    let found = GlobalSQLOrigins.of(q.final, query: q, driver: d).map { $0.sorted().joined(separator: "+") }
                    // Nothing is left watching the statements that come next.
                    _ = try d.send("SELECT COUNT(*) FROM customers")
                    return found
                }
            } catch { return ["error: \(error.localizedDescription)"] }
        }
        func expect(_ sql: String, _ want: [String], _ what: String) {
            let got = of(sql)
            check(got == want, "globalsql origins: \(what) (\(got))")
        }
        expect(" SELECT c.name AS who, b.total, w.\"customer.email\" FROM customers c JOIN billing b ON b.customer_id = c.id LEFT JOIN web w ON w.customer_id = c.id",
               ["customers", "billing", "web"], "plain columns, under another name or quoted")
        expect(" SELECT c.name, SUM(b.total) AS spent, COUNT(w.name) AS orders, COUNT(*) AS n FROM customers c JOIN billing b ON b.customer_id = c.id LEFT JOIN web w ON w.customer_id = c.id GROUP BY c.name ORDER BY 2",
               ["customers", "billing", "web", ""], "aggregates, and none for a row count")
        expect(" SELECT b.customer_id + 0 AS k, c.name || ' ' || w.name AS both, 1 AS one FROM customers c JOIN billing b ON b.customer_id = c.id JOIN web w ON w.customer_id = b.customer_id",
               ["billing", "customers+web", ""], "an expression on a column the join reads too, one on two sources, a constant")
        expect(", totals AS (SELECT customer_id, SUM(total) AS spent FROM billing GROUP BY customer_id) SELECT c.name, t.spent, round(t.spent) AS r FROM customers c JOIN totals t ON t.customer_id = c.id",
               ["customers", "billing", "billing"], "through a local block's own expression")
        expect(", totals (k, s) AS (SELECT customer_id, SUM(total) FROM billing GROUP BY 1) SELECT s, c.* FROM customers c JOIN totals ON k = c.id",
               ["billing", "customers", "customers", "customers"], "a local block with column names, and a star")
        expect(" SELECT x.n, x.t FROM (SELECT c.name AS n, MAX(b.total) AS t FROM customers c JOIN billing b ON b.customer_id = c.id GROUP BY c.name) x",
               ["customers", "billing"], "through a subquery")
        expect(" SELECT name FROM customers UNION ALL SELECT name FROM web", ["customers+web"], "a union reads both sides")
        expect(" SELECT upper(name) -- from billing, no\n, 'web, name' AS s FROM customers WHERE country = 'ES' LIMIT 5", ["customers", ""], "comments and strings name nothing")
        expect(" SELECT (SELECT SUM(total) FROM billing b WHERE b.customer_id = c.id) AS t FROM customers c", ["billing+customers"], "a subquery in the list")
    }

    /// The sources' colours: given out apart from each other, kept, tolerant of an unknown one, and readable.
    private static func colours(_ check: (Bool, String) -> Void) {
        let ids = SourceColour.palette.map(\.id)
        let first = SourceColour.given(["a", "b", "c"], kept: [:])
        check([first["a"], first["b"], first["c"]] == [ids[0], ids[1], ids[2]], "globalsql colours: the first query's sources take the palette in order")
        let next = SourceColour.given(["c", "d"], kept: first)
        check(next["c"] == ids[2] && next["d"] == ids[3], "globalsql colours: a known source keeps its own, a new one takes one not used")
        let chosen = SourceColour.given(["e", "f"], kept: ["e": "#12AB9F", "f": "nothing we know"])
        check(chosen["e"] == "#12AB9F" && SourceColour(chosen["f"] ?? "") != nil, "globalsql colours: a chosen one stays, an unknown one is replaced")
        let many = (0..<20).map { "s\($0)" }, all = SourceColour.given(many, kept: [:])
        check(many.allSatisfy { SourceColour(all[$0] ?? "") != nil } && Set(many.prefix(ids.count).compactMap { all[$0] }).count == ids.count,
              "globalsql colours: more sources than colours repeat only once all are used")
        for c in SourceColour.palette {
            let light = SourceColour.contrast(c.light, 0xFFFFFF), dark = SourceColour.contrast(c.dark, 0x1E1E1E)
            check(light >= 4.5 && dark >= 4.5, String(format: "globalsql colours: %@ reads as text (%.1f light, %.1f dark)", c.id, light, dark))
        }
        check(SourceColour.contrast(SourceColour.readable(0xFFF04A, on: 0xFFFFFF, towards: 0), 0xFFFFFF) >= 4.5, "globalsql colours: a pale chosen colour is darkened for text")
        check(SourceColour("#12ab9f") != nil && SourceColour("#12AB9") == nil && SourceColour("mauve-ish") == nil, "globalsql colours: a hex value is one, other text is not")
        var s = GlobalSQLSettings()
        s.colours = first
        let back = (try? JSONEncoder().encode(s)).flatMap { try? JSONDecoder().decode(GlobalSQLSettings.self, from: $0) }
        check(back?.colours == first && (try? JSONDecoder().decode(GlobalSQLSettings.self, from: Data(#"{"runs":3,"colours":7}"#.utf8)))?.runs == 3,
              "globalsql colours: kept in the settings; a damaged list costs nothing else")
    }

    /// The first query's block on an API names a table and columns the API has (`GlobalSQLModel.apiExample`).
    @MainActor
    private static func apiExample(_ check: (Bool, String) -> Void) {
        var custom = SchemaCatalog()
        custom.appendTable(SchemaCatalog.Table(schema: nil, name: "Customers", isView: false, columns: ["@odata.etag", "id", "customerNo", "customerName", "city"]))
        custom.appendTable(SchemaCatalog.Table(schema: nil, name: "salesOrders", isView: false, columns: ["id", "number"]))
        check(GlobalSQLModel.apiExample(.businesscentral, custom) == "GET Customers?$select=id,customerNo,customerName",
              "global sql: a Business Central example takes a table's own first columns (\(GlobalSQLModel.apiExample(.businesscentral, custom)))")
        var standard = SchemaCatalog()
        standard.appendTable(SchemaCatalog.Table(schema: nil, name: "accounts", isView: false, columns: ["id", "number", "displayName"]))
        standard.appendTable(SchemaCatalog.Table(schema: nil, name: "customers", isView: false, columns: ["id", "number", "displayName", "type"]))
        check(GlobalSQLModel.apiExample(.businesscentral, standard) == "GET customers?$select=number,displayName",
              "global sql: a Business Central example prefers customers, by number and name")
        var other = SchemaCatalog()
        other.appendTable(SchemaCatalog.Table(schema: nil, name: "People", isView: false, columns: []))
        other.appendTable(SchemaCatalog.Table(schema: nil, name: "Airports", isView: false, columns: ["IcaoCode", "Name"]))
        check(GlobalSQLModel.apiExample(.odata, other) == "GET Airports?$select=Name"
              && GlobalSQLModel.apiExample(.openapi, other) == "GET Airports"
              && GlobalSQLModel.apiExample(.businesscentral, SchemaCatalog()) == "GET customers",
              "global sql: an API example without customers takes a table with columns; OpenAPI without $select; none known: GET customers")
    }

    /// Several statements: each `;` ends one, the statements after a WITH share its blocks, a new WITH with sources
    /// starts a new group, a WITH of SQLite's own is a final statement, and the cursor picks one as the SQL editor does.
    private static func statements(_ check: (Bool, String) -> Void) {
        let r = rules(["shop": .sql(.mysql), "erp": .sql(.postgres)])
        let text = """
        WITH a AT @shop AS (SELECT ';' AS s # ; here
        ), b AT @erp AS (SELECT 2 AS n)
        SELECT * FROM a;
        SELECT * FROM b;
        -- another try
        WITH c AT @shop AS (SELECT 3 AS n) SELECT * FROM c;
        WITH x AS (SELECT 1 AS k) SELECT * FROM x, c
        """
        let sc = GlobalSQLParser.script(text, rules: r)
        check(sc.error == nil && sc.statements.map(\.final) == ["SELECT * FROM a", "SELECT * FROM b", "SELECT * FROM c", "WITH x AS (SELECT 1 AS k) SELECT * FROM x, c"],
              "globalsql statements: each ; ends one (\(sc.statements.map(\.final)) \(sc.error?.message ?? ""))")
        guard sc.statements.count == 4 else { return }
        let (s1, s2, s3, s4) = (sc.statements[0], sc.statements[1], sc.statements[2], sc.statements[3])
        check(s1.blocks[0].body.contains("';'") && s1.blocks[0].body.contains("# ; here"), "globalsql statements: a ; inside a block's string or comment ends nothing")
        check(s1.holdsBlocks && !s2.holdsBlocks && s2.withStart == s1.withStart && s2.blocks.map(\.name) == ["a", "b"],
              "globalsql statements: a final statement after the first shares the WITH's blocks")
        check(s3.holdsBlocks && s3.blocks.map(\.name) == ["c"] && s4.blocks.map(\.name) == ["c"] && !s4.holdsBlocks,
              "globalsql statements: a WITH with a source starts a group; a WITH of SQLite's own is a final statement of it")
        let ns = text as NSString
        let inB = ns.range(of: "FROM b").location
        check(sc.statement(at: inB)?.final == "SELECT * FROM b", "globalsql statements: the cursor in a statement picks it")
        check(sc.statement(at: ns.range(of: "SELECT 2").location)?.final == "SELECT * FROM a", "globalsql statements: the cursor in the blocks picks the WITH's first statement")
        check(sc.statement(at: s1.end + 1)?.final == "SELECT * FROM a", "globalsql statements: just after a ; is still that statement")
        check(sc.statement(at: ns.length)?.final == s4.final, "globalsql statements: past the end, the last")
        check((try? GlobalSQLParser.parse(text, cursor: inB, rules: r))?.final == "SELECT * FROM b", "globalsql statements: parse at a cursor")
        // A broken WITH below: the statements above still run, the one at the cursor says why.
        let broken = "WITH a AT @shop AS (SELECT 1) SELECT * FROM a;\nWITH z AT @shop AS (SELECT 'open"
        let bs = GlobalSQLParser.script(broken, rules: r)
        check(bs.statements.count == 1 && bs.error != nil && bs.statement(at: (broken as NSString).length) == nil,
              "globalsql statements: the statements before a broken WITH are kept")
        check(GlobalSQLParser.localStatements("SELECT 1; SELECT ';' ;\n -- x\n SELECT 3") == ["SELECT 1", "SELECT ';'", "SELECT 3"],
              "globalsql statements: final statements split at their ;")
    }

    /// What Run runs: the statement under the cursor, a selected WITH, or selected final statements with the blocks of
    /// the WITH above; and clear errors for what cannot run on its own.
    private static func selection(_ check: (Bool, String) -> Void) {
        let r = rules(["shop": .sql(.mysql), "erp": .sql(.postgres)])
        let text = "WITH a AT @shop AS (SELECT 1 AS n), b AT @erp AS (SELECT 2 AS n)\nSELECT * FROM a;\nSELECT * FROM b;\nWITH c AT @shop AS (SELECT 3 AS n) SELECT * FROM c;\nSELECT n FROM c"
        let ns = text as NSString
        func target(_ sel: NSRange?, cursor: Int? = nil) -> Result<GlobalSQLRunTarget?, GlobalSQLError> {
            do { return .success(try GlobalSQLParser.target(text, selection: sel, cursor: cursor, rules: r)) }
            catch let e as GlobalSQLError { return .failure(e) } catch { return .failure(GlobalSQLError(message: "\(error)")) }
        }
        if case .success(let t?) = target(nil, cursor: ns.range(of: "FROM b").location) {
            check(t.finals == ["SELECT * FROM b"] && t.query.sources.map(\.name) == ["a", "b"], "globalsql run: the statement under the cursor, with its WITH's blocks")
            check(t.history.hasPrefix("WITH a AT @shop") && t.history.hasSuffix("SELECT * FROM b"), "globalsql run: the history keeps the WITH and the statement (\(t.history))")
        } else { check(false, "globalsql run: the statement under the cursor") }
        if case .success(let t?) = target(ns.range(of: "SELECT * FROM b")) {
            check(t.finals == ["SELECT * FROM b"] && t.query.sources.map(\.name) == ["a", "b"], "globalsql run: a selected final statement uses the blocks of the WITH above")
        } else { check(false, "globalsql run: a selected final statement") }
        if case .success(let t?) = target(ns.range(of: "SELECT * FROM a;\nSELECT * FROM b;")) {
            check(t.finals == ["SELECT * FROM a", "SELECT * FROM b"] && t.localSQL == "SELECT * FROM a;\nSELECT * FROM b",
                  "globalsql run: two selected final statements both run")
        } else { check(false, "globalsql run: two selected final statements") }
        if case .success(let t?) = target(ns.range(of: "SELECT n FROM c")) {
            check(t.query.sources.map(\.name) == ["c"], "globalsql run: the WITH above is the nearest one")
        } else { check(false, "globalsql run: the nearest WITH above") }
        let second = ns.range(of: "WITH c AT @shop AS (SELECT 3 AS n) SELECT * FROM c;\nSELECT n FROM c")
        if case .success(let t?) = target(second) {
            check(t.query.sources.map(\.name) == ["c"] && t.finals == ["SELECT * FROM c", "SELECT n FROM c"], "globalsql run: a selected WITH runs with its statements")
        } else { check(false, "globalsql run: a selected WITH") }
        if case .failure(let e) = target(ns.range(of: "b AT @erp AS (SELECT 2 AS n)")) {
            check(e.message == L("The selection can't run on its own: it holds only part of a WITH's blocks. Select the whole WITH with its statements, or only statements below it."), "globalsql run: part of the blocks selected is refused, saying why (\(e.message))")
        } else { check(false, "globalsql run: part of the blocks selected is refused") }
        if case .failure(let e) = target(NSRange(location: 0, length: ns.length)) {
            check(e.message == L("The selection holds more than one WITH: select one WITH with the statements after it."), "globalsql run: two WITHs selected are refused, saying why (\(e.message))")
        } else { check(false, "globalsql run: two WITHs selected are refused") }
        let above = "SELECT 1;\nWITH a AT @shop AS (SELECT 1 AS n) SELECT * FROM a"
        do {
            _ = try GlobalSQLParser.target(above, selection: NSRange(location: 0, length: 8), cursor: nil, rules: r)
            check(false, "globalsql run: a statement with no WITH above is refused")
        } catch let e as GlobalSQLError {
            check(e.message == L("The selection can't run on its own: there is no WITH above it with the blocks its statements read."), "globalsql run: a statement with no WITH above is refused, saying why (\(e.message))")
        } catch { check(false, "globalsql run: a statement with no WITH above is refused") }
    }

    /// Format: each body in its database's SQL, MongoDB left as it is, the final statements in SQLite's, one block per
    /// line; the same statements after it; a second Format changes nothing.
    private static func format(_ check: (Bool, String) -> Void) {
        let r = rules(["shop": .sql(.mysql), "logs": .mongo])
        let text = "with a at @shop as (select id,`name` from customers where x=1), ev @logs as (db.events.find({ kind: \"a\" })) select * from a join ev on ev.id=a.id;\nselect count(*) from a"
        guard let e = GlobalSQLFormat.edit(text, selection: NSRange(location: 3, length: 0), rules: r, compact: false, indent: "  ") else {
            check(false, "globalsql format: the statement under the cursor is formatted"); return
        }
        let out = (text as NSString).replacingCharacters(in: e.range, with: e.text)
        let before = GlobalSQLParser.script(text, rules: r), after = GlobalSQLParser.script(out, rules: r)
        check(after.error == nil && after.statements.count == 2, "globalsql format: the result still reads (\(out))")
        guard after.statements.count == 2, before.statements.count == 2 else { return }
        let (b0, a0) = (before.statements[0], after.statements[0])
        let body = a0.blocks[0].body
        let mysql = SQLFormatter.format(b0.blocks[0].body, dialect: .mysql).trimmingCharacters(in: .whitespacesAndNewlines)
        check(body.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n    ", with: "\n") == mysql && body.hasPrefix("\n    "),
              "globalsql format: a body in its database's SQL, indented in its parentheses (\(body.debugDescription))")
        check(SQLFormatter.sameTokens(b0.blocks[0].body, body, dialect: .mysql), "globalsql format: a body is the same statement")
        check(a0.blocks[1].body == b0.blocks[1].body, "globalsql format: a MongoDB body is left as it is")
        check(a0.final == SQLFormatter.format(b0.final, dialect: .sqlite).trimmingCharacters(in: .whitespacesAndNewlines),
              "globalsql format: the final statement in SQLite's SQL")
        check(out.contains("with\n  a at @shop as (") && out.contains("),\n  ev @logs as ("), "globalsql format: one block per line (\(out))")
        check(after.statements[1].final == "select count(*) from a", "globalsql format: the statements after it are left as they are")
        check(GlobalSQLFormat.edit(out, selection: NSRange(location: 3, length: 0), rules: r, compact: false, indent: "  ") == nil,
              "globalsql format: a second Format changes nothing")
        // The second statement alone, and Compact.
        let at2 = (out as NSString).range(of: "select count").location
        if let e2 = GlobalSQLFormat.edit(out, selection: NSRange(location: at2, length: 0), rules: r, compact: false, indent: "  ") {
            check(e2.range.location == at2 && e2.text == SQLFormatter.format("select count(*) from a", dialect: .sqlite).trimmingCharacters(in: .whitespacesAndNewlines),
                  "globalsql format: a final statement below formats alone")
        } else { check(false, "globalsql format: a final statement below formats alone") }
        if let c = GlobalSQLFormat.edit(out, selection: NSRange(location: 3, length: 0), rules: r, compact: true, indent: "  ") {
            let one = (out as NSString).replacingCharacters(in: c.range, with: c.text)
            let first = GlobalSQLParser.script(one, rules: r).statements.first
            check(first.map { !Array(one.utf16)[$0.start..<$0.end].contains(10) || one.contains("//") } == true, "globalsql format: Compact puts the statement on one line (\(c.text))")
        } else { check(false, "globalsql format: Compact") }
        // A selection inside one body: that text, in the body's SQL.
        let sel = (text as NSString).range(of: "select id,`name` from customers where x=1")
        if let p = GlobalSQLFormat.edit(text, selection: sel, rules: r, compact: false, indent: "  ") {
            check(p.range == sel && p.text == SQLFormatter.format("select id,`name` from customers where x=1", dialect: .mysql).trimmingCharacters(in: .whitespacesAndNewlines),
                  "globalsql format: a selection in a body is formatted in its database's SQL")
        } else { check(false, "globalsql format: a selection in a body") }
    }

    /// Global SQL tabs belong to no connection: they follow the connection on screen and survive a disconnect.
    @MainActor
    private static func globalTabs(_ check: (Bool, String) -> Void) {
        let store = ConnectionStore()
        let main = MainModel(store: store)
        var a = ConnectionConfig(), b = ConnectionConfig()
        a.name = "demo a"; a.kind = .sqlite; a.filePath = ":memory:"
        b.name = "demo b"; b.kind = .sqlite; b.filePath = ":memory:"
        store.upsert(a); store.upsert(b)
        defer { store.remove(a); store.remove(b) }
        let wa = WorkspaceModel(session: DBSession(config: a)), wb = WorkspaceModel(session: DBSession(config: b))
        main.adopt(wa, a.id); main.adopt(wb, b.id)
        main.selectedConnection = a.id
        wa.openGlobalSQL(main: main, store: store)
        wb.tabs.append(WorkspaceTab(title: "own", icon: "tablecells", content: .changes(ChangeHistoryTabModel(workspace: wb)), key: "own"))
        wb.selectedTab = wb.tabs[0].id
        let g = wa.tabs.first(where: \.isGlobalSQL)?.id
        check(g != nil && wa.selectedTab == g, "globalsql tabs: a new Global SQL tab is open")
        main.selectedConnection = b.id
        check(wa.tabs.isEmpty && wb.tabs.map(\.id).last == g && wb.selectedTab == wb.tabs.first?.id,
              "globalsql tabs: choosing another connection brings the Global SQL tab along, its own tab still selected")
        check(VerticalTabList.groups(wb).first.map { $0.id == "global" || $0.id == "all" } == true, "globalsql tabs: the tab column lists it apart")
        main.selectedConnection = a.id
        check(wa.tabs.map(\.id) == [g].compactMap { $0 } && wa.selectedTab == g, "globalsql tabs: back again, selected where there was nothing else")
        main.disconnect(a.id)
        check(wb.tabs.contains { $0.id == g }, "globalsql tabs: a disconnect leaves the Global SQL tab with the connection still open")
        main.disconnect(b.id)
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
        let marks = m.columnMarks(), shopColour = m.colour(sources[0].colourKey), crmColour = m.colour(sources[1].colourKey)
        check(shopColour != nil && crmColour != nil && shopColour != crmColour && marks[0]?.colour == crmColour && marks[1]?.colour == shopColour,
              "globalsql e2e: each column has the colour of the database it came from, the sum too (\(marks))")
        check(m.readFrom.map(\.alias) == ["shop", "crm"] && m.aliasColours()["crm"] == crmColour, "globalsql e2e: the sources and their aliases have those colours")
        if let red = SourceColour("red") {
            m.setColour(sources[1].colourKey, red)
            check(m.columnMarks()[0]?.colour == red, "globalsql e2e: another colour is chosen without running again")
        }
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
        resultGrid(m, check)
        // Several final statements below one WITH (the blocks written once, several final queries tried): the one
        // under the cursor runs, then a selected one, both on the blocks already read.
        do {
            let tv = NSTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
            m.editor.textView = tv
            defer { m.editor.textView = nil }
            m.text = "WITH o AT @shop AS (SELECT customer_code, total FROM orders),\n c AT @crm AS (SELECT code, name FROM customers)\nSELECT COUNT(*) AS n FROM o;\n\nSELECT name FROM c ORDER BY name DESC;\n"
            tv.string = m.text
            let ns = m.text as NSString
            tv.setSelectedRange(NSRange(location: ns.range(of: "COUNT").location, length: 0))
            m.run()
            _ = SelfTestForeignKeys.spin(10, until: { !m.running })
            check(m.error == nil && m.result?.rows.first?.first == "3", "globalsql e2e: Run runs the statement under the cursor (\(m.error ?? String(describing: m.result?.rows)))")
            let second = ns.range(of: "SELECT name FROM c ORDER BY name DESC")
            tv.setSelectedRange(second)
            m.run()
            _ = SelfTestForeignKeys.spin(10, until: { !m.running })
            let reused = m.blocks.allSatisfy { if case .reused = $0.state { return true }; return false }
            check(m.error == nil && m.result?.rows.compactMap { $0.first ?? nil } == ["Bo", "Ada"] && reused,
                  "globalsql e2e: a selected final statement runs on the blocks already read (\(m.error ?? String(describing: m.result?.rows)))")
            let notes = m.lineNotes(now: Date())
            check(notes.contains { $0.offset == second.location } && !notes.contains { $0.offset == ns.range(of: "SELECT COUNT").location },
                  "globalsql e2e: the final note goes to the statement that ran")
            tv.setSelectedRange(ns.range(of: "c AT @crm AS (SELECT code, name FROM customers)"))
            m.run()
            check(m.error == L("The selection can't run on its own: it holds only part of a WITH's blocks. Select the whole WITH with its statements, or only statements below it.") && !m.running, "globalsql e2e: a selection that can't run says why (\(m.error ?? ""))")
            m.error = nil
        }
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

    /// The tab as drawn, off screen: its result grid is read-only but selects rows and copies them (⌘C, the cell's menu).
    @MainActor
    private static func resultGrid(_ m: GlobalSQLModel, _ check: (Bool, String) -> Void) {
        guard let r = m.result, !r.rows.isEmpty else { check(false, "globalsql grid: a result to show"); return }
        let store = ConnectionStore()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 700), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: GlobalSQLTabView(model: m, title: "Global SQL").environment(MainModel(store: store))
            .environment(store).frame(width: 900, height: 700))
        // The window gives up its first responder and field editor before it goes: left behind, they changed how
        // later tests' text fields measure off screen (the Row panel's heights).
        defer { window.makeFirstResponder(nil); window.endEditing(for: nil); window.contentView = nil; window.close() }
        var table: GridTableView?
        let end = Date().addingTimeInterval(5)
        while table == nil || (table?.numberOfRows ?? 0) == 0, Date() < end {
            window.contentView?.layoutSubtreeIfNeeded()
            func walk(_ v: NSView) { if table == nil, let t = v as? GridTableView { table = t }; v.subviews.forEach(walk) }
            if let c = window.contentView { walk(c) }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        guard let table, table.numberOfRows == r.rows.count else { check(false, "globalsql grid: the tab shows the result's rows"); return }
        let pb = NSPasteboard(name: NSPasteboard.Name("niu-selftest-gsql-\(getpid())"))
        let saved = DataGrid.copyPasteboard
        DataGrid.copyPasteboard = pb
        defer { DataGrid.copyPasteboard = saved; pb.releaseGlobally() }
        check(window.makeFirstResponder(table), "globalsql grid: the grid takes the focus")
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        pb.clearContents()
        if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: window.windowNumber,
                                    context: nil, characters: "c", charactersIgnoringModifiers: "c", isARepeat: false, keyCode: 8) {
            table.keyDown(with: e)
        }
        let row0 = r.rows[0].map { $0 ?? "NULL" }.joined(separator: "\t")
        check(pb.string(forType: .string) == row0, "globalsql grid: ⌘C copies the selected row (\(pb.string(forType: .string) ?? "nothing"))")
        let cell = table.frameOfCell(atColumn: 1, row: 1)
        let p = table.convert(NSPoint(x: cell.midX, y: cell.midY), to: nil)
        let menu = NSEvent.mouseEvent(with: .rightMouseDown, location: p, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber,
                                      context: nil, eventNumber: 0, clickCount: 1, pressure: 1).flatMap { table.menu(for: $0) }
        let titles = menu?.items.map(\.title) ?? []
        check(titles.contains(L("Copy")) && titles.contains(L("Copy Rows as CSV")) && titles.contains(L("Copy Rows as JSON")),
              "globalsql grid: the cell's menu has the Copy items (\(titles))")
        // A double-click (here: Return on the selected row) opens a cell read-only: its whole value, selected, can be
        // selected in part and copied; typing changes nothing; Escape gives the grid the focus back and closes it.
        table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
        window.makeFirstResponder(table)
        let opened = table.coordinator?.look(row: 1, column: table.column(withIdentifier: .init("c0"))) ?? false
        let cellView = table.view(atColumn: table.column(withIdentifier: .init("c0")), row: 1, makeIfNecessary: false) as? GridCell
        let field = cellView?.editor
        let fe = field?.currentEditor() as? NSTextView
        check(opened && field?.isEditable == false && field?.isSelectable == true && field?.stringValue == (r.rows[1][0] ?? "NULL")
              && fe?.selectedRange().length == (r.rows[1][0] ?? "NULL").utf16.count,
              "globalsql grid: a cell opens read-only with its value selected (\(field?.stringValue ?? "no field"))")
        if let fe {
            fe.setSelectedRange(NSRange(location: 0, length: 1))
            pb.clearContents()
            // What Copy writes: the text view's own pasteboard types (NSTextView.copy writes these).
            let wrote = fe.writeSelection(to: pb, types: fe.writablePasteboardTypes)
            check(wrote && pb.string(forType: .string) == String((r.rows[1][0] ?? "NULL").prefix(1)),
                  "globalsql grid: part of a cell's text can be selected and copied (\(wrote) \(pb.string(forType: .string) ?? "nothing"))")
            fe.insertText("x", replacementRange: fe.selectedRange())
            check(field?.stringValue == (r.rows[1][0] ?? "NULL"), "globalsql grid: typing in the opened cell changes nothing")
            fe.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            _ = SelfTestForeignKeys.spin(0.3, until: { cellView?.editor == nil })
            check(cellView?.editor == nil && window.firstResponder === table, "globalsql grid: Escape closes the opened cell, the grid keeps the focus")
        }
        if let copy = menu?.items.first(where: { $0.title == L("Copy") }), let action = copy.action {
            pb.clearContents()
            NSApp.sendAction(action, to: copy.target, from: copy)
            check(pb.string(forType: .string) == (r.rows[1][0] ?? "NULL"), "globalsql grid: Copy in the menu copies the cell (\(pb.string(forType: .string) ?? "nothing"))")
        }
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

    /// Totals computed inside a block of a SQLite database or a CSV file, which gives them no type: the final
    /// statement sorts and compares them as numbers, and text that looks like a number stays text.
    @MainActor
    private static func totals(_ check: (Bool, String) -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("niu-gsql-totals-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let rows = [("a", "500.5", "7"), ("a", "39.4", "7"), ("b", "60.9", "8"), ("c", "1000", "9"), ("d", "0.1", "10"), ("d", "0.2", "10")]
        let db = dir.appendingPathComponent("shop.sqlite").path, csv = dir.appendingPathComponent("orders.csv").path
        do {
            FileManager.default.createFile(atPath: db, contents: nil)
            let d = SQLiteDriver(path: db)
            try d.connect()
            _ = try d.send("CREATE TABLE orders(shop TEXT, total NUMERIC, day DATE); INSERT INTO orders VALUES "
                           + rows.map { "('\($0.0)',\($0.1),\($0.2))" }.joined(separator: ","))
            d.close()
            try ("shop,total,day\n" + rows.map { "\($0.0),\($0.1),\($0.2)" }.joined(separator: "\n") + "\n").write(toFile: csv, atomically: true, encoding: .utf8)
        } catch { check(false, "globalsql totals: the demo files (\(error))"); return }
        for (kind, path) in [(DBKind.sqlite, db), (.csv, csv)] {
            var c = ConnectionConfig()
            c.name = "shop"; c.kind = kind; c.filePath = path
            let s = DBSession(config: c)
            defer { s.close() }
            let ok: Bool? = SelfTestBackup.wait(30) { do { try await s.connect(); return true } catch { print("totals connect: \(error)"); return false } }
            guard ok == true else { check(false, "globalsql totals: \(kind) connects"); continue }
            let sources = [GlobalSQLSource(alias: "shop", connectionName: "shop", database: "", kind: kind, tag: .local, session: s, catalog: .empty)]
            let m = GlobalSQLModel(sources: { sources }, store: ConnectionStore())
            defer { m.close() }
            func run(_ final: String) -> [[String]] {
                m.text = "WITH t AT @shop AS (SELECT shop, SUM(total) AS total, COUNT(*) AS n, MAX(day) AS day, '00' || MAX(day) AS code, CASE WHEN shop = 'a' THEN 'x' ELSE 5 END AS mixed FROM orders GROUP BY shop)\n" + final
                m.run()
                _ = SelfTestForeignKeys.spin(30, until: { !m.running })
                if let e = m.error { return [[e]] }
                return m.result?.rows.map { $0.map { $0 ?? "NULL" } } ?? []
            }
            let order = run("SELECT shop, total FROM t ORDER BY total DESC")
            check(order.map { $0.first ?? "" } == ["c", "a", "b", "d"], "globalsql totals: \(kind) sorts a block's totals as numbers (\(order))")
            let above = run("SELECT shop FROM t WHERE total > 100 ORDER BY day")
            check(above == [["a"], ["c"]], "globalsql totals: \(kind) compares them as numbers (\(above))")
            let types = run("SELECT DISTINCT typeof(n), typeof(day), typeof(code), typeof(mixed) FROM t")
            check(types == [["integer", "integer", "text", "text"]], "globalsql totals: \(kind) counts are whole numbers, text stays text (\(types))")
            let codes = run("SELECT code FROM t ORDER BY day LIMIT 1")
            check(codes == [["007"]], "globalsql totals: \(kind) keeps the zeros of a computed code (\(codes))")
            // Text is compared exactly, whatever the source's collation does; COLLATE NOCASE ignores the case of A to Z.
            let exact = run("SELECT COUNT(*) FROM t JOIN (SELECT upper(shop) AS s FROM t) u ON u.s = t.shop")
            let loose = run("SELECT COUNT(*) FROM t JOIN (SELECT upper(shop) AS s FROM t) u ON u.s = t.shop COLLATE NOCASE")
            check(exact == [["0"]] && loose == [["4"]], "globalsql: \(kind) joins text exactly, or without case with COLLATE NOCASE (\(exact) \(loose))")
        }
    }

    private static func values(_ check: (Bool, String) -> Void) {
        typealias V = GlobalSQLValues
        check(V.declared(.decimal) == "ANY" && V.declared(.boolean) == "ANY" && V.declared(.text) == "TEXT" && V.declared(.timestamp) == "TEXT",
              "globalsql: numbers in ANY columns, the rest in TEXT")
        check(V.local("12345678901234567890.123", .decimal) == .text("12345678901234567890.123"), "globalsql: a long decimal keeps its digits")
        check(V.local("12.50", .decimal) == .real(12.5) && V.local("42", .decimal) == .integer(42), "globalsql: a short decimal is a number")
        check(V.local("0.30000000000000004", .decimal) == .real(0.1 + 0.2) && V.local("1e+20", .decimal) == .real(1e20), "globalsql: a double as it is written is a number, whatever its digits")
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
