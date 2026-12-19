import FalciotBusinessCentral
import Foundation

/// The GraphQL connector: the pure parts always, the reads against the local test server of
/// tools/connectors/graphql (invented store data) when NIU_TEST_GRAPHQL names it.
@MainActor
enum SelfTestGraphQL {
    typealias G = GraphQLAPI

    static func pure(_ check: (Bool, String) -> Void) {
        check(G.snake("createdAt") == "created_at" && G.snake("customer.id") == "customer.id" && G.snake("totalInventory") == "total_inventory",
              "GraphQL: snake case of a column")
        check(G.screaming("createdAt") == "CREATED_AT" && G.screaming("id") == "ID", "GraphQL: sort key of a column")
        // A block's columns are typed from their JSON values, so Global SQL compares and sorts numbers as numbers.
        let typed = (try? JSONSerialization.jsonObject(with: Data(#"[{"q": 3, "w": 1.5, "b": true, "s": "7", "m": 2, "o": {"x": 1}},{"q": 41, "w": 2, "b": false, "s": null, "m": "x", "o": {"x": null}}]"#.utf8))) as? [[String: Any]] ?? []
        let tc = G.flatten(typed, maxRows: 10).0.reduce(into: [String: String]()) { $0[$1.name] = $1.typeName }
        check(tc == ["q": "Int", "w": "Float", "b": "Boolean", "s": "String", "m": "String", "o.x": "Int"],
              "GraphQL: block columns typed from their values (\(tc))")
        let shallowTypes: [String: Any] = ["data": ["__schema": ["queryType": ["name": "Query"], "types": [
            ["kind": "OBJECT", "name": "Query", "fields": [["name": "country", "isDeprecated": false, "type": ["kind": "OBJECT", "name": "Country"]]]],
            ["kind": "OBJECT", "name": "Country", "fields": [["name": "code", "isDeprecated": false, "type": ["kind": "SCALAR", "name": "ID"]]]]]]]]
        let shallowArgs: [String: Any] = ["data": ["__schema": ["types": [["name": "Query", "fields": [["name": "country", "args": [
            ["name": "code", "defaultValue": NSNull(), "type": ["kind": "NON_NULL", "ofType": ["kind": "SCALAR", "name": "ID"]]]]]]]]]]]
        let merged = G.Schema(json: G.mergeArguments(shallowTypes, shallowArgs))
        check(G.typeRef(1) == "kind name ofType { kind name }"
              && merged?.types["Query"]?.field("country")?.requiredArgs.map(\.name) == ["code"]
              && merged?.types["Country"]?.field("code")?.args.isEmpty == true && G.depthLimited("Query depth limit exceeded."),
              "GraphQL: a server that limits query depth is read in two shallower queries, merged")
        check(G.sortValue("totalInventory", values: ["ID", "INVENTORY_TOTAL"]) == "INVENTORY_TOTAL"
              && G.sortValue("totalInventory", values: ["ID", "INVENTORY"]) == "INVENTORY"
              && G.sortValue("handle", values: ["ID", "TITLE"]) == nil, "GraphQL: sort key with the words in another order")
        check(G.singleTerm("id:\"gid://x/Product/1\"").map { [$0.0, $0.1] } == ["id", "gid://x/Product/1"]
              && G.singleTerm("status:active").map { [$0.0, $0.1] } == ["status", "active"]
              && G.singleTerm("a:1 b:2") == nil && G.singleTerm("total:>5") == nil, "GraphQL: one search term")
        let cols = [G.Column(name: "id", path: ["id"], type: "ID"),
                    G.Column(name: "customer.id", path: ["customer", "id"], type: "ID", ref: "Customer"),
                    G.Column(name: "price.amount", path: ["price", "amount"], type: "Decimal"),
                    G.Column(name: "price.currencyCode", path: ["price", "currencyCode"], type: "CurrencyCode")]
        check(G.mode("id:\"x\"", columns: cols) == .byID("x") && G.mode("customer.id:\"c1\"", columns: cols) == .child(parent: "Customer", id: "c1")
              && G.mode("status:paid", columns: cols) == .list && G.mode(nil, columns: cols) == .list, "GraphQL: read by id, by parent or listed")
        check(G.selection(cols) == "id customer { id } price { amount currencyCode }", "GraphQL: selection set from columns")
        check(G.refusedField(["rows", "nodes", "3", "secret"], under: ["rows"]) == "secret"
              && G.refusedField(["rows", "edges", "0", "node", "secret", "x"], under: ["rows"]) == "secret"
              && G.refusedField(["rows", "pageInfo"], under: ["rows"]) == nil && G.refusedField(["other", "x"], under: ["rows"]) == nil,
              "GraphQL: the field an error is about")
        let fc = [FilterColumn(name: "createdAt", type: "DateTime"), FilterColumn(name: "status", type: "ProductStatus"),
                  FilterColumn(name: "title", type: "String")]
        let rules = [FilterRule(target: .column("status"), op: .equal, value: "ACTIVE"),
                     FilterRule(target: .column("createdAt"), op: .greaterEq, value: "2026-01-01"),
                     FilterRule(target: .column("title"), op: .prefix, value: "oak"),
                     FilterRule(target: .column("title"), op: .notEqual, value: "two words")]
        check((try? FilterGraphQL.build(rules, combine: .and, columns: fc)) == "status:ACTIVE created_at:>=2026-01-01 title:oak* -title:\"two words\"",
              "GraphQL: filter rows as a search")
        check((try? FilterGraphQL.build([FilterRule(target: .column("title"), op: .like, value: "%a%")], combine: .and, columns: fc)) == nil,
              "GraphQL: no LIKE in a search")
        check(TableTabModel.sortable(type: "jsonb", dialect: .postgres) && !TableTabModel.sortable(type: "json", dialect: .postgres)
              && !TableTabModel.sortable(type: "ntext", dialect: .sqlserver) && TableTabModel.sortable(type: "nvarchar(max)", dialect: .sqlserver)
              && !TableTabModel.sortable(type: "ARRAY<STRING>", dialect: .bigquery) && TableTabModel.sortable(type: "TIMESTAMP", dialect: .bigquery)
              && TableTabModel.sortable(type: "json", dialect: nil) && TableTabModel.sortable(type: "json", dialect: .mysql),
              "Sort: the column types each engine can't order by are left out of the Sort list")
        check(G.emptySelection("{\n  orders(first: 10) { nodes {\n\n  } }\n}") == "nodes"
              && G.emptySelection("query Q { }") == "Q" && G.emptySelection("{ }") == ""
              && G.emptySelection("{ a(q: \"{ }\") { id } # { }\n b { c } }") == nil
              && G.emptySelection("query Q($n: Int) { products(first: $n) { nodes { id } } }") == nil,
              "GraphQL: an empty selection is found before sending, with the field it belongs to")
        check(G.operations("query A { x } fragment F on T { y } mutation B($v: Int) { z(v: $v) }") == ["query", "mutation"]
              && G.operations("{ a }") == ["query"] && G.operations("# mutation\n{ a(s: \"mutation {\") }") == ["query"]
              && G.operations("subscription S { e }") == ["subscription"], "GraphQL: the operations of a document")
        check(G.userErrors(["result": ["userErrors": [["field": ["title"], "message": "bad"], ["field": NSNull(), "message": "whole"]]]] as [String: Any])
              == ["title: bad", "whole"], "GraphQL: a payload's user errors")
        check(G.mutationProblem(["data": ["result": ["userErrors": [] as [Any]]]] as [String: Any]) == nil
              && G.mutationProblem(["errors": [["message": "no"]]] as [String: Any]) == "no", "GraphQL: whether a mutation was kept")
        if let schema = G.Schema(json: ["__schema": ["queryType": ["name": "Q"],
                                                     "types": [["name": "E", "kind": "ENUM", "enumValues": [["name": "A"]]]]]] as [String: Any]) {
            let list = G.TypeRef.list(.nonNull(.named("String")))
            check(G.inputValue("7", .named("Int"), schema: schema) as? Int == 7 && G.inputValue("yes", .named("Boolean"), schema: schema) as? Bool == true
                  && G.inputValue("x", .named("Int"), schema: schema) as? String == "x" && G.inputValue(nil, .named("String"), schema: schema) is NSNull
                  && G.inputValue("[\"a\"]", list, schema: schema) as? [String] == ["a"] && G.inputValue("solo", list, schema: schema) as? [String] == ["solo"]
                  && G.inputValue(" A ", .named("E"), schema: schema) as? String == "A" && G.inputValue("1.5", .named("Float"), schema: schema) as? Double == 1.5,
                  "GraphQL: a cell's text as the input's type")
        } else { check(false, "GraphQL: a schema from JSON") }
        var s = G.State(table: "products", select: ["id", "title"], query: "status:ACTIVE")
        s.after = "abc"
        let u = G.address(s, endpoint: URL(string: "https://example.invalid/graphql")!)
        check(G.state(u) == s && u.host == "example.invalid", "GraphQL: a page's request kept in its address")
    }

    static func live(_ url: String, _ check: (Bool, String) -> Void) {
        var c = ConnectionConfig()
        c.kind = .graphql
        c.options["service.url"] = url
        c.password = "wrong"
        c.options[GraphQLAPI.tokenHeaderOption] = "X-Access-Token"
        check((try? BusinessCentralDriver(config: c).connect()) == nil, "GraphQL: a wrong token is refused")
        c.password = "niu-demo-only"
        c.options[GraphQLAPI.pageSizeOption] = "25"
        let d = BusinessCentralDriver(config: c)
        let db = GraphQLAPI.database
        do {
            try d.connect()
            let tables = try d.tables(db).map(\.name)
            check(tables == ["currencies", "customers", "orders", "products", "productVariants"], "GraphQL: the root's lists are the tables (\(tables))")
            let cols = try d.columns(db, "products").map(\.name)
            check(cols.first == "id" && cols.contains("price.amount") && cols.contains("seo.title") && !cols.contains("variants"),
                  "GraphQL: columns, value objects flattened, lists left out")
            check(try d.enumMembers(db, "products")["status"] == ["ACTIVE", "DRAFT", "ARCHIVED"], "GraphQL: enum members")
            let fk = try d.foreignKeys(db, "orders")
            check(fk.outgoing.map(\.refTable.name) == ["customers"] && fk.outgoing.first?.columns == ["customer.id"], "GraphQL: an object with an id is a foreign key")
            let incoming = try d.foreignKeys(db, "customers").incoming
            check(incoming.contains { $0.table.name == "orders" && $0.columns == ["customer.id"] }, "GraphQL: referenced by")

            // Paging: 120 products, 25 a page (the tab starts at the connection's Rows per page), after the previous
            // page's cursor.
            check(d.tablePageSize == 25 && d.tablePageMax == GraphQLAPI.maxPageSize, "GraphQL: a table tab starts at the connection's page size")
            let first = try d.url(db, company: nil, table: "products", query: OData.Query(select: ["id", "title"]))
            let whole = try d.fetch(first, first: first, database: db, table: "products", size: 1000)
            check(whole.rows.count == 120 && whole.next == nil, "GraphQL: a page as big as the tab's page menu asks, up to 250 (\(whole.rows.count))")
            var page = try d.fetch(first, first: first, database: db, table: "products", size: 25)
            var seen = page.rows.count
            var pages = 1
            check(page.columns.map(\.name) == ["id", "title"] && page.rows.count == 25 && page.statement?.contains("first: $first") == true,
                  "GraphQL: a page asks only for the columns shown")
            while let n = page.next, pages < 10 {
                page = try d.fetch(n, first: first, database: db, table: "products", size: 25)
                seen += page.rows.count
                pages += 1
            }
            check(seen == 120 && pages == 5, "GraphQL: cursor paging to the end (\(seen) rows in \(pages) pages)")

            // Sort and search.
            let sorted = try d.url(db, company: nil, table: "products",
                                   query: OData.Query(select: ["title", "totalInventory"], filter: "status:DRAFT", orderBy: [OData.Order("totalInventory", descending: true)]))
            let sp = try d.fetch(sorted, first: sorted, database: db, table: "products", size: 1000)
            let inv = sp.rows.compactMap { $0[2].flatMap { Int($0) } }
            check(!inv.isEmpty && inv == inv.sorted(by: >), "GraphQL: sortKey and reverse")
            check((try? d.url(db, company: nil, table: "products", query: OData.Query(orderBy: [OData.Order("handle")]))) == nil,
                  "GraphQL: a column without a sort key is refused")
            check((try? d.url(db, company: nil, table: "orders", query: OData.Query(orderBy: [OData.Order("id", descending: true)]))) != nil,
                  "GraphQL: descending where reverse exists")
            let g = d.graph!
            check(!g.canSort("products", by: "handle", descending: false) && g.canSort("products", by: "totalInventory", descending: true),
                  "GraphQL: the tab knows which columns sort before asking (the rows stay when one can't)")

            // By id, and one parent's rows through its own list.
            let one = try d.url(db, company: nil, table: "customers", query: OData.Query(filter: "id:\"gid://niu-demo/Customer/3\""))
            let row = try d.fetch(one, first: one, database: db, table: "customers", size: 50)
            check(row.rows.count == 1 && row.rows[0][0] == "gid://niu-demo/Customer/3", "GraphQL: a row read by id")
            let child = try d.url(db, company: nil, table: "orders", query: OData.Query(filter: "customer.id:\"gid://niu-demo/Customer/3\""))
            let orders = try d.fetch(child, first: child, database: db, table: "orders", size: 50)
            let custCol = orders.columns.firstIndex { $0.name == "customer.id" }
            check(!orders.rows.isEmpty && custCol.map { i in orders.rows.allSatisfy { $0[i] == "gid://niu-demo/Customer/3" } } == true,
                  "GraphQL: one customer's orders through customer(id:) { orders }")

            // A plain list, read whole and paged here.
            let cur = try d.url(db, company: nil, table: "currencies", query: OData.Query())
            let cp = try d.fetch(cur, first: cur, database: db, table: "currencies", size: 2)
            check(cp.rows.count == 2 && cp.next != nil, "GraphQL: a plain list paged in the app")

            // Global SQL block: a query as it is; no mutation.
            let block = try d.block("{ customers(first: 2) { nodes { email createdAt } } }", database: db, company: nil, maxRows: 10, cancelled: { false })
            check(block.0.map(\.name) == ["createdAt", "email"] && block.1.count == 2, "GraphQL: a Global SQL block")
            let example = d.graph!.loadedSchema.flatMap(GraphQLAPI.exampleBlock)
            let exampleRows = example.flatMap { try? d.block($0, database: db, company: nil, maxRows: 100, cancelled: { false }).1.count } ?? 0
            check(exampleRows > 0, "GraphQL: Global SQL's first block for this API runs (\(example ?? "none"), \(exampleRows) rows)")
            SelfTestEditorCompletion.graphQL(d.graph!, { try d.block($0, database: db, company: nil, maxRows: 5, cancelled: { false }).0.map(\.name) }, check)
            check((try? d.block("mutation { x }", database: db, company: nil, maxRows: 10, cancelled: { false })) == nil, "GraphQL: no mutations")
            let off = BusinessCentralDriver.Write(method: .patch, path: "products", etag: nil, body: nil, graphql: "mutation { x }")
            check(d.save([off], database: db).error != nil && (try? d.graph!.writes("products")) == GraphQLAPI.Writes()
                  && (try? d.columns(db, "products"))?.allSatisfy { !$0.extra.isEmpty } == true, "GraphQL: no writes while mutations are off")
            check((try? d.graph!.run("mutation { productDelete(input: {id: \"x\"}) { deletedProductId } }", variables: "")) == nil,
                  "GraphQL: the console refuses a mutation while they are off")
        } catch { check(false, "GraphQL: \(error)") }
        c.options[GraphQLAPI.mutationsOption] = "1"
        writes(c, check)
        c.tag = .production
        check(!GraphQLAPI(config: c, tap: QueryTap()).mutationsAllowed, "GraphQL: a production connection never sends mutations")
    }

    /// Mutations on the test server (in memory): each change is put back at the end.
    static func writes(_ c: ConnectionConfig, _ check: (Bool, String) -> Void) {
        let d = BusinessCentralDriver(config: c)
        let db = GraphQLAPI.database
        do {
            try d.connect()
            let g = d.graph!
            check(try g.writes("products") == GraphQLAPI.Writes(update: true, create: true, delete: true)
                  && g.writes("customers") == GraphQLAPI.Writes(update: true) && g.writes("orders") == GraphQLAPI.Writes(update: true)
                  && g.writes("currencies") == GraphQLAPI.Writes(), "GraphQL: update, create and delete mutations found by name and shape")
            let editable = Set(try d.columns(db, "products").filter { $0.extra.isEmpty }.map(\.name))
            check(editable == ["title", "status", "vendor", "tags", "giftCard", "seo.title", "seo.description"],
                  "GraphQL: the columns the update input takes are editable (\(editable.sorted()))")
            check(try d.columns(db, "orders").contains { $0.name == "customer.id" && $0.extra.isEmpty }, "GraphQL: a link written as <field>Id")

            func read(_ table: String, _ id: String, _ cols: [String]) throws -> [String?] {
                let u = try d.url(db, company: nil, table: table, query: OData.Query(select: cols, filter: "id:\"" + id + "\""))
                let p = try d.fetch(u, first: u, database: db, table: table, size: 5)
                return cols.map { name in p.columns.firstIndex { $0.name == name }.flatMap { p.rows.first?[$0] } ?? nil }
            }
            let p2 = "gid://niu-demo/Product/2"
            let before = try read("products", p2, ["title", "giftCard", "seo.title"])
            let w = g.write(.update, table: "products", id: p2, values: [("title", "Renamed by Niu"), ("seo.title", "Niu SEO"),
                                                                         ("giftCard", "true"), ("handle", "ignored"), ("tags", "[\"a\",\"b\"]")])
            let vars = w?.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let input = vars?["input"] as? [String: Any]
            check(w?.graphql?.contains("productUpdate(product: $input)") == true && input?["id"] as? String == p2
                  && input?["giftCard"] as? Bool == true && (input?["seo"] as? [String: Any])?["title"] as? String == "Niu SEO"
                  && input?["tags"] as? [String] == ["a", "b"] && input?["handle"] == nil && w?.method == .patch,
                  "GraphQL: an update with the id in the input, typed values and a nested input object")
            check(d.save([w!], database: db).saved == 1 && (try? read("products", p2, ["title", "giftCard", "seo.title"])) == ["Renamed by Niu", "true", "Niu SEO"],
                  "GraphQL: an edit saved and read back")
            let blank = g.write(.update, table: "products", id: p2, values: [("title", "")])!
            let back = g.write(.update, table: "products", id: p2, values: [("title", before[0]), ("giftCard", before[1]), ("seo.title", before[2])])!
            let out = d.save([back, blank, back], database: db)
            check(out.saved == 1 && out.failedIndex == 1 && out.error == "title: Title can't be blank",
                  "GraphQL: a user error stops the saving there, what ran before stays (\(out.error ?? ""))")
            check(try read("products", p2, ["title", "giftCard", "seo.title"]) == before, "GraphQL: the old values written back")

            let made = g.write(.create, table: "products", id: nil, values: [("title", "Niu test product"), ("status", "DRAFT"), ("id", "x")])!
            let created = d.save([made], database: db)
            let newID = created.created[0]?["id"].flatMap { $0 }
            check(made.method == .post && created.saved == 1 && newID?.hasPrefix("gid://niu-demo/Product/") == true,
                  "GraphQL: a created row's id read back")
            if let newID {
                let gone = g.write(.delete, table: "products", id: newID, values: [])!
                check(gone.graphql?.contains("productDelete(input: $input)") == true && d.save([gone], database: db).saved == 1
                      && (try? read("products", newID, ["id"])) == [nil], "GraphQL: a row deleted by its id in the input")
            }

            let c5 = "gid://niu-demo/Customer/5"
            let note = try read("customers", c5, ["note"])
            let cw = g.write(.update, table: "customers", id: c5, values: [("note", "Set by Niu")])!
            check(cw.graphql?.contains("updateCustomer(id: $id, input: $input)") == true && d.save([cw], database: db).saved == 1
                  && (try? read("customers", c5, ["note"])) == ["Set by Niu"], "GraphQL: an update with the id as its own argument")
            _ = d.save([g.write(.update, table: "customers", id: c5, values: [("note", note[0])])!], database: db)

            let o2 = "gid://niu-demo/Order/2"
            let owner = try read("orders", o2, ["customer.id"])
            let ow = g.write(.update, table: "orders", id: o2, values: [("customer.id", "gid://niu-demo/Customer/4")])!
            let oin = ow.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["input"] as? [String: Any]
            check(oin?["customerId"] as? String == "gid://niu-demo/Customer/4" && d.save([ow], database: db).saved == 1
                  && (try? read("orders", o2, ["customer.id"])) == ["gid://niu-demo/Customer/4"], "GraphQL: a link changed through <field>Id")
            _ = d.save([g.write(.update, table: "orders", id: o2, values: [("customer.id", owner[0])])!], database: db)

            let bad = try g.run("mutation { productUpdate(product: {id: \"\(p2)\", title: \"\"}) { userErrors { field message } } }", variables: "")
            check(bad.mutation && bad.problem == "title: Title can't be blank", "GraphQL: the console shows a mutation's user errors")
            let q = try g.run("query Q($n: Int) { customers(first: $n) { nodes { id email } } }", variables: "{\"n\": 3}")
            check(!q.mutation && q.rows.count == 3 && q.columns.map(\.name) == ["email", "id"] && q.json.contains("\"customers\""),
                  "GraphQL: the console runs a query with variables")
            check((try? g.run("subscription { x }", variables: "")) == nil && (try? g.run("{ shop { name } }", variables: "[1]")) == nil,
                  "GraphQL: no subscriptions, variables only as an object")
        } catch { check(false, "GraphQL writes: \(error)") }
    }
}
