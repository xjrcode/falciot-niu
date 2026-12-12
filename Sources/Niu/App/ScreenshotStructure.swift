import AppKit

/// Screenshot scenes of the structure tools (triggers, auto-increment and sequences, enum types) on the PostgreSQL
/// server of `NIU_MCP_PG_URL`, and of the query history, saved queries and the table tab's bottom bar on the demo
/// SQLite database. On the server every object is named `niu_test_*`, made for the picture and dropped before the
/// process exits; what a scene stages is never applied. The history and saved queries are invented and live in the
/// run's throwaway folder.
///
/// Views: struct-triggers (the Triggers section), struct-trigger-edit (the editor of a trigger with a WHEN), struct-sequence
/// (the Auto-increment section with the serial's sequence editor open), struct-sequences (the schema's Sequences tab),
/// struct-enums (the Enum Types tab), struct-enum-add (Add Value… open), struct-review (ADD VALUE marked "runs first" in
/// Review Changes); history, saved-queries, save-query (the Save Query sheet with the password warning), table-bar (the
/// bottom bar with a filter applied, the row detail searched) and table-narrow (the same at the window's minimum width).
extension ScreenshotRunner {
    static let structureViews: Set<String> = ["struct-triggers", "struct-trigger-edit", "struct-sequence", "struct-sequences", "struct-enums",
                                              "struct-enum-add", "struct-review", "table-info", "table-info-count"]
    static let queryToolViews: Set<String> = ["history", "saved-queries", "save-query", "table-bar", "table-narrow"]

    // MARK: PostgreSQL

    static func structureScene(app: AppDelegate, view: String) {
        guard let text = ProcessInfo.processInfo.environment["NIU_MCP_PG_URL"], let u = URLComponents(string: text), let host = u.host else {
            print("screenshot: \(view) needs NIU_MCP_PG_URL"); return
        }
        var c = ConnectionConfig()
        c.kind = .postgres
        c.name = "Shop"
        c.tag = .staging
        c.host = host; c.port = u.port ?? DBKind.postgres.defaultPort
        c.user = u.user ?? ""; c.database = String(u.path.dropFirst())
        let password = u.password ?? ""
        prepareStructure(c, password: password, rows: view.hasPrefix("table-info") ? 48_000 : 0)
        app.store.upsert(c)
        app.main.resort()
        app.main.connect(c, password: password, sshPassword: nil, save: false)
        app.main.sidebarSelection = .connection(c.id)
        let main = app.main
        after({ main.workspaces[c.id].map { $0.state == .ready && !$0.loadingItems && !$0.items.isEmpty } ?? false }) {
            guard let ws = main.workspaces[c.id] else { return }
            switch view {
            case "struct-sequences": ws.openSequences()
            case "struct-enums", "struct-enum-add", "struct-review":
                EnumTypesTabView.screenshotAddValue = view == "struct-enum-add"
                ws.openEnumTypes()
                if view == "struct-review", case .enumTypes(let m)? = ws.activeTab?.content {
                    after({ !m.loading && m.selected != nil }) {
                        guard let t = m.types.first(where: { $0.name == "niu_test_order_status" }) else { return }
                        m.selection = t.id
                        m.stage("add:on_hold", label: String(format: L("add value %@ to %@"), "on_hold", t.name),
                                EnumSQL.addValue(schema: t.schema, name: t.name, label: "on_hold", at: .after("paid"), dialect: m.dialect))
                        m.stage("rv:refunded", label: String(format: L("rename value %@ of %@"), "refunded", t.name),
                                PreparedStatement(EnumSQL.renameValue(schema: t.schema, name: t.name, from: "refunded", to: "returned", dialect: m.dialect)))
                    }
                }
            case "table-info", "table-info-count":
                // The Info mode of a table of 48,003 invented orders: the estimate, then (table-info-count) counted.
                guard let t = ws.items.first(where: { $0.name == "niu_test_orders" }) else { return }
                ws.openTable(t)
                guard case .table(let m)? = ws.activeTab?.content else { return }
                m.mode = .info
                m.info.loadIfNeeded()
                if view == "table-info-count" { after({ m.info.info != nil }) { m.info.countExactly() } }
            default:
                guard let t = ws.items.first(where: { $0.name == "niu_test_orders" }) else { return }
                ws.openTable(t)
                guard case .table(let m)? = ws.activeTab?.content else { return }
                StructureView.screenshotSection = view == "struct-sequence" ? .autoIncrement : .triggers
                StructureView.screenshotSheet = view == "struct-trigger-edit" ? "trigger" : view == "struct-sequence" ? "sequence" : nil
                m.mode = .structure
            }
        }
    }

    /// A table with an enum column, a serial key and three triggers (one disabled, one with WHEN), a second enum type and
    /// a standalone sequence. Dropped at exit, and before, in case an earlier run was cut short.
    private static func prepareStructure(_ c: ConnectionConfig, password: String, rows: Int = 0) {
        var cc = c
        cc.password = password
        let d = PostgresDriver(config: cc)
        guard (try? d.connect()) != nil else { return }
        func drop() {
            for st in ["DROP TABLE IF EXISTS public.niu_test_orders",
                       "DROP FUNCTION IF EXISTS public.niu_test_touch()",
                       "DROP FUNCTION IF EXISTS public.niu_test_audit()",
                       "DROP TYPE IF EXISTS public.niu_test_order_status",
                       "DROP TYPE IF EXISTS public.niu_test_priority",
                       "DROP SEQUENCE IF EXISTS public.niu_test_invoice_no"] {
                _ = try? d.execute(st)
            }
        }
        drop()
        for st in ["CREATE TYPE public.niu_test_order_status AS ENUM ('pending', 'paid', 'shipped', 'refunded')",
                   "CREATE TYPE public.niu_test_priority AS ENUM ('low', 'normal', 'high')",
                   """
                   CREATE TABLE public.niu_test_orders (id serial PRIMARY KEY, customer_id int NOT NULL, total numeric(10,2) NOT NULL DEFAULT 0,
                     status public.niu_test_order_status NOT NULL DEFAULT 'pending', priority public.niu_test_priority,
                     updated_at timestamptz DEFAULT now())
                   """,
                   "INSERT INTO public.niu_test_orders (customer_id, total, status) VALUES (3, 42.50, 'paid'), (5, 18.00, 'pending'), (2, 120.00, 'shipped')",
                   "CREATE SEQUENCE public.niu_test_invoice_no AS integer START WITH 1000 INCREMENT BY 1 MAXVALUE 999999",
                   """
                   CREATE FUNCTION public.niu_test_touch() RETURNS trigger LANGUAGE plpgsql AS $$
                   BEGIN
                     NEW.updated_at := now();
                     RETURN NEW;
                   END
                   $$
                   """,
                   """
                   CREATE FUNCTION public.niu_test_audit() RETURNS trigger LANGUAGE plpgsql AS $$
                   BEGIN
                     -- The audit table lives elsewhere; here it only says so.
                     RAISE NOTICE '% on order %', TG_OP, coalesce(NEW.id, OLD.id);
                     RETURN NULL;
                   END
                   $$
                   """,
                   "CREATE TRIGGER niu_test_touch BEFORE UPDATE ON public.niu_test_orders FOR EACH ROW EXECUTE FUNCTION public.niu_test_touch()",
                   """
                   CREATE TRIGGER niu_test_paid AFTER UPDATE OF status ON public.niu_test_orders FOR EACH ROW
                     WHEN (NEW.status = 'paid' AND OLD.status IS DISTINCT FROM NEW.status) EXECUTE FUNCTION public.niu_test_audit()
                   """,
                   "CREATE TRIGGER niu_test_audit AFTER INSERT OR DELETE ON public.niu_test_orders FOR EACH ROW EXECUTE FUNCTION public.niu_test_audit()",
                   "ALTER TABLE public.niu_test_orders DISABLE TRIGGER niu_test_audit"] {
            _ = try? d.execute(st)
        }
        if rows > 0 {   // invented orders for the Info pictures, then the statistics the estimate comes from
            _ = try? d.execute("""
                INSERT INTO public.niu_test_orders (customer_id, total, status)
                SELECT 1 + g % 400, round((g % 997) * 0.37, 2), (ARRAY['pending', 'paid', 'shipped', 'refunded'])[1 + g % 4]::public.niu_test_order_status
                FROM generate_series(1, \(rows)) g
                """)
            _ = try? d.execute("CREATE INDEX niu_test_orders_customer ON public.niu_test_orders (customer_id)")
            _ = try? d.execute("ANALYZE public.niu_test_orders")
        }
        d.close()
        cleanups.append {
            guard (try? d.connect()) != nil else { return }
            drop()
            d.close()
        }
    }

    // MARK: demo SQLite

    static func queryToolScene(_ view: String, _ ws: WorkspaceModel, app: AppDelegate) {
        let c = ws.session.config
        switch view {
        case "history", "saved-queries", "save-query":
            seedHistory(c)
            seedSaved(c)
            after({ ws.activeTab != nil }) {
                ws.openQueryTab("""
                -- Orders still waiting for payment
                SELECT o.id, c.name, o.total, o.ordered_at
                FROM orders o JOIN customers c ON c.id = o.customer_id
                WHERE o.status = 'pending'
                ORDER BY o.ordered_at;
                """)
                guard case .query(let m)? = ws.activeTab?.content else { return }
                m.run(all: true)
                switch view {
                case "history": m.sidePane = .history
                case "saved-queries": m.sidePane = .saved
                default:
                    m.sidePane = .saved
                    m.beginSave("UPDATE settings SET value = 'canvia-ho' WHERE key = 'smtp_password';")
                }
            }
        default:
            after({ ws.activeTab != nil }) {
                guard let t = ws.items.first(where: { $0.name == "orders" }) else { return }
                ws.openTable(t)
                guard case .table(let m)? = ws.activeTab?.content else { return }
                after({ !m.loading && !m.grid.rows.isEmpty && !m.columns.isEmpty }) {
                    var r = FilterRule()
                    r.target = .column("status"); r.op = .equal; r.value = "paid"
                    m.filters = [r]
                    m.showFilters = true
                    m.applyAll()
                    after({ m.applied != nil && !m.loading && !m.grid.rows.isEmpty }) {
                        m.selection = IndexSet(integer: 0)
                        m.showDetail = true
                        m.detailSearch = "a"
                    }
                    if view == "table-narrow", let w = app.window {
                        var f = w.frame
                        f.size = w.minSize
                        w.setFrame(f, display: true)
                    }
                }
            }
        }
    }

    /// Invented statements of the last days, a password among them (kept masked).
    private static func seedHistory(_ c: ConnectionConfig) {
        let h = QueryHistoryStore.shared
        h.clear()
        let now = Date()
        let rows: [(String, Int, Int?, String?, Double)] = [
            ("SELECT name, city FROM customers WHERE city = 'Girona' ORDER BY name;", 4, 3, nil, 3 * 86_400),
            ("UPDATE orders SET status = 'shipped' WHERE id IN (12, 15);", 9, 2, nil, 2 * 86_400),
            ("SELECT * FROM order_lines WHERE order_id = 12;", 2, nil, "no such table: order_lines", 2 * 86_400 - 60),
            ("CREATE USER informes WITH PASSWORD 'canvia-ho';", 1, nil, "near \"USER\": syntax error", 86_400),
            ("SELECT status, COUNT(*) AS orders, ROUND(SUM(total), 2) AS total FROM orders GROUP BY status;", 6, 4, nil, 5_400),
            ("SELECT c.name, COUNT(o.id) AS orders FROM customers c LEFT JOIN orders o ON o.customer_id = c.id GROUP BY c.id ORDER BY orders DESC LIMIT 10;",
             11, 8, nil, 1_200),
        ]
        for (sql, ms, n, err, ago) in rows {
            h.record(sql: sql, connection: c.name, connectionID: c.id.uuidString, database: "main", millis: ms, rows: n, error: err,
                     date: now.addingTimeInterval(-ago))
        }
        h.record(sql: "SELECT count(*) FROM pg_stat_activity;", connection: "Shop", connectionID: UUID().uuidString, database: "shop",
                 millis: 5, rows: 1, error: nil, date: now.addingTimeInterval(-4_000))
    }

    private static func seedSaved(_ c: ConnectionConfig) {
        let s = SavedQueryStore.shared
        for q in s.queries { s.delete(q.id) }
        _ = try? s.add(name: "Comandes pendents", group: "Informes",
                       sql: "SELECT o.id, c.name, o.total FROM orders o JOIN customers c ON c.id = o.customer_id WHERE o.status = 'pending';")
        _ = try? s.add(name: "Vendes per mes", group: "Informes",
                       sql: "SELECT strftime('%Y-%m', ordered_at) AS mes, ROUND(SUM(total), 2) AS vendes FROM orders GROUP BY mes ORDER BY mes;",
                       connectionID: c.id.uuidString, connectionName: c.name)
        _ = try? s.add(name: "Clients sense comandes", group: "Informes",
                       sql: "SELECT c.* FROM customers c WHERE NOT EXISTS (SELECT 1 FROM orders o WHERE o.customer_id = c.id);")
        _ = try? s.add(name: "Marca com a enviades", group: "Manteniment",
                       sql: "UPDATE orders SET status = 'shipped' WHERE status = 'paid' AND ordered_at < date('now', '-2 day');",
                       connectionID: c.id.uuidString, connectionName: c.name)
        _ = try? s.add(name: "Sessions obertes", group: "",
                       sql: "SELECT pid, usename, state FROM pg_stat_activity;", connectionID: UUID().uuidString, connectionName: "Shop")
    }
}
