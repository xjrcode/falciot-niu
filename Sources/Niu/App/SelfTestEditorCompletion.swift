import Foundation

/// Completion in the editors the connectors open: the GraphQL console and GraphQL blocks (an invented schema), the
/// columns a GraphQL block gives, Global SQL routing each block to its own completion, and the catalogs that list
/// tables without columns. `live` runs against the local test servers of tools/connectors (invented data).
@MainActor
enum SelfTestEditorCompletion {
    typealias G = GraphQLAPI

    private static func named(_ n: String) -> [String: Any] { ["kind": "OBJECT", "name": n] }
    private static func nonNull(_ t: [String: Any]) -> [String: Any] { ["kind": "NON_NULL", "ofType": t] }
    private static func list(_ t: [String: Any]) -> [String: Any] { ["kind": "LIST", "ofType": t] }
    private static func field(_ n: String, _ t: [String: Any], args: [[String: Any]] = [], deprecated: Bool = false) -> [String: Any] {
        ["name": n, "type": t, "args": args, "isDeprecated": deprecated]
    }
    private static func arg(_ n: String, _ t: [String: Any]) -> [String: Any] { ["name": n, "type": t, "defaultValue": NSNull()] }

    /// A small store: products as a connection, a value object, a list of objects, enums, a mutation with an input.
    static var schema: G.Schema? {
        let scalar = { (n: String) -> [String: Any] in ["kind": "SCALAR", "name": n] }
        let types: [[String: Any]] = [
            ["kind": "OBJECT", "name": "Query", "fields": [
                field("products", nonNull(named("ProductConnection")),
                      args: [arg("first", scalar("Int")), arg("query", scalar("String")), arg("sortKey", ["kind": "ENUM", "name": "ProductSortKeys"])]),
                field("product", named("Product"), args: [arg("id", nonNull(scalar("ID")))]),
                field("shop", nonNull(named("Shop")))]],
            ["kind": "OBJECT", "name": "Shop", "fields": [field("name", scalar("String"))]],
            ["kind": "OBJECT", "name": "PageInfo", "fields": [field("hasNextPage", nonNull(scalar("Boolean")))]],
            ["kind": "OBJECT", "name": "ProductConnection", "fields": [
                field("pageInfo", nonNull(named("PageInfo"))),
                field("nodes", nonNull(list(nonNull(named("Product"))))),
                field("edges", nonNull(list(nonNull(named("ProductEdge")))))]],
            ["kind": "OBJECT", "name": "ProductEdge", "fields": [field("node", nonNull(named("Product")))]],
            ["kind": "OBJECT", "name": "Product", "fields": [
                field("id", nonNull(scalar("ID"))), field("title", nonNull(scalar("String"))),
                field("status", nonNull(["kind": "ENUM", "name": "ProductStatus"])), field("price", named("Money")),
                field("variants", nonNull(list(nonNull(named("Variant"))))), field("legacyCode", scalar("String"), deprecated: true)]],
            ["kind": "OBJECT", "name": "Money", "fields": [field("amount", scalar("Decimal")), field("currencyCode", scalar("String"))]],
            ["kind": "OBJECT", "name": "Variant", "fields": [field("sku", scalar("String"))]],
            ["kind": "ENUM", "name": "ProductStatus", "enumValues": [["name": "ACTIVE"], ["name": "DRAFT"]]],
            ["kind": "ENUM", "name": "ProductSortKeys", "enumValues": [["name": "TITLE"], ["name": "ID"]]],
            ["kind": "OBJECT", "name": "Mutation", "fields": [
                field("productUpdate", named("ProductUpdatePayload"), args: [arg("product", nonNull(["kind": "INPUT_OBJECT", "name": "ProductInput"]))])]],
            ["kind": "INPUT_OBJECT", "name": "ProductInput", "inputFields": [
                arg("id", nonNull(scalar("ID"))), arg("title", scalar("String")), arg("status", ["kind": "ENUM", "name": "ProductStatus"])]],
            ["kind": "OBJECT", "name": "ProductUpdatePayload", "fields": [
                field("product", named("Product")), field("userErrors", nonNull(list(nonNull(named("UserError")))))]],
            ["kind": "OBJECT", "name": "UserError", "fields": [field("message", nonNull(scalar("String")))]],
            scalar("Int"), scalar("String"), scalar("ID"), scalar("Boolean"), scalar("Decimal"),
        ]
        return G.Schema(json: ["__schema": ["queryType": ["name": "Query"], "mutationType": ["name": "Mutation"], "types": types]] as [String: Any])
    }

    /// What is offered where `|` stands.
    private static func offered(_ marked: String, _ s: G.Schema?, mutations: Bool = true) -> [String]? {
        let parts = marked.components(separatedBy: "|")
        let text = parts.joined()
        return GraphQLCompletion.suggest(text: text, cursor: (parts[0] as NSString).length, schema: s, mutations: mutations)?.items.map { i in
            // A field's name, without what choosing it adds (`products(first: 10) { … }`).
            (i.text.range(of: "(") ?? i.text.range(of: " {")).map { String(i.text[..<$0.lowerBound]) } ?? i.text
        }
    }

    /// What choosing `name` puts in where `|` stands, with `|` where the cursor goes.
    private static func chosen(_ marked: String, _ name: String, _ s: G.Schema) -> String? {
        let parts = marked.components(separatedBy: "|")
        guard let item = GraphQLCompletion.suggest(text: parts.joined(), cursor: (parts[0] as NSString).length, schema: s, mutations: true)?
            .items.first(where: { $0.text == name || $0.text.hasPrefix(name + "(") || $0.text.hasPrefix(name + " ") }) else { return nil }
        let t = item.text as NSString
        return t.substring(to: t.length - item.caretBack) + "|" + t.substring(from: t.length - item.caretBack)
    }

    static func run(_ check: (Bool, String) -> Void) {
        guard let s = schema else { check(false, "GraphQL completion: the test schema"); return }
        let root = offered("{ pro|", s) ?? []
        check(root.prefix(2) == ["products", "product"] && !root.contains("shop"), "GraphQL completion: root fields by what is typed")
        check(offered("{ products(|", s) == ["first: ", "query: ", "sortKey: "], "GraphQL completion: a field's arguments")
        check(offered("{ products(first: 5, sortKey: |", s) == ["TITLE", "ID", "null"], "GraphQL completion: an enum argument's values")
        let node = offered("{ products(first: 5) { nodes { |", s) ?? []
        check(node == ["id", "title", "status", "price", "variants", "__typename"], "GraphQL completion: a connection's node fields, deprecated left out")
        check(offered("{ products { edges { node { price { |", s) == ["amount", "currencyCode", "__typename"], "GraphQL completion: a nested object's fields")
        check(offered("{ products { nodes { id } }\n  shop { |", s) == ["name", "__typename"], "GraphQL completion: a closed selection is left")
        check(offered("mutation { productUpdate(product: { st|", s) == ["status: "], "GraphQL completion: an input object's fields")
        check(offered("mutation { productUpdate(product: { id: \"1\", status: |", s) == ["ACTIVE", "DRAFT", "null"],
              "GraphQL completion: an input field's values")
        check(offered("mutation { productUpdate(product: {id: \"1\"}) { |", s) == ["product", "userErrors", "__typename"],
              "GraphQL completion: a mutation's payload")
        check(offered("query Q($n: Int, $q: String) { products(first: $|", s) == ["$n", "$q"], "GraphQL completion: the operation's variables")
        check(offered("query Q($n: Pro|", s) == ["ProductInput", "ProductSortKeys", "ProductStatus"], "GraphQL completion: a variable's input types")
        check(offered("|", s) == ["query", "fragment", "mutation"] && offered("|", s, mutations: false) == ["query", "fragment"],
              "GraphQL completion: operations, mutation only where allowed")
        check(offered("# a customer's { pro|", s) == nil && offered("{ products(query: \"pro|", s) == nil,
              "GraphQL completion: nothing in a comment or a string")
        check(offered("{ products { nodes { ... on Pro|", s) == ["Product"], "GraphQL completion: an inline fragment's type")
        check(chosen("{ pro|", "products", s) == "products(first: 10) { nodes { id title | } }"
              && chosen("{ pro|", "product", s) == "product(id: |) { id title }" && chosen("{ sh|", "shop", s) == "shop { name | }"
              && chosen("{ products { nodes { ti|", "title", s) == "title|"
              && chosen("{ pro| { id } }", "product", s) == "product|",
              "GraphQL completion: a field comes with its arguments and braces, the cursor where to type next")
        func newline(_ marked: String) -> String {
            let at = (marked as NSString).range(of: "|").location
            let plain = marked.replacingOccurrences(of: "|", with: "") as NSString
            let p = EditorNewline.plan(plain, selection: NSRange(location: at, length: 0))
            let out = plain.replacingCharacters(in: p.replace, with: p.text) as NSString
            return out.replacingCharacters(in: NSRange(location: p.replace.location + p.caret, length: 0), with: "|")
        }
        check(newline("{\n  orders(first: 10) { nodes { id | } }\n}") == "{\n  orders(first: 10) { nodes { id\n    |\n  } }\n}"
              && newline("  shop { | }") == "  shop {\n    |\n  }"
              && newline("{\n  orders {|") == "{\n  orders {\n    |"
              && newline("    SELECT 1|") == "    SELECT 1\n    |"
              && newline("  x AT @a AS (|)") == "  x AT @a AS (\n    |\n  )",
              "Editor: Return keeps the indent, indents after an opening bracket and opens a pair on lines of its own")
        check(G.exampleBlock(s) == "{ products(first: 50) { nodes { id title status } } }", "GraphQL: Global SQL's first block for the API")
        check(offered("{ products { nodes { |", nil) == nil && offered("|", nil) == ["query", "fragment"],
              "GraphQL completion: no schema read yet, no fields")

        // The columns a block gives, as `GraphQLAPI.block` flattens its answer.
        check(GraphQLCompletion.columns("{ products(first: 5) { nodes { id title price { amount currencyCode } variants { sku } } } }", schema: s)
              == ["id", "price.amount", "price.currencyCode", "title", "variants"], "GraphQL block columns: nodes, a value object, a list")
        check(GraphQLCompletion.columns("# comment's\n{ products { edges { node { id name: title } } } }", schema: s) == ["id", "name"],
              "GraphQL block columns: edges and an alias")
        check(GraphQLCompletion.columns("{ items { code qty } }", schema: nil) == ["code", "qty"], "GraphQL block columns: a list without the schema")

        // Global SQL: each block's own completion; GraphQL comments may hold an apostrophe.
        var sq = ConnectionConfig()
        sq.kind = .sqlite
        var gq = ConnectionConfig()
        gq.kind = .graphql
        var cat = SchemaCatalog()
        cat.tables = [SchemaCatalog.Table(schema: nil, name: "orders", isView: false, columns: ["id", "total"])]
        let sources = [
            GlobalSQLSource(alias: "shop", connectionName: "shop", database: "", kind: .sqlite, tag: .local, session: DBSession(config: sq), catalog: cat),
            GlobalSQLSource(alias: "gql", connectionName: "gql", database: "", kind: .graphql, tag: .local, session: DBSession(config: gq), catalog: cat),
        ]
        let model = GlobalSQLModel(sources: { sources }, store: ConnectionStore())
        defer { model.close(); sources.forEach { $0.session.close() } }
        let rules = { (a: String) in sources.first { $0.alias == a.lowercased() }?.rules }
        let doc = "WITH g AT @gql AS (\n# the store's products\n{ items { code } }\n), o AT @shop AS (SELECT id FROM orders)\nSELECT * FROM g"
        check((try? GlobalSQLParser.parse(doc, cursor: 0, rules: rules))?.blocks.map(\.name) == ["g", "o"],
              "Global SQL: a GraphQL block with an apostrophe in a comment")
        func at(_ marked: String) -> [String] {
            let parts = marked.components(separatedBy: "|")
            return model.complete(parts.joined(), (parts[0] as NSString).length)?.items.map(\.text) ?? []
        }
        check(at("WITH g AT @gql AS (|") == ["query", "fragment"], "Global SQL: a GraphQL block completes as GraphQL, queries only")
        check(at("WITH o AT @shop AS (SELECT | FROM orders").prefix(2) == ["id", "total"], "Global SQL: a SQL block completes from its database")
        check(at("WITH g AT @gql AS ({ items { code qty } })\nSELECT g.|").sorted() == ["code", "qty"],
              "Global SQL: a final statement knows a GraphQL block's columns")

        // Catalogs that list tables only: the named tables' columns are read when completion meets them.
        var paw = SchemaCatalog()
        paw.tables = [SchemaCatalog.Table(schema: "demo", name: "items", isView: false, columns: []),
                      SchemaCatalog.Table(schema: "demo", name: "other", isView: false, columns: [])]
        let missing = paw.tablesWithoutColumns(named: "select * from demo.ITEMS where")
        check(missing.map(\.name) == ["items"], "Completion: the named tables whose columns are not read")
        if let first = missing.first { paw.setColumns(["id", "code"], of: first) }
        check(paw.tablesWithoutColumns(named: "items").isEmpty
              && SQLCompletion.suggest(text: "SELECT  FROM demo.items", cursor: 7, catalog: paw, dialect: .postgres)?.items.prefix(2).map(\.text) == ["id", "code"],
              "Completion: columns read later are offered")
        var copy = paw
        copy.appendTable(.init(schema: "archive", name: "items", isView: false, columns: []))
        copy.defaultSchema = "archive"
        check(copy.tablesWithoutColumns(named: "items OTHER items").map(\.schema) == ["demo", "archive"]
              && paw.tables(named: "ITEMS").count == 1, "Completion: catalog order and independent snapshots")
        copy.setColumns(["legacy"], of: TableRef(schema: "archive", name: "items"))
        check(sqlOffered("SELECT i.| FROM items i", copy, .postgres).first == "legacy"
              && sqlOffered("SELECT i.| FROM demo.items i", copy, .postgres).first == "id",
              "Completion: default and explicit schemas with the same table name")
        copy.tables = paw.tables
        check(copy.tableIndices(in: "archive").isEmpty && copy.tables(named: "items").count == 1,
              "Completion: replacing a catalog removes old entries")
    }

    private static func sqlOffered(_ marked: String, _ cat: SchemaCatalog, _ d: SQLDialect) -> [String] {
        let parts = marked.components(separatedBy: "|")
        return SQLCompletion.suggest(text: parts.joined(), cursor: (parts[0] as NSString).length, catalog: cat, dialect: d)?.items.map(\.text) ?? []
    }

    /// The engines' own catalogs, from the local test servers.
    static func live(_ env: [String: String], pawrly: PawrlyDriver?, _ check: (Bool, String) -> Void) {
        if let dir = env["NIU_TEST_DUCKDB"] {
            var c = ConnectionConfig()
            c.kind = .duckdb
            c.filePath = dir + "/store.duckdb"
            do {
                let d = DuckDriver(config: c)
                try d.connect()
                defer { d.close() }
                let cat = try SchemaLoader.load(d)
                let dialect = GlobalSQLSource.dialect(.duckdb)
                check(Set(sqlOffered("SELECT * FROM ord|", cat, dialect)).isSuperset(of: ["orders", "order_lines", "order_totals"]),
                      "DuckDB completion: tables and views")
                check(sqlOffered("SELECT | FROM customers", cat, dialect).contains("email"), "DuckDB completion: a table's columns")
            } catch { check(false, "DuckDB completion: \(error)") }
        }
        if let password = env["NIU_TEST_STEAMPIPE_PASSWORD"] {
            var c = ConnectionConfig()
            c.kind = .steampipe
            c.port = 29193
            c.password = password
            do {
                let d = PostgresDriver(config: c)
                try d.connect()
                defer { d.close() }
                let cat = try SchemaLoader.load(d)
                check(sqlOffered("SELECT | FROM csv.demo", cat, GlobalSQLSource.dialect(.steampipe)).contains("code"), "Steampipe completion: a table's columns")
            } catch { check(false, "Steampipe completion: \(error)") }
        }
        if let d = pawrly {
            do {
                var cat = try SchemaLoader.load(d)
                let sql = "SELECT | FROM demo.items"
                let refs = cat.tablesWithoutColumns(named: sql)
                for r in refs { cat.setColumns(try d.columns(of: r).map(\.name), of: r) }
                check(!refs.isEmpty && !sqlOffered(sql, cat, GlobalSQLSource.dialect(.pawrly)).isEmpty, "Pawrly completion: a named table's columns read")
            } catch { check(false, "Pawrly completion: \(error)") }
        }
    }

    /// The test GraphQL server's own schema, through a connected API.
    static func graphQL(_ api: GraphQLAPI, _ block: (String) throws -> [String], _ check: (Bool, String) -> Void) {
        let s = api.loadedSchema
        check(offered("{ products(first: 2) { nodes { ti|", s)?.first == "title"
              && offered("{ products(sortKey: |", s)?.contains("TITLE") == true, "GraphQL completion: the server's schema")
        let doc = "{ products(first: 2) { nodes { id title price { amount } seo { title } } } }"
        let guessed = GraphQLCompletion.columns(doc, schema: s)
        check((try? block(doc)) == guessed, "GraphQL completion: a block's guessed columns are the ones it reads (\(guessed))")
    }
}
