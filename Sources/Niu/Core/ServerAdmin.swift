import Foundation

// Reading roles, accounts and replication slots from the server. Every function here runs on the session queue (through
// `DBSession.perform`), sends its statements through `execute` (so they are in the query log) and returns plain values.

// MARK: - PostgreSQL roles

struct PGRole: Identifiable, Hashable, Sendable {
    var name: String
    var attributes: [PGRoleAttribute: Bool]
    /// -1: no limit.
    var connectionLimit: Int
    /// Nil: never expires.
    var validUntil: String?
    var memberOf: [String]
    var members: [String]
    var id: String { name }
    /// `pg_*` roles are the server's own (pg_monitor, pg_read_all_data…).
    var isPredefined: Bool { name.hasPrefix("pg_") }
    func has(_ a: PGRoleAttribute) -> Bool { attributes[a] ?? false }
}

struct PGRoleSnapshot: Sendable {
    var roles: [PGRole] = []
    var database = ""
    /// The role this connection uses, and what it may do with roles.
    var me = ""
    var meSuperuser = false
    var meCreateRole = false
    /// `server_version_num` (180001 for 18.1): which privileges and object types the server knows.
    var serverVersion = 0
    var canManageRoles: Bool { meSuperuser || meCreateRole }
}

/// One `ALTER DEFAULT PRIVILEGES` rule as it reaches a role: what objects `grantor` creates (in `schema`, or in every
/// schema when nil) give it from the start.
struct PGDefaultRule: Sendable, Equatable, Identifiable {
    var grantor: String
    var schema: String?
    var type: PGDefaultObjectType
    var privileges: Set<String>
    var id: String { grantor + "\u{1f}" + (schema ?? "") + "\u{1f}" + type.rawValue }
}

/// A table, view, sequence or routine of the database, with its owner and what the role holds on it directly.
struct PGObjectGrant: Sendable, Equatable, Identifiable {
    var ref: PGObjectRef
    var owner: String
    var direct: Set<String>
    /// Some column of it grants something to the role.
    var columnGrants: Bool
    var id: String { ref.id }
}

struct PGObjectList: Sendable, Equatable {
    var objects: [PGObjectGrant] = []
    /// More than `PGRoles.objectCap` objects: the rest are not listed.
    var truncated = false
}

struct PGColumnGrant: Sendable, Equatable, Identifiable {
    var name: String
    var direct: Set<String>
    var id: String { name }
}

/// What one role may do in the current database. "Direct": granted to the role itself (or held as owner), what
/// GRANT and REVOKE change; "effective": what it can do, PUBLIC and the roles it belongs to included.
struct PGPrivilegeState: Sendable, Equatable {
    struct Schema: Sendable, Equatable, Identifiable {
        var name: String
        var owner: Bool
        var direct: Set<String>
        var effective: Set<String>
        var id: String { name }
    }
    struct Tables: Sendable, Equatable, Identifiable {
        var schema: String
        var count: Int
        var owned: Int
        /// Privilege → tables of the schema where the role has it directly.
        var direct: [String: Int]
        var id: String { schema }
    }
    var database = ""
    var databaseDirect: Set<String> = []
    var databaseEffective: Set<String> = []
    var schemas: [Schema] = []
    var tables: [Tables] = []
}

/// Objects that stop `DROP ROLE`: what the role owns, and the privileges it was granted, per database (from
/// pg_shdepend, which covers every database of the server). `database` "" means the server's shared objects
/// (databases, tablespaces).
struct PGRoleDependents: Sendable, Equatable {
    var database: String
    var owns: Int
    var privileges: Int
}

enum PGRoles {
    /// Schemas the app lists (the same filter as the sidebar's).
    static let schemaFilter = """
        n.nspname NOT IN ('pg_catalog','information_schema') AND n.nspname NOT LIKE 'pg\\_toast%' AND n.nspname NOT LIKE 'pg\\_temp%'
        """

    static func load(_ d: SQLDriver) throws -> PGRoleSnapshot {
        var s = PGRoleSnapshot()
        let me = try d.query("""
            SELECT current_user, current_database(), rolsuper, rolcreaterole, current_setting('server_version_num')
            FROM pg_roles WHERE rolname = current_user
            """)
        if let r = me.rows.first, r.count >= 5 {
            s.me = r[0] ?? ""; s.database = r[1] ?? ""; s.meSuperuser = r[2] == "t"; s.meCreateRole = r[3] == "t"
            s.serverVersion = Int(r[4] ?? "") ?? 0
        }
        // pg_roles, never pg_authid: readable by every role, and without the password hashes.
        let rs = try d.query("""
            SELECT r.rolname, r.rolsuper, r.rolinherit, r.rolcreaterole, r.rolcreatedb, r.rolcanlogin, r.rolreplication,
                   r.rolbypassrls, r.rolconnlimit, CASE WHEN r.rolvaliduntil = 'infinity' THEN NULL ELSE r.rolvaliduntil::text END,
                   array_to_string(ARRAY(SELECT b.rolname FROM pg_auth_members m JOIN pg_roles b ON b.oid = m.roleid
                                         WHERE m.member = r.oid ORDER BY 1), E'\\x1f'),
                   array_to_string(ARRAY(SELECT b.rolname FROM pg_auth_members m JOIN pg_roles b ON b.oid = m.member
                                         WHERE m.roleid = r.oid ORDER BY 1), E'\\x1f')
            FROM pg_roles r ORDER BY r.rolname
            """)
        func list(_ c: Cell) -> [String] { (c ?? "").split(separator: "\u{1f}", omittingEmptySubsequences: true).map(String.init) }
        s.roles = rs.rows.compactMap { r in
            guard r.count >= 12, let name = r[0] else { return nil }
            let flags: [(PGRoleAttribute, Int)] = [(.superuser, 1), (.inherit, 2), (.createrole, 3), (.createdb, 4), (.login, 5),
                                                    (.replication, 6), (.bypassrls, 7)]
            var attrs: [PGRoleAttribute: Bool] = [:]
            for (a, i) in flags { attrs[a] = r[i] == "t" }
            return PGRole(name: name, attributes: attrs, connectionLimit: Int(r[8] ?? "") ?? -1, validUntil: r[9] ?? nil,
                          memberOf: list(r[10]), members: list(r[11]))
        }
        return s
    }

    private static func roleCTE(_ role: String) -> String {
        "WITH r AS (SELECT oid FROM pg_roles WHERE rolname = \(PGRoleSQL.literal(role)))"
    }

    private static func set(_ c: Cell) -> Set<String> { Set((c ?? "").split(separator: ",").map(String.init)) }

    static func privileges(_ d: SQLDriver, role: String) throws -> PGPrivilegeState {
        var p = PGPrivilegeState()
        let cte = roleCTE(role)
        let db = try d.query("""
            \(cte)
            SELECT current_database(),
                   coalesce((SELECT string_agg(a.privilege_type, ',') FROM pg_database dd,
                             aclexplode(coalesce(dd.datacl, acldefault('d', dd.datdba))) a
                             WHERE dd.datname = current_database() AND a.grantee = r.oid), ''),
                   concat_ws(',', CASE WHEN has_database_privilege(r.oid, current_database(), 'CONNECT') THEN 'CONNECT' END,
                                  CASE WHEN has_database_privilege(r.oid, current_database(), 'CREATE') THEN 'CREATE' END,
                                  CASE WHEN has_database_privilege(r.oid, current_database(), 'TEMPORARY') THEN 'TEMPORARY' END)
            FROM r
            """)
        guard let row = db.rows.first, row.count >= 3 else { throw DBError(String(format: L("The role %@ is gone: reload the list."), role)) }
        p.database = row[0] ?? ""
        p.databaseDirect = set(row[1])
        p.databaseEffective = set(row[2])
        let sch = try d.query("""
            \(cte)
            SELECT n.nspname, n.nspowner = r.oid,
                   coalesce((SELECT string_agg(a.privilege_type, ',') FROM aclexplode(coalesce(n.nspacl, acldefault('n', n.nspowner))) a
                             WHERE a.grantee = r.oid), ''),
                   concat_ws(',', CASE WHEN has_schema_privilege(r.oid, n.oid, 'USAGE') THEN 'USAGE' END,
                                  CASE WHEN has_schema_privilege(r.oid, n.oid, 'CREATE') THEN 'CREATE' END)
            FROM pg_namespace n, r WHERE \(schemaFilter)
            ORDER BY n.nspname = 'public' DESC, n.nspname
            """)
        p.schemas = sch.rows.compactMap { r in
            guard r.count >= 4, let n = r[0] else { return nil }
            return PGPrivilegeState.Schema(name: n, owner: r[1] == "t", direct: set(r[2]), effective: set(r[3]))
        }
        let counts = PGPrivilege.table.map { "count(*) FILTER (WHERE \(PGRoleSQL.literal($0)) = ANY(t.p))" }.joined(separator: ", ")
        let tbl = try d.query("""
            \(cte),
            t AS (SELECT n.nspname AS s, c.relowner = r.oid AS owned,
                         ARRAY(SELECT a.privilege_type FROM aclexplode(coalesce(c.relacl, acldefault('r', c.relowner))) a
                               WHERE a.grantee = r.oid) AS p
                  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace, r
                  WHERE c.relkind IN ('r','p','v','m','f') AND \(schemaFilter))
            SELECT t.s, count(*), count(*) FILTER (WHERE t.owned), \(counts)
            FROM t GROUP BY t.s ORDER BY t.s
            """)
        p.tables = tbl.rows.compactMap { r in
            guard r.count >= 3 + PGPrivilege.table.count, let s = r[0] else { return nil }
            var direct: [String: Int] = [:]
            for (i, priv) in PGPrivilege.table.enumerated() { direct[priv] = Int(r[3 + i] ?? "") ?? 0 }
            return PGPrivilegeState.Tables(schema: s, count: Int(r[1] ?? "") ?? 0, owned: Int(r[2] ?? "") ?? 0, direct: direct)
        }
        return p
    }

    /// The rules of pg_default_acl that give the role something, by grantor, schema and object type.
    static func defaultPrivileges(_ d: SQLDriver, role: String) throws -> [PGDefaultRule] {
        let rs = try d.query("""
            \(roleCTE(role))
            SELECT pg_get_userbyid(da.defaclrole), CASE WHEN da.defaclnamespace = 0 THEN NULL ELSE n.nspname END,
                   da.defaclobjtype::text, string_agg(a.privilege_type, ',')
            FROM pg_default_acl da LEFT JOIN pg_namespace n ON n.oid = da.defaclnamespace, r, aclexplode(da.defaclacl) a
            WHERE a.grantee = r.oid
            GROUP BY 1, 2, 3 ORDER BY 1, 2 NULLS FIRST, 3
            """)
        return rs.rows.compactMap { r in
            guard r.count >= 4, let g = r[0] ?? nil, let t = (r[2] ?? nil).flatMap(PGDefaultObjectType.init(rawValue:)) else { return nil }
            return PGDefaultRule(grantor: g, schema: r[1] ?? nil, type: t, privileges: set(r[3]))
        }
    }

    /// Listed per role at most; a database with more shows the first ones (by schema and name) and says so.
    static let objectCap = 5000

    /// Tables, views, materialized views, foreign tables, sequences and routines (not those of extensions) of the
    /// listed schemas, with what the role holds on each directly (owners hold everything).
    static func objects(_ d: SQLDriver, role: String, cap: Int = objectCap) throws -> PGObjectList {
        let rs = try d.query("""
            \(roleCTE(role))
            SELECT * FROM (
              SELECT c.relkind::text AS k, n.nspname AS s, c.relname AS o, ''::text AS args, pg_get_userbyid(c.relowner),
                     coalesce((SELECT string_agg(a.privilege_type, ',')
                               FROM aclexplode(coalesce(c.relacl, acldefault((CASE WHEN c.relkind = 'S' THEN 's' ELSE 'r' END)::"char", c.relowner))) a
                               WHERE a.grantee = r.oid), ''),
                     EXISTS (SELECT 1 FROM pg_attribute at, aclexplode(at.attacl) x
                             WHERE at.attrelid = c.oid AND at.attnum > 0 AND NOT at.attisdropped AND x.grantee = r.oid)
              FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace, r
              WHERE c.relkind IN ('r','p','v','m','f','S') AND \(schemaFilter)
              UNION ALL
              SELECT 'proc:' || p.prokind::text, n.nspname, p.proname, pg_get_function_identity_arguments(p.oid), pg_get_userbyid(p.proowner),
                     coalesce((SELECT string_agg(a.privilege_type, ',') FROM aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
                               WHERE a.grantee = r.oid), ''),
                     false
              FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace, r
              WHERE \(schemaFilter)
                AND NOT EXISTS (SELECT 1 FROM pg_depend dep WHERE dep.classid = 'pg_proc'::regclass AND dep.objid = p.oid AND dep.deptype = 'e')
            ) o ORDER BY s, o, args LIMIT \(cap + 1)
            """)
        var list = PGObjectList()
        for r in rs.rows.prefix(cap) {
            guard r.count >= 7, let k = r[0] ?? nil, let schema = r[1] ?? nil, let name = r[2] ?? nil else { continue }
            let kind: PGObjectRef.Kind
            switch k {
            case "r", "p": kind = .table
            case "v": kind = .view
            case "m": kind = .materializedView
            case "f": kind = .foreignTable
            case "S": kind = .sequence
            case "proc:p": kind = .procedure
            case "proc:a": kind = .aggregate
            default: kind = .function
            }
            list.objects.append(PGObjectGrant(ref: PGObjectRef(kind: kind, schema: schema, name: name, arguments: r[3] ?? ""),
                                              owner: r[4] ?? "", direct: set(r[5]), columnGrants: r[6] == "t"))
        }
        list.truncated = rs.rows.count > cap
        return list
    }

    /// The columns of a table or view and the privileges each grants the role.
    static func columns(_ d: SQLDriver, role: String, of o: PGObjectRef) throws -> [PGColumnGrant] {
        let rel = PGRoleSQL.literal(PGRoleSQL.ident(o.schema) + "." + PGRoleSQL.ident(o.name))
        let rs = try d.query("""
            \(roleCTE(role))
            SELECT a.attname, coalesce((SELECT string_agg(x.privilege_type, ',') FROM aclexplode(a.attacl) x WHERE x.grantee = r.oid), '')
            FROM pg_attribute a, r WHERE a.attrelid = \(rel)::regclass AND a.attnum > 0 AND NOT a.attisdropped ORDER BY a.attnum
            """)
        return rs.rows.compactMap { r in
            guard r.count >= 2, let n = r[0] ?? nil else { return nil }
            return PGColumnGrant(name: n, direct: set(r[1]))
        }
    }

    static func dependents(_ d: SQLDriver, role: String) throws -> [PGRoleDependents] {
        let rs = try d.query("""
            \(roleCTE(role))
            SELECT coalesce(db.datname, ''), count(*) FILTER (WHERE s.deptype = 'o'), count(*) FILTER (WHERE s.deptype IN ('a', 'i'))
            FROM pg_shdepend s JOIN r ON s.refobjid = r.oid LEFT JOIN pg_database db ON db.oid = s.dbid
            WHERE s.refclassid = 'pg_authid'::regclass
            GROUP BY 1 ORDER BY 1
            """)
        return rs.rows.compactMap { r in
            guard r.count >= 3 else { return nil }
            let e = PGRoleDependents(database: r[0] ?? "", owns: Int(r[1] ?? "") ?? 0, privileges: Int(r[2] ?? "") ?? 0)
            return e.owns + e.privileges > 0 ? e : nil
        }
    }
}

// MARK: - MySQL and MariaDB accounts

struct MySQLAccount: Identifiable, Hashable, Sendable {
    var ref: MySQLAccountRef
    var plugin: String
    /// Nil when the server did not say.
    var locked: Bool?
    /// A role (MariaDB: `is_role`; MySQL: made by CREATE ROLE — locked, without a password and expired — or granted
    /// to someone as a role). MySQL itself makes no difference between the two.
    var isRole = false
    /// mysql.user's limits; empty when not read. 0: no limit.
    var limits: [MySQLAccountSQL.Limit: Int] = [:]
    /// `ssl_type`: '' (none), ANY, X509, SPECIFIED; nil when not read.
    var sslType: String?
    var passwordExpired: Bool?
    /// Nil: the server's default_password_lifetime; 0: never; n: days. Only when `lifetimeKnown`.
    var passwordLifetime: Int?
    var lifetimeKnown = false
    var id: String { ref.grantee }
}

/// A role granted to an account (or to another role).
struct MySQLRoleGrant: Hashable, Sendable {
    var role: MySQLAccountRef
    var admin: Bool
}

/// A table or view of one database and what an account holds on it.
struct MySQLTableGrant: Sendable, Equatable, Identifiable {
    var name: String
    var isView: Bool
    /// False: a grant left on a table that no longer exists (the server keeps it).
    var exists = true
    var privileges: Set<String>
    var id: String { name }
}

struct MySQLTableList: Sendable, Equatable {
    var database = ""
    var tables: [MySQLTableGrant] = []
    var truncated = false
}

struct MySQLAccountsSnapshot: Sendable {
    var accounts: [MySQLAccount] = []
    var flavor: MySQLAccountSQL.Flavor = .mysql
    var version = ""
    var noBackslashEscapes = false
    var current: MySQLAccountRef?
    /// Why only the connection's own account is listed (the server's message).
    var limited: String?
    /// The account of this connection holds CREATE USER (create, rename, drop, lock, passwords of others).
    var canManageAccounts = false
    /// mysql.role_edges / mysql.roles_mapping could be read: roles are listed and can be granted.
    var rolesReadable = false
    /// Grantee → the roles granted to it.
    var roleGrants: [MySQLAccountRef: [MySQLRoleGrant]] = [:]
    /// Account → its default roles (MariaDB: one at most).
    var defaultRoles: [MySQLAccountRef: [MySQLAccountRef]] = [:]
    /// `@@default_password_lifetime` in days (0: never); nil when not read.
    var defaultPasswordLifetime: Int?

    var roles: [MySQLAccount] { accounts.filter(\.isRole) }
    /// Who holds `role` (accounts and roles).
    func members(of role: MySQLAccountRef) -> [MySQLAccountRef] {
        roleGrants.filter { $0.value.contains { $0.role == role } }.map(\.key).sorted { $0.display < $1.display }
    }
}

struct MySQLGrants: Sendable, Equatable {
    /// SHOW GRANTS, with any password hash masked.
    var lines: [String] = []
    var global: Set<String> = []
    /// Database pattern as the grant was written (`sh\_op`, `app%`) → privileges.
    var databases: [String: Set<String>] = [:]
}

enum MySQLAccounts {
    static func load(_ d: SQLDriver) throws -> MySQLAccountsSnapshot {
        var s = MySQLAccountsSnapshot()
        let head = try d.query("SELECT VERSION(), @@SESSION.sql_mode, CURRENT_USER()")
        if let r = head.rows.first, r.count >= 3 {
            s.version = r[0] ?? ""
            s.flavor = s.version.contains("MariaDB") ? .mariadb : .mysql
            s.noBackslashEscapes = (r[1] ?? "").uppercased().contains("NO_BACKSLASH_ESCAPES")
            if let cu = r[2] ?? nil, let at = cu.lastIndex(of: "@") {
                s.current = MySQLAccountRef(user: String(cu[..<at]), host: String(cu[cu.index(after: at)...]))
            }
        }
        do {
            s.accounts = try accounts(d, flavor: s.flavor)
        } catch {
            s.limited = error.localizedDescription
            if let c = s.current { s.accounts = [MySQLAccount(ref: c, plugin: "", locked: nil)] }
        }
        if s.limited == nil { readRoles(d, into: &s) }
        s.defaultPasswordLifetime = (try? d.strings("SELECT @@default_password_lifetime").first).flatMap { $0.flatMap { Int($0) } }
        if let c = s.current {
            let grantee = MySQLAccountSQL.literal(c.grantee, noBackslashEscapes: s.noBackslashEscapes)
            let privs = try? d.strings("SELECT PRIVILEGE_TYPE FROM information_schema.USER_PRIVILEGES WHERE GRANTEE = \(grantee)")
            s.canManageAccounts = privs?.contains("CREATE USER") ?? false
        }
        return s
    }

    /// mysql.user with limits, TLS and password expiry, falling back to fewer columns on servers without them.
    private static func accounts(_ d: SQLDriver, flavor: MySQLAccountSQL.Flavor) throws -> [MySQLAccount] {
        func int(_ c: Cell) -> Int? { (c ?? nil).flatMap { Int($0) ?? Double($0).map { Int($0) } } }
        func flag(_ c: Cell) -> Bool? { (c ?? nil).map { $0 == "Y" || $0 == "1" || $0 == "true" } }
        // Columns: user, host, plugin, locked, role?, expired, lifetime, ssl_type, four limits, [MariaDB default_role].
        let full: String, reduced: String
        switch flavor {
        case .mysql:
            // `authentication_string = ''` says "no password" without reading the hash.
            full = """
                SELECT User, Host, plugin, account_locked, authentication_string = '', password_expired, password_lifetime, ssl_type,
                       max_questions, max_updates, max_connections, max_user_connections
                FROM mysql.user ORDER BY User, Host
                """
            reduced = "SELECT User, Host, plugin, account_locked, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL FROM mysql.user ORDER BY User, Host"
        case .mariadb:
            // mysql.user is a view in MariaDB, without the lock or the lifetime; those are in mysql.global_priv's JSON,
            // where a key never set is absent (unlocked; lifetime -1 = the server's default).
            full = """
                SELECT u.User, u.Host, u.plugin, IF(g.Priv IS NULL, NULL, COALESCE(JSON_VALUE(g.Priv, '$.account_locked'), '0')),
                       u.is_role, u.password_expired, IF(g.Priv IS NULL, NULL, COALESCE(JSON_VALUE(g.Priv, '$.password_lifetime'), '-1')),
                       u.ssl_type, u.max_questions, u.max_updates, u.max_connections, u.max_user_connections, u.default_role
                FROM mysql.user u LEFT JOIN mysql.global_priv g ON g.User = u.User AND g.Host = u.Host
                ORDER BY u.User, u.Host
                """
            reduced = "SELECT User, Host, plugin, NULL, is_role, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL FROM mysql.user ORDER BY User, Host"
        }
        let rs: ResultSet, complete: Bool
        if let r = try? d.query(full) { rs = r; complete = true } else { rs = try d.query(reduced); complete = false }
        return rs.rows.compactMap { r in
            guard r.count >= 12 else { return nil }
            let user = r[0] ?? "", host = r[1] ?? ""
            var a = MySQLAccount(ref: MySQLAccountRef(user: user, host: host), plugin: r[2] ?? "", locked: flag(r[3]))
            switch flavor {
            case .mariadb:
                a.isRole = flag(r[4]) == true
                a.ref.hostless = a.isRole
                a.passwordLifetime = int(r[6]).flatMap { $0 < 0 ? nil : $0 }
                a.lifetimeKnown = complete && (r[6] ?? nil) != nil
            case .mysql:
                // A role as CREATE ROLE makes it; one granted as a role is recognised after the role edges are read.
                a.isRole = a.locked == true && flag(r[4]) == true && flag(r[5]) == true
                a.passwordLifetime = int(r[6])
                a.lifetimeKnown = complete
            }
            if complete {
                a.passwordExpired = flag(r[5])
                a.sslType = r[7] ?? nil
                for (i, l) in MySQLAccountSQL.Limit.allCases.enumerated() { if let n = int(r[8 + i]) { a.limits[l] = n } }
            }
            return a
        }
    }

    /// Who has which role and which are default. MySQL 8: mysql.role_edges and mysql.default_roles; MariaDB:
    /// mysql.roles_mapping and mysql.user.default_role. Left empty where they can't be read (MySQL 5.7, no access).
    private static func readRoles(_ d: SQLDriver, into s: inout MySQLAccountsSnapshot) {
        let flavor = s.flavor
        let known = Dictionary(s.accounts.map { (($0.ref.user + "\u{1f}" + $0.ref.host), $0.ref) }, uniquingKeysWith: { a, _ in a })
        func ref(_ user: String?, _ host: String?) -> MySQLAccountRef {
            let u = user ?? "", h = host ?? ""
            return known[u + "\u{1f}" + h] ?? MySQLAccountRef(user: u, host: h, hostless: flavor == .mariadb && h.isEmpty)
        }
        switch flavor {
        case .mysql:
            guard let edges = try? d.query("SELECT FROM_USER, FROM_HOST, TO_USER, TO_HOST, WITH_ADMIN_OPTION FROM mysql.role_edges ORDER BY 3, 4, 1, 2")
            else { return }
            s.rolesReadable = true
            for r in edges.rows where r.count >= 5 {
                s.roleGrants[ref(r[2] ?? nil, r[3] ?? nil), default: []].append(MySQLRoleGrant(role: ref(r[0] ?? nil, r[1] ?? nil), admin: r[4] == "Y"))
            }
            if let defs = try? d.query("SELECT USER, HOST, DEFAULT_ROLE_USER, DEFAULT_ROLE_HOST FROM mysql.default_roles ORDER BY 1, 2, 3, 4") {
                for r in defs.rows where r.count >= 4 { s.defaultRoles[ref(r[0] ?? nil, r[1] ?? nil), default: []].append(ref(r[2] ?? nil, r[3] ?? nil)) }
            }
            let granted = Set(s.roleGrants.values.flatMap { $0.map(\.role) } + s.defaultRoles.values.flatMap { $0 })
            for i in s.accounts.indices where granted.contains(s.accounts[i].ref) { s.accounts[i].isRole = true }
        case .mariadb:
            guard let map = try? d.query("SELECT User, Host, Role, Admin_option FROM mysql.roles_mapping ORDER BY 1, 2, 3") else { return }
            s.rolesReadable = true
            for r in map.rows where r.count >= 4 {
                s.roleGrants[ref(r[0] ?? nil, r[1] ?? nil), default: []].append(MySQLRoleGrant(role: ref(r[2] ?? nil, ""), admin: r[3] == "Y"))
            }
            if let defs = try? d.query("SELECT User, Host, default_role FROM mysql.user WHERE default_role <> ''") {
                for r in defs.rows where r.count >= 3 { s.defaultRoles[ref(r[0] ?? nil, r[1] ?? nil)] = [ref(r[2] ?? nil, "")] }
            }
        }
    }

    /// The tables and views of `database` with what the account holds on each (information_schema.TABLE_PRIVILEGES),
    /// plus grants left on tables that no longer exist.
    static let tableCap = 5000

    static func tables(_ d: SQLDriver, _ a: MySQLAccountRef, database: String, noBackslashEscapes nbe: Bool, cap: Int = tableCap) throws -> MySQLTableList {
        var out = MySQLTableList(database: database)
        let db = MySQLAccountSQL.literal(database, noBackslashEscapes: nbe), grantee = MySQLAccountSQL.literal(a.grantee, noBackslashEscapes: nbe)
        var held: [String: Set<String>] = [:]
        for r in try d.query("SELECT TABLE_NAME, PRIVILEGE_TYPE FROM information_schema.TABLE_PRIVILEGES WHERE TABLE_SCHEMA = \(db) AND GRANTEE = \(grantee)").rows {
            guard r.count >= 2, let t = r[0] ?? nil, let p = r[1] ?? nil else { continue }
            held[t, default: []].insert(p)
        }
        let rs = try d.query("""
            SELECT TABLE_NAME, TABLE_TYPE FROM information_schema.TABLES WHERE TABLE_SCHEMA = \(db) ORDER BY TABLE_NAME LIMIT \(cap + 1)
            """)
        for r in rs.rows.prefix(cap) {
            guard r.count >= 2, let t = r[0] ?? nil else { continue }
            out.tables.append(MySQLTableGrant(name: t, isView: (r[1] ?? nil)?.uppercased().contains("VIEW") == true, privileges: held[t] ?? []))
        }
        out.truncated = rs.rows.count > cap
        let listed = Set(out.tables.map(\.name))
        for (t, p) in held where !listed.contains(t) && !out.truncated {
            out.tables.append(MySQLTableGrant(name: t, isView: false, exists: false, privileges: p))
        }
        out.tables.sort { $0.name < $1.name }
        return out
    }

    static func grants(_ d: SQLDriver, _ a: MySQLAccountRef, noBackslashEscapes nbe: Bool) throws -> MySQLGrants {
        var g = MySQLGrants()
        g.lines = try d.strings("SHOW GRANTS FOR \(MySQLAccountSQL.account(a))").map { SecretMask.mask($0).text }
        let grantee = MySQLAccountSQL.literal(a.grantee, noBackslashEscapes: nbe)
        g.global = Set(try d.strings("SELECT PRIVILEGE_TYPE FROM information_schema.USER_PRIVILEGES WHERE GRANTEE = \(grantee)"))
        for r in try d.query("SELECT TABLE_SCHEMA, PRIVILEGE_TYPE FROM information_schema.SCHEMA_PRIVILEGES WHERE GRANTEE = \(grantee)").rows {
            guard r.count >= 2, let db = r[0] ?? nil, let p = r[1] ?? nil else { continue }
            g.databases[db, default: []].insert(p)
        }
        return g
    }
}

// MARK: - PostgreSQL replication slots

struct ReplicationSlot: Identifiable, Hashable, Sendable {
    var name: String
    var plugin: String?
    var type: String
    var database: String?
    var temporary: Bool
    var active: Bool
    var pid: String?
    var restartLSN: String?
    var confirmedFlushLSN: String?
    /// WAL kept for the slot: current position (the last received one on a standby) minus restart_lsn.
    var retainedBytes: Int64?
    var walStatus: String?
    var safeWALSize: Int64?
    var inactiveSince: String?
    var invalidationReason: String?
    var id: String { name }

    /// Inactive and holding at least `threshold` bytes of WAL: what fills a disk.
    func isStale(_ threshold: Int64 = ReplicationSlots.staleThreshold) -> Bool { !active && (retainedBytes ?? 0) >= threshold }
}

struct ReplicationSlotsSnapshot: Sendable {
    var slots: [ReplicationSlot] = []
    /// The server is a standby: retained WAL is measured from the last WAL received.
    var standby = false
    /// The view's columns this server has (wal_status 13+, inactive_since 17+…).
    var columns: Set<String> = []
    /// Why the retained size could not be computed.
    var retainedError: String?
}

enum ReplicationSlots {
    /// An inactive slot retaining this much WAL or more is flagged.
    static let staleThreshold: Int64 = 1 << 30
    /// Columns read when the server has them; the rest are PostgreSQL 12's.
    static let optional = ["wal_status", "safe_wal_size", "inactive_since", "invalidation_reason"]

    static func canRead(_ d: SQLDriver) -> Bool {
        (try? d.strings("SELECT has_table_privilege('pg_catalog.pg_replication_slots', 'SELECT')").first) == "t"
    }

    /// The listing for a server whose pg_replication_slots has `columns`. `retained`: false leaves the size out (a
    /// server where the WAL position functions fail).
    static func query(columns: Set<String>, standby: Bool, retained: Bool = true) -> String {
        func col(_ name: String, _ expr: String? = nil) -> String { columns.contains(name) ? (expr ?? name) : "NULL" }
        let current = standby ? "coalesce(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn())" : "pg_current_wal_lsn()"
        let size = retained && columns.contains("restart_lsn") ? "pg_wal_lsn_diff(\(current), restart_lsn)::bigint" : "NULL::bigint"
        return """
            SELECT \(col("slot_name")), \(col("plugin")), \(col("slot_type")), \(col("database")), \(col("temporary")),
                   \(col("active")), \(col("active_pid", "active_pid::text")), \(col("restart_lsn", "restart_lsn::text")),
                   \(col("confirmed_flush_lsn", "confirmed_flush_lsn::text")), \(size),
                   \(col("wal_status")), \(col("safe_wal_size")), \(col("inactive_since", "inactive_since::text")),
                   \(col("invalidation_reason"))
            FROM pg_catalog.pg_replication_slots
            ORDER BY 10 DESC NULLS LAST, 1
            """
    }

    static func load(_ d: SQLDriver) throws -> ReplicationSlotsSnapshot {
        var s = ReplicationSlotsSnapshot()
        s.columns = Set(try d.strings("""
            SELECT attname FROM pg_attribute WHERE attrelid = 'pg_catalog.pg_replication_slots'::regclass AND attnum > 0 AND NOT attisdropped
            """))
        s.standby = try d.strings("SELECT pg_is_in_recovery()").first == "t"
        let rs: ResultSet
        do { rs = try d.query(query(columns: s.columns, standby: s.standby)) } catch {
            s.retainedError = error.localizedDescription
            rs = try d.query(query(columns: s.columns, standby: s.standby, retained: false))
        }
        s.slots = rs.rows.compactMap { r in
            guard r.count >= 14, let name = r[0] else { return nil }
            return ReplicationSlot(name: name, plugin: r[1] ?? nil, type: r[2] ?? "", database: r[3] ?? nil, temporary: r[4] == "t",
                                   active: r[5] == "t", pid: r[6] ?? nil, restartLSN: r[7] ?? nil, confirmedFlushLSN: r[8] ?? nil,
                                   retainedBytes: (r[9] ?? nil).flatMap { Int64($0) }, walStatus: r[10] ?? nil,
                                   safeWALSize: (r[11] ?? nil).flatMap { Int64($0) }, inactiveSince: r[12] ?? nil,
                                   invalidationReason: r[13] ?? nil)
        }
        return s
    }

    /// Not transactional: the slot is gone at once, whatever happens to the transaction around it.
    static func drop(_ name: String) -> PreparedStatement {
        PreparedStatement("SELECT pg_drop_replication_slot(\(PGRoleSQL.literal(name)))", transactional: false)
    }
}
