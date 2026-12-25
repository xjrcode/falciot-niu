import AppKit

/// Screenshot scenes of the Schema Map, on the demo SQLite database (its throwaway copy in the screenshot profile).
/// Invented tables are added first so that the map has something to show: order lines with a composite key, their
/// shipments, categories that reference themselves, a link table, addresses, suppliers and stock entries, and the
/// invoices and refunds of the foreign-key scenes.
///
/// Views: schema-map (orders in the middle, two relations of reach, the key columns), schema-map-path (the paths
/// from customers to suppliers, the first drawn on the map with its SQL), schema-map-far (three relations of
/// reach, drawn small: names alone), schema-map-whole (every table of the database), schema-map-wide (the whole of a
/// database with twenty more tables that are related to nothing, every column shown) and schema-map-pan (the same,
/// scrolled so that tables run off the top and the left: they must stop at the map's own edge). For the website, with
/// the sidebar hidden: schema-map-orders (as schema-map) and schema-map-join (the paths from customers to products).
extension ScreenshotRunner {
    static let schemaMapViews: Set<String> = ["schema-map", "schema-map-path", "schema-map-far", "schema-map-whole", "schema-map-wide", "schema-map-pan",
                                              "schema-map-orders", "schema-map-join"]

    static let schemaMapDemoSQL = foreignKeyDemoSQL + """
        CREATE TABLE IF NOT EXISTS categories (id INTEGER PRIMARY KEY, parent_id INTEGER REFERENCES categories(id), name TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS product_categories (product_id INTEGER NOT NULL REFERENCES products(id),
          category_id INTEGER NOT NULL REFERENCES categories(id), PRIMARY KEY (product_id, category_id));
        CREATE TABLE IF NOT EXISTS order_items (order_id INTEGER NOT NULL REFERENCES orders(id), line_no INTEGER NOT NULL,
          product_id INTEGER NOT NULL REFERENCES products(id), quantity INTEGER NOT NULL, unit_price REAL, PRIMARY KEY (order_id, line_no));
        CREATE TABLE IF NOT EXISTS shipments (id INTEGER PRIMARY KEY, order_id INTEGER, line_no INTEGER, carrier TEXT, sent_at TEXT,
          FOREIGN KEY (order_id, line_no) REFERENCES order_items (order_id, line_no));
        CREATE TABLE IF NOT EXISTS addresses (id INTEGER PRIMARY KEY, customer_id INTEGER NOT NULL REFERENCES customers(id), street TEXT, city TEXT);
        CREATE TABLE IF NOT EXISTS suppliers (id INTEGER PRIMARY KEY, name TEXT NOT NULL, country TEXT);
        CREATE TABLE IF NOT EXISTS stock_entries (id INTEGER PRIMARY KEY, product_id INTEGER NOT NULL REFERENCES products(id),
          supplier_id INTEGER REFERENCES suppliers(id), quantity INTEGER, received_at TEXT);
        """

    /// Invented tables related to nothing, each with a few plain columns.
    static let schemaMapLooseSQL = ["audit_log", "settings", "tags", "currencies", "countries", "languages", "holidays", "tax_rates", "units",
                                    "warehouses", "carriers", "coupons", "banners", "pages", "menus", "templates", "jobs", "sessions",
                                    "api_keys", "webhooks"]
        .map { "CREATE TABLE IF NOT EXISTS \($0) (id INTEGER PRIMARY KEY, code TEXT NOT NULL, name TEXT, active INTEGER, created_at TEXT);" }
        .joined(separator: "\n")

    static func schemaMapScene(_ view: String, _ ws: WorkspaceModel) {
        guard let d = ws.session.sql else { return }
        final class Done { var on = false }
        let done = Done()
        let wide = view == "schema-map-wide" || view == "schema-map-pan"
        if view == "schema-map-orders" || view == "schema-map-join" { (NSApp.delegate as? AppDelegate)?.main.columnVisibility = .detailOnly }
        let sql = schemaMapDemoSQL + (wide ? schemaMapLooseSQL : "")
        Task {
            _ = try? await ws.session.perform { try d.execute(sql) }
            await ws.loadItems()
            done.on = true
        }
        after({ done.on }) {
            ws.openSchemaMap(focus: ws.items.first { $0.name == "orders" })
            guard case .schemaMap(let m)? = ws.activeTab?.content else { return }
            after({ m.loaded && m.columns.count >= 3 }) {
                switch view {
                case "schema-map-path":
                    m.pathFrom = "customers"
                    m.pathTo = "suppliers"
                    m.findPaths()
                case "schema-map-join":
                    m.pathFrom = "customers"
                    m.pathTo = "products"
                    m.findPaths()
                case "schema-map-whole":
                    m.whole = true
                case "schema-map-wide", "schema-map-pan":
                    m.whole = true
                    m.columnMode = .all
                case "schema-map-far":
                    m.hops = 3
                    m.zoom(by: 0.45 / max(m.scale, 0.01))
                default:
                    m.hops = 2
                }
                var waited = 0
                after({ waited += 1; return waited > 30 }) {
                    if view != "schema-map-far" { m.fit() }
                    if view == "schema-map-pan" { m.offset = CGPoint(x: m.offset.x - 150, y: m.offset.y - 260); m.zoom(by: 1.0001) }
                }
            }
        }
    }
}
