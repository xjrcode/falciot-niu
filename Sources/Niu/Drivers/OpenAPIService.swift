import Foundation
import FalciotBusinessCentral
import FalciotOpenAPI

/// Immutable projection used on the DBSession driver queue.
struct OpenAPIService: Sendable {
    typealias Driver = BusinessCentralDriver
    let config: ConnectionConfig
    let snapshot: OpenAPICatalog.Snapshot
    private let byName: [String: OpenAPIEndpoint]

    init(config: ConnectionConfig, snapshot: OpenAPICatalog.Snapshot) {
        self.config = config
        self.snapshot = snapshot
        var entries = [String: OpenAPIEndpoint]()
        for endpoint in snapshot.endpoints.sorted(by: { $0.path < $1.path }) {
            let path = endpoint.path.split(separator: "/").map { part in
                part.hasPrefix("{") ? "by_" + part.dropFirst().dropLast() : String(part)
            }.joined(separator: "_")
            let base = path.isEmpty ? "root" : String(path.map { $0.isLetter || $0.isNumber ? $0 : "_" })
            var name = base, n = 1
            while entries[name] != nil { n += 1; name = base + "_\(n)" }
            entries[name] = endpoint
        }
        byName = entries
    }

    var tables: [TableRef] { byName.keys.sorted().map { TableRef(schema: byName[$0]?.tag, name: $0) } }
    var catalog: SchemaCatalog {
        var result = SchemaCatalog()
        for table in tables {
            result.appendTable(.init(schema: nil, name: table.name, isView: false, columns: byName[table.name]?.columns.map(\.name) ?? []))
        }
        return result
    }

    func endpoint(_ name: String) throws -> OpenAPIEndpoint {
        guard let value = byName[name] else { throw DBError("OpenAPI · " + name) }
        return value
    }

    func columns(_ name: String) throws -> [ColumnDef] {
        try endpoint(name).columns.map { ColumnDef(name: $0.name, type: $0.type, nullable: !$0.required) }
    }

    static func get(_ url: URL, token: String) throws -> Data {
        guard Driver.secure(url), url.user == nil, url.password == nil, url.fragment == nil else {
            throw DBError(L("Invalid OpenAPI URL."))
        }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        if !token.isEmpty { req.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let (data, status, _) = try Driver.send(req, follow: false)
        guard (200..<300).contains(status) else { throw DBError(Self.failure(status, url, baseHint: true)) }
        return data
    }

    /// An answer that is not 2xx, with the address asked (without its query, which may carry what was typed): a 404
    /// is usually an API mounted below another path than the document says, which the API base URL setting fixes.
    static func failure(_ status: Int, _ url: URL, baseHint: Bool = false) -> String {
        var parts = URLComponents(url: url, resolvingAgainstBaseURL: true)
        parts?.query = nil
        let asked = "OpenAPI HTTP \(status) · GET " + (parts?.string ?? url.path)
        return status == 404 && baseHint ? asked + "\n" + L("Check the API base URL in the connection settings.") : asked
    }

    private func base(_ endpoint: OpenAPIEndpoint) throws -> URL {
        let source = try config.checkedServiceURL()
        let custom = config.opt("openapi.base").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: custom.isEmpty ? endpoint.server : custom, relativeTo: source)?.absoluteURL,
              !custom.isEmpty || OData.Origin(url) == OData.Origin(source),
              Driver.secure(url), url.query == nil, url.fragment == nil, url.user == nil, url.password == nil else {
            throw DBError(L("Check the API base URL in the connection settings."))
        }
        return url
    }

    func url(_ name: String, values: [String: String], size: Int) throws -> URL {
        let op = try endpoint(name), root = try base(op)
        var path = op.path, query = [URLQueryItem]()
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        for field in op.parameters {
            if field.location != "path" && field.location != "query" && field.required {
                throw DBError(L("Unsupported OpenAPI parameter") + " · " + field.id)
            }
            var value = values[field.id] ?? ""
            if field.location == "query", value.isEmpty {
                switch (op.paging, field.name) {
                case (.offset, "limit"), (.page, "pageSize"): value = String(size)
                case (.offset, "offset"): value = "0"
                case (.page, "page"): value = "1"
                default: break
                }
            }
            if value.isEmpty {
                if field.required { throw DBError(L("Required parameter") + " · " + field.name) }
                continue
            }
            switch field.location {
            case "path":
                guard value != ".", value != "..", let escaped = value.addingPercentEncoding(withAllowedCharacters: allowed) else {
                    throw DBError(field.name)
                }
                path = path.replacingOccurrences(of: "{\(field.name)}", with: escaped)
            case "query": query.append(.init(name: field.name, value: value))
            default: throw DBError(L("Unsupported OpenAPI parameter") + " · " + field.id)
            }
        }
        var prefix = root.absoluteString
        while prefix.hasSuffix("/") { prefix.removeLast() }
        guard path.hasPrefix("/"), !path.contains("?"), !path.contains("#"), !path.contains("{"),
              var parts = URLComponents(string: prefix + path) else { throw DBError(L("Invalid OpenAPI URL.")) }
        parts.queryItems = query.isEmpty ? nil : query
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        guard let url = parts.url, OData.Origin(url) == OData.Origin(root) else { throw DBError(L("Invalid OpenAPI URL.")) }
        return url
    }

    func fetch(_ name: String, url: URL, first: URL, seen: Set<URL> = []) throws -> Driver.Page {
        let op = try endpoint(name)
        guard OData.Origin(url) == OData.Origin(try base(op)), OData.Origin(url) == OData.Origin(first),
              !seen.contains(url), seen.count < Driver.maxPages else { throw DBError(L("Invalid OpenAPI URL.")) }
        let data = try Self.get(url, token: config.password)
        typealias Object = [String: Any]
        let json = try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed])
        let object = json as? Object
        let payload: Any
        if let key = op.envelope {
            guard let list = object?[key] as? [Any] else { throw DBError(L("Unexpected OpenAPI response.")) }
            payload = list
        } else if op.columns.isEmpty, let object,
                  let list = ["items", "value", "data", "results"].compactMap({ object[$0] as? [Any] }).first {
            payload = list
        } else { payload = json }
        let objects: [Object] = ((payload as? [Any]) ?? [payload]).map { ($0 as? Object) ?? ["value": $0] }
        var names = op.columns.map(\.name)
        let extra = Set(objects.flatMap(\.keys)).subtracting(names)
        names += extra.sorted()
        let types = Dictionary(op.columns.map { ($0.name, $0.type) }, uniquingKeysWith: { first, _ in first })
        let columns = names.map { ColumnInfo(name: $0, typeName: types[$0] ?? "string") }
        let rows = objects.map { row in names.map { Driver.cell(row[$0]) } }
        let container = payload is [Any] ? object : nil
        let next = try nextPage(op, object: container, url: url, count: rows.count)
        if let next, next == url || seen.contains(next) || seen.count + 1 >= Driver.maxPages {
            throw DBError(L("Invalid OpenAPI URL."))
        }
        return Driver.Page(columns: columns, rows: rows, etags: Array(repeating: nil, count: rows.count),
                           next: next, count: container?["total"] as? Int, url: url, bytes: data.count)
    }

    private func nextPage(_ op: OpenAPIEndpoint, object: [String: Any]?, url: URL, count: Int) throws -> URL? {
        guard count > 0 else { return nil }
        if let link = (object?["@odata.nextLink"] ?? object?["next"]) as? String, !link.isEmpty {
            guard let next = URL(string: link, relativeTo: url)?.absoluteURL, OData.Origin(next) == OData.Origin(url),
                  next.user == nil, next.password == nil, next.fragment == nil else { throw DBError(L("Invalid OpenAPI URL.")) }
            return next
        }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: true) else { return nil }
        var items = parts.queryItems ?? []
        func number(_ name: String) -> Int { Int(items.first { $0.name == name }?.value ?? "") ?? 0 }
        let key: String, value: String
        switch op.paging {
        case .cursor:
            guard let cursor = object?["nextCursor"] as? String, !cursor.isEmpty else { return nil }
            key = "cursor"; value = cursor
        case .page, .offset:
            let page = op.paging == .page
            let limit = number(page ? "pageSize" : "limit")
            key = page ? "page" : "offset"
            let index = number(key)
            guard limit > 0, count >= limit, index >= 0, index < Int.max - count else { return nil }
            value = String(index + (page ? 1 : count))
        default: return nil
        }
        items.removeAll { $0.name == key }
        items.append(.init(name: key, value: value))
        parts.queryItems = items
        return parts.url
    }

    func block(_ text: String, maxRows: Int, cancelled: () -> Bool) throws -> ([ColumnInfo], [[Cell]]) {
        let (name, query) = try Driver.blockRequest(text)
        let op = try endpoint(name)
        var values = [String: String]()
        for item in URLComponents(string: "?" + query)?.queryItems ?? [] {
            guard let field = op.parameters.first(where: { $0.name == item.name }) else { throw DBError(item.name) }
            values[field.id] = item.value
        }
        let first = try url(name, values: values, size: min(maxRows, 1000))
        var seen = Set<URL>(), next: URL? = first
        var columns = [ColumnInfo](), rows = [[Cell]]()
        while let current = next, rows.count <= maxRows {
            if cancelled() { throw CancellationError() }
            let page = try fetch(name, url: current, first: first, seen: seen)
            (columns, rows) = Driver.merged(columns, rows, page.columns, page.rows)
            seen.insert(current)
            next = page.next
        }
        return (columns, rows)
    }
}
