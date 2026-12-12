import Foundation
import CryptoKit

// Statements for roles (PostgreSQL) and accounts (MySQL, MariaDB). Pure: a model in, `PreparedStatement`s out, nothing
// sent anywhere. Every name is quoted as an identifier and every value as a literal of the dialect; passwords appear
// in `sql` only, `shown` has `'********'` in their place.

/// PostgreSQL role attributes that are switched on and off (`LOGIN` / `NOLOGIN`…).
enum PGRoleAttribute: String, CaseIterable, Sendable {
    case login = "LOGIN", superuser = "SUPERUSER", createdb = "CREATEDB", createrole = "CREATEROLE"
    case replication = "REPLICATION", bypassrls = "BYPASSRLS", inherit = "INHERIT"

    func clause(_ on: Bool) -> String { (on ? "" : "NO") + rawValue }
    /// Only a superuser can change these.
    var needsSuperuser: Bool { self == .superuser || self == .replication || self == .bypassrls }
}

/// Privileges on a database, a schema and the tables of a schema, as `GRANT` names them.
enum PGPrivilege {
    static let database = ["CONNECT", "CREATE", "TEMPORARY"]
    static let schema = ["USAGE", "CREATE"]
    static let table = ["SELECT", "INSERT", "UPDATE", "DELETE", "TRUNCATE", "REFERENCES", "TRIGGER"]
    static let sequence = ["USAGE", "SELECT", "UPDATE"]
    static let routine = ["EXECUTE"]
    static let type = ["USAGE"]
    static let largeObject = ["SELECT", "UPDATE"]
    /// What a column takes (`GRANT SELECT (col) ON TABLE …`).
    static let column = ["SELECT", "INSERT", "UPDATE", "REFERENCES"]

    /// The table privileges of a server (`server_version_num`): MAINTAIN from PostgreSQL 17.
    static func table(version: Int) -> [String] { version >= 170000 ? table + ["MAINTAIN"] : table }
}

/// The kinds of future objects `ALTER DEFAULT PRIVILEGES` covers, by `pg_default_acl.defaclobjtype`.
enum PGDefaultObjectType: String, CaseIterable, Sendable, Hashable {
    case tables = "r", sequences = "S", functions = "f", types = "T", schemas = "n", largeObjects = "L"

    var keyword: String {
        switch self {
        case .tables: return "TABLES"
        case .sequences: return "SEQUENCES"
        case .functions: return "FUNCTIONS"
        case .types: return "TYPES"
        case .schemas: return "SCHEMAS"
        case .largeObjects: return "LARGE OBJECTS"
        }
    }

    /// `IN SCHEMA` is refused for schemas and large objects: those rules are for every schema.
    var perSchema: Bool { self != .schemas && self != .largeObjects }

    /// Large objects from PostgreSQL 18.
    func available(version: Int) -> Bool { self != .largeObjects || version >= 180000 }

    func privileges(version: Int) -> [String] {
        switch self {
        case .tables: return PGPrivilege.table(version: version)
        case .sequences: return PGPrivilege.sequence
        case .functions: return PGPrivilege.routine
        case .types: return PGPrivilege.type
        case .schemas: return PGPrivilege.schema
        case .largeObjects: return PGPrivilege.largeObject
        }
    }
}

/// A table, view, sequence or routine that GRANT names one at a time.
struct PGObjectRef: Hashable, Sendable {
    enum Kind: String, Sendable { case table, view, materializedView, foreignTable, sequence, function, procedure, aggregate }
    var kind: Kind
    var schema: String
    var name: String
    /// Routines: `pg_get_function_identity_arguments`, which picks the overload.
    var arguments = ""

    var isRoutine: Bool { kind == .function || kind == .procedure || kind == .aggregate }
    var isRelation: Bool { !isRoutine && kind != .sequence }
    /// What `GRANT … ON` takes: `TABLE "s"."t"`, `SEQUENCE …`, `ROUTINE "s"."f"(integer)` (ROUTINE covers functions,
    /// procedures and aggregates).
    var target: String {
        let q = PGRoleSQL.ident(schema) + "." + PGRoleSQL.ident(name)
        if isRoutine { return "ROUTINE \(q)(\(arguments))" }
        return (kind == .sequence ? "SEQUENCE " : "TABLE ") + q
    }
    /// Stable within a database: the staging key and the list's selection.
    var id: String { kind.rawValue + ":" + schema + "." + name + (isRoutine ? "(" + arguments + ")" : "") }
    var display: String { schema + "." + name + (isRoutine ? "(" + arguments + ")" : "") }

    func privileges(version: Int) -> [String] {
        if isRoutine { return PGPrivilege.routine }
        if kind == .sequence { return PGPrivilege.sequence }
        return PGPrivilege.table(version: version)
    }
}

enum PGRoleSQL {
    static let mask = "'" + SecretMask.placeholder + "'"

    static func ident(_ s: String) -> String { SQLDialect.postgres.quoteIdent(s) }

    /// A string literal that reads the same whatever `standard_conforming_strings` says: `E'…'` (backslashes doubled)
    /// when the value has a backslash, `'…'` otherwise.
    static func literal(_ s: String) -> String {
        let q = s.replacingOccurrences(of: "'", with: "''")
        return s.contains("\\") ? "E'" + q.replacingOccurrences(of: "\\", with: "\\\\") + "'" : "'" + q + "'"
    }

    /// The password as it goes in the statement: a SCRAM-SHA-256 verifier made here (the server stores it as it is, so
    /// the password itself never reaches the server, its logs or `pg_stat_statements`), or the literal password when
    /// it has characters outside printable ASCII (SASLprep would have to normalise them as the server does).
    static func passwordValue(_ password: String, salt: [UInt8]? = nil) -> (literal: String, secrets: [String]) {
        if let v = PGScram.verifier(password, salt: salt) { return ("'" + v + "'", [password, v]) }
        let lit = literal(password)
        return (lit, [password, String(lit.drop { $0 != "'" }.dropFirst().dropLast())])
    }

    struct NewRole {
        var name = ""
        var attributes: [PGRoleAttribute: Bool] = [.login: true, .inherit: true]
        var connectionLimit: Int?
        var validUntil: String?
        var password: String?
        var memberOf: [String] = []
    }

    static func create(_ r: NewRole, salt: [UInt8]? = nil) -> PreparedStatement {
        var head = "CREATE ROLE \(ident(r.name)) WITH"
        for a in PGRoleAttribute.allCases {
            let on = r.attributes[a] ?? (a == .inherit)
            head += " " + a.clause(on)
        }
        if let n = r.connectionLimit { head += " CONNECTION LIMIT \(n)" }
        if let v = r.validUntil, !v.isEmpty { head += " VALID UNTIL \(literal(v))" }
        var tail = ""
        if !r.memberOf.isEmpty { tail = " IN ROLE " + r.memberOf.map(ident).joined(separator: ", ") }
        guard let pw = r.password, !pw.isEmpty else { return PreparedStatement(head + tail) }
        let p = passwordValue(pw, salt: salt)
        return PreparedStatement(sql: head + " PASSWORD " + p.literal + tail, shown: head + " PASSWORD " + mask + tail, secrets: p.secrets)
    }

    static func setAttribute(_ role: String, _ a: PGRoleAttribute, _ on: Bool) -> PreparedStatement {
        PreparedStatement("ALTER ROLE \(ident(role)) WITH \(a.clause(on))")
    }

    /// -1: no limit.
    static func setConnectionLimit(_ role: String, _ n: Int) -> PreparedStatement {
        PreparedStatement("ALTER ROLE \(ident(role)) WITH CONNECTION LIMIT \(n)")
    }

    /// Nil or empty: the password never expires (`'infinity'`).
    static func setValidUntil(_ role: String, _ when: String?) -> PreparedStatement {
        let v = (when?.isEmpty ?? true) ? "infinity" : when!
        return PreparedStatement("ALTER ROLE \(ident(role)) WITH VALID UNTIL \(literal(v))")
    }

    /// Nil: removes the password (`PASSWORD NULL`).
    static func setPassword(_ role: String, _ password: String?, salt: [UInt8]? = nil) -> PreparedStatement {
        let head = "ALTER ROLE \(ident(role)) WITH PASSWORD "
        guard let pw = password else { return PreparedStatement(head + "NULL") }
        let p = passwordValue(pw, salt: salt)
        return PreparedStatement(sql: head + p.literal, shown: head + mask, secrets: p.secrets)
    }

    static func rename(_ role: String, to new: String) -> PreparedStatement {
        PreparedStatement("ALTER ROLE \(ident(role)) RENAME TO \(ident(new))")
    }

    static func drop(_ role: String) -> PreparedStatement { PreparedStatement("DROP ROLE \(ident(role))") }

    static func membership(_ role: String, in parent: String, grant: Bool) -> PreparedStatement {
        PreparedStatement(grant ? "GRANT \(ident(parent)) TO \(ident(role))" : "REVOKE \(ident(parent)) FROM \(ident(role))")
    }

    /// Only the privilege names GRANT knows go in: anything else is refused (nil).
    static func database(_ privilege: String, on db: String, role: String, grant: Bool) -> PreparedStatement? {
        guard PGPrivilege.database.contains(privilege) else { return nil }
        return PreparedStatement(grant ? "GRANT \(privilege) ON DATABASE \(ident(db)) TO \(ident(role))"
                                       : "REVOKE \(privilege) ON DATABASE \(ident(db)) FROM \(ident(role))")
    }

    static func schema(_ privilege: String, on schema: String, role: String, grant: Bool) -> PreparedStatement? {
        guard PGPrivilege.schema.contains(privilege) else { return nil }
        return PreparedStatement(grant ? "GRANT \(privilege) ON SCHEMA \(ident(schema)) TO \(ident(role))"
                                       : "REVOKE \(privilege) ON SCHEMA \(ident(schema)) FROM \(ident(role))")
    }

    /// Tables, views, materialized views and foreign tables of the schema (what `ALL TABLES IN SCHEMA` covers).
    static func allTables(_ privilege: String, in schema: String, role: String, grant: Bool) -> PreparedStatement? {
        guard PGPrivilege.table.contains(privilege) else { return nil }
        return PreparedStatement(grant ? "GRANT \(privilege) ON ALL TABLES IN SCHEMA \(ident(schema)) TO \(ident(role))"
                                       : "REVOKE \(privilege) ON ALL TABLES IN SCHEMA \(ident(schema)) FROM \(ident(role))")
    }

    /// `ALTER DEFAULT PRIVILEGES FOR ROLE <grantor> [IN SCHEMA <schema>] GRANT … ON TABLES TO <role>`: what objects
    /// `grantor` creates from now on give to `role`. `schema` nil: in every schema (the only form for schemas and
    /// large objects). Privileges outside the type's list are refused.
    static func defaultPrivilege(_ privilege: String, type: PGDefaultObjectType, grantor: String, schema: String?, role: String,
                                 grant: Bool) -> PreparedStatement? {
        guard type.privileges(version: .max).contains(privilege), schema == nil || type.perSchema else { return nil }
        let head = "ALTER DEFAULT PRIVILEGES FOR ROLE \(ident(grantor))" + (schema.map { " IN SCHEMA \(ident($0))" } ?? "")
        return PreparedStatement(head + (grant ? " GRANT \(privilege) ON \(type.keyword) TO \(ident(role))"
                                              : " REVOKE \(privilege) ON \(type.keyword) FROM \(ident(role))"))
    }

    /// One privilege on one table, view, sequence or routine.
    static func object(_ privilege: String, on o: PGObjectRef, role: String, grant: Bool) -> PreparedStatement? {
        guard o.privileges(version: .max).contains(privilege) else { return nil }
        return PreparedStatement(grant ? "GRANT \(privilege) ON \(o.target) TO \(ident(role))"
                                       : "REVOKE \(privilege) ON \(o.target) FROM \(ident(role))")
    }

    /// One privilege on one column of a table or view.
    static func column(_ privilege: String, _ column: String, on o: PGObjectRef, role: String, grant: Bool) -> PreparedStatement? {
        guard o.isRelation, PGPrivilege.column.contains(privilege) else { return nil }
        let what = "\(privilege) (\(ident(column))) ON \(o.target)"
        return PreparedStatement(grant ? "GRANT \(what) TO \(ident(role))" : "REVOKE \(what) FROM \(ident(role))")
    }

    /// What has to run, in each database that has objects of the role, before `DROP ROLE` can: shown, never run.
    static func reassignHint(_ role: String, to owner: String) -> String {
        "REASSIGN OWNED BY \(ident(role)) TO \(ident(owner));\nDROP OWNED BY \(ident(role));"
    }
}

/// A SCRAM-SHA-256 verifier as PostgreSQL stores it (`SCRAM-SHA-256$<iterations>:<salt>$<StoredKey>:<ServerKey>`),
/// the way `psql`'s `\password` makes one.
enum PGScram {
    static let iterations = 4096

    /// Nil when the password has characters outside printable ASCII (or is empty).
    static func verifier(_ password: String, salt given: [UInt8]? = nil) -> String? {
        guard !password.isEmpty, password.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value < 0x7f }) else { return nil }
        var salt = given ?? [UInt8](repeating: 0, count: 16)
        if given == nil { _ = SecRandomCopyBytes(kSecRandomDefault, salt.count, &salt) }
        let salted = ScramClient.saltedPassword(password, salt: salt, iterations: iterations)
        let key = SymmetricKey(data: salted)
        let clientKey = Array(HMAC<SHA256>.authenticationCode(for: Array("Client Key".utf8), using: key))
        let storedKey = Array(SHA256.hash(data: clientKey))
        let serverKey = Array(HMAC<SHA256>.authenticationCode(for: Array("Server Key".utf8), using: key))
        func b64(_ b: [UInt8]) -> String { Data(b).base64EncodedString() }
        return "SCRAM-SHA-256$\(iterations):\(b64(salt))$\(b64(storedKey)):\(b64(serverKey))"
    }
}

/// A MySQL or MariaDB account, or role.
struct MySQLAccountRef: Hashable, Sendable {
    var user: String
    var host: String
    /// A MariaDB role: it has no host (mysql.user has ''), and statements name it alone (`role`, never `role`@``).
    /// MySQL roles are accounts with a host and are named like them.
    var hostless = false
    /// As information_schema writes the grantee: `'user'@'host'`, quotes inside not escaped (`'role'@''` for a
    /// MariaDB role).
    var grantee: String { "'" + user + "'@'" + host + "'" }
    var display: String { hostless ? user : user + "@" + host }
}

enum MySQLAccountSQL {
    enum Flavor: Sendable { case mysql, mariadb }

    /// Privileges offered in the checklists. Global: those both servers know under the same name; per database: those
    /// that apply to a database.
    static let globalPrivileges = ["SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "ALTER", "INDEX", "REFERENCES",
                                   "CREATE TEMPORARY TABLES", "LOCK TABLES", "EXECUTE", "CREATE VIEW", "SHOW VIEW",
                                   "CREATE ROUTINE", "ALTER ROUTINE", "EVENT", "TRIGGER", "RELOAD", "SHUTDOWN", "PROCESS",
                                   "FILE", "SHOW DATABASES", "CREATE USER"]
    static let databasePrivileges = ["SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "ALTER", "INDEX", "REFERENCES",
                                     "CREATE TEMPORARY TABLES", "LOCK TABLES", "EXECUTE", "CREATE VIEW", "SHOW VIEW",
                                     "CREATE ROUTINE", "ALTER ROUTINE", "EVENT", "TRIGGER"]
    static let mask = "'" + SecretMask.placeholder + "'"

    /// Privileges offered per table or view (`GRANT … ON db.table`).
    static let tablePrivileges = ["SELECT", "INSERT", "UPDATE", "DELETE", "CREATE", "DROP", "ALTER", "INDEX", "REFERENCES",
                                  "TRIGGER", "CREATE VIEW", "SHOW VIEW"]

    static func account(_ a: MySQLAccountRef) -> String {
        a.hostless ? SQLDialect.mysql.quoteIdent(a.user) : SQLDialect.mysql.quoteIdent(a.user) + "@" + SQLDialect.mysql.quoteIdent(a.host)
    }

    /// A string literal for the server's `sql_mode`: with `NO_BACKSLASH_ESCAPES` a backslash is an ordinary character,
    /// without it it must be doubled. Quotes are doubled either way.
    static func literal(_ s: String, noBackslashEscapes: Bool) -> String {
        var v = s
        if !noBackslashEscapes { v = v.replacingOccurrences(of: "\\", with: "\\\\") }
        return "'" + v.replacingOccurrences(of: "'", with: "''") + "'"
    }

    private static func secret(_ pw: String, _ nbe: Bool) -> (literal: String, secrets: [String]) {
        let lit = literal(pw, noBackslashEscapes: nbe)
        return (lit, [pw, String(lit.dropFirst().dropLast())])
    }

    /// Account statements commit by themselves on both servers: never inside a transaction.
    static func create(_ a: MySQLAccountRef, password: String?, noBackslashEscapes nbe: Bool) -> PreparedStatement {
        let head = "CREATE USER \(account(a))"
        guard let pw = password, !pw.isEmpty else { return PreparedStatement(head, transactional: false) }
        let s = secret(pw, nbe)
        return PreparedStatement(sql: head + " IDENTIFIED BY " + s.literal, shown: head + " IDENTIFIED BY " + mask,
                                 secrets: s.secrets, transactional: false)
    }

    /// MySQL: `ALTER USER … IDENTIFIED BY`, which keeps the account's plugin. MariaDB: `SET PASSWORD … = PASSWORD(…)`,
    /// which keeps it too (MariaDB's `ALTER USER … IDENTIFIED BY` switches it to the default plugin).
    static func setPassword(_ a: MySQLAccountRef, _ pw: String, flavor: Flavor, noBackslashEscapes nbe: Bool) -> PreparedStatement {
        let s = secret(pw, nbe)
        switch flavor {
        case .mysql:
            let head = "ALTER USER \(account(a)) IDENTIFIED BY "
            return PreparedStatement(sql: head + s.literal, shown: head + mask, secrets: s.secrets, transactional: false)
        case .mariadb:
            let head = "SET PASSWORD FOR \(account(a)) = PASSWORD("
            return PreparedStatement(sql: head + s.literal + ")", shown: head + mask + ")", secrets: s.secrets, transactional: false)
        }
    }

    static func lock(_ a: MySQLAccountRef, _ locked: Bool) -> PreparedStatement {
        PreparedStatement("ALTER USER \(account(a)) ACCOUNT \(locked ? "LOCK" : "UNLOCK")", transactional: false)
    }

    static func rename(_ a: MySQLAccountRef, to b: MySQLAccountRef) -> PreparedStatement {
        PreparedStatement("RENAME USER \(account(a)) TO \(account(b))", transactional: false)
    }

    static func drop(_ a: MySQLAccountRef) -> PreparedStatement {
        PreparedStatement("DROP USER \(account(a))", transactional: false)
    }

    // MARK: roles (MySQL 8, MariaDB)

    /// MySQL: a role is an account (`CREATE ROLE 'r'@'%'`); MariaDB: a name alone.
    static func createRole(_ r: MySQLAccountRef) -> PreparedStatement {
        PreparedStatement("CREATE ROLE \(account(r))", transactional: false)
    }

    static func dropRole(_ r: MySQLAccountRef) -> PreparedStatement {
        PreparedStatement("DROP ROLE \(account(r))", transactional: false)
    }

    static func role(_ r: MySQLAccountRef, to a: MySQLAccountRef, grant: Bool) -> PreparedStatement {
        PreparedStatement(grant ? "GRANT \(account(r)) TO \(account(a))" : "REVOKE \(account(r)) FROM \(account(a))",
                          transactional: false)
    }

    /// The roles active at login. MySQL: any number (`SET DEFAULT ROLE a, b TO u`); MariaDB: one at most
    /// (`SET DEFAULT ROLE r FOR u`), so only the first counts there. Empty: NONE. Both refuse a role not granted yet.
    static func defaultRoles(_ roles: [MySQLAccountRef], for a: MySQLAccountRef, flavor: Flavor) -> PreparedStatement {
        let list = flavor == .mariadb ? Array(roles.prefix(1)) : roles
        let names = list.isEmpty ? "NONE" : list.map(account).joined(separator: ", ")
        return PreparedStatement("SET DEFAULT ROLE \(names) \(flavor == .mariadb ? "FOR" : "TO") \(account(a))", transactional: false)
    }

    // MARK: limits, password expiry, TLS (ALTER USER, the same on both servers)

    enum Limit: String, CaseIterable, Sendable {
        case queries = "MAX_QUERIES_PER_HOUR", updates = "MAX_UPDATES_PER_HOUR", connections = "MAX_CONNECTIONS_PER_HOUR"
        case userConnections = "MAX_USER_CONNECTIONS"
    }

    /// 0: no limit.
    static func limit(_ l: Limit, _ n: Int, for a: MySQLAccountRef) -> PreparedStatement? {
        guard n >= 0 else { return nil }
        return PreparedStatement("ALTER USER \(account(a)) WITH \(l.rawValue) \(n)", transactional: false)
    }

    enum Expiry: Equatable, Sendable {
        /// The server's `default_password_lifetime`.
        case serverDefault, never
        case days(Int)
        /// Expire the password now: the account must change it at its next login.
        case now
    }

    static func expiry(_ e: Expiry, for a: MySQLAccountRef) -> PreparedStatement? {
        let tail: String
        switch e {
        case .serverDefault: tail = "PASSWORD EXPIRE DEFAULT"
        case .never: tail = "PASSWORD EXPIRE NEVER"
        case .days(let n): guard n > 0 && n <= 65535 else { return nil }; tail = "PASSWORD EXPIRE INTERVAL \(n) DAY"
        case .now: tail = "PASSWORD EXPIRE"
        }
        return PreparedStatement("ALTER USER \(account(a)) \(tail)", transactional: false)
    }

    /// What the connection must use, as `mysql.user.ssl_type` says: '' NONE, ANY SSL, X509 X509 (SPECIFIED: a
    /// cipher, issuer or subject, only shown).
    enum Require: String, CaseIterable, Sendable {
        case none = "NONE", ssl = "SSL", x509 = "X509"
        init?(sslType: String) {
            switch sslType.uppercased() {
            case "": self = .none
            case "ANY": self = .ssl
            case "X509": self = .x509
            default: return nil
            }
        }
    }

    static func require(_ r: Require, for a: MySQLAccountRef) -> PreparedStatement {
        PreparedStatement("ALTER USER \(account(a)) REQUIRE \(r.rawValue)", transactional: false)
    }

    /// One privilege on one table or view. The database is not a pattern at this level: no escaping.
    static func tablePrivilege(_ p: String, database: String, table: String, account a: MySQLAccountRef, grant: Bool) -> PreparedStatement? {
        guard tablePrivileges.contains(p) else { return nil }
        let on = SQLDialect.mysql.quoteIdent(database) + "." + SQLDialect.mysql.quoteIdent(table)
        return PreparedStatement(grant ? "GRANT \(p) ON \(on) TO \(account(a))" : "REVOKE \(p) ON \(on) FROM \(account(a))",
                                 transactional: false)
    }

    /// `_` and `%` are wildcards in the database name of a GRANT: escaped, so the grant is for that database only.
    static func databasePattern(_ name: String) -> String {
        name.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "_", with: "\\_").replacingOccurrences(of: "%", with: "\\%")
    }

    /// The database a grant pattern names when it names exactly one (`sh\_op` → `sh_op`); nil for a wildcard pattern.
    static func databaseName(ofPattern p: String) -> String? {
        var out = "", escaped = false
        for ch in p {
            if escaped { out.append(ch); escaped = false; continue }
            if ch == "\\" { escaped = true; continue }
            if ch == "_" || ch == "%" { return nil }
            out.append(ch)
        }
        return out
    }

    /// One privilege, on everything (`database` nil) or on one database. `pattern`: the database as the grant to revoke
    /// was written (`information_schema.SCHEMA_PRIVILEGES.TABLE_SCHEMA`); otherwise the name, escaped.
    static func privilege(_ p: String, database: String?, pattern: String? = nil, account a: MySQLAccountRef, grant: Bool) -> PreparedStatement? {
        let known = database == nil ? globalPrivileges : databasePrivileges
        guard known.contains(p) else { return nil }
        let on = database.map { SQLDialect.mysql.quoteIdent(pattern ?? databasePattern($0)) + ".*" } ?? "*.*"
        return PreparedStatement(grant ? "GRANT \(p) ON \(on) TO \(account(a))" : "REVOKE \(p) ON \(on) FROM \(account(a))",
                                 transactional: false)
    }
}

extension ScramClient {
    /// PBKDF2-HMAC-SHA-256 of the password (the SCRAM "SaltedPassword").
    static func saltedPassword(_ password: String, salt: [UInt8], iterations: Int) -> [UInt8] {
        ScramClient(hash: .sha256, user: "", password: password).salted(salt: salt, iterations: iterations)
    }
}
