import FalciotBusinessCentral
import Foundation

/// A Business Central environment read as a database (MECHANICS.md, "Business Central"):
/// - each API family is a database: the standard API (`api/v2.0`), each extension's API (`api/<publisher>/<group>/<version>`,
///   found through apiRoutes) and the OData V4 web services (`ODataV4`);
/// - each company is a schema of every family;
/// - each entity set (in the web services, each published page or query) is a table, its properties the columns, its
///   key the primary key, its navigation properties the relations a row can be expanded with.
///
/// Rows are read with the query options OData has (`$select`, `$filter`, `$orderby`, `$top`, `$expand`, `$count`) and
/// page by page as the server pages them (`@odata.nextLink`, followed only to the environment's own origin), the page
/// size asked for with `Prefer: odata.maxpagesize`: never `$skip`, which Microsoft discourages. Changes are written
/// with `POST` (a new row), `PATCH` (a changed one) and `DELETE`, each checked with the row's `@odata.etag`
/// (`If-Match`); several at once go in one transactional JSON `$batch` (`Isolation: snapshot`).
///
/// Sign-in: OAuth 2.0 client credentials of a Microsoft Entra app registration (the connection's user is the client
/// id, its password the client secret), the token kept until a minute before it expires. Synchronous like every
/// driver: it runs on its session's queue, one call at a time.
final class BusinessCentralDriver: @unchecked Sendable {
    static let tenantOption = "bc.tenant"
    static let environmentOption = "bc.environment"
    /// Another root than the online service's (on-premises, a proxy), without a trailing slash.
    static let rootOption = "bc.root"
    /// Another token URL and scope than Entra's for the online service.
    static let tokenURLOption = "bc.tokenURL"
    static let scopeOption = "bc.scope"
    /// The company opened first (its name).
    static let companyOption = "bc.company"
    /// Rows asked for per page (`Prefer: odata.maxpagesize`).
    static let pageSizeOption = "bc.pageSize"
    /// "1": reads ask for the read-only replica (`Data-Access-Intent: ReadOnly`); writes never do.
    static let readReplicaOption = "bc.readReplica"
    /// Headers added to every request, one `Name: value` per line.
    static let headersOption = "bc.headers"
    /// Query parameters added to every address, one `name=value` per line (e.g. `$schemaversion=2.1`).
    static let paramsOption = "bc.params"
    static let defaultPageSize = 500
    /// Pages "load every row" follows at most.
    static let maxPages = 2000

    struct Company: Hashable, Sendable {
        var id: String
        var name: String
        var displayName: String
        /// What the sidebar's schema picker shows and a schema is called: the name (unique in an environment).
        var schema: String { name }
    }

    /// One page of rows read.
    struct Page: Sendable {
        var columns: [ColumnInfo]
        var rows: [[Cell]]
        /// Each row's `@odata.etag` (nil when the server sends none): what an edit would check.
        var etags: [String?]
        var next: URL?
        /// `@odata.count`, when it was asked for.
        var count: Int?
        var url: URL
        /// The size of the answer's body.
        var bytes = 0
        /// What the query log and the tab show for the read, when it is not a GET of `url` (a GraphQL query).
        var statement: String? = nil
    }

    /// One change to write: its method, its address under the family (`companies(<id>)/customers(<key>)`), the row's
    /// etag it is checked against and its JSON body.
    struct Write: Sendable, Equatable {
        enum Method: String, Sendable { case post = "POST", patch = "PATCH", delete = "DELETE" }
        var method: Method
        var path: String
        var etag: String?
        var body: Data?
        /// A GraphQL API's write: the mutation (`body` its variables, `path` the table).
        var graphql: String? = nil
        /// What the review list shows: `PATCH customers(…) {"name":"x"}`, or the mutation and its variables.
        var display: String {
            if let graphql { return graphql + (body.map { "\n" + String(decoding: $0, as: UTF8.self) } ?? "") }
            return method.rawValue + " " + path + (body.map { " " + String(decoding: $0, as: UTF8.self) } ?? "")
        }
    }

    struct SaveOutcome: Sendable {
        /// How many writes the server kept: all of them, or none (one request, or a transactional batch).
        var saved: Int
        var error: String?
        var failedIndex: Int?
        /// The rows the POSTs made, by write index, as the server answered them (their key among the values): what the
        /// change history keeps to find them again.
        var created: [Int: [String: Cell]] = [:]
    }

    /// Where a table's rows are, as a write needs it (kept by the tab, so building a write asks the driver nothing).
    struct Place: Sendable, Equatable {
        var family: String
        var webServices: Bool
        var scoped: Bool
        var companyID: String?
        var companyName: String?
        var table: String
        /// The key's columns and their Edm types.
        var key: [(name: String, type: String)]
        /// Every property's Edm type.
        var types: [String: String]
        /// The enum-typed properties' members, as the `$metadata` names them (`_x0020_` and all): what a write sends.
        var enums: [String: [String]] = [:]
        /// The properties the server computes: left out of a row put back by a restore.
        var readOnly: Set<String> = []

        static func == (a: Place, b: Place) -> Bool {
            a.family == b.family && a.webServices == b.webServices && a.scoped == b.scoped && a.companyID == b.companyID
                && a.companyName == b.companyName && a.table == b.table && a.key.map(\.name) == b.key.map(\.name) && a.types == b.types
                && a.enums == b.enums && a.readOnly == b.readOnly
        }

        /// The set's address under the family: `companies(<id>)/customers`, `Company('<name>')/Customer_Card`.
        var setPath: String {
            var p = ""
            if scoped {
                if webServices { p += "Company('" + BusinessCentralDriver.pathSegment(BusinessCentral.companyKey(companyName ?? "")) + "')/" }
                else { p += "companies(" + (companyID ?? "") + ")/" }
            }
            return p + BusinessCentralDriver.pathSegment(table)
        }

        /// A row's address: the set's with the key (`customers(<id>)`), or nil when a key value is missing. Pure: tested.
        func rowPath(_ values: [String: String?]) -> String? {
            var keys: [(name: String, type: String, value: String)] = []
            for k in key {
                guard let v = values[k.name] ?? nil else { return nil }
                keys.append((k.name, k.type, v))
            }
            guard !keys.isEmpty else { return nil }
            return setPath + BusinessCentralDriver.pathSegment(BusinessCentral.keySegment(keys))
        }
    }

    let tap = QueryTap()
    private let config: ConnectionConfig
    private var token: String?
    private var tokenExpiry = Date.distantPast
    private var companyList: [Company]?
    private var familyList: [BusinessCentral.Family]?
    var openAPI: OpenAPIService?
    private var catalogs: [String: CSDL] = [:]

    /// A GraphQL API (kind `.graphql`): every read goes to it, which shows the API as tables of one database.
    let graph: GraphQLAPI?

    init(config: ConnectionConfig) {
        self.config = config
        graph = config.kind == .graphql ? GraphQLAPI(config: config, tap: tap) : nil
    }

    var tenant: String { config.opt(Self.tenantOption).trimmingCharacters(in: .whitespacesAndNewlines) }
    var environment: String { config.opt(Self.environmentOption, "production").trimmingCharacters(in: .whitespacesAndNewlines) }

    /// `https://api.businesscentral.dynamics.com/v2.0/<tenant>/<environment>`, or the custom root.
    var genericOData: Bool { config.kind == .odata }
    /// An API this driver only reads (OData, GraphQL): no companies, no writes.
    var readOnlyAPI: Bool { genericOData || graph != nil }

    var root: String {
        if config.kind == .openapi { return config.serviceRoot }
        if readOnlyAPI { return config.serviceRoot }
        var custom = config.opt(Self.rootOption).trimmingCharacters(in: .whitespacesAndNewlines)
        while custom.hasSuffix("/") { custom.removeLast() }
        if !custom.isEmpty { return custom }
        return "https://api.businesscentral.dynamics.com/v2.0/" + Self.pathSegment(tenant) + "/" + Self.pathSegment(environment)
    }

    var pageSize: Int { max(1, min(20_000, Int(config.opt(Self.pageSizeOption)) ?? Self.defaultPageSize)) }
    /// The page size a table tab starts with (the connection's Rows per page) and the most its page menu offers (a
    /// GraphQL list gives at most 250 rows a request).
    var tablePageSize: Int { graph?.pageSize ?? pageSize }
    var tablePageMax: Int { graph != nil ? GraphQLAPI.maxPageSize : 20_000 }
    var readReplica: Bool { config.opt(Self.readReplicaOption) == "1" }
    var extraHeaders: [(String, String)] { Self.headerLines(config.opt(Self.headersOption)) }
    var extraParams: [(String, String)] { Self.paramLines(config.opt(Self.paramsOption)) }

    /// Headers the driver sets itself: a line naming one is left out.
    static let reservedHeaders: Set<String> = ["authorization", "host", "content-length", "content-type", "accept", "prefer",
                                               "if-match", "isolation", "data-access-intent", "cookie", "transfer-encoding"]

    /// `Name: value` lines → pairs: blank lines, lines without a colon or a name, and the headers the driver sets
    /// (`reservedHeaders`) left out. Pure: tested.
    static func headerLines(_ text: String) -> [(String, String)] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            guard let colon = line.firstIndex(of: ":") else { return nil }
            let name = line[..<colon].trimmingCharacters(in: .whitespaces)
            let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, !name.contains(where: { $0.isWhitespace }), !reservedHeaders.contains(name.lowercased()) else { return nil }
            return (name, value)
        }
    }

    /// `name=value` lines → pairs (a line without `=` is a name with an empty value). Pure: tested.
    static func paramLines(_ text: String) -> [(String, String)] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty else { return nil }
            let parts = t.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let name = parts[0].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return nil }
            return (name, parts.count > 1 ? parts[1].trimmingCharacters(in: .whitespaces) : "")
        }
    }

    /// `url` with the extra parameters its query does not have yet (a next link usually carries them already). Pure: tested.
    static func adding(_ params: [(String, String)], to url: URL) -> URL {
        guard !params.isEmpty, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let present = Set((c.queryItems ?? []).map { $0.name.lowercased() })
        let extra = params.filter { !present.contains($0.0.lowercased()) }
        guard !extra.isEmpty else { return url }
        let added = extra.map { OData.encodeQueryValue($0.0) + "=" + OData.encodeQueryValue($0.1) }.joined(separator: "&")
        let q = c.percentEncodedQuery.map { $0.isEmpty ? added : $0 + "&" + added } ?? added
        c.percentEncodedQuery = q
        return c.url ?? url
    }

    // MARK: connection

    func connect() throws {
        if config.kind == .openapi { guard openAPI != nil else { throw DBError("OpenAPI") }; return }
        token = nil
        companyList = nil
        familyList = nil
        catalogs = [:]
        if let graph { try graph.connect(); return }
        if genericOData {
            _ = try config.checkedServiceURL()
            _ = try catalog(.standard("odata"))
            return
        }
        guard !tenant.isEmpty || !config.opt(Self.rootOption).isEmpty else {
            throw DBError(L("Type the tenant (its id or domain) of the Business Central environment."))
        }
        guard let r = URL(string: root), Self.secure(r) else { throw DBError(L("The Business Central root must be an https address.")) }
        _ = try accessToken()
        _ = try companies()
    }

    func close() {
        token = nil
        tokenExpiry = .distantPast
    }

    /// The token URL: Entra's for the tenant, or the custom one.
    var tokenURL: String {
        let custom = config.opt(Self.tokenURLOption).trimmingCharacters(in: .whitespacesAndNewlines)
        return custom.isEmpty ? "https://login.microsoftonline.com/" + Self.pathSegment(tenant) + "/oauth2/v2.0/token" : custom
    }

    private func accessToken() throws -> String {
        if let token, Date() < tokenExpiry { return token }
        let clientID = config.user.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clientID.isEmpty, !config.password.isEmpty else {
            throw DBError(L("Business Central signs in with an app registration: type its client id and client secret."))
        }
        guard let url = URL(string: tokenURL), Self.secure(url) else {
            throw DBError(L("The token URL must be an https address."))
        }
        let scope = config.opt(Self.scopeOption, "https://api.businesscentral.dynamics.com/.default")
        var req = URLRequest(url: url, timeoutInterval: 60)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = Data(Self.form([("grant_type", "client_credentials"), ("client_id", clientID),
                                       ("client_secret", config.password), ("scope", scope)]).utf8)
        let started = Date()
        let (data, status, _) = try Self.send(req, follow: false)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard (200..<300).contains(status), let t = json?["access_token"] as? String, !t.isEmpty else {
            // Entra's own description, which names the problem (a wrong secret, an unknown client); never the body
            // as a whole, which could echo what was sent.
            let why = (json?["error_description"] as? String).map { $0.components(separatedBy: "\r\n").first ?? $0 }
                ?? (json?["error"] as? String) ?? String(format: L("HTTP %d"), status)
            tap.note("POST " + Self.redactedPath(url), database: "", started: started, error: why)
            throw DBError(String(format: L("Microsoft Entra did not give a token: %@"), why))
        }
        tap.note("POST " + Self.redactedPath(url), database: "", started: started)
        token = t
        let seconds = (json?["expires_in"] as? NSNumber)?.doubleValue ?? Double(json?["expires_in"] as? String ?? "") ?? 3600
        tokenExpiry = Date().addingTimeInterval(max(60, seconds - 60))
        return t
    }

    // MARK: catalog

    /// The environment's companies (`GET {root}/api/v2.0/companies`), every page.
    func companies() throws -> [Company] {
        if openAPI != nil { return [] }
        if readOnlyAPI { return [] }
        if let companyList { return companyList }
        let rows = try readAll(URL(string: root + "/api/v2.0/companies"), database: "api/v2.0")
        let list = rows.compactMap { r -> Company? in
            guard let id = r["id"] as? String else { return nil }
            let name = r["name"] as? String ?? id
            return Company(id: id, name: name, displayName: (r["displayName"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? name)
        }
        companyList = list
        return list
    }

    func company(named schema: String?) throws -> Company? {
        let list = try companies()
        return list.first { $0.schema == schema } ?? list.first
    }

    /// The API families: the standard API's versions and the extensions' APIs that apiRoutes lists (read with the first
    /// company; when it can't be read, the standard API alone), then the web services.
    func families() throws -> [BusinessCentral.Family] {
        if openAPI != nil { return [.standard("openapi")] }
        if graph != nil { return [.standard(GraphQLAPI.database)] }
        if genericOData { return [.standard("odata")] }
        if let familyList { return familyList }
        var routes: [String]? = nil
        if let first = try companies().first,
           let url = URL(string: root + "/api/microsoft/runtime/beta/companies(" + first.id + ")/apiRoutes") {
            routes = (try? readAll(url, database: "api/microsoft/runtime/beta"))?.compactMap { r -> String? in
                if let route = r["route"] as? String, !route.isEmpty { return route }
                let parts = [r["publisher"], r["group"], r["version"]].compactMap { $0 as? String }.filter { !$0.isEmpty }
                return parts.count == 3 ? parts.joined(separator: "/") : nil
            }
        }
        let list = BusinessCentral.families(routes: routes)
        familyList = list
        return list
    }

    func family(_ database: String) -> BusinessCentral.Family {
        if database == BusinessCentral.Family.webServices.path { return .webServices }
        let route = database.hasPrefix("api/") ? String(database.dropFirst(4)) : database
        return route.contains("/") ? .custom(route) : .standard(route.isEmpty ? "v2.0" : route)
    }

    /// The family's `$metadata`, read once per connection.
    func catalog(_ family: BusinessCentral.Family) throws -> CSDL {
        if let c = catalogs[family.path] { return c }
        guard let url = URL(string: (genericOData ? root : root + "/" + family.path) + "/$metadata") else { throw DBError(L("Invalid Business Central address")) }
        let (data, status) = try get(url, accept: "application/xml", database: family.path)
        guard (200..<300).contains(status) else { throw DBError(Self.problem(status: status, body: data)) }
        guard let c = CSDL.parse(data) else { throw DBError(L("The $metadata document could not be read.")) }
        catalogs[family.path] = c
        return c
    }

    /// The tables of a family: its targets (the APIs' entity sets, the web services' pages and queries), by name.
    func tables(_ database: String) throws -> [TableRef] {
        if let openAPI { return openAPI.tables }
        if let graph { return try graph.tables() }
        let f = family(database)
        return try catalog(f).targets(webServices: f.isWebServices).map { TableRef(schema: nil, name: $0.name, kind: .table) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    struct Entity: @unchecked Sendable {
        var target: CSDL.Target
        var type: CSDL.EntityType
        var catalog: CSDL
    }

    func entity(_ database: String, _ name: String) throws -> Entity {
        let f = family(database)
        let c = try catalog(f)
        guard let target = c.targets(webServices: f.isWebServices).first(where: { $0.name == name }),
              let type = c.entityType(target.type) else {
            throw DBError(String(format: L("%@ is not in the $metadata of %@."), name, database))
        }
        return Entity(target: target, type: type, catalog: c)
    }

    /// The columns of a table: its properties, the key marked; the navigation properties are not columns.
    func columns(_ database: String, _ name: String) throws -> [ColumnDef] {
        if let openAPI { return try openAPI.columns(name) }
        if let graph { return try graph.columns(name) }
        let e = try entity(database, name)
        return e.type.properties.map { p in
            ColumnDef(name: p.name, type: Self.typeLabel(p.type), nullable: !e.type.key.contains(p.name),
                      isPrimaryKey: e.type.key.contains(p.name), extra: p.computed ? L("read only") : "")
        }
    }

    /// The members of the enum-typed columns of a table, by column, as the grid shows and offers them (decoded:
    /// `_x0020_` is a space).
    func enumLabels(_ database: String, _ name: String) throws -> [String: [String]] {
        try enumMembers(database, name).mapValues { $0.map(Self.decodeName) }
    }

    /// The same members as the `$metadata` names them: what a filter or a write must send.
    /// What Global SQL completes in a block on this API: its tables with their columns, a boolean's and an enum's values
    /// (the members as the `$metadata` names them, which is what a `$filter` sends), and each table's relations.
    func schemaCatalog(_ database: String) throws -> SchemaCatalog {
        if let openAPI { return openAPI.catalog }
        if let graph { return try graph.schemaCatalog() }
        let f = family(database)
        let c = try catalog(f)
        var cat = SchemaCatalog()
        for t in c.targets(webServices: f.isWebServices) {
            guard let type = c.entityType(t.type) else { continue }
            cat.appendTable(SchemaCatalog.Table(schema: nil, name: t.name, isView: false, columns: type.properties.map(\.name)))
            let enums = Self.enumMembers(Entity(target: t, type: type, catalog: c))
            for p in type.properties {
                let key = SchemaCatalog.valuesKey(nil, t.name, p.name)
                if p.type == "Edm.Boolean" { cat.values[key] = .init(boolean: true) } else if let m = enums[p.name] { cat.values[key] = .init(labels: m) }
            }
            if !type.navigation.isEmpty { cat.relations[t.name.lowercased()] = type.navigation.map(\.name) }
        }
        cat.tables.sort { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        return cat
    }

    func enumMembers(_ database: String, _ name: String) throws -> [String: [String]] {
        if openAPI != nil { return [:] }
        if let graph { return try graph.enumMembers(name) }
        return Self.enumMembers(try entity(database, name))
    }

    static func enumMembers(_ e: Entity) -> [String: [String]] {
        var out: [String: [String]] = [:]
        for p in e.type.properties {
            if let m = e.catalog.enumTypes[CSDL.elementType(p.type)], !m.isEmpty { out[p.name] = m }
        }
        return out
    }

    /// An enum member's name as people read it: Business Central writes the characters a name may not hold as
    /// `_xHHHH_` (`_x0020_` a space, `_x0027_` an apostrophe), as XML names do. Pure: tested.
    static func decodeName(_ s: String) -> String {
        guard s.contains("_x") else { return s }
        var out = ""
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "_", let r = escape(in: s, at: i) {
                out.unicodeScalars.append(r.scalar)
                i = r.end
            } else {
                out.append(s[i])
                i = s.index(after: i)
            }
        }
        return out
    }

    /// `_xHHHH_` or `_xHHHHHHHH_` at `i`: the character and where the escape ends.
    private static func escape(in s: String, at i: String.Index) -> (scalar: Unicode.Scalar, end: String.Index)? {
        let rest = s[i...]
        guard rest.hasPrefix("_x") else { return nil }
        for n in [4, 8] {
            guard let hexEnd = rest.index(rest.startIndex, offsetBy: 2 + n, limitedBy: rest.endIndex), hexEnd < rest.endIndex,
                  rest[hexEnd] == "_" else { continue }
            let hex = rest[rest.index(rest.startIndex, offsetBy: 2)..<hexEnd]
            guard hex.allSatisfy(\.isHexDigit), let v = UInt32(hex, radix: 16), let u = Unicode.Scalar(v) else { continue }
            return (u, rest.index(after: hexEnd))
        }
        return nil
    }

    /// A value typed in the grid or a filter as the enum member to send: the member it reads as (from the
    /// `$metadata`'s list), or, when none does, the text encoded the same way. Pure: tested.
    static func encodeName(_ s: String, members: [String]) -> String {
        if members.contains(s) { return s }
        if let m = members.first(where: { decodeName($0) == s }) { return m }
        var out = ""
        for (n, u) in s.unicodeScalars.enumerated() {
            let ok = u == "_" || (u.properties.isAlphabetic || (n > 0 && u.properties.numericType != nil)) && u.isASCII
            if ok && !(u == "_" && escape(in: String(s.unicodeScalars.dropFirst(n)), at: String(s.unicodeScalars.dropFirst(n)).startIndex) != nil) {
                out.unicodeScalars.append(u)
            } else {
                out += u.value > 0xFFFF ? String(format: "_x%08X_", u.value) : String(format: "_x%04X_", u.value)
            }
        }
        return out
    }

    /// `Edm.String` → `String`; an enum keeps its own name; a collection is `[Type]`.
    static func typeLabel(_ type: String) -> String {
        let t = CSDL.elementType(type)
        let short = t.hasPrefix("Edm.") ? String(t.dropFirst(4)) : (t.split(separator: ".").last.map(String.init) ?? t)
        return type.hasPrefix("Collection(") ? "[" + short + "]" : short
    }

    /// A column's type label (`typeLabel`) as Global SQL's type class. Pure: tested.
    static func typeClass(_ label: String) -> SQLTypeClass {
        switch label {
        case "Int16", "Int32", "Int64", "Byte", "SByte", "Int", "UnsignedInt64", "Long", "BigInt": return .integer
        case "Decimal", "BigDecimal", "Money": return .decimal
        case "Double", "Single", "Float": return .float
        case "Boolean": return .boolean
        case "Date": return .date
        case "DateTimeOffset", "DateTime": return .timestamp
        case "TimeOfDay": return .time
        case "Guid": return .uuid
        case "String": return .text
        case "JSON": return .json
        default: return label.hasPrefix("[") ? .json : .text
        }
    }

    // MARK: reading

    /// The address of a table's rows in a company: `{root}/<family>/companies(<id>)/<set>` in the APIs (but the
    /// `companies` set itself), `{root}/ODataV4/Company('<name>')/<page>` in the web services.
    func url(_ database: String, company: Company?, table: String, query: OData.Query) throws -> URL {
        if let graph { return try graph.url(table, query: query) }
        let f = family(database)
        let e = try entity(database, table)
        var path = genericOData ? root + "/" : root + "/" + f.path + "/"
        if !genericOData && e.target.scoped {
            guard let company else { throw DBError(L("Choose a company first.")) }
            path += f.isWebServices ? "Company('" + Self.pathSegment(BusinessCentral.companyKey(company.name)) + "')/"
                                    : "companies(" + company.id + ")/"
        }
        path += Self.pathSegment(table)
        let q = query.queryString
        guard let url = URL(string: q.isEmpty ? path : path + "?" + q) else { throw DBError(L("Invalid Business Central address")) }
        return url
    }

    /// The first page of a read.
    func read(_ database: String, company: Company?, table: String, query: OData.Query) throws -> Page {
        if let openAPI {
            let first = try openAPI.url(table, values: [:], size: pageSize)
            return try openAPI.fetch(table, url: first, first: first)
        }
        let u = try url(database, company: company, table: table, query: query)
        let e = try entity(database, table)
        return try page(u, first: u, entity: e, database: database)
    }

    /// The page a next link names, after the checks of `OData.nextPage` (same origin as `first`, no credentials, not
    /// read before, at most `maxPages`).
    func next(_ link: URL, previous: URL, first: URL, seen: Set<URL>, database: String, table: String) throws -> Page {
        if let openAPI { return try openAPI.fetch(table, url: link, first: first, seen: seen) }
        let checked: URL?
        do {
            checked = try OData.nextPage(link: link.absoluteString, replyURL: previous, first: first, seen: seen, maxPages: Self.maxPages)
        } catch OData.PagingError.tooManyPages {
            throw DBError(String(format: L("Stopped after %d pages."), Self.maxPages))
        } catch {
            throw DBError(L("Business Central's paging gave a link that is not valid, repeated or on another server."))
        }
        guard let checked else { throw DBError(L("No more pages.")) }
        return try page(checked, first: first, entity: try entity(database, table), database: database)
    }

    private func page(_ u: URL, first: URL, entity e: Entity, database: String, size: Int? = nil) throws -> Page {
        let (data, status) = try get(u, accept: "application/json", database: database, paged: size ?? pageSize)
        guard (200..<300).contains(status) else { throw DBError(Self.problem(status: status, body: data)) }
        guard let p = OData.page(data) else { throw DBError(L("Business Central answered something that is not a list of rows.")) }
        var next: URL?
        if let link = p.nextLink, !link.isEmpty {
            next = URL(string: link, relativeTo: u)?.absoluteURL
            // Refused here already, so a page never offers a link that would not be followed.
            if let n = next, OData.Origin(n) != OData.Origin(first) {
                throw DBError(L("Business Central's next page is on another server: not followed."))
            }
        }
        let (columns, rows, etags) = Self.table(p.rows, entity: e)
        return Page(columns: columns, rows: rows, etags: etags, next: next, count: p.count, url: u, bytes: data.count)
    }

    /// A page of a table tab: the first page's address, or a next link one of its pages gave (already checked to be on
    /// the same origin as `first`), asking for `size` rows.
    func fetch(_ u: URL, first: URL, database: String, table: String, size: Int) throws -> Page {
        if let openAPI { return try openAPI.fetch(table, url: u, first: first) }
        if let graph { return try graph.fetch(u, size: size) }
        guard OData.Origin(u) == OData.Origin(first) else { throw DBError(L("Business Central's next page is on another server: not followed.")) }
        let e = try entity(database, table)
        return try page(u, first: first, entity: e, database: database, size: size)
    }

    /// How many rows of a table a filter finds (`$count`, no row read).
    func count(_ database: String, company: Company?, table: String, filter: String?) throws -> Int {
        if let graph { return try graph.count(table) }
        let u = try url(database, company: company, table: table, query: OData.Query(filter: filter, top: 0, count: true))
        let (data, status) = try get(u, accept: "application/json", database: database)
        guard (200..<300).contains(status) else { throw DBError(Self.problem(status: status, body: data)) }
        guard let n = OData.page(data)?.count else { throw DBError(L("Business Central did not give the number of rows.")) }
        return n
    }

    /// Where a table's rows are in a company, for writes (`Place`).
    func place(_ database: String, company: Company?, table: String) throws -> Place {
        if graph != nil {
            return Place(family: database, webServices: false, scoped: false, companyID: nil, companyName: nil, table: table,
                         key: [("id", "Edm.String")], types: [:])
        }
        let f = family(database)
        let e = try entity(database, table)
        let types = Dictionary(e.type.properties.map { ($0.name, $0.type) }, uniquingKeysWith: { a, _ in a })
        return Place(family: f.path, webServices: f.isWebServices, scoped: !genericOData && e.target.scoped, companyID: company?.id,
                     companyName: company?.name, table: table, key: e.type.key.map { ($0, types[$0] ?? "Edm.String") }, types: types,
                     enums: Self.enumMembers(e), readOnly: Set(e.type.properties.filter(\.computed).map(\.name)))
    }

    /// One row as it is now, read by its key (`place.rowPath`), with its etag; nil when there is no such row (404).
    /// The values are the grid's (enum members decoded), by property.
    func row(_ database: String, place: Place, key: [String: String?]) throws -> (values: [String: Cell], etag: String?)? {
        guard let path = place.rowPath(key), let u = URL(string: root + "/" + family(database).path + "/" + path) else {
            throw DBError(L("Invalid Business Central address"))
        }
        let (data, status) = try get(u, accept: "application/json", database: database)
        if status == 404 { return nil }
        guard (200..<300).contains(status) else { throw DBError(Self.problem(status: status, body: data)) }
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw DBError(L("Business Central answered something that is not a list of rows."))
        }
        let (cols, rows, etags) = Self.table([o], entity: try entity(database, place.table))
        var values: [String: Cell] = [:]
        for (i, c) in cols.enumerated() where i < (rows.first?.count ?? 0) { values[c.name] = rows[0][i] }
        return (values, etags.first ?? nil)
    }

    /// The top-level values of a created row's JSON, as cells (its key among them).
    static func createdValues(_ data: Data) -> [String: Cell]? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        var out: [String: Cell] = [:]
        for (k, v) in o where !k.contains("@") && !(v is [Any]) && !(v is [String: Any]) { out[k] = cell(v) }
        return out
    }

    /// A Global SQL block on this connection: `GET <table>?<query options>` (the `GET` may be left out), read in the
    /// company, following the server's pages until there is no next link or more than `maxRows` rows (the caller
    /// refuses that). Only reads: any other method is refused before a request. `uses`: other blocks' values, each
    /// `field in (block.column)` written as the field's type wants them.
    func block(_ text: String, uses: [GlobalSQLLinks.Use] = [], database: String, company: Company?, maxRows: Int,
               cancelled: () -> Bool) throws -> ([ColumnInfo], [[Cell]]) {
        if let openAPI { return try openAPI.block(text, maxRows: maxRows, cancelled: cancelled) }
        if let graph { return try graph.block(text, maxRows: maxRows) }
        // The values go in after the query is encoded, encoded whole: an & or a % in one stays part of it.
        let marks = uses.map { _ in "v" + UUID().uuidString.replacingOccurrences(of: "-", with: "") }
        var (table, query) = try Self.blockRequest(GlobalSQLLinks.fill(text, uses) { i, _ in marks[i] })
        let e = try entity(database, table)
        if !uses.isEmpty {
            let columns = try columns(database, table).map { FilterColumn(name: $0.name, type: $0.type) }
            for (mark, use) in zip(marks, uses) {
                let filter = try GlobalSQLLinks.odata(use, columns: columns, enums: Self.enumMembers(e))
                query = query.replacingOccurrences(of: mark, with: GlobalSQLLinks.urlEncoded(filter))
            }
            try GlobalSQLLinks.checkSize(query.utf8.count, uses, .odata)
        }
        let base = try url(database, company: company, table: table, query: OData.Query())
        guard let first = URL(string: base.absoluteString + (query.isEmpty ? "" : "?" + query)) else {
            throw DBError(L("Invalid Business Central address"))
        }
        var columns: [ColumnInfo] = []
        var rows: [[Cell]] = []
        var page = try self.page(first, first: first, entity: e, database: database)
        var seen: Set<URL> = [first]
        while true {
            Self.appendPage(&columns, &rows, page.columns, page.rows)
            guard rows.count <= maxRows, let link = page.next, !cancelled() else { break }
            let next: URL?
            do {
                next = try OData.nextPage(link: link.absoluteString, replyURL: page.url, first: first, seen: seen, maxPages: Self.maxPages)
            } catch {
                throw DBError(L("Business Central's paging gave a link that is not valid, repeated or on another server."))
            }
            guard let n = next else { break }
            seen.insert(n)
            page = try self.page(n, first: first, entity: e, database: database)
        }
        if cancelled() { throw CancellationError() }
        return (columns, rows)
    }

    /// `GET customers?$filter=…` → the table and its query, percent-encoded as a URL query (what is already encoded
    /// stays so). Pure: tested.
    static func blockRequest(_ text: String) throws -> (table: String, query: String) {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.uppercased() == "GET" { t = "" }
        if let space = t.firstIndex(where: \.isWhitespace) {
            let method = t[..<space].uppercased()
            if method == "GET" {
                t = t[space...].trimmingCharacters(in: .whitespacesAndNewlines)
            } else if ["POST", "PATCH", "PUT", "DELETE", "MERGE"].contains(method) {
                throw DBError(L("Only GET reads can run on Business Central here."))
            }
        }
        while t.hasPrefix("/") { t.removeFirst() }
        let parts = t.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)
        let table = parts.first.map { String($0).trimmingCharacters(in: .whitespaces) } ?? ""
        guard !table.isEmpty, !table.contains("/"), !table.contains(where: \.isWhitespace) else {
            throw DBError(L("Write the block as GET and a table, e.g. GET customers?$filter=balance gt 0"))
        }
        var query = parts.count > 1 ? String(parts[1]) : ""
        query = query.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespaces)
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "+#")
        let encoded = (query.removingPercentEncoding ?? query).addingPercentEncoding(withAllowedCharacters: allowed) ?? query
        return (table, encoded)
    }

    /// The rows so far with a page under them; a page with another key widens the grid. Pure: tested (through
    /// `ODataTableModel.merged`).
    static func merged(_ columns: [ColumnInfo], _ rows: [[Cell]], _ pageColumns: [ColumnInfo], _ pageRows: [[Cell]]) -> ([ColumnInfo], [[Cell]]) {
        var result = columns, data = rows
        appendPage(&result, &data, pageColumns, pageRows)
        return (result, data)
    }

    /// Keep the accumulated buffer across pages. Only a genuinely new column touches previous rows.
    static func appendPage(_ columns: inout [ColumnInfo], _ rows: inout [[Cell]], _ pageColumns: [ColumnInfo], _ pageRows: [[Cell]]) {
        if columns.elementsEqual(pageColumns, by: { $0.name == $1.name }) {
            rows.append(contentsOf: pageRows)
            return
        }
        let names = Set(columns.map(\.name))
        let added = pageColumns.filter { !names.contains($0.name) }
        if !added.isEmpty {
            columns.append(contentsOf: added)
            let padding = [Cell](repeating: nil, count: added.count)
            for i in rows.indices { rows[i].append(contentsOf: padding) }
        }
        let index = Dictionary(pageColumns.enumerated().map { ($1.name, $0) }, uniquingKeysWith: { a, _ in a })
        let offsets = columns.map { index[$0.name] }
        for row in pageRows {
            rows.append(offsets.map { offset in offset.flatMap { $0 < row.count ? row[$0] : nil } })
        }
    }

    /// Rows of JSON objects as a grid: the entity's properties in their order (those the rows have, or all of them
    /// when there is no row), then any other key the rows bring (an expanded relation), annotations (`@odata.…`) left
    /// out.
    static func table(_ objects: [[String: Any]], entity e: Entity) -> ([ColumnInfo], [[Cell]], [String?]) {
        var names: [String] = []
        var seen = Set<String>()
        let present = Set(objects.flatMap(\.keys))
        for p in e.type.properties where present.contains(p.name) || objects.isEmpty { names.append(p.name); seen.insert(p.name) }
        var extra: [String] = []
        for o in objects { for k in o.keys where !seen.contains(k) && !k.contains("@") { extra.append(k); seen.insert(k) } }
        names += extra.sorted()
        let types = Dictionary(e.type.properties.map { ($0.name, typeLabel($0.type)) }, uniquingKeysWith: { a, _ in a })
        let columns = names.map { ColumnInfo(name: $0, typeName: types[$0] ?? "JSON") }
        let enumColumns = Set(enumMembers(e).keys)
        let rows = objects.map { o in names.map { n in enumColumns.contains(n) ? cell(o[n]).map(decodeName) : cell(o[n]) } }
        let etags = objects.map { $0["@odata.etag"] as? String }
        return (columns, rows, etags)
    }

    /// A JSON value as a cell: null as NULL, text as it is, numbers and booleans as JSON writes them, objects and
    /// arrays (an expanded relation) as compact JSON.
    static func cell(_ v: Any?) -> Cell {
        guard let v, !(v is NSNull) else { return nil }
        if let s = v as? String { return s }
        if let n = v as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return n.boolValue ? "true" : "false" }
            if n is NSDecimalNumber || !CFNumberIsFloatType(n) { return n.stringValue }
            return number(n.doubleValue)
        }
        guard JSONSerialization.isValidJSONObject(v),
              let d = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .withoutEscapingSlashes]) else { return String(describing: v) }
        return String(decoding: d, as: UTF8.self)
    }

    /// A JSON number read as a double, as it was written: the shortest text that reads back as the same double
    /// (`75.6`, not `75.59999999999999`), whole numbers without `.0`, no exponent. Pure: tested.
    static func number(_ d: Double) -> String {
        guard d.isFinite else { return String(d) }
        if d == d.rounded(), abs(d) < 1e15 { return String(Int64(d)) }
        let s = "\(d)"
        guard s.contains("e") || s.contains("E") else { return s }
        return NSDecimalNumber(string: s, locale: Locale(identifier: "en_US_POSIX")).stringValue
    }

    /// Every row of a list, following its next links (catalog reads: companies, routes).
    private func readAll(_ start: URL?, database: String) throws -> [[String: Any]] {
        guard let first = start else { throw DBError(L("Invalid Business Central address")) }
        var url = first
        var seen: Set<URL> = []
        var rows: [[String: Any]] = []
        while true {
            seen.insert(url)
            let (data, status) = try get(url, accept: "application/json", database: database)
            guard (200..<300).contains(status) else { throw DBError(Self.problem(status: status, body: data)) }
            guard let p = OData.page(data) else { throw DBError(L("Business Central answered something that is not a list of rows.")) }
            rows += p.rows
            do {
                guard let next = try OData.nextPage(link: p.nextLink, replyURL: url, first: first, seen: seen, maxPages: 100) else { return rows }
                url = next
            } catch {
                throw DBError(L("Business Central's paging gave a link that is not valid, repeated or on another server."))
            }
        }
    }

    // MARK: relations

    /// The table's foreign keys as the `$metadata` gives them: a single-valued navigation property whose
    /// `ReferentialConstraint` names the property that holds the target's key (or, without one, a `<navigation>Id`
    /// property and a target with a one-column key, as the standard API names them), to the first entity set of the
    /// target's type. Outgoing: this table's navigation properties; incoming: the other tables' that point at this
    /// table's type.
    func foreignKeys(_ database: String, _ table: String) throws -> TableForeignKeys {
        if openAPI != nil { return TableForeignKeys() }
        if let graph { return try graph.foreignKeys(table) }
        let f = family(database)
        let c = try catalog(f)
        let targets = c.targets(webServices: f.isWebServices)
        guard let me = targets.first(where: { $0.name == table }), let myType = c.entityType(me.type) else { return TableForeignKeys() }
        var setOf: [String: String] = [:]
        for t in targets where setOf[t.type] == nil { setOf[t.type] = t.name }
        var out = TableForeignKeys()
        for n in myType.navigation {
            guard let l = Self.link(myType, n, catalog: c), let ref = setOf[CSDL.elementType(n.type)] else { continue }
            out.outgoing.append(ForeignKey(name: n.name, table: TableRef(schema: nil, name: table, kind: .table), columns: l.columns,
                                           refTable: TableRef(schema: nil, name: ref, kind: .table), refColumns: l.refColumns))
        }
        for t in targets {
            guard let type = c.entityType(t.type) else { continue }
            for n in type.navigation where CSDL.elementType(n.type) == myType.qualifiedName {
                guard let l = Self.link(type, n, catalog: c) else { continue }
                out.incoming.append(ForeignKey(name: n.name, table: TableRef(schema: nil, name: t.name, kind: .table), columns: l.columns,
                                               refTable: TableRef(schema: nil, name: table, kind: .table), refColumns: l.refColumns))
            }
        }
        return out
    }

    /// The columns of `type` that hold navigation `n`'s target key, and that key's columns; nil when the `$metadata`
    /// does not say (and the names do not either). Pure: tested.
    static func link(_ type: CSDL.EntityType, _ n: CSDL.Navigation, catalog c: CSDL) -> (columns: [String], refColumns: [String])? {
        guard n.isSingle, let target = c.entityType(n.type) else { return nil }
        let names = Set(type.properties.map(\.name))
        if !n.constraints.isEmpty {
            guard n.constraints.allSatisfy({ names.contains($0.property) }) else { return nil }
            return (n.constraints.map(\.property), n.constraints.map(\.referencedProperty))
        }
        guard target.key.count == 1, names.contains(n.name + "Id") else { return nil }
        return ([n.name + "Id"], target.key)
    }

    // MARK: writing

    /// A cell as the JSON value of a property of Edm type `type`: null, a number, a boolean, an object or array for a
    /// complex or collection type, text otherwise. A value that is not of its type stays text: the server says what is
    /// wrong with it. Pure: tested.
    static func jsonValue(_ cell: Cell, type: String) -> Any {
        guard let v = cell else { return NSNull() }
        let t = CSDL.elementType(type)
        if type.hasPrefix("Collection(") || !(t.hasPrefix("Edm.") || t.contains(".")) {
            if let d = v.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed]) { return o }
            return v
        }
        switch t {
        case "Edm.Boolean":
            switch v.trimmingCharacters(in: .whitespaces).lowercased() {
            case "true", "1": return true
            case "false", "0": return false
            default: return v
            }
        case "Edm.Int16", "Edm.Int32", "Edm.Int64", "Edm.Byte", "Edm.SByte":
            return Int64(v.trimmingCharacters(in: .whitespaces)).map { NSNumber(value: $0) as Any } ?? v
        case "Edm.Decimal", "Edm.Double", "Edm.Single":
            let s = v.trimmingCharacters(in: .whitespaces)
            guard !s.isEmpty, s.allSatisfy({ $0.isNumber || "+-.eE".contains($0) }) else { return v }
            let n = NSDecimalNumber(string: s, locale: Locale(identifier: "en_US_POSIX"))
            return n == NSDecimalNumber.notANumber ? v : n
        default:
            return v
        }
    }

    /// The JSON body of a write: `fields` in their order. Pure: tested.
    static func body(_ fields: [(name: String, value: Cell)], types: [String: String], enums: [String: [String]] = [:]) -> Data {
        var parts: [String] = []
        for f in fields {
            let cell = enums[f.name].map { m in f.value.map { encodeName($0, members: m) } } ?? f.value
            let v = jsonValue(cell, type: types[f.name] ?? "Edm.String")
            let name = (try? JSONSerialization.data(withJSONObject: f.name, options: [.fragmentsAllowed])).map { String(decoding: $0, as: UTF8.self) } ?? "\"\""
            let value = (try? JSONSerialization.data(withJSONObject: v, options: [.fragmentsAllowed, .withoutEscapingSlashes]))
                .map { String(decoding: $0, as: UTF8.self) } ?? "null"
            parts.append(name + ":" + value)
        }
        return Data(("{" + parts.joined(separator: ",") + "}").utf8)
    }

    /// Writes `writes` in a family: one on its own, several in one transactional `$batch` (`Isolation: snapshot`: if
    /// one fails, none is kept). Never with `Data-Access-Intent: ReadOnly`.
    func save(_ writes: [Write], database: String) -> SaveOutcome {
        if config.kind == .openapi { return SaveOutcome(saved: 0, error: L("Read-only connection")) }
        if let graph { return writes.isEmpty ? SaveOutcome(saved: 0) : graph.save(writes) }
        if readOnlyAPI { return SaveOutcome(saved: 0, error: L("Read-only connection")) }
        guard !writes.isEmpty else { return SaveOutcome(saved: 0) }
        let base = root + "/" + family(database).path + "/"
        do {
            if writes.count == 1 {
                let w = writes[0]
                guard let u = URL(string: base + w.path) else { throw DBError(L("Invalid Business Central address")) }
                var req = try request(u, method: w.method.rawValue, accept: "application/json")
                if w.method != .post { req.setValue(w.etag ?? "*", forHTTPHeaderField: "If-Match") }
                if let b = w.body { req.httpBody = b; req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
                let (data, status) = try tap.record(w.method.rawValue + " " + w.path, database: database, summary: { (r: (Data, Int)) in
                    (200..<300).contains(r.1) ? QueryTap.Outcome(rows: 1) : QueryTap.Outcome(error: String(format: L("HTTP %d"), r.1))
                }) {
                    let (d, st, _) = try Self.send(req, follow: false)
                    return (d, st)
                }
                guard (200..<300).contains(status) else { return SaveOutcome(saved: 0, error: Self.writeProblem(status: status, body: data), failedIndex: 0) }
                var out = SaveOutcome(saved: 1)
                if w.method == .post, let v = Self.createdValues(data) { out.created[0] = v }
                return out
            }
            guard let u = URL(string: base + "$batch") else { throw DBError(L("Invalid Business Central address")) }
            var req = try request(u, method: "POST", accept: "application/json")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("snapshot", forHTTPHeaderField: "Isolation")
            req.httpBody = Self.batchBody(writes)
            let (data, status) = try tap.record("POST $batch (" + String(writes.count) + ")", database: database, summary: { (r: (Data, Int)) in
                (200..<300).contains(r.1) ? QueryTap.Outcome(rows: writes.count) : QueryTap.Outcome(error: String(format: L("HTTP %d"), r.1))
            }) {
                let (d, st, _) = try Self.send(req, follow: false)
                return (d, st)
            }
            guard (200..<300).contains(status) else { return SaveOutcome(saved: 0, error: Self.problem(status: status, body: data), failedIndex: nil) }
            if let f = Self.batchFailure(data, count: writes.count) {
                return SaveOutcome(saved: 0, error: Self.writeProblem(status: f.status, body: f.body) + " " + L("Nothing in the batch was kept."), failedIndex: f.index)
            }
            var out = SaveOutcome(saved: writes.count)
            out.created = Self.batchCreated(data, writes: writes)
            return out
        } catch {
            return SaveOutcome(saved: 0, error: error.localizedDescription, failedIndex: nil)
        }
    }

    /// The JSON `$batch` body: one request per write, its id its position from 1. Pure: tested.
    static func batchBody(_ writes: [Write]) -> Data {
        let requests: [[String: Any]] = writes.enumerated().map { i, w in
            var headers: [String: String] = [:]
            if w.method != .post { headers["If-Match"] = w.etag ?? "*" }
            var r: [String: Any] = ["id": String(i + 1), "method": w.method.rawValue, "url": w.path]
            if let b = w.body, let o = try? JSONSerialization.jsonObject(with: b) {
                headers["Content-Type"] = "application/json"
                r["body"] = o
            }
            r["headers"] = headers
            return r
        }
        return (try? JSONSerialization.data(withJSONObject: ["requests": requests], options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data()
    }

    /// The first inner request of a `$batch` answer that failed: its position (by its id), status and body; nil when
    /// every one succeeded. An answer that cannot be read counts as a failure of the whole. Pure: tested.
    /// The rows a kept batch's POSTs made, by write index. Pure: tested.
    static func batchCreated(_ data: Data, writes: [Write]) -> [Int: [String: Cell]] {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let rs = o["responses"] as? [[String: Any]] else { return [:] }
        var out: [Int: [String: Cell]] = [:]
        for r in rs {
            guard let i = (r["id"] as? String).flatMap(Int.init).map({ $0 - 1 }), i >= 0, i < writes.count, writes[i].method == .post,
                  let b = r["body"], JSONSerialization.isValidJSONObject(b),
                  let d = try? JSONSerialization.data(withJSONObject: b), let v = createdValues(d) else { continue }
            out[i] = v
        }
        return out
    }

    static func batchFailure(_ data: Data, count: Int) -> (index: Int?, status: Int, body: Data)? {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let rs = o["responses"] as? [[String: Any]] else {
            return (nil, 0, data)
        }
        var ok = 0
        for r in rs {
            let status = (r["status"] as? NSNumber)?.intValue ?? 0
            if (200..<300).contains(status) { ok += 1; continue }
            let index = (r["id"] as? String).flatMap(Int.init).map { $0 - 1 }
            let body = r["body"].flatMap { try? JSONSerialization.data(withJSONObject: $0, options: [.fragmentsAllowed]) } ?? Data()
            return (index, status, body)
        }
        return ok == count ? nil : (nil, 0, data)
    }

    /// A refused write in plain words: a changed row (412) says so.
    static func writeProblem(status: Int, body: Data) -> String {
        if status == 412 {
            return L("Someone changed this row in Business Central since it was read (HTTP 412): reload it and make the change again.")
        }
        return problem(status: status, body: body)
    }

    // MARK: HTTP

    /// A request to the environment: the extra parameters and headers of the connection, the token. Only over https
    /// (or to this Mac).
    private func request(_ url: URL, method: String, accept: String) throws -> URLRequest {
        let u = Self.adding(extraParams, to: url)
        guard Self.secure(u) else { throw DBError(L("The Business Central root must be an https address.")) }
        var req = URLRequest(url: u, timeoutInterval: 120)
        req.httpMethod = method
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.setValue(accept, forHTTPHeaderField: "Accept")
        if genericOData {
            guard method == "GET" else { throw DBError(L("Read-only connection")) }
            if !config.password.isEmpty { req.setValue("Bearer " + config.password, forHTTPHeaderField: "Authorization") }
        } else {
            req.setValue("Bearer " + (try accessToken()), forHTTPHeaderField: "Authorization")
        }
        return req
    }

    private func get(_ url: URL, accept: String, database: String, paged: Int? = nil) throws -> (Data, Int) {
        var req = try request(url, method: "GET", accept: accept)
        if readReplica { req.setValue("ReadOnly", forHTTPHeaderField: "Data-Access-Intent") }
        if let paged { let h = OData.preferMaxPageSize(paged); req.setValue(h.value, forHTTPHeaderField: h.name) }
        return try tap.record("GET " + Self.shown(url, root: root), database: database, summary: { (r: (Data, Int)) in
            (200..<300).contains(r.1) ? QueryTap.Outcome(rows: OData.page(r.0)?.rows.count) : QueryTap.Outcome(error: String(format: L("HTTP %d"), r.1))
        }) {
            let (data, status, _) = try Self.send(req, follow: false)
            return (data, status)
        }
    }

    /// Sends a request and waits for the answer (on the session's queue). With `follow` false redirects are not
    /// followed: the token would go with them.
    static func send(_ req: URLRequest, follow: Bool) throws -> (Data, Int, URL?) {
        let done = DispatchSemaphore(value: 0)
        let box = LockedValue<(Data?, URLResponse?, Error?)>((nil, nil, nil))
        let session = URLSession(configuration: .ephemeral, delegate: follow ? nil : NoRedirects(), delegateQueue: nil)
        session.dataTask(with: req) { d, r, e in box.set((d, r, e)); done.signal() }.resume()
        done.wait()
        session.finishTasksAndInvalidate()
        let (d, r, e) = box.get()
        if let e { throw DBError(String(format: L("Can't reach %@: %@"), req.url?.host ?? "", e.localizedDescription)) }
        let http = r as? HTTPURLResponse
        return (d ?? Data(), http?.statusCode ?? 0, http?.url)
    }

    final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// A failed answer in plain words, with the server's OData `error.message` when it gives one.
    static func problem(status: Int, body: Data) -> String {
        let message = ((try? JSONSerialization.jsonObject(with: body)) as? [String: Any]).flatMap { ($0["error"] as? [String: Any])?["message"] as? String }
        let base: String
        switch status {
        case 401: base = L("Business Central did not accept the credentials (HTTP 401).")
        case 403: base = L("The app registration has no permission for this (HTTP 403).")
        case 404: base = L("Not found (HTTP 404): check the tenant, the environment and the root.")
        case 300..<400: base = String(format: L("Business Central answered with a redirect (HTTP %d), not followed."), status)
        default: base = String(format: L("Business Central answered with HTTP %d."), status)
        }
        return message.map { base + " " + $0 } ?? base
    }

    /// Whether the token or the secret may go to this address: https, or plain http to this Mac (a local test server,
    /// where nothing crosses the network). Pure: tested.
    static func secure(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased(), !host.isEmpty else { return false }
        switch url.scheme?.lowercased() {
        case "https": return true
        case "http": return ["127.0.0.1", "localhost", "::1"].contains(host.trimmingCharacters(in: CharacterSet(charactersIn: "[]")))
        default: return false
        }
    }

    /// A URL as the query log shows it: the path after the root (the root is the same for every line).
    static func shown(_ url: URL, root: String) -> String {
        let s = url.absoluteString
        return s.hasPrefix(root + "/") ? String(s.dropFirst(root.count + 1)) : s
    }

    /// A token URL without its query (none is expected; nothing secret goes in it either way).
    static func redactedPath(_ url: URL) -> String {
        var c = URLComponents(url: url, resolvingAgainstBaseURL: false)
        c?.query = nil
        return c?.string ?? url.absoluteString
    }

    /// A value as one path segment: everything but unreserved characters and the few OData keeps, percent-encoded.
    static func pathSegment(_ s: String) -> String {
        var allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        allowed.insert(charactersIn: "$(),'=@!*+:%")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }

    /// `application/x-www-form-urlencoded`: everything but unreserved characters percent-encoded.
    static func form(_ pairs: [(String, String)]) -> String {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        return pairs.map { k, v in
            (k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k) + "=" + (v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v)
        }.joined(separator: "&")
    }
}
