import AppKit

/// The `global-sql` screenshot scene: a Global SQL tab whose one query joins four open databases of four engines,
/// run, with its notes beside the blocks and the joined rows below. The Global SQL button is left unused, so it glows.
///
/// Needs `NIU_MCP_PG_URL`, `NIU_MCP_MYSQL_URL` and `NIU_MONGO_URL` (test servers). Everything in it is invented:
/// a PostgreSQL database `niu_test_shot_shop` (customers), a MySQL database `niu_test_shot_billing` (invoices), a
/// MongoDB database `niu_test_shot_events` (signups) and a CSV file of reviews in the run's throwaway folder. The
/// databases are dropped before the process exits.
extension ScreenshotRunner {
    static let globalSQLViews: Set<String> = ["global-sql"]

    static let globalSQLShotQuery = """
    WITH
      customers AT @shop AS (
        SELECT id, name, country FROM customers
      ),
      billing AT @billing AS (
        SELECT customer_id, SUM(total) AS spent FROM invoices GROUP BY customer_id
      ),
      signups AT @events AS (
        db.signups.find({}, { _id: 0, customer_id: 1, channel: 1 })
      ),
      reviews AT @reviews AS (
        SELECT customer_id, stars FROM reviews
      )
    SELECT c.name, c.country, s.channel, b.spent, r.stars
    FROM customers c
    JOIN billing b ON b.customer_id = c.id
    LEFT JOIN signups s ON s.customer_id = c.id
    LEFT JOIN reviews r ON r.customer_id = c.id
    ORDER BY b.spent DESC
    """

    /// Invented customers: name and country. Their ids are 1… in this order.
    private static let globalSQLPeople: [(String, String)] = [
        ("Anna Puig", "ES"), ("Emma Dubois", "FR"), ("Luca Rossi", "IT"), ("Sara Lind", "SE"), ("Tom Baker", "GB"),
        ("Marc Soler", "ES"), ("Lena Vogel", "DE"), ("Inês Costa", "PT"), ("Noah Jansen", "NL"), ("Mia Novak", "CZ"),
        ("Oskar Berg", "NO"), ("Chloé Martin", "FR"),
    ]

    static func globalSQLScene(app: AppDelegate, view: String) {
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
              let (mongoBase, mongoPassword) = server("NIU_MONGO_URL", .mongo) else {
            print("screenshot: \(view) needs NIU_MCP_PG_URL, NIU_MCP_MYSQL_URL and NIU_MONGO_URL"); return
        }
        let people = globalSQLPeople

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
            let values = people.map { "('\($0.0)', '\($0.0.split(separator: " ")[0].lowercased())@example.com', '\($0.1)')" }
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

        // CSV: the reviews, in the run's throwaway folder (removed with it).
        let csv = FileManager.default.temporaryDirectory.appendingPathComponent("niu-shot-\(getpid())/reviews.csv")
        let reviews = (1...people.count).filter { $0 % 4 != 3 }.map { "\($0),\(3 + ($0 * 5) % 3),2026-0\(1 + $0 % 9)-1\($0 % 10)" }
        try? (["customer_id,stars,reviewed_on"] + reviews + [""]).joined(separator: "\n").write(to: csv, atomically: true, encoding: .utf8)

        cleanups.append {
            _ = try? pa.execute("DROP DATABASE IF EXISTS \(shopDB) WITH (FORCE)"); pa.close()
            _ = try? ma.execute("DROP DATABASE IF EXISTS \(billingDB)"); ma.close()
            try? md.dropDatabase(eventsDB); md.close()
        }

        // The four connections, connected; the PostgreSQL one selected.
        var shop = pgBase; shop.name = "Shop"; shop.tag = .production; shop.database = shopDB
        var billing = myBase; billing.name = "Billing"; billing.tag = .staging; billing.database = billingDB
        var events = mongoBase; events.name = "Events"; events.tag = .development; events.database = eventsDB
        var reviewsCSV = ConnectionConfig(); reviewsCSV.name = "Reviews"; reviewsCSV.kind = .csv; reviewsCSV.tag = .local; reviewsCSV.filePath = csv.path
        let main = app.main, store = app.store
        for (c, password) in [(shop, pgPassword), (billing, myPassword), (events, mongoPassword), (reviewsCSV, "")] {
            store.upsert(c)
            main.connect(c, password: password, sshPassword: nil, save: false)
        }
        main.resort()
        main.sidebarSelection = .connection(shop.id)
        // The explanation at the top of a new tab is closed (it would push the query down); the button stays unused.
        store.settings.globalSQL.guideHidden = true

        // Once the four are open (and the CSV one has opened its table, which selects it), back to the PostgreSQL one.
        var settled: Date?
        after({
            guard main.globalSQLSources().count >= 4 else { return false }
            if settled == nil { settled = Date().addingTimeInterval(1.5) }
            return Date() >= settled!
        }) {
            guard let ws = main.workspaces[shop.id] else { return }
            main.sidebarSelection = .connection(shop.id)
            main.select(.connection(shop.id))
            ws.openGlobalSQL(main: main, store: store, text: globalSQLShotQuery)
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
