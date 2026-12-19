import FalciotBusinessCentral
import Foundation

/// A Business Central environment read as a database (MECHANICS.md, "Business Central"):
/// - each API family is a database: the standard API (`api/v2.0`), each extension's API (`api/<publisher>/<group>/<version>`,
///   found through apiRoutes) and the OData V4 web services (`ODataV4`);
/// - each company is a schema of every family;
/// - each entity set (in the web services, each published page or query) is a table, its properties the columns, its
///   key the primary key, its navigation properties the relations a row can be expanded with.
///
/// Reads only. Rows are read with the query options OData has (`$select`, `$filter`, `$orderby`, `$top`, `$expand`)
/// and page by page as the server pages them (`@odata.nextLink`, followed only to the environment's own origin), the
/// page size asked for with `Prefer: odata.maxpagesize`: never `$skip`, which Microsoft discourages.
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
    }

    let tap = QueryTap()
    private let config: ConnectionConfig
    private var token: String?
    private var tokenExpiry = Date.distantPast
    private var companyList: [Company]?
    private var familyList: [BusinessCentral.Family]?
    private var catalogs: [String: CSDL] = [:]

    init(config: ConnectionConfig) {
        self.config = config
    }

    var tenant: String { config.opt(Self.tenantOption).trimmingCharacters(in: .whitespacesAndNewlines) }
    var environment: String { config.opt(Self.environmentOption, "production").trimmingCharacters(in: .whitespacesAndNewlines) }

    /// `https://api.businesscentral.dynamics.com/v2.0/<tenant>/<environment>`, or the custom root.
    var root: String {
        var custom = config.opt(Self.rootOption).trimmingCharacters(in: .whitespacesAndNewlines)
        while custom.hasSuffix("/") { custom.removeLast() }
        if !custom.isEmpty { return custom }
        return "https://api.businesscentral.dynamics.com/v2.0/" + Self.pathSegment(tenant) + "/" + Self.pathSegment(environment)
    }

    var pageSize: Int { max(1, min(20_000, Int(config.opt(Self.pageSizeOption)) ?? Self.defaultPageSize)) }

    // MARK: connection

    func connect() throws {
        token = nil
        companyList = nil
        familyList = nil
        catalogs = [:]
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
        guard let url = URL(string: root + "/" + family.path + "/$metadata") else { throw DBError(L("Invalid Business Central address")) }
        let (data, status) = try get(url, accept: "application/xml", database: family.path)
        guard (200..<300).contains(status) else { throw DBError(Self.problem(status: status, body: data)) }
        guard let c = CSDL.parse(data) else { throw DBError(L("The $metadata document could not be read.")) }
        catalogs[family.path] = c
        return c
    }

    /// The tables of a family: its targets (the APIs' entity sets, the web services' pages and queries), by name.
    func tables(_ database: String) throws -> [TableRef] {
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
        let e = try entity(database, name)
        return e.type.properties.map { p in
            ColumnDef(name: p.name, type: Self.typeLabel(p.type), nullable: !e.type.key.contains(p.name),
                      isPrimaryKey: e.type.key.contains(p.name), extra: p.computed ? L("read only") : "")
        }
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
        case "Int16", "Int32", "Int64", "Byte", "SByte": return .integer
        case "Decimal": return .decimal
        case "Double", "Single": return .float
        case "Boolean": return .boolean
        case "Date": return .date
        case "DateTimeOffset": return .timestamp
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
        let f = family(database)
        let e = try entity(database, table)
        var path = root + "/" + f.path + "/"
        if e.target.scoped {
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
        let u = try url(database, company: company, table: table, query: query)
        let e = try entity(database, table)
        return try page(u, first: u, entity: e, database: database)
    }

    /// The page a next link names, after the checks of `OData.nextPage` (same origin as `first`, no credentials, not
    /// read before, at most `maxPages`).
    func next(_ link: URL, previous: URL, first: URL, seen: Set<URL>, database: String, table: String) throws -> Page {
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

    private func page(_ u: URL, first: URL, entity e: Entity, database: String) throws -> Page {
        let (data, status) = try get(u, accept: "application/json", database: database, paged: true)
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
        return Page(columns: columns, rows: rows, etags: etags, next: next, count: p.count, url: u)
    }

    /// A Global SQL block on this connection: `GET <table>?<query options>` (the `GET` may be left out), read in the
    /// company, following the server's pages until there is no next link or more than `maxRows` rows (the caller
    /// refuses that). Only reads: any other method is refused before a request.
    func block(_ text: String, database: String, company: Company?, maxRows: Int, cancelled: () -> Bool) throws -> ([ColumnInfo], [[Cell]]) {
        let (table, query) = try Self.blockRequest(text)
        let e = try entity(database, table)
        let base = try url(database, company: company, table: table, query: OData.Query())
        guard let first = URL(string: base.absoluteString + (query.isEmpty ? "" : "?" + query)) else {
            throw DBError(L("Invalid Business Central address"))
        }
        var columns: [ColumnInfo] = []
        var rows: [[Cell]] = []
        var page = try self.page(first, first: first, entity: e, database: database)
        var seen: Set<URL> = [first]
        while true {
            (columns, rows) = Self.merged(columns, rows, page.columns, page.rows)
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
        let names = columns.map(\.name)
        if pageColumns.map(\.name) == names { return (columns, rows + pageRows) }
        let added = pageColumns.filter { !names.contains($0.name) }
        let all = columns + added
        let widened = rows.map { $0 + Array(repeating: nil, count: added.count) }
        let index = Dictionary(pageColumns.enumerated().map { ($1.name, $0) }, uniquingKeysWith: { a, _ in a })
        let mapped = pageRows.map { r in all.map { c in index[c.name].flatMap { $0 < r.count ? r[$0] : nil } } }
        return (all, widened + mapped)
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
        let rows = objects.map { o in names.map { cell(o[$0]) } }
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
            return n.stringValue
        }
        guard JSONSerialization.isValidJSONObject(v),
              let d = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .withoutEscapingSlashes]) else { return String(describing: v) }
        return String(decoding: d, as: UTF8.self)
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

    // MARK: HTTP

    private func get(_ url: URL, accept: String, database: String, paged: Bool = false) throws -> (Data, Int) {
        // The token goes only over https (or to this Mac).
        guard Self.secure(url) else { throw DBError(L("The Business Central root must be an https address.")) }
        var req = URLRequest(url: url, timeoutInterval: 120)
        req.httpMethod = "GET"
        req.setValue(accept, forHTTPHeaderField: "Accept")
        req.setValue("ReadOnly", forHTTPHeaderField: "Data-Access-Intent")
        if paged { let h = OData.preferMaxPageSize(pageSize); req.setValue(h.value, forHTTPHeaderField: h.name) }
        req.setValue("Bearer " + (try accessToken()), forHTTPHeaderField: "Authorization")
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

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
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
