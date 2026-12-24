import AppKit
import FalciotBusinessCentral

/// The SQL over API screenshot scenes.
///
/// - `api-sql`: against the GraphQL test server of tools/connectors (invented store data), named by `NIU_TEST_GRAPHQL`
///   (http://127.0.0.1:28081/graphql there; its token is the demo one, `niu-demo-only`): a Global SQL tab whose
///   GraphQL block reads the store's variants and whose SQL block reads a stock count (an invented CSV file in the
///   run's throwaway folder), joined into the variants whose count differs; run, with the fourth row selected so the
///   Row panel shows it.
/// - `api-table`: a public GraphQL API anyone may query without an account (`countriesURL`, open-source country data),
///   its countries opened as a table, Andorra selected and the Row panel open, so the flattened continent shows.
extension ScreenshotRunner {
    static let apiViews: Set<String> = ["api-sql", "api-table"]
    /// The public API of the `api-table` scene.
    static let countriesURL = "https://countries.trevorblades.com/graphql"

    static let apiShotQuery = """
    WITH
      variants AT @store AS (
        { productVariants(first: 250) { nodes { sku title inventoryQuantity product { title } } } }
      ),
      counted AT @warehouse AS (
        SELECT sku, bin, counted FROM stock_count
      )
    SELECT v."product.title" AS product, v.title AS size, c.bin,
           v.inventoryQuantity AS online, c.counted,
           c.counted - v.inventoryQuantity AS difference
    FROM variants v
    JOIN counted c ON c.sku = v.sku
    WHERE c.counted <> v.inventoryQuantity
    ORDER BY abs(c.counted - v.inventoryQuantity) DESC
    """

    static func apiScene(app: AppDelegate, view: String) {
        if view == "api-table" { return countriesScene(app: app) }
        guard let url = ProcessInfo.processInfo.environment["NIU_TEST_GRAPHQL"] else {
            print("screenshot: \(view) needs NIU_TEST_GRAPHQL"); return
        }
        var store = ConnectionConfig()
        store.name = "Store"; store.kind = .graphql; store.tag = .staging
        store.options["service.url"] = url
        store.options[GraphQLAPI.tokenHeaderOption] = "X-Access-Token"
        store.options[GraphQLAPI.mutationsOption] = "1"
        let token = "niu-demo-only"
        let main = app.main, connections = app.store
        var all: [(ConnectionConfig, String)] = [(store, token)]

        if view == "api-sql" {
            // The stock count: every variant with a SKU, a few counted differently, in invented bins.
            var probe = store; probe.password = token
            let d = BusinessCentralDriver(config: probe)
            let db = GraphQLAPI.database
            var lines = ["sku,bin,counted"]
            guard (try? d.connect()) != nil,
                  let first = try? d.url(db, company: nil, table: "productVariants",
                                         query: OData.Query(select: ["sku", "inventoryQuantity"])) else {
                print("screenshot: cannot reach the GraphQL server"); return
            }
            var page: BusinessCentralDriver.Page?
            do { page = try d.fetch(first, first: first, database: db, table: "productVariants", size: 250) }
            catch { print("screenshot: the variants could not be read: \(error)") }
            var n = 0
            while let p = page {
                let names = p.columns.map(\.name)
                guard let si = names.firstIndex(of: "sku"), let qi = names.firstIndex(of: "inventoryQuantity") else {
                    print("screenshot: the variants came with \(names)"); break
                }
                for r in p.rows {
                    guard let sku = r[si], let q = Int(r[qi] ?? "") else { continue }
                    n += 1
                    let off = n % 6 == 0 ? [-3, 2, -1, 5, -2, 1][(n / 6) % 6] : 0
                    let bin = "\(["A", "B", "C", "D"][n % 4])-\(String(format: "%02d", 1 + n % 12))"
                    lines.append("\(sku),\(bin),\(max(0, q + off))")
                }
                page = p.next.flatMap { try? d.fetch($0, first: first, database: db, table: "productVariants", size: 250) }
            }
            d.close()
            print("screenshot: \(n) variants counted")
            let csv = FileManager.default.temporaryDirectory.appendingPathComponent("niu-shot-\(getpid())/stock_count.csv")
            try? (lines + [""]).joined(separator: "\n").write(to: csv, atomically: true, encoding: .utf8)
            var warehouse = ConnectionConfig()
            warehouse.name = "Warehouse"; warehouse.kind = .csv; warehouse.tag = .local; warehouse.filePath = csv.path
            all.append((warehouse, ""))
        }

        for (c, password) in all {
            connections.upsert(c)
            main.connect(c, password: password, sshPassword: nil, save: false)
        }
        main.resort()
        main.sidebarSelection = .connection(store.id)
        connections.settings.globalSQL.guideHidden = true

        var settled: Date?
        after({
            guard main.globalSQLSources().count >= all.count, let ws = main.workspaces[store.id], !ws.items.isEmpty else { return false }
            if settled == nil { settled = Date().addingTimeInterval(1.5) }
            return Date() >= settled!
        }) {
            guard let ws = main.workspaces[store.id] else { return }
            main.sidebarSelection = .connection(store.id)
            main.select(.connection(store.id))
            apiSQL(ws, main: main, store: connections)
        }
    }

    /// `api-table`: the countries of the public API as a table, Andorra's row in the Row panel.
    private static func countriesScene(app: AppDelegate) {
        var c = ConnectionConfig()
        c.name = "Countries"; c.kind = .graphql; c.tag = .testing
        c.options["service.url"] = countriesURL
        let main = app.main, connections = app.store
        connections.upsert(c)
        main.connect(c, password: "", sshPassword: nil, save: false)
        main.resort()
        main.sidebarSelection = .connection(c.id)
        after({ main.workspaces[c.id].map { !$0.items.isEmpty } ?? false }) {
            guard let ws = main.workspaces[c.id] else { return }
            main.select(.connection(c.id))
            guard let t = ws.items.first(where: { $0.name == "countries" }) else {
                print("screenshot: the API lists \(ws.items.map(\.name))"); return
            }
            ws.openTable(t)
            guard case .table(let m)? = ws.activeTab?.content else { return }
            after({ !m.loading && !m.grid.rows.isEmpty && !m.columns.isEmpty }) {
                // The columns one looks at first, in a reading order (the API lists its fields A–Z).
                let names = m.columns.map(\.name)
                print("screenshot: columns \(names)")
                let wanted = ["code", "name", "native", "capital", "continent.name", "currency", "emoji", "phone"].filter(names.contains)
                m.setGridChoice(GridColumnChoice(hidden: names.filter { !wanted.contains($0) }))
                let t = Date().addingTimeInterval(1.0)
                after({ Date() >= t && !m.loading && !m.grid.rows.isEmpty }) {
                    m.columnsMoved(wanted)
                    selectAndorra(m)
                }
            }
        }
    }

    private static func selectAndorra(_ m: TableTabModel) {
        let code = m.grid.columns.firstIndex { $0.name == "code" }
        let row = code.flatMap { i in m.grid.rows.firstIndex { $0[i] == "AD" } } ?? 0
        m.selection = IndexSet(integer: row)
        m.showDetail = true
        print("screenshot: \(m.grid.rows.count) countries, row \(row) selected")
    }

    private static func apiSQL(_ ws: WorkspaceModel, main: MainModel, store: ConnectionStore) {
        ws.openGlobalSQL(main: main, store: store, text: apiShotQuery)
        guard case .globalSQL(let m)? = ws.activeTab?.content else { return }
        let t = Date().addingTimeInterval(1.0)
        after({ Date() >= t }) {
            m.run(at: 0)
            let t2 = Date().addingTimeInterval(0.5)
            after({ Date() >= t2 }) {
                guard let tv = m.editor.textView else { return }
                tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
            }
            after({
                guard case .done? = m.finalState else { return false }
                return m.gridActions.coordinator?.table.map { $0.numberOfRows > 3 } ?? false
            }) {
                let t3 = Date().addingTimeInterval(0.5)
                after({ Date() >= t3 }) {
                    m.rows?.selection = IndexSet(integer: 3)
                    guard let g = m.gridActions.coordinator?.table else { return }
                    g.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
                    _ = g.window?.makeFirstResponder(g)
                }
            }
        }
    }
}
