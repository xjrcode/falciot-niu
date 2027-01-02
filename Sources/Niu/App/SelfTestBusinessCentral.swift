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
///   opens as a table tab (the PostgreSQL one): its filter rows as `$filter`, `$count` for the total, pages by the
///   server's next links, the `$metadata`'s foreign keys, edits saved as PATCH / POST / DELETE checked with the etag,
///   several in one transactional `$batch`; another company reads that company's rows.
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
        let parsed = (try? JSONSerialization.jsonObject(with: Data(#"[75.6, 527.06, 0.1, 1652.62, 3, 2.50, 1e21, -0.000001]"#.utf8))) as? [Any] ?? []
        let shown = parsed.map { D.cell($0) ?? "-" }
        check(shown == ["75.6", "527.06", "0.1", "1652.62", "3", "2.5", "1000000000000000000000", "-0.000001"],
              "bc: decimals shown as written, without the double's noise (\(shown))")
        check(D.problem(status: 401, body: Data()) == L("Business Central did not accept the credentials (HTTP 401).")
              && D.problem(status: 400, body: Data(#"{"error":{"code":"BadRequest","message":"Invalid filter."}}"#.utf8))
              == String(format: L("Business Central answered with HTTP %d."), 400) + " Invalid filter."
              && D.problem(status: 302, body: Data()) == String(format: L("Business Central answered with a redirect (HTTP %d), not followed."), 302),
              "bc: failed answers in plain words, with the server's own message")
        check(D.shown(URL(string: "https://h/v2.0/t/e/api/v2.0/companies")!, root: "https://h/v2.0/t/e") == "api/v2.0/companies",
              "bc: the query log shows paths after the root")

        check(OData.Query(orderBy: [.init("number", descending: true), .init("balance")], count: true).queryString
              == "$orderby=number%20desc,balance%20asc&$count=true", "bc: $orderby and $count")

        // The connection's extra headers and parameters.
        let hs = D.headerLines("X-Demo: 1\n\nAuthorization: Bearer x\nno colon\n Prefer : y\nX-Two:  a: b ")
        check(hs.map(\.0) == ["X-Demo", "X-Two"] && hs.map(\.1) == ["1", "a: b"],
              "bc: extra headers, one per line, the driver's own left out (\(hs.map(\.0)))")
        let ps = D.paramLines("$schemaversion=2.1\n\ntenant = x=y\nflag")
        check(ps.map(\.0) == ["$schemaversion", "tenant", "flag"] && ps.map(\.1) == ["2.1", "x=y", ""], "bc: extra parameters, one per line")
        let withParams = D.adding([("$schemaversion", "2.1"), ("a", "b c")], to: URL(string: "http://127.0.0.1/x?$top=1&A=1")!)
        check(withParams.absoluteString == "http://127.0.0.1/x?$top=1&A=1&$schemaversion=2.1", "bc: extra parameters added once (\(withParams))")

        // The filter rows as $filter.
        let fc = [FilterColumn(name: "number", type: "String"), FilterColumn(name: "balance", type: "Decimal"),
                  FilterColumn(name: "blocked", type: "Boolean"), FilterColumn(name: "id", type: "Guid"), FilterColumn(name: "status", type: "contactType")]
        func f(_ rules: [FilterRule], _ c: FilterCombine = .and) -> String? { try? FilterOData.build(rules, combine: c, columns: fc) }
        check(f([FilterRule(target: .column("number"), op: .equal, value: "O'Brien")]) == "number eq 'O''Brien'"
              && f([FilterRule(target: .column("balance"), op: .greater, value: "10.5")]) == "balance gt 10.5"
              && f([FilterRule(target: .column("blocked"), op: .equal, value: "true")]) == "blocked eq true"
              && f([FilterRule(target: .column("status"), op: .notEqual, value: "Person")]) == "status ne 'Person'",
              "bc: comparisons with each type's literal")
        check(f([FilterRule(target: .column("balance"), op: .inList, value: "1, 2")]) == "(balance eq 1 or balance eq 2)"
              && f([FilterRule(target: .column("balance"), op: .between, value: "1", value2: "5")]) == "(balance ge 1 and balance le 5)"
              && f([FilterRule(target: .column("number"), op: .isNull)]) == "number eq null"
              && f([FilterRule(target: .column("number"), op: .contains, value: "x")]) == "contains(number,'x')"
              && f([FilterRule(target: .column("number"), op: .notContains, value: "x")]) == "not contains(number,'x')"
              && f([FilterRule(target: .column("number"), op: .prefix, value: "C0")]) == "startswith(number,'C0')",
              "bc: lists, ranges, null and the text operators")
        check(f([FilterRule(target: .column("number"), op: .equal, value: "a"), FilterRule(target: .raw, value: "balance gt 1")], .or)
              == "(number eq 'a') or (balance gt 1)", "bc: rows joined, a raw row as an expression")
        check((try? FilterOData.build([FilterRule(target: .column("balance"), op: .equal, value: "abc")], combine: .and, columns: fc)) == nil
              && (try? FilterOData.build([FilterRule(target: .column("number"), op: .like, value: "a%")], combine: .and, columns: fc)) == nil
              && (try? FilterOData.build([FilterRule(target: .column("balance"), op: .contains, value: "1")], combine: .and, columns: fc)) == nil,
              "bc: a value of another type, LIKE and text operators on numbers are refused")

        // Writes: JSON values by type, the body, the row's address, the batch.
        check(D.jsonValue(nil, type: "Edm.String") is NSNull && (D.jsonValue("true", type: "Edm.Boolean") as? Bool) == true
              && (D.jsonValue("12", type: "Edm.Int32") as? NSNumber)?.int64Value == 12 && (D.jsonValue("x1", type: "Edm.Int32") as? String) == "x1"
              && (D.jsonValue("10.50", type: "Edm.Decimal") as? NSDecimalNumber)?.stringValue == "10.5", "bc: cells as JSON values by Edm type")
        let body = String(decoding: D.body([("displayName", "Demo \"One\""), ("balance", "2.5"), ("blocked", nil)],
                                           types: ["displayName": "Edm.String", "balance": "Edm.Decimal", "blocked": "Edm.Boolean"]), as: UTF8.self)
        check(body == #"{"displayName":"Demo \"One\"","balance":2.5,"blocked":null}"#, "bc: a write's body, in the cells' order (\(body))")
        let place = D.Place(family: "api/v2.0", webServices: false, scoped: true, companyID: companyA, companyName: "Demo Bikes", table: "customers",
                            key: [("id", "Edm.Guid")], types: [:])
        let ws = D.Place(family: "ODataV4", webServices: true, scoped: true, companyID: nil, companyName: "Demo's Café", table: "Customer_Card",
                         key: [("No", "Edm.String")], types: [:])
        check(place.rowPath(["id": "a-1"]) == "companies(\(companyA))/customers(a-1)" && place.rowPath(["id": nil]) == nil
              && ws.rowPath(["No": "C 1"]) == "Company('Demo''s%20Caf%C3%A9')/Customer_Card('C%201')",
              "bc: a row's address in the API and in the web services (\(ws.rowPath(["No": "C 1"]) ?? "-"))")
        let batch = (try? JSONSerialization.jsonObject(with: D.batchBody([
            .init(method: .patch, path: "customers(1)", etag: "W/\"1\"", body: Data(#"{"a":1}"#.utf8)),
            .init(method: .delete, path: "customers(2)", etag: nil, body: nil),
            .init(method: .post, path: "customers", etag: nil, body: Data("{}".utf8)),
        ]))) as? [String: Any]
        let reqs = batch?["requests"] as? [[String: Any]] ?? []
        check(reqs.map { $0["id"] as? String } == ["1", "2", "3"] && reqs.map { $0["method"] as? String } == ["PATCH", "DELETE", "POST"]
              && (reqs[0]["headers"] as? [String: String]) == ["If-Match": "W/\"1\"", "Content-Type": "application/json"]
              && (reqs[1]["headers"] as? [String: String]) == ["If-Match": "*"] && (reqs[2]["headers"] as? [String: String]) == ["Content-Type": "application/json"],
              "bc: a $batch body: ids, methods, If-Match (the etag, else *), bodies")
        // Restores from the change history: the opposite request, computed fields left out.
        let rplace = D.Place(family: "api/v2.0", webServices: false, scoped: true, companyID: companyA, companyName: "Demo Bikes", table: "customers",
                             key: [("id", "Edm.Guid")], types: ["id": "Edm.Guid", "displayName": "Edm.String", "balance": "Edm.Decimal", "lastModified": "Edm.DateTimeOffset"],
                             readOnly: ["lastModified"])
        func entry(_ op: ChangeOp, _ row: ChangeRow) -> ChangeEntry {
            ChangeEntry(connectionID: "x", connection: "Demo", tag: "", kind: "businesscentral", database: "api/v2.0", schema: "Demo Bikes",
                        table: "customers", op: op, rows: [row])
        }
        let k1 = [ChangeValue(name: "id", value: "a-1")]
        let rUpd = ChangeRevert.odata(entry(.update, ChangeRow(key: k1, before: [ChangeValue(name: "balance", value: "1.5")], after: [ChangeValue(name: "balance", value: "2")])),
                                      ChangeRow(key: k1, before: [ChangeValue(name: "balance", value: "1.5")], after: [ChangeValue(name: "balance", value: "2")]),
                                      place: rplace, etag: "W/\"4\"")
        let delRow = ChangeRow(key: k1, before: [ChangeValue(name: "id", value: "a-1"), ChangeValue(name: "displayName", value: "Demo"),
                                                 ChangeValue(name: "balance", value: nil), ChangeValue(name: "lastModified", value: "2026-01-01T00:00:00Z")], after: [])
        let rDel = ChangeRevert.odata(entry(.delete, delRow), delRow, place: rplace, etag: nil)
        let rIns = ChangeRevert.odata(entry(.insert, ChangeRow(key: k1, before: [], after: [])), ChangeRow(key: k1, before: [], after: []), place: rplace, etag: "W/\"9\"")
        check(rUpd?.display == #"PATCH companies(\#(companyA))/customers(a-1) {"balance":1.5}"# && rUpd?.etag == "W/\"4\""
              && rDel?.display == #"POST companies(\#(companyA))/customers {"id":"a-1","displayName":"Demo"}"#
              && rIns?.method == .delete && rIns?.etag == "W/\"9\"" && rIns?.path == "companies(\(companyA))/customers(a-1)",
              "bc: restores as PATCH (old values, the row's etag), POST (computed fields left out) and DELETE (\(rDel?.display ?? "-"))")
        let created = D.batchCreated(Data(#"{"responses":[{"id":"1","status":204},{"id":"2","status":201,"body":{"id":"n-1","@odata.etag":"W/\"1\""}}]}"#.utf8),
                                     writes: [.init(method: .delete, path: "x(1)", etag: nil, body: nil), .init(method: .post, path: "x", etag: nil, body: Data("{}".utf8))])
        check(created == [1: ["id": "n-1"]], "bc: the rows a batch created, by write (\(created))")
        let okBatch = Data(#"{"responses":[{"id":"2","status":204},{"id":"1","status":200,"body":{}}]}"#.utf8)
        let badBatch = Data(#"{"responses":[{"id":"1","status":200},{"id":"2","status":412,"body":{"error":{"message":"changed"}}}]}"#.utf8)
        check(D.batchFailure(okBatch, count: 2) == nil && D.batchFailure(badBatch, count: 2)?.index == 1 && D.batchFailure(badBatch, count: 2)?.status == 412
              && D.batchFailure(Data("x".utf8), count: 1) != nil && D.batchFailure(okBatch, count: 3) != nil,
              "bc: a $batch answer: every one ok, the first that failed, or unreadable")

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
        let (mc, mr) = D.merged([ColumnInfo(name: "id"), ColumnInfo(name: "number")], [["c-1", "C001"]], page.columns, page.rows)
        check(mc.map(\.name) == ["id", "number", "extra"] && mr == [["c-1", "C001", nil], ["c-3", "C003", "x"]],
              "bc: a page with a new key widens the grid, rows in the grid's order")

        var acc = mc, data = mr
        D.appendPage(&acc, &data, [ColumnInfo(name: "number"), ColumnInfo(name: "id")], [["C004", "c-4"], ["C005"]])
        D.appendPage(&acc, &data, mc, [["c-6", "C006", "last"]])
        check(acc == mc && data == mr + [["c-4", "C004", nil], [nil, "C005", nil], ["c-6", "C006", "last"]],
              "bc: accumulating sparse, reordered and matching pages leaves old rows intact")

        // Enum members: `_xHHHH_` decoded to read, the $metadata's own name sent back.
        check(D.decodeName("_x0020_") == " " && D.decodeName("Sales_x0020_Order") == "Sales Order" && D.decodeName("Demo_x0027_s")
              == "Demo's" && D.decodeName("a_x00") == "a_x00" && D.decodeName("_x0001F600_") == "😀" && D.decodeName("Plain") == "Plain",
              "bc: enum member names decoded (_x0020_ is a space)")
        check(D.encodeName(" ", members: ["_x0020_", "Customer"]) == "_x0020_" && D.encodeName("Customer", members: ["_x0020_", "Customer"]) == "Customer"
              && D.encodeName("Sales Order", members: []) == "Sales_x0020_Order" && D.encodeName("a_x0020_b", members: []) == "a_x005F_x0020_b",
              "bc: enum values encoded back: the member of the list, else the same escapes")
        let enumFilter = try? FilterOData.build([FilterRule(target: .column("status"), op: .equal, value: " ")], combine: .and,
                                                columns: fc, enums: ["status": ["_x0020_", "Person"]])
        check(enumFilter == "status eq '_x0020_'", "bc: an enum filter sends the member's own name (\(enumFilter ?? "-"))")
        let enumBody = String(decoding: D.body([("status", "Sales Order")], types: ["status": "Demo.status"],
                                               enums: ["status": ["_x0020_", "Sales_x0020_Order"]]), as: UTF8.self)
        check(enumBody == #"{"status":"Sales_x0020_Order"}"#, "bc: a write sends the enum member's own name (\(enumBody))")

        let enumXML = #"<?xml version="1.0"?><edmx:Edmx Version="4.0" xmlns:edmx="http://docs.oasis-open.org/odata/ns/edmx"><edmx:DataServices><Schema Namespace="E" xmlns="http://docs.oasis-open.org/odata/ns/edm"><EnumType Name="kind"><Member Name="_x0020_" Value="0"/><Member Name="Sales_x0020_Order" Value="1"/></EnumType><EntityType Name="doc"><Key><PropertyRef Name="id"/></Key><Property Name="id" Type="Edm.Guid"/><Property Name="kind" Type="E.kind"/><Property Name="note" Type="Edm.String"/></EntityType><EntityContainer Name="c"><EntitySet Name="docs" EntityType="E.doc"/></EntityContainer></Schema></edmx:DataServices></edmx:Edmx>"#
        if let ec = CSDL.parse(Data(enumXML.utf8)), let et = ec.entityType("E.doc"), let tg = ec.targets(webServices: false).first {
            let (_, er, _) = D.table([["id": "1", "kind": "Sales_x0020_Order", "note": "a_x0020_b"], ["id": "2", "kind": "_x0020_"]],
                                     entity: D.Entity(target: tg, type: et, catalog: ec))
            check(er.map { $0[1] } == ["Sales Order", " "] && er[0][2] == "a_x0020_b", "bc: enum cells read decoded, text left as it is")
        } else { check(false, "bc: the enum $metadata parses") }

        // Foreign keys from the $metadata: a referential constraint, and the `<navigation>Id` naming without one.
        if let order = csdl.entityType("Demo.salesOrder"), let customer = csdl.entityType("Demo.customer") {
            let byConstraint = order.navigation.first { $0.name == "customer" }.flatMap { D.link(order, $0, catalog: csdl) }
            let byName = order.navigation.first { $0.name == "salesperson" }.flatMap { D.link(order, $0, catalog: csdl) }
            let collection = customer.navigation.first { $0.name == "salesOrders" }.flatMap { D.link(customer, $0, catalog: csdl) }
            check(byConstraint?.columns == ["customerId"] && byConstraint?.refColumns == ["id"] && byName?.columns == ["salespersonId"]
                  && collection == nil, "bc: foreign keys from constraints and from names, none from a collection")
        } else { check(false, "bc: the demo $metadata has orders") }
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
            <Property Name="customerId" Type="Edm.Guid"/>
            <Property Name="salespersonId" Type="Edm.Guid"/>
            <NavigationProperty Name="customer" Type="Demo.customer">
              <ReferentialConstraint Property="customerId" ReferencedProperty="id"/>
            </NavigationProperty>
            <NavigationProperty Name="salesperson" Type="Demo.salesperson"/>
          </EntityType>
          <EntityType Name="salesperson">
            <Key><PropertyRef Name="id"/></Key>
            <Property Name="id" Type="Edm.Guid" Nullable="false"/>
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
        var openAPIVersion = 1
        var openAPIChecks = 0
        var tokens = 0
        var reads: [String] = []
        var unauthorized = 0
        var prefer: Set<String> = []
        var intent: Set<String> = []
        var extra: Set<String> = []
        /// Writes as `METHOD path If-Match`.
        var writes: [String] = []
        var isolation: Set<String> = []
        /// The demo rows' etag after the writes (a PATCH moves it on).
        var etag = 1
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
        guard ["GET", "POST", "PATCH", "DELETE"].contains(r.method), r.headers["authorization"] == "Bearer demo-token" else {
            seen.update { $0.unauthorized += 1 }
            return .json(["error": ["code": "Unauthorized", "message": "No token."]], status: 401)
        }
        let full = r.path.removingPercentEncoding ?? r.path
        // The connection's extra parameter: noted, then left out so the demo paths below stay as they are.
        let path = full.replacingOccurrences(of: "&$schemaversion=2.1", with: "").replacingOccurrences(of: "?$schemaversion=2.1", with: "")
        if path == "/gateway/docs-json" {
            // The document of an API mounted below /tenant that does not say so (no server, not below /api).
            let spec = #"{"openapi":"3.0.0","servers":[],"paths":{"/api/v1/items":{"get":{"responses":{}}}}}"#
            return MCPHTTPReply(status: 200, headers: ["Content-Type": "application/json"], body: Data(spec.utf8))
        }
        if path == "/api/v1/items" { return .json(["message": "Cannot GET /api/v1/items"], status: 404) }
        if path == "/tenant/api/docs-json" {
            let spec = #"{"openapi":"3.0.0","servers":[],"paths":{"/api/v1/items":{"get":{"responses":{}}}}}"#
            return MCPHTTPReply(status: 200, headers: ["Content-Type": "application/json"], body: Data(spec.utf8))
        }
        if path == "/tenant/api/v1/items" { return .json(["id": 42]) }
        if path == "/openapi.json" {
            seen.update { $0.openAPIChecks += 1 }
            let version = seen.get().openAPIVersion
            if version == 3 { return .json(["error": "offline"], status: 503) }
            let key = version == 1 ? "/customers" : "/orders"
            let type = version == 1 ? "integer" : "string"
            let spec = #"""
            {"openapi":"3.1.0","paths":{
              "\#(key)":{"get":{},"delete":{}},
              "/write":{"post":{}},
              "/orders/{id}/lines":{"get":{"responses":{"200":{"content":{"application/json":{"schema":{"type":"array","items":{"properties":{"id":{"type":"\#(type)"}}}}}}}}}}
            }}
            """#
            return MCPHTTPReply(status: 200, headers: ["Content-Type": "application/json"], body: Data(spec.utf8))
        }
        if path == "/customers" { return .json(["value": [["name": "Ada"]], "next": "/more"]) }
        if path == "/more" { return .json(["value": [["name": "Jo"]]]) }
        if path == "/orders/42/lines" { return .json(["id": 42]) }
        if path == "/odata/$metadata" {
            return MCPHTTPReply(status: 200, headers: ["Content-Type": "application/xml"], body: Data(metadata.utf8))
        }
        if path == "/odata/customers" { return .json(["value": [["number": "007"]]]) }
        if path == "/v1/tables" { return .json(["tables": [["name": ["schema": "demo", "table": "items"]]]]) }
        if path == "/v1/tables/demo.items" {
            return .json(["columns": [["name": "id", "data_type": "Int64", "nullable": false]]])
        }
        if path == "/v1/sql", r.method == "POST" {
            let body = String(decoding: r.body, as: UTF8.self)
            if body.contains("broken_") {
                var response: [String: Any] = ["columns": ["id"], "rows": [["id": 7]], "truncated": false]
                if body.contains("broken_missing") { response["rows"] = [["other": 1]] }
                if body.contains("broken_extra") { response["rows"] = [["id": 1, "other": 2]] }
                if body.contains("broken_duplicate") { response["columns"] = ["id", "id"] }
                if body.contains("broken_empty") { response["columns"] = []; response["rows"] = [] }
                if body.contains("broken_flag") { response["truncated"] = 0 }
                if body.contains("broken_partial") { response["truncated"] = true }
                if body.contains("broken_rows") { response["rows"] = "invalid" }
                if body.contains("broken_error") { response["error"] = ["message": "failed"] }
                return .json(response)
            }
            return .json(["columns": ["id", "tag"], "rows": [["id": 7, "tag": NSNull()]],
                          "truncated": String(decoding: r.body, as: UTF8.self).contains("incomplete")])
        }
        let customersA = "/bc/api/v2.0/companies(\(companyA))/customers"
        if r.method != "GET" {
            // Writes: the demo row a-1 is at etag W/"n"; a write naming another etag is refused, as Business Central does.
            func write(_ method: String, _ path: String, _ ifMatch: String?) -> Int {
                seen.update { $0.writes.append([method, path, ifMatch ?? "-"].joined(separator: " ")) }
                if method == "POST" { return 201 }
                let current = "W/\"\(seen.get().etag)\""
                if path.hasSuffix("customers(a-1)"), let m = ifMatch, m != "*", m != current { return 412 }
                if method == "PATCH" && path.hasSuffix("customers(a-1)") { seen.update { $0.etag += 1 } }
                return method == "DELETE" ? 204 : 200
            }
            if r.method == "POST" && path == "/bc/api/v2.0/$batch" {
                seen.update { s in if let i = r.headers["isolation"] { s.isolation.insert(i) } }
                let o = (try? JSONSerialization.jsonObject(with: r.body)) as? [String: Any]
                let reqs = o?["requests"] as? [[String: Any]] ?? []
                // A transactional batch: the etag only moves when every request is kept.
                let before = seen.get().etag
                var out: [[String: Any]] = []
                for q in reqs {
                    let st = write(q["method"] as? String ?? "", "/bc/api/v2.0/" + (q["url"] as? String ?? ""),
                                   (q["headers"] as? [String: String])?["If-Match"])
                    var a: [String: Any] = ["id": q["id"] ?? NSNull(), "status": st, "headers": [:]]
                    if st == 201 { a["body"] = ["@odata.etag": "W/\"1\"", "id": "a-new", "displayName": "Demo New"] }
                    if st == 412 { a["body"] = ["error": ["code": "Request_EntityChanged", "message": "Another user has already changed the record."]] }
                    out.append(a)
                }
                if out.contains(where: { ($0["status"] as? Int ?? 0) >= 300 }) { seen.update { $0.etag = before } }
                return .json(["responses": out])
            }
            let st = write(r.method, path, r.headers["if-match"])
            if st == 412 { return .json(["error": ["code": "Request_EntityChanged", "message": "Another user has already changed the record."]], status: 412) }
            return st == 204 ? MCPHTTPReply(status: 204, headers: [:], body: Data()) : .json(["id": "a-1"], status: st)
        }
        seen.update {
            $0.reads.append(path)
            if let x = r.headers["x-demo"] { $0.extra.insert("header " + x) }
            if full.contains("$schemaversion=2.1") { $0.extra.insert("param") }
            if let p = r.headers["prefer"] { $0.prefer.insert(p) }
            if let i = r.headers["data-access-intent"] { $0.intent.insert(i) }
        }
        func rows(_ values: [[String: Any]], next: String? = nil, count: Int? = nil) -> MCPHTTPReply {
            var o: [String: Any] = ["@odata.context": base + "/bc/api/v2.0/$metadata#x", "value": values]
            if let next { o["@odata.nextLink"] = next }
            if let count, path.contains("$count=true") { o["@odata.count"] = count }
            return .json(o)
        }
        if path == "/bc/api/v2.0/$metadata" {
            return MCPHTTPReply(status: 200, headers: ["Content-Type": "application/xml"], body: Data(metadata.utf8))
        } else if path == "/bc/api/v2.0/companies" {
            return rows([["id": companyA, "name": "Demo Bikes", "displayName": "Demo Bikes Ltd"]], next: base + "/bc/api/v2.0/companies?$skiptoken=2")
        } else if path == "/bc/api/v2.0/companies?$skiptoken=2" {
            return rows([["id": companyB, "name": "Demo's Café", "displayName": ""]])
        } else if path.hasPrefix("/bc/api/microsoft/runtime/beta/companies(") && path.hasSuffix(")/apiRoutes") {
            return rows([["route": "demo/sales/v1.0"], ["publisher": "demo", "group": "stock", "version": "v2.0"]])
        } else if path.hasPrefix(customersA + "(a-1)") {
            // One row by its key: an object, not a list.
            return .json(["@odata.etag": "W/\"\(seen.get().etag)\"", "id": "a-1", "number": "C001", "displayName": "Demo One", "balance": 1.5, "blocked": false])
        } else if path.hasPrefix(customersA) {
            if path.contains("$top=0") { return rows([], count: path.contains("$filter=number") ? 1 : 3) }
            if path.contains("$skiptoken=p2") {
                return rows([["id": "a-3", "number": "C003", "displayName": "Demo Three", "balance": 3, "blocked": false]], count: 3)
            }
            if path.contains("$filter=number eq 'C002'") {
                return rows([["id": "a-2", "number": "C002", "displayName": "Demo Two", "balance": 0, "blocked": true]], count: 1)
            }
            if path.contains("$filter=elsewhere") { return rows([], next: "http://127.0.0.2:1/bc/api/v2.0/x") }
            if path.contains("$filter=loop") { return rows([["id": "a-9"]], next: base + customersA + "?$filter=loop") }
            let tag = "W/\"\(seen.get().etag)\""
            return rows([["@odata.etag": tag, "id": "a-1", "number": "C001", "displayName": "Demo One", "balance": 1.5, "blocked": false],
                         ["@odata.etag": "W/\"7\"", "id": "a-2", "number": "C002", "displayName": "Demo Two", "balance": 0, "blocked": true]],
                        next: base + customersA + "?$skiptoken=p2", count: 3)
        } else if path.hasPrefix("/bc/api/v2.0/companies(\(companyA))/salesOrders") {
            return rows([["id": "o-1", "number": "S001", "customerId": "a-1", "salespersonId": NSNull()]], count: 1)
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

        openAPI(base, seen: seen, check)
        SelfTestConnectors.run(base, check)
        var c = ConnectionConfig()
        c.kind = .businesscentral
        c.name = "Demo BC"
        c.user = "demo-client"
        c.password = "demo-secret"
        c.options[BusinessCentralDriver.rootOption] = base + "/bc/"
        c.options[BusinessCentralDriver.tokenURLOption] = base + "/token"
        c.options[BusinessCentralDriver.pageSizeOption] = "2"
        c.options[BusinessCentralDriver.readReplicaOption] = "1"
        c.options[BusinessCentralDriver.headersOption] = "X-Demo: 1\nAuthorization: Bearer stolen"
        c.options[BusinessCentralDriver.paramsOption] = "$schemaversion=2.1"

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
            check(first.rows.count == 2 && first.etags == ["W/\"1\"", "W/\"7\""] && first.next != nil, "bc: the first page, with its next link")
            if let link = first.next {
                let second = try d.next(link, previous: first.url, first: first.url, seen: [first.url], database: "api/v2.0", table: "customers")
                check(second.rows.map { $0[1] } == ["C003"] && second.next == nil, "bc: the next page, the last")
            }
            let s = seen.get()
            check(s.tokens == 1, "bc: one token for every read (\(s.tokens))")
            check(s.unauthorized == 0 && s.intent == ["ReadOnly"], "bc: every read carries the token, and the read-only intent when asked for")
            check(s.extra == ["header 1", "param"], "bc: the connection's extra header and parameter go with every read (\(s.extra))")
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
        func model() -> TableTabModel? {
            for tab in ws.tabs(of: ws.primary) { if case .table(let m) = tab.content, m.table.name == "customers" { return m } }
            return nil
        }
        guard let m = model(), spin(10, until: { !m.loading && m.grid.rows.count == 2 }) else {
            check(false, "bc: a table opens as a table tab with its first page"); return
        }
        check(m.api != nil && m.modes == [.data] && m.total == 3 && m.hasNextPage && !m.hasPreviousPage && m.grid.columns.first?.name == "id"
              && (m.bytes ?? 0) > 0 && m.lastSQL.hasPrefix("GET api/v2.0/companies(") && m.lastSQL.contains("$count=true"),
              "bc: the tab shows the first page, the $count total, the bytes read and the request (\(m.lastSQL))")
        let idCol = m.grid.columns.firstIndex { $0.name == "id" } ?? 0
        let nameCol = m.grid.columns.firstIndex { $0.name == "displayName" } ?? 0
        check(!m.canEdit(idCol) && m.canEdit(nameCol), "bc: the key is read-only, the other columns editable")
        m.nextPage()
        check(spin(10, until: { !m.loading && m.grid.rows.first?[1] == "C003" }) && m.offset == 2 && !m.hasNextPage && m.hasPreviousPage,
              "bc: the next page follows the server's link (offset \(m.offset))")
        m.prevPage()
        check(spin(10, until: { !m.loading && m.grid.rows.first?[1] == "C001" }) && m.offset == 0, "bc: the previous page comes from the links kept")

        // A filter row: $filter in the address, the total from $count.
        let numberCol = FilterRule(target: .column("number"), op: .equal, value: "C002")
        m.filters = [numberCol]
        m.applyAll()
        check(spin(10, until: { !m.loading && m.grid.rows.count == 1 && m.total == 1 }) && m.applied?.sql == "number eq 'C002'"
              && seen.get().reads.contains { $0.contains("$filter=number eq 'C002'") }, "bc: a filter row runs as $filter (\(m.applied?.sql ?? "-"))")
        m.filters = []
        m.applyAll()
        _ = spin(10, until: { !m.loading && m.grid.rows.count == 2 })

        // Foreign keys from the $metadata: orders point at customers; the customer's Row panel counts them.
        check(m.foreignKeys.incoming.contains { $0.table.name == "salesOrders" && $0.columns == ["customerId"] },
              "bc: the customers' incoming key from the orders (\(m.foreignKeys.incoming.map(\.table.name)))")

        // A relation pointing at another column (a document number) also marks the row's key, which lists them all.
        var lg = GridData(columns: [ColumnInfo(name: "systemId", typeName: "Edm.Guid"), ColumnInfo(name: "no", typeName: "Edm.String")], rows: [])
        var lfks = TableForeignKeys()
        lfks.incoming = [ForeignKey(name: "header", table: TableRef(schema: nil, name: "lines", kind: .table), columns: ["documentNo"],
                                    refTable: TableRef(schema: nil, name: "headers", kind: .table), refColumns: ["no"])]
        TableTabModel.markLinks(&lg, lfks, rowKey: ["systemId"])
        var lg2 = lg
        TableTabModel.markLinks(&lg2, TableForeignKeys(), rowKey: ["systemId"])
        check(lg.inLinks == [0, 1] && lg2.inLinks.isEmpty, "bc: the row's key carries the incoming mark when something points at the row (\(lg.inLinks))")

        // Global SQL: a block on Business Central completes from the $metadata.
        var oc = SchemaCatalog()
        oc.tables = [.init(schema: nil, name: "customers", isView: false, columns: ["id", "displayName", "blocked", "taxable"]),
                     .init(schema: nil, name: "salesOrders", isView: false, columns: ["id", "customerId"])]
        oc.values[SchemaCatalog.valuesKey(nil, "customers", "blocked")] = .init(labels: ["_x0020_", "Ship", "All"])
        oc.values[SchemaCatalog.valuesKey(nil, "customers", "taxable")] = .init(boolean: true)
        oc.relations["customers"] = ["salesOrders"]
        func oTexts(_ t: String) -> [String] { ODataCompletion.suggest(text: t, cursor: t.utf16.count, catalog: oc)?.items.map(\.text) ?? [] }
        let oTable = oTexts("GET cus"), oOpts = oTexts("GET customers?"), oSel = oTexts("customers?$select=id,dis")
        let oOps = oTexts("customers?$filter=blocked "), oEnum = oTexts("customers?$filter=blocked eq "), oIn = oTexts("customers?$filter=blocked eq 'Sh")
        let oBool = oTexts("customers?$top=5&$filter=taxable eq "), oAnd = oTexts("customers?$filter=taxable eq true "), oOrd = oTexts("customers?$orderby=id ")
        let oExp = oTexts("customers?$expand="), oStart = oTexts("customers?$filter=")
        let oR = ODataCompletion.suggest(text: "customers?$filter=blocked eq 'Sh", cursor: 32, catalog: oc)
        check(oTable == ["customers"] && oOpts.first == "$filter=" && oSel == ["displayName"] && oOps.first == "eq"
              && oEnum == ["'_x0020_'", "'Ship'", "'All'"] && oIn == ["Ship"] && oR?.range == NSRange(location: 30, length: 2)
              && oBool == ["true", "false"] && oAnd == ["and", "or"] && oOrd == ["asc", "desc"] && oExp == ["salesOrders"]
              && oStart.contains("displayName") && oStart.contains("contains(") && oR?.odata == true,
              "bc: Global SQL completes a block's table, options, columns, operators and values (\(oTable) \(oSel) \(oEnum) \(oIn) \(oOrd))")
        check(ODataCompletion.columns("GET customers?$select=id,displayName&$top=3", catalog: oc) == ["id", "displayName"]
              && ODataCompletion.columns("customers", catalog: oc) == ["id", "displayName", "blocked", "taxable"],
              "bc: a block's columns for the final statement: its $select, else its table's")
        let sc = try? m.api?.schemaCatalog("api/v2.0")
        let scCustomers = sc?.tables.first { $0.name == "customers" }
        check(scCustomers?.columns.contains("displayName") == true && sc?.relations["customers"]?.contains("salesOrders") == true,
              "bc: the API's catalog for Global SQL: tables, columns and relations (\(sc?.tables.map { $0.name } ?? []))")

        // The change history records what Business Central kept.
        if SecretStore.keys == nil { try? SecretStore.use(key: "selftest-key-ABCDE-12345") }
        ChangeHistoryStore.shared.enabled = true
        ChangeHistoryStore.shared.off.remove(c.id.uuidString)
        func latest(_ op: ChangeOp) -> ChangeEntry? { ChangeHistoryStore.shared.entries.first { $0.table == "customers" && $0.op == op && $0.kind == "businesscentral" } }

        // One edit: a PATCH with the row's etag.
        m.edit(row: 0, col: nameCol, value: "Demo One Renamed")
        let one = m.gridChanges
        check(one.count == 1 && one[0].odata?.method == .patch && one[0].odata?.etag == "W/\"1\""
              && one[0].statement.hasPrefix("PATCH companies(") && one[0].statement.contains("Demo One Renamed"),
              "bc: an edit is a PATCH checked with the etag (\(one.first?.statement ?? "-"))")
        ws.applyPending()
        check(spin(10, until: { !m.hasChanges && !m.loading }) && seen.get().writes.last == "PATCH /bc/api/v2.0/companies(\(companyA))/customers(a-1) W/\"1\"",
              "bc: Save sends the PATCH (\(seen.get().writes))")
        _ = spin(10, until: { !m.loading && m.grid.rows.count == 2 })
        let upd = latest(.update)
        check(upd?.schema == "Demo Bikes" && upd?.database == "api/v2.0" && upd?.rows.first?.key == [ChangeValue(name: "id", value: "a-1")]
              && upd?.rows.first?.before == [ChangeValue(name: "displayName", value: "Demo One")]
              && upd?.rows.first?.after == [ChangeValue(name: "displayName", value: "Demo One Renamed")],
              "bc: a saved edit goes to the change history, under its company, with the key and the field before and after")

        // Several changes: one $batch, all or nothing; a stale etag refuses it.
        m.edit(row: 0, col: nameCol, value: "Again")
        m.deleteRows(IndexSet(integer: 1))
        m.addRow()
        if let r = m.grid.rows.indices.last { m.edit(row: r, col: nameCol, value: "Demo New") }
        let many = m.gridChanges
        check(Set(many.compactMap { $0.odata?.method }) == [.patch, .delete, .post], "bc: edit, delete and insert as PATCH, DELETE and POST")
        let writesBefore = seen.get().writes.count
        ws.applyPending()
        _ = spin(10, until: { !m.loading && (seen.get().writes.count > writesBefore || ws.applyFailure != nil) })
        let w = seen.get()
        check(w.isolation == ["snapshot"] && w.writes.count == writesBefore + 3 && w.writes[writesBefore...].contains("DELETE /bc/api/v2.0/companies(\(companyA))/customers(a-2) W/\"7\"")
              && w.writes[writesBefore...].contains("POST /bc/api/v2.0/companies(\(companyA))/customers -"),
              "bc: several changes go in one transactional $batch (\(Array(w.writes[writesBefore...])))")
        _ = spin(10, until: { !m.hasChanges && !m.loading && m.grid.rows.count == 2 })
        let del = latest(.delete), ins = latest(.insert)
        check(del?.rows.first?.key == [ChangeValue(name: "id", value: "a-2")] && del?.rows.first?.before.contains(ChangeValue(name: "number", value: "C002")) == true
              && ins?.rows.first?.key == [ChangeValue(name: "id", value: "a-new")] && ins?.rows.first?.after.contains(ChangeValue(name: "displayName", value: "Demo New")) == true,
              "bc: a batch's delete and insert go to the change history, the insert with the key the server made")

        // A stale etag: the server refuses with 412 and nothing is kept.
        m.edit(row: 0, col: nameCol, value: "Stale")
        seen.update { $0.etag += 5 }
        ws.applyPending()
        _ = spin(10, until: { ws.applyFailure != nil || !m.hasChanges })
        check(m.hasChanges && (ws.applyFailure?.message ?? "").contains("412"), "bc: a row changed since it was read is refused (412) and kept pending (\(ws.applyFailure?.message ?? "-"))")
        m.discard()

        // Restoring the first edit from the change history: the row read by its key (the change since is a
        // conflict to confirm), then a PATCH of the old value with the etag the row has now.
        if let upd {
            let h = ChangeHistoryTabModel(workspace: ws, database: "api/v2.0", table: "customers")
            h.select(upd.id)
            h.restore(upd)
            _ = spin(10, until: { !h.busy })
            check(h.error == nil && h.conflicts.contains { $0.contains("displayName") && $0.contains("Demo One Renamed") }, "bc: a restore says what changed since (\(h.conflicts) \(h.error ?? ""))")
            h.proceed?()
            let staged = ws.primary.staged.pendingChanges
            check(staged.count == 1 && staged[0].odata?.method == .patch && staged[0].statement.contains(#"{"displayName":"Demo One"}"#)
                  && staged[0].odata?.etag != nil, "bc: the restore is staged as a PATCH of the old value with the row's etag (\(staged.first?.statement ?? "-"))")
            let before = seen.get().writes.count
            ws.applyPending()
            _ = spin(10, until: { !ws.applying && seen.get().writes.count > before })
            check(seen.get().writes.last?.hasPrefix("PATCH /bc/api/v2.0/companies(\(companyA))/customers(a-1) W/") == true
                  && ws.primary.staged.pendingChanges.isEmpty && latest(.update)?.restores == upd.id,
                  "bc: the restore is saved and recorded as restoring the change (\(seen.get().writes.last ?? "-"))")
        }

        ws.primary.switchSchema("Demo's Café")
        check(spin(10, until: { !m.loading && m.grid.rows.first?[1] == "B001" }),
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
        // Another block's values: in the address as the field's filter, encoded whole.
        let named = "GET customers?$select=number&$filter=number in (s.code)"
        let uses = GlobalSQLLinks.refs(named, name: "c", blocks: ["s"], style: .odata).map {
            GlobalSQLLinks.Use(ref: $0, list: GlobalSQLList(values: [.text("C002"), .text("A&$top=0")], type: .text))
        }
        let asked = LockedValue(false)
        Task { @MainActor in
            _ = try? await GlobalSQLReader.read(named, uses: uses, on: src, limit: 10, cancelled: { false })
            asked.set(true)
        }
        _ = spin(10) { asked.get() }
        check(seen.get().reads.contains { $0.contains("$select=number&$filter=(number eq 'C002' or number eq 'A&$top=0')") || $0.contains("$filter=(number eq 'C002' or number eq 'A%26$top%3D0')") },
              "bc: a block takes another's values (\(seen.get().reads.last ?? "-"))")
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

    @MainActor private static func openAPI(_ base: String, seen: LockedValue<Seen>, _ check: (Bool, String) -> Void) {
        var c = ConnectionConfig()
        c.kind = .openapi
        c.password = "demo-token"
        c.options["service.url"] = base + "/tenant/api/docs-json"
        var gateway: Result<[[Cell]], Error>?
        let mounted = c
        Task {
            let client = DBSession(config: mounted)
            defer { client.close() }
            do {
                try await client.connect()
                guard let driver = client.api else { throw DBError("OpenAPI") }
                let rows = try await client.perform {
                    try driver.block("GET api_v1_items", database: "api/openapi", company: nil, maxRows: 10, cancelled: { false }).1
                }
                gateway = .success(rows)
            } catch { gateway = .failure(error) }
        }
        check(spin(8) { gateway != nil } && (try? gateway?.get()) == [["42"]],
              "OpenAPI: NestJS /tenant/api/docs-json reads /tenant/api/v1/items")
        // A document that does not say where its API is mounted: the 404 names the address asked and the setting,
        // and the API base URL setting fixes it.
        func items(_ config: ConnectionConfig) -> Result<[[Cell]], Error>? {
            var result: Result<[[Cell]], Error>?
            Task {
                let client = DBSession(config: config)
                defer { client.close() }
                do {
                    try await client.connect()
                    guard let driver = client.api else { throw DBError("OpenAPI") }
                    result = .success(try await client.perform {
                        try driver.block("GET api_v1_items", database: "api/openapi", company: nil, maxRows: 10, cancelled: { false }).1
                    })
                } catch { result = .failure(error) }
            }
            _ = spin(8) { result != nil }
            return result
        }
        var unmounted = c
        unmounted.options["service.url"] = base + "/gateway/docs-json"
        var said = ""
        if case .failure(let e)? = items(unmounted) { said = e.localizedDescription }
        check(said.contains("404") && said.contains("GET " + base + "/api/v1/items") && said.contains(L("Check the API base URL in the connection settings.")),
              "OpenAPI: a 404 names the address asked and the API base URL setting (\(said))")
        unmounted.options["openapi.base"] = base + "/tenant"
        check((try? items(unmounted)?.get()) == [["42"]], "OpenAPI: the API base URL setting puts the API below its mount")
        c.options["service.url"] = base + "/openapi.json"
        let session = DBSession(config: c)
        let ws = WorkspaceModel(session: session)
        defer { ws.closeAll() }
        Task { await ws.connect() }
        guard spin(8, until: { ws.state == .ready && !ws.opening && ws.primary.items.count == 2 }) else {
            check(false, "OpenAPI: connect and list GETs (\(ws.state))"); return
        }
        check(ws.primary.items.map(\.name) == ["customers", "orders_by_id_lines"], "OpenAPI: reads only GET operations")
        guard let t = ws.primary.items.first(where: { $0.name == "orders_by_id_lines" }) else { return }
        ws.openTable(t, in: ws.primary)
        guard let tab = ws.tabs(of: ws.primary).compactMap({ tab -> TableTabModel? in
            if case .table(let m) = tab.content { return m }; return nil
        }).first else { check(false, "OpenAPI: table tab"); return }
        check(spin(5) { !tab.loading && tab.openAPIFields.first?.id == "path:id" && tab.error != nil },
              "OpenAPI: missing path argument stops the request")
        tab.openAPIValues["path:id"] = "42"
        tab.userReload(keepPage: false)
        check(spin(5) { !tab.loading && tab.grid.rows == [["42"]] && !tab.canEdit(0) }, "OpenAPI: read-only parameterized GET")
        var done = false
        Task {
            defer { done = true }
            do {
                let snapshot = try await OpenAPICatalog.shared.load(c)
                let service = OpenAPIService(config: c, snapshot: snapshot)
                let rows = try await session.perform { try service.block("GET customers", maxRows: 10, cancelled: { false }).1 }
                guard rows == [["Ada"], ["Jo"]] else { return }
            } catch { return }
            seen.update { $0.openAPIVersion = 2 }
            await ws.updateOpenAPI()
        }
        guard spin(8, until: { done }), let pending = ws.openAPIRemoval else {
            check(false, "OpenAPI: paging and change report"); return
        }
        check(seen.get().openAPIChecks == 2 && pending.modified.first?.columns.first?.type == "string" &&
              pending.removed.first?.path == "/customers" && ws.primary.items.count == 3,
              "OpenAPI: one automatic check, new table, changed column and removal pending")
        done = false
        Task {
            await ws.updateOpenAPI(removing: pending.revision)
            seen.update { $0.openAPIVersion = 3 }
            await ws.updateOpenAPI()
            // A new actor has no memory of the previous run and must load the atomic file.
            let restored = try? await OpenAPICatalog().load(c)
            done = restored?.endpoints.count == 2 && restored?.warning != nil
        }
        check(spin(8) { done } && ws.primary.items.count == 2 && ws.message != nil &&
              !ws.primary.items.contains(where: { $0.name == "customers" }), "OpenAPI: confirmed removal survives failed refresh")
    }
}
