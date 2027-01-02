import AppKit
import FalciotBusinessCentral

/// The `global-sql` screenshot scene: a Global SQL tab whose one query joins three open databases of three engines and
/// a GraphQL API, run, with its notes beside the blocks and the joined rows below. The Global SQL button is left
/// unused, so it glows.
///
/// Needs `NIU_MCP_PG_URL`, `NIU_MCP_MYSQL_URL`, `NIU_MONGO_URL` (test servers) and `NIU_TEST_GRAPHQL` (the GraphQL test
/// server of tools/connectors). Everything in it is invented: a PostgreSQL database `niu_test_shot_shop` (customers:
/// the first of the GraphQL store's, with an invented country), a MySQL database `niu_test_shot_billing` (invoices), a
/// MongoDB database `niu_test_shot_events` (signups) and the store's orders. The databases are dropped before the
/// process exits.
extension ScreenshotRunner {
    static let globalSQLViews: Set<String> = ["global-sql", "global-sql-files", "global-sql-colour", "global-sql-values",
                                             "global-sql-joins", "global-sql-joins-list"]

    static let globalSQLShotQuery = """
    WITH
      customers AT @shop AS (
        SELECT id, name, email, country FROM customers
      ),
      billing AT @billing AS (
        SELECT customer_id, SUM(total) AS spent FROM invoices GROUP BY customer_id
      ),
      signups AT @events AS (
        db.signups.find({}, { _id: 0, customer_id: 1, channel: 1 })
      ),
      web AT @store AS (
        { orders(first: 250) { nodes { name customer { email } } } }
      )
    SELECT c.name, c.country, s.channel, b.spent, count(w.name) AS web_orders
    FROM customers c
    JOIN billing b ON b.customer_id = c.id
    LEFT JOIN signups s ON s.customer_id = c.id
    LEFT JOIN web w ON w."customer.email" = c.email
    GROUP BY c.id, c.name, c.country, s.channel, b.spent
    ORDER BY b.spent DESC
    """

    /// Invented countries, one per customer in turn.
    private static let globalSQLCountries = ["ES", "FR", "IT", "SE", "GB", "ES", "DE", "PT", "NL", "CZ", "NO", "FR"]

    /// global-sql-files: the same query without servers, over four SQLite files of invented rows (their blocks in
    /// SQL); global-sql-colour: that, with the colours of the first source open. global-sql-values: blocks that use
    /// another's values, and the guide. global-sql-joins: a sum that counts rows twice and emails that differ only in
    /// their capitals, with their warnings; global-sql-joins-list: that, with the Joins popover open.
    private static func globalSQLFiles(app: AppDelegate, view: String) {
        let choose = view == "global-sql-colour", values = view == "global-sql-values", joins = view.hasPrefix("global-sql-joins")
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("niu-shot-gsql-\(getpid())", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        cleanups.append { try? FileManager.default.removeItem(at: dir) }
        let people = ["Ada Vidal", "Bruno Costa", "Clara Riba", "Dario Conti", "Elsa Lind", "Felix Moreau", "Greta Holm", "Hugo Serra", "Ines Prat", "Jonas Beck", "Karin Dahl", "Leo Fabre"]
        let ids = Array(people.indices)
        let channels = ["newsletter", "search", "friend", "podcast"]
        func email(_ name: String) -> String { name.lowercased().replacingOccurrences(of: " ", with: ".") + "@example.com" }
        let made: [(String, EnvTag, String)] = [
            ("Shop", .production, "CREATE TABLE customers(id INTEGER PRIMARY KEY, name TEXT, country TEXT, email TEXT); INSERT INTO customers VALUES "
                + ids.map { "(\($0 + 1),'\(people[$0])','\(globalSQLCountries[$0])','\(email(people[$0]))')" }.joined(separator: ",")),
            ("Billing", .staging, "CREATE TABLE invoices(customer_id INTEGER, total NUMERIC); INSERT INTO invoices VALUES "
                + ids.map { "(\($0 + 1),\(($0 * 137) % 480 + 60).9)" }.joined(separator: ",")),
            ("Events", .development, "CREATE TABLE signups(customer_id INTEGER, channel TEXT, email TEXT); INSERT INTO signups VALUES "
                + ids.filter { $0 % 5 != 4 }.map { "(\($0 + 1),'\(channels[$0 % 4])','\($0 % 4 == 1 ? email(people[$0]).capitalized : email(people[$0]))')" }.joined(separator: ",")),
            ("Store", .testing, "CREATE TABLE orders(customer_id INTEGER, name TEXT); INSERT INTO orders VALUES "
                + ids.flatMap { i in (0..<(i * 5 % 4)).map { "(\(i + 1),'#\(1000 + i * 10 + $0)')" } }.joined(separator: ",")),
        ]
        let main = app.main, connections = app.store
        var first: UUID?
        for (name, tag, sql) in made {
            let path = dir.appendingPathComponent(name.lowercased() + ".sqlite").path
            FileManager.default.createFile(atPath: path, contents: nil)
            let d = SQLiteDriver(path: path)
            do { try d.connect(); _ = try d.send(sql) } catch { print("screenshot: \(name): \(error)") }
            d.close()
            var c = ConnectionConfig()
            c.name = name; c.kind = .sqlite; c.filePath = path; c.tag = tag
            connections.upsert(c)
            main.connect(c, password: "", sshPassword: nil, save: false)
            if first == nil { first = c.id }
        }
        guard let first else { return }
        main.resort()
        connections.settings.globalSQL.guideHidden = !values
        let query = joins ? """
            WITH
              customers AT @shop AS (
                SELECT id, country, email FROM customers
              ),
              invoices AT @billing AS (
                SELECT customer_id, total FROM invoices
              ),
              signups AT @events AS (
                SELECT email, channel FROM signups
              ),
              web AT @store AS (
                SELECT customer_id, name FROM orders
              )
            SELECT c.country, SUM(i.total) AS spent, count(w.name) AS web_orders
            FROM customers c
            JOIN invoices i ON i.customer_id = c.id
            JOIN signups s ON s.email = c.email
            LEFT JOIN web w ON w.customer_id = c.id
            GROUP BY c.country
            """ : values ? """
            WITH
              signups AT @events AS (
                SELECT customer_id, channel FROM signups WHERE channel = 'search'
              ),
              customers AT @shop AS (
                SELECT id, name, country FROM customers WHERE id IN (signups.customer_id)
              ),
              web AT @store AS (
                SELECT customer_id, name FROM orders WHERE customer_id IN (customers.id)
              )
            SELECT c.name, c.country, s.channel, count(w.name) AS web_orders
            FROM customers c
            JOIN signups s ON s.customer_id = c.id
            LEFT JOIN web w ON w.customer_id = c.id
            GROUP BY c.id
            """ : globalSQLShotQuery
            .replacingOccurrences(of: "SELECT id, name, email, country FROM", with: "SELECT id, name, country FROM")
            .replacingOccurrences(of: "db.signups.find({}, { _id: 0, customer_id: 1, channel: 1 })", with: "SELECT customer_id, channel FROM signups")
            .replacingOccurrences(of: "{ orders(first: 250) { nodes { name customer { email } } } }", with: "SELECT customer_id, name FROM orders")
            .replacingOccurrences(of: "w.\"customer.email\" = c.email", with: "w.customer_id = c.id")
        var settled: Date?
        after({
            guard main.globalSQLSources().count >= 4 else { return false }
            if settled == nil { settled = Date().addingTimeInterval(1) }
            return Date() >= settled!
        }) {
            guard let ws = main.workspaces[first] else { return }
            main.sidebarSelection = .connection(first)
            main.select(.connection(first))
            ws.openGlobalSQL(main: main, store: connections, text: query)
            guard case .globalSQL(let m)? = ws.activeTab?.content else { return }
            let t = Date().addingTimeInterval(1)
            after({ Date() >= t }) {
                m.run(at: 0)
                after({ if case .done? = m.finalState { return true }; return m.error != nil }) {
                    print("screenshot: marks \(m.columnMarks().sorted { $0.key < $1.key }.map { "\($0.key) \($0.value.note) \($0.value.colour?.id ?? "-")" }) \(m.error ?? "")")
                    if joins {
                        after({ m.joins != nil }) {
                            print("screenshot: joins \(m.lineNotes(now: Date()).map { $0.text }) \(m.joins?.warnings ?? 0)")
                            m.showJoins = view == "global-sql-joins-list"
                        }
                    }
                    if choose { m.choosing = m.readFrom.first?.colourKey }
                }
            }
        }
    }

    static func globalSQLScene(app: AppDelegate, view: String) {
        if view != "global-sql" { globalSQLFiles(app: app, view: view); return }
        let env = ProcessInfo.processInfo.environment
        func server(_ key: String, _ kind: DBKind) -> (ConnectionConfig, String)? {
            guard let text = env[key], let u = URLComponents(string: text), let host = u.host else { return nil }
            var c = ConnectionConfig()
            c.kind = kind; c.host = host; c.port = u.port ?? kind.defaultPort
            c.user = u.user?.removingPercentEncoding ?? ""
            c.database = String(u.path.dropFirst())
            return (c, u.password?.removingPercentEncoding ?? "")
        }
        guard let (pgBase, pgPassword) = server("NIU_MCP_PG_URL", .postgres),
              let (myBase, myPassword) = server("NIU_MCP_MYSQL_URL", .mysql),
              let (mongoBase, mongoPassword) = server("NIU_MONGO_URL", .mongo),
              let graphURL = env["NIU_TEST_GRAPHQL"] else {
            print("screenshot: \(view) needs NIU_MCP_PG_URL, NIU_MCP_MYSQL_URL, NIU_MONGO_URL and NIU_TEST_GRAPHQL"); return
        }

        // GraphQL: the store; its first customers are the shop's (name, email), so its orders join them.
        var store = ConnectionConfig()
        store.name = "Store"; store.kind = .graphql; store.tag = .testing
        store.options["service.url"] = graphURL
        store.options[GraphQLAPI.tokenHeaderOption] = "X-Access-Token"
        let token = "niu-demo-only"
        var probe = store; probe.password = token
        let gd = BusinessCentralDriver(config: probe)
        var people: [(name: String, email: String, country: String)] = []
        if (try? gd.connect()) != nil,
           let first = try? gd.url(GraphQLAPI.database, company: nil, table: "customers", query: OData.Query(select: ["firstName", "lastName", "email"])),
           let page = try? gd.fetch(first, first: first, database: GraphQLAPI.database, table: "customers", size: 12) {
            let names = page.columns.map(\.name)
            if let f = names.firstIndex(of: "firstName"), let l = names.firstIndex(of: "lastName"), let e = names.firstIndex(of: "email") {
                for (i, r) in page.rows.enumerated() {
                    people.append(((r[f] ?? "") + " " + (r[l] ?? ""), r[e] ?? "", globalSQLCountries[i % globalSQLCountries.count]))
                }
            }
        }
        gd.close()
        guard !people.isEmpty else { print("screenshot: cannot read the GraphQL store's customers"); return }

        // PostgreSQL: the customers.
        let shopDB = "niu_test_shot_shop"
        var pgAdmin = pgBase; pgAdmin.password = pgPassword
        let pa = PostgresDriver(config: pgAdmin)
        guard (try? pa.connect()) != nil else { print("screenshot: cannot reach the PostgreSQL server"); return }
        _ = try? pa.execute("DROP DATABASE IF EXISTS \(shopDB) WITH (FORCE)")
        _ = try? pa.execute("CREATE DATABASE \(shopDB)")
        var pgShop = pgAdmin; pgShop.database = shopDB
        let ps = PostgresDriver(config: pgShop)
        if (try? ps.connect()) != nil {
            _ = try? ps.execute("CREATE TABLE customers (id serial PRIMARY KEY, name text NOT NULL, email text, country char(2))")
            let values = people.map { "('\($0.name.replacingOccurrences(of: "'", with: "''"))', '\($0.email)', '\($0.country)')" }
            _ = try? ps.execute("INSERT INTO customers (name, email, country) VALUES " + values.joined(separator: ", "))
            ps.close()
        }

        // MySQL: the invoices, a few per customer.
        let billingDB = "niu_test_shot_billing"
        var myAdmin = myBase; myAdmin.password = myPassword
        let ma = MySQLDriver(config: myAdmin)
        guard (try? ma.connect()) != nil else { print("screenshot: cannot reach the MySQL server"); pa.close(); return }
        _ = try? ma.execute("DROP DATABASE IF EXISTS \(billingDB)")
        _ = try? ma.execute("CREATE DATABASE \(billingDB) CHARACTER SET utf8mb4")
        var myBilling = myAdmin; myBilling.database = billingDB
        let mb = MySQLDriver(config: myBilling)
        if (try? mb.connect()) != nil {
            _ = try? mb.execute("CREATE TABLE invoices (id INT AUTO_INCREMENT PRIMARY KEY, customer_id INT NOT NULL, total DECIMAL(10,2) NOT NULL, issued_on DATE NOT NULL)")
            var rows: [String] = []
            for id in 1...people.count {
                for k in 0..<(1 + (id * 7) % 4) {
                    let total = Double((id * 37 + k * 53) % 180) + 19.9
                    rows.append(String(format: "(%d, %.2f, '2026-%02d-%02d')", id, total, 1 + (id + k) % 11, 1 + (id * 3 + k * 5) % 27))
                }
            }
            _ = try? mb.execute("INSERT INTO invoices (customer_id, total, issued_on) VALUES " + rows.joined(separator: ", "))
            mb.close()
        }

        // MongoDB: how each customer signed up.
        let eventsDB = "niu_test_shot_events"
        var mongoAdmin = mongoBase; mongoAdmin.password = mongoPassword
        let md = MongoDriver(config: mongoAdmin)
        guard (try? md.connect()) != nil else { print("screenshot: cannot reach the MongoDB server"); pa.close(); ma.close(); return }
        try? md.dropDatabase(eventsDB)
        let channels = ["newsletter", "search", "friend", "podcast"]
        let signups = (1...people.count).filter { $0 % 5 != 0 }.map { id in
            BSONDocument([("customer_id", .int32(Int32(id))), ("channel", .string(channels[id % channels.count])),
                          ("signed_at", .datetime(1_767_225_600_000 + Int64(id) * 86_400_000 * 9))])
        }
        _ = try? md.insert(db: eventsDB, coll: "signups", docs: signups)

        cleanups.append {
            _ = try? pa.execute("DROP DATABASE IF EXISTS \(shopDB) WITH (FORCE)"); pa.close()
            _ = try? ma.execute("DROP DATABASE IF EXISTS \(billingDB)"); ma.close()
            try? md.dropDatabase(eventsDB); md.close()
        }

        // The four connections, connected; the PostgreSQL one selected.
        var shop = pgBase; shop.name = "Shop"; shop.tag = .production; shop.database = shopDB
        var billing = myBase; billing.name = "Billing"; billing.tag = .staging; billing.database = billingDB
        var events = mongoBase; events.name = "Events"; events.tag = .development; events.database = eventsDB
        let main = app.main, connections = app.store
        for (c, password) in [(shop, pgPassword), (billing, myPassword), (events, mongoPassword), (store, token)] {
            connections.upsert(c)
            main.connect(c, password: password, sshPassword: nil, save: false)
        }
        main.resort()
        main.sidebarSelection = .connection(shop.id)
        // The explanation at the top of a new tab is closed (it would push the query down); the button stays unused.
        connections.settings.globalSQL.guideHidden = true

        // Once the four are open (and the API one has opened its first table, which selects it), back to the
        // PostgreSQL one.
        var settled: Date?
        after({
            guard main.globalSQLSources().count >= 4 else { return false }
            if settled == nil { settled = Date().addingTimeInterval(1.5) }
            return Date() >= settled!
        }) {
            guard let ws = main.workspaces[shop.id] else { return }
            main.sidebarSelection = .connection(shop.id)
            main.select(.connection(shop.id))
            ws.openGlobalSQL(main: main, store: connections, text: globalSQLShotQuery)
            guard case .globalSQL(let m)? = ws.activeTab?.content else { return }
            // Run once the editor is on screen, from the start of the query.
            let t = Date().addingTimeInterval(1.0)
            after({ Date() >= t }) {
                m.run(at: 0)
                // The cursor at the end of the query, with no selection drawn.
                let t2 = Date().addingTimeInterval(0.5)
                after({ Date() >= t2 }) {
                    guard let tv = m.editor.textView else { return }
                    tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
                }
                // Once the rows are in, the fourth one selected (as a click does), so the Row panel shows its fields.
                after({
                    guard case .done? = m.finalState else { return false }
                    return m.gridActions.coordinator?.table.map { $0.numberOfRows > 3 } ?? false
                }) {
                    let t3 = Date().addingTimeInterval(0.5)
                    after({ Date() >= t3 }) {
                        // Through the model (the grid applies it, also if it is drawn again), and the grid focused.
                        m.rows?.selection = IndexSet(integer: 3)
                        guard let g = m.gridActions.coordinator?.table else { return }
                        g.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
                        _ = g.window?.makeFirstResponder(g)
                        // Checked again every second until the picture, and set again if the grid was drawn anew
                        // without it; each check is printed, so a run's output says what the picture shows.
                        @MainActor func recheck(_ n: Int) {
                            let at = Date().addingTimeInterval(1.0)
                            after({ Date() >= at }) {
                                let g = m.gridActions.coordinator?.table
                                let lost = g?.selectedRow != 3 || m.rows?.selection != IndexSet(integer: 3)
                                if lost {
                                    m.rows?.selection = IndexSet(integer: 3)
                                    g?.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
                                    if let g { _ = g.window?.makeFirstResponder(g) }
                                }
                                print("screenshot: check \(n): \(lost ? "selection was lost, set again" : "row 3 selected")")
                                if n < 8 { recheck(n + 1) }
                            }
                        }
                        recheck(1)
                    }
                }
            }
        }
    }
}
