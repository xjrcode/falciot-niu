import Foundation

/// Reads the connections of a DBeaver workspace file, `data-sources.json`, that the person picked. Nothing else is
/// read: not `credentials-config.json` (where DBeaver keeps passwords and, in current versions, user names,
/// encrypted), nor any file the connections name (key files, SQLite databases): their paths are copied as text.
///
/// The shape is the one DBeaver's own serializer writes (`DataSourceSerializerModern` in DBeaver's open-source
/// repository, read for this): an object with `connections` (an object keyed by connection id) and `folders` (keyed
/// by the folder's full path, nested folders joined by "/"). Each connection: `provider`, `driver`, `name`, `folder`,
/// and `configuration` with `host`, `port` (a string, or a number), `database`, `url`, `type` (connection type: dev,
/// test, prod or one of the person's own) and `handlers` (network handlers by id: `ssh_tunnel`, and per driver an
/// SSL one such as `postgre_ssl`, each with `enabled` and `properties`). Unknown keys are ignored, a missing optional
/// key is fine, a value of another type counts as missing; never a crash.
enum DBeaverImport {
    /// DBeaver's provider ids (and, for providers that serve several engines, driver ids) this app can open.
    /// Providers from DBeaver's open-source plugins (`plugin.xml` of each); MongoDB and Redis come from DBeaver's paid
    /// editions, whose ids are not public: any provider id that names them is taken.
    static func kind(provider: String, driver: String) -> DBKind? {
        let p = provider.lowercased(), d = driver.lowercased()
        switch p {
        case "postgresql":
            // The plain PostgreSQL drivers; Redshift, CockroachDB and the other engines served by the same provider
            // are not PostgreSQL enough to be opened as it.
            return d.isEmpty || d == "postgres-jdbc" || d == "postgresql" ? .postgres : nil
        case "mysql":
            if d.contains("maria") { return .mariadb }
            return d.isEmpty || d.hasPrefix("mysql") ? .mysql : nil
        case "mariadb":
            return .mariadb
        case "sqlserver":
            return ["", "microsoft", "azure", "jtds"].contains(d) ? .sqlserver : nil
        case "mssql":
            return d.isEmpty || d.hasPrefix("mssql") ? .sqlserver : nil
        case "sqlite":
            return d.isEmpty || d.hasPrefix("sqlite") ? .sqlite : nil
        case "generic":
            // Older workspaces list some engines under the generic provider.
            if d.hasPrefix("sqlite") { return .sqlite }
            if d.hasPrefix("mssql") { return .sqlserver }
            return nil
        case "bigquery":
            return .bigquery
        default:
            if p.contains("mongo") { return .mongo }
            if p.contains("redis") { return .redis }
            return nil
        }
    }

    /// DBeaver's built-in connection types (`DBPConnectionType`: dev, test, prod); the person's own types are local.
    static func tag(_ type: String) -> EnvTag {
        switch type.lowercased() {
        case "dev": return .development
        case "test": return .testing
        case "prod": return .production
        default: return .local
        }
    }

    static func read(_ data: Data) throws -> ConnectionImport.Result {
        guard let object = try? JSONSerialization.jsonObject(with: data), let root = object as? [String: Any] else {
            throw DBError(L("This is not a DBeaver data-sources.json file: it is not JSON. (An encrypted DBeaver project keeps it encrypted; it cannot be read.)"))
        }
        guard let conns = root["connections"] as? [String: Any] else {
            throw DBError(L("This is not a DBeaver data-sources.json file: it has no connections."))
        }
        var r = ConnectionImport.Result()
        // In a stable order (by name, then id), so the result and its report read the same each time.
        let entries = conns.compactMap { (id, v) -> (String, [String: Any])? in
            guard let d = v as? [String: Any] else { return nil }
            return (id, d)
        }.sorted { (str($0.1["name"]) ?? $0.0, $0.0) < (str($1.1["name"]) ?? $1.0, $1.0) }
        r.unreadable = conns.filter { !($0.value is [String: Any]) }.map(\.key).sorted()
        for (id, d) in entries {
            let provider = str(d["provider"]) ?? "", driver = str(d["driver"]) ?? ""
            guard let kind = Self.kind(provider: provider, driver: driver) else {
                let label = provider.isEmpty ? (driver.isEmpty ? "?" : driver) : (driver.isEmpty || driver == provider ? provider : "\(provider) (\(driver))")
                r.unsupported[label, default: 0] += 1
                continue
            }
            let cfg = d["configuration"] as? [String: Any] ?? [:]
            var c = ConnectionConfig()
            c.id = ConnectionImport.stableID(.dbeaver, id)
            c.kind = kind
            c.name = str(d["name"]) ?? id
            c.group = (str(d["folder"]) ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            c.tag = tag(str(cfg["type"]) ?? "")
            let url = str(cfg["url"]) ?? ""
            let fromURL = JDBCAddress(url)
            let database = str(cfg["database"]) ?? fromURL.database ?? ""
            switch kind {
            case .sqlite:
                c.host = ""
                c.port = 0
                c.filePath = database.isEmpty ? (url.lowercased().hasPrefix("jdbc:sqlite:") ? String(url.dropFirst(12)) : "") : database
            case .bigquery:
                // DBeaver passes the database field to its driver as the project id.
                c.host = ""
                c.port = 0
                if !database.isEmpty { c.options["bigquery.project"] = database }
            default:
                let host = str(cfg["host"]) ?? fromURL.host ?? ""
                c.host = host.isEmpty ? "127.0.0.1" : host
                c.port = int(cfg["port"]) ?? fromURL.port ?? kind.defaultPort
                c.database = database
                // Current versions keep the user with the password in credentials-config.json; older ones wrote it
                // here. A password here is never read.
                c.user = str(cfg["user"]) ?? ""
                if c.user.isEmpty && kind != .redis { r.withoutUser += 1 }
                c.useTLS = tls(cfg, kind: kind)
            }
            let handlers = cfg["handlers"] as? [String: Any] ?? [:]
            if !kind.isFileBased && kind != .bigquery, let ssh = handlers["ssh_tunnel"] as? [String: Any], (ssh["enabled"] as? Bool) != false {
                let p = ssh["properties"] as? [String: Any] ?? [:]
                let auth = (str(p["authType"]) ?? "").uppercased()
                c.ssh = SSHConfig(enabled: true, host: str(p["host"]) ?? "", port: int(p["port"]) ?? 0,
                                  user: str(ssh["user"]) ?? str(p["user"]) ?? "", password: "",
                                  useKey: auth == "PUBLIC_KEY" || auth == "AGENT", keyPath: auth == "PUBLIC_KEY" ? str(p["keyPath"]) ?? "" : "")
                r.overSSH += 1
            }
            r.connections.append(c)
        }
        return r
    }

    /// TLS where DBeaver's settings say it unambiguously: an enabled SSL handler of the driver (`postgre_ssl`,
    /// `mysql_ssl`, `mssql_ssl`, `mongo_ssl`…) whose mode is not one that may connect without it (`disable`, `allow`,
    /// `prefer`), or the driver properties `ssl=true`, `sslmode` require / verify-ca / verify-full, `encrypt=true`.
    /// The certificate is checked as usual: a mode that skips the check is not copied (it can be ticked in the editor).
    static func tls(_ cfg: [String: Any], kind: DBKind) -> Bool {
        let weak: Set<String> = ["disable", "disabled", "allow", "prefer", "preferred"]
        let handlers = cfg["handlers"] as? [String: Any] ?? [:]
        for (id, v) in handlers where id.lowercased() == "ssl" || id.lowercased().hasSuffix("_ssl") {
            guard let h = v as? [String: Any], (h["enabled"] as? Bool) == true else { continue }
            let p = h["properties"] as? [String: Any] ?? [:]
            let mode = (str(p["sslMode"]) ?? str(p["ssl.sslMode"]) ?? str(p["ssl.mode"]) ?? "").lowercased()
            if !weak.contains(mode) { return true }
        }
        let props = (cfg["properties"] as? [String: Any] ?? [:]).reduce(into: [String: String]()) { $0[$1.key.lowercased()] = str($1.value)?.lowercased() }
        if props["ssl"] == "true" || props["encrypt"] == "true" { return true }
        if let m = props["sslmode"], ["require", "verify-ca", "verify-full", "required", "verify_ca", "verify_identity"].contains(m) { return true }
        return false
    }

    /// A string value (a number written as one too); nil when missing or empty.
    static func str(_ v: Any?) -> String? {
        switch v {
        case let s as String: let t = s.trimmingCharacters(in: .whitespaces); return t.isEmpty ? nil : t
        case let n as NSNumber where CFGetTypeID(n) != CFBooleanGetTypeID(): return n.stringValue
        default: return nil
        }
    }

    /// A port: a number or a string of digits, 1–65535.
    static func int(_ v: Any?) -> Int? {
        guard let s = str(v), let n = Int(s), (1...65535).contains(n) else { return nil }
        return n
    }
}

/// Host, port and database read from a JDBC URL (`jdbc:postgresql://host:5432/db?…`,
/// `jdbc:sqlserver://host:1433;databaseName=db`), for connections DBeaver saved as a URL only. Anything it cannot
/// read is nil.
struct JDBCAddress {
    var host: String?
    var port: Int?
    var database: String?

    init(_ url: String) {
        guard let r = url.range(of: "://") else { return }
        var rest = Substring(url[r.upperBound...])
        var params = ""
        if let semi = rest.firstIndex(of: ";") { params = String(rest[rest.index(after: semi)...]); rest = rest[..<semi] }
        if let q = rest.firstIndex(of: "?") { rest = rest[..<q] }
        var authority = rest
        if let slash = rest.firstIndex(of: "/") {
            authority = rest[..<slash]
            let db = rest[rest.index(after: slash)...]
            if !db.isEmpty { database = String(db) }
        }
        if let at = authority.lastIndex(of: "@") { authority = authority[authority.index(after: at)...] }   // never user:password
        if let first = authority.split(separator: ",").first {
            var h = String(first)
            if let colon = h.lastIndex(of: ":"), !h.hasSuffix("]"), let p = Int(h[h.index(after: colon)...]) {
                port = (1...65535).contains(p) ? p : nil
                h = String(h[..<colon])
            }
            if !h.isEmpty { host = h }
        }
        for pair in params.split(separator: ";") {
            let kv = pair.split(separator: "=", maxSplits: 1)
            if kv.count == 2, ["databasename", "database"].contains(kv[0].lowercased()), database == nil { database = String(kv[1]) }
        }
    }
}
