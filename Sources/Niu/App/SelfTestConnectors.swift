import Foundation

@MainActor
enum SelfTestConnectors {
    private static func failureCases(_ base: String, _ check: (Bool, String) -> Void) {
        var config = ConnectionConfig()
        config.kind = .pawrly
        config.password = "demo-token"
        for url in ["https://", "ftp://example.org", "http://example.org", "https://user@example.org",
                    "https://user:pass@example.org", "https://example.org/?q=1", "https://example.org/#fragment",
                    "https://example.org:99999"] {
            config.options["service.url"] = url
            check((try? config.checkedServiceURL()) == nil, "Resilience: invalid endpoint \(url)")
        }
        config.options["service.url"] = base
        let driver = PawrlyDriver(config: config)
        for key in ["missing", "extra", "duplicate", "empty", "flag", "partial", "rows", "error"] {
            do {
                _ = try driver.query("SELECT broken_\(key) FROM demo.items")
                check(false, "Resilience: Pawrly \(key)")
            } catch {
                let expected = key == "partial" ? L("Pawrly returned an incomplete result. Filter the query or add LIMIT.")
                                                : L("Unexpected Pawrly response.")
                check(error.localizedDescription == expected, "Resilience: Pawrly \(key)")
            }
        }
        typealias G = GraphQLAPI
        let replies: [(String, [String: Any])] = [
            ("no data", [:]), ("scalar data", ["data": 3]), ("empty data", ["data": [String: Any]()]),
            ("wrong alias", ["data": ["other": true]]), ("null result", ["data": ["result": NSNull()]]),
            ("invalid errors", ["data": ["result": true], "errors": "failed"]),
            ("empty message", ["errors": [["message": ""]]]),
            ("user error", ["data": ["result": ["userErrors": [["message": "invalid"]]]]])
        ]
        for (name, reply) in replies {
            check(G.mutationProblem(reply)?.isEmpty == false, "Resilience: GraphQL mutation \(name)")
        }
        let state = G.State(table: "items", after: "last")
        let pages: [(String, [String: Any])] = [
            ("repeated cursor", ["nodes": [["id": 1]], "pageInfo": ["hasNextPage": true, "endCursor": "last"]]),
            ("missing cursor", ["nodes": [["id": 1]], "pageInfo": ["hasNextPage": true]]),
            ("invalid nodes", ["nodes": "invalid"]), ("invalid edges", ["edges": [["bad": 1]]])
        ]
        for (name, reply) in pages {
            let page = try? G.page(reply, state: state, byID: false, columns: [], first: 1, endpoint: URL(fileURLWithPath: "/"))
            check(page == nil, "Resilience: GraphQL \(name)")
        }
        for sql in ["UPDATE demo.items SET id = 0", "DROP TABLE demo.items"] {
            check((try? requireReadQuery(sql)) == nil, "Resilience: read-only \(sql)")
        }
    }

    static func run(_ base: String, _ check: (Bool, String) -> Void) {
        failureCases(base, check)
        var c = ConnectionConfig()
        c.kind = .odata
        c.password = "demo-token"
        c.options["service.url"] = base + "/odata/"
        do {
            let driver = BusinessCentralDriver(config: c)
            try driver.connect()
            let data = try driver.block("GET customers", database: "api/odata", company: nil, maxRows: 10, cancelled: { false })
            check(data.1 == [["007"]], "OData: reads a root entity set without a BC company")
            check(driver.save([], database: "api/odata").error != nil, "OData: no writes")
        } catch { check(false, "OData: \(error)") }

        c.kind = .pawrly
        c.options["service.url"] = base
        var pawrly: PawrlyDriver?
        do {
            let driver = PawrlyDriver(config: c)
            try driver.connect()
            pawrly = driver
            let tables = try driver.tables(schema: "demo")
            let cols = try tables.first.map { try driver.columns(of: $0) }
            check(cols?.first?.type == "Int64", "Pawrly: tables and columns")
            let data = try driver.query("SELECT * FROM demo.items")
            check(data.rows == [["7", nil]], "Pawrly: typed JSON and nulls")
            check((try? driver.query("SELECT incomplete FROM demo.items")) == nil, "Pawrly: refuses partial data")
            check((try? driver.query("DELETE FROM demo.items")) == nil, "Pawrly: no writes")
        } catch { check(false, "Pawrly: \(error)") }

        c = ConnectionConfig()
        c.kind = .steampipe
        let pg = PostgresDriver(config: c)
        check(pg.currentDatabase == "steampipe" && c.kind.defaultPort == 9193, "Steampipe: service defaults")
        check(GlobalSQLSource.dialect(.steampipe) == .postgres, "Steampipe: PostgreSQL blocks")

        let environment = ProcessInfo.processInfo.environment
        join(base, environment, check)
        SelfTestGraphQL.pure(check)
        SelfTestEditorCompletion.live(environment, pawrly: pawrly, check)
        if let url = environment["NIU_TEST_GRAPHQL"] { SelfTestGraphQL.live(url, check) }
        if let path = environment["NIU_TEST_PAWRLY"] {
            var local = ConnectionConfig()
            local.kind = .pawrly
            local.options["pawrly.workspace"] = path
            do {
                let cli = PawrlyDriver(config: local)
                try cli.connect()
                let result = try cli.query("SELECT id, code, NULL AS missing, '' AS empty_text FROM data.demo")
                check(result.rows == [["7", "C001", nil, ""]], "Pawrly: CLI, projection order, null and empty")
            } catch { check(false, "Pawrly CLI: \(error)") }
        }
        if let password = environment["NIU_TEST_STEAMPIPE_PASSWORD"] {
            c.port = 29193
            c.password = password
            do {
                let server = PostgresDriver(config: c)
                try server.connect()
                defer { server.close() }
                let tables = try server.tables(schema: "csv")
                check(tables.contains { $0.name == "demo" }, "Steampipe: CSV foreign table")
                let schema = try SchemaLoader.load(server)
                check(schema.tables.contains { $0.name == "demo" }, "Steampipe: SQL completion catalog")
                _ = try server.execute("BEGIN READ ONLY")
                let rs = try server.query("SELECT code FROM csv.demo")
                _ = try server.execute("ROLLBACK")
                check(rs.rows == [["C001"]], "Steampipe: real query")
            } catch { check(false, "Steampipe: \(error)") }
        }

        c = ConnectionConfig()
        c.kind = .duckdb
        do {
            let driver = DuckDriver(config: c)
            try driver.connect()
            defer { driver.close() }
            let schemas = try driver.schemas()
            check(schemas.contains("main"), "DuckDB: native engine and schemas")
            _ = try SchemaLoader.load(driver)
            let data = try driver.query("SELECT sum(i) AS total, '007' AS code, NULL AS missing FROM range(4) t(i)")
            check(data.rows == [["6", "007", nil]], "DuckDB: aggregate, leading zeros and NULL")
            check((try? driver.query("CREATE TABLE bad(i INTEGER)")) == nil, "DuckDB: no writes")
            let csv = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".csv")
            try Data("id\n7\n".utf8).write(to: csv)
            defer { try? FileManager.default.removeItem(at: csv) }
            let sql = "SELECT * FROM read_csv(" + driver.dialect.literal(csv.path) + ")"
            check((try? driver.query(sql)) == nil, "DuckDB: local files disabled by default")
            c.options["duckdb.external"] = "1"
            let ext = DuckDriver(config: c)
            try ext.connect()
            defer { ext.close() }
            if let dir = environment["NIU_TEST_DUCKDB"] {
                let file = dir + "/fixture.duckdb"
                var fc = ConnectionConfig()
                fc.kind = .duckdb
                fc.filePath = file
                let db = DuckDriver(config: fc)
                try db.connect()
                defer { db.close() }
                let catalog = try SchemaLoader.load(db)
                check(catalog.tables.contains { $0.name == "sales" && $0.columns.contains("amount") }, "DuckDB: file catalog")
                let numbers = try db.query("SELECT amount FROM main.sales")
                check(numbers.rows == [["1.2300"]], "DuckDB: decimal precision")
                let parquet = try ext.query("SELECT code FROM read_parquet(" + ext.dialect.literal(dir + "/sales.parquet") + ")")
                check(parquet.rows == [["C001"]], "DuckDB: Parquet file")
            }
            let rows = try ext.query(sql).rows
            check(rows == [["7"]], "DuckDB: CSV with explicit external access")
        } catch { check(false, "DuckDB: \(error)") }
    }

    // Always exercise the native DuckDB + OData path. With the optional CSV
    // fixtures, the same statement also joins two live external engines.
    private static func join(_ base: String, _ env: [String: String], _ check: (Bool, String) -> Void) {
        var odata = ConnectionConfig()
        odata.kind = .odata
        let remote = env["NIU_TEST_ODATA"]
        if remote == nil { odata.password = "demo-token" }
        odata.options["service.url"] = remote ?? base + "/odata"
        var duck = ConnectionConfig()
        duck.kind = .duckdb
        if let dir = env["NIU_TEST_DUCKDB"] { duck.filePath = dir + "/fixture.duckdb" }
        var configs = [("od", odata), ("duck", duck)]
        let customers = remote == nil ? "GET customers" : "GET Customers?$select=Number"
        let sales = duck.filePath.isEmpty ? "SELECT '007' AS num, 'C001' AS code" : "SELECT num, code FROM sales"
        var blocks = ["o AT @od AS (\(customers))", "d AT @duck AS (\(sales))"]
        if remote != nil {
            do {
                let driver = BusinessCentralDriver(config: odata)
                try driver.connect()
                let result = try driver.block("GET Wide", database: "api/odata", company: nil, maxRows: 500, cancelled: { false })
                check(result.0.count == 180 && result.1.count == 500, "OData: 180 columns, 500 rows across pages")
            } catch { check(false, "OData service: \(error)") }
        }
        var from = "o JOIN d ON o.number = d.num"
        if let file = env["NIU_TEST_PAWRLY"] {
            var c = ConnectionConfig()
            c.kind = .pawrly
            c.options["pawrly.workspace"] = file
            configs.append(("paw", c))
            blocks.append("p AT @paw AS (SELECT code FROM data.demo)")
            from += " JOIN p ON d.code = p.code"
        }
        if let pass = env["NIU_TEST_STEAMPIPE_PASSWORD"] {
            var c = ConnectionConfig()
            c.kind = .steampipe
            c.port = 29193
            c.password = pass
            configs.append(("steam", c))
            blocks.append("s AT @steam AS (SELECT code FROM csv.demo)")
            from += " JOIN s ON d.code = s.code"
        }
        let sources = configs.map { alias, c in
            GlobalSQLSource(alias: alias, connectionName: alias, database: c.kind == .odata ? "api/odata" : "",
                            kind: c.kind, tag: .local, session: DBSession(config: c), catalog: .empty)
        }
        let model = GlobalSQLModel(sources: { sources }, store: ConnectionStore())
        defer { model.close(); sources.forEach { $0.session.close() } }
        model.text = "WITH " + blocks.joined(separator: ",\n") + "\nSELECT o.number, d.code FROM " + from
        model.run()
        let done = SelfTestForeignKeys.spin(30, until: { !model.running })
        check(done && model.error == nil && model.result?.rows == [["007", "C001"]],
              "Global SQL: joined \(configs.count) connectors \(model.error ?? "")")
    }
}
