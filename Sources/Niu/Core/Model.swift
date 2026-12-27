import Foundation

/// Every kind of connection the app can open: the databases, then the APIs shown as one (Business Central).
enum DBKind: String, Codable, CaseIterable, Identifiable {
    case postgres, mysql, mariadb, sqlserver, sqlite, csv, bigquery, redis, mongo, duckdb, businesscentral, steampipe, pawrly, openapi, odata, graphql

    var id: String { rawValue }

    var title: String {
        switch self {
        case .postgres: return "PostgreSQL"
        case .mysql: return "MySQL"
        case .mariadb: return "MariaDB"
        case .sqlserver: return "SQL Server"
        case .sqlite: return "SQLite"
        case .csv: return "CSV"
        case .bigquery: return "BigQuery"
        case .redis: return "Redis"
        case .mongo: return "MongoDB"
        case .duckdb: return "DuckDB"
        case .steampipe: return "Steampipe"
        case .pawrly: return "Pawrly"
        case .openapi: return "OpenAPI"
        case .odata: return "OData"
        case .graphql: return "GraphQL"
        case .businesscentral: return "Business Central"
        }
    }

    /// A server the kind also connects to, named under the kind in the connection editor's kind picker: Valkey speaks
    /// Redis's protocol, so the Redis kind covers it (nothing else is renamed or stored for it).
    var alsoCovers: String? { self == .redis ? "Valkey" : nil }

    /// The name under the kind's tile in the connection editor: a two-word name on two lines rather than shrunk.
    var tileTitle: String { self == .businesscentral ? "Business\nCentral" : title }

    var short: String {
        switch self {
        case .postgres: return "Pg"
        case .mysql: return "My"
        case .mariadb: return "Ma"
        case .sqlserver: return "Ms"
        case .sqlite: return "Sl"
        case .csv: return "Cv"
        case .bigquery: return "Bq"
        case .redis: return "Re"
        case .mongo: return "Mg"
        case .duckdb: return "Du"
        case .steampipe: return "Sp"
        case .pawrly: return "Pw"
        case .openapi: return "OA"
        case .odata: return "Od"
        case .graphql: return "Gq"
        case .businesscentral: return "BC"
        }
    }

    var defaultPort: Int {
        switch self {
        case .steampipe: return 9193
        case .postgres: return 5432
        case .mysql, .mariadb: return 3306
        case .sqlserver: return 1433
        case .redis: return 6379
        case .mongo: return 27017
        default: return 0
        }
    }

    /// Databases reached through a file on this Mac.
    var isFileBased: Bool { self == .sqlite || self == .csv || self == .duckdb }
    var isSQL: Bool { self != .redis && self != .mongo && !isAPI }
    /// An API read as a database (Business Central: its API families are the databases, its companies the schemas,
    /// its entity sets the tables), listed apart from the databases in the connection editor.
    var isAPI: Bool { self == .businesscentral || self == .openapi || self == .odata || self == .graphql }
    var readOnlySource: Bool { [.openapi, .odata, .graphql, .steampipe, .pawrly, .duckdb].contains(self) }
    var overAPI: Bool { isAPI || self == .steampipe || self == .pawrly }
    /// The kinds of the editor's first row, and of its second.
    static var databaseKinds: [DBKind] { allCases.filter { !$0.overAPI } }
    static var apiKinds: [DBKind] { allCases.filter(\.overAPI) }
}

/// Colour tag shown on a connection.
enum EnvTag: String, Codable, CaseIterable, Identifiable {
    case local, development, testing, staging, production
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
}

/// The SSH server a connection's tunnel goes through (see `SSHTunnel`). `host` may be a Host alias of the ssh
/// config; an empty user, port 22 (or 0) and an empty key path leave those to ssh and its config.
struct SSHConfig: Hashable {
    var enabled = false
    var host = ""
    /// 0 (new connections) and 22 (older ones) both leave the port to ssh.
    var port = 0
    var user = ""
    var password = ""
    var useKey = false
    var keyPath = ""
    /// A key's passphrase typed when connecting: in memory only, never saved (not a stored secret).
    var passphrase = ""
}

struct ConnectionConfig: Identifiable, Hashable {
    var id = UUID()
    var name: String = ""
    var kind: DBKind = .postgres
    var tag: EnvTag = .local
    var host: String = "127.0.0.1"
    var port: Int = 5432
    var user: String = ""
    /// A secret: see `Secrets` for how it is kept.
    var password: String = ""
    var database: String = ""
    var filePath: String = ""
    var useTLS: Bool = false
    /// "Don't check the certificate (insecure)": with TLS, any certificate is accepted (a self-signed server). Off by
    /// default: the chain is checked against this Mac's trusted roots and the name against `tlsServerName`.
    var tlsSkipVerify: Bool = false
    /// Not saved: the name TLS checks the certificate against when the driver connects somewhere else (an SSH
    /// tunnel's local port); empty means `host`. Set by `DBSession` on the copy the drivers get.
    var tlsHost: String = ""
    /// Name of the group the connection is listed under; empty for none.
    var group: String = ""
    var ssh = SSHConfig()
    /// Free-form options: bigquery.project, bigquery.keyFile, bigquery.location,
    /// mongo.uri, mongo.authSource, redis.queuePrefixes, csv.delimiter, csv.header, csv.decimal, csv.thousands, csv.columns ...
    var options: [String: String] = [:]

    func opt(_ key: String, _ fallback: String = "") -> String {
        let v = options[key] ?? ""
        return v.isEmpty ? fallback : v
    }

    var subtitle: String {
        switch kind {
        case .duckdb where filePath.isEmpty: return ":memory:"
        case .pawrly: return opt("pawrly.workspace", opt("service.url"))
        case .openapi, .odata, .graphql: return opt("service.url")
        case .sqlite, .csv, .duckdb: return (filePath as NSString).abbreviatingWithTildeInPath
        case .bigquery: return opt("bigquery.project", "project")
        case .businesscentral:
            let env = opt(BusinessCentralDriver.environmentOption, "production")
            return opt(BusinessCentralDriver.rootOption).isEmpty ? opt(BusinessCentralDriver.tenantOption, "tenant") + " / " + env
                : opt(BusinessCentralDriver.rootOption)
        case .mongo where !opt("mongo.uri").isEmpty: return MongoURIRedactor.redact(opt("mongo.uri"))
        default:
            let db = database.isEmpty ? "" : " : \(database)"
            return "\(host):\(port)\(db)"
        }
    }
}

enum MongoURIRedactor {
    static func redact(_ uri: String) -> String {
        guard let at = uri.range(of: "@"), let scheme = uri.range(of: "://") else { return uri }
        return String(uri[..<scheme.upperBound]) + "•••@" + String(uri[at.upperBound...])
    }
}

/// A table, view or collection inside a database.
struct TableRef: Hashable, Identifiable {
    enum Kind: String { case table, view, collection, system }
    var schema: String?
    var name: String
    var kind: Kind = .table
    /// A view whose rows are stored (PostgreSQL, BigQuery materialized views): a `.view` for everything else, its
    /// own icon in the sidebar, and DROP MATERIALIZED VIEW. Not part of what makes two refs the same object.
    var materialized = false
    var id: String { (schema.map { $0 + "." } ?? "") + name }

    init(schema: String? = nil, name: String, kind: Kind = .table, materialized: Bool = false) {
        self.schema = schema
        self.name = name
        self.kind = kind
        self.materialized = materialized
    }

    static func == (a: TableRef, b: TableRef) -> Bool { a.schema == b.schema && a.name == b.name && a.kind == b.kind }
    func hash(into h: inout Hasher) { h.combine(schema); h.combine(name); h.combine(kind) }
}

struct ColumnInfo: Hashable {
    var name: String
    var typeName: String = ""
    /// Where the column's values come from, as the driver read it with the rows (a query tab decides from it whether
    /// its rows can be edited, `QueryResultSource`). Nil: the driver does not say (SQL Server, BigQuery).
    var source: ColumnSource? = nil
    /// SQLite only: the result has no number type for the column (`SUM(total)` has no declared type), but every value
    /// in it is a number.
    var holdsNumbers = false
}

/// The table column a result column comes from, as the server describes the result.
enum ColumnSource: Hashable {
    /// PostgreSQL's row description: the table's OID and the column's number (both 0 for an expression).
    case postgres(table: UInt32, column: Int16)
    /// MySQL / MariaDB (`schema`, `org_table`, `org_name` of the column definition) and SQLite (column metadata).
    case table(schema: String?, table: String, column: String)
    /// The server says it is not a table column (an expression, a literal, an aggregate).
    case computed
}

/// One cell: nil is SQL NULL, everything else is shown as text.
typealias Cell = String?

struct ResultSet {
    var columns: [ColumnInfo] = []
    var rows: [[Cell]] = []
    var affectedRows: Int? = nil
    var message: String? = nil
    var elapsed: TimeInterval = 0

    var isEmptyResult: Bool { columns.isEmpty }
}

struct ColumnDef: Hashable, Identifiable {
    var name: String
    var type: String
    var nullable: Bool = true
    var defaultValue: String? = nil
    var isPrimaryKey: Bool = false
    var extra: String = ""
    var comment: String = ""
    var id: String { name }
}

struct IndexDef: Hashable, Identifiable {
    var name: String
    var columns: [String]
    var unique: Bool = false
    var primary: Bool = false
    var method: String = ""
    var id: String { name }
}

struct DBError: LocalizedError, CustomStringConvertible {
    var message: String
    /// The server's SQLSTATE, when it sends one (PostgreSQL).
    var sqlState: String?
    /// Set only when socket I/O observed a disconnect. A local deadline leaves this false.
    let connectionLost: Bool
    init(_ message: String, sqlState: String? = nil, connectionLost: Bool = false) {
        self.message = message
        self.sqlState = sqlState
        self.connectionLost = connectionLost
    }
    var errorDescription: String? { message }
    var description: String { message }
}
