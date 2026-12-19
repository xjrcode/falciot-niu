import FalciotBusinessCentral
import Foundation
import Network

/// Business Central as a connection (MECHANICS.md, "Business Central"). Offline: a fake server on a loopback port plays
/// Microsoft Entra and the Business Central APIs, with invented companies and rows.
/// - pure: addresses (https only, http just to this Mac), path segments, the token form, type labels, JSON values as
///   cells, rows as a grid, errors in plain words, `$orderby` text, pages merged under the rows;
/// - the driver: the token (client credentials, sent once), the companies over two pages, the API families from
///   apiRoutes, the `$metadata` tables and columns, a table's first page and the next one (Prefer page size, read-only
///   intent, the bearer token on every read), a next link on another server or repeated refused, a wrong secret
///   reported with Entra's own description;
/// - the workspace: the families are the databases, the companies the schemas, the entity sets the tables; a table
///   opens as an OData tab that reads every page on Load All; another company reads that company's rows.
enum SelfTestBusinessCentral {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        pure(check)
        live(check)
    }

    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }

    // MARK: pure

    @MainActor
    private static func pure(_ check: (Bool, String) -> Void) {
        typealias D = BusinessCentralDriver
        func secure(_ s: String) -> Bool { URL(string: s).map(D.secure) ?? false }
        check(secure("https://api.businesscentral.dynamics.com/v2.0/t/production") && secure("http://127.0.0.1:8080/bc")
              && secure("http://localhost/x") && secure("http://[::1]:9/x"),
              "bc: https, and http to this Mac, may carry the token")
        check(!secure("http://example.com/bc") && !secure("ftp://127.0.0.1/") && !secure("https:///nohost") && !secure("http://127.0.0.2/"),
              "bc: http elsewhere, other schemes and addresses without a host may not")
        check(D.pathSegment("contoso.onmicrosoft.com") == "contoso.onmicrosoft.com" && D.pathSegment("a b/c?d#e") == "a%20b%2Fc%3Fd%23e",
              "bc: a tenant or environment is one path segment")
        check(D.form([("client_secret", "a+b=c&d e"), ("scope", "https://x/.default")]) == "client_secret=a%2Bb%3Dc%26d%20e&scope=https%3A%2F%2Fx%2F.default",
              "bc: the token form encodes every reserved character")
        check(D.typeLabel("Edm.String") == "String" && D.typeLabel("Microsoft.NAV.contactType") == "contactType"
              && D.typeLabel("Collection(Edm.Guid)") == "[Guid]", "bc: type labels")
        check(D.cell(nil) == nil && D.cell(NSNull()) == nil && D.cell("x") == "x" && D.cell(NSNumber(value: true)) == "true"
              && D.cell(NSNumber(value: 12.5)) == "12.5" && D.cell(["b": 1, "a": "x"]) == #"{"a":"x","b":1}"#,
              "bc: JSON values as cells (null, text, booleans, numbers, objects as sorted compact JSON)")
        check(D.problem(status: 401, body: Data()) == L("Business Central did not accept the credentials (HTTP 401).")
              && D.problem(status: 400, body: Data(#"{"error":{"code":"BadRequest","message":"Invalid filter."}}"#.utf8))
              == String(format: L("Business Central answered with HTTP %d."), 400) + " Invalid filter."
              && D.problem(status: 302, body: Data()) == String(format: L("Business Central answered with a redirect (HTTP %d), not followed."), 302),
              "bc: failed answers in plain words, with the server's own message")
        check(D.shown(URL(string: "https://h/v2.0/t/e/api/v2.0/companies")!, root: "https://h/v2.0/t/e") == "api/v2.0/companies",
              "bc: the query log shows paths after the root")

        let orders = ODataTableModel.orders(" number desc , displayName,  balance ASC ,")
        check(orders.map(\.name) == ["number", "displayName", "balance"] && orders.map(\.descending) == [true, false, false]
              && OData.Query(orderBy: orders).queryString == "$orderby=number%20desc,displayName%20asc,balance%20asc",
              "bc: $orderby text as order items")

        // Global SQL blocks: GET and a table, the options encoded once.
        let req = try? D.blockRequest("  GET /customers?$filter=displayName eq 'Demo Café' and balance gt 0&$select=number\n")
        check(req?.table == "customers" && req?.query == "$filter=displayName%20eq%20'Demo%20Caf%C3%A9'%20and%20balance%20gt%200&$select=number",
              "bc: a block's table and options (\(req?.query ?? "-"))")
        check((try? D.blockRequest("customers?$filter=a%20eq%201"))?.query == "$filter=a%20eq%201" && (try? D.blockRequest("customers"))?.query == "",
              "bc: GET may be left out, encoded options stay as they are")
        check((try? D.blockRequest("DELETE customers")) == nil && (try? D.blockRequest("GET customers(1)/lines")) == nil
              && (try? D.blockRequest("GET ")) == nil, "bc: other methods, paths and empty blocks are refused")
        check(D.typeClass("Decimal") == .decimal && D.typeClass("Int32") == .integer && D.typeClass("Boolean") == .boolean
              && D.typeClass("DateTimeOffset") == .timestamp && D.typeClass("Guid") == .uuid && D.typeClass("[String]") == .json
              && D.typeClass("contactType") == .text, "bc: column types as Global SQL type classes")

        // Rows as a grid: the entity's properties in order, then the other keys; annotations left out.
        guard let csdl = CSDL.parse(Data(metadata.utf8)), let type = csdl.entityType("Demo.customer"),
              let target = csdl.targets(webServices: false).first(where: { $0.name == "customers" }) else {
            check(false, "bc: the demo $metadata parses"); return
        }
        let e = D.Entity(target: target, type: type, catalog: csdl)
        let (cols, rows, etags) = D.table([
            ["@odata.etag": "W/\"1\"", "id": "c-1", "number": "C001", "displayName": "Demo Bikes", "balance": 10.5, "blocked": false],
            ["id": "c-2", "number": "C002", "displayName": "Demo Café", "balance": 0, "blocked": true, "salesOrders": [["number": "S1"]]],
        ], entity: e)
        check(cols.map(\.name) == ["id", "number", "displayName", "balance", "blocked", "salesOrders"]
              && cols.map(\.typeName) == ["Guid", "String", "String", "Decimal", "Boolean", "JSON"],
              "bc: grid columns in the entity's order, an expanded relation last (\(cols.map(\.name)))")
        check(rows.count == 2 && rows[0] == ["c-1", "C001", "Demo Bikes", "10.5", "false", nil] && rows[1][5] == #"[{"number":"S1"}]"#
              && etags == ["W/\"1\"", nil], "bc: grid rows and their etags")
        check(D.table([], entity: e).0.map(\.name) == ["id", "number", "displayName", "balance", "blocked"],
              "bc: an empty page still has the entity's columns")

        // A later page with another key widens the grid.
        let page = D.Page(columns: [ColumnInfo(name: "id"), ColumnInfo(name: "extra"), ColumnInfo(name: "number")],
                          rows: [["c-3", "x", "C003"]], etags: [nil], next: nil, count: nil, url: URL(string: "http://127.0.0.1/")!)
        let (mc, mr) = ODataTableModel.merged([ColumnInfo(name: "id"), ColumnInfo(name: "number")], [["c-1", "C001"]], page)
        check(mc.map(\.name) == ["id", "number", "extra"] && mr == [["c-1", "C001", nil], ["c-3", "C003", "x"]],
              "bc: a page with a new key widens the grid, rows in the grid's order")
    }

    // MARK: fake server

    static let metadata = """
    <?xml version="1.0" encoding="utf-8"?>
    <edmx:Edmx Version="4.0" xmlns:edmx="http://docs.oasis-open.org/odata/ns/edmx">
      <edmx:DataServices>
        <Schema Namespace="Demo" xmlns="http://docs.oasis-open.org/odata/ns/edm">
          <EntityType Name="company">
            <Key><PropertyRef Name="id"/></Key>
            <Property Name="id" Type="Edm.Guid" Nullable="false"/>
            <Property Name="name" Type="Edm.String"/>
          </EntityType>
          <EntityType Name="customer">
            <Key><PropertyRef Name="id"/></Key>
            <Property Name="id" Type="Edm.Guid" Nullable="false"/>
            <Property Name="number" Type="Edm.String"/>
            <Property Name="displayName" Type="Edm.String"/>
            <Property Name="balance" Type="Edm.Decimal"/>
            <Property Name="blocked" Type="Edm.Boolean"/>
            <NavigationProperty Name="salesOrders" Type="Collection(Demo.salesOrder)"/>
          </EntityType>
          <EntityType Name="salesOrder">
            <Key><PropertyRef Name="id"/></Key>
            <Property Name="id" Type="Edm.Guid" Nullable="false"/>
            <Property Name="number" Type="Edm.String"/>
          </EntityType>
          <EntityContainer Name="default">
            <EntitySet Name="companies" EntityType="Demo.company"/>
            <EntitySet Name="customers" EntityType="Demo.customer"/>
            <EntitySet Name="salesOrders" EntityType="Demo.salesOrder"/>
          </EntityContainer>
        </Schema>
      </edmx:DataServices>
    </edmx:Edmx>
    """

    /// What the fake server saw.
    struct Seen {
        var tokens = 0
        var reads: [String] = []
        var unauthorized = 0
        var prefer: Set<String> = []
        var intent: Set<String> = []
    }

    static let companyA = "11111111-1111-1111-1111-111111111111", companyB = "22222222-2222-2222-2222-222222222222"

    /// The fake's answer to one request.
    nonisolated static func answer(_ r: MCPHTTPRequest, seen: LockedValue<Seen>) -> MCPHTTPReply {
        let base = "http://" + (r.headers["host"] ?? "127.0.0.1")
        if r.method == "POST" && r.path == "/token" {
            let body = String(decoding: r.body, as: UTF8.self)
            guard body.contains("grant_type=client_credentials"), body.contains("client_id=demo-client"), body.contains("client_secret=demo-secret") else {
                return .json(["error": "invalid_client", "error_description": "AADSTS0000: The demo secret is wrong.\r\nTrace ID: 0"], status: 401)
            }
            seen.update { $0.tokens += 1 }
            return .json(["access_token": "demo-token", "token_type": "Bearer", "expires_in": 3599])
        }
        guard r.method == "GET", r.headers["authorization"] == "Bearer demo-token" else {
            seen.update { $0.unauthorized += 1 }
            return .json(["error": ["code": "Unauthorized", "message": "No token."]], status: 401)
        }
        let path = r.path.removingPercentEncoding ?? r.path
        seen.update {
            $0.reads.append(path)
            if let p = r.headers["prefer"] { $0.prefer.insert(p) }
            if let i = r.headers["data-access-intent"] { $0.intent.insert(i) }
        }
        func rows(_ values: [[String: Any]], next: String? = nil) -> MCPHTTPReply {
            var o: [String: Any] = ["@odata.context": base + "/bc/api/v2.0/$metadata#x", "value": values]
            if let next { o["@odata.nextLink"] = next }
            return .json(o)
        }
        let customersA = "/bc/api/v2.0/companies(\(companyA))/customers"
        if path == "/bc/api/v2.0/$metadata" {
            return MCPHTTPReply(status: 200, headers: ["Content-Type": "application/xml"], body: Data(metadata.utf8))
        } else if path == "/bc/api/v2.0/companies" {
            return rows([["id": companyA, "name": "Demo Bikes", "displayName": "Demo Bikes Ltd"]], next: base + "/bc/api/v2.0/companies?$skiptoken=2")
        } else if path == "/bc/api/v2.0/companies?$skiptoken=2" {
            return rows([["id": companyB, "name": "Demo's Café", "displayName": ""]])
        } else if path.hasPrefix("/bc/api/microsoft/runtime/beta/companies(") && path.hasSuffix(")/apiRoutes") {
            return rows([["route": "demo/sales/v1.0"], ["publisher": "demo", "group": "stock", "version": "v2.0"]])
        } else if path.hasPrefix(customersA) {
            if path.contains("$skiptoken=p2") {
                return rows([["id": "a-3", "number": "C003", "displayName": "Demo Three", "balance": 3, "blocked": false]])
            }
            if path.contains("$filter=elsewhere") { return rows([], next: "http://127.0.0.2:1/bc/api/v2.0/x") }
            if path.contains("$filter=loop") { return rows([["id": "a-9"]], next: base + customersA + "?$filter=loop") }
            return rows([["@odata.etag": "W/\"1\"", "id": "a-1", "number": "C001", "displayName": "Demo One", "balance": 1.5, "blocked": false],
                         ["id": "a-2", "number": "C002", "displayName": "Demo Two", "balance": 0, "blocked": true]],
                        next: base + customersA + "?$skiptoken=p2")
        } else if path.hasPrefix("/bc/api/v2.0/companies(\(companyB))/customers") {
            return rows([["id": "b-1", "number": "B001", "displayName": "Other Company Customer", "balance": 9, "blocked": false]])
        }
        return .json(["error": ["code": "NotFound", "message": "No such demo path."]], status: 404)
    }

    // MARK: live (loopback)

    @MainActor
    private static func live(_ check: (Bool, String) -> Void) {
        let seen = LockedValue(Seen())
        let queue = DispatchQueue(label: "niu.selftest.bc")
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        guard let listener = try? NWListener(using: params) else { check(false, "bc: open a loopback listener"); return }
        let ready = LockedValue(false)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.set(true) } }
        listener.newConnectionHandler = { c in
            MCPHTTPConnection(c, queue: queue, handler: { r in answer(r, seen: seen) }).start()
        }
        listener.start(queue: queue)
        defer { listener.cancel() }
        guard spin(5, until: { ready.get() }), let port = listener.port?.rawValue else { check(false, "bc: loopback listener ready"); return }
        let base = "http://127.0.0.1:\(port)"

        var c = ConnectionConfig()
        c.kind = .businesscentral
        c.name = "Demo BC"
        c.user = "demo-client"
        c.password = "demo-secret"
        c.options[BusinessCentralDriver.rootOption] = base + "/bc/"
        c.options[BusinessCentralDriver.tokenURLOption] = base + "/token"
        c.options[BusinessCentralDriver.pageSizeOption] = "2"

        // A wrong secret: Entra's own first line, never the request.
        var wrong = c
        wrong.password = "not-the-secret"
        do {
            try BusinessCentralDriver(config: wrong).connect()
            check(false, "bc: a wrong secret is refused")
        } catch {
            let m = error.localizedDescription
            check(m == String(format: L("Microsoft Entra did not give a token: %@"), "AADSTS0000: The demo secret is wrong.") && !m.contains("not-the-secret"),
                  "bc: a wrong secret says Entra's reason, without the secret (\(m))")
        }
        var plain = c
        plain.options[BusinessCentralDriver.rootOption] = "http://example.com/bc"
        check((try? BusinessCentralDriver(config: plain).connect()) == nil && seen.get().reads.isEmpty,
              "bc: a plain-http root elsewhere is refused before any read")

        let d = BusinessCentralDriver(config: c)
        do {
            try d.connect()
            let companies = try d.companies()
            check(companies.map(\.name) == ["Demo Bikes", "Demo's Café"] && companies.map(\.displayName) == ["Demo Bikes Ltd", "Demo's Café"],
                  "bc: the companies, over two pages")
            let families = try d.families().map(\.path)
            check(families.first == "api/v2.0" && families.contains("api/demo/sales/v1.0") && families.contains("api/demo/stock/v2.0")
                  && families.last == BusinessCentral.Family.webServices.path, "bc: the API families from apiRoutes (\(families))")
            let tables = try d.tables("api/v2.0").map(\.name)
            check(tables == ["companies", "customers", "salesOrders"], "bc: the entity sets are the tables (\(tables))")
            let cols = try d.columns("api/v2.0", "customers")
            check(cols.map(\.name) == ["id", "number", "displayName", "balance", "blocked"] && cols.first?.isPrimaryKey == true
                  && cols.filter(\.isPrimaryKey).count == 1, "bc: a table's columns, the key marked")

            let a = try d.company(named: "Demo Bikes")
            let first = try d.read("api/v2.0", company: a, table: "customers", query: OData.Query(select: ["id", "number"], orderBy: [.init("number")]))
            check(first.url.absoluteString == base + "/bc/api/v2.0/companies(\(companyA))/customers?$select=id,number&$orderby=number%20asc",
                  "bc: the read's address (\(first.url.absoluteString))")
            check(first.rows.count == 2 && first.etags == ["W/\"1\"", nil] && first.next != nil, "bc: the first page, with its next link")
            if let link = first.next {
                let second = try d.next(link, previous: first.url, first: first.url, seen: [first.url], database: "api/v2.0", table: "customers")
                check(second.rows.map { $0[1] } == ["C003"] && second.next == nil, "bc: the next page, the last")
            }
            let s = seen.get()
            check(s.tokens == 1, "bc: one token for every read (\(s.tokens))")
            check(s.unauthorized == 0 && s.intent == ["ReadOnly"], "bc: every read carries the token and a read-only intent")
            check(s.prefer == ["odata.maxpagesize=2"], "bc: tables are read with the connection's page size (\(s.prefer))")

            do {
                _ = try d.read("api/v2.0", company: a, table: "customers", query: OData.Query(filter: "elsewhere"))
                check(false, "bc: a next link on another server is refused")
            } catch {
                check(error.localizedDescription == L("Business Central's next page is on another server: not followed."),
                      "bc: a next link on another server is refused")
            }
            let loop = try d.read("api/v2.0", company: a, table: "customers", query: OData.Query(filter: "loop"))
            if let again = loop.next {
                do {
                    _ = try d.next(again, previous: loop.url, first: loop.url, seen: [loop.url], database: "api/v2.0", table: "customers")
                    check(false, "bc: a repeated next link is refused")
                } catch {
                    check(error.localizedDescription == L("Business Central's paging gave a link that is not valid, repeated or on another server."),
                          "bc: a repeated next link is refused")
                }
            } else { check(false, "bc: the looping page offers its link") }
            do {
                _ = try d.read("api/v2.0", company: nil, table: "customers", query: OData.Query())
                check(false, "bc: a company's table needs a company")
            } catch {
                check(error.localizedDescription == L("Choose a company first."), "bc: a company's table needs a company")
            }
        } catch {
            check(false, "bc: the driver reads the demo server (\(error.localizedDescription))")
        }
        d.close()

        workspace(c, seen: seen, check)
    }

    @MainActor
    private static func workspace(_ c: ConnectionConfig, seen: LockedValue<Seen>, _ check: (Bool, String) -> Void) {
        let session = DBSession(config: c)
        let ws = WorkspaceModel(session: session)
        defer { ws.closeAll() }
        Task { await ws.connect() }
        guard spin(20, until: { ws.state == .ready && !ws.opening && !ws.primary.loadingItems && !ws.primary.items.isEmpty }) else {
            check(false, "bc: the workspace connects and lists the tables (\(ws.state))"); return
        }
        check(ws.databases.first == "api/v2.0" && ws.databases.contains("api/demo/sales/v1.0") && ws.primary.name == "api/v2.0",
              "bc: the API families are the databases, the standard API open (\(ws.databases))")
        check(ws.primary.schemas == ["Demo Bikes", "Demo's Café"] && ws.primary.currentSchema == "Demo Bikes",
              "bc: the companies are the schemas, the first one chosen")
        check(ws.primary.items.map(\.name) == ["companies", "customers", "salesOrders"], "bc: the entity sets are the tables")
        guard let t = ws.primary.items.first(where: { $0.name == "customers" }) else { return }
        ws.openTable(t, in: ws.primary)
        func model() -> ODataTableModel? {
            for tab in ws.tabs(of: ws.primary) { if case .odata(let m) = tab.content { return m } }
            return nil
        }
        guard let m = model(), spin(10, until: { m.pages == 1 && !m.loading }) else {
            check(false, "bc: a table opens as an OData tab with its first page"); return
        }
        check(m.rows.count == 2 && m.next != nil && m.columns.first?.name == "id" && m.entityColumns.count == 5,
              "bc: the tab shows the first page and offers more")
        m.loadAll()
        check(spin(10, until: { !m.loading && m.next == nil }) && m.rows.count == 3 && m.pages == 2 && m.error == nil,
              "bc: Load All follows the pages to the end (\(m.rows.count) rows, \(m.pages) pages)")
        ws.primary.switchSchema("Demo's Café")
        check(spin(10, until: { !m.loading && m.company == "Demo's Café" && m.rows.first?[1] == "B001" }),
              "bc: another company reads that company's rows")
        check(seen.get().reads.contains { $0.contains("companies(\(companyB))/customers") }, "bc: the company is in the address")
        // A Global SQL block on the connection: every page in the open company, within the row limit.
        let src = GlobalSQLSource(alias: "bc", connectionName: c.name, database: "api/v2.0", kind: .businesscentral, tag: .local,
                                  session: session, catalog: ws.primary.catalog, schema: "Demo Bikes")
        func block(_ body: String, limit: Int) -> Result<GlobalSQLRead, Error>? {
            let box = LockedValue<Result<GlobalSQLRead, Error>?>(nil)
            Task { @MainActor in
                do { box.set(.success(try await GlobalSQLReader.read(body, on: src, limit: limit, cancelled: { false }))) } catch { box.set(.failure(error)) }
            }
            _ = spin(10) { box.get() != nil }
            return box.get()
        }
        if case .success(let r)? = block("GET customers?$select=number,balance", limit: 10) {
            check(r.rows.count == 3 && r.columns.map(\.name).prefix(2) == ["id", "number"] && r.columns.first { $0.name == "balance" }?.type == .decimal,
                  "bc: a Global SQL block reads every page, typed (\(r.rows.count) rows)")
        } else { check(false, "bc: a Global SQL block reads every page") }
        if case .failure(let e)? = block("GET customers", limit: 2) {
            check(e is GlobalSQLReader.LimitExceeded, "bc: a block past the row limit is refused (\(e.localizedDescription))")
        } else { check(false, "bc: a block past the row limit is refused") }
        if case .failure(let e)? = block("DELETE customers", limit: 10) {
            check(e.localizedDescription == L("Only GET reads can run on Business Central here."), "bc: a block that is not a GET is refused")
        } else { check(false, "bc: a block that is not a GET is refused") }

        let before = ws.tabs(of: ws.primary).count
        ws.openTable(t, in: ws.primary)
        check(ws.tabs(of: ws.primary).count == before, "bc: opening the table again brings its tab forward")
    }
}
