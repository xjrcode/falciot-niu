import AppKit

/// Screenshot scenes for functions, replication slots, roles and users. They need a real server (the demo SQLite file
/// has none of these): the URL comes from `NIU_MCP_{PG,MYSQL,MARIADB}_URL`, the password stays in memory (the
/// saved connection has none). What a scene creates on the server is named `niu_test_*` and dropped before the
/// process exits; what it stages is never applied.
///
/// Views: roles-pg, roles-pg-new (the staged new role selected), roles-pg-form and roles-mysql-form (the New Role / New
/// User form), roles-pg-role, roles-pg-objects, roles-mysql, roles-mariadb, slots-pg, routine-pg, review-admin.
extension ScreenshotRunner {
    static let serverAdminViews: Set<String> = ["roles-pg", "roles-pg-new", "roles-pg-form", "roles-mysql-form", "roles-pg-role", "roles-pg-objects",
                                                "roles-mysql", "roles-mariadb", "slots-pg",
                                                "routine-pg", "review-admin"]

    /// Run before the process exits (after the capture).
    static var cleanups: [() -> Void] = []

    static func runCleanups() {
        for c in cleanups { c() }
        cleanups = []
    }

    static func serverAdminScene(app: AppDelegate, view: String) {
        let kind: DBKind = view == "roles-mysql" || view == "roles-mysql-form" ? .mysql : view == "roles-mariadb" ? .mariadb : .postgres
        let key = ["postgres": "NIU_MCP_PG_URL", "mysql": "NIU_MCP_MYSQL_URL", "mariadb": "NIU_MCP_MARIADB_URL"][kind.rawValue]!
        guard let text = ProcessInfo.processInfo.environment[key], let u = URLComponents(string: text), let host = u.host else {
            print("screenshot: \(view) needs \(key)"); return
        }
        var c = ConnectionConfig()
        c.kind = kind
        c.name = kind == .postgres ? "Shop" : kind == .mysql ? "Shop (MySQL)" : "Shop (MariaDB)"
        c.tag = .staging
        c.host = host; c.port = u.port ?? kind.defaultPort
        c.user = u.user ?? ""; c.database = String(u.path.dropFirst())
        let password = u.password ?? ""
        if kind == .postgres { prepare(c, password: password, view: view) } else { prepareMySQL(c, password: password) }
        app.store.upsert(c)
        app.main.resort()
        app.main.connect(c, password: password, sshPassword: nil, save: false)
        app.main.sidebarSelection = .connection(c.id)
        let main = app.main
        after({ main.workspaces[c.id].map { $0.state == .ready && !$0.loadingItems && $0.features.roles } ?? false }) {
            guard let ws = main.workspaces[c.id] else { return }
            switch view {
            case "roles-pg", "roles-pg-new", "roles-mysql", "roles-mariadb": roles(ws, view: view)
            case "roles-pg-form", "roles-mysql-form": RolesTabModel.screenshotNewForm = true; ws.openRoles()
            case "roles-pg-role", "roles-pg-objects": pgRole(ws, view: view)
            case "slots-pg": slots(ws)
            case "routine-pg": routine(ws, main: main, id: c.id)
            case "review-admin": review(ws)
            default: break
            }
        }
    }

    /// Objects on the PostgreSQL server for the picture, dropped at exit.
    private static func prepare(_ c: ConnectionConfig, password: String, view: String) {
        var cc = c
        cc.password = password
        let d = PostgresDriver(config: cc)
        guard (try? d.connect()) != nil else { return }
        let fn = "public.niu_test_order_total"
        let reporting = "niu_test_reporting"
        switch view {
        case "roles-pg-role", "roles-pg-objects":
            for st in ["CREATE ROLE \(reporting) LOGIN CONNECTION LIMIT 10",
                       "CREATE TABLE public.niu_test_orders (id serial PRIMARY KEY, customer_id int, total numeric(10,2), status text)",
                       "CREATE TABLE public.niu_test_customers (id serial PRIMARY KEY, name text, email text, vat_number text)",
                       "CREATE VIEW public.niu_test_order_totals AS SELECT customer_id, sum(total) AS total FROM public.niu_test_orders GROUP BY 1",
                       "CREATE SEQUENCE public.niu_test_invoice_no",
                       "CREATE FUNCTION public.niu_test_with_vat(amount numeric) RETURNS numeric LANGUAGE sql AS $$ SELECT amount * 1.21 $$",
                       "GRANT SELECT ON public.niu_test_orders, public.niu_test_order_totals TO \(reporting)",
                       "GRANT SELECT (id, name) ON public.niu_test_customers TO \(reporting)",
                       "GRANT USAGE ON SEQUENCE public.niu_test_invoice_no TO \(reporting)",
                       "ALTER DEFAULT PRIVILEGES IN SCHEMA public GRANT SELECT ON TABLES TO \(reporting)",
                       "ALTER DEFAULT PRIVILEGES GRANT EXECUTE ON FUNCTIONS TO \(reporting)"] {
                _ = try? d.execute(st)
            }
        case "slots-pg", "review-admin":
            _ = try? d.execute("SELECT pg_create_physical_replication_slot('niu_test_standby', true)")
            _ = try? d.execute("SELECT pg_create_physical_replication_slot('niu_test_backup', false)")
        case "routine-pg":
            // plpgsql: the body is not checked against tables that may not exist in this database.
            _ = try? d.execute("""
                CREATE OR REPLACE FUNCTION \(fn)(customer integer, since date DEFAULT current_date - 365)
                RETURNS numeric LANGUAGE plpgsql STABLE AS $$
                DECLARE
                  total numeric := 0;
                BEGIN
                  -- Paid orders only; refunds are subtracted.
                  SELECT coalesce(sum(CASE WHEN o.status = 'refunded' THEN -o.total ELSE o.total END), 0)
                    INTO total
                    FROM orders o
                   WHERE o.customer_id = customer AND o.created_at >= since;
                  RETURN total;
                END
                $$
                """)
            _ = try? d.execute("CREATE OR REPLACE PROCEDURE public.niu_test_close_month() LANGUAGE sql AS $$ SELECT 1 $$")
        default: break
        }
        d.close()
        cleanups.append {
            guard (try? d.connect()) != nil else { return }
            _ = try? d.execute("SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name LIKE 'niu\\_test\\_%' AND NOT active")
            _ = try? d.execute("DROP FUNCTION IF EXISTS \(fn)(integer, date)")
            _ = try? d.execute("DROP PROCEDURE IF EXISTS public.niu_test_close_month()")
            if (try? d.strings("SELECT count(*) FROM pg_roles WHERE rolname = '\(reporting)'").first) == "1" {
                _ = try? d.execute("ALTER DEFAULT PRIVILEGES IN SCHEMA public REVOKE SELECT ON TABLES FROM \(reporting)")
                _ = try? d.execute("ALTER DEFAULT PRIVILEGES REVOKE EXECUTE ON FUNCTIONS FROM \(reporting)")
                _ = try? d.execute("DROP OWNED BY \(reporting)")
                _ = try? d.execute("DROP ROLE \(reporting)")
            }
            _ = try? d.execute("DROP VIEW IF EXISTS public.niu_test_order_totals")
            _ = try? d.execute("DROP TABLE IF EXISTS public.niu_test_orders, public.niu_test_customers")
            _ = try? d.execute("DROP SEQUENCE IF EXISTS public.niu_test_invoice_no")
            _ = try? d.execute("DROP FUNCTION IF EXISTS public.niu_test_with_vat(numeric)")
            d.close()
        }
    }

    /// A database, a role and a user on the MySQL or MariaDB server for the picture, dropped at exit.
    private static func prepareMySQL(_ c: ConnectionConfig, password: String) {
        var cc = c
        cc.password = password
        let d = MySQLDriver(config: cc)
        guard (try? d.connect()) != nil else { return }
        let maria = c.kind == .mariadb
        let role = maria ? "niu_test_readers" : "niu_test_readers@'%'"
        let user = "'niu_test_app'@'10.0.%'"
        func cleanup() {
            _ = try? d.execute("DROP USER IF EXISTS \(user)")
            _ = try? d.execute("DROP ROLE IF EXISTS \(role)")
            _ = try? d.execute("DROP DATABASE IF EXISTS niu_test_shop")
        }
        cleanup()
        for st in ["CREATE DATABASE niu_test_shop",
                   "CREATE TABLE niu_test_shop.orders (id int PRIMARY KEY, customer_id int, total decimal(10,2))",
                   "CREATE TABLE niu_test_shop.customers (id int PRIMARY KEY, name varchar(80), email varchar(120))",
                   "CREATE TABLE niu_test_shop.invoices (id int PRIMARY KEY, order_id int, issued date)",
                   "CREATE VIEW niu_test_shop.order_totals AS SELECT customer_id, SUM(total) AS total FROM niu_test_shop.orders GROUP BY customer_id",
                   "CREATE ROLE \(role)", "GRANT SELECT ON niu_test_shop.* TO \(role)",
                   "CREATE USER \(user)", "GRANT \(role) TO \(user)",
                   maria ? "SET DEFAULT ROLE niu_test_readers FOR \(user)" : "SET DEFAULT ROLE \(role) TO \(user)",
                   "ALTER USER \(user) WITH MAX_USER_CONNECTIONS 20 MAX_QUERIES_PER_HOUR 50000",
                   "ALTER USER \(user) PASSWORD EXPIRE INTERVAL 180 DAY", "ALTER USER \(user) REQUIRE SSL",
                   "GRANT INSERT, UPDATE ON niu_test_shop.orders TO \(user)",
                   "GRANT SELECT, SHOW VIEW ON niu_test_shop.order_totals TO \(user)"] {
            _ = try? d.execute(st)
        }
        d.close()
        cleanups.append {
            guard (try? d.connect()) != nil else { return }
            cleanup()
            d.close()
        }
    }

    /// The demo role of roles-pg-role (its attributes, on and off) and roles-pg-objects (default privileges, objects).
    private static func pgRole(_ ws: WorkspaceModel, view: String) {
        ws.openRoles()
        guard case .roles(let m)? = ws.activeTab?.content else { return }
        if view == "roles-pg-objects" { RolesTabModel.screenshotSection = "defaults" }
        after({ !m.loading && m.pg.roles.contains { $0.name == "niu_test_reporting" } }) {
            m.selection = "niu_test_reporting"
            after({ m.objects != nil && m.defaults != nil && !m.detailLoading }) {
                guard view == "roles-pg-objects" else { return }
                m.addDefaultRule(grantor: m.pg.me, schema: "public", type: .sequences)
                if let rule = m.defaultRules.first(where: { $0.type == .sequences }) { m.setDefaultPrivilege(rule, "USAGE", true) }
                m.objectFilter = "niu_test"
                if let o = m.objects?.objects.first(where: { $0.ref.name == "niu_test_customers" }) {
                    m.selectedObject = o.id
                    m.loadColumns()
                }
            }
        }
    }

    private static func roles(_ ws: WorkspaceModel, view: String) {
        ws.openRoles()
        guard case .roles(let m)? = ws.activeTab?.content else { return }
        after({ !m.loading && (!m.pg.roles.isEmpty || !m.my.accounts.isEmpty) }) {
            switch m.engine {
            case .postgres:
                m.selection = m.pg.me
                after({ m.privileges != nil && !m.detailLoading }) {
                    guard let r = m.selectedRole else { return }
                    _ = m.setConnectionLimit(r, "40")
                    m.setPassword(r, "not-a-real-password")
                    m.stageCreate(PGRoleSQL.NewRole(name: "niu_test_reporting", attributes: [.login: true], password: "also-not-real"))
                    // Creating selects the new row; roles-pg keeps showing the connected role.
                    if view != "roles-pg-new" { m.selection = r.name }
                }
            case .mysql:
                RolesTabModel.screenshotSection = view == "roles-mariadb" ? "tables" : "roles"
                m.selection = m.my.accounts.first { $0.ref.user == "niu_test_app" }?.id
                    ?? m.my.accounts.first { $0.ref.user == "root" && $0.ref.host == "%" }?.id ?? m.my.accounts.first?.id
                after({ m.grants != nil && !m.detailLoading }) {
                    let shown = m.selection
                    m.stageCreate(user: "niu_test_reader", host: "10.0.%", password: "not-a-real-password")
                    m.selection = shown
                    if let a = m.selectedAccount { _ = m.setLimit(a, .userConnections, "40") }
                    if view == "roles-mariadb" {
                        m.grantsDatabase = "niu_test_shop"
                        m.loadTables()
                        after({ m.tables?.database == "niu_test_shop" }) {
                            m.selectedTable = "orders"
                            if let t = m.selectedTableGrant { m.setTablePrivilege(t, "DELETE", true) }
                        }
                    }
                }
            }
        }
    }

    private static func slots(_ ws: WorkspaceModel) {
        ws.openSlots()
        guard case .slots(let m)? = ws.activeTab?.content else { return }
        after({ !m.loading && !m.snapshot.slots.isEmpty }) { m.selection = "niu_test_backup" }
    }

    private static func routine(_ ws: WorkspaceModel, main: MainModel, id: UUID) {
        guard let r = ws.routines.first(where: { $0.name == "niu_test_order_total" }) else { return }
        main.openItem(id, "routine:\(r.id)")
    }

    private static func review(_ ws: WorkspaceModel) {
        ws.openRoles()
        guard case .roles(let m)? = ws.activeTab?.content else { return }
        after({ !m.loading && !m.pg.roles.isEmpty }) {
            m.stageCreate(PGRoleSQL.NewRole(name: "niu_test_reporting", attributes: [.login: true], connectionLimit: 10,
                                            password: "not-a-real-password"))
            if let r = m.pg.roles.first(where: { $0.name == m.pg.me }) { m.setAttribute(r, .createdb, !r.has(.createdb)) }
            ws.openSlots()
            guard case .slots(let s)? = ws.activeTab?.content else { return }
            after({ !s.loading && !s.snapshot.slots.isEmpty }) {
                if let slot = s.snapshot.slots.first(where: { $0.name == "niu_test_backup" }) { s.stageDrop(slot) }
                ws.reviewing = true
            }
        }
    }
}
