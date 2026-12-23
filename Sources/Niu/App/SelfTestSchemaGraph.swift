import Foundation
import CoreGraphics

/// The Schema Map's logic (`SchemaGraph`, `SchemaJoin`, `SchemaLayout`): the graph a database's foreign keys make, a
/// table's neighbourhood, the paths between two tables, the JOINs that follow a path and the map's layout; then every
/// key of a SQLite file in a temporary folder read at once (`ForeignKeyCatalog.loadAll`) and a map's model on it.
enum SelfTestSchemaGraph {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        graph(check)
        joins(check)
        layout(check)
        sqlite(check)
    }

    private static func fk(_ name: String, _ table: String, _ cols: [String], _ ref: String, _ refCols: [String], schema: String? = nil) -> ForeignKey {
        ForeignKey(name: name, table: TableRef(schema: schema, name: table), columns: cols,
                   refTable: TableRef(schema: schema, name: ref), refColumns: refCols)
    }

    /// An invented shop: orders in the middle, an audit column on two tables, a composite key, a self-reference, two
    /// keys from one column and a table with no relation.
    private static func shop(schema: String? = nil) -> SchemaGraph {
        let names = ["customers", "orders", "order_items", "products", "invoices", "refunds", "employees", "users", "shipments", "settings"]
        let keys = [
            fk("orders_customer", "orders", ["customer_id"], "customers", ["id"], schema: schema),
            fk("items_order", "order_items", ["order_id"], "orders", ["id"], schema: schema),
            fk("items_product", "order_items", ["product_id"], "products", ["id"], schema: schema),
            fk("invoices_order", "invoices", ["order_id"], "orders", ["id"], schema: schema),
            fk("refunds_order", "refunds", ["order_id"], "orders", ["id"], schema: schema),
            fk("refunds_invoice", "refunds", ["order_id"], "invoices", ["order_id"], schema: schema),
            fk("employees_manager", "employees", ["manager_id"], "employees", ["id"], schema: schema),
            fk("orders_author", "orders", ["created_by"], "users", ["id"], schema: schema),
            fk("products_author", "products", ["created_by"], "users", ["id"], schema: schema),
            fk("shipments_item", "shipments", ["order_id", "line_no"], "order_items", ["order_id", "line_no"], schema: schema),
            // Read twice (a catalog that lists a key from both of its tables): kept once.
            fk("orders_customer", "orders", ["customer_id"], "customers", ["id"], schema: schema),
            // Broken rows are left out.
            fk("broken", "orders", ["a", "b"], "customers", ["id"], schema: schema),
            fk("empty", "orders", [], "customers", [], schema: schema),
        ]
        return SchemaGraph(tables: names.map { TableRef(schema: schema, name: $0) }, foreignKeys: keys)
    }

    static func graph(_ check: (Bool, String) -> Void) {
        let g = shop()
        check(g.tables.count == 10 && g.relations.count == 10, "schema map: a key read twice is one relation, a broken one none (\(g.relations.count))")
        check(g.degree("orders") == 5 && g.degree("employees") == 1 && g.neighbours(of: "employees").isEmpty && g.degree("settings") == 0
              && g.selfReferences(of: g.index("employees") ?? 0).count == 1,
              "schema map: a self-reference counts for its table and leads nowhere")
        check(g.neighbours(of: "refunds") == ["orders", "invoices"] && g.mostConnected == "orders",
              "schema map: two keys to the same table are one neighbour; the most connected table is found")

        let near = g.neighbourhood(of: "orders", hops: 1)
        check(near.levels == [SchemaLevel(id: "orders", level: 0), SchemaLevel(id: "customers", level: -1), SchemaLevel(id: "users", level: -1),
                              SchemaLevel(id: "invoices", level: 1), SchemaLevel(id: "order_items", level: 1), SchemaLevel(id: "refunds", level: 1)]
              && !near.truncated,
              "schema map: one relation away, the referenced tables at the left and the referencing ones at the right (\(near.levels))")
        let far = Dictionary(uniqueKeysWithValues: g.neighbourhood(of: "orders", hops: 2).levels.map { ($0.id, $0.level) })
        check(far["products"] == -2 && far["shipments"] == 2 && far.count == 8 && far["settings"] == nil && far["employees"] == nil,
              "schema map: two relations away keeps the side of the table it came through (\(far))")
        let cut = g.neighbourhood(of: "orders", hops: 3, cap: 3)
        check(cut.levels.count == 3 && cut.truncated, "schema map: a neighbourhood stops at its cap and says so")
        check(g.neighbourhood(of: "nope", hops: 2).levels.isEmpty && g.neighbourhood(of: "settings", hops: 3).levels.map(\.id) == ["settings"],
              "schema map: a table without relations is alone on its map")
        check(g.hidden(of: "orders", visible: ["orders", "customers", "users"]) == ["order_items", "invoices", "refunds"],
              "schema map: the relations off the map are counted")

        // A hub is shown but not opened by itself.
        let many = (0..<40).map { "leaf\($0)" }
        let hub = SchemaGraph(tables: [TableRef(name: "a"), TableRef(name: "hub")] + many.map { TableRef(name: $0) },
                              foreignKeys: [fk("a_hub", "a", ["hub_id"], "hub", ["id"])] + many.map { fk($0, $0, ["hub_id"], "hub", ["id"]) })
        check(hub.neighbourhood(of: "a", hops: 3).levels.map(\.id) == ["a", "hub"] && hub.neighbourhood(of: "hub", hops: 1).levels.count == 42,
              "schema map: a table with very many relations is not opened unless it is the focus")

        let found = g.paths(from: "customers", to: "products")
        check(found.paths.count == 2 && !found.truncated
              && g.describe(found.paths[0]) == "customers ← orders (customer_id) ← order_items (order_id) (product_id) → products"
              && found.paths[0].cost == 3 && found.paths[1].cost == 4
              && g.describe(found.paths[1], columns: false) == "customers ← orders → users ← products",
              "schema map: the plain path comes before the one through audit columns (\(found.paths.map { g.describe($0) }))")
        check(g.tables(on: found.paths[0]).map { g.tables[$0].id } == ["customers", "orders", "order_items", "products"],
              "schema map: a path lists its tables in order")
        let two = g.paths(from: "refunds", to: "orders")
        check(two.paths.map(\.steps.count) == [1, 2] && g.describe(two.paths[1], columns: false) == "refunds → invoices → orders",
              "schema map: the direct key first, then the way round (\(two.paths.map { g.describe($0) }))")
        let back = g.paths(from: "products", to: "customers")
        check(back.paths.count == 2 && g.describe(back.paths[0], columns: false) == "products ← order_items → orders → customers",
              "schema map: a path is found in either direction")
        check(g.paths(from: "settings", to: "orders").paths.isEmpty && g.paths(from: "orders", to: "orders").paths.isEmpty
              && g.paths(from: "orders", to: "nope").paths.isEmpty && g.paths(from: "employees", to: "orders").paths.isEmpty,
              "schema map: no path to an unrelated table, to itself or to a table that is not there")
        check(g.paths(from: "customers", to: "products", limit: 1).paths.count == 1 && g.paths(from: "customers", to: "products", limit: 1).truncated,
              "schema map: more paths than the limit are said to be there")

        // A chain of eight tables: six relations are found, seven are too far.
        let chain = SchemaGraph(tables: (1...8).map { TableRef(name: "t\($0)") },
                                foreignKeys: (1...7).map { fk("k\($0)", "t\($0)", ["next"], "t\($0 + 1)", ["id"]) })
        check(chain.paths(from: "t1", to: "t7").paths.map(\.steps.count) == [6] && chain.paths(from: "t1", to: "t8").paths.isEmpty
              && chain.paths(from: "t8", to: "t2").paths.map(\.steps.count) == [6],
              "schema map: paths stop at six relations")

        // A grid of tables has very many paths: the search gives up within its budget instead of listing them all.
        var gridKeys: [ForeignKey] = []
        for r in 0..<7 { for c in 0..<7 {
            if c < 6 { gridKeys.append(fk("h\(r)_\(c)", "g\(r)_\(c)", ["right"], "g\(r)_\(c + 1)", ["id"])) }
            if r < 6 { gridKeys.append(fk("v\(r)_\(c)", "g\(r)_\(c)", ["down"], "g\(r + 1)_\(c)", ["id"])) }
        } }
        let grid = SchemaGraph(tables: [], foreignKeys: gridKeys)
        let started = Date()
        let tangled = grid.paths(from: "g0_0", to: "g3_3", budget: 2_000)
        check(tangled.truncated && tangled.paths.count == 12 && tangled.paths.allSatisfy { $0.steps.count == 6 } && Date().timeIntervalSince(started) < 1,
              "schema map: a tangle of paths is cut short, the shortest kept (\(tangled.paths.count))")

        let audit = { (c: String) in SchemaRelation(name: "", from: TableRef(name: "a"), columns: [c], to: TableRef(name: "b"), refColumns: ["id"]).isAudit }
        check(audit("created_by") && audit("CreatedById") && audit("updated_by_id") && audit("LastModifiedBy") && !audit("customer_id") && !audit("id")
              && !audit("standby"),
              "schema map: the columns that say who touched a row are known")
    }

    static func joins(_ check: (Bool, String) -> Void) {
        check(SchemaJoin.aliases(["orders", "order_items", "orders", "organization_roles", "123", "Sales Header", "x"]) == ["o", "oi", "o2", "or2", "t", "sh", "x"],
              "schema map: aliases are initials, numbered when taken or a keyword (\(SchemaJoin.aliases(["orders", "order_items", "orders", "organization_roles", "123", "Sales Header", "x"])))")
        let g = shop(schema: "public")
        func path(_ a: String, _ b: String, _ i: Int = 0) -> SchemaPath { g.paths(from: "public." + a, to: "public." + b).paths[i] }
        check(SchemaJoin.sql(path("orders", "customers"), in: g, dialect: .postgres)
              == "SELECT *\nFROM \"public\".\"orders\" o\nJOIN \"public\".\"customers\" c ON c.\"id\" = o.\"customer_id\";",
              "schema map: a key followed to the table it references")
        check(SchemaJoin.sql(path("customers", "orders"), in: g, dialect: .sqlserver)
              == "SELECT *\nFROM [public].[customers] c\nJOIN [public].[orders] o ON o.[customer_id] = c.[id];",
              "schema map: a key followed back from the table it references, in SQL Server's quoting")
        check(SchemaJoin.sql(path("shipments", "order_items"), in: g, dialect: .mysql)
              == "SELECT *\nFROM `public`.`shipments` s\nJOIN `public`.`order_items` oi ON oi.`order_id` = s.`order_id` AND oi.`line_no` = s.`line_no`;",
              "schema map: a key of two columns joins on both")
        let long = SchemaJoin.sql(path("customers", "products"), in: g, dialect: .postgres) { t, c in t.name == "order_items" && c == "product_id" }
        check(long == """
            SELECT *
            FROM "public"."customers" c
            JOIN "public"."orders" o ON o."customer_id" = c."id"
            JOIN "public"."order_items" oi ON oi."order_id" = o."id"
            LEFT JOIN "public"."products" p ON p."id" = oi."product_id";
            """, "schema map: three joins, the last a LEFT JOIN for a key that may be NULL (\(long))")
        let left = SchemaJoin.sql(path("refunds", "orders", 1), in: g, dialect: .postgres) { _, c in c == "order_id" }
        check(left.components(separatedBy: "LEFT JOIN").count == 3 && !left.contains("\nJOIN"),
              "schema map: after a LEFT JOIN the joins that follow are LEFT JOINs too")
        let plain = shop()
        check(SchemaJoin.sql(plain.paths(from: "orders", to: "customers").paths[0], in: plain, dialect: .sqlite)
              == "SELECT *\nFROM \"orders\" o\nJOIN \"customers\" c ON c.\"id\" = o.\"customer_id\";",
              "schema map: a table without a schema is named alone")
    }

    static func layout(_ check: (Bool, String) -> Void) {
        let g = shop()
        let levels = g.neighbourhood(of: "orders", hops: 2).levels
        var heights: [String: CGFloat] = [:]
        for l in levels { heights[l.id] = SchemaLayout.nodeHeight(rows: l.id == "orders" ? 4 : 2) }
        let at = SchemaLayout.place(levels, heights: heights) { g.neighbours(of: $0) }
        func frame(_ id: String) -> CGRect { CGRect(origin: at[id] ?? .zero, size: CGSize(width: SchemaLayout.nodeWidth, height: heights[id] ?? 0)) }
        check(at.count == levels.count && frame("orders").midX == 0 && frame("orders").midY == 0, "schema map: the focused table is in the middle")
        check(frame("customers").maxX < frame("orders").minX && frame("products").maxX < frame("customers").minX
              && frame("order_items").minX > frame("orders").maxX && frame("shipments").minX > frame("order_items").maxX
              && frame("customers").minX == frame("users").minX,
              "schema map: one column of tables per level, referenced at the left, referencing at the right")
        let ids = levels.map(\.id)
        var overlap = false
        for (i, a) in ids.enumerated() { for b in ids.dropFirst(i + 1) where frame(a).intersects(frame(b)) { overlap = true } }
        check(!overlap, "schema map: no table is drawn over another")

        // A level too tall is folded into several columns.
        let many = [SchemaLevel(id: "f", level: 0)] + (0..<120).map { SchemaLevel(id: "n\($0)", level: 1) }
        let folded = SchemaLayout.place(many, heights: [:]) { _ in [] }
        let xs = Set(folded.filter { $0.key != "f" }.map(\.value.x))
        let tallest = folded.values.map(\.y).max() ?? 0
        check(xs.count == 5 && tallest < SchemaLayout.maxColumnHeight / 2 && folded.count == 121,
              "schema map: a level of 120 tables takes several columns (\(xs.count))")
        // The whole database: every key points to the left, the tables without relations under the rest.
        let all = g.layers()
        let depth = Dictionary(uniqueKeysWithValues: all.levels.map { ($0.id, $0.level) })
        check(depth["customers"] == 1 && depth["users"] == 1 && depth["orders"] == 2 && depth["products"] == 2 && depth["invoices"] == 3
              && depth["order_items"] == 3 && depth["refunds"] == 4 && depth["shipments"] == 4 && !all.truncated
              && all.loose == ["employees", "settings"],
              "schema map: the whole database in layers, a table past the furthest one it references (\(all.levels))")
        let whole = SchemaLayout.placeAll(all.levels, loose: all.loose, heights: [:]) { g.neighbours(of: $0) }
        func box(_ id: String) -> CGRect { CGRect(origin: whole[id] ?? .zero, size: CGSize(width: SchemaLayout.nodeWidth, height: SchemaLayout.headerHeight)) }
        var onTop = false
        for (i, a) in g.tables.enumerated() { for b in g.tables.dropFirst(i + 1) where box(a.id).intersects(box(b.id)) { onTop = true } }
        check(whole.count == 10 && !onTop && g.relations.allSatisfy { $0.isSelfReference || box($0.to.id).maxX < box($0.from.id).minX }
              && all.levels.allSatisfy { box($0.id).maxY < box("settings").minY } && box("employees").minY == box("settings").minY,
              "schema map: the whole database is placed with no table over another and the loose ones below")
        let ring = SchemaGraph(tables: [], foreignKeys: [fk("ab", "a", ["x"], "b", ["id"]), fk("bc", "b", ["x"], "c", ["id"]), fk("ca", "c", ["x"], "a", ["id"])])
        check(Set(ring.layers().levels.map(\.level)) == [1, 2, 3] && g.layers(cap: 3).truncated && g.layers(cap: 3).levels.count == 3,
              "schema map: a cycle of keys still gets its layers, and a cap is said")
        check(SchemaLayout.nodeHeight(rows: 0) == SchemaLayout.headerHeight && SchemaLayout.nodeHeight(rows: 3) > SchemaLayout.headerHeight + 3 * SchemaLayout.rowHeight,
              "schema map: a table is as tall as its title and its columns")
    }

    static let sqliteSchema = """
        CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT NOT NULL, city TEXT);
        CREATE TABLE products (id INTEGER PRIMARY KEY, title TEXT NOT NULL, price REAL);
        CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES Customers(id), status TEXT);
        CREATE TABLE order_items (order_id INTEGER NOT NULL REFERENCES orders(id), line_no INTEGER NOT NULL, product_id INTEGER NOT NULL REFERENCES products,
          qty INTEGER, PRIMARY KEY (order_id, line_no));
        CREATE TABLE shipments (id INTEGER PRIMARY KEY, order_id INTEGER, line_no INTEGER, sent_at TEXT,
          FOREIGN KEY (order_id, line_no) REFERENCES order_items (order_id, line_no));
        CREATE TABLE categories (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES categories(id), name TEXT);
        CREATE TABLE notes (id INTEGER PRIMARY KEY, body TEXT);
        """

    /// Every key of a SQLite file in one read, and a map's model on it: its focus, its columns, a path and its SQL.
    @MainActor
    static func sqlite(_ check: (Bool, String) -> Void) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("niu-schema-map-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("map.db").path
        FileManager.default.createFile(atPath: file, contents: nil)
        let d = SQLiteDriver(path: file)
        do {
            try d.connect()
            _ = try d.execute(sqliteSchema)
            let keys = try ForeignKeyCatalog.loadAll(d, kind: .sqlite, schema: nil)
            let g = SchemaGraph(tables: try d.tables(schema: nil).filter { $0.kind == .table }, foreignKeys: keys)
            check(keys.count == 5 && g.tables.count == 7 && g.relations.count == 5, "schema map sqlite: every key of the file in one read (\(keys.count))")
            check(g.relations.contains { $0.from.name == "orders" && $0.to.name == "customers" && $0.refColumns == ["id"] }
                  && g.relations.contains { $0.from.name == "order_items" && $0.to.name == "products" && $0.refColumns == ["id"] }
                  && g.relations.contains { $0.columns == ["order_id", "line_no"] && $0.refColumns == ["order_id", "line_no"] }
                  && g.relations.contains { $0.isSelfReference && $0.from.name == "categories" },
                  "schema map sqlite: the table's own case, a key without columns, a composite key and a self-reference")
            check(try ForeignKeyCatalog.loadAll(d, kind: .csv, schema: nil).isEmpty && ForeignKeyCatalog.loadAll(d, kind: .bigquery, schema: nil).isEmpty,
                  "schema map: an engine without foreign keys gives none")
            d.close()
        } catch { check(false, "schema map sqlite: set-up (\(error))"); return }

        var c = ConnectionConfig()
        c.name = "Selftest schema map"; c.kind = .sqlite; c.filePath = file
        let s = DBSession(config: c)
        defer { s.close() }
        guard SelfTestBackup.wait(15, { do { try await s.connect(); return true } catch { return false } }) == true, let driver = s.sql else {
            check(false, "schema map sqlite: connects"); return
        }
        let m = SchemaMapModel(session: s, driver: driver, kind: .sqlite, space: nil, focus: "orders")
        m.viewSize = CGSize(width: 1000, height: 700)
        func settle(_ done: @escaping @MainActor () -> Bool) -> Bool {
            SelfTestBackup.wait(10) { while !done() { try? await Task.sleep(nanoseconds: 10_000_000) }; return true } == true
        }
        // Without a database on screen the model has no list of tables: the keys' own tables make the graph.
        guard settle({ m.loaded && m.columns.count >= 3 }) else { check(false, "schema map model: reads the keys and the columns"); return }
        check(m.focus == "orders" && m.visible == ["orders", "customers", "order_items"] && m.selection == "orders",
              "schema map model: opens on the table asked for, with its relations (\(m.visible))")
        check(m.rows(of: "orders").map(\.name) == ["id", "customer_id"] && m.rows(of: "orders")[0].primary && m.rows(of: "orders")[1].foreign
              && m.rows(of: "order_items").map(\.name) == ["order_id", "line_no", "product_id"],
              "schema map model: a table shows its key columns (\(m.rows(of: "orders").map(\.name)))")
        m.columnMode = .all
        check(m.rows(of: "orders").map(\.name) == ["id", "customer_id", "status"], "schema map model: or all of them")
        m.columnMode = .none
        check(m.rows(of: "orders").isEmpty && m.height(of: "orders") == SchemaLayout.headerHeight, "schema map model: or its name alone")
        m.columnMode = .keys
        check(m.scale <= 1 && m.scale > 0.3, "schema map model: the map is fitted to its view (\(m.scale))")
        m.hops = 2
        check(Set(m.visible) == ["orders", "customers", "order_items", "products", "shipments"], "schema map model: a longer reach brings more tables (\(m.visible))")
        m.hops = 1
        m.expand("order_items")
        check(Set(m.visible) == ["orders", "customers", "order_items", "products", "shipments"], "schema map model: a table's relations are opened by hand")
        m.hide("products")
        check(!m.visible.contains("products") && m.visible.contains("shipments"), "schema map model: a table is hidden")
        m.hide("orders")
        check(m.visible.contains("orders"), "schema map model: the focused table stays")
        let before = m.positions["customers"] ?? .zero
        m.move("customers", to: CGPoint(x: before.x - 50, y: before.y + 40))
        m.expand("orders")
        check(m.positions["customers"] == CGPoint(x: before.x - 50, y: before.y + 40), "schema map model: a table moved by hand stays where it was put")

        m.pathFrom = "customers"; m.pathTo = "products"
        m.findPaths()
        guard settle({ m.columns["products"] != nil }) else { check(false, "schema map model: reads the path's columns"); return }
        check(m.showPaths && m.paths.count == 1 && m.pathIndex == 0 && m.visible.contains("products"),
              "schema map model: a path is found and its tables come on the map (\(m.visible))")
        check(m.shownPath.map(m.sql) == """
            SELECT *
            FROM "customers" c
            JOIN "orders" o ON o."customer_id" = c."id"
            JOIN "order_items" oi ON oi."order_id" = o."id"
            JOIN "products" p ON p."id" = oi."product_id";
            """,
              "schema map model: the path's SQL, in the connection's dialect (\(m.shownPath.map(m.sql) ?? ""))")
        m.swapPath()
        check(m.pathFrom == "products" && m.paths.first.map { m.graph.describe($0, columns: false) } == "products ← order_items → orders → customers",
              "schema map model: the two tables swap")
        let swapped = m.shownPath.map(m.sql) ?? ""
        check(swapped.contains("LEFT JOIN \"customers\" c ON c.\"id\" = o.\"customer_id\"") && swapped.contains("\nJOIN \"orders\" o ON o.\"id\" = oi.\"order_id\""),
              "schema map model: a key that may be NULL is a LEFT JOIN (\(swapped))")
        m.pathTo = "notes"
        m.findPaths()
        check(m.paths.isEmpty && m.pathIndex == nil && m.showPaths, "schema map model: no path to an unrelated table")
        m.closePaths()
        check(!m.showPaths && m.shownPath == nil, "schema map model: the paths close")
        m.setFocus("categories")
        check(m.visible == ["categories"] && m.rows(of: "categories").contains { $0.name == "parent_id" && $0.foreign },
              "schema map model: a table that references itself shows its key")

        // No list of tables here, so the unrelated `notes` is not in the graph; `categories` only references itself.
        m.whole = true
        guard settle({ m.columns.count == 6 }) else { check(false, "schema map model: reads every table's columns"); return }
        let frames = m.visible.compactMap { m.frame(of: $0) }
        var over = false
        for (i, a) in frames.enumerated() { for b in frames.dropFirst(i + 1) where a.intersects(b) { over = true } }
        func x(_ id: String) -> CGFloat { m.positions[id]?.x ?? 0 }
        check(m.visible.count == 6 && frames.count == 6 && !over && x("customers") < x("orders") && x("orders") < x("order_items")
              && x("order_items") < x("shipments") && (m.frame(of: "categories")?.minY ?? 0) > (m.frame(of: "shipments")?.maxY ?? 0),
              "schema map model: the whole database on the map (\(m.visible))")
        m.hide("orders")
        check(!m.visible.contains("orders") && m.visible.count == 5, "schema map model: any table is hidden from the whole database")
        m.setFocus("orders")
        check(!m.whole && m.focus == "orders" && m.visible == ["orders", "customers", "order_items"], "schema map model: focusing a table leaves the whole view")
        s.close()
        let small = DBSession(config: c)
        defer { small.close() }
        guard SelfTestBackup.wait(15, { do { try await small.connect(); return true } catch { return false } }) == true, let again = small.sql else {
            check(false, "schema map sqlite: connects again"); return
        }
        let w = SchemaMapModel(session: small, driver: again, kind: .sqlite, space: nil)
        check(settle({ w.loaded }) && w.whole && w.visible.count == 6, "schema map model: a small database opens whole when no table is asked for")
    }
}
