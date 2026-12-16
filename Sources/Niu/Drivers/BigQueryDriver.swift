import Foundation
import Security

/// Google BigQuery through its REST API. A project is the "database", datasets are schemas.
/// Signs in with a service-account key file, or with the gcloud command's current login.
final class BigQueryDriver: SQLDriver, @unchecked Sendable {   // @unchecked: confined to its DBSession's queue (every call goes through `perform`, `close` or the keep-alive)
    let dialect = SQLDialect.bigquery
    let tap = QueryTap()
    var currentDatabase: String { project }

    private let config: ConnectionConfig
    private var project = ""
    /// The connection's Location field: only a fallback, when a dataset's own location cannot be read (see
    /// `jobLocation`). Sent on every job before, it made a query on a dataset elsewhere fail with "Not found: Dataset
    /// … was not found in location EU".
    private var location: String?
    /// Each dataset's own location (`datasets.get`), by "project:dataset", read once per session.
    private var datasetLocations: [String: String] = [:]
    /// The dataset unqualified table names in a query resolve to (the request's `defaultDataset`): the dataset the
    /// session was opened for (`bigquery.dataset`, set by the window for each open dataset), else the connection's
    /// Default dataset (`bigquery.defaultDataset`); nil for none.
    private(set) var defaultDataset: String?
    private var serviceAccount: ServiceAccount?
    private var accessToken: String?
    private var tokenExpiry = Date.distantPast
    private let api = "https://bigquery.googleapis.com/bigquery/v2"
    private static let maxRows = 10_000

    struct ServiceAccount {
        var email: String
        var privateKeyPEM: String
        var tokenURI: String
        var projectID: String
    }

    init(config: ConnectionConfig) {
        self.config = config
        defaultDataset = Self.defaultDataset(config)
    }

    /// The session's dataset, else the connection's Default dataset. Pure: tested.
    static func defaultDataset(_ config: ConnectionConfig) -> String? {
        for key in [datasetOption, defaultDatasetOption] {
            let ds = config.opt(key).trimmingCharacters(in: .whitespaces)
            if !ds.isEmpty { return ds }
        }
        return nil
    }

    /// Option key of the connection's Default dataset (opened on connect, and the queries' default dataset).
    static let defaultDatasetOption = "bigquery.defaultDataset"

    /// Option key of the dataset a session is opened for (not saved with the connection).
    static let datasetOption = "bigquery.dataset"

    // MARK: - Connection

    func connect() throws {
        let keyPath = (config.opt("bigquery.keyFile") as NSString).expandingTildeInPath
        if !keyPath.isEmpty {
            guard let data = FileManager.default.contents(atPath: keyPath),
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw DBError("Can't read the key file \(keyPath)")
            }
            guard let email = json["client_email"] as? String, let key = json["private_key"] as? String else {
                throw DBError("The key file isn't a service-account key (client_email or private_key is missing)")
            }
            serviceAccount = ServiceAccount(email: email, privateKeyPEM: key,
                                            tokenURI: json["token_uri"] as? String ?? "https://oauth2.googleapis.com/token",
                                            projectID: json["project_id"] as? String ?? "")
        }
        project = config.opt("bigquery.project", serviceAccount?.projectID ?? "")
        if project.isEmpty, serviceAccount == nil, let gcloud = Self.findGcloud() {
            project = (try? Self.run(gcloud, ["config", "get-value", "project"])) ?? ""
            if project == "(unset)" { project = "" }
        }
        let loc = config.opt("bigquery.location")
        location = loc.isEmpty ? nil : loc
        guard !project.isEmpty else { throw DBError("Choose the Google Cloud project ID for this connection") }
        accessToken = nil
        _ = try token()
        _ = try request("GET", "/projects/\(enc(project))/datasets?maxResults=1")
    }

    func close() {
        accessToken = nil
        tokenExpiry = .distantPast
    }

    private func token() throws -> String {
        if let t = accessToken, Date() < tokenExpiry { return t }
        if let sa = serviceAccount {
            guard let url = URL(string: sa.tokenURI), url.scheme?.lowercased() == "https", url.host?.isEmpty == false else {
                throw DBError("Invalid service-account token URI")
            }
            let jwt = try Self.makeJWT(account: sa, now: Date())
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = "grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion=\(jwt)".data(using: .utf8)
            let json = try Self.send(req)
            guard let t = json["access_token"] as? String else {
                throw DBError("Google didn't give an access token: \(json["error_description"] as? String ?? "unknown error")")
            }
            accessToken = t
            tokenExpiry = Date().addingTimeInterval(TimeInterval(json["expires_in"] as? Int ?? 3600) - 120)
            return t
        }
        guard let gcloud = Self.findGcloud() else {
            throw DBError("BigQuery needs a service-account key file, or the Google Cloud SDK (gcloud) signed in with `gcloud auth login`. Choose a key file in the connection, or install gcloud.")
        }
        let t = try Self.run(gcloud, ["auth", "print-access-token"])
        guard !t.isEmpty, !t.contains(" ") else { throw DBError("gcloud didn't give an access token. Run `gcloud auth login` first.") }
        accessToken = t
        tokenExpiry = Date().addingTimeInterval(45 * 60)
        return t
    }

    // MARK: - Catalog

    func databases() throws -> [String] { [project] }

    func useDatabase(_ name: String) throws {
        guard !name.isEmpty else { return }
        project = name
    }

    func schemas() throws -> [String] {
        try paged("/projects/\(enc(project))/datasets?maxResults=1000", key: "datasets").compactMap {
            ($0["datasetReference"] as? [String: Any])?["datasetId"] as? String
        }.sorted()
    }

    func tables(schema: String?) throws -> [TableRef] {
        let datasets = try schema.map { [$0] } ?? schemas()
        var out: [TableRef] = []
        for ds in datasets {
            let items = try paged(Self.tablesPath(project: project, dataset: ds), key: "tables")
            for t in items {
                guard let id = (t["tableReference"] as? [String: Any])?["tableId"] as? String else { continue }
                let type = t["type"] as? String ?? "TABLE"
                out.append(TableRef(schema: ds, name: id, kind: type.contains("VIEW") ? .view : .table, materialized: type == "MATERIALIZED_VIEW"))
            }
        }
        return out.sorted { $0.id < $1.id }
    }

    func columns(of table: TableRef) throws -> [ColumnDef] {
        let json = try tableInfo(table)
        let fields = (json["schema"] as? [String: Any])?["fields"] as? [[String: Any]] ?? []
        let pk = Set(((json["tableConstraints"] as? [String: Any])?["primaryKey"] as? [String: Any])?["columns"] as? [String] ?? [])
        var out: [ColumnDef] = []
        func walk(_ fields: [[String: Any]], prefix: String) {
            for f in fields {
                let name = prefix + (f["name"] as? String ?? "")
                let mode = f["mode"] as? String ?? "NULLABLE"
                var type = f["type"] as? String ?? ""
                if type == "RECORD" { type = "STRUCT" }
                if mode == "REPEATED" { type = "ARRAY<\(type)>" }
                out.append(ColumnDef(name: name, type: type, nullable: mode != "REQUIRED",
                                     defaultValue: f["defaultValueExpression"] as? String,
                                     isPrimaryKey: pk.contains(name), comment: f["description"] as? String ?? ""))
                if let sub = f["fields"] as? [[String: Any]] { walk(sub, prefix: name + ".") }
            }
        }
        walk(fields, prefix: "")
        return out
    }

    func ddl(of table: TableRef) throws -> String {
        let ds = table.schema ?? ""
        let sql = "SELECT ddl FROM `\(project).\(ds)`.INFORMATION_SCHEMA.TABLES WHERE table_name = \(dialect.literal(table.name))"
        return try strings(sql).first ?? ""
    }

    /// A table's size from its metadata (a free API call, no query job): bytes and rows, nil when not given.
    func tableSize(_ t: TableRef) throws -> (bytes: Int64?, rows: Int64?) {
        let j = try tableInfo(t)
        return (Int64(j["numBytes"] as? String ?? ""), Int64(j["numRows"] as? String ?? ""))
    }

    /// The table's whole `tables.get` resource (a free metadata call, no query job): the Info panel reads it.
    func tableMetadata(_ t: TableRef) throws -> [String: Any] { try tableInfo(t) }

    private func tableInfo(_ t: TableRef) throws -> [String: Any] {
        try request("GET", "/projects/\(enc(project))/datasets/\(enc(t.schema ?? ""))/tables/\(enc(t.name))")
    }

    // MARK: - Queries

    /// The body of a `jobs.query` request. With a dataset, `defaultDataset` makes unqualified table names in `sql`
    /// resolve to it (qualified names still win). Pure: tested.
    static func queryBody(sql: String, project: String, dataset: String?, location: String?) -> [String: Any] {
        var body: [String: Any] = ["query": sql, "useLegacySql": false, "maxResults": 1000, "timeoutMs": 60000,
                                   "formatOptions": ["useInt64Timestamp": true]]
        if let l = location { body["location"] = l }
        if let ds = dataset, !ds.isEmpty { body["defaultDataset"] = ["projectId": project, "datasetId": ds] }
        return body
    }

    /// Path of `jobs.query` for a project. Pure: tested.
    static func queryPath(project: String) -> String { "/projects/\(encode(project))/queries" }

    /// Path of `tables.list` for one dataset. Pure: tested.
    static func tablesPath(project: String, dataset: String) -> String {
        "/projects/\(encode(project))/datasets/\(encode(dataset))/tables?maxResults=1000"
    }

    /// The location a query job is sent with. Without a default dataset none: BigQuery runs the job where the
    /// datasets it names are. With one (its unqualified names resolve there), that dataset's own location, else the
    /// connection's Location field as a fallback. Pure: tested.
    static func jobLocation(defaultDataset: String?, datasetLocation: String?, connectionLocation: String?) -> String? {
        guard let ds = defaultDataset, !ds.isEmpty else { return nil }
        return datasetLocation ?? connectionLocation
    }

    /// "Not found: Dataset my-proj:sales was not found in location EU": the job ran in another location than the
    /// dataset's. Pure: tested.
    static func misplacedDataset(_ message: String) -> (project: String, dataset: String, location: String)? {
        guard let r = message.range(of: #"Dataset ([A-Za-z0-9._:-]+):([A-Za-z0-9_]+) was not found in location ([A-Za-z0-9-]+)"#,
                                    options: .regularExpression) else { return nil }
        let words = message[r].split(separator: " ")
        guard words.count >= 8 else { return nil }
        let qualified = String(words[1])
        guard let colon = qualified.lastIndex(of: ":") else { return nil }
        return (String(qualified[..<colon]), String(qualified[qualified.index(after: colon)...]), String(words[7]))
    }

    /// A dataset's own location (`datasets.get`), cached; nil when it cannot be read.
    func datasetLocation(_ dataset: String, project p: String? = nil) -> String? {
        let proj = p ?? project
        let key = proj + ":" + dataset
        if let l = datasetLocations[key] { return l }
        guard let json = try? request("GET", "/projects/\(enc(proj))/datasets/\(enc(dataset))"),
              let l = json["location"] as? String, !l.isEmpty else { return nil }
        datasetLocations[key] = l
        return l
    }

    /// The location the last job was sent with ("" for none), for the query log and the self-test.
    private(set) var lastJobLocation = ""

    func send(_ sql: String) throws -> [ResultSet] {
        try ReadOnlyRun.checkBigQueryJob(sql)
        let start = Date()
        var sentLocation = Self.jobLocation(defaultDataset: defaultDataset, datasetLocation: defaultDataset.flatMap { datasetLocation($0) },
                                            connectionLocation: location)
        var json: [String: Any]
        do {
            json = try request("POST", Self.queryPath(project: project),
                               body: Self.queryBody(sql: sql, project: project, dataset: defaultDataset, location: sentLocation))
        } catch {
            // The job went to a location the dataset is not in: once more, in the dataset's own location.
            guard let m = Self.misplacedDataset(error.localizedDescription),
                  let real = datasetLocation(m.dataset, project: m.project), real.caseInsensitiveCompare(m.location) != .orderedSame else { throw error }
            sentLocation = real
            json = try request("POST", Self.queryPath(project: project),
                               body: Self.queryBody(sql: sql, project: project, dataset: defaultDataset, location: real))
        }
        lastJobLocation = sentLocation ?? ""
        ReadOnlyRun.bigQueryScanned(Int64(json["totalBytesProcessed"] as? String ?? "") ?? -2)
        let location = sentLocation
        let job = json["jobReference"] as? [String: Any] ?? [:]
        let jobID = job["jobId"] as? String ?? ""
        let jobLocation = job["location"] as? String ?? location
        func resultsPath(_ pageToken: String?) -> String {
            var p = "/projects/\(enc(project))/queries/\(enc(jobID))?maxResults=1000&timeoutMs=60000&formatOptions.useInt64Timestamp=true"
            if let l = jobLocation { p += "&location=\(enc(l))" }
            if let t = pageToken { p += "&pageToken=\(enc(t))" }
            return p
        }
        while (json["jobComplete"] as? Bool) == false {
            json = try request("GET", resultsPath(nil))
        }
        var rows = json["rows"] as? [[String: Any]] ?? []
        var pageToken = Self.pageToken(json["pageToken"])
        while let t = pageToken, rows.count < Self.maxRows {
            let page = try request("GET", resultsPath(t))
            rows += page["rows"] as? [[String: Any]] ?? []
            pageToken = Self.pageToken(page["pageToken"])
        }
        var result = ResultSet()
        let fields = (json["schema"] as? [String: Any])?["fields"] as? [[String: Any]] ?? []
        if let dml = json["numDmlAffectedRows"] as? String, let n = Int(dml) {
            result.affectedRows = n
            result.message = "\(n) row\(n == 1 ? "" : "s") affected"
        }
        if !fields.isEmpty {
            result.columns = fields.map { f in
                var type = f["type"] as? String ?? ""
                if type == "RECORD" { type = "STRUCT" }
                if f["mode"] as? String == "REPEATED" { type = "ARRAY<\(type)>" }
                return ColumnInfo(name: f["name"] as? String ?? "", typeName: type)
            }
            result.rows = Self.cells(fields: fields, rows: Array(rows.prefix(Self.maxRows)))
            let total = Int(json["totalRows"] as? String ?? "") ?? rows.count
            if total > result.rows.count { result.message = "Showing \(result.rows.count) of \(total) rows" }
        } else if result.message == nil {
            result.message = "Query executed"
        }
        result.elapsed = Date().timeIntervalSince(start)
        return [result]
    }

    // MARK: - HTTP

    private func enc(_ s: String) -> String { Self.encode(s) }

    static func encode(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._~"))) ?? s
    }

    static func pageToken(_ value: Any?) -> String? {
        guard let token = value as? String, !token.isEmpty else { return nil }
        return token
    }

    private func paged(_ path: String, key: String) throws -> [[String: Any]] {
        var out: [[String: Any]] = []
        var token: String?
        repeat {
            let json = try request("GET", path + (token.map { "&pageToken=\(enc($0))" } ?? ""))
            out += json[key] as? [[String: Any]] ?? []
            token = Self.pageToken(json["nextPageToken"])
        } while token != nil
        return out
    }

    private func request(_ method: String, _ path: String, body: [String: Any]? = nil) throws -> [String: Any] {
        guard let url = URL(string: api + path) else { throw DBError("Invalid BigQuery address") }
        var req = URLRequest(url: url, timeoutInterval: 120)
        req.httpMethod = method
        req.setValue("Bearer \(try token())", forHTTPHeaderField: "Authorization")
        if let b = body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: b)
        }
        return try Self.send(req)
    }

    /// Sends a request and waits for its JSON answer (called off the main thread).
    static func send(_ req: URLRequest) throws -> [String: Any] {
        let done = DispatchSemaphore(value: 0)
        // Written on URLSession's delegate queue, read here after the semaphore: behind a lock rather than a bare
        // captured `var`, so the hand-over doesn't depend on the semaphore's memory ordering.
        let box = LockedValue<(Data?, URLResponse?, Error?)>((nil, nil, nil))
        URLSession.shared.dataTask(with: req) { d, r, e in box.set((d, r, e)); done.signal() }.resume()
        done.wait()
        let result = box.get()
        if let e = result.2 { throw DBError("Can't reach Google: \(e.localizedDescription)") }
        let status = (result.1 as? HTTPURLResponse)?.statusCode ?? 0
        return try responseJSON(result.0, status: status)
    }

    /// An empty or malformed HTTP response must not be interpreted as a successful query with zero rows.
    static func responseJSON(_ data: Data?, status: Int) throws -> [String: Any] {
        guard let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DBError("Invalid JSON response from Google (HTTP \(status))")
        }
        if !(200..<300).contains(status) || json["error"] != nil {
            if let err = json["error"] as? [String: Any], let msg = err["message"] as? String { throw DBError(msg) }
            if let msg = json["error_description"] as? String ?? json["error"] as? String { throw DBError(msg) }
            throw DBError("BigQuery answered with HTTP \(status)")
        }
        return json
    }

    // MARK: - gcloud

    static func findGcloud() -> String? {
        let home = NSHomeDirectory()
        var dirs = ["/opt/homebrew/bin", "/usr/local/bin", "\(home)/google-cloud-sdk/bin",
                    "/opt/homebrew/share/google-cloud-sdk/bin", "/usr/local/share/google-cloud-sdk/bin"]
        dirs += (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map(String.init)
        return dirs.map { $0 + "/gcloud" }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func run(_ tool: String, _ args: [String]) throws -> String {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:" + (env["PATH"] ?? "")
        p.environment = env
        let out = Pipe(), err = Pipe()
        p.standardOutput = out
        p.standardError = err
        try p.run()
        // Both pipes are drained at once: reading stdout to the end first would deadlock as soon as the tool fills
        // the stderr pipe (64 KB) and blocks writing to it, never closing stdout.
        let errData = LockedValue(Data())
        let errDone = DispatchGroup()
        errDone.enter()
        DispatchQueue.global(qos: .utility).async {
            errData.set(err.fileHandleForReading.readDataToEndOfFile())
            errDone.leave()
        }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        errDone.wait()
        p.waitUntilExit()
        if p.terminationStatus != 0 {
            let msg = String(decoding: errData.get(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw DBError("gcloud failed: \(msg.isEmpty ? "exit \(p.terminationStatus)" : msg)")
        }
        return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Service-account JWT

    static func base64url(_ d: Data) -> String {
        d.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    static func makeJWT(account: ServiceAccount, now: Date) throws -> String {
        let iat = Int(now.timeIntervalSince1970)
        let header = #"{"alg":"RS256","typ":"JWT"}"#
        let claims: [String: Any] = ["iss": account.email, "scope": "https://www.googleapis.com/auth/bigquery",
                                     "aud": account.tokenURI, "iat": iat, "exp": iat + 3600]
        let claimData = try JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys, .withoutEscapingSlashes])
        let signingInput = base64url(Data(header.utf8)) + "." + base64url(claimData)
        let key = try privateKey(pem: account.privateKeyPEM)
        var error: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(signingInput.utf8) as CFData, &error) else {
            throw DBError("Can't sign with the key file: \(error?.takeRetainedValue().localizedDescription ?? "unknown error")")
        }
        return signingInput + "." + base64url(sig as Data)
    }

    /// Reads a PEM RSA key; PKCS#8 ("BEGIN PRIVATE KEY") is unwrapped to the PKCS#1 form Security wants.
    static func privateKey(pem: String) throws -> SecKey {
        let isPKCS1 = pem.contains("BEGIN RSA PRIVATE KEY")
        let b64 = pem.split(separator: "\n").filter { !$0.hasPrefix("-----") }.joined()
            .replacingOccurrences(of: "\r", with: "")
        guard var der = Data(base64Encoded: b64).map([UInt8].init) else { throw DBError("The private key isn't valid PEM") }
        if !isPKCS1 {
            // PrivateKeyInfo ::= SEQUENCE { INTEGER version, SEQUENCE algorithm, OCTET STRING privateKey }
            guard let outer = derElement(der, 0), outer.tag == 0x30,
                  let version = derElement(der, outer.content.lowerBound), version.tag == 0x02,
                  let alg = derElement(der, version.end), alg.tag == 0x30,
                  let octets = derElement(der, alg.end), octets.tag == 0x04 else {
                throw DBError("The private key isn't a PKCS#8 RSA key")
            }
            der = Array(der[octets.content])
        }
        let attrs: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(Data(der) as CFData, attrs as CFDictionary, &error) else {
            throw DBError("Can't load the private key: \(error?.takeRetainedValue().localizedDescription ?? "unknown error")")
        }
        return key
    }

    private static func derElement(_ b: [UInt8], _ at: Int) -> (tag: UInt8, content: Range<Int>, end: Int)? {
        guard at + 2 <= b.count else { return nil }
        let tag = b[at]
        var len = Int(b[at + 1])
        var p = at + 2
        if len & 0x80 != 0 {
            let n = len & 0x7f
            guard n <= 4, p + n <= b.count else { return nil }
            len = b[p..<(p + n)].reduce(0) { $0 << 8 | Int($1) }
            p += n
        }
        guard p + len <= b.count else { return nil }
        return (tag, p..<(p + len), p + len)
    }

    // MARK: - Rows

    /// Turns the API's f/v rows into text cells following the schema.
    static func cells(fields: [[String: Any]], rows: [[String: Any]]) -> [[Cell]] {
        rows.map { row in
            let values = row["f"] as? [[String: Any]] ?? []
            return fields.enumerated().map { i, field in
                let v = i < values.count ? values[i]["v"] : nil
                return text(field: field, value: v, nested: false)
            }
        }
    }

    private static func text(field: [String: Any], value: Any?, nested: Bool) -> String? {
        guard let value, !(value is NSNull) else { return nested ? "null" : nil }
        let type = field["type"] as? String ?? "STRING"
        if field["mode"] as? String == "REPEATED", let items = value as? [[String: Any]] {
            var element = field
            element["mode"] = "NULLABLE"
            return "[" + items.map { text(field: element, value: $0["v"], nested: true) ?? "null" }.joined(separator: ",") + "]"
        }
        if type == "RECORD" || type == "STRUCT" {
            let subs = field["fields"] as? [[String: Any]] ?? []
            let vals = (value as? [String: Any])?["f"] as? [[String: Any]] ?? []
            let parts = subs.enumerated().map { i, f -> String in
                let v = i < vals.count ? vals[i]["v"] : nil
                return jsonString(f["name"] as? String ?? "") + ":" + (text(field: f, value: v, nested: true) ?? "null")
            }
            return "{" + parts.joined(separator: ",") + "}"
        }
        if value is [Any] || value is [String: Any] {
            let d = (try? JSONSerialization.data(withJSONObject: value)) ?? Data()
            return String(decoding: d, as: UTF8.self)
        }
        var s = (value as? String) ?? "\(value)"
        if type == "TIMESTAMP" { s = timestamp(s) }
        guard nested else { return s }
        switch type {
        case "FLOAT", "FLOAT64":
            return Double(s)?.isFinite == true ? s : jsonString(s)
        case "INTEGER", "INT64", "BOOLEAN", "BOOL": return s
        case "JSON": return s
        default: return jsonString(s)
        }
    }

    private static func jsonString(_ s: String) -> String {
        let d = (try? JSONSerialization.data(withJSONObject: [s], options: [.withoutEscapingSlashes])) ?? Data()
        return String(String(decoding: d, as: UTF8.self).dropFirst().dropLast())
    }

    /// Integer microseconds (or float seconds such as "1.7E9") to "yyyy-MM-dd HH:mm:ss.SSSSSS UTC".
    static func timestamp(_ raw: String) -> String {
        var micros: Int64
        if raw.contains("E") || raw.contains("e") || raw.contains(".") {
            guard let d = Decimal(string: raw) else { return raw }
            micros = NSDecimalNumber(decimal: d * 1_000_000).int64Value
        } else {
            guard let v = Int64(raw) else { return raw }
            micros = v
        }
        let perDay: Int64 = 86_400_000_000
        var days = micros / perDay
        var rest = micros % perDay
        if rest < 0 { rest += perDay; days -= 1 }
        let z = Int(days) + 719_468
        let era = (z >= 0 ? z : z - 146_096) / 146_097
        let doe = z - era * 146_097
        let yoe = (doe - doe / 1460 + doe / 36524 - doe / 146_096) / 365
        let doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
        let mp = (5 * doy + 2) / 153
        let d = doy - (153 * mp + 2) / 5 + 1
        let m = mp < 10 ? mp + 3 : mp - 9
        let y = yoe + era * 400 + (m <= 2 ? 1 : 0)
        let secs = rest / 1_000_000
        return String(format: "%04d-%02d-%02d %02lld:%02lld:%02lld.%06lld UTC",
                      y, m, d, secs / 3600, secs / 60 % 60, secs % 60, rest % 1_000_000)
    }
}

/// A value handed between threads under a lock (`value` is only touched inside `lock`, hence `@unchecked`).
final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ v: T) { lock.withLock { value = v } }
    /// Read-modify-write in one go, under the lock.
    func update<R>(_ body: (inout T) -> R) -> R { lock.withLock { body(&value) } }
}
