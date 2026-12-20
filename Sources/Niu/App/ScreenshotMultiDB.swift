import AppKit

/// Screenshot scenes for several databases open at once, the tab layouts and the code font.
///
/// Views:
/// - multidb (two PostgreSQL databases open, a table tab in each and a query tab; horizontal tabs),
/// - multidb-vertical (the same with vertical tabs),
/// - tabs-horizontal and tabs-vertical (the demo SQLite connection, three tabs),
/// - grid-font (the demo SQLite table in Helvetica 16: a proportional, large code font).
///
/// The PostgreSQL scenes need `NIU_MCP_PG_URL`; the two databases they make are named `niu_test_shot_*` and
/// dropped before the process exits.
extension ScreenshotRunner {
    static let multiDBViews: Set<String> = ["multidb", "multidb-vertical", "tabs-horizontal", "tabs-vertical", "grid-font"]

    static func multiDBScene(app: AppDelegate, view: String) {
        if view.hasSuffix("vertical") { app.store.settings.tabLayout = "vertical" }
        if view == "grid-font" {
            app.store.settings.codeFontFamily = "Helvetica"
            app.store.settings.codeFontSize = 16
            app.store.settings.tableFontFamily = "Helvetica"
            app.store.settings.tableFontSize = 16
            CodeFont.apply(family: "Helvetica", size: 16)
        }
        guard view.hasPrefix("multidb") else { demoTabs(app: app, view: view); return }
        guard let text = ProcessInfo.processInfo.environment["NIU_MCP_PG_URL"], let u = URLComponents(string: text), let host = u.host else {
            print("screenshot: \(view) needs NIU_MCP_PG_URL"); return
        }
        let shop = "niu_test_shot_shop", crm = "niu_test_shot_crm"
        var c = ConnectionConfig()
        c.kind = .postgres; c.name = "Shop"; c.tag = .staging
        c.host = host; c.port = u.port ?? 5432; c.user = u.user ?? ""; c.database = shop
        let password = u.password ?? ""
        var admin = c; admin.database = String(u.path.dropFirst()); admin.password = password
        let a = PostgresDriver(config: admin)
        guard (try? a.connect()) != nil else { print("screenshot: cannot reach the PostgreSQL server"); return }
        for db in [shop, crm] { _ = try? a.execute("DROP DATABASE IF EXISTS \(db) WITH (FORCE)"); _ = try? a.execute("CREATE DATABASE \(db)") }
        let setup = [
            shop: ["CREATE TABLE customers (id serial PRIMARY KEY, name text, email text, country text)",
                   "CREATE TABLE orders (id serial PRIMARY KEY, customer_id int REFERENCES customers, total numeric(10,2), status text)",
                   "CREATE TABLE products (id serial PRIMARY KEY, name text, price numeric(10,2))",
                   "INSERT INTO customers (name, email, country) VALUES ('Ada Lovelace','ada@example.com','GB'),('Grace Hopper','grace@example.com','US'),('Joan Clarke','joan@example.com','GB'),('Hedy Lamarr','hedy@example.com','AT')",
                   "INSERT INTO orders (customer_id, total, status) VALUES (1, 120.50, 'paid'),(2, 89.90, 'shipped'),(1, 15.00, 'pending'),(3, 230.00, 'paid'),(4, 42.10, 'refunded')"],
            crm: ["CREATE TABLE contacts (id serial PRIMARY KEY, name text, company text, phone text)",
                  "CREATE TABLE deals (id serial PRIMARY KEY, contact_id int REFERENCES contacts, stage text, amount numeric(12,2))",
                  "INSERT INTO contacts (name, company, phone) VALUES ('Marie Curie','Radium Ltd','+33 1 23 45 67'),('Alan Turing','Bletchley Co','+44 20 7946 0000'),('Katherine Johnson','Orbit Inc','+1 757 555 0100')",
                  "INSERT INTO deals (contact_id, stage, amount) VALUES (1,'proposal',12000),(2,'won',48000),(3,'lead',3500)"],
        ]
        for (db, sts) in setup {
            var cc = admin; cc.database = db
            let d = PostgresDriver(config: cc)
            guard (try? d.connect()) != nil else { continue }
            for st in sts { _ = try? d.execute(st) }
            d.close()
        }
        cleanups.append {
            for db in [shop, crm] { _ = try? a.execute("DROP DATABASE IF EXISTS \(db) WITH (FORCE)") }
            a.close()
        }
        app.store.upsert(c)
        app.main.resort()
        app.main.connect(c, password: password, sshPassword: nil, save: false)
        app.main.sidebarSelection = .connection(c.id)
        let main = app.main
        var second: DatabaseSpace?
        after({ main.workspaces[c.id].map { $0.state == .ready && !$0.primary.loadingItems && !$0.primary.items.isEmpty } ?? false }) {
            guard let ws = main.workspaces[c.id] else { return }
            if let t = ws.primary.items.first(where: { $0.name == "orders" }) { ws.openTable(t, in: ws.primary) }
            second = ws.openDatabase(crm)
        }
        after({ second.map { $0.state == .ready && !$0.loadingItems && !$0.items.isEmpty } ?? false }) {
            guard let ws = main.workspaces[c.id], let s = second else { return }
            if let t = s.items.first(where: { $0.name == "deals" }) { ws.openTable(t, in: s) }
            ws.openQueryTab("SELECT stage, sum(amount)\nFROM deals\nGROUP BY stage;", in: s)
            if let t = ws.primary.items.first(where: { $0.name == "customers" }) { ws.openTable(t, in: ws.primary) }
        }
    }

    /// The demo SQLite connection with a few tabs (and, for grid-font, its table in the chosen font).
    private static func demoTabs(app: AppDelegate, view: String) {
        let main = app.main
        guard let d = app.store.connections.first(where: { $0.kind == .sqlite }) else { return }
        main.connect(d.id)
        main.sidebarSelection = .connection(d.id)
        after({ main.selectedWorkspace.map { $0.state == .ready && !$0.items.isEmpty } ?? false }) {
            guard let ws = main.selectedWorkspace else { return }
            let tables = ws.items.filter { $0.kind == .table }
            for t in tables.prefix(view == "grid-font" ? 1 : 2) { ws.openTable(t) }
            if view.hasPrefix("tabs-") { ws.openQueryTab("SELECT *\nFROM \(tables.first?.name ?? "x")\nLIMIT 20;") }
            if view == "tabs-horizontal", ws.tabs.count > 1 { ws.selectedTab = ws.tabs[1].id }
            if let first = ws.tabs.first, view == "grid-font" { ws.selectedTab = first.id }
        }
    }
}
