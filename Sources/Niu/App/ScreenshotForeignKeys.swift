import AppKit

/// Screenshot scenes of foreign-key navigation and several-rows editing, on the demo SQLite database (its throwaway
/// copy in the screenshot profile). Two invented tables are added first so that a column has two targets and a row is
/// referenced from two tables: invoices (order_id → orders.id) and refunds (order_id → orders.id and → invoices.order_id).
///
/// Views: fk-grid (orders: the arrows of customer_id, the referenced-by marks of id, the Row panel with its arrow and
/// "Referenced by" counts), fk-menu (refunds: the two targets of order_id drawn open), fk-referenced (orders: the
/// referenced-by menu of a row drawn open), fk-follow (customers after following an order's customer: the link's row
/// applied, the person's own row kept unticked), bulk-panel (three orders selected, status staged for all, the other
/// fields "Multiple values" or common) and bulk-review (Review Changes: one UPDATE of one column for the three rows);
/// filter-menu (a cell's context menu with Filter by This Value) and filter-header-menu (a column title's menu with
/// Filter…, Filter by These Values for two selected orders and the sort items), both drawn open.
extension ScreenshotRunner {
    static let foreignKeyViews: Set<String> = ["fk-grid", "fk-menu", "fk-referenced", "fk-follow", "bulk-panel", "bulk-review", "fk-panel",
                                                 "filter-menu", "filter-header-menu"]

    static let foreignKeyDemoSQL = """
        CREATE TABLE IF NOT EXISTS invoices (id INTEGER PRIMARY KEY, order_id INTEGER UNIQUE REFERENCES orders(id), number TEXT, issued_at TEXT);
        CREATE TABLE IF NOT EXISTS refunds (id INTEGER PRIMARY KEY, order_id INTEGER, amount REAL, reason TEXT,
          FOREIGN KEY (order_id) REFERENCES orders(id), FOREIGN KEY (order_id) REFERENCES invoices(order_id));
        INSERT OR IGNORE INTO invoices VALUES (1, 1001, 'F-2026-0141', '2026-05-02'), (2, 1002, 'F-2026-0142', '2026-05-03'),
          (3, 1004, 'F-2026-0143', '2026-05-06'), (4, 1006, 'F-2026-0144', '2026-05-09'), (5, 1010, 'F-2026-0145', '2026-05-15');
        INSERT OR IGNORE INTO refunds VALUES (1, 1010, 24.9, 'Wrong size'), (2, 1006, 29.0, 'Damaged in transit'), (3, 1001, 9.9, 'Missing item');
        """

    static func foreignKeyScene(_ view: String, _ ws: WorkspaceModel) {
        guard let d = ws.session.sql else { return }
        final class Done { var on = false }
        let done = Done()
        let sql = foreignKeyDemoSQL
        Task {
            _ = try? await ws.session.perform { try d.execute(sql) }
            await ws.loadItems()
            done.on = true
        }
        after({ done.on && ws.activeTab != nil }) {
            switch view {
            case "fk-menu": open(ws, "refunds") { m in menu(m, row: 0, col: "order_id", .outgoing) }
            case "fk-referenced": open(ws, "orders") { m in menu(m, row: 0, col: "id", .incoming) }
            case "fk-follow": follow(ws)
            case "filter-menu", "filter-header-menu": open(ws, "orders") { m in
                // A cell's menu (status of the second order) and a column title's (status, two orders selected),
                // as the grid builds them, drawn open.
                let header = view == "filter-header-menu"
                m.selection = header ? IndexSet([1, 3]) : IndexSet(integer: 1)
                var waited = 0
                after({ waited += 1; return waited > 20 }) {
                    m.gridActions.drawMenu(row: 1, col: col(m, "status"), header: header,
                                           highlight: L(header ? "Filter…" : "Filter by This Value"))
                }
            }
            case "bulk-panel", "bulk-review": bulk(ws, review: view == "bulk-review")
            case "fk-panel": open(ws, "orders") { m in
                // The Row panel's marks: id (referenced by invoices and refunds) live, customer_id (a key) drawn.
                m.selection = IndexSet(integer: 0)
                m.showDetail = true
                var waited = 0
                after({ waited += 1; return waited > 20 }) { RowPanelLive.lastMade?.activate(col(m, "id"), .typeText) }
            }
            default: open(ws, "orders") { m in
                m.selection = IndexSet(integer: 0)
                m.showDetail = true
            }
            }
        }
    }

    private static func col(_ m: TableTabModel, _ name: String) -> Int { m.grid.columns.firstIndex { $0.name == name } ?? 0 }

    /// Opens (or brings up) a table, reads its keys again (the demo tab opened before the extra tables existed), and
    /// runs `then` once the page and its keys are in.
    private static func open(_ ws: WorkspaceModel, _ name: String, then: @escaping (TableTabModel) -> Void) {
        guard let t = ws.items.first(where: { $0.name == name }) else { return }
        ws.openTable(t)
        guard case .table(let m)? = ws.activeTab?.content else { return }
        after({ !m.loading && !m.grid.rows.isEmpty }) {
            m.userReload(refreshKeys: true)
            after({ !m.loading && !m.foreignKeys.isEmpty }) { then(m) }
        }
    }

    private static func menu(_ m: TableTabModel, row: Int, col name: String, _ dir: GridLinkDirection) {
        m.selection = IndexSet(integer: row)
        var waited = 0
        after({ waited += 1; return waited > 20 }) { m.gridActions.drawLinkMenu(row: row, col: col(m, name), dir) }
    }

    private static func follow(_ ws: WorkspaceModel) {
        guard let t = ws.items.first(where: { $0.name == "customers" }) else { return }
        // The person had filtered customers by city before.
        ws.openTable(t)
        guard case .table(let customers)? = ws.activeTab?.content else { return }
        after({ !customers.loading && !customers.grid.rows.isEmpty }) {
            var r = FilterRule()
            r.target = .column("city")
            r.op = .equal
            r.value = "Girona"
            customers.filters = [r]
            customers.showFilters = true
            customers.applyAll()
            open(ws, "orders") { orders in
                orders.selection = IndexSet(integer: 2)
                orders.linkItems(row: 2, col: col(orders, "customer_id"), direction: .outgoing).first?.action()
                after({ !customers.loading && customers.applied?.sql.contains("\"id\"") == true }) {
                    customers.selection = IndexSet(integer: 0)
                    customers.showDetail = true
                }
            }
        }
    }

    private static func bulk(_ ws: WorkspaceModel, review: Bool) {
        open(ws, "orders") { m in
            let rows = [1, 2, 4]
            m.selection = IndexSet(rows)
            m.showDetail = true
            for r in rows { m.edit(row: r, col: col(m, "status"), value: "on hold") }
            if review {
                m.edit(row: 6, col: col(m, "total"), value: "12.90")
                ws.reviewing = true
            }
        }
    }
}
