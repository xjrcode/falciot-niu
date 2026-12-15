import Foundation

/// Foreign-key navigation (both ways), the Row panel's several-rows editing and the UPDATE statements of the grid.
///
/// Offline: the catalog SQL of every engine, the mapping of its rows (composite keys, a column in several keys, other
/// schemas, BigQuery's INFORMATION_SCHEMA pairing), the filter a link applies and how it joins the bar's rows, the count
/// query, the common value of several rows, the grouping of updates, and a SQLite database driven through the workspace:
/// following links opens the right tab with the right filter, existing filter rows stay, and a bulk edit saves one
/// UPDATE of one column for exactly the selected rows.
///
/// Live (`NIU_MCP_TEST=1` with `NIU_MCP_PG_URL`, `_MYSQL_URL`, `_MARIADB_URL`): the same on two throwaway
/// schemas (PostgreSQL) or databases (MySQL, MariaDB) named `niu_test_fk_a` / `_b`, dropped before and after.
enum SelfTestForeignKeys {
    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        pure(check)
        sqlite(root, check)
        let env = ProcessInfo.processInfo.environment
        guard env["NIU_MCP_TEST"] == "1" else { return }
        if let u = env["NIU_MCP_PG_URL"], let c = SelfTestBackupLive.config(.postgres, u) { live(c, tag: "fk pg", check) }
        if let u = env["NIU_MCP_MYSQL_URL"], let c = SelfTestBackupLive.config(.mysql, u) { live(c, tag: "fk mysql", check) }
        if let u = env["NIU_MCP_MARIADB_URL"], let c = SelfTestBackupLive.config(.mariadb, u) { live(c, tag: "fk mariadb", check) }
    }

    @MainActor
    static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }

    // MARK: pure

    static func pure(_ check: (Bool, String) -> Void) {
        // The catalog SQL of each engine names the table where it must, in both directions.
        let pg = ForeignKeyCatalog.postgresSQL(TableRef(schema: "sales", name: "orders"))
        check(pg.contains("unnest(c.conkey, c.confkey) WITH ORDINALITY") && pg.contains("c.conrelid = '\"sales\".\"orders\"'::regclass OR c.confrelid = '\"sales\".\"orders\"'::regclass"),
              "fk sql: PostgreSQL reads pg_constraint both ways, column pairs in key order")
        let my = ForeignKeyCatalog.mysqlSQL(TableRef(name: "orders"), database: "shop")
        let myOther = ForeignKeyCatalog.mysqlSQL(TableRef(schema: "crm", name: "o'rders"), database: "shop")
        check(my.contains("TABLE_SCHEMA = 'shop' AND TABLE_NAME = 'orders'") && my.contains("REFERENCED_TABLE_SCHEMA = 'shop' AND REFERENCED_TABLE_NAME = 'orders'")
              && myOther.contains("TABLE_SCHEMA = 'crm' AND TABLE_NAME = 'o''rders'") && ForeignKeyCatalog.mysqlSQL(TableRef(name: "t"), database: "").contains("DATABASE()"),
              "fk sql: MySQL/MariaDB read KEY_COLUMN_USAGE both ways, of the table's database, quoted")
        let ms = ForeignKeyCatalog.sqlServerSQL(TableRef(name: "orders"))
        check(ms.contains("fkc.parent_object_id = OBJECT_ID(N'[dbo].[orders]') OR fkc.referenced_object_id = OBJECT_ID(N'[dbo].[orders]')")
              && ms.contains("sys.foreign_key_columns"), "fk sql: SQL Server reads sys.foreign_key_columns both ways (dbo by default)")
        let bq = ForeignKeyCatalog.bigQuerySQL(project: "proj", dataset: "shop")
        check(bq.contains("`proj.shop`.INFORMATION_SCHEMA.TABLE_CONSTRAINTS") && bq.contains("`proj.shop`.INFORMATION_SCHEMA.KEY_COLUMN_USAGE")
              && bq.contains("`proj.shop`.INFORMATION_SCHEMA.CONSTRAINT_COLUMN_USAGE") && bq.contains("position_in_unique_constraint"),
              "fk sql: BigQuery reads the dataset's TABLE_CONSTRAINTS, KEY_COLUMN_USAGE and CONSTRAINT_COLUMN_USAGE")
        check(ForeignKeyCatalog.sqliteColumnsSQL(["Customers", "o'x"]).contains("lower('Customers'), lower('o''x')")
              && !ForeignKeyCatalog.supported(.csv) && !ForeignKeyCatalog.supported(.mongo) && ForeignKeyCatalog.supported(.bigquery),
              "fk sql: SQLite resolves referenced tables without case; CSV, MongoDB and Redis have none")

        // Rows to keys: composite (pairs in position order), a column in two keys, another schema.
        let rows: [[Cell]] = [
            ["fk_cust", "sales", "orders", "customer_id", "crm", "customers", "id", "1"],
            ["child_parent", "sales", "children", "pb", "sales", "parents", "b", "2"],
            ["child_parent", "sales", "children", "pa", "sales", "parents", "a", "1"],
            ["refund_order", "sales", "refunds", "order_id", "sales", "orders", "id", "1"],
            ["refund_invoice", "sales", "refunds", "order_id", "sales", "invoices", "order_id", "1"],
        ]
        let all = ForeignKeyCatalog.assemble(rows)
        let child = all.first { $0.name == "child_parent" }
        check(all.count == 4 && child?.columns == ["pa", "pb"] && child?.refColumns == ["a", "b"]
              && all.first { $0.name == "fk_cust" }?.refTable == TableRef(schema: "crm", name: "customers"),
              "fk rows: composite keys pair their columns in key order; the other schema is kept (\(all.map(\.id)))")
        let orders = ForeignKeyCatalog.split(all, for: TableRef(schema: "sales", name: "orders"))
        let refunds = ForeignKeyCatalog.split(all, for: TableRef(schema: "sales", name: "refunds"))
        check(orders.outgoing.map(\.name) == ["fk_cust"] && orders.incoming.map(\.name) == ["refund_order"]
              && refunds.outgoing(column: "order_id").count == 2 && refunds.incoming.isEmpty
              && orders.outgoingColumns == ["customer_id"] && orders.incomingColumns == ["id"],
              "fk rows: split into the table's own keys and those pointing at it; a column in two keys has two targets")
        let myRows: [[Cell]] = [["fk1", "shop", "orders", "cid", "shop", "customers", "id", "1"], ["fk2", "shop", "orders", "rid", "crm", "regions", "id", "1"]]
        let myKeys = ForeignKeyCatalog.assemble(myRows, localSchema: "shop", keepSchemas: false)
        check(myKeys.map(\.refTable) == [TableRef(name: "customers"), TableRef(schema: "crm", name: "regions")] && myKeys.first?.table == TableRef(name: "orders"),
              "fk rows: MySQL names the database in use as the sidebar does (none), another database by its name")

        // BigQuery: pairing through the referenced key's positions; another project left out; a key of another dataset.
        let bqRows: [[Cell]] = [
            ["tc", "parents.pk$", "p", "ds", "parents", "PRIMARY KEY", nil, nil],
            ["kcu", "parents.pk$", "p", "ds", "parents", "a", "1", nil],
            ["kcu", "parents.pk$", "p", "ds", "parents", "b", "2", nil],
            ["tc", "fk_par", "p", "ds", "children", "FOREIGN KEY", nil, nil],
            ["kcu", "fk_par", "p", "ds", "children", "pb", "1", "2"],
            ["kcu", "fk_par", "p", "ds", "children", "pa", "2", "1"],
            ["ccu", "fk_par", "p", "ds", "parents", "a", nil, nil],
            ["ccu", "fk_par", "p", "ds", "parents", "b", nil, nil],
            ["tc", "fk_x", "p", "ds", "children", "FOREIGN KEY", nil, nil],
            ["kcu", "fk_x", "p", "ds", "children", "x", "1", "1"],
            ["ccu", "fk_x", "other", "ds", "far", "id", nil, nil],
            ["tc", "fk_y", "p", "ds", "children", "FOREIGN KEY", nil, nil],
            ["kcu", "fk_y", "p", "ds", "children", "y", "1", "1"],
            ["ccu", "fk_y", "p", "ds2", "remote", "rid", nil, nil],
        ]
        let bqKeys = ForeignKeyCatalog.assembleBigQuery(bqRows, project: "p")
        let par = bqKeys.first { $0.name == "fk_par" }
        check(bqKeys.count == 2 && par?.columns == ["pb", "pa"] && par?.refColumns == ["b", "a"]
              && bqKeys.first { $0.name == "fk_y" }?.refTable == TableRef(schema: "ds2", name: "remote"),
              "fk rows: BigQuery pairs columns by position_in_unique_constraint, keeps other datasets, leaves other projects out (\(bqKeys.map(\.id)))")

        // Following a key: the referenced columns get the row's values; a NULL means nowhere to go.
        guard let fkCust = orders.outgoing.first, let fkChild = child, let fkRefund = orders.incoming.first else { return }
        let row: [String: Cell] = ["id": "7", "customer_id": "42", "pa": "1", "pb": "y'z", "order_id": nil]
        let out = ForeignKeyCatalog.outgoing(fkCust, database: "shop", value: { row[$0] })
        check(out == LinkFilter(database: "shop", table: TableRef(schema: "crm", name: "customers"), conditions: [.init(column: "id", value: "42")]),
              "fk follow: the referenced table, filtered by its column = the row's value")
        let comp = ForeignKeyCatalog.outgoing(fkChild, database: "", value: { row[$0] })
        check(comp?.conditions == [.init(column: "a", value: "1"), .init(column: "b", value: "y'z")], "fk follow: a composite key gives one condition per column")
        check(ForeignKeyCatalog.outgoing(fkCust, database: "", value: { ["customer_id": Cell.none][$0] }) == nil
              && ForeignKeyCatalog.outgoing(fkChild, database: "", value: { ["pa": "1", "pb": nil][$0] }) == nil,
              "fk follow: a NULL (in any column of the key) leads nowhere")
        let back = ForeignKeyCatalog.incoming(fkRefund, database: "", value: { row[$0] })
        check(back == LinkFilter(database: "", table: TableRef(schema: "sales", name: "refunds"), conditions: [.init(column: "order_id", value: "7")]),
              "fk follow: referencing rows are the other table filtered by its key column = this row's value")

        // The bar: a link reuses rows, never removes one, unticks the others.
        var user = FilterRule(enabled: true, target: .column("city"), op: .equal, value: "Girona")
        user.id = UUID()
        let m1 = ForeignKeyCatalog.merge([.init(column: "id", value: "1")], into: [user], marks: [:])
        check(m1.filters.count == 2 && m1.filters[0].value == "Girona" && !m1.filters[0].enabled && m1.filters[1].enabled
              && m1.applied.map(\.value) == ["1"], "fk filter: the link's row is added and ticked; the person's row stays, unticked")
        let m2 = ForeignKeyCatalog.merge([.init(column: "id", value: "2")], into: m1.filters, marks: m1.marks)
        check(m2.filters.count == 2 && m2.filters[1].value == "2" && m2.filters[1].id == m1.filters[1].id,
              "fk filter: following again reuses the row the last link added (no pile of rows)")
        var edited = m2.filters
        edited[1].value = "5"
        let m3 = ForeignKeyCatalog.merge([.init(column: "id", value: "3")], into: edited, marks: m2.marks)
        check(m3.filters.count == 3 && m3.filters[1].value == "5" && !m3.filters[1].enabled && m3.filters[2].value == "3",
              "fk filter: a link row the person changed is theirs now: kept, unticked; the link gets a new row")
        let m4 = ForeignKeyCatalog.merge([.init(column: "city", value: "Girona")], into: m3.filters, marks: m3.marks)
        check(m4.filters.count == 3 && m4.filters[0].enabled && m4.marks[m4.filters[0].id] == nil,
              "fk filter: a row that already says the same is ticked and reused, and stays the person's")
        let m5 = ForeignKeyCatalog.merge([.init(column: "a", value: "1"), .init(column: "b", value: "x")], into: [], marks: [:])
        check(m5.applied.count == 2 && m5.filters.allSatisfy(\.enabled), "fk filter: a composite key applies one row per column")
        let cols = [FilterColumn(name: "a", type: "integer"), FilterColumn(name: "b", type: "text")]
        check((try? FilterSQL.build(m5.applied, combine: .and, columns: cols, dialect: .postgres)) == "(\"a\" = 1) AND (\"b\" = 'x')",
              "fk filter: composite conditions join with AND, typed literals")

        // Counting the referencing rows stops at the cap.
        let f = LinkFilter(database: "", table: TableRef(schema: "sales", name: "orders"), conditions: [.init(column: "customer_id", value: "5")])
        let cpg = try? ForeignKeyCatalog.countSQL(f, types: ["customer_id": "integer"], dialect: .postgres)
        let cms = try? ForeignKeyCatalog.countSQL(f, types: ["customer_id": "int"], dialect: .sqlserver)
        check(cpg == "SELECT COUNT(*) FROM (SELECT 1 AS x FROM \"sales\".\"orders\" WHERE \"customer_id\" = 5 LIMIT 1001) AS c"
              && cms == "SELECT COUNT(*) FROM (SELECT TOP 1001 1 AS x FROM [sales].[orders] WHERE [customer_id] = 5) AS c",
              "fk count: a capped COUNT with the value typed (\(cpg ?? "nil"); \(cms ?? "nil"))")

        // Several rows' common value.
        check(BulkValue.of(["a", "a", "a"], defaulted: [false, false, false]) == .same("a") && BulkValue.of([nil, nil], defaulted: [false, false]) == .same(nil)
              && BulkValue.of(["a", "b"], defaulted: [false, false]) == .mixed && BulkValue.of(["", nil], defaulted: [false, false]) == .mixed
              && BulkValue.of([nil, nil], defaulted: [true, true]) == .allDefault && BulkValue.of([nil, nil], defaulted: [true, false]) == .mixed,
              "bulk: one value when every row has it (NULL and the empty string apart), DEFAULT when every cell is, else mixed")

        // Updates with the same SET share a statement; per row otherwise; 500 keys at most each.
        let r = { (k: String, sets: String, key: String?) in UpdateGrouping.Row(key: k, sets: sets, keyLiteral: key, whereSQL: "\"id\" = \(key ?? "?")") }
        let g = UpdateGrouping.statements(table: "\"t\"", keyColumn: "\"id\"", rows: [r("k1", "\"s\" = 'a'", "'1'"), r("k2", "\"s\" = 'a'", "'2'"),
                                                                                    r("k3", "\"s\" = 'b'", "'3'"), r("k4", "\"s\" = 'a'", "'4'")])
        check(g.map(\.sql) == ["UPDATE \"t\" SET \"s\" = 'a' WHERE \"id\" IN ('1', '2', '4')", "UPDATE \"t\" SET \"s\" = 'b' WHERE \"id\" = '3'"]
              && g.first?.keys == ["k1", "k2", "k4"], "update: rows given the same SET share one statement by key; a lone row keeps its WHERE (\(g.map(\.sql)))")
        let noKey = UpdateGrouping.statements(table: "t", keyColumn: nil, rows: [r("k1", "s = 1", nil), r("k2", "s = 1", nil)], suffix: " LIMIT 1")
        check(noKey.count == 2 && noKey.allSatisfy { $0.sql.hasSuffix(" LIMIT 1") }, "update: without a one-column key every row keeps its own statement")
        let many = UpdateGrouping.statements(table: "t", keyColumn: "id", rows: (1...1201).map { r("k\($0)", "s = 1", "\($0)") })
        check(many.map(\.keys.count) == [500, 500, 201], "update: at most 500 keys per statement")
    }

    // MARK: SQLite through the workspace

    static let sqliteSchema = """
        CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT, city TEXT);
        CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers(id), status TEXT, total REAL);
        CREATE TABLE invoices (id INTEGER PRIMARY KEY, order_id INTEGER UNIQUE REFERENCES orders(id));
        CREATE TABLE refunds (id INTEGER PRIMARY KEY, order_id INTEGER, FOREIGN KEY (order_id) REFERENCES orders(id), FOREIGN KEY (order_id) REFERENCES invoices(order_id));
        CREATE TABLE parents (a INTEGER, b TEXT, label TEXT, PRIMARY KEY (a, b));
        CREATE TABLE children (id INTEGER PRIMARY KEY, pa INTEGER, pb TEXT, FOREIGN KEY (pa, pb) REFERENCES parents (a, b));
        CREATE TABLE notes (id INTEGER PRIMARY KEY, cust INTEGER REFERENCES Customers, body TEXT);
        INSERT INTO customers VALUES (1, 'Anna', 'Barcelona'), (2, 'Marc', 'Girona'), (3, 'Laia', 'Lleida');
        INSERT INTO orders VALUES (1001, 1, 'paid', 10), (1002, 2, 'shipped', 20), (1003, 3, 'pending', 30), (1004, 1, 'paid', 40),
          (1005, 2, 'refunded', 50), (1006, NULL, 'pending', 5);
        INSERT INTO invoices VALUES (1, 1001), (2, 1002);
        INSERT INTO refunds VALUES (1, 1002);
        INSERT INTO parents VALUES (1, 'x', 'one-x'), (1, 'y', 'one-y'), (2, 'x', 'two-x');
        INSERT INTO children VALUES (1, 1, 'y'), (2, 2, 'x');
        INSERT INTO notes VALUES (1, 2, 'call back');
        """

    @MainActor
    static func sqlite(_ root: URL, _ check: (Bool, String) -> Void) {
        let path = root.appendingPathComponent("fk.sqlite").path
        guard SelfTestBackup.sqliteExec(path, sqliteSchema) == nil else { check(false, "fk sqlite: database made"); return }
        var cfg = ConnectionConfig()
        cfg.name = "FK"; cfg.kind = .sqlite; cfg.filePath = path
        let session = DBSession(config: cfg)
        defer { session.close() }
        final class Flag { var on = false }
        let connected = Flag()
        Task { try? await session.connect(); connected.on = true }
        guard spin(10, until: { connected.on }), let d = session.sql else { check(false, "fk sqlite: connect"); return }
        func load(_ t: String) -> TableForeignKeys? {
            SelfTestBackup.wait(10) { try? await session.perform { try ForeignKeyCatalog.load(d, kind: .sqlite, table: TableRef(name: t)) } } ?? nil
        }
        let cust = load("customers"), refunds = load("refunds"), children = load("children")
        check(cust?.incoming.map { "\($0.table.name).\($0.columns)>\($0.refTable.name).\($0.refColumns)" }.sorted()
              == ["notes.[\"cust\"]>customers.[\"id\"]", "orders.[\"customer_id\"]>customers.[\"id\"]"] && cust?.outgoing.isEmpty == true,
              "fk sqlite: referenced by two tables; a key without columns is the primary key, a name in another case is the table's (\(cust.map { $0.incoming.map(\.id) } ?? []))")
        check(refunds?.outgoing(column: "order_id").map(\.refTable.name).sorted() == ["invoices", "orders"],
              "fk sqlite: a column in two keys has both targets")
        check(children?.outgoing.first?.columns == ["pa", "pb"] && children?.outgoing.first?.refColumns == ["a", "b"], "fk sqlite: a composite key")

        let ws = WorkspaceModel(session: session)
        ws.state = .ready
        ws.items = ["customers", "orders", "invoices", "refunds", "parents", "children", "notes"].map { TableRef(name: $0) }
        func tab(_ name: String) -> TableTabModel? {
            for t in ws.tabs where t.localKey == "table:\(name)" { if case .table(let m) = t.content { return m } }
            return nil
        }
        func ready(_ m: TableTabModel?) -> Bool { m.map { !$0.loading && !$0.grid.rows.isEmpty } ?? false }
        func col(_ m: TableTabModel, _ n: String) -> Int { m.grid.columns.firstIndex { $0.name == n } ?? -1 }
        func ids(_ m: TableTabModel?) -> [String] { m?.grid.rows.compactMap { $0.first ?? nil } ?? [] }

        ws.openTable(TableRef(name: "orders"))
        guard let orders = tab("orders"), spin(10, until: { ready(orders) && !orders.foreignKeys.isEmpty }) else {
            check(false, "fk sqlite: orders loads with its keys"); return
        }
        check(orders.grid.outLinks == [col(orders, "customer_id")] && orders.grid.inLinks == [col(orders, "id")],
              "fk grid: an arrow in the key column, the referenced-by mark in the referenced one")
        check(orders.links(row: 5, col: col(orders, "customer_id"), direction: .outgoing).isEmpty, "fk grid: a NULL key has nowhere to go")

        // Orders → customer 1: a new tab, filtered to that row.
        orders.linkItems(row: 0, col: col(orders, "customer_id"), direction: .outgoing).first?.action()
        guard spin(10, until: { ready(tab("customers")) }), let customers = tab("customers") else { check(false, "fk nav: customers opens"); return }
        check(ws.activeTab?.localKey == "table:customers" && customers.applied?.sql == "\"id\" = 1" && ids(customers) == ["1"] && customers.showFilters,
              "fk nav: following orders.customer_id opens customers showing only id 1 (\(customers.applied?.sql ?? "nil"), \(ids(customers)))")
        // A filter row of the person's on customers survives the next link, unticked.
        customers.filters.insert(FilterRule(enabled: true, target: .column("city"), op: .equal, value: "Girona"), at: 0)
        orders.linkItems(row: 1, col: col(orders, "customer_id"), direction: .outgoing).first?.action()
        _ = spin(10, until: { customers.applied?.sql == "\"id\" = 2" && !customers.loading })
        check(customers.filters.count == 2 && customers.filters[0].value == "Girona" && !customers.filters[0].enabled
              && customers.filters[1].value == "2" && customers.filters[1].enabled && ids(customers) == ["2"] && ws.tabs.filter { $0.localKey == "table:customers" }.count == 1,
              "fk nav: the open tab is reused, the person's filter row kept and unticked, the link's row reused (\(customers.filters.map { "\($0.value):\($0.enabled)" }))")

        // Customer 2 ← orders and notes: a menu of two; orders filtered by customer_id.
        let referencing = customers.linkItems(row: 0, col: col(customers, "id"), direction: .incoming)
        check(referencing.count == 3 && referencing[0].isHeader && referencing.dropFirst().map(\.title).sorted() == ["notes.cust", "orders.customer_id"],
              "fk back: several referencing tables give a titled menu (\(referencing.map(\.title)))")
        let named = ForeignKey(name: "fk_orders_customer", table: TableRef(name: "orders"), columns: ["customer_id"],
                               refTable: TableRef(name: "customers"), refColumns: ["id"])
        check(named.sourcePlace == "orders.customer_id" && named.targetPlace == "customers.id"
              && ForeignKey.describe(TableRef(name: "children"), ["pa", "pb"]) == "children.(pa, pb)"
              && named.sourceTitle == "orders.customer_id — fk_orders_customer"
              && referencing.dropFirst().allSatisfy { ($0.subtitle ?? "").isEmpty },
              "fk back: a menu of several places shows the place as the title and the key's name as the second line (none in SQLite)")
        referencing.first { $0.title == "orders.customer_id" }?.action()
        _ = spin(10, until: { orders.applied?.sql == "\"customer_id\" = 2" && !orders.loading })
        check(ws.activeTab?.localKey == "table:orders" && ids(orders) == ["1002", "1005"], "fk back: orders shows the two rows of customer 2 (\(ids(orders)))")
        // Counts of the Row panel.
        _ = SelfTestBackup.wait(10) { await customers.countReferences(row: 0) }
        let counts = customers.links(row: 0, col: nil, direction: .incoming).map { customers.referenceCounts[TableTabModel.referenceKey($0.filter, $0.fk)] }
        check(counts.contains(.count(2, capped: false)) && counts.contains(.count(1, capped: false)), "fk back: the Row panel counts 2 orders and 1 note (\(counts))")

        // Several targets, and a composite key.
        ws.openTable(TableRef(name: "refunds"))
        guard let ref = tab("refunds"), spin(10, until: { ready(ref) && !ref.foreignKeys.isEmpty }) else { check(false, "fk sqlite: refunds"); return }
        let targets = ref.linkItems(row: 0, col: col(ref, "order_id"), direction: .outgoing).map(\.title).sorted()
        check(targets == ["invoices.order_id", "orders.id"], "fk nav: a column in two keys offers both targets (\(targets))")
        ws.openTable(TableRef(name: "children"))
        guard let ch = tab("children"), spin(10, until: { ready(ch) && !ch.foreignKeys.isEmpty }) else { check(false, "fk sqlite: children"); return }
        ch.linkItems(row: 0, col: col(ch, "pb"), direction: .outgoing).first?.action()
        guard spin(10, until: { ready(tab("parents")) }), let parents = tab("parents") else { check(false, "fk nav: parents opens"); return }
        check(parents.applied?.sql == "(\"a\" = 1) AND (\"b\" = 'y')" && parents.grid.rows.count == 1 && parents.grid.rows.first?[2] == "one-y",
              "fk nav: a composite key filters by both columns (\(parents.applied?.sql ?? "nil"))")

        // Bulk edit through the panel's path: three rows get one status; one statement; nothing else changes.
        guard let ordersTab = ws.tabs.first(where: { $0.localKey == "table:orders" }) else { return }
        ws.selectedTab = ordersTab.id
        orders.showAllRows()
        guard spin(10, until: { orders.applied == nil && !orders.loading && orders.grid.rows.count == 6 }) else { check(false, "bulk: all orders"); return }
        let status = col(orders, "status"), total = col(orders, "total")
        orders.selection = IndexSet([0, 1, 2])
        let rows = RowDetail.bulkRows(orders).editable
        check(RowDetail.bulkValue(orders, rows: rows, col: status) == .mixed, "bulk: differing values read as multiple values")
        for r in rows { orders.edit(row: r, col: status, value: "archived") }
        let originalTotal = orders.grid.rows[3][total]
        orders.edit(row: 3, col: total, value: "99")
        orders.edit(row: 3, col: total, value: originalTotal)
        orders.edit(row: 4, col: status, value: "lost")
        check(RowDetail.bulkValue(orders, rows: rows, col: status) == .same("archived") && RowDetail.bulkValue(orders, rows: rows, col: total) == .mixed,
              "bulk: after typing, every selected row has the value")
        let st = orders.pendingStatements()
        check(st == ["UPDATE \"orders\" SET \"status\" = 'archived' WHERE \"id\" IN ('1001', '1002', '1003')",
                     "UPDATE \"orders\" SET \"status\" = 'lost' WHERE \"id\" = '1005'"],
              "update: one statement for the bulk edit, only the touched column; a value typed back to the original is no change (\(st))")
        let mark = session.recorder.entries(after: 0).count
        ws.applyPending()
        _ = spin(10, until: { !ws.applying && ws.pendingChanges.isEmpty })
        let after: [String] = (SelfTestBackup.wait(10) { try? await session.perform { try d.query("SELECT id, customer_id, status, total FROM orders ORDER BY id").rows } } ?? nil)?
            .map { $0.map { $0 ?? "NULL" }.joined(separator: "|") } ?? []
        check(after == ["1001|1|archived|10.0", "1002|2|archived|20.0", "1003|3|archived|30.0", "1004|1|paid|40.0", "1005|2|lost|50.0", "1006|NULL|pending|5.0"],
              "bulk: saved, exactly the selected rows got the status and nothing else changed (\(after))")
        let sent = session.recorder.entries(after: mark).map(\.text).filter { $0.hasPrefix("UPDATE") }
        _ = spin(10, until: { !orders.loading })
        check(orders.error == nil, "bulk: the grouped UPDATE changed as many rows as it named: no warning")
        // A row deleted elsewhere between reading and saving: the grouped statement changes fewer rows, and says so.
        orders.edit(row: 3, col: status, value: "x")
        orders.edit(row: 5, col: status, value: "x")
        _ = SelfTestBackup.sqliteExec(path, "DELETE FROM orders WHERE id = 1006")
        ws.applyPending()
        _ = spin(10, until: { !ws.applying && ws.pendingChanges.isEmpty && !orders.loading && orders.error != nil })
        check(orders.error == String(format: L("An update meant for %d rows changed %d."), 2, 1),
              "bulk: a grouped UPDATE that changed fewer rows than it named warns (\(orders.error ?? "nil"))")
        check(sent.count == 2, "bulk: the query log has one UPDATE for the three rows and one for the other (\(sent))")
    }

    // MARK: live

    @MainActor
    static func live(_ c: ConnectionConfig, tag: String, _ check: (Bool, String) -> Void) {
        guard let s: DBSession = SelfTestBackup.wait(30, { try? await BackupJob.open(c, database: c.database) }) ?? nil, let d = s.sql else {
            check(false, "\(tag): connected"); return
        }
        let pg = c.kind == .postgres
        let a = "niu_test_fk_a", b = "niu_test_fk_b"
        @discardableResult func exec(_ sql: String) -> String? {
            let r: String?? = SelfTestBackup.wait(60) {
                do { _ = try await s.perform { try d.execute(sql) }; return nil } catch { return error.localizedDescription }
            }
            return r ?? "timed out"
        }
        func cleanUp() {
            if pg { exec("DROP SCHEMA IF EXISTS \(b) CASCADE"); exec("DROP SCHEMA IF EXISTS \(a) CASCADE") }
            else { exec("DROP DATABASE IF EXISTS \(b)"); exec("DROP DATABASE IF EXISTS \(a)") }
        }
        cleanUp()
        defer { cleanUp(); s.close() }
        let text = pg ? "text" : "varchar(40)", eng = pg ? "" : " ENGINE=InnoDB"
        let ddl = [
            pg ? "CREATE SCHEMA \(a)" : "CREATE DATABASE \(a)",
            pg ? "CREATE SCHEMA \(b)" : "CREATE DATABASE \(b)",
            "CREATE TABLE \(a).customers (id integer PRIMARY KEY, name \(text))\(eng)",
            "CREATE TABLE \(a).parents (a integer, b \(text), label \(text), PRIMARY KEY (a, b))\(eng)",
            "CREATE TABLE \(b).orders (id integer PRIMARY KEY, customer_id integer, status \(text), total numeric(10,2), CONSTRAINT order_customer FOREIGN KEY (customer_id) REFERENCES \(a).customers (id))\(eng)",
            "CREATE TABLE \(b).invoices (id integer PRIMARY KEY, order_id integer UNIQUE, CONSTRAINT invoice_order FOREIGN KEY (order_id) REFERENCES \(b).orders (id))\(eng)",
            "CREATE TABLE \(b).refunds (id integer PRIMARY KEY, order_id integer, CONSTRAINT refund_order FOREIGN KEY (order_id) REFERENCES \(b).orders (id), CONSTRAINT refund_invoice FOREIGN KEY (order_id) REFERENCES \(b).invoices (order_id))\(eng)",
            "CREATE TABLE \(b).children (id integer PRIMARY KEY, pb \(text), pa integer, CONSTRAINT child_parent FOREIGN KEY (pa, pb) REFERENCES \(a).parents (a, b))\(eng)",
            "INSERT INTO \(a).customers VALUES (1, 'Anna'), (2, 'Marc'), (3, 'Laia')",
            "INSERT INTO \(a).parents VALUES (1, 'x', 'one-x'), (1, 'y', 'one-y'), (2, 'x', 'two-x')",
            "INSERT INTO \(b).orders VALUES (1, 1, 'paid', 10), (2, 2, 'shipped', 20), (3, 3, 'pending', 30), (4, 1, 'paid', 40), (5, 2, 'refunded', 50), (6, NULL, 'pending', 5)",
            "INSERT INTO \(b).invoices VALUES (1, 1), (2, 2)",
            "INSERT INTO \(b).refunds VALUES (1, 2)",
            "INSERT INTO \(b).children VALUES (1, 'y', 1), (2, 'x', 2)",
        ]
        var failed: String?
        for st in ddl where failed == nil { failed = exec(st) }
        check(failed == nil, "\(tag): two throwaway \(pg ? "schemas" : "databases") made (\(failed ?? "ok"))")
        guard failed == nil else { return }

        func load(_ schema: String, _ t: String) -> TableForeignKeys? {
            SelfTestBackup.wait(30) { try? await s.perform { try ForeignKeyCatalog.load(d, kind: c.kind, table: TableRef(schema: schema, name: t)) } } ?? nil
        }
        let ord = load(b, "orders"), cust = load(a, "customers"), ref = load(b, "refunds"), ch = load(b, "children")
        check(ord?.outgoing.map { "\($0.name)>\($0.refTable.id)\($0.refColumns)" } == ["order_customer>\(a).customers[\"id\"]"]
              && ord?.incoming.map(\.name).sorted() == ["invoice_order", "refund_order"],
              "\(tag): orders has its key into the other \(pg ? "schema" : "database") and is referenced by invoices and refunds (\(ord.map { $0.outgoing.map(\.id) + $0.incoming.map(\.id) } ?? []))")
        check(cust?.incoming.map { "\($0.table.id)\($0.columns)" } == ["\(b).orders[\"customer_id\"]"], "\(tag): customers is referenced across \(pg ? "schemas" : "databases")")
        check(ref?.outgoing(column: "order_id").map(\.name).sorted() == ["refund_invoice", "refund_order"], "\(tag): a column in two keys has both")
        check(ch?.outgoing.first?.columns == ["pa", "pb"] && ch?.outgoing.first?.refColumns == ["a", "b"], "\(tag): composite key in key order (\(ch?.outgoing.map(\.id) ?? []))")

        // Navigation through the table tabs: what a link opens shows exactly the expected rows.
        func open(_ t: TableRef, link: [LinkFilter.Condition]? = nil) -> TableTabModel? {
            let m = TableTabModel(session: s, driver: d, table: t, link: link)
            return spin(30, until: { !m.loading && (!m.grid.columns.isEmpty || m.error != nil) }) ? m : nil
        }
        final class Box { var link: LinkFilter? }
        let got = Box()
        guard let orders = open(TableRef(schema: b, name: "orders")) else { check(false, "\(tag): orders tab"); return }
        _ = spin(10, until: { !orders.foreignKeys.isEmpty })
        orders.follow = { got.link = $0 }
        let cid = orders.grid.columns.firstIndex { $0.name == "customer_id" } ?? -1
        orders.linkItems(row: 1, col: cid, direction: .outgoing).first?.action()
        if let l = got.link, let target = open(l.table, link: l.conditions) {
            check(target.table == TableRef(schema: a, name: "customers") && target.grid.rows.count == 1 && target.grid.rows.first?.first == "2",
                  "\(tag): following orders.customer_id shows customer 2 alone (\(target.applied?.sql ?? "nil"))")
            got.link = nil
            target.follow = { got.link = $0 }
            _ = spin(10, until: { !target.foreignKeys.isEmpty })
            target.linkItems(row: 0, col: 0, direction: .incoming).first?.action()
            if let back = got.link, let rows = open(back.table, link: back.conditions) {
                check(rows.grid.rows.compactMap { $0.first ?? nil } == ["2", "5"], "\(tag): customer 2's orders are 2 and 5")
            } else { check(false, "\(tag): referencing rows open") }
        } else { check(false, "\(tag): the link opens customers (\(orders.error ?? ""))") }
        got.link = nil
        if let children = open(TableRef(schema: b, name: "children")) {
            _ = spin(10, until: { !children.foreignKeys.isEmpty })
            children.follow = { got.link = $0 }
            children.linkItems(row: 0, col: children.grid.columns.firstIndex { $0.name == "pa" }, direction: .outgoing).first?.action()
            let parent = got.link.flatMap { open($0.table, link: $0.conditions) }
            check(parent?.grid.rows.count == 1 && parent?.grid.rows.first?[2] == "one-y", "\(tag): a composite key opens its one parent")
        }

        // Bulk update: three rows, one column, one statement; the rest of the table untouched.
        func dump() -> [String] {
            let r: [[Cell]]? = SelfTestBackup.wait(30) { try? await s.perform { try d.query("SELECT id, customer_id, status, total FROM \(b).orders ORDER BY id").rows } } ?? nil
            return (r ?? []).map { $0.map { $0 ?? "NULL" }.joined(separator: "|") }
        }
        let before = dump()
        guard let bulk = open(TableRef(schema: b, name: "orders")), bulk.grid.rows.count == 6 else { check(false, "\(tag): bulk tab"); return }
        let status = bulk.grid.columns.firstIndex { $0.name == "status" } ?? -1
        for r in [0, 2, 4] { bulk.edit(row: r, col: status, value: "archived") }
        let st = bulk.pendingStatements()
        let q = d.dialect.quoteIdent
        check(st == ["UPDATE \(d.dialect.qualified(TableRef(schema: b, name: "orders"))) SET \(q("status")) = 'archived' WHERE \(q("id")) IN ('1', '3', '5')"],
              "\(tag): the bulk edit is one UPDATE of the status column (\(st))")
        bulk.commit()
        _ = spin(30, until: { !bulk.hasChanges && !bulk.loading })
        let after = dump()
        let expected = before.enumerated().map { i, line -> String in
            guard [0, 2, 4].contains(i) else { return line }
            var p = line.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            p[2] = "archived"
            return p.joined(separator: "|")
        }
        check(after == expected && after != before, "\(tag): only the three selected rows changed, only their status (\(after))")
    }
}
