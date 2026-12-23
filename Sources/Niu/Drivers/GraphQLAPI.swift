import FalciotBusinessCentral
import Foundation

/// A GraphQL API read as a database (MECHANICS.md, "GraphQL"), behind the same driver and table tab as an OData
/// service (`BusinessCentralDriver` hands every read of a `.graphql` connection to it):
/// - its schema is read once per connection with the standard introspection query;
/// - each field of the query root that lists objects is a table: a Relay connection (`first`/`after`, `nodes` or
///   `edges { node }`, `pageInfo`), or a plain list read whole; a field with an argument it requires is not one;
/// - a table's columns are its object's scalar and enum fields, an object field without an `id` flattened one level
///   (`price.amount`), and an object field with one as `<field>.id`: a foreign key to the table that lists that type,
///   when the API can read one by id (a root field with a required `id`, or `node(id:)`);
/// - a page is one request asking only for the columns shown, `first` rows after the previous page's `endCursor`;
/// - a filter is the list's `query` argument in the search syntax most such APIs share (`status:active`,
///   `created_at:>2026-01-01`), but `id:<value>` reads the row by id and `<field>.id:<value>` lists the rows of that
///   parent through the parent's own list field (`customer(id:) { orders }`), which is how "Referenced by" opens;
/// - an order is the list's `sortKey` enum value named like the column (`createdAt` → `CREATED_AT`) and `reverse`.
///
/// Read-only: nothing but queries is ever sent. A field the server refuses (no permission for it) is left out of the
/// table's next reads; a query over the server's cost limit is retried with half the rows.
final class GraphQLAPI: @unchecked Sendable {
    static let pageSizeOption = "graphql.pageSize"
    /// The header the token goes in (`Authorization` by default, where a token without a scheme gets `Bearer `).
    static let tokenHeaderOption = "graphql.tokenHeader"
    static let headersOption = "graphql.headers"
    /// "1": the connection may send mutations (the console's, and the grid's edits as `<type>Update`/`Create`/`Delete`).
    static let mutationsOption = "graphql.mutations"
    static let defaultPageSize = 50
    static let maxPageSize = 250
    /// The one database the sidebar shows.
    static let database = "graphql"

    let tap: QueryTap
    private let config: ConnectionConfig
    private var catalog: Catalog? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
    private var stored: Catalog?
    private let lock = NSLock()
    /// The schema read so far (nil until the first read loads it): what the editors' completion knows, read without
    /// waiting on the network.
    var loadedSchema: Schema? { catalog?.schema }

    /// Columns the server refused, by table: left out of later reads of the table.
    private var refused: [String: Set<String>] = [:]

    init(config: ConnectionConfig, tap: QueryTap) {
        self.config = config
        self.tap = tap
    }

    /// A table tab's first page size: the connection's Rows per page (the tab's page menu changes it, up to
    /// `maxPageSize`).
    var pageSize: Int { max(1, min(Self.maxPageSize, Int(config.opt(Self.pageSizeOption)) ?? Self.defaultPageSize)) }

    /// Mutations are turned on for this connection, and it is not tagged production (always read-only).
    var mutationsAllowed: Bool { config.opt(Self.mutationsOption) == "1" && config.tag != .production }

    // MARK: schema

    indirect enum TypeRef: Equatable, Sendable {
        case named(String)
        case list(TypeRef)
        case nonNull(TypeRef)

        init(_ j: Any?) {
            let d = j as? [String: Any]
            switch d?["kind"] as? String {
            case "NON_NULL": self = .nonNull(TypeRef(d?["ofType"]))
            case "LIST": self = .list(TypeRef(d?["ofType"]))
            default: self = .named(d?["name"] as? String ?? "String")
            }
        }

        /// `[Order!]!`
        var text: String {
            switch self {
            case .named(let n): return n
            case .list(let t): return "[" + t.text + "]"
            case .nonNull(let t): return t.text + "!"
            }
        }

        var base: String {
            switch self {
            case .named(let n): return n
            case .list(let t), .nonNull(let t): return t.base
            }
        }

        var isNonNull: Bool { if case .nonNull = self { return true }; return false }

        var isList: Bool {
            switch self {
            case .list: return true
            case .nonNull(let t): return t.isList
            case .named: return false
            }
        }
    }

    struct Arg: Equatable, Sendable {
        var name: String
        var type: TypeRef
        var hasDefault: Bool
        var required: Bool { type.isNonNull && !hasDefault }
    }

    struct Field: Equatable, Sendable {
        var name: String
        var type: TypeRef
        var args: [Arg] = []
        var deprecated = false
        func arg(_ n: String) -> Arg? { args.first { $0.name == n } }
        var requiredArgs: [Arg] { args.filter(\.required) }
    }

    struct GType: Equatable, Sendable {
        var name: String
        var kind: String
        var fields: [Field] = []
        var enumValues: [String] = []
        var interfaces: [String] = []
        /// An input object's fields.
        var inputFields: [Arg] = []
        var isComposite: Bool { kind == "OBJECT" || kind == "INTERFACE" || kind == "UNION" }
        var isLeaf: Bool { kind == "SCALAR" || kind == "ENUM" }
        func field(_ n: String) -> Field? { fields.first { $0.name == n } }
    }

    struct Schema: Sendable {
        var queryType: String
        var mutationType: String?
        var types: [String: GType] = [:]

        /// The whole introspection answer (`{"data": {"__schema": …}}`) or the schema object itself.
        init?(json: Any) {
            let top = json as? [String: Any]
            guard let s = ((top?["data"] as? [String: Any])?["__schema"] ?? top?["__schema"]) as? [String: Any],
                  let list = s["types"] as? [[String: Any]],
                  let q = (s["queryType"] as? [String: Any])?["name"] as? String else { return nil }
            queryType = q
            mutationType = (s["mutationType"] as? [String: Any])?["name"] as? String
            for t in list {
                guard let name = t["name"] as? String else { continue }
                var type = GType(name: name, kind: t["kind"] as? String ?? "SCALAR")
                type.fields = (t["fields"] as? [[String: Any]] ?? []).map { f in
                    Field(name: f["name"] as? String ?? "", type: TypeRef(f["type"]),
                          args: (f["args"] as? [[String: Any]] ?? []).map {
                              Arg(name: $0["name"] as? String ?? "", type: TypeRef($0["type"]), hasDefault: !(($0["defaultValue"] ?? NSNull()) is NSNull))
                          },
                          deprecated: f["isDeprecated"] as? Bool ?? false)
                }
                type.enumValues = (t["enumValues"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
                type.interfaces = (t["interfaces"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String }
                type.inputFields = (t["inputFields"] as? [[String: Any]] ?? []).map {
                    Arg(name: $0["name"] as? String ?? "", type: TypeRef($0["type"]), hasDefault: !(($0["defaultValue"] ?? NSNull()) is NSNull))
                }
                types[name] = type
            }
        }
    }

    static let introspection = """
    query NiuIntrospection { __schema { queryType { name } mutationType { name } types { kind name \
    fields(includeDeprecated: true) { name isDeprecated args { name defaultValue type { ...T } } type { ...T } } \
    inputFields { name defaultValue type { ...T } } enumValues(includeDeprecated: false) { name } interfaces { name } } } } \
    fragment T on __Type { kind name ofType { kind name ofType { kind name ofType { kind name ofType { kind name \
    ofType { kind name ofType { kind name } } } } } } }
    """

    /// `kind name ofType { … }`, `levels` deep.
    static func typeRef(_ levels: Int) -> String {
        (0..<levels).reduce("kind name") { inner, _ in "kind name ofType { " + inner + " }" }
    }

    /// For a server that limits how deep a query goes (a public API often does): the schema in two shallower reads,
    /// the types with their fields, then the fields' arguments (merged by `mergeArguments`). Three levels of a field's
    /// type reach `[Order!]!`; an argument's two, `[ID!]`.
    static let introspectionTypes = "query NiuIntrospectionTypes { __schema { queryType { name } mutationType { name } types { kind name "
        + "fields(includeDeprecated: true) { name isDeprecated type { " + typeRef(3) + " } } "
        + "inputFields { name defaultValue type { " + typeRef(3) + " } } enumValues(includeDeprecated: false) { name } interfaces { name } } } }"
    static let introspectionArgs = "query NiuIntrospectionArgs { __schema { types { name fields(includeDeprecated: true) { name "
        + "args { name defaultValue type { " + typeRef(2) + " } } } } } }"

    /// The answer of `introspectionTypes` with each field's arguments from that of `introspectionArgs`. Pure: tested.
    static func mergeArguments(_ types: Any, _ args: Any) -> Any {
        func list(_ j: Any) -> [[String: Any]] {
            (((j as? [String: Any])?["data"] as? [String: Any])?["__schema"] as? [String: Any])?["types"] as? [[String: Any]] ?? []
        }
        var byField: [String: Any] = [:]
        for t in list(args) {
            for f in t["fields"] as? [[String: Any]] ?? [] {
                byField[(t["name"] as? String ?? "") + "." + (f["name"] as? String ?? "")] = f["args"]
            }
        }
        guard var top = types as? [String: Any], var data = top["data"] as? [String: Any],
              var schema = data["__schema"] as? [String: Any] else { return types }
        schema["types"] = list(types).map { t -> [String: Any] in
            var t = t
            if let fields = t["fields"] as? [[String: Any]] {
                t["fields"] = fields.map { f -> [String: Any] in
                    var f = f
                    f["args"] = byField[(t["name"] as? String ?? "") + "." + (f["name"] as? String ?? "")] ?? []
                    return f
                }
            }
            return t
        }
        data["__schema"] = schema
        top["data"] = data
        return top
    }

    /// A refusal because the query goes too deep.
    static func depthLimited(_ message: String) -> Bool { message.lowercased().contains("depth") }

    // MARK: catalog

    enum Shape: Equatable, Sendable {
        /// A Relay connection: its rows in `nodes`, or else in `edges { node }`.
        case connection(nodes: Bool)
        /// A list read whole (no paging argument).
        case list
    }

    struct Table: Sendable {
        var name: String
        var field: Field
        /// The type of its rows.
        var node: String
        var shape: Shape
        /// Whether the list takes a `query: String` (the search a filter goes in).
        var search: Bool { field.arg("query")?.type.base == "String" }
        var sortKey: Arg? { field.arg("sortKey") }
        var reverse: Bool { field.arg("reverse")?.type.base == "Boolean" }
    }

    struct Column: Equatable, Sendable {
        var name: String
        var path: [String]
        var type: String
        /// The type an `<field>.id` column points at.
        var ref: String?
    }

    /// How a type is read by id: a root field (`product(id:)`) or `node(id:)` with a fragment on the type.
    struct ByID: Sendable {
        var field: String
        var arg: Arg
        var fragment: Bool
    }

    struct Catalog: Sendable {
        var schema: Schema
        var tables: [Table] = []
        var columns: [String: [Column]] = [:]
        var byID: [String: ByID] = [:]
        /// The table that lists each type (the first by name).
        var tableOf: [String: String] = [:]

        func table(_ name: String) throws -> Table {
            guard let t = tables.first(where: { $0.name == name }) else {
                throw DBError(String(format: L("%@ is not a list of this GraphQL API."), name))
            }
            return t
        }

        /// The field of `parent` that lists rows of `child` (a connection or a list), for a parent's rows.
        func childField(_ parent: String, _ child: String) -> (Field, Shape)? {
            guard let p = schema.types[parent] else { return nil }
            for f in p.fields where !f.deprecated && f.requiredArgs.isEmpty {
                if let (node, shape) = Self.listShape(f, schema), node == child { return (f, shape) }
            }
            return nil
        }

        /// The row type and shape of a field that lists objects, or nil.
        static func listShape(_ f: Field, _ s: Schema) -> (String, Shape)? {
            guard let t = s.types[f.type.base], t.isComposite else { return nil }
            if f.type.isList { return (t.name, .list) }
            guard t.kind == "OBJECT", t.field("pageInfo") != nil, f.arg("first") != nil else { return nil }
            if let n = t.field("nodes"), n.type.isList, s.types[n.type.base]?.isComposite == true { return (n.type.base, .connection(nodes: true)) }
            if let e = t.field("edges"), e.type.isList, let et = s.types[e.type.base], let node = et.field("node"),
               s.types[node.type.base]?.isComposite == true { return (node.type.base, .connection(nodes: false)) }
            return nil
        }

        init(schema s: Schema) {
            schema = s
            guard let root = s.types[s.queryType] else { return }
            for f in root.fields where !f.deprecated && f.requiredArgs.isEmpty {
                guard let (node, shape) = Self.listShape(f, s) else { continue }
                tables.append(Table(name: f.name, field: f, node: node, shape: shape))
            }
            tables.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            for t in tables where tableOf[t.node] == nil { tableOf[t.node] = t.name }
            // Read by id: a root field with one required argument of type ID (the shortest name wins); `node(id:)`
            // for the other types that implement the interface it returns.
            for f in root.fields where !f.type.isList {
                guard f.requiredArgs.count == 1, let a = f.requiredArgs.first, a.type.base == "ID",
                      let t = s.types[f.type.base], t.isComposite else { continue }
                if t.kind == "INTERFACE" {
                    for other in s.types.values where other.kind == "OBJECT" && other.interfaces.contains(t.name) && byID[other.name] == nil {
                        byID[other.name] = ByID(field: f.name, arg: a, fragment: true)
                    }
                } else if t.kind == "OBJECT" {
                    if let have = byID[t.name], !have.fragment, f.name.count >= have.field.count { continue }
                    byID[t.name] = ByID(field: f.name, arg: a, fragment: false)
                }
            }
            for t in tables { columns[t.name] = Self.columns(of: t.node, s) }
        }

        /// A type's columns: `id` first, then the fields in the schema's order.
        static func columns(of type: String, _ s: Schema) -> [Column] {
            guard let t = s.types[type] else { return [] }
            var out: [Column] = []
            func leaf(_ r: TypeRef) -> Bool { s.types[r.base]?.isLeaf ?? true }
            for f in t.fields where !f.deprecated && f.requiredArgs.isEmpty {
                if leaf(f.type) {
                    out.append(Column(name: f.name, path: [f.name], type: label(f.type)))
                    continue
                }
                guard !f.type.isList, let sub = s.types[f.type.base], sub.isComposite, listShape(f, s) == nil else { continue }
                if let id = sub.field("id"), id.type.base == "ID", sub.kind != "UNION" {
                    out.append(Column(name: f.name + ".id", path: [f.name, "id"], type: "ID", ref: sub.name))
                } else if sub.kind == "OBJECT" {
                    for g in sub.fields where !g.deprecated && g.requiredArgs.isEmpty && leaf(g.type) {
                        out.append(Column(name: f.name + "." + g.name, path: [f.name, g.name], type: label(g.type)))
                    }
                }
            }
            if let i = out.firstIndex(where: { $0.name == "id" }), i > 0 { out.insert(out.remove(at: i), at: 0) }
            return out
        }

        static func label(_ r: TypeRef) -> String { r.isList ? "[" + r.base + "]" : r.base }
    }

    // MARK: connection

    func connect() throws {
        refused = [:]
        // Read anew, then swapped in: until then the main actor's reads (`write`, `loadedSchema`) keep the old one.
        catalog = try introspect()
    }

    private func loadCatalog() throws -> Catalog {
        if let catalog { return catalog }
        let c = try introspect()
        catalog = c
        return c
    }

    private func introspect() throws -> Catalog {
        var json: Any?
        var tooDeep = false
        do { json = try post(Self.introspection, variables: [:], log: "POST introspection") } catch {
            guard Self.depthLimited(error.localizedDescription) else { throw error }
            tooDeep = true
        }
        if let j = json, Schema(json: j) == nil, Self.errors(j).contains(where: { Self.depthLimited($0.message) }) { tooDeep = true }
        if tooDeep {
            let types = try post(Self.introspectionTypes, variables: [:], log: "POST introspection (types)")
            let args = try post(Self.introspectionArgs, variables: [:], log: "POST introspection (arguments)")
            json = Self.mergeArguments(types, args)
        }
        guard let json, let s = Schema(json: json) else {
            throw DBError(L("The GraphQL API did not give its schema (introspection may be turned off)."))
        }
        return Catalog(schema: s)
    }

    // MARK: the driver's reads

    func tables() throws -> [TableRef] {
        try loadCatalog().tables.map { TableRef(schema: nil, name: $0.name, kind: .table) }
    }

    func columns(_ table: String) throws -> [ColumnDef] {
        let c = try loadCatalog()
        _ = try c.table(table)
        // A column the table's update mutation takes is editable (when mutations are on); the others are read only.
        let writable = mutationsAllowed ? Set(Self.writableColumns(table, catalog: c)) : []
        return (c.columns[table] ?? []).map {
            ColumnDef(name: $0.name, type: $0.type, nullable: $0.name != "id", isPrimaryKey: $0.name == "id",
                      extra: writable.contains($0.name) ? "" : L("read only"))
        }
    }

    func enumMembers(_ table: String) throws -> [String: [String]] {
        let c = try loadCatalog()
        var out: [String: [String]] = [:]
        for col in c.columns[table] ?? [] {
            if let t = c.schema.types[col.type], t.kind == "ENUM" { out[col.name] = t.enumValues }
        }
        return out
    }

    func schemaCatalog() throws -> SchemaCatalog {
        let c = try loadCatalog()
        var cat = SchemaCatalog()
        for t in c.tables {
            let cols = c.columns[t.name] ?? []
            cat.appendTable(SchemaCatalog.Table(schema: nil, name: t.name, isView: false, columns: cols.map(\.name)))
            for col in cols {
                let key = SchemaCatalog.valuesKey(nil, t.name, col.name)
                if col.type == "Boolean" { cat.values[key] = .init(boolean: true) }
                else if let e = c.schema.types[col.type], e.kind == "ENUM" { cat.values[key] = .init(labels: e.enumValues) }
            }
        }
        return cat
    }

    /// Outgoing: the table's `<field>.id` columns whose type a table lists and the API reads by id. Incoming: the
    /// other tables' such columns pointing at this table's type (when this table is the one that lists the type),
    /// when their rows can be listed for one row of this table: this type has a field listing them, or their list
    /// takes a search.
    func foreignKeys(_ table: String) throws -> TableForeignKeys {
        let c = try loadCatalog()
        let me = try c.table(table)
        var out = TableForeignKeys()
        let mine = TableRef(schema: nil, name: table, kind: .table)
        for col in c.columns[table] ?? [] {
            guard let ref = col.ref, let target = c.tableOf[ref], c.byID[ref] != nil else { continue }
            out.outgoing.append(ForeignKey(name: col.path[0], table: mine, columns: [col.name],
                                           refTable: TableRef(schema: nil, name: target, kind: .table), refColumns: ["id"]))
        }
        guard c.tableOf[me.node] == table else { return out }
        for other in c.tables {
            for col in c.columns[other.name] ?? [] where col.ref == me.node {
                let nested = c.byID[me.node] != nil && c.childField(me.node, other.node) != nil
                guard nested || other.search else { continue }
                out.incoming.append(ForeignKey(name: other.name + "." + col.path[0], table: TableRef(schema: nil, name: other.name, kind: .table),
                                               columns: [col.name], refTable: mine, refColumns: ["id"]))
            }
        }
        return out
    }

    /// Every relation between the tables, for the Schema Map (`SchemaMapSource.swift`).
    func allForeignKeys() throws -> [ForeignKey] { Self.foreignKeys(try loadCatalog()) }

    func count(_ table: String) throws -> Int {
        throw DBError(L("A GraphQL API does not give the number of rows."))
    }

    // MARK: pages

    /// What one page asks for, carried in the page's address (the endpoint with this as its fragment), so the table
    /// tab keeps and follows pages as it does an OData service's next links.
    struct State: Codable, Equatable {
        var table: String
        var select: [String] = []
        var query: String?
        var order: String?
        var descending = false
        var after: String?
    }

    var endpoint: URL? { URL(string: config.serviceRoot) }

    static func address(_ s: State, endpoint: URL) -> URL {
        var c = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        let data = (try? JSONEncoder().encode(s)) ?? Data()
        c?.fragment = "niu-page:" + data.base64EncodedString()
        return c?.url ?? endpoint
    }

    static func state(_ u: URL) -> State? {
        guard let f = URLComponents(url: u, resolvingAgainstBaseURL: false)?.fragment, f.hasPrefix("niu-page:"),
              let d = Data(base64Encoded: String(f.dropFirst(9))) else { return nil }
        return try? JSONDecoder().decode(State.self, from: d)
    }

    func url(_ table: String, query q: OData.Query) throws -> URL {
        let c = try loadCatalog()
        let t = try c.table(table)
        guard let e = endpoint else { throw DBError(L("Type the address of the GraphQL API.")) }
        var s = State(table: table, select: q.select, query: q.filter?.trimmingCharacters(in: .whitespacesAndNewlines))
        if s.query?.isEmpty == true { s.query = nil }
        if let o = q.orderBy.first {
            guard sortValue(o.name, table: t, catalog: c) != nil else {
                throw DBError(String(format: L("This GraphQL API can't sort %@ by %@."), table, o.name))
            }
            guard !o.descending || t.reverse else {
                throw DBError(String(format: L("This GraphQL API can't sort %@ in descending order."), table))
            }
            s.order = o.name
            s.descending = o.descending
        }
        return Self.address(s, endpoint: e)
    }

    /// Whether a table tab may sort `table` by `column` (`descending`: its reverse too), from the schema already read;
    /// true while none is (the read then says why it can't).
    func canSort(_ table: String, by column: String, descending: Bool) -> Bool {
        guard let c = catalog, let t = try? c.table(table) else { return true }
        return sortValue(column, table: t, catalog: c) != nil && (!descending || t.reverse)
    }

    /// A first Global SQL block for this API (the tab's template): its first list of rows, preferably one named like
    /// customers or orders, 50 of them, with `id` and up to three more plain fields. Pure: tested.
    static func exampleBlock(_ s: Schema) -> String? {
        guard let root = s.types[s.queryType] else { return nil }
        let lists = root.fields.filter { !$0.deprecated && $0.requiredArgs.isEmpty }
            .compactMap { f in Catalog.listShape(f, s).map { (f, $0.0, $0.1) } }
        let liked = ["customers", "orders", "products", "users", "items"]
        guard let (f, node, shape) = liked.lazy.compactMap({ n in lists.first { $0.0.name == n } }).first ?? lists.first,
              let t = s.types[node] else { return nil }
        let selection = leafFields(t, s, max: 4).joined(separator: " ")
        guard !selection.isEmpty else { return nil }
        switch shape {
        case .list: return "{ " + f.name + " { " + selection + " } }"
        case .connection(let nodes):
            let call = f.arg("first") != nil ? f.name + "(first: 50)" : f.name
            return "{ " + call + " { " + (nodes ? "nodes { " + selection + " }" : "edges { node { " + selection + " } }") + " } }"
        }
    }

    /// Up to `max` of a type's scalar fields one can select without arguments, the usual ones first (`id`, `name`,
    /// `title`…), then the others in the schema's order. Pure: tested through `exampleBlock` and the completion.
    static func leafFields(_ t: GType, _ s: Schema, max: Int) -> [String] {
        let names = t.fields.filter { !$0.deprecated && $0.requiredArgs.isEmpty && s.types[$0.type.base]?.isLeaf != false && !$0.type.isList }
            .map(\.name)
        let preferred = ["id", "name", "displayName", "title", "email", "createdAt", "number"]
        var picked = preferred.filter { names.contains($0) }
        for n in names where picked.count < max && !picked.contains(n) { picked.append(n) }
        return Array(picked.prefix(max))
    }

    /// The `sortKey` value for a column.
    func sortValue(_ column: String, table t: Table, catalog c: Catalog) -> String? {
        guard let a = t.sortKey, let e = c.schema.types[a.type.base], e.kind == "ENUM" else { return nil }
        return Self.sortValue(column, values: e.enumValues)
    }

    /// The column's name in capitals with underscores (`createdAt` → `CREATED_AT`); else the value with the same words
    /// in another order (`totalInventory` → `INVENTORY_TOTAL`); else the one value whose words are all in the
    /// column's (`totalInventory` → `INVENTORY`). Pure: tested.
    static func sortValue(_ column: String, values: [String]) -> String? {
        let v = screaming(column)
        if values.contains(v) { return v }
        let words = Set(v.split(separator: "_"))
        if let same = values.first(where: { Set($0.split(separator: "_")) == words }) { return same }
        let within = values.filter { !$0.isEmpty && Set($0.split(separator: "_")).isSubset(of: words) }
        return within.count == 1 ? within[0] : nil
    }

    /// `createdAt` → `CREATED_AT`, `price.amount` → `PRICE_AMOUNT`. Pure: tested.
    static func screaming(_ s: String) -> String { snake(s).replacingOccurrences(of: ".", with: "_").uppercased() }

    /// `createdAt` → `created_at` (dots kept). Pure: tested.
    static func snake(_ s: String) -> String {
        var out = ""
        var prevLower = false
        for ch in s {
            if ch.isUppercase && prevLower { out.append("_") }
            out.append(contentsOf: ch.lowercased())
            prevLower = ch.isLowercase || ch.isNumber
        }
        return out
    }

    /// How a page's rows are reached.
    enum Mode: Equatable {
        case list
        case byID(String)
        /// The rows of one parent: its type and its id.
        case child(parent: String, id: String)
    }

    /// `id:"x"` reads one row; `<field>.id:"x"` (a column pointing at another type) lists one parent's rows; anything
    /// else goes to the list's `query`. Pure: tested.
    static func mode(_ query: String?, columns: [Column]) -> Mode {
        guard let q = query, let (field, value) = singleTerm(q) else { return .list }
        if field == "id" { return .byID(value) }
        if field.hasSuffix(".id"), let col = columns.first(where: { snake($0.name) == field && $0.ref != nil }), let ref = col.ref {
            return .child(parent: ref, id: value)
        }
        return .list
    }

    /// A query of one `field:value` term (the value bare or in double quotes): the field and the value. Pure: tested.
    static func singleTerm(_ q: String) -> (String, String)? {
        let t = q.trimmingCharacters(in: .whitespaces)
        guard let colon = t.firstIndex(of: ":") else { return nil }
        let field = String(t[..<colon])
        guard !field.isEmpty, field.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "_" || $0 == "." }) else { return nil }
        var rest = Substring(t[t.index(after: colon)...])
        if rest.first == "\"" {
            rest.removeFirst()
            var v = ""
            var escaped = false
            while let ch = rest.first {
                rest.removeFirst()
                if escaped { v.append(ch); escaped = false; continue }
                if ch == "\\" { escaped = true; continue }
                if ch == "\"" { return rest.isEmpty ? (field, v) : nil }
                v.append(ch)
            }
            return nil
        }
        guard !rest.isEmpty, !rest.contains(where: { $0.isWhitespace || "<>*\"".contains($0) }) else { return nil }
        return (field, String(rest))
    }

    /// A page: the rows after `state.after` (`size` of them, at most the connection's page size), only the columns
    /// selected (all when none is) and `id`.
    func fetch(_ u: URL, size: Int) throws -> BusinessCentralDriver.Page {
        guard let s = Self.state(u) else { throw DBError(L("Invalid GraphQL page.")) }
        let c = try loadCatalog()
        let t = try c.table(s.table)
        let all = c.columns[t.name] ?? []
        var first = max(1, min(size, Self.maxPageSize))
        for _ in 0..<8 {
            let skip = refused[t.name] ?? []
            let wanted = Set(s.select)
            let cols = all.filter { !skip.contains($0.name) && (wanted.isEmpty || wanted.contains($0.name) || $0.name == "id") }
            guard !cols.isEmpty else { throw DBError(L("The GraphQL API refused every column of this list.")) }
            let (doc, vars, path) = try document(s, table: t, columns: cols, catalog: c, first: first)
            let reply = try post(doc, variables: vars, log: nil)
            let errors = Self.errors(reply)
            if errors.contains(where: { $0.code == "MAX_COST_EXCEEDED" }), first > 1 {
                first = max(1, first / 2)
                continue
            }
            let bad = Set(errors.compactMap { Self.refusedField($0.path, under: path) }).intersection(Set(cols.map { $0.path[0] }))
            if !bad.isEmpty {
                refused[t.name, default: []].formUnion(cols.filter { bad.contains($0.path[0]) }.map(\.name))
                continue
            }
            guard let data = (reply as? [String: Any])?["data"] as? [String: Any] else {
                throw DBError(errors.isEmpty ? L("The GraphQL API answered something that is not a result.") : errors.map(\.message).joined(separator: "\n"))
            }
            if !errors.isEmpty && Self.value(data, path) == nil { throw DBError(errors.map(\.message).joined(separator: "\n")) }
            var page = try Self.page(Self.value(data, path), state: s, byID: path == ["row"], columns: cols, first: first, endpoint: u)
            page.statement = doc
            return page
        }
        throw DBError(L("The GraphQL API kept refusing the request."))
    }

    /// The query of a page: the document, its variables, and the path in `data` to the rows' container.
    func document(_ s: State, table t: Table, columns: [Column], catalog c: Catalog, first: Int) throws -> (String, [String: Any], [String]) {
        let selection = Self.selection(columns)
        var vars: [String: Any] = [:]
        var decls: [String] = []
        func bind(_ name: String, _ a: Arg, _ v: Any) -> String {
            vars[name] = v
            decls.append("$" + name + ": " + a.type.text)
            return a.name + ": $" + name
        }
        func pagingArgs(_ f: Field) -> [String] {
            var args: [String] = []
            if let a = f.arg("first") { args.append(bind("first", a, first)) }
            if let after = s.after, let a = f.arg("after") { args.append(bind("after", a, after)) }
            return args
        }
        func listBody(_ shape: Shape) -> String {
            switch shape {
            case .connection(let nodes):
                return (nodes ? "nodes { " + selection + " }" : "edges { node { " + selection + " } }") + " pageInfo { hasNextPage endCursor }"
            case .list: return selection
            }
        }
        func call(_ name: String, _ args: [String]) -> String { args.isEmpty ? name : name + "(" + args.joined(separator: ", ") + ")" }
        var mode = Self.mode(s.query, columns: c.columns[t.name] ?? [])
        if case .child(let parent, _) = mode, c.byID[parent] == nil || c.childField(parent, t.node) == nil {
            guard t.search else { throw DBError(String(format: L("This GraphQL API can't list %@ of one %@."), t.name, parent)) }
            mode = .list
        }
        let body: String
        let path: [String]
        switch mode {
        case .byID(let id):
            guard let by = c.byID[t.node] else { throw DBError(String(format: L("This GraphQL API can't read one %@ by its id."), t.node)) }
            let inner = by.fragment ? "... on " + t.node + " { " + selection + " }" : selection
            body = "row: " + call(by.field, [bind("id", by.arg, id)]) + " { " + inner + " }"
            path = ["row"]
        case .child(let parent, let id):
            let by = c.byID[parent]!
            let (field, shape) = c.childField(parent, t.node)!
            let rows = "rows: " + call(field.name, pagingArgs(field)) + " { " + listBody(shape) + " }"
            body = "parent: " + call(by.field, [bind("id", by.arg, id)]) + " { " + (by.fragment ? "... on " + parent + " { " + rows + " }" : rows) + " }"
            path = ["parent", "rows"]
        case .list:
            var args = pagingArgs(t.field)
            if let q = s.query {
                guard t.search, let a = t.field.arg("query") else {
                    throw DBError(String(format: L("This GraphQL API can't filter %@: its list has no search."), t.name))
                }
                args.append(bind("query", a, q))
            }
            if let o = s.order, let a = t.sortKey, let v = sortValue(o, table: t, catalog: c) {
                args.append(bind("sortKey", a, v))
                if s.descending, let r = t.field.arg("reverse") { args.append(bind("reverse", r, true)) }
            }
            body = "rows: " + call(t.field.name, args) + " { " + listBody(t.shape) + " }"
            path = ["rows"]
        }
        let doc = "query NiuPage" + (decls.isEmpty ? "" : "(" + decls.joined(separator: ", ") + ")") + " { " + body + " }"
        return (doc, vars, path)
    }

    /// `price.amount`, `price.currencyCode`, `title` → `title price { amount currencyCode }`. Pure: tested.
    static func selection(_ columns: [Column]) -> String {
        var order: [String] = []
        var subs: [String: [String]] = [:]
        for c in columns {
            if subs[c.path[0]] == nil { order.append(c.path[0]); subs[c.path[0]] = [] }
            if c.path.count > 1 { subs[c.path[0]]!.append(c.path[1]) }
        }
        return order.map { f in subs[f]!.isEmpty ? f : f + " { " + subs[f]!.joined(separator: " ") + " }" }.joined(separator: " ")
    }

    static func value(_ data: Any?, _ path: [String]) -> Any? {
        var v = data
        for p in path { v = (v as? [String: Any])?[p] }
        return v is NSNull ? nil : v
    }

    /// The rows of a page from what the request gave at its path: one object (a read by id), a connection or a list.
    static func page(_ found: Any?, state s: State, byID: Bool, columns: [Column], first: Int, endpoint u: URL) throws -> BusinessCentralDriver.Page {
        let invalid = DBError(L("Invalid GraphQL page."))
        var objects: [[String: Any]] = []
        var next: URL?
        if byID {
            if let found {
                guard let row = found as? [String: Any] else { throw invalid }
                objects = [row]
            }
        } else if let c = found as? [String: Any] {
            if let nodes = c["nodes"] as? [[String: Any]] {
                objects = nodes
            } else if let edges = c["edges"] as? [[String: Any]] {
                objects = try edges.map {
                    guard let node = $0["node"] as? [String: Any] else { throw invalid }
                    return node
                }
            } else { throw invalid }
            guard let info = c["pageInfo"] as? [String: Any], let more = info["hasNextPage"] as? Bool else { throw invalid }
            if more {
                guard let cursor = info["endCursor"] as? String, !cursor.isEmpty, cursor != s.after else { throw invalid }
                var n = s
                n.after = cursor
                next = address(n, endpoint: u)
            }
        } else {
            guard let all = found as? [[String: Any]], first > 0,
                  let start = Int(s.after ?? "0"), start >= 0 else { throw invalid }
            objects = Array(all.dropFirst(start).prefix(first))
            if start + objects.count < all.count {
                var n = s
                n.after = String(start + objects.count)
                next = address(n, endpoint: u)
            }
        }
        let rows = objects.map { o in columns.map { c in BusinessCentralDriver.cell(value(o, c.path)) } }
        return BusinessCentralDriver.Page(columns: columns.map { ColumnInfo(name: $0.name, typeName: $0.type) }, rows: rows,
                                          etags: rows.map { _ in nil }, next: next, count: nil, url: u)
    }

    struct Problem: Equatable {
        var message: String
        var path: [String]
        var code: String?
    }

    static func errors(_ reply: Any) -> [Problem] {
        ((reply as? [String: Any])?["errors"] as? [[String: Any]] ?? []).map { e in
            let ext = e["extensions"] as? [String: Any]
            let text = (e["message"] as? String).flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
            return Problem(message: text ?? L("The GraphQL API answered an error without a message."), path: (e["path"] as? [Any] ?? []).map { "\($0)" },
                           code: (ext?["code"] as? String).map { $0.uppercased() })
        }
    }

    /// The row's field an error is about: the first name after the rows' container, `nodes`/`edges`, a row index and
    /// `node`. Pure: tested.
    static func refusedField(_ path: [String], under container: [String]) -> String? {
        guard path.count > container.count, Array(path.prefix(container.count)) == container else { return nil }
        var rest = path.dropFirst(container.count)
        if rest.first == "nodes" || rest.first == "edges" { rest = rest.dropFirst() }
        if let f = rest.first, Int(f) != nil { rest = rest.dropFirst() }
        if rest.first == "node" { rest = rest.dropFirst() }
        guard let f = rest.first, Int(f) == nil, f != "pageInfo" else { return nil }
        return f
    }

    // MARK: mutations

    enum Verb: String, Sendable { case create = "Create", update = "Update", delete = "Delete" }

    /// The mutation that creates, updates or deletes a row of a type, found by name (`productUpdate` or
    /// `updateProduct`) and shape: the row's id as an `id: ID` argument or a field of the input object, the values in
    /// its one input object argument, no other required argument. What its payload answers: the errors it lists
    /// (`userErrors`, `errors`) and the row (for a created row's id).
    struct Mutation: Equatable, Sendable {
        var verb: Verb
        var field: Field
        var idArg: Arg?
        var input: Arg?
        var inputType: String?
        var idInInput: Bool
        var selection: String?
        var errorsField: String?
        var nodeField: String?
    }

    /// Pure: tested.
    static func mutation(_ verb: Verb, type: String, schema s: Schema) -> Mutation? {
        guard let mt = s.mutationType, let root = s.types[mt] else { return nil }
        let lower = type.prefix(1).lowercased() + type.dropFirst()
        let names = [lower + verb.rawValue, verb.rawValue.lowercased() + type]
        guard let f = names.lazy.compactMap({ n in root.fields.first { $0.name == n && !$0.deprecated } }).first else { return nil }
        let idArg = f.args.first { $0.name == "id" && $0.type.base == "ID" && !$0.type.isList }
        let inputs = f.args.filter { !$0.type.isList && s.types[$0.type.base]?.kind == "INPUT_OBJECT" }
        let input = inputs.count == 1 ? inputs[0] : inputs.first { $0.name == "input" || $0.name == lower }
        for a in f.requiredArgs where a.name != idArg?.name && a.name != input?.name { return nil }
        let it = input.flatMap { s.types[$0.type.base] }
        let idInInput = idArg == nil && (it?.inputFields.contains { $0.name == "id" && $0.type.base == "ID" } ?? false)
        switch verb {
        case .update: guard input != nil, idArg != nil || idInInput else { return nil }
        case .create: guard input != nil, idArg?.required != true else { return nil }
        case .delete:
            guard idArg != nil || idInInput else { return nil }
            if idInInput, it?.inputFields.contains(where: { $0.required && $0.name != "id" }) == true { return nil }
            if idArg != nil, input?.required == true { return nil }
        }
        var m = Mutation(verb: verb, field: f, idArg: idArg, input: verb == .delete && !idInInput ? nil : input,
                         inputType: it?.name, idInInput: idInInput)
        if let p = s.types[f.type.base], p.kind == "OBJECT" {
            var sel: [String] = []
            if let e = p.fields.first(where: { ($0.name == "userErrors" || $0.name == "errors") && $0.type.isList }),
               let et = s.types[e.type.base], et.field("message") != nil {
                m.errorsField = e.name
                sel.append(e.name + " { " + (et.field("field") != nil ? "field " : "") + "message }")
            }
            if let n = p.fields.first(where: { $0.type.base == type && !$0.type.isList }), s.types[type]?.field("id") != nil {
                m.nodeField = n.name
                sel.append(n.name + " { id }")
            }
            m.selection = sel.isEmpty ? "__typename" : sel.joined(separator: " ")
        } else if s.types[f.type.base]?.isComposite == true {
            m.selection = "__typename"
        }
        return m
    }

    /// The input field(s) a column is written to: its own field (`title`), the field of a nested input object
    /// (`seo.title` → `seo { title }`), or for a link `<field>.id` an `<field>Id` field. nil: the input has none.
    /// Pure: tested.
    static func inputPath(_ c: Column, input: String, schema s: Schema) -> [Arg]? {
        guard let it = s.types[input] else { return nil }
        func plain(_ a: Arg) -> Bool { s.types[a.type.base]?.kind != "INPUT_OBJECT" }
        if c.ref != nil, c.path.count == 2, c.path[1] == "id",
           let a = it.inputFields.first(where: { $0.name == c.path[0] + "Id" && $0.type.base == "ID" }) { return [a] }
        guard let a = it.inputFields.first(where: { $0.name == c.path[0] }) else { return nil }
        if c.path.count == 1 { return plain(a) ? [a] : nil }
        guard let sub = s.types[a.type.base], sub.kind == "INPUT_OBJECT",
              let b = sub.inputFields.first(where: { $0.name == c.path[1] }), plain(b) else { return nil }
        return [a, b]
    }

    /// A cell's text as the input field's type takes it: numbers, booleans, lists and JSON parsed, the rest (strings,
    /// ids, enums, other scalars) as text; text that does not parse goes as it is, for the API to say why. Pure: tested.
    static func inputValue(_ text: String?, _ t: TypeRef, schema s: Schema) -> Any {
        guard let text else { return NSNull() }
        let v = text.trimmingCharacters(in: .whitespacesAndNewlines)
        func json() -> Any? { v.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) } }
        if t.isList { return (json() as? [Any]) ?? [text] }
        if s.types[t.base]?.kind == "ENUM" { return v }
        switch t.base {
        case "Int": return Int(v) ?? text
        case "Float": return Double(v).flatMap { $0.isFinite ? $0 : nil } ?? text
        case "Boolean":
            switch v.lowercased() {
            case "true", "1", "yes": return true
            case "false", "0", "no": return false
            default: return text
            }
        case "JSON", "JSONObject": return json() ?? text
        default: return text
        }
    }

    /// The columns of a table its update mutation can write (not the id).
    static func writableColumns(_ table: String, catalog c: Catalog) -> [String] {
        guard let t = try? c.table(table), let m = mutation(.update, type: t.node, schema: c.schema), let input = m.inputType else { return [] }
        return (c.columns[table] ?? []).filter { $0.name != "id" && inputPath($0, input: input, schema: c.schema) != nil }.map(\.name)
    }

    /// What the grid may do with a table's rows: edit, add, delete (each when its mutation exists and mutations are on).
    struct Writes: Equatable, Sendable {
        var update = false, create = false, delete = false
        var any: Bool { update || create || delete }
    }

    func writes(_ table: String) throws -> Writes {
        guard mutationsAllowed else { return Writes() }
        let c = try loadCatalog()
        let t = try c.table(table)
        func has(_ v: Verb) -> Bool { Self.mutation(v, type: t.node, schema: c.schema) != nil }
        return Writes(update: !Self.writableColumns(table, catalog: c).isEmpty, create: has(.create), delete: has(.delete))
    }

    /// The request that writes one row: the mutation, its variables in `body`, shown as the document in Review
    /// Changes. `values` are column names and cell texts; columns the input does not take are left out. nil: the
    /// table has no such mutation (or the catalog is not read yet).
    func write(_ verb: Verb, table: String, id: String?, values: [(String, String?)]) -> BusinessCentralDriver.Write? {
        guard let c = catalog, let t = try? c.table(table) else { return nil }
        return Self.write(verb, table: t, id: id, values: values, catalog: c)
    }

    /// Pure: tested.
    static func write(_ verb: Verb, table t: Table, id: String?, values: [(String, String?)], catalog c: Catalog) -> BusinessCentralDriver.Write? {
        guard let m = mutation(verb, type: t.node, schema: c.schema) else { return nil }
        if verb != .create && id == nil { return nil }
        var vars: [String: Any] = [:]
        var input: [String: Any] = [:]
        if let inputType = m.inputType, verb != .delete {
            let cols = c.columns[t.name] ?? []
            for (name, text) in values where name != "id" {
                guard let col = cols.first(where: { $0.name == name }), let path = inputPath(col, input: inputType, schema: c.schema) else { continue }
                let v = inputValue(text, path.last!.type, schema: c.schema)
                if path.count == 1 { input[path[0].name] = v }
                else {
                    var sub = input[path[0].name] as? [String: Any] ?? [:]
                    sub[path[1].name] = v
                    input[path[0].name] = sub
                }
            }
            if verb == .update && input.isEmpty { return nil }
        }
        if m.idInInput, let id { input["id"] = id }
        var decls: [String] = []
        var args: [String] = []
        if let a = m.idArg, verb != .create || id != nil, let id {
            vars["id"] = id
            decls.append("$id: " + a.type.text)
            args.append(a.name + ": $id")
        }
        if let a = m.input {
            vars["input"] = input
            decls.append("$input: " + a.type.text)
            args.append(a.name + ": $input")
        }
        let name = "Niu" + verb.rawValue + t.node
        let doc = "mutation " + name + (decls.isEmpty ? "" : "(" + decls.joined(separator: ", ") + ")") + " { result: " + m.field.name
            + (args.isEmpty ? "" : "(" + args.joined(separator: ", ") + ")") + (m.selection.map { " { " + $0 + " }" } ?? "") + " }"
        let body = try? JSONSerialization.data(withJSONObject: vars, options: [.sortedKeys, .withoutEscapingSlashes])
        let method: BusinessCentralDriver.Write.Method = verb == .create ? .post : verb == .update ? .patch : .delete
        return BusinessCentralDriver.Write(method: method, path: t.name, etag: nil, body: body, graphql: doc)
    }

    /// Sends the writes one by one (GraphQL has no transaction): those before a failure stay saved (`saved`). A
    /// mutation failed when the answer has errors or its payload lists user errors. A created row's id is read back.
    func save(_ writes: [BusinessCentralDriver.Write]) -> BusinessCentralDriver.SaveOutcome {
        var out = BusinessCentralDriver.SaveOutcome(saved: 0)
        guard mutationsAllowed else {
            out.error = L("Mutations are off for this connection: turn them on in its settings.")
            return out
        }
        for (i, w) in writes.enumerated() {
            guard let doc = w.graphql else { out.error = L("Read-only connection"); out.failedIndex = i; return out }
            let vars = w.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
            do {
                let reply = try post(doc, variables: vars, log: nil)
                if let problem = Self.mutationProblem(reply) { out.error = problem; out.failedIndex = i; return out }
                if w.method == .post, let r = ((reply as? [String: Any])?["data"] as? [String: Any])?["result"] as? [String: Any],
                   let id = r.values.compactMap({ ($0 as? [String: Any])?["id"] }).first {
                    out.created[i] = ["id": BusinessCentralDriver.cell(id)]
                }
                out.saved = i + 1
            } catch {
                out.error = error.localizedDescription
                out.failedIndex = i
                return out
            }
        }
        return out
    }

    /// Why a mutation's answer is a failure: its errors, or the user errors its payload lists. nil: it was kept.
    /// Pure: tested.
    static func mutationProblem(_ reply: Any) -> String? {
        let invalid = L("The GraphQL API answered something that is not a result.")
        guard let response = reply as? [String: Any] else { return invalid }
        if let raw = response["errors"] {
            guard let list = raw as? [[String: Any]] else { return invalid }
            if !list.isEmpty {
                let messages = errors(reply).map(\.message).filter { !$0.isEmpty }
                return messages.isEmpty ? invalid : messages.joined(separator: "\n")
            }
        }
        // Every generated grid mutation uses the alias "result". An absent payload cannot confirm a save.
        guard let data = response["data"] as? [String: Any], let result = data["result"], !(result is NSNull) else { return invalid }
        let user = userErrors(result)
        return user.isEmpty ? nil : user.joined(separator: "\n")
    }

    /// Every `userErrors` (or `errors`) entry in an answer's data, as `field: message`. Pure: tested.
    static func userErrors(_ v: Any) -> [String] {
        if let a = v as? [Any] { return a.flatMap { userErrors($0) } }
        guard let d = v as? [String: Any] else { return [] }
        var out: [String] = []
        for k in d.keys.sorted() {
            if k == "userErrors" || k == "errors", let list = d[k] as? [[String: Any]] {
                for e in list {
                    guard let message = e["message"] as? String else { continue }
                    let field = (e["field"] as? [Any])?.map { "\($0)" }.joined(separator: ".") ?? (e["field"] as? String)
                    out.append(field.map { $0.isEmpty ? message : $0 + ": " + message } ?? message)
                }
            } else {
                out += userErrors(d[k] as Any)
            }
        }
        return out
    }

    // MARK: console

    /// The document with its strings (`"…"` with backslash escapes, `"""…"""` block strings) and `#` comments turned
    /// into spaces, line breaks kept, read by Unicode scalar as a GraphQL server reads it: what is left is the code
    /// the server parses. A string not closed runs to its line's end (a block string to the end). Pure: tested.
    static func code(_ doc: String) -> String.UnicodeScalarView {
        let u = Array(doc.unicodeScalars)
        var out = String.UnicodeScalarView()
        let space: Unicode.Scalar = " ", quote: Unicode.Scalar = "\"", backslash: Unicode.Scalar = "\\"
        func newline(_ c: Unicode.Scalar) -> Bool { c == "\n" || c == "\r" }
        func triple(_ i: Int) -> Bool { i + 2 < u.count && u[i] == quote && u[i + 1] == quote && u[i + 2] == quote }
        var i = 0
        while i < u.count {
            let c = u[i]
            if c == "#" {
                while i < u.count && !newline(u[i]) { out.append(space); i += 1 }
            } else if triple(i) {
                out.append(contentsOf: [space, space, space]); i += 3
                while i < u.count {
                    if u[i] == backslash && triple(i + 1) { out.append(contentsOf: [space, space, space, space]); i += 4; continue }
                    if triple(i) { out.append(contentsOf: [space, space, space]); i += 3; break }
                    out.append(newline(u[i]) ? u[i] : space); i += 1
                }
            } else if c == quote {
                out.append(space); i += 1
                while i < u.count && !newline(u[i]) {
                    if u[i] == backslash { out.append(space); i += 1; if i < u.count && !newline(u[i]) { out.append(space); i += 1 }; continue }
                    out.append(space)
                    i += 1
                    if u[i - 1] == quote { break }
                }
            } else {
                out.append(c); i += 1
            }
        }
        return out
    }

    private static func isNameScalar(_ c: Unicode.Scalar, first: Bool) -> Bool {
        (c >= "a" && c <= "z") || (c >= "A" && c <= "Z") || c == "_" || (!first && c >= "0" && c <= "9")
    }

    /// The operations a document defines (`query`, `mutation`, `subscription`; a bare `{ … }` is a query), comments,
    /// strings and block strings skipped (`code`), fragments not counted. Pure: tested.
    static func operations(_ doc: String) -> [String] {
        var out: [String] = []
        var depth = 0
        var word = ""
        var pending: String?
        func endWord() {
            if depth == 0, ["query", "mutation", "subscription", "fragment"].contains(word), pending == nil { pending = word }
            word = ""
        }
        for ch in code(doc) {
            switch ch {
            case "{":
                endWord()
                if depth == 0 {
                    let op = pending ?? "query"
                    if op != "fragment" { out.append(op) }
                    pending = nil
                }
                depth += 1
            case "}": endWord(); depth = max(0, depth - 1)
            default:
                if isNameScalar(ch, first: word.isEmpty) { word.unicodeScalars.append(ch) } else { endWord() }
            }
        }
        return out
    }

    /// The field whose selection is empty (`nodes { }`), or the operation's name or keyword ("" for a bare `{ }`);
    /// nil when every `{ }` holds something. Strings and comments are skipped (`code`), and so are arguments and
    /// variables in brackets (an empty input object `{}` there is a value, not a selection). Pure: tested.
    static func emptySelection(_ doc: String) -> String? {
        var lastWord = "", word = ""
        var waiting: String?    // just after a `{`: the field it belongs to
        var parens = 0
        var directive = false
        func endWord() {
            if !word.isEmpty { if !directive { lastWord = word }; directive = false; word = "" }
        }
        for ch in code(doc) {
            if parens > 0 {
                if ch == "(" { parens += 1 } else if ch == ")" { parens -= 1 }
                continue
            }
            if ch == "(" { endWord(); parens = 1; continue }
            if ch == " " || ch == "\n" || ch == "\r" || ch == "\t" || ch == "," || ch == "\u{FEFF}" { endWord(); continue }
            if ch == "}", let w = waiting { return w }
            if ch == "{" { endWord(); waiting = lastWord; continue }
            waiting = nil
            if isNameScalar(ch, first: word.isEmpty) { word.unicodeScalars.append(ch); continue }
            endWord()
            switch ch {
            case ":", "$", "!": continue
            case "@": directive = true
            default: lastWord = ""
            }
        }
        return nil
    }

    /// Refuses a document with an empty selection before sending it, saying where (a server's own message for it
    /// is a bare syntax error).
    static func checkSelections(_ doc: String) throws {
        guard let f = emptySelection(doc) else { return }
        let at = ["query", "mutation", "subscription", ""].contains(f) ? L("The query") : "«\(f)»"
        throw DBError(String(format: L("%@ asks for no fields: write at least one between { and } (⌃Space lists them)."), at))
    }

    struct ConsoleAnswer: Sendable {
        /// The whole answer, indented.
        var json: String
        var columns: [ColumnInfo]
        var rows: [[Cell]]
        /// Errors, or a mutation's user errors.
        var problem: String?
        var mutation: Bool
    }

    /// Runs a document typed in the console with its variables (a JSON object, or empty). A mutation only where
    /// mutations are on; subscriptions are not run. The rows are the first list of objects in the answer.
    func run(_ doc: String, variables: String, maxRows: Int = 10_000) throws -> ConsoleAnswer {
        let ops = Self.operations(doc)
        if ops.isEmpty { throw DBError(L("Type a query or a mutation.")) }
        if ops.contains("subscription") { throw DBError(L("Subscriptions are not run here.")) }
        try Self.checkSelections(doc)
        let mutation = ops.contains("mutation")
        if mutation && !mutationsAllowed {
            throw DBError(config.tag == .production ? L("This connection is tagged production: it is read-only.")
                                                    : L("Mutations are off for this connection: turn them on in its settings."))
        }
        var vars: [String: Any] = [:]
        let v = variables.trimmingCharacters(in: .whitespacesAndNewlines)
        if !v.isEmpty {
            guard let o = v.data(using: .utf8).flatMap({ try? JSONSerialization.jsonObject(with: $0) }) as? [String: Any] else {
                throw DBError(L("The variables must be a JSON object."))
            }
            vars = o
        }
        let reply = try post(doc, variables: vars, log: nil)
        let pretty = (try? JSONSerialization.data(withJSONObject: reply, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]))
            .map { String(decoding: $0, as: UTF8.self) } ?? ""
        let errs = Self.errors(reply).map(\.message)
        let data = (reply as? [String: Any])?["data"]
        var problem = errs.isEmpty ? nil : errs.joined(separator: "\n")
        if problem == nil, mutation, let data { let u = Self.userErrors(data); if !u.isEmpty { problem = u.joined(separator: "\n") } }
        var cols: [ColumnInfo] = [], rows: [[Cell]] = []
        if let data, !(data is NSNull), let objects = Self.firstList(data) { (cols, rows) = Self.flatten(objects, maxRows: maxRows) }
        return ConsoleAnswer(json: pretty, columns: cols, rows: rows, problem: problem, mutation: mutation)
    }

    /// Objects as rows: each object's fields as columns, an object one level deep as `field.sub`, deeper values as JSON.
    static func flatten(_ objects: [[String: Any]], maxRows: Int) -> ([ColumnInfo], [[Cell]]) {
        // One pass: each object's fields (an object one level deep as `field.sub`) sorted by name, a column for each
        // name not seen before, the cell and the column's type read together. Values are looked at as the Foundation
        // objects JSONSerialization gives: casting each `Any` to a Swift type cost more than the rest (a 20,000-row
        // page took 350 ms).
        var names: [String] = [], position: [String: Int] = [:], kinds: [JSONKind] = []
        var rows: [[Cell]] = []
        let list = objects.prefix(max(0, maxRows))
        rows.reserveCapacity(list.count)
        // Once a page's first objects have named the columns, an object's fields are looked up, not sorted again.
        var keys: [String] = [], values: [AnyObject] = [], columns: [Int] = []
        var stamp: [Int] = []   // the last object that set each column (a name twice in one object)
        for (number, o) in list.enumerated() {
            keys.removeAll(keepingCapacity: true)
            values.removeAll(keepingCapacity: true)
            columns.removeAll(keepingCapacity: true)
            for (k, v) in o {
                let obj = v as AnyObject
                if let sub = obj as? NSDictionary, sub.count > 0, sub["nodes"] == nil, sub["edges"] == nil {
                    for (k2, v2) in sub { keys.append(k + "." + ((k2 as? String) ?? "\(k2)")); values.append(v2 as AnyObject) }
                } else { keys.append(k); values.append(obj) }
            }
            var known = true
            for k in keys {
                guard let p = position[k], stamp[p] != number else { known = false; break }
                stamp[p] = number
                columns.append(p)
            }
            if !known {
                // A new name: this object's names in order, the new ones added as columns in that order. A name twice
                // (`a.b` and `a` { `b` }): the last one counts, as when written into a dictionary.
                var last: [String: Int] = [:]
                for (j, k) in keys.enumerated() { last[k] = j }
                columns = [Int](repeating: -1, count: keys.count)
                for k in last.keys.sorted() {
                    let i: Int
                    if let p = position[k] { i = p } else {
                        i = names.count
                        names.append(k); position[k] = i; kinds.append(.none); stamp.append(-1)
                    }
                    columns[last[k]!] = i
                }
            }
            var row = [Cell](repeating: nil, count: names.count)
            for (j, v) in values.enumerated() {
                let i = columns[j]
                guard i >= 0 else { continue }
                let (cell, kind) = Self.cellKind(v)
                row[i] = cell
                kinds[i] = kinds[i].adding(kind)
            }
            rows.append(row)
        }
        for i in rows.indices where rows[i].count < names.count {
            rows[i].append(contentsOf: repeatElement(nil, count: names.count - rows[i].count))
        }
        return (names.indices.map { ColumnInfo(name: names[$0], typeName: kinds[$0].typeName) }, rows)
    }

    /// What `jsonType` makes of a column's values, one value at a time.
    enum JSONKind {
        case none, boolean, int, float, string
        func adding(_ k: JSONKind?) -> JSONKind {
            guard let k else { return self }   // null
            switch (self, k) {
            case (.none, _): return k
            case (.string, _), (_, .string): return .string
            case (.int, .float), (.float, .int): return .float
            case let (a, b) where a == b: return a
            default: return .string
            }
        }
        var typeName: String {
            switch self { case .boolean: "Boolean"; case .int: "Int"; case .float: "Float"; case .none, .string: "String" }
        }
    }

    /// `BusinessCentralDriver.cell` and the kind `jsonType` gives the value (nil: null), for a Foundation object.
    static func cellKind(_ o: AnyObject) -> (Cell, JSONKind?) {
        if o is NSNull { return (nil, nil) }
        if let s = o as? NSString { return (s as String, .string) }
        if let n = o as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return (n.boolValue ? "true" : "false", .boolean) }
            let float = CFNumberIsFloatType(n)
            if n is NSDecimalNumber || !float { return (n.stringValue, float ? .float : .int) }
            return (BusinessCentralDriver.number(n.doubleValue), .float)
        }
        return (BusinessCentralDriver.cell(o), .string)
    }

    /// The type a column's JSON values share, so Global SQL compares and sorts them as numbers or booleans: Int when
    /// every value that is not null is a whole number, Float when some have a fraction, Boolean when all are booleans,
    /// String otherwise (strings, objects, lists, or a mix). Read from the values, not the schema: a block is any query.
    static func jsonType(_ values: [Any?]) -> String {
        var kind: String?
        for case let v? in values where !(v is NSNull) {
            let k: String
            if let n = v as? NSNumber {
                if CFGetTypeID(n) == CFBooleanGetTypeID() { k = "Boolean" } else { k = CFNumberIsFloatType(n) ? "Float" : "Int" }
            } else { return "String" }
            switch (kind, k) {
            case (nil, _): kind = k
            case ("Int", "Float"), ("Float", "Int"): kind = "Float"
            case let (a?, b) where a == b: break
            default: return "String"
            }
        }
        return kind ?? "String"
    }

    // MARK: Global SQL

    /// A block of Global SQL: a GraphQL query sent as it is, its rows the first list of objects in the answer (a
    /// connection's nodes or edges, or a list), each object's fields as columns (an object one level deep as
    /// `field.sub`, deeper values as JSON).
    func block(_ text: String, maxRows: Int) throws -> ([ColumnInfo], [[Cell]]) {
        let doc = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let ops = Self.operations(doc)
        guard !ops.isEmpty, ops.allSatisfy({ $0 == "query" }) else { throw DBError(L("A GraphQL block can only be a query.")) }
        try Self.checkSelections(doc)
        let reply = try post(doc, variables: [:], log: nil)
        let errors = Self.errors(reply)
        guard let data = (reply as? [String: Any])?["data"], !(data is NSNull) else {
            throw DBError(errors.isEmpty ? L("The GraphQL API answered something that is not a result.") : errors.map(\.message).joined(separator: "\n"))
        }
        guard let objects = Self.firstList(data) else { throw DBError(L("The answer has no list of objects.")) }
        return Self.flatten(objects, maxRows: maxRows)
    }

    /// The first list of objects, depth first: a connection's `nodes` or `edges { node }`, or an array of objects.
    static func firstList(_ v: Any) -> [[String: Any]]? {
        if let a = v as? [[String: Any]] { return a }
        guard let d = v as? [String: Any] else { return nil }
        if let n = d["nodes"] as? [[String: Any]] { return n }
        if let e = d["edges"] as? [[String: Any]] { return e.compactMap { $0["node"] as? [String: Any] } }
        for k in d.keys.sorted() { if let l = firstList(d[k] as Any) { return l } }
        return nil
    }

    // MARK: HTTP

    /// POSTs a query and returns the decoded answer (a 200 with `errors` included: the caller reads them). The query
    /// log shows the query and its variables (`log` instead when given).
    private func post(_ query: String, variables: [String: Any], log: String?) throws -> Any {
        let u = try config.checkedServiceURL()
        var req = URLRequest(url: u, timeoutInterval: 120)
        req.httpMethod = "POST"
        for (k, v) in BusinessCentralDriver.headerLines(config.opt(Self.headersOption)) { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let token = config.password.trimmingCharacters(in: .whitespacesAndNewlines)
        if !token.isEmpty {
            var header = config.opt(Self.tokenHeaderOption, "Authorization").trimmingCharacters(in: .whitespaces)
            if header.isEmpty { header = "Authorization" }
            let isAuth = header.lowercased() == "authorization"
            req.setValue(isAuth && !token.contains(" ") ? "Bearer " + token : token, forHTTPHeaderField: header)
        }
        var body: [String: Any] = ["query": query]
        if !variables.isEmpty { body["variables"] = variables }
        // JSONSerialization raises (an exception Swift can't catch) for a value JSON can't hold, such as an infinite
        // number: refused here instead.
        guard JSONSerialization.isValidJSONObject(body) else { throw DBError(L("A value can't be sent as JSON.")) }
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let vars = variables.isEmpty ? "" : "  " + String(decoding: (try? JSONSerialization.data(withJSONObject: variables, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
        let (data, status) = try tap.record(log ?? "POST " + query + vars, database: Self.database, summary: { (r: (Data, Int)) in
            (200..<300).contains(r.1) ? QueryTap.Outcome(rows: nil) : QueryTap.Outcome(error: String(format: L("HTTP %d"), r.1))
        }) {
            let (d, s, _) = try BusinessCentralDriver.send(req, follow: false)
            return (d, s)
        }
        let json = try? JSONSerialization.jsonObject(with: data)
        guard (200..<300).contains(status) else {
            let message = json.map { Self.errors($0).map(\.message).joined(separator: " ") } ?? ""
            let base: String
            switch status {
            case 401: base = L("The GraphQL API did not accept the token (HTTP 401).")
            case 403: base = L("The token has no permission for this (HTTP 403).")
            case 429: base = L("The GraphQL API is limiting requests (HTTP 429): wait a moment and reload.")
            case 300..<400: base = String(format: L("The GraphQL API answered with a redirect (HTTP %d), not followed."), status)
            default: base = String(format: L("The GraphQL API answered with HTTP %d."), status)
            }
            throw DBError(message.isEmpty ? base : base + " " + message)
        }
        guard let json else { throw DBError(L("The GraphQL API answered something that is not JSON.")) }
        if Self.errors(json).contains(where: { $0.code == "THROTTLED" }) {
            throw DBError(L("The GraphQL API is limiting requests: wait a moment and reload."))
        }
        return json
    }
}

/// The filter rows of a GraphQL table as the search its list takes (`query:`), in the syntax most GraphQL APIs with
/// one share: `field:value` terms (fields in snake case), `-` for not, `<`, `>`, `<=`, `>=`, `value*` for a prefix,
/// `field:*` for "has a value", `OR` between terms; a raw row as it is typed. `id = x` and `<field>.id = x` become the
/// reads by id and by parent (`GraphQLAPI.mode`).
enum FilterGraphQL {
    static func quoted(_ v: String) -> String {
        let plain = !v.isEmpty && v.allSatisfy { !$0.isWhitespace && !"\"():\\<>*".contains($0) }
        return plain ? v : "\"" + v.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func term(_ r: FilterRule, column c: FilterColumn) throws -> String {
        let f = GraphQLAPI.snake(c.name)
        func v() throws -> String {
            if r.value.isEmpty { throw ValueProblem(message: L("Type a value.")) }
            return quoted(r.value)
        }
        switch r.op {
        case .equal: return f + ":" + (try v())
        case .notEqual: return "-" + f + ":" + (try v())
        case .less: return f + ":<" + (try v())
        case .greater: return f + ":>" + (try v())
        case .lessEq: return f + ":<=" + (try v())
        case .greaterEq: return f + ":>=" + (try v())
        case .prefix:
            guard !r.value.isEmpty, quoted(r.value) == r.value else { throw ValueProblem(message: L("A prefix must be one word.")) }
            return f + ":" + r.value + "*"
        case .inList, .notInList:
            let items = FilterSQL.list(r.value)
            if items.isEmpty { throw ValueProblem(message: L("List at least one value, separated by commas.")) }
            if r.op == .inList { return "(" + items.map { f + ":" + quoted($0) }.joined(separator: " OR ") + ")" }
            return items.map { "-" + f + ":" + quoted($0) }.joined(separator: " ")
        case .between, .notBetween:
            if r.value.isEmpty || r.value2.isEmpty { throw ValueProblem(message: L("Type both values.")) }
            let a = quoted(r.value), b = quoted(r.value2)
            return r.op == .between ? "\(f):>=\(a) \(f):<=\(b)" : "(\(f):<\(a) OR \(f):>\(b))"
        case .isNull: return "-" + f + ":*"
        case .isNotNull: return f + ":*"
        case .contains, .notContains, .like, .notLike, .ilike, .suffix, .empty, .notEmpty:
            throw ValueProblem(message: L("A GraphQL search has no such condition: use Equals, Has prefix or a comparison."))
        }
    }

    /// The search of `rules`, joined with `combine`; nil when there is none. Pure: tested.
    static func build(_ rules: [FilterRule], combine: FilterCombine, columns: [FilterColumn]) throws -> String? {
        var parts: [String] = []
        for r in rules {
            switch r.target {
            case .raw:
                let t = r.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty { throw FilterError(rule: r.id, message: L("Type a search, as the API's query argument takes it.")) }
                parts.append(t)
            case .column(let name):
                guard let c = columns.first(where: { $0.name == name }) else {
                    throw FilterError(rule: r.id, message: String(format: L("The column %@ is not in this table."), name))
                }
                do { parts.append(try term(r, column: c)) } catch let p as ValueProblem { throw FilterError(rule: r.id, message: p.message) }
            case .any:
                if r.value.isEmpty { throw FilterError(rule: r.id, message: L("Type a value.")) }
                switch r.op {
                case .contains, .equal: parts.append(quoted(r.value))
                case .notContains, .notEqual: parts.append("-" + quoted(r.value))
                default: throw FilterError(rule: r.id, message: L("A search of every column takes Contains or Equals."))
                }
            }
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: combine == .or ? " OR " : " ")
    }
}
