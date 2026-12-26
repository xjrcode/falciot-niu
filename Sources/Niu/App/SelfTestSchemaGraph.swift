import FalciotBusinessCentral
import Foundation
import AppKit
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
        flow(check)
        sources(check)
        sqlite(check)
    }

    /// The dots on the marked relations: by a line's length, one a line for a table with many, and never past the cap.
    @MainActor private static func flow(_ check: (Bool, String) -> Void) {
        let straight = SchemaCurve(start: .zero, control1: CGPoint(x: 100, y: 0), control2: CGPoint(x: 200, y: 0), end: CGPoint(x: 300, y: 0))
        check(abs(straight.length - 300) < 0.5 && straight.reversed.start == straight.end && straight.reversed.reversed == straight, "schema flow: a curve's length and the way back")
        check(SchemaMapFlow.dots([20, 130, 520]) == [1, 1, 4], "schema flow: more dots on a longer line")
        check(SchemaMapFlow.dots(Array(repeating: 520, count: 50)) == Array(repeating: 1, count: 50), "schema flow: one dot a line when there are many")
        check(SchemaMapFlow.dots(Array(repeating: 520, count: 400)).reduce(0, +) == SchemaMapFlow.dotCap, "schema flow: the cap of dots")
        let under = straight.path(under: 8).boundingBox
        check(under.minX == -8 && under.maxX == 308, "schema flow: a dot starts and ends under the tables (\(under))")
        let track = SchemaTrack(straight, under: 8)
        check(abs(track.length - 316) < 0.5 && track.point(at: -5).x == -8 && abs(track.point(at: 158).x - 150) < 0.5 && track.point(at: 999).x == 308
              && track.t(at: 4) == 0 && track.t(at: 312) == 1 && abs(straight.upTo(track.t(at: 108)).end.x - track.point(at: 108).x) < 0.5,
              "schema flow: the place of a dot by its distance")
        let tips = (0...50).map { SchemaMapFlow.tip(CGFloat($0) / 50, length: 316, steady: 26) }
        check(tips.first == 0 && abs((tips.last ?? 0) - 316) < 0.01 && zip(tips, tips.dropFirst()).allSatisfy { $0 < $1 },
              "schema flow: a line's tip goes from one table to the other and never back")
        check(abs((tips[50] - tips[49]) * 50 - 26) < 20 && tips[26] - tips[25] > 3 * (tips[50] - tips[49]),
              "schema flow: the tip arrives at the pace the dots go on with")
        var m = SchemaMapFlow.Motion(dots: 2, time: 4, draws: 10...10.5)
        check(m.rounds(of: 0, at: 10.5) == 1 && m.rounds(of: 1, at: 10.5) == 0.5, "schema flow: when a line is drawn its first dot has arrived and the others are spread behind it")
        m.change(time: 6, now: 10.2)
        check(abs(m.rounds(of: 1, at: 10.5) - 0.5) < 1e-9, "schema flow: a table dragged while the lines draw themselves")
        let was = m.rounds(of: 1, at: 13)
        m.change(time: 2, now: 13)
        check(abs(m.rounds(of: 1, at: 13) - was) < 1e-9 && abs(m.rounds(of: 1, at: 14) - was - 0.5) < 1e-9,
              "schema flow: a line that changes its length keeps its dots where they are, at the same pace")
        let late = SchemaMapFlow.Motion(dots: 2, time: 4, left: 20)
        check(late.rounds(of: 0, at: 20) == 0 && late.rounds(of: 1, at: 21) < 0 && late.rounds(of: 1, at: 22) == 0, "schema flow: on a line that comes later the dots leave one after another")
        check(SchemaMapFlow.stepTime(1) == 0.35 && SchemaMapFlow.stepTime(30) * 30 <= 1.51, "schema flow: a long path draws itself in a second and a half")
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
              && found.paths[0].cost == 3 && abs(found.paths[1].cost - 4.28) < 0.001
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

        // A level left empty (its tables hidden) does not leave the ones past it unplaced.
        let gap = SchemaLayout.place([SchemaLevel(id: "f", level: 0), SchemaLevel(id: "far", level: 2), SchemaLevel(id: "back", level: -2)], heights: [:]) { _ in [] }
        check(gap.count == 3 && (gap["far"]?.x ?? 0) > SchemaLayout.nodeWidth / 2 && (gap["back"]?.x ?? 0) < -SchemaLayout.nodeWidth,
              "schema map: the tables past an empty level are placed (\(gap.count) of 3)")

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
        let diagram = SchemaMapExport.text(.mermaid, m)
        check(diagram.hasPrefix("erDiagram\n    orders {\n        integer id PK\n        integer customer_id FK\n    }\n")
              && diagram.contains("\n    orders }o--|| customers : \"customer_id\"\n") && diagram.contains("\n    order_items }o--|| orders : \"order_id\"\n")
              && !diagram.contains("products"),
              "schema map export: Mermaid has the map's tables, their key columns and relations (\(diagram))")
        let oddTables = [SchemaExportTable(id: "a", name: "Sales Header", rows: [SchemaNodeRow(name: "No.", type: "NVARCHAR(20)", primary: true, foreign: false, notNull: true)]),
                         SchemaExportTable(id: "b", name: "Sales_Header", rows: []), SchemaExportTable(id: "c", name: "1st", rows: [])]
        let odd = SchemaMapExport.mermaid(tables: oddTables, relations: [SchemaExportRelation(from: "b", to: "a", columns: [], refColumns: [])])
        check(odd == "erDiagram\n    Sales_Header[\"Sales Header\"] {\n        nvarchar_20 No_ PK \"No.\"\n    }\n    Sales_Header_2[\"Sales_Header\"]\n    t_1st[\"1st\"]\n    Sales_Header_2 }o--|| Sales_Header : \"references\"\n",
              "schema map export: names Mermaid cannot take get a word of their own and keep the real one beside it (\(odd))")
        let lines = [SchemaExportTable(id: "h", name: "header", rows: [SchemaNodeRow(name: "id", type: "INTEGER", primary: true, foreign: false, notNull: true)]),
                     SchemaExportTable(id: "l", schema: "sales", name: "order line", rows: [
                        SchemaNodeRow(name: "order_id", type: "INTEGER", primary: true, foreign: true, notNull: true),
                        SchemaNodeRow(name: "line_no", type: "INTEGER", primary: true, foreign: false, notNull: true),
                        SchemaNodeRow(name: "note", type: "character varying", primary: false, foreign: false)]),
                     SchemaExportTable(id: "x", name: "unread", rows: [])]
        let keys = [SchemaExportRelation(from: "l", to: "h", columns: ["order_id"], refColumns: ["id"]), SchemaExportRelation(from: "x", to: "h", columns: ["h"], refColumns: ["id"])]
        let dbml = SchemaMapExport.dbml(tables: lines, relations: keys)
        check(dbml == "Table \"header\" {\n  \"id\" integer [pk]\n}\n\nTable \"sales\".\"order line\" {\n  \"order_id\" integer [not null]\n  \"line_no\" integer [not null]\n  \"note\" \"character varying\"\n\n  indexes {\n    (\"order_id\", \"line_no\") [pk]\n  }\n}\n\nTable \"unread\" {\n}\n\nRef: \"sales\".\"order line\".\"order_id\" > \"header\".\"id\"\nRef: \"unread\".\"h\" > \"header\".\"id\"\n",
              "schema map export: DBML with a key of several columns as an index and each relation as a Ref (\(dbml))")
        let ddl = SchemaMapExport.sql(tables: lines, relations: keys)
        check(ddl == "CREATE TABLE \"header\" (\n    \"id\" INTEGER NOT NULL,\n    PRIMARY KEY (\"id\")\n);\n\nCREATE TABLE \"sales\".\"order line\" (\n    \"order_id\" INTEGER NOT NULL,\n    \"line_no\" INTEGER NOT NULL,\n    \"note\" character varying,\n    PRIMARY KEY (\"order_id\", \"line_no\")\n);\n\n-- \"unread\": its columns are not known\n\nALTER TABLE \"sales\".\"order line\" ADD FOREIGN KEY (\"order_id\") REFERENCES \"header\" (\"id\");\n",
              "schema map export: SQL makes the tables and then their foreign keys, a table with no columns read as a comment (\(ddl))")
        let uml = SchemaMapExport.plantUML(tables: lines, relations: keys)
        check(uml == "@startuml\nhide circle\nskinparam linetype ortho\n\nentity \"header\" as header {\n  * id : integer <<PK>>\n}\n\nentity \"sales.order line\" as sales_order_line {\n  * order_id : integer <<PK>> <<FK>>\n  * line_no : integer <<PK>>\n  --\n  note : character varying\n}\n\nentity \"unread\" as unread {\n}\n\nsales_order_line }o--|| header : order_id\nunread }o--|| header : h\n@enduml\n",
              "schema map export: PlantUML entities with the key above the line (\(uml))")
        m.columnMode = .none
        let bare = SchemaMapExport.text(.sql, m), named = SchemaMapExport.text(.mermaid, m)
        m.columnMode = .keys
        check(bare.contains("CREATE TABLE \"orders\" (\n    \"id\" INTEGER NOT NULL,\n    \"customer_id\" INTEGER,\n    PRIMARY KEY (\"id\")\n);")
              && bare.contains("ALTER TABLE \"orders\" ADD FOREIGN KEY (\"customer_id\") REFERENCES \"customers\" (\"id\");") && !named.contains("{"),
              "schema map export: with no columns on the map SQL still brings the keys, and Mermaid the names alone (\(bare))")
        let pdf = SchemaMapExport.pdf(m), png = SchemaMapExport.png(m).flatMap { NSBitmapImageRep(data: $0) }
        // To look at what an export draws: NIU_SELFTEST_KEEP=<folder> leaves both files there.
        if let keep = ProcessInfo.processInfo.environment["NIU_SELFTEST_KEEP"] {
            try? pdf?.write(to: URL(fileURLWithPath: keep).appendingPathComponent("schema-map.pdf"))
            try? SchemaMapExport.png(m)?.write(to: URL(fileURLWithPath: keep).appendingPathComponent("schema-map.png"))
        }
        var inked = 0
        if let png { for x in stride(from: 0, to: png.pixelsWide, by: 7) { for y in stride(from: 0, to: png.pixelsHigh, by: 7) { if let c = png.colorAt(x: x, y: y), c.brightnessComponent < 0.6 { inked += 1 } } } }
        let whole = m.visible.compactMap { m.frame(of: $0) }.reduce(CGRect.null) { $0.union($1) }
        check((pdf.map { $0.count > 1000 && $0.prefix(4) == Data("%PDF".utf8) } ?? false)
              && png.map { $0.pixelsWide == Int((whole.width + 2 * SchemaMapExport.margin).rounded(.up)) * 2 && $0.pixelsHigh > 100 } == true && inked > 20
              && m.viewSize == CGSize(width: 1000, height: 700),
              "schema map export: the whole map as a PDF and as a PNG at two pixels a point, with something drawn on it and the tab's view untouched (\(png?.pixelsWide ?? 0), \(inked))")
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
        check(m.pathTables == ["customers", "orders", "order_items", "products"], "schema map model: the Focus list's first tables are the path's (\(m.pathTables))")
        check(m.showPaths && m.paths.count == 1 && m.pathIndex == 0 && m.visible.contains("products"),
              "schema map model: a path is found and its tables come on the map (\(m.visible))")
        check(m.shownPath.flatMap(m.sql) == """
            SELECT *
            FROM "customers" c
            JOIN "orders" o ON o."customer_id" = c."id"
            JOIN "order_items" oi ON oi."order_id" = o."id"
            JOIN "products" p ON p."id" = oi."product_id";
            """,
              "schema map model: the path's SQL, in the connection's dialect (\(m.shownPath.flatMap(m.sql) ?? ""))")
        m.swapPath()
        check(m.pathFrom == "products" && m.paths.first.map { m.graph.describe($0, columns: false) } == "products ← order_items → orders → customers",
              "schema map model: the two tables swap")
        let swapped = m.shownPath.flatMap(m.sql) ?? ""
        check(swapped.contains("LEFT JOIN \"customers\" c ON c.\"id\" = o.\"customer_id\"") && swapped.contains("\nJOIN \"orders\" o ON o.\"id\" = oi.\"order_id\""),
              "schema map model: a key that may be NULL is a LEFT JOIN (\(swapped))")
        m.pathTo = "notes"
        m.findPaths()
        check(m.paths.isEmpty && m.pathIndex == nil && m.showPaths, "schema map model: no path to an unrelated table")
        m.setPath(from: "customers")
        m.setPath(to: "notes")
        check(m.pathTo == "notes" && m.pathFrom == nil && !m.showPaths, "schema map model: picking an end out of reach starts a new pair")
        m.setPath(from: "customers"); m.setPath(to: "products")
        m.viewSize = CGSize(width: 420, height: 300)
        m.columnMode = .all
        m.fit()
        let boxes = m.visible.compactMap { m.frame(of: $0) }
        var piled = false
        for (i, a) in boxes.enumerated() { for b in boxes.dropFirst(i + 1) where a.intersects(b) { piled = true } }
        check(m.showPaths && m.compact && m.scale < SchemaMapModel.detailScale && !piled && boxes.allSatisfy { $0.height == SchemaLayout.headerHeight }
              && boxes.allSatisfy { $0.maxX * m.scale + m.offset.x <= 420 && $0.minX * m.scale + m.offset.x >= 0 },
              "schema map model: a path too big for its columns is seen whole as names, each box as tall as a name (\(m.scale))")
        m.columnMode = .keys
        check(!m.compact && m.scale >= SchemaMapModel.detailScale && (m.frame(of: "orders")?.height ?? 0) > SchemaLayout.headerHeight,
              "schema map model: asking for columns on a map of names makes it big enough to show them (\(m.scale))")
        m.fit()
        let names = m.compact
        m.closePaths()
        check(names && !m.compact && m.scale >= SchemaMapModel.detailScale && (m.frame(of: "orders")?.height ?? 0) > SchemaLayout.headerHeight,
              "schema map model: closing a path seen as names brings the columns back (\(m.scale))")
        m.findPaths()
        m.zoom(by: 1 / m.scale)
        check(!m.compact && (m.frame(of: "orders")?.height ?? 0) > SchemaLayout.headerHeight, "schema map model: zooming in brings the columns back")
        m.columnMode = .keys
        m.viewSize = CGSize(width: 1000, height: 700)
        m.pathTo = "notes"
        m.findPaths()
        m.closePaths()
        check(!m.showPaths && m.shownPath == nil && m.pathTables == [m.pathFrom, m.pathTo].compactMap { $0 }, "schema map model: the paths close, the two ends stay first in the Focus list")
        m.setPath(from: "customers"); m.setPath(to: "products")
        // The list of paths takes its width from the canvas: the whole path is still in sight.
        m.canvasSized(CGSize(width: 660, height: 700))
        let edges = m.visible.compactMap { m.frame(of: $0) }.map { ($0.minX * m.scale + m.offset.x, $0.maxX * m.scale + m.offset.x) }
        check(!edges.isEmpty && edges.allSatisfy { $0.0 >= 0 && $0.1 <= 660 }, "schema map model: a path fits beside its list (\(edges))")
        let kept = m.scale
        m.canvasSized(CGSize(width: 600, height: 700))
        check(m.scale == kept, "schema map model: another width later leaves the zoom alone")
        m.viewSize = CGSize(width: 1000, height: 700)
        m.clearPath()
        check(m.pathFrom == nil && m.pathTo == nil && m.paths.isEmpty && !m.showPaths && m.shownPath == nil, "schema map model: the path is cleared, both ends with it")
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
        m.columnMode = .all
        m.viewSize = CGSize(width: 300, height: 200)
        m.fit()
        let withColumns = m.scale
        m.columnMode = .none
        m.fit()
        check(withColumns == SchemaMapModel.detailScale && m.scale < SchemaMapModel.detailScale && (m.frame(of: "customers")?.minX ?? 0) * withColumns < 300,
              "schema map model: a map that shows columns is not fitted smaller than columns are drawn (\(withColumns), \(m.scale))")
        m.columnMode = .keys
        m.viewSize = CGSize(width: 1000, height: 700)
        m.selection = "shipments"
        check(m.current == "shipments", "schema map model: the whole view's table is the selected one")
        m.hide("orders")
        check(!m.visible.contains("orders") && m.visible.count == 5, "schema map model: any table is hidden from the whole database")
        m.setFocus("orders")
        check(!m.whole && m.focus == "orders" && m.current == "orders" && m.visible == ["orders", "customers", "order_items"],
              "schema map model: focusing a table leaves the whole view")
        s.close()
        let small = DBSession(config: c)
        defer { small.close() }
        guard SelfTestBackup.wait(15, { do { try await small.connect(); return true } catch { return false } }) == true, let again = small.sql else {
            check(false, "schema map sqlite: connects again"); return
        }
        let w = SchemaMapModel(session: small, driver: again, kind: .sqlite, space: nil)
        check(settle({ w.loaded }) && w.whole && w.visible.count == 6, "schema map model: a small database opens whole when no table is asked for")

        // An API's map: its relations and columns from the metadata it holds, and no SQL for a path.
        guard let catalog = graphCatalog else { check(false, "schema map api: the GraphQL fixture"); return }
        let api = SchemaMapSource(keys: { _ in SchemaMapSource.Keys(keys: GraphQLAPI.foreignKeys(catalog)) },
                                  columns: { t in (catalog.columns[t.name] ?? []).map { ColumnDef(name: $0.name, type: $0.type, nullable: true, isPrimaryKey: $0.name == "id", extra: "") } },
                                  dialect: nil)
        let a = SchemaMapModel(session: small, source: api, space: nil, focus: "orders")
        guard settle({ a.loaded && a.columns.count == 2 }) else { check(false, "schema map api: reads the relations and the columns"); return }
        check(a.visible == ["orders", "customers"] && a.rows(of: "orders").map(\.name) == ["id", "customer.id"] && a.rows(of: "orders")[1].foreign,
              "schema map api: a GraphQL list with the list its rows point at (\(a.visible), \(a.rows(of: "orders").map(\.name)))")
        a.pathFrom = "customers"; a.pathTo = "orders"
        a.findPaths()
        check(a.paths.count == 1 && a.shownPath != nil && a.shownPath.flatMap(a.sql) == nil, "schema map api: a path is drawn, with no SQL to write")
    }

    /// An invented GraphQL schema: orders point at their customer; warehouses at nothing.
    static var graphCatalog: GraphQLAPI.Catalog? {
        func named(_ n: String) -> [String: Any] { ["kind": "SCALAR", "name": n] }
        func object(_ n: String) -> [String: Any] { ["kind": "OBJECT", "name": n] }
        func list(_ n: String) -> [String: Any] { ["kind": "LIST", "ofType": object(n)] }
        func field(_ n: String, _ t: [String: Any]) -> [String: Any] { ["name": n, "type": t, "args": [] as [Any]] }
        let types: [[String: Any]] = [
            ["kind": "SCALAR", "name": "ID"], ["kind": "SCALAR", "name": "String"], ["kind": "SCALAR", "name": "Float"],
            ["kind": "OBJECT", "name": "Query", "fields": [field("orders", list("Order")), field("customers", list("Customer")), field("warehouses", list("Warehouse"))]],
            ["kind": "OBJECT", "name": "Order", "fields": [field("id", named("ID")), field("total", named("Float")), field("customer", object("Customer"))]],
            ["kind": "OBJECT", "name": "Customer", "fields": [field("id", named("ID")), field("name", named("String"))]],
            ["kind": "OBJECT", "name": "Warehouse", "fields": [field("id", named("ID")), field("name", named("String"))]],
        ]
        return GraphQLAPI.Schema(json: ["__schema": ["queryType": ["name": "Query"], "types": types]] as [String: Any]).map { GraphQLAPI.Catalog(schema: $0) }
    }

    /// An invented `$metadata` shaped as a published page with its lines: an order contains its lines, a line names its
    /// order by the document number (part of its own key) and, in another column, the order it was made from; orders
    /// and items both name a seller; notes belong to an order through a collection that names no property.
    static let documentsXML = """
    <?xml version="1.0" encoding="utf-8"?>
    <edmx:Edmx Version="4.0" xmlns:edmx="http://docs.oasis-open.org/odata/ns/edmx">
      <edmx:DataServices>
        <Schema Namespace="D" xmlns="http://docs.oasis-open.org/odata/ns/edm">
          <EntityType Name="order">
            <Key><PropertyRef Name="no"/></Key>
            <Property Name="no" Type="Edm.String" Nullable="false"/>
            <Property Name="sellerCode" Type="Edm.String"/>
            <NavigationProperty Name="lines" Type="Collection(D.line)" ContainsTarget="true"/>
            <NavigationProperty Name="notes" Type="Collection(D.note)"/>
            <NavigationProperty Name="sellerLink" Type="Collection(D.seller)">
              <ReferentialConstraint Property="sellerCode" ReferencedProperty="code"/>
            </NavigationProperty>
          </EntityType>
          <EntityType Name="line">
            <Key><PropertyRef Name="documentNo"/><PropertyRef Name="lineNo"/></Key>
            <Property Name="documentNo" Type="Edm.String" Nullable="false"/>
            <Property Name="lineNo" Type="Edm.Int32" Nullable="false"/>
            <Property Name="madeFromNo" Type="Edm.String"/>
            <Property Name="itemNo" Type="Edm.String"/>
            <NavigationProperty Name="madeFromLink" Type="Collection(D.order)">
              <ReferentialConstraint Property="madeFromNo" ReferencedProperty="no"/>
            </NavigationProperty>
            <NavigationProperty Name="documentLink" Type="Collection(D.order)">
              <ReferentialConstraint Property="documentNo" ReferencedProperty="no"/>
            </NavigationProperty>
            <NavigationProperty Name="itemLink" Type="Collection(D.item)">
              <ReferentialConstraint Property="itemNo" ReferencedProperty="no"/>
            </NavigationProperty>
          </EntityType>
          <EntityType Name="item">
            <Key><PropertyRef Name="no"/></Key>
            <Property Name="no" Type="Edm.String" Nullable="false"/>
            <Property Name="sellerCode" Type="Edm.String"/>
            <NavigationProperty Name="seller" Type="D.seller">
              <ReferentialConstraint Property="sellerCode" ReferencedProperty="code"/>
            </NavigationProperty>
            <NavigationProperty Name="stock" Type="Collection(D.stock)">
              <ReferentialConstraint Property="no" ReferencedProperty="itemNo"/>
            </NavigationProperty>
          </EntityType>
          <EntityType Name="seller">
            <Key><PropertyRef Name="code"/></Key>
            <Property Name="code" Type="Edm.String" Nullable="false"/>
          </EntityType>
          <EntityType Name="note">
            <Key><PropertyRef Name="id"/></Key>
            <Property Name="id" Type="Edm.Guid" Nullable="false"/>
          </EntityType>
          <EntityType Name="stock">
            <Key><PropertyRef Name="id"/></Key>
            <Property Name="id" Type="Edm.Guid" Nullable="false"/>
            <Property Name="itemNo" Type="Edm.String"/>
          </EntityType>
          <EntityContainer Name="default">
            <EntitySet Name="orders" EntityType="D.order"/>
            <EntitySet Name="lines" EntityType="D.line"/>
            <EntitySet Name="items" EntityType="D.item"/>
            <EntitySet Name="sellers" EntityType="D.seller"/>
            <EntitySet Name="notes" EntityType="D.note"/>
            <EntitySet Name="stock" EntityType="D.stock"/>
          </EntityContainer>
        </Schema>
      </edmx:DataServices>
    </edmx:Edmx>
    """

    /// How a `$metadata`'s navigation properties become relations, and which path comes first among those of one length.
    static func documents(_ check: (Bool, String) -> Void) {
        guard let csdl = CSDL.parse(Data(documentsXML.utf8)) else { check(false, "schema map odata: the documents fixture"); return }
        let found = BusinessCentralDriver.relations(in: csdl, webServices: false)
        func key(_ from: String, _ cols: [String], _ to: String, _ ref: [String]) -> ForeignKey? {
            found.keys.first { $0.table.name == from && $0.columns == cols && $0.refTable.name == to && $0.refColumns == ref }
        }
        let document = key("lines", ["documentNo"], "orders", ["no"]), madeFrom = key("lines", ["madeFromNo"], "orders", ["no"])
        check(document != nil && madeFrom != nil && key("lines", ["itemNo"], "items", ["no"]) != nil && key("orders", ["sellerCode"], "sellers", ["code"]) != nil
              && key("items", ["sellerCode"], "sellers", ["code"]) != nil,
              "schema map odata: a constraint's Property is the declaring type's, a collection's too (\(found.keys.map(\.sourcePlace)))")
        check(key("stock", ["itemNo"], "items", ["no"]) != nil && key("items", ["no"], "stock", ["itemNo"]) == nil,
              "schema map odata: a collection constrained on the declaring type's own key is a key of the other table")
        let bare = found.keys.filter { $0.columns.isEmpty }
        check(bare.count == 1 && bare[0].table.name == "notes" && bare[0].refTable.name == "orders" && bare[0].name == "notes"
              && !found.keys.contains { $0.table.name == "orders" && $0.refTable.name == "lines" } && found.bare,
              "schema map odata: a collection that names no property is a relation without columns, unless one is known (\(bare.map(\.sourceTitle)))")
        check(found.owned == Set([document?.id].compactMap { $0 }),
              "schema map odata: the key that is part of its table's own key is the one to its parent (\(found.owned.count))")

        let g = SchemaGraph(tables: csdl.targets(webServices: false).map { TableRef(schema: nil, name: $0.name, kind: .table) },
                            foreignKeys: found.keys, owned: found.owned, bare: found.bare)
        let ways = g.paths(from: "orders", to: "items").paths
        check(ways.count == 3 && ways.allSatisfy { $0.steps.count == 2 }
              && g.keys(of: ways[0]) == ["lines.documentNo", "lines.itemNo"] && g.keys(of: ways[1]) == ["lines.madeFromNo", "lines.itemNo"]
              && g.describe(ways[2], columns: false) == "orders → sellers ← items" && ways[0].cost < ways[1].cost && ways[1].cost < ways[2].cost,
              "schema map: among paths of one length, the lines' own key first and the shared lookup last (\(ways.map { g.keys(of: $0) }))")
        let toNotes = g.paths(from: "notes", to: "orders").paths
        check(toNotes.count == 1 && g.keys(of: toNotes[0]) == ["notes · notes"] && g.describe(toNotes[0]) == "notes (notes) → orders",
              "schema map: a relation without columns is followed and named by its property")
        check(SchemaGraph(tables: [], foreignKeys: found.keys).relations.count == found.keys.count - 1,
              "schema map: a key without columns is no relation where the source does not say so")

        // What Find Path offers: the tables within reach of the other end, the map's own table first.
        check(g.reachable(from: "orders") == ["lines", "items", "sellers", "notes", "stock"] && g.reachable(from: "orders", maxDepth: 1) == ["lines", "sellers", "notes"]
              && g.reachable(from: "nope").isEmpty && SelfTestSchemaGraph.shop().reachable(from: "orders").contains("shipments")
              && !SelfTestSchemaGraph.shop().reachable(from: "orders").contains("settings"),
              "schema map: the tables a path can reach (\(g.reachable(from: "orders").sorted()))")
        let shop = SelfTestSchemaGraph.shop()
        let offer = SchemaTablePicker.offer(shop.tables, query: "", first: ["orders"], reach: shop.reachable(from: "customers"))
        check(offer.first.map(\.id) == ["orders"] && !offer.others.contains { $0.id == "orders" } && offer.others.first?.id == "order_items"
              && Set(offer.apart.map(\.id)) == ["customers", "employees", "settings"] && offer.top?.id == "orders",
              "schema map: a list offers the map's table, then the ones in reach, and apart the ones no path joins (\(offer.apart.map(\.id)))")
        let free = SchemaTablePicker.offer(shop.tables, query: "ord", first: ["settings"], reach: nil)
        let onPath = SchemaTablePicker.offer(shop.tables, query: "", first: ["shipments", "order_items", "orders"], reach: nil)
        check(onPath.first.map(\.id) == ["shipments", "order_items", "orders"] && onPath.others.count == shop.tables.count - 3 && onPath.apart.isEmpty,
              "schema map: the Focus list offers a path's tables first, in the path's order")
        check(free.first.isEmpty && free.others.map(\.id) == ["orders", "order_items"] && free.apart.isEmpty,
              "schema map: with no other end every table is offered, a search narrows the list")
    }

    /// The relations an API's metadata gives, whole: a GraphQL schema's and a `$metadata`'s.
    static func sources(_ check: (Bool, String) -> Void) {
        if let c = graphCatalog {
            let keys = GraphQLAPI.foreignKeys(c)
            check(c.tables.map(\.name) == ["customers", "orders", "warehouses"] && keys.count == 1 && keys[0].table.name == "orders"
                  && keys[0].columns == ["customer.id"] && keys[0].refTable.name == "customers" && keys[0].refColumns == ["id"],
                  "schema map graphql: an object with an id that a list gives is a relation (\(keys.map(\.name)))")
            let g = SchemaGraph(tables: c.tables.map { TableRef(schema: nil, name: $0.name, kind: .table) }, foreignKeys: keys)
            check(g.layers().loose == ["warehouses"] && g.layers().levels.map(\.id) == ["customers", "orders"], "schema map graphql: its tables in layers")
        } else { check(false, "schema map graphql: the fixture") }
        if let csdl = CSDL.parse(Data(SelfTestBusinessCentral.metadata.utf8)) {
            let keys = BusinessCentralDriver.relations(in: csdl, webServices: false).keys
            check(keys.contains { $0.table.name == "salesOrders" && $0.columns == ["customerId"] && $0.refTable.name == "customers" && $0.refColumns == ["id"] }
                  && !keys.contains { $0.table.name == "customers" },
                  "schema map odata: a navigation property that names its key is a relation; its collection the other way is the same one (\(keys.map(\.name)))")
        } else { check(false, "schema map odata: the $metadata fixture") }
        documents(check)
        check(SchemaMapSource.available(.postgres, sql: true, api: false) && SchemaMapSource.available(.graphql, sql: false, api: true)
              && SchemaMapSource.available(.businesscentral, sql: false, api: true) && SchemaMapSource.available(.odata, sql: false, api: true)
              && !SchemaMapSource.available(.openapi, sql: false, api: true) && !SchemaMapSource.available(.csv, sql: true, api: false)
              && !SchemaMapSource.available(.mongo, sql: false, api: false),
              "schema map: the engines and the APIs that have a map")
    }
}
