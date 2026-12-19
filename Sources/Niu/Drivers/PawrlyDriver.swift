import Foundation

extension ConnectionConfig {
    var serviceRoot: String {
        var root = opt("service.url", kind == .pawrly ? "http://127.0.0.1:8787" : "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        while root.hasSuffix("/") { root.removeLast() }
        return root
    }

    func checkedServiceURL() throws -> URL {
        guard let url = URL(string: serviceRoot), BusinessCentralDriver.secure(url),
              url.port.map({ (1...65535).contains($0) }) ?? true,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            throw DBError(L("Enter an HTTPS service URL without credentials or query parameters. HTTP is allowed on localhost."))
        }
        return url
    }
}

func requireReadQuery(_ sql: String) throws {
    let check = SQLReadOnly.check(sql, dialect: .postgres)
    if !check.readOnly { throw DBError(L("Read-only connection") + " · " + check.reason) }
}

/// The JSON interface of pawrly console. One workspace, with a schema per source.
final class PawrlyDriver: SQLDriver, @unchecked Sendable {
    let config: ConnectionConfig
    let tap = QueryTap()
    let dialect = SQLDialect.postgres
    let currentDatabase = "Pawrly"
    private var catalog = [TableRef]()
    init(config: ConnectionConfig) { self.config = config }
    func close() { catalog = [] }
    func databases() throws -> [String] { [currentDatabase] }
    func useDatabase(_ name: String) throws {
        if name != currentDatabase { throw DBError(name) }
    }
    private typealias Object = [String: Any]
    private var workspace: String { config.opt("pawrly.workspace") }
    private var malformed: DBError { DBError(L("Unexpected Pawrly response.")) }

    private func request(_ path: [String], sql: String? = nil) throws -> Object {
        if !workspace.isEmpty {
            let args = ["schema", "--json"] + Array(path.dropFirst())
            let json = try command(args)
            if let list = json as? [Object] { return ["tables": list] }
            guard let obj = json as? Object else { throw malformed }
            return obj
        }
        var url = try config.checkedServiceURL().appendingPathComponent("v1")
        for part in path { url.appendPathComponent(part) }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
        if !config.password.isEmpty { req.setValue("Bearer " + config.password, forHTTPHeaderField: "Authorization") }
        if let sql {
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: ["sql": sql, "limit": 100_000])
        }
        let (data, status, _) = try BusinessCentralDriver.send(req, follow: false)
        let json = (try? JSONSerialization.jsonObject(with: data)) as? Object
        guard (200..<300).contains(status) else {
            let error = json?["error"] as? Object
            throw DBError("Pawrly HTTP \(status) " + (error?["message"] as? String ?? json?["message"] as? String ?? ""))
        }
        guard let json else { throw malformed }
        return json
    }

    func connect() throws { _ = try schemas() }
    func schemas() throws -> [String] {
        guard let list = try request(["tables"])["tables"] as? [Object] else { throw malformed }
        catalog = try list.map {
            guard let name = $0["name"] as? Object, let schema = name["schema"] as? String,
                  let table = name["table"] as? String else { throw malformed }
            return TableRef(schema: schema, name: table, kind: .table)
        }
        return Set(catalog.compactMap(\.schema)).sorted()
    }
    func tables(schema: String?) throws -> [TableRef] {
        catalog.filter { schema == nil || $0.schema == schema }
    }
    func columns(of table: TableRef) throws -> [ColumnDef] {
        let name = [table.schema, table.name].compactMap { $0 }.joined(separator: ".")
        guard let list = try request(["tables", name])["columns"] as? [Object] else { throw malformed }
        return try list.map {
            guard let name = $0["name"] as? String, let type = $0["data_type"] as? String else { throw malformed }
            return ColumnDef(name: name, type: type, nullable: $0["nullable"] as? Bool ?? true)
        }
    }

    func send(_ sql: String) throws -> [ResultSet] {
        try requireReadQuery(sql)
        let start = Date()
        if !workspace.isEmpty { return [try local(sql, start: start)] }
        let json = try request(["sql"], sql: sql)
        guard json["error"] == nil || json["error"] is NSNull,
              let truncated = json["truncated"] as? NSNumber, CFGetTypeID(truncated) == CFBooleanGetTypeID() else { throw malformed }
        guard !truncated.boolValue else {
            throw DBError(L("Pawrly returned an incomplete result. Filter the query or add LIMIT."))
        }
        guard let names = json["columns"] as? [String], !names.isEmpty, Set(names).count == names.count,
              let rows = json["rows"] as? [Object] else { throw malformed }
        // A missing value must not be presented as an explicit JSON null.
        let fields = Set(names)
        guard rows.allSatisfy({ $0.count == fields.count && fields.isSuperset(of: $0.keys) }) else { throw malformed }
        let columns = names.map { name -> ColumnInfo in
            var type = "text"
            if let value = rows.lazy.compactMap({ $0[name] }).first(where: { !($0 is NSNull) }) as? NSNumber {
                type = CFGetTypeID(value) == CFBooleanGetTypeID() ? "boolean" : "numeric"
            }
            return ColumnInfo(name: name, typeName: type)
        }
        return [ResultSet(columns: columns, rows: rows.map { row in names.map { BusinessCentralDriver.cell(row[$0]) } },
                          elapsed: Date().timeIntervalSince(start))]
    }
}

// Pawrly 0.1.0 serves the Console HTML at /v1/*, but its CLI exposes the
// catalog and SQL as JSON. Use it only when the user chose a local workspace.
private extension PawrlyDriver {
    func command(_ arguments: [String], input: String? = nil) throws -> Any {
        let folders = DumpTools.searchFolders(userFolder: "~/.local/bin")
        guard let bin = folders.filter({ $0.hasPrefix("/") }).map({ $0 + "/pawrly" })
                .first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw DBError(L("Pawrly CLI not found."))
        }
        let file = URL(fileURLWithPath: (workspace as NSString).expandingTildeInPath)
        let task = Process(), out = Pipe(), err = Pipe(), stdin = Pipe()
        task.executableURL = URL(fileURLWithPath: bin)
        task.currentDirectoryURL = file.deletingLastPathComponent()
        task.arguments = ["--config", file.path, "--no-remote"] + arguments
        task.standardInput = stdin
        task.standardOutput = out
        task.standardError = err
        try task.run()
        let errors = LockedValue(Data())
        let group = DispatchGroup()
        DispatchQueue.global().async(group: group) { errors.set(err.fileHandleForReading.readDataToEndOfFile()) }
        DispatchQueue.global().async(group: group) {
            defer { try? stdin.fileHandleForWriting.close() }
            if let input { try? stdin.fileHandleForWriting.write(contentsOf: Data(input.utf8)) }
        }
        let deadline = DispatchWorkItem { [weak task] in
            if let task, task.isRunning { task.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: deadline)
        defer { deadline.cancel() }
        let bytes = out.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        group.wait()
        guard task.terminationStatus == 0 else {
            throw DBError("Pawrly · " + String(decoding: errors.get().prefix(2048), as: UTF8.self))
        }
        return try JSONSerialization.jsonObject(with: bytes)
    }

    func local(_ sql: String, start: Date) throws -> ResultSet {
        let statement = SQLReadOnly.trimmedStatement(sql)
        let args = ["sql", "--format", "json", "-"]
        guard let desc = try command(args, input: "DESCRIBE " + statement) as? [Object] else { throw malformed }
        let columns = try desc.map { item -> ColumnInfo in
            guard let name = item["column_name"] as? String, let type = item["data_type"] as? String else { throw malformed }
            let t = type.lowercased()
            let sqlType = t.hasPrefix("int") || t.hasPrefix("uint") || t.hasPrefix("decimal") ? "numeric"
                : t.hasPrefix("float") ? "double" : type
            return ColumnInfo(name: name, typeName: sqlType)
        }
        guard !columns.isEmpty, Set(columns.map(\.name)).count == columns.count else { throw malformed }
        // The CLI prints both NULL and empty strings as "". Carry one null flag
        // per field so an outer join never turns a null key into an empty key.
        let prefix = "_niu_" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let flags = columns.enumerated().map { i, col in
            dialect.quoteIdent(col.name) + " IS NULL AS " + dialect.quoteIdent(prefix + String(i))
        }
        let query = "SELECT *, " + flags.joined(separator: ", ") + " FROM (\n" + statement + "\n) AS niu_rows LIMIT 100001"
        guard let raw = try command(args, input: query) as? [Object] else { throw malformed }
        guard raw.count <= 100_000 else { throw DBError(L("Pawrly returned an incomplete result. Filter the query or add LIMIT.")) }
        let rows = try raw.map { row in
            try columns.enumerated().map { i, col -> Cell in
                guard let flag = row[prefix + String(i)], let v = row[col.name] else { throw malformed }
                return BusinessCentralDriver.cell(flag) == "true" ? nil : BusinessCentralDriver.cell(v)
            }
        }
        return ResultSet(columns: columns, rows: rows, elapsed: Date().timeIntervalSince(start))
    }
}
