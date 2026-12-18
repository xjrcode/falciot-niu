import Foundation

/// Checks of functions, replication slots, roles and users. Pure ones always (statement generators with hostile names,
/// password masking, the slot query per server version, routine rewriting, completion, staged changes); with
/// `NIU_MCP_TEST=1` and `NIU_MCP_{PG,MYSQL,MARIADB}_URL` also against those servers. Everything created there
/// is named `niu_test_*` and removed at the end, also when a check fails.
enum SelfTestServerAdmin {
    @MainActor
    static func run(_ dir: URL, _ check: (Bool, String) -> Void) {
        pgGenerators(check)
        mysqlGenerators(check)
        masking(check)
        slotQuery(check)
        routines(check)
        completion(check)
        staged(dir, check)
        let env = ProcessInfo.processInfo.environment
        guard env["NIU_MCP_TEST"] == "1" else { return }
        if let u = env["NIU_MCP_PG_URL"], let c = config(.postgres, u) {
            pgLive(c, check)
            pgPrivilegesLive(c, check)
            pgWorkspace(c, check)
        }
        for (key, kind) in [("NIU_MCP_MYSQL_URL", DBKind.mysql), ("NIU_MCP_MARIADB_URL", .mariadb)] {
            if let u = env[key], let c = config(kind, u) { mysqlLive(c, check); myWorkspace(c, check) }
        }
    }

    static func config(_ kind: DBKind, _ text: String) -> ConnectionConfig? {
        guard let u = URLComponents(string: text), let host = u.host else { return nil }
        var c = ConnectionConfig()
        c.name = "Admin \(kind.rawValue)"; c.kind = kind; c.host = host; c.port = u.port ?? kind.defaultPort
        c.user = u.user ?? ""; c.password = u.password ?? ""; c.database = String(u.path.dropFirst())
        return c
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }

    // MARK: generators

    private static let salt = [UInt8](0..<16)

    private static func pgGenerators(_ check: (Bool, String) -> Void) {
        check(RolesTabModel.createdID(forKey: "pg.role:app ro:create") == "app ro"
              && RolesTabModel.createdID(forKey: "mysql.account:'u'@'%':create") == "'u'@'%'"
              && RolesTabModel.createdID(forKey: "pg.role:app:rename") == nil && RolesTabModel.createdID(forKey: "other:x:create") == nil,
              "roles: a staged CREATE names the list row it becomes")
        let hostile = "x\"y 'z"
        check(PGRoleSQL.ident(hostile) == "\"x\"\"y 'z\"", "roles: PostgreSQL names are quoted, quotes doubled")
        check(PGScram.verifier("pencil", salt: salt)
              == "SCRAM-SHA-256$4096:AAECAwQFBgcICQoLDA0ODw==$zHCdol2044/ZyWzPLi7oxApCkamKw9Z+E4U/QApd/5Y=:dd5peBOitVnLNFu7VmwP+HiDaaw4OUCv396eVCWhYiE=",
              "roles: the SCRAM-SHA-256 verifier matches a reference computed elsewhere")
        check(PGScram.verifier("pässword") == nil && PGScram.verifier("") == nil && PGScram.verifier("tab\there") == nil,
              "roles: no verifier for passwords outside printable ASCII")
        let created = PGRoleSQL.create(PGRoleSQL.NewRole(name: hostile, attributes: [.login: true, .createdb: true], connectionLimit: 3,
                                                         validUntil: "2030-01-01", password: "s3cret'pw", memberOf: ["grp"]), salt: salt)
        check(created.sql.hasPrefix("CREATE ROLE \"x\"\"y 'z\" WITH LOGIN NOSUPERUSER CREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS INHERIT CONNECTION LIMIT 3 VALID UNTIL '2030-01-01' PASSWORD 'SCRAM-SHA-256$4096:")
              && created.sql.hasSuffix(" IN ROLE \"grp\"") && !created.sql.contains("s3cret") && created.transactional,
              "roles: CREATE ROLE with every attribute, the password as a verifier (\(created.shown))")
        check(created.shown.contains("PASSWORD '********'") && !created.shown.contains("SCRAM") && created.secrets.contains("s3cret'pw"),
              "roles: what Review Changes shows has the password masked")
        let plain = PGRoleSQL.setPassword("r", "ñ\\x'y")
        check(plain.sql == "ALTER ROLE \"r\" WITH PASSWORD E'ñ\\\\x''y'" && plain.shown == "ALTER ROLE \"r\" WITH PASSWORD '********'",
              "roles: a non-ASCII password is sent as an E'' literal (\(SecretMask.mask(plain.sql).text))")
        check(PGRoleSQL.setPassword("r", nil).sql == "ALTER ROLE \"r\" WITH PASSWORD NULL"
              && PGRoleSQL.setValidUntil("r", "").sql == "ALTER ROLE \"r\" WITH VALID UNTIL 'infinity'"
              && PGRoleSQL.setConnectionLimit("r", -1).sql == "ALTER ROLE \"r\" WITH CONNECTION LIMIT -1"
              && PGRoleSQL.setAttribute("r", .bypassrls, false).sql == "ALTER ROLE \"r\" WITH NOBYPASSRLS",
              "roles: password NULL, no expiry, no limit, attributes")
        check(PGRoleSQL.membership("a b", in: "g\"", grant: true).sql == "GRANT \"g\"\"\" TO \"a b\""
              && PGRoleSQL.membership("a", in: "g", grant: false).sql == "REVOKE \"g\" FROM \"a\""
              && PGRoleSQL.rename("a", to: "b'c").sql == "ALTER ROLE \"a\" RENAME TO \"b'c\"",
              "roles: membership and rename")
        check(PGRoleSQL.database("CREATE", on: "my db", role: "r", grant: true)?.sql == "GRANT CREATE ON DATABASE \"my db\" TO \"r\""
              && PGRoleSQL.schema("USAGE", on: "s\"", role: "r", grant: false)?.sql == "REVOKE USAGE ON SCHEMA \"s\"\"\" FROM \"r\""
              && PGRoleSQL.allTables("SELECT", in: "public", role: "r", grant: true)?.sql == "GRANT SELECT ON ALL TABLES IN SCHEMA \"public\" TO \"r\"",
              "roles: grants on the database, a schema and all its tables")
        check(PGRoleSQL.database("CONNECT; DROP TABLE t", on: "d", role: "r", grant: true) == nil
              && PGRoleSQL.schema("ALL", on: "s", role: "r", grant: true) == nil
              && PGRoleSQL.allTables("select", in: "s", role: "r", grant: true) == nil,
              "roles: privilege names outside the known lists are refused")
        check(PGRoleSQL.reassignHint("o'ld", to: "post gres") == "REASSIGN OWNED BY \"o'ld\" TO \"post gres\";\nDROP OWNED BY \"o'ld\";",
              "roles: the REASSIGN / DROP OWNED hint quotes both names")

        // Default privileges and privileges on single objects.
        check(PGRoleSQL.defaultPrivilege("SELECT", type: .tables, grantor: "o\"w", schema: "s p", role: hostile, grant: true)?.sql
              == "ALTER DEFAULT PRIVILEGES FOR ROLE \"o\"\"w\" IN SCHEMA \"s p\" GRANT SELECT ON TABLES TO \"x\"\"y 'z\""
              && PGRoleSQL.defaultPrivilege("EXECUTE", type: .functions, grantor: "o", schema: nil, role: "r", grant: false)?.sql
              == "ALTER DEFAULT PRIVILEGES FOR ROLE \"o\" REVOKE EXECUTE ON FUNCTIONS FROM \"r\""
              && PGRoleSQL.defaultPrivilege("SELECT", type: .largeObjects, grantor: "o", schema: nil, role: "r", grant: true)?.sql
              == "ALTER DEFAULT PRIVILEGES FOR ROLE \"o\" GRANT SELECT ON LARGE OBJECTS TO \"r\"",
              "roles: ALTER DEFAULT PRIVILEGES for a grantor, in a schema or in every schema")
        check(PGRoleSQL.defaultPrivilege("EXECUTE", type: .tables, grantor: "o", schema: nil, role: "r", grant: true) == nil
              && PGRoleSQL.defaultPrivilege("USAGE", type: .schemas, grantor: "o", schema: "s", role: "r", grant: true) == nil
              && PGRoleSQL.defaultPrivilege("SELECT; DROP", type: .tables, grantor: "o", schema: nil, role: "r", grant: true) == nil,
              "roles: default privileges outside the type's list, or IN SCHEMA for schemas, are refused")
        check(PGPrivilege.table(version: 160004) == PGPrivilege.table && PGPrivilege.table(version: 170000).last == "MAINTAIN"
              && !PGDefaultObjectType.largeObjects.available(version: 170000) && PGDefaultObjectType.largeObjects.available(version: 180001),
              "roles: MAINTAIN from PostgreSQL 17, default privileges on large objects from 18")
        let t = PGObjectRef(kind: .view, schema: "s\"", name: "v w")
        let f = PGObjectRef(kind: .aggregate, schema: "public", name: "agg", arguments: "integer")
        let q = PGObjectRef(kind: .sequence, schema: "s", name: "q")
        check(PGRoleSQL.object("SELECT", on: t, role: "r", grant: true)?.sql == "GRANT SELECT ON TABLE \"s\"\"\".\"v w\" TO \"r\""
              && PGRoleSQL.object("EXECUTE", on: f, role: "r", grant: false)?.sql == "REVOKE EXECUTE ON ROUTINE \"public\".\"agg\"(integer) FROM \"r\""
              && PGRoleSQL.object("USAGE", on: q, role: "r", grant: true)?.sql == "GRANT USAGE ON SEQUENCE \"s\".\"q\" TO \"r\""
              && PGRoleSQL.column("UPDATE", "we\"ird", on: t, role: "r", grant: true)?.sql == "GRANT UPDATE (\"we\"\"ird\") ON TABLE \"s\"\"\".\"v w\" TO \"r\"",
              "roles: grants on one table, routine (ON ROUTINE, with its arguments), sequence and column")
        check(PGRoleSQL.object("EXECUTE", on: t, role: "r", grant: true) == nil && PGRoleSQL.object("SELECT", on: f, role: "r", grant: true) == nil
              && PGRoleSQL.column("SELECT", "c", on: q, role: "r", grant: true) == nil && PGRoleSQL.column("DELETE", "c", on: t, role: "r", grant: true) == nil
              && f.id == "aggregate:public.agg(integer)" && t.id != PGObjectRef(kind: .table, schema: "s\"", name: "v w").id,
              "roles: a privilege the object's kind doesn't take is refused; ids tell kinds and overloads apart")
    }

    private static func mysqlGenerators(_ check: (Bool, String) -> Void) {
        let a = MySQLAccountRef(user: "a'b`c d", host: "10.0.%")
        check(MySQLAccountSQL.account(a) == "`a'b``c d`@`10.0.%`" && a.grantee == "'a'b`c d'@'10.0.%'",
              "users: accounts are quoted as identifiers (backticks doubled)")
        check(MySQLAccountSQL.literal("x\\y'z", noBackslashEscapes: false) == "'x\\\\y''z'"
              && MySQLAccountSQL.literal("x\\y'z", noBackslashEscapes: true) == "'x\\y''z'",
              "users: literals follow NO_BACKSLASH_ESCAPES")
        let my = MySQLAccountSQL.setPassword(a, "p'w\\d", flavor: .mysql, noBackslashEscapes: false)
        let maria = MySQLAccountSQL.setPassword(a, "p'w\\d", flavor: .mariadb, noBackslashEscapes: false)
        check(my.sql == "ALTER USER `a'b``c d`@`10.0.%` IDENTIFIED BY 'p''w\\\\d'" && my.shown == "ALTER USER `a'b``c d`@`10.0.%` IDENTIFIED BY '********'"
              && maria.sql == "SET PASSWORD FOR `a'b``c d`@`10.0.%` = PASSWORD('p''w\\\\d')"
              && maria.shown == "SET PASSWORD FOR `a'b``c d`@`10.0.%` = PASSWORD('********')" && !my.transactional && !maria.transactional,
              "users: password per server (MySQL ALTER USER, MariaDB SET PASSWORD), shown masked, not transactional")
        let all = [MySQLAccountSQL.create(a, password: "x", noBackslashEscapes: true), MySQLAccountSQL.lock(a, true),
                   MySQLAccountSQL.rename(a, to: MySQLAccountRef(user: "n", host: "%")), MySQLAccountSQL.drop(a)]
        check(all.allSatisfy { !$0.transactional } && all[1].sql.hasSuffix("ACCOUNT LOCK") && all[2].sql == "RENAME USER `a'b``c d`@`10.0.%` TO `n`@`%`",
              "users: account statements commit by themselves (marked so)")
        check(MySQLAccountSQL.databasePattern("sh_op%x") == "sh\\_op\\%x" && MySQLAccountSQL.databaseName(ofPattern: "sh\\_op\\%x") == "sh_op%x"
              && MySQLAccountSQL.databaseName(ofPattern: "app%") == nil && MySQLAccountSQL.databaseName(ofPattern: "a_b") == nil,
              "users: database names in grants escape _ and %; wildcard patterns are recognised")
        check(MySQLAccountSQL.privilege("SELECT", database: "sh_op", account: a, grant: true)?.sql == "GRANT SELECT ON `sh\\_op`.* TO `a'b``c d`@`10.0.%`"
              && MySQLAccountSQL.privilege("SELECT", database: "x", pattern: "x%", account: a, grant: false)?.sql == "REVOKE SELECT ON `x%`.* FROM `a'b``c d`@`10.0.%`"
              && MySQLAccountSQL.privilege("RELOAD", database: nil, account: a, grant: true)?.sql == "GRANT RELOAD ON *.* TO `a'b``c d`@`10.0.%`",
              "users: grants per database (escaped) and global; revoke uses the grant's own pattern")
        check(MySQLAccountSQL.privilege("ALL PRIVILEGES", database: nil, account: a, grant: true) == nil
              && MySQLAccountSQL.privilege("RELOAD", database: "d", account: a, grant: true) == nil
              && MySQLAccountSQL.privilege("SELECT ON *.* TO x; --", database: nil, account: a, grant: true) == nil,
              "users: privilege names outside the checklists are refused")

        // Roles, limits, expiry, TLS, table grants.
        let myRole = MySQLAccountRef(user: "r`o", host: "%"), mariaRole = MySQLAccountRef(user: "r`o", host: "", hostless: true)
        check(MySQLAccountSQL.createRole(myRole).sql == "CREATE ROLE `r``o`@`%`" && MySQLAccountSQL.createRole(mariaRole).sql == "CREATE ROLE `r``o`"
              && MySQLAccountSQL.dropRole(mariaRole).sql == "DROP ROLE `r``o`" && mariaRole.grantee == "'r`o'@''" && mariaRole.display == "r`o"
              && !MySQLAccountSQL.createRole(myRole).transactional,
              "users: a MySQL role is an account, a MariaDB role a name alone (its grantee keeps @'')")
        check(MySQLAccountSQL.role(mariaRole, to: a, grant: true).sql == "GRANT `r``o` TO `a'b``c d`@`10.0.%`"
              && MySQLAccountSQL.role(myRole, to: a, grant: false).sql == "REVOKE `r``o`@`%` FROM `a'b``c d`@`10.0.%`",
              "users: GRANT and REVOKE of a role")
        let two = MySQLAccountRef(user: "b", host: "localhost")
        check(MySQLAccountSQL.defaultRoles([myRole, two], for: a, flavor: .mysql).sql == "SET DEFAULT ROLE `r``o`@`%`, `b`@`localhost` TO `a'b``c d`@`10.0.%`"
              && MySQLAccountSQL.defaultRoles([], for: a, flavor: .mysql).sql == "SET DEFAULT ROLE NONE TO `a'b``c d`@`10.0.%`"
              && MySQLAccountSQL.defaultRoles([mariaRole, two], for: a, flavor: .mariadb).sql == "SET DEFAULT ROLE `r``o` FOR `a'b``c d`@`10.0.%`"
              && MySQLAccountSQL.defaultRoles([], for: a, flavor: .mariadb).sql == "SET DEFAULT ROLE NONE FOR `a'b``c d`@`10.0.%`",
              "users: default roles (MySQL: several, TO; MariaDB: one, FOR)")
        check(MySQLAccountSQL.limit(.userConnections, 4, for: a)?.sql == "ALTER USER `a'b``c d`@`10.0.%` WITH MAX_USER_CONNECTIONS 4"
              && MySQLAccountSQL.limit(.queries, 0, for: a)?.sql.hasSuffix("WITH MAX_QUERIES_PER_HOUR 0") == true
              && MySQLAccountSQL.limit(.updates, -1, for: a) == nil,
              "users: resource limits (0 is none, negatives refused)")
        check(MySQLAccountSQL.expiry(.days(90), for: a)?.sql.hasSuffix(" PASSWORD EXPIRE INTERVAL 90 DAY") == true
              && MySQLAccountSQL.expiry(.never, for: a)?.sql.hasSuffix(" PASSWORD EXPIRE NEVER") == true
              && MySQLAccountSQL.expiry(.serverDefault, for: a)?.sql.hasSuffix(" PASSWORD EXPIRE DEFAULT") == true
              && MySQLAccountSQL.expiry(.now, for: a)?.sql == "ALTER USER `a'b``c d`@`10.0.%` PASSWORD EXPIRE"
              && MySQLAccountSQL.expiry(.days(0), for: a) == nil && MySQLAccountSQL.expiry(.days(70000), for: a) == nil,
              "users: password lifetime and expiry")
        check(MySQLAccountSQL.require(.ssl, for: a).sql.hasSuffix(" REQUIRE SSL") && MySQLAccountSQL.Require(sslType: "ANY") == .ssl
              && MySQLAccountSQL.Require(sslType: "") == MySQLAccountSQL.Require.none && MySQLAccountSQL.Require(sslType: "SPECIFIED") == nil,
              "users: REQUIRE NONE / SSL / X509, read from ssl_type")
        check(MySQLAccountSQL.tablePrivilege("SHOW VIEW", database: "sh_op%", table: "t`1", account: a, grant: true)?.sql
              == "GRANT SHOW VIEW ON `sh_op%`.`t``1` TO `a'b``c d`@`10.0.%`"
              && MySQLAccountSQL.tablePrivilege("RELOAD", database: "d", table: "t", account: a, grant: true) == nil,
              "users: table grants name the database as it is (no wildcards at that level); unknown privileges refused")
    }

    private static func masking(_ check: (Bool, String) -> Void) {
        let a = MySQLAccountRef(user: "u`1", host: "h'2")
        let generated: [PreparedStatement] = [
            PGRoleSQL.create(PGRoleSQL.NewRole(name: "r", password: "hunter-a"), salt: salt),
            PGRoleSQL.setPassword("r", "hunter-b"),
            PGRoleSQL.setPassword("r", "hünter\\c'"),
            MySQLAccountSQL.create(a, password: "hunter-d'\\", noBackslashEscapes: false),
            MySQLAccountSQL.create(a, password: "hunter-e'\\", noBackslashEscapes: true),
            MySQLAccountSQL.setPassword(a, "hunter-f", flavor: .mysql, noBackslashEscapes: false),
            MySQLAccountSQL.setPassword(a, "hunter-g\\'", flavor: .mariadb, noBackslashEscapes: false),
        ]
        var leaks: [String] = []
        for s in generated {
            let logged = SecretMask.mask(s.sql).text
            for secret in s.secrets where logged.contains(secret) || s.shown.contains(secret) { leaks.append(logged) }
            if !logged.contains(SecretMask.placeholder) { leaks.append(logged) }
        }
        check(leaks.isEmpty, "mask: every password statement Niu writes is masked in the log and in Review Changes"
              + (leaks.isEmpty ? "" : ": " + leaks.joined(separator: " | ")))
        let grant = "GRANT USAGE ON *.* TO `niu_test_u`@`%` IDENTIFIED BY PASSWORD '*94BDCEBE19083CE2A1F959FD02F964C7AF4CFC29'"
        let masked = SecretMask.mask(grant).text
        check(!masked.contains("94BDCEBE") && masked.contains("`niu_test_u`@`%`"),
              "mask: the password hash in MariaDB's SHOW GRANTS is masked, the account stays readable (\(masked))")
        let err = SecretMask.scrub("syntax error near 'hunter-b'", secrets: PGRoleSQL.setPassword("r", "hunter-b").secrets)
        check(!err.contains("hunter-b"), "mask: a server message quoting the password is scrubbed")
    }

    // MARK: replication slots

    private static func slotQuery(_ check: (Bool, String) -> Void) {
        let v12: Set<String> = ["slot_name", "plugin", "slot_type", "datoid", "database", "temporary", "active", "active_pid", "xmin",
                                "catalog_xmin", "restart_lsn", "confirmed_flush_lsn"]
        let v13 = v12.union(["wal_status", "safe_wal_size"])
        let v17 = v13.union(["two_phase", "conflicting", "inactive_since", "invalidation_reason", "failover", "synced"])
        let v18 = v17.union(["two_phase_at"])
        var bad: [String] = []
        for (v, cols) in [("12", v12), ("13", v13), ("17", v17), ("18", v18)] {
            let q = ReplicationSlots.query(columns: cols, standby: false)
            for c in ReplicationSlots.optional where cols.contains(c) != q.contains(c) { bad.append("\(v): \(c)") }
            if !q.contains("pg_wal_lsn_diff(pg_current_wal_lsn(), restart_lsn)") { bad.append("\(v): size") }
        }
        check(bad.isEmpty, "slots: the query reads only the columns each version has (12, 13, 17, 18)" + (bad.isEmpty ? "" : ": \(bad)"))
        let standby = ReplicationSlots.query(columns: v18, standby: true)
        check(standby.contains("coalesce(pg_last_wal_receive_lsn(), pg_last_wal_replay_lsn())") && !standby.contains("pg_current_wal_lsn"),
              "slots: on a standby the retained WAL is measured from the last WAL received")
        check(ReplicationSlots.query(columns: v18, standby: false, retained: false).contains("NULL::bigint")
              && !ReplicationSlots.query(columns: v18, standby: false, retained: false).contains("pg_wal_lsn_diff"),
              "slots: a fallback query without the retained size")
        var s = ReplicationSlot(name: "s", plugin: nil, type: "physical", database: nil, temporary: false, active: false, pid: nil,
                                restartLSN: "0/1", confirmedFlushLSN: nil, retainedBytes: ReplicationSlots.staleThreshold)
        let staleInactive = s.isStale()
        s.active = true
        let staleActive = s.isStale()
        s.active = false; s.retainedBytes = ReplicationSlots.staleThreshold - 1
        check(staleInactive && !staleActive && !s.isStale() && ReplicationSlots.staleThreshold == 1 << 30,
              "slots: inactive with 1 GiB or more of WAL is flagged, active or less is not")
        let drop = ReplicationSlots.drop("a'b")
        check(drop.sql == "SELECT pg_drop_replication_slot('a''b')" && !drop.transactional, "slots: drop is quoted and marked not transactional")
    }

    // MARK: routines

    private static func routines(_ check: (Bool, String) -> Void) {
        check(RoutineSQL.replacingCreate("-- note\n/* c */  create function f() returns int", with: "OR REPLACE")
              == "-- note\n/* c */  CREATE OR REPLACE function f() returns int"
              && RoutineSQL.replacingCreate("CREATE OR REPLACE FUNCTION f()", with: "OR REPLACE") == "CREATE OR REPLACE FUNCTION f()"
              && RoutineSQL.replacingCreate("SELECT 1", with: "OR REPLACE") == nil
              && RoutineSQL.replacingCreate("CREATED x", with: "OR REPLACE") == nil,
              "routines: CREATE becomes CREATE OR REPLACE after comments, and only a real CREATE")
        let p = RoutineRef(schema: nil, name: "p`x", arguments: "IN a int", kind: .procedure)
        let mysql = RoutineSQL.mysqlEditable("CREATE DEFINER=`root`@`%` PROCEDURE `p``x`(IN a int)\nBEGIN SELECT a; END", p, database: "shop", mariadb: false)
        let maria = RoutineSQL.mysqlEditable("CREATE DEFINER=`root`@`%` PROCEDURE `p``x`(IN a int)\nBEGIN SELECT a; END", p, database: "shop", mariadb: true)
        check(mysql.contains("DROP PROCEDURE IF EXISTS `shop`.`p``x`;\nCREATE DEFINER") && maria.contains("CREATE OR REPLACE DEFINER")
              && !maria.contains("DROP"), "routines: MySQL drops and creates, MariaDB replaces")
        let f = RoutineRef(schema: "my s", name: "f\"n", arguments: "a integer, b text", kind: .function)
        check(RoutineSQL.drop(f, dialect: .postgres).sql == "DROP FUNCTION \"my s\".\"f\"\"n\"(a integer, b text)"
              && RoutineSQL.drop(f, dialect: .postgres).transactional
              && RoutineSQL.drop(RoutineRef(schema: nil, name: "a", kind: .aggregate), dialect: .postgres).sql == "DROP AGGREGATE \"a\"()"
              && !RoutineSQL.drop(p, dialect: .mysql).transactional && RoutineSQL.drop(p, dialect: .mysql).sql == "DROP PROCEDURE `p``x`",
              "routines: DROP names the overload by its arguments (PostgreSQL); MySQL's commits by itself")
        check(RoutineSQL.isNumericID("16384") && !RoutineSQL.isNumericID("1 OR 1=1") && !RoutineSQL.isNumericID("") && !RoutineSQL.isNumericID(nil)
              && !RoutineSQL.isNumericID("١٢"), "routines: only plain digits are spliced as an object id")
        let agg = RoutineSQL.pgAggregate(RoutineRef(schema: "public", name: "s", arguments: "integer", kind: .aggregate),
                                         transition: "int4pl", stateType: "integer", final: nil, combine: "int4pl", initial: "0", sortOperator: nil)
        check(agg.contains("CREATE OR REPLACE AGGREGATE \"public\".\"s\"(integer) (\n    SFUNC = int4pl,\n    STYPE = integer,\n    COMBINEFUNC = int4pl,\n    INITCOND = '0'\n)"),
              "routines: an aggregate is rebuilt from pg_aggregate")
    }

    private static func completion(_ check: (Bool, String) -> Void) {
        var cat = SchemaCatalog()
        cat.defaultSchema = "public"
        cat.schemas = ["public", "sales"]
        cat.tables = [.init(schema: "public", name: "calls", isView: false, columns: ["id"])]
        cat.routines = [.init(schema: "public", name: "calc_total"), .init(schema: "sales", name: "refund"), .init(schema: "public", name: "Odd Fn")]
        func at(_ s: String) -> [SQLCompletion.Suggestion] {
            let parts = s.components(separatedBy: "|")
            return SQLCompletion.suggest(text: parts.joined(), cursor: (parts[0] as NSString).length, catalog: cat, dialect: .postgres)?.items ?? []
        }
        let calc = at("SELECT cal|")
        check(calc.contains { $0.text == "calc_total" && $0.kind == .function } && calc.first?.text == "calls",
              "complete: functions after tables (\(calc.map(\.text)))")
        check(at("SELECT sales.re|").map(\.text) == ["refund"] && !at("SELECT re|").contains { $0.text == "refund" },
              "complete: a function of another schema only after schema.")
        check(!at("SELECT | FROM calls").contains { $0.kind == .function } && at("SELECT od|").contains { $0.text == "\"Odd Fn\"" },
              "complete: no functions before a letter is typed; names quoted when needed")
    }

    // MARK: staged changes in a workspace

    @MainActor
    private static func staged(_ dir: URL, _ check: (Bool, String) -> Void) {
        let path = dir.appendingPathComponent("staged.sqlite").path
        FileManager.default.createFile(atPath: path, contents: nil)
        var cfg = ConnectionConfig()
        cfg.name = "Staged"; cfg.kind = .sqlite; cfg.filePath = path
        let session = DBSession(config: cfg)
        final class Flag { var on = false }
        let connected = Flag()
        Task { try? await session.connect(); connected.on = true }
        guard spin(10, until: { connected.on }), session.sql != nil else { check(false, "staged: connect"); return }
        let ws = WorkspaceModel(session: session)
        ws.state = .ready
        let st = ws.staged
        st.stage(key: "k1", subject: "s", label: "one", icon: "person.crop.circle", scope: .server, PreparedStatement("SELECT 1"))
        let first = st.items.first?.id
        st.stage(key: "k1", subject: "s", label: "one", icon: "person.crop.circle", scope: .server, PreparedStatement("SELECT 2"))
        st.stage(key: "k2", subject: "s", label: "two", icon: "tablecells", scope: .database, PreparedStatement("SELECT 3"))
        check(st.items.count == 2 && st.items.first?.id == first && st.items.first?.statement.sql == "SELECT 2",
              "staged: changing the same thing again replaces its statement in place")
        check(ws.pendingChanges.count == 2 && ws.databasePendingChanges.map(\.label) == ["two"] && ws.applyIsAtomic,
              "staged: they join Review Changes; only database-scope ones count as lost on a switch")
        st.stage(key: "k3", subject: "t", label: "three", icon: "point.3.connected.trianglepath.dotted", scope: .server,
                 PreparedStatement("SELECT 4", transactional: false))
        check(!ws.applyIsAtomic, "staged: one statement that commits by itself makes the save run one by one")
        st.discard(scope: .database)
        check(st.items.map(\.key) == ["k1", "k3"], "staged: a database switch drops only the database's changes")
        st.unstage(subject: "s"); st.unstage(subject: "t")

        // A failing save: the password is not in the message shown, and nothing is lost from the list.
        st.stage(key: "pw", subject: "u", label: "u", icon: "person.crop.circle", scope: .server,
                 PreparedStatement(sql: "SELECT hunter9secret", shown: "SELECT ********", secrets: ["hunter9secret"]))
        var done: Bool?
        ws.applyPending { done = $0 }
        _ = spin(10, until: { done != nil })
        check(done == false && ws.applyFailure?.message.contains("hunter9secret") == false && ws.applyFailure?.message.contains("********") == true
              && st.items.count == 1 && ws.pendingChanges.first?.display == "SELECT ********",
              "staged: a server error quoting the password shows it masked (\(ws.applyFailure?.message ?? "-"))")
        st.unstage(subject: "u")
        session.close()
    }

    // MARK: live PostgreSQL

    @MainActor
    private static func pgLive(_ c: ConnectionConfig, _ check: (Bool, String) -> Void) {
        let d = PostgresDriver(config: c)
        let id = PGRoleSQL.ident
        let r1 = "niu_test_r\"a'b c", r1b = "niu_test_renamed", grp = "niu_test_grp"
        let table = "niu_test_t"
        func cleanup() {
            for r in [r1, r1b, grp] {
                _ = try? d.execute("REASSIGN OWNED BY \(id(r)) TO CURRENT_USER")
                _ = try? d.execute("DROP OWNED BY \(id(r))")
                _ = try? d.execute("DROP ROLE IF EXISTS \(id(r))")
            }
            _ = try? d.execute("DROP TABLE IF EXISTS public.\(table)")
            if let drops = try? d.strings("""
                SELECT format('DROP ROUTINE %s', p.oid::regprocedure) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
                WHERE n.nspname = 'public' AND p.proname LIKE 'niu\\_test\\_%'
                """) { for s in drops { _ = try? d.execute(s) } }
            _ = try? d.execute("SELECT pg_drop_replication_slot(slot_name) FROM pg_replication_slots WHERE slot_name LIKE 'niu\\_test\\_%' AND NOT active")
        }
        do { try d.connect() } catch { check(false, "pg admin: connect (\(error))"); return }
        cleanup()
        defer {
            cleanup()
            let left = (try? d.strings("""
                SELECT (SELECT count(*) FROM pg_roles WHERE rolname LIKE 'niu\\_test\\_%')
                     + (SELECT count(*) FROM pg_proc WHERE proname LIKE 'niu\\_test\\_%')
                     + (SELECT count(*) FROM pg_replication_slots WHERE slot_name LIKE 'niu\\_test\\_%')
                """).first) ?? "?"
            check(left == "0", "pg admin: nothing named niu_test_* is left on the server (\(left))")
            d.close()
        }
        let db = d.currentDatabase
        func apply(_ ss: [PreparedStatement?]) -> PendingApply.Outcome {
            let list = ss.compactMap { $0 }
            return PendingApply.run(d, kind: .postgres, statements: list.map(\.sql), inTransaction: list.allSatisfy(\.transactional))
        }
        func role(_ n: String) -> PGRole? { (try? PGRoles.load(d))?.roles.first { $0.name == n } }
        let pw = "Pw-niu-1'x"

        // Create, attributes, membership.
        let made = apply([PGRoleSQL.create(PGRoleSQL.NewRole(name: grp, attributes: [.login: false])),
                          PGRoleSQL.create(PGRoleSQL.NewRole(name: r1, connectionLimit: 3, password: pw)),
                          PGRoleSQL.membership(r1, in: grp, grant: true)])
        let r = role(r1)
        check(made.ok && r?.has(.login) == true && r?.has(.createdb) == false && r?.connectionLimit == 3 && r?.memberOf == [grp]
              && role(grp)?.members == [r1] && role(grp)?.has(.login) == false,
              "pg roles: create (hostile name), attributes, connection limit and membership (\(made.error ?? "ok"))")
        let snap = try? PGRoles.load(d)
        check(snap?.meSuperuser == true && snap?.canManageRoles == true && snap?.roles.contains { $0.isPredefined } == true,
              "pg roles: the list says who is connected and what it may do")

        // The verifier made here logs in.
        func login(_ password: String) -> String? {
            var lc = c
            lc.user = r1; lc.password = password
            let ld = PostgresDriver(config: lc)
            defer { ld.close() }
            do { try ld.connect(); return try ld.strings("SELECT current_user").first } catch { return "error: \(error.localizedDescription)" }
        }
        let stored = (try? d.strings("SELECT left(rolpassword, 14) FROM pg_authid WHERE rolname = \(PGRoleSQL.literal(r1))").first) ?? nil
        check(login(pw) == r1 && stored == "SCRAM-SHA-256$", "pg roles: the role logs in with the password sent as a SCRAM verifier (\(login(pw) ?? "-"))")
        let odd = "pässwörd\\x'1"
        let changed = apply([PGRoleSQL.setPassword(r1, odd)])
        check(changed.ok && login(odd) == r1 && login(pw) != r1, "pg roles: a non-ASCII password with a backslash (sent as E'') logs in")

        let attrs = apply([PGRoleSQL.setAttribute(r1, .createdb, true), PGRoleSQL.setValidUntil(r1, "2031-01-01"),
                           PGRoleSQL.setConnectionLimit(r1, -1)])
        let r2 = role(r1)
        check(attrs.ok && r2?.has(.createdb) == true && r2?.validUntil?.hasPrefix("2031-01-01") == true && r2?.connectionLimit == -1,
              "pg roles: CREATEDB, VALID UNTIL and no connection limit (\(r2?.validUntil ?? "-"))")
        _ = apply([PGRoleSQL.setValidUntil(r1, "")])
        check(role(r1)?.validUntil == nil || role(r1)?.validUntil == "infinity", "pg roles: no expiry again (\(role(r1)?.validUntil ?? "nil"))")

        // Privileges in this database.
        _ = try? d.execute("CREATE TABLE public.\(table) (id int)")
        let granted = apply([PGRoleSQL.database("CREATE", on: db, role: r1, grant: true), PGRoleSQL.schema("CREATE", on: "public", role: r1, grant: true),
                             PGRoleSQL.allTables("SELECT", in: "public", role: r1, grant: true)])
        let p = try? PGRoles.privileges(d, role: r1)
        let pub = p?.schemas.first { $0.name == "public" }, tables = p?.tables.first { $0.schema == "public" }
        check(granted.ok && p?.database == db && p?.databaseDirect.contains("CREATE") == true && p?.databaseEffective.contains("CONNECT") == true
              && pub?.direct.contains("CREATE") == true && (tables?.direct["SELECT"] ?? 0) == tables?.count && (tables?.count ?? 0) >= 1,
              "pg privileges: database, schema and all-tables grants are read back (\(granted.error ?? "ok"))")
        let revoked = apply([PGRoleSQL.database("CREATE", on: db, role: r1, grant: false), PGRoleSQL.schema("CREATE", on: "public", role: r1, grant: false),
                             PGRoleSQL.allTables("SELECT", in: "public", role: r1, grant: false)])
        let p2 = try? PGRoles.privileges(d, role: r1)
        check(revoked.ok && p2?.databaseDirect.contains("CREATE") == false && p2?.schemas.first { $0.name == "public" }?.direct.contains("CREATE") == false
              && (p2?.tables.first { $0.schema == "public" }?.direct["SELECT"] ?? 0) == 0, "pg privileges: and revoked")

        // DROP ROLE refused while the role owns something; the dependents say where.
        _ = try? d.execute("ALTER TABLE public.\(table) OWNER TO \(id(r1))")
        let deps = try? PGRoles.dependents(d, role: r1)
        let refused = apply([PGRoleSQL.drop(r1)])
        check((deps?.first { $0.database == db }?.owns ?? 0) >= 1 && !refused.ok && role(r1) != nil,
              "pg roles: DROP ROLE fails while it owns objects, and the dependents say so (\(refused.error.map { QueryRecorder.oneLine($0) } ?? "-"))")
        for s in PGRoleSQL.reassignHint(r1, to: snap?.me ?? "postgres").components(separatedBy: "\n") { _ = try? d.execute(s) }
        check(((try? PGRoles.dependents(d, role: r1)) ?? [PGRoleDependents(database: "?", owns: 1, privileges: 0)]).isEmpty,
              "pg roles: after the REASSIGN / DROP OWNED hint nothing is left")

        // Rename, then drop.
        let renamed = apply([PGRoleSQL.rename(r1, to: r1b)])
        check(renamed.ok && role(r1) == nil && role(r1b)?.memberOf == [grp], "pg roles: rename keeps the membership")
        let dropped = apply([PGRoleSQL.drop(r1b), PGRoleSQL.drop(grp)])
        check(dropped.ok && role(r1b) == nil && role(grp) == nil, "pg roles: drop")

        // Functions: overloads, a procedure, an aggregate, a hostile name.
        let fns = [
            "CREATE FUNCTION public.niu_test_fn(a integer) RETURNS integer LANGUAGE sql AS $$ SELECT a + 1 $$",
            "CREATE FUNCTION public.niu_test_fn(a text, b text) RETURNS text LANGUAGE sql AS $$ SELECT a || b $$",
            "CREATE PROCEDURE public.niu_test_proc() LANGUAGE sql AS $$ SELECT 1 $$",
            "CREATE AGGREGATE public.niu_test_agg(integer) (SFUNC = int4pl, STYPE = integer, INITCOND = '0')",
            "CREATE FUNCTION public.\"niu_test_f\"\"x y\"(integer) RETURNS integer LANGUAGE sql AS $$ SELECT $1 $$",
        ]
        var setupError: String?
        for s in fns { do { _ = try d.execute(s) } catch { setupError = error.localizedDescription } }
        let list = ((try? d.routines(schema: "public", includeExtensions: false)) ?? []).filter { $0.name.hasPrefix("niu_test_") }
        let sigs = Set(list.map(\.signature))
        check(setupError == nil && sigs == ["niu_test_fn(a integer)", "niu_test_fn(a text, b text)", "niu_test_proc()",
                                            "niu_test_agg(integer)", "niu_test_f\"x y(integer)"]
              && list.first { $0.name == "niu_test_proc" }?.kind == .procedure && list.first { $0.name == "niu_test_agg" }?.kind == .aggregate,
              "pg functions: overloads, procedure, aggregate and a quoted name are listed (\(sigs.sorted()))")
        var defs: [String] = []
        for rt in list {
            do {
                let def = try d.routineDefinition(rt)
                _ = try d.execute(def.editable)   // what Open in Query Tab + Run All does
                defs.append(rt.name)
            } catch { check(false, "pg functions: definition of \(rt.signature) (\(error))") }
        }
        check(defs.count == list.count, "pg functions: every definition reads and runs again as CREATE OR REPLACE (\(defs.count))")
        if let fn = list.first(where: { $0.signature == "niu_test_fn(a integer)" }) {
            let r = apply([RoutineSQL.drop(fn, dialect: .postgres)])
            let after = ((try? d.routines(schema: "public", includeExtensions: false)) ?? []).filter { $0.name == "niu_test_fn" }
            check(r.ok && after.map(\.arguments) == ["a text, b text"], "pg functions: DROP removes only that overload")
        }
        let cat = try? SchemaLoader.load(d, currentSchema: "public")
        check(cat?.routines.contains { $0.name == "niu_test_proc" } == true && cat?.routines.contains { $0.schema == "pg_catalog" } == false,
              "pg functions: the completion catalog has them, without the system ones")

        // Replication slots.
        check(ReplicationSlots.canRead(d), "pg slots: the slots view can be read")
        let walLevel = (try? d.strings("SHOW wal_level").first) ?? nil
        if walLevel == "replica" || walLevel == "logical" {
            do {
                _ = try d.execute("SELECT pg_create_physical_replication_slot('niu_test_slot', true)")
                let snap = try ReplicationSlots.load(d)
                let s = snap.slots.first { $0.name == "niu_test_slot" }
                check(s?.type == "physical" && s?.active == false && s?.restartLSN != nil && (s?.retainedBytes ?? -1) >= 0
                      && snap.columns.contains("wal_status") == (s?.walStatus != nil) && snap.retainedError == nil && s?.isStale(0) == true,
                      "pg slots: a new physical slot is listed with its retained WAL (\(s?.retainedBytes.map(String.init) ?? "-") bytes, \(s?.walStatus ?? "no wal_status"))")
                let drop = ReplicationSlots.drop("niu_test_slot")
                let r = PendingApply.run(d, kind: .postgres, statements: [drop.sql], inTransaction: drop.transactional)
                check(r.ok && !r.atomic && (try? ReplicationSlots.load(d))?.slots.contains { $0.name == "niu_test_slot" } == false,
                      "pg slots: dropped one by one, outside a transaction")
            } catch { check(false, "pg slots: \(error)") }
        } else {
            check(true, "pg slots: wal_level is \(walLevel ?? "?"): no slot created")
        }
    }

    // MARK: live PostgreSQL default privileges and single objects

    @MainActor
    private static func pgPrivilegesLive(_ c: ConnectionConfig, _ check: (Bool, String) -> Void) {
        let d = PostgresDriver(config: c)
        let id = PGRoleSQL.ident
        let owner = "niu_test_dp_owner", grantee = "niu_test_dp \"g'", schema = "niu_test_dp s"
        func cleanup() {
            _ = try? d.execute("DROP SCHEMA IF EXISTS \(id(schema)) CASCADE")
            for r in [owner, grantee] {
                _ = try? d.execute("DROP OWNED BY \(id(r))")
                _ = try? d.execute("DROP ROLE IF EXISTS \(id(r))")
            }
        }
        do { try d.connect() } catch { check(false, "pg privileges: connect (\(error))"); return }
        cleanup()
        defer {
            cleanup()
            let left = (try? d.strings("""
                SELECT (SELECT count(*) FROM pg_roles WHERE rolname LIKE 'niu\\_test\\_dp%')
                     + (SELECT count(*) FROM pg_namespace WHERE nspname LIKE 'niu\\_test\\_dp%')
                """).first) ?? "?"
            check(left == "0", "pg privileges: nothing named niu_test_dp* is left on the server (\(left))")
            d.close()
        }
        func apply(_ ss: [PreparedStatement?]) -> PendingApply.Outcome {
            let list = ss.compactMap { $0 }
            guard list.count == ss.count else { return PendingApply.Outcome(error: "a statement was refused") }
            return PendingApply.run(d, kind: .postgres, statements: list.map(\.sql), inTransaction: true)
        }
        let version = (try? PGRoles.load(d))?.serverVersion ?? 0
        let q = "\(id(schema))."
        let setup = ["CREATE ROLE \(id(owner)) NOLOGIN", "CREATE ROLE \(id(grantee)) NOLOGIN",
                     "CREATE SCHEMA \(id(schema)) AUTHORIZATION \(id(owner))", "SET ROLE \(id(owner))",
                     "CREATE TABLE \(q)t (id int, \"we ird\" text)", "CREATE VIEW \(q)v AS SELECT 1 AS x",
                     "CREATE SEQUENCE \(q)sq", "CREATE FUNCTION \(q)f(a integer, b text) RETURNS int LANGUAGE sql AS $$ SELECT a $$",
                     "CREATE PROCEDURE \(q)p() LANGUAGE sql AS $$ SELECT 1 $$",
                     "CREATE AGGREGATE \(q)agg(integer) (SFUNC = int4pl, STYPE = integer, INITCOND = '0')"]
        var setupError: String?
        for st in setup { do { _ = try d.execute(st) } catch { setupError = error.localizedDescription } }
        _ = try? d.execute("RESET ROLE")
        check(setupError == nil && version >= 120000, "pg privileges: test objects (\(setupError ?? "server \(version)"))")

        // Default privileges: grant, read back, take effect on a new object, revoke.
        let tablesRule = PGDefaultRule(grantor: owner, schema: schema, type: .tables, privileges: [])
        let made = apply([PGRoleSQL.defaultPrivilege("SELECT", type: .tables, grantor: owner, schema: schema, role: grantee, grant: true),
                          PGRoleSQL.defaultPrivilege("EXECUTE", type: .functions, grantor: owner, schema: nil, role: grantee, grant: true),
                          PGRoleSQL.defaultPrivilege("USAGE", type: .schemas, grantor: owner, schema: nil, role: grantee, grant: true)]
                         + (version >= 170000 ? [PGRoleSQL.defaultPrivilege("MAINTAIN", type: .tables, grantor: owner, schema: schema, role: grantee, grant: true)] : []))
        let rules = (try? PGRoles.defaultPrivileges(d, role: grantee)) ?? []
        let tables = rules.first { $0.id == tablesRule.id }
        check(made.ok && rules.count == 3 && tables?.privileges == (version >= 170000 ? ["SELECT", "MAINTAIN"] : ["SELECT"])
              && rules.contains { $0.type == .functions && $0.schema == nil && $0.privileges == ["EXECUTE"] && $0.grantor == owner }
              && rules.contains { $0.type == .schemas && $0.privileges == ["USAGE"] },
              "pg default privileges: per schema and for every schema, read back by grantor and type (\(made.error ?? rules.map(\.id).joined(separator: " | ")))")
        let born = (try? d.execute("SET ROLE \(id(owner))")) != nil && (try? d.execute("CREATE TABLE \(q)born (id int)")) != nil
        _ = try? d.execute("RESET ROLE")
        let inherits = (try? d.strings("SELECT has_table_privilege(\(PGRoleSQL.literal(grantee)), \(PGRoleSQL.literal(q + "born")), 'SELECT')").first) ?? nil
        check(born && inherits == "t", "pg default privileges: a table the owner creates afterwards gives the grantee SELECT")
        let revoked = apply([PGRoleSQL.defaultPrivilege("SELECT", type: .tables, grantor: owner, schema: schema, role: grantee, grant: false),
                             PGRoleSQL.defaultPrivilege("EXECUTE", type: .functions, grantor: owner, schema: nil, role: grantee, grant: false)])
        let after = (try? PGRoles.defaultPrivileges(d, role: grantee)) ?? []
        check(revoked.ok && !after.contains { $0.type == .functions } && after.first { $0.id == tablesRule.id }?.privileges.contains("SELECT") != true,
              "pg default privileges: revoked")
        _ = try? d.execute("DROP TABLE \(q)born")

        // Single objects: every kind listed with its owner; grants on each read back, columns too.
        guard let list = try? PGRoles.objects(d, role: grantee) else { check(false, "pg objects: list"); return }
        let mine = list.objects.filter { $0.ref.schema == schema }
        func obj(_ name: String) -> PGObjectGrant? { mine.first { $0.ref.name == name } }
        check(obj("t")?.ref.kind == .table && obj("v")?.ref.kind == .view && obj("sq")?.ref.kind == .sequence
              && obj("f")?.ref.kind == .function && obj("f")?.ref.arguments == "a integer, b text" && obj("p")?.ref.kind == .procedure
              && obj("agg")?.ref.kind == .aggregate && obj("t")?.owner == owner && mine.allSatisfy { $0.direct.isEmpty },
              "pg objects: tables, views, sequences, functions, procedures and aggregates with their owner (\(mine.map(\.ref.id)))")
        guard let t = obj("t"), let v = obj("v"), let sq = obj("sq"), let f = obj("f"), let p = obj("p"), let agg = obj("agg") else { return }
        let granted = apply([PGRoleSQL.object("SELECT", on: t.ref, role: grantee, grant: true), PGRoleSQL.object("INSERT", on: v.ref, role: grantee, grant: true),
                             PGRoleSQL.object("USAGE", on: sq.ref, role: grantee, grant: true), PGRoleSQL.object("EXECUTE", on: f.ref, role: grantee, grant: true),
                             PGRoleSQL.object("EXECUTE", on: p.ref, role: grantee, grant: true), PGRoleSQL.object("EXECUTE", on: agg.ref, role: grantee, grant: true),
                             PGRoleSQL.column("UPDATE", "we ird", on: t.ref, role: grantee, grant: true)])
        let list2 = ((try? PGRoles.objects(d, role: grantee))?.objects ?? []).filter { $0.ref.schema == schema }
        func obj2(_ name: String) -> PGObjectGrant? { list2.first { $0.ref.name == name } }
        let cols = (try? PGRoles.columns(d, role: grantee, of: t.ref)) ?? []
        check(granted.ok && obj2("t")?.direct == ["SELECT"] && obj2("t")?.columnGrants == true && obj2("v")?.direct == ["INSERT"]
              && obj2("sq")?.direct == ["USAGE"] && obj2("f")?.direct == ["EXECUTE"] && obj2("p")?.direct == ["EXECUTE"] && obj2("agg")?.direct == ["EXECUTE"]
              && cols.map(\.name) == ["id", "we ird"] && cols.last?.direct == ["UPDATE"] && cols.first?.direct.isEmpty == true,
              "pg objects: GRANT on a table, view, sequence, function, procedure, aggregate and column read back (\(granted.error ?? "ok"))")
        let back = apply([PGRoleSQL.object("SELECT", on: t.ref, role: grantee, grant: false), PGRoleSQL.object("INSERT", on: v.ref, role: grantee, grant: false),
                          PGRoleSQL.object("USAGE", on: sq.ref, role: grantee, grant: false), PGRoleSQL.object("EXECUTE", on: f.ref, role: grantee, grant: false),
                          PGRoleSQL.object("EXECUTE", on: p.ref, role: grantee, grant: false), PGRoleSQL.object("EXECUTE", on: agg.ref, role: grantee, grant: false),
                          PGRoleSQL.column("UPDATE", "we ird", on: t.ref, role: grantee, grant: false)])
        let list3 = ((try? PGRoles.objects(d, role: grantee))?.objects ?? []).filter { $0.ref.schema == schema }
        check(back.ok && list3.allSatisfy { $0.direct.isEmpty && !$0.columnGrants }, "pg objects: and revoked")
        let ownerView = ((try? PGRoles.objects(d, role: owner))?.objects ?? []).first { $0.ref.schema == schema && $0.ref.name == "t" }
        check(ownerView?.direct.isSuperset(of: Set(PGPrivilege.table)) == true, "pg objects: the owner holds every privilege of what it owns")
        let capped = try? PGRoles.objects(d, role: grantee, cap: 2)
        check(capped?.truncated == true && capped?.objects.count == 2, "pg objects: past the cap the list says it is cut")
    }

    // MARK: live PostgreSQL through the workspace (what the tabs do)

    @MainActor
    private static func pgWorkspace(_ c: ConnectionConfig, _ check: (Bool, String) -> Void) {
        let role = "niu_test_ws 'q\""
        let admin = PostgresDriver(config: c)
        guard (try? admin.connect()) != nil else { check(false, "pg workspace: connect"); return }
        let otherDB = "niu_test_privdb"
        func cleanup() {
            _ = try? admin.execute("DROP DATABASE IF EXISTS \(PGRoleSQL.ident(otherDB)) WITH (FORCE)")
            _ = try? admin.execute("DROP OWNED BY \(PGRoleSQL.ident(role))")
            _ = try? admin.execute("DROP ROLE IF EXISTS \(PGRoleSQL.ident(role))")
            _ = try? admin.execute("DROP FUNCTION IF EXISTS public.niu_test_wsfn()")
        }
        cleanup()
        _ = try? admin.execute("CREATE FUNCTION public.niu_test_wsfn() RETURNS int LANGUAGE sql AS $$ SELECT 1 $$")
        let session = DBSession(config: c)
        let ws = WorkspaceModel(session: session)
        defer {
            ws.staged.discard(scope: .database); ws.staged.discard(scope: .server)
            ws.closeAll()
            session.close()
            cleanup()
            admin.close()
        }
        Task { await ws.connect() }
        guard spin(20, until: { ws.state == .ready && !ws.loadingItems && ws.features.roles }) else { check(false, "pg workspace: connect"); return }
        let home = ws.currentDatabase
        check(ws.features.roles && ws.features.replicationSlots && ws.routines.contains { $0.name == "niu_test_wsfn" },
              "pg workspace: Roles, Replication Slots and the Functions folder are offered")
        ws.openRoles()
        guard case .roles(let roles)? = ws.activeTab?.content else { check(false, "pg workspace: roles tab"); return }
        ws.openSlots()
        guard case .slots(let slots)? = ws.activeTab?.content else { check(false, "pg workspace: slots tab"); return }
        if let fn = ws.routines.first(where: { $0.name == "niu_test_wsfn" }) { ws.openRoutine(fn) }
        guard case .routine(let rt)? = ws.activeTab?.content else { check(false, "pg workspace: routine tab"); return }
        _ = spin(10, until: { !roles.loading && !slots.loading && !rt.loading })
        check(rt.definition?.text.contains("niu_test_wsfn") == true && rt.error == nil, "pg workspace: the function tab shows its definition")

        // Stage a new role with a password and an attribute: nothing runs until Apply; the review shows it masked.
        let pw = "Ws-pass-niu-2"
        roles.stageCreate(PGRoleSQL.NewRole(name: role, attributes: [.login: true], password: pw))
        check((try? admin.strings("SELECT count(*) FROM pg_roles WHERE rolname = \(PGRoleSQL.literal(role))").first) == "0"
              && ws.pendingChanges.count == 1 && ws.pendingChanges[0].display.contains("********") && !ws.pendingChanges[0].display.contains(pw),
              "pg workspace: a staged CREATE ROLE has not run, and Review Changes masks the password")
        check(roles.selectedNew?.label == role && roles.selection == RolesTabModel.newTag + RolesTabModel.pgSubject(role) + ":create",
              "pg workspace: the staged role is selected in the list and its detail shows the statement (\(roles.selection ?? "none"))")
        let mark = session.recorder.entries(after: 0).last?.id ?? 0
        var done: Bool?
        ws.applyPending { done = $0 }
        _ = spin(15, until: { done != nil && !roles.loading })
        _ = spin(10, until: { roles.pg.roles.contains { $0.name == role } && !roles.loading })
        let logged = session.recorder.entries(after: mark).map(\.text)
        check(done == true && roles.pg.roles.contains { $0.name == role } && ws.pendingChanges.isEmpty,
              "pg workspace: Apply creates it and the tab reloads (\(ws.applyFailure?.message ?? "ok"))")
        _ = spin(5, until: { roles.selection == role })
        check(roles.selection == role && roles.selectedRole?.name == role, "pg workspace: after Apply the new role is selected (\(roles.selection ?? "none"))")
        check(logged.contains { $0.hasPrefix("CREATE ROLE") } && !logged.contains { $0.contains(pw) || $0.contains("SCRAM-SHA-256$") },
              "pg workspace: the log has the statement, without the password or its verifier")

        // Toggling twice leaves nothing staged; a database grant and an attribute are staged.
        guard let r = roles.pg.roles.first(where: { $0.name == role }) else { return }
        roles.selection = role
        roles.loadDetail()
        _ = spin(10, until: { roles.privileges != nil && !roles.detailLoading })
        roles.setAttribute(r, .createdb, true)
        roles.setAttribute(r, .createdb, false)
        check(ws.pendingChanges.isEmpty, "pg workspace: setting a value back unstages it")
        roles.setAttribute(r, .createdb, true)
        roles.setDatabasePrivilege("TEMPORARY", true)
        check(ws.pendingChanges.count == 2 && ws.databasePendingChanges.count == 1 && roles.attribute(r, .createdb)
              && roles.databasePrivilege("TEMPORARY"), "pg workspace: the controls show the staged values")

        // Every database's privileges by default, a block each, read through the tab's own connections; a grant in a
        // database that isn't open opens it and waits there.
        _ = try? admin.execute("CREATE DATABASE \(PGRoleSQL.ident(otherDB))")
        Task { await ws.loadDatabases() }
        _ = spin(10, until: { ws.databases.contains(otherDB) })
        roles.loadDetail()
        _ = spin(30, until: { roles.databasePrivileges.first(where: { $0.name == otherDB })?.state != nil })
        let block = roles.databasePrivileges.first { $0.name == otherDB }
        check(roles.privilegesFilter == nil && block?.state?.database == otherDB && !ws.openSpaces.contains { $0.name == otherDB },
              "pg workspace: every database is read by default, without opening it (\(block?.state?.database ?? block?.error ?? "none"))")
        if let st = block?.state, let pub = st.schemas.first(where: { $0.name == "public" }) {
            roles.setSchemaPrivilege(pub, "CREATE", true, in: otherDB)
            _ = spin(20, until: { ws.openSpaces.first(where: { $0.name == otherDB })?.staged.items.count == 1 })
            let sp = ws.openSpaces.first { $0.name == otherDB }
            check(sp?.staged.items.map(\.statement.sql) == ["GRANT CREATE ON SCHEMA \"public\" TO \(PGRoleSQL.ident(role))"]
                  && ws.staged.items.count == 2 && roles.schemaPrivilege(pub, "CREATE", in: otherDB) && roles.waitingCount == 3,
                  "pg workspace: a schema grant in another database opens it and waits there (\(sp?.staged.items.map(\.statement.sql) ?? []))")
            roles.setSchemaPrivilege(pub, "CREATE", false, in: otherDB)
            check(sp?.staged.items.isEmpty == true && ws.staged.items.count == 2, "pg workspace: setting it back unstages it there")
        } else {
            check(false, "pg workspace: the other database's public schema")
        }
        // One database picked: only it, with its default privileges and objects.
        roles.choosePrivilegesDatabase(otherDB)
        _ = spin(10, until: { roles.privileges?.database == otherDB && !roles.detailLoading })
        check(roles.privileges?.database == otherDB && roles.detailDatabase == otherDB && roles.databasePrivileges.isEmpty,
              "pg workspace: picking a database shows only it (\(roles.privileges?.database ?? roles.detailError ?? "none"))")
        roles.choosePrivilegesDatabase(nil)
        _ = spin(10, until: { roles.privileges?.database == home && !roles.detailLoading })
        check(roles.privilegesFilter == nil && roles.databasePrivilege("TEMPORARY"),
              "pg workspace: back to every database, the tab's own staged grant still shows")

        // Default privileges and single objects through the tab: staged per database, set back unstages.
        _ = spin(10, until: { roles.defaults != nil && roles.objects != nil })
        roles.addDefaultRule(grantor: roles.pg.me, schema: "public", type: .sequences)
        if let rule = roles.defaultRules.first(where: { $0.type == .sequences && $0.schema == "public" }) {
            roles.setDefaultPrivilege(rule, "USAGE", true)
            let staged = ws.pendingChanges.last?.statement ?? ""
            check(roles.defaultPrivilege(rule, "USAGE") && ws.databasePendingChanges.count == 2
                  && staged == "ALTER DEFAULT PRIVILEGES FOR ROLE \(PGRoleSQL.ident(roles.pg.me)) IN SCHEMA \"public\" GRANT USAGE ON SEQUENCES TO \(PGRoleSQL.ident(role))",
                  "pg workspace: a default-privilege rule added in the tab stages ALTER DEFAULT PRIVILEGES (\(staged))")
            roles.setDefaultPrivilege(rule, "USAGE", false)
        } else { check(false, "pg workspace: the added default-privilege rule is listed") }
        if let fn = roles.objects?.objects.first(where: { $0.ref.name == "niu_test_wsfn" }) {
            roles.selectedObject = fn.id
            roles.setObjectPrivilege(fn, "EXECUTE", true)
            let staged = ws.pendingChanges.last?.statement ?? ""
            check(roles.objectPrivilege(fn, "EXECUTE") && roles.isObjectWaiting(fn)
                  && staged == "GRANT EXECUTE ON ROUTINE \"public\".\"niu_test_wsfn\"() TO \(PGRoleSQL.ident(role))",
                  "pg workspace: a function picked in the objects list stages GRANT … ON ROUTINE (\(staged))")
            roles.setObjectPrivilege(fn, "EXECUTE", false)
            roles.selectedObject = nil
        } else { check(false, "pg workspace: the objects list has the function") }
        check(ws.pendingChanges.count == 2, "pg workspace: setting them back leaves the two earlier changes only")

        // Open another database beside this one: nothing is asked and every staged change stays; each database lists
        // its own functions, on its own connection. Closing this one asks about its 1 change only: its function tab
        // closes, the server's tabs (roles, slots) and the role change stay.
        let other = ws.databases.first { $0 != home } ?? "postgres"
        var asked: Confirmation?
        ws.ask = { asked = $0 }
        let second = ws.openDatabase(other)
        _ = spin(20, until: { second?.state == .ready && second?.loadingItems == false })
        check(asked == nil && ws.openSpaces.map(\.name) == [home, other] && ws.pendingChanges.count == 2,
              "pg workspace: opening \(other) beside \(home) asks nothing and keeps both staged changes (\(ws.openSpaces.map(\.name)))")
        check(second.map { $0.session !== ws.session && !$0.routines.contains { $0.name == "niu_test_wsfn" } } == true
              && ws.primary.routines.contains { $0.name == "niu_test_wsfn" },
              "pg workspace: the second database has its own connection and its own Functions folder")
        ws.closeDatabase(ws.primary)
        check(asked?.title.contains("1") == true, "pg workspace: closing \(home) asks about its 1 change (\(asked?.title ?? "no question"))")
        asked?.action()
        let kinds = ws.tabs.map { t -> String in
            switch t.content { case .roles: return "roles"; case .slots: return "slots"; case .routine: return "routine"; default: return "other" }
        }
        check(ws.openSpaces.map(\.name) == [other] && kinds.contains("roles") && kinds.contains("slots") && !kinds.contains("routine"),
              "pg workspace: after closing \(home) the roles and slots tabs stay, its function tab closed (\(kinds))")
        check(ws.pendingChanges.count == 1 && ws.pendingChanges[0].statement.contains("CREATEDB"),
              "pg workspace: the role change stays, the grant on \(home) is gone")
        check(!ws.routines.contains { $0.name == "niu_test_wsfn" }, "pg workspace: the Functions folder shown is \(other)'s")

        // Drop from the tab: staged and the review opened; applied, the role is gone.
        ws.staged.discard(scope: .server)
        if let r = roles.pg.roles.first(where: { $0.name == role }) { roles.stageDrop(r) }
        check(ws.reviewing && ws.pendingChanges.first?.statement == "DROP ROLE \(PGRoleSQL.ident(role))", "pg workspace: Drop… stages DROP ROLE and opens the review")
        done = nil
        ws.applyPending { done = $0 }
        _ = spin(15, until: { done != nil })
        check(done == true && (try? admin.strings("SELECT count(*) FROM pg_roles WHERE rolname = \(PGRoleSQL.literal(role))").first) == "0",
              "pg workspace: and Apply drops it")
        ws.reviewing = false
        // Back home, for the next checks that use this connection's settings; the other one closes with its connection.
        let back = ws.openDatabase(home)
        _ = spin(15, until: { back === ws.primary && !ws.primary.loadingItems })
        let otherSession = second?.session
        if let second { ws.closeDatabase(second) }
        check(ws.openSpaces.map(\.name) == [home] && otherSession?.isClosed == true && ws.currentDatabase == home,
              "pg workspace: reopening \(home) uses the window's connection; closing \(other) closes its own")
    }

    // MARK: live MySQL, MariaDB

    /// The Users tab of a MySQL or MariaDB connection: every database's privileges by default, a block each, from SHOW
    /// GRANTS alone (no database opened); a grant in any of them waits in the server's Review Changes; picking one
    /// shows only it and its tables.
    @MainActor
    private static func myWorkspace(_ c: ConnectionConfig, _ check: (Bool, String) -> Void) {
        let name = c.kind.rawValue
        let admin = MySQLDriver(config: c)
        guard (try? admin.connect()) != nil else { check(false, "\(name) workspace: connect"); return }
        let acc = MySQLAccountRef(user: "niu_test_ws", host: "%")
        let otherDB = "niu_test_wsdb"
        func cleanup() {
            _ = try? admin.execute("DROP USER IF EXISTS \(MySQLAccountSQL.account(acc))")
            _ = try? admin.execute("DROP DATABASE IF EXISTS `\(otherDB)`")
        }
        cleanup()
        _ = try? admin.execute("CREATE DATABASE `\(otherDB)`")
        _ = try? admin.execute("CREATE TABLE `\(otherDB)`.t (id INT PRIMARY KEY)")
        _ = try? admin.execute("CREATE USER \(MySQLAccountSQL.account(acc))")
        if let g = MySQLAccountSQL.privilege("SELECT", database: otherDB, account: acc, grant: true) { _ = try? admin.execute(g.sql) }
        let session = DBSession(config: c)
        let ws = WorkspaceModel(session: session)
        defer {
            ws.staged.discard(scope: .database); ws.staged.discard(scope: .server)
            ws.closeAll()
            session.close()
            cleanup()
            admin.close()
        }
        Task { await ws.connect() }
        guard spin(20, until: { ws.state == .ready && !ws.loadingItems && ws.features.roles }) else { check(false, "\(name) workspace: connect"); return }
        let home = ws.currentDatabase
        Task { await ws.loadDatabases() }
        _ = spin(10, until: { ws.databases.contains(otherDB) })
        ws.openRoles()
        guard case .roles(let roles)? = ws.activeTab?.content else { check(false, "\(name) workspace: users tab"); return }
        _ = spin(10, until: { !roles.loading && roles.my.accounts.contains { $0.ref == acc } })
        roles.selection = roles.my.accounts.first { $0.ref == acc }?.id
        roles.loadDetail()
        _ = spin(10, until: { roles.grants != nil && !roles.detailLoading })
        check(roles.privilegesFilter == nil && roles.myPrivilegeDatabases.contains(otherDB) && roles.myPrivilegeDatabases.contains(home)
              && roles.serverDatabasePrivileges(otherDB) == ["SELECT"] && roles.databasePrivilegeMy("SELECT", in: otherDB)
              && !ws.openSpaces.contains { $0.name == otherDB && $0.name != home },
              "\(name) workspace: every database shows by default, from SHOW GRANTS (\(roles.serverDatabasePrivileges(otherDB).sorted()))")
        roles.setDatabasePrivilegeMy("INSERT", true, in: otherDB)
        let sql = ws.staged.items.map(\.statement.sql)
        check(sql.count == 1 && sql[0].hasPrefix("GRANT INSERT ON") && sql[0].contains("wsdb") && roles.databasePrivilegeMy("INSERT", in: otherDB)
              && !roles.databasePrivilegeMy("INSERT", in: home),
              "\(name) workspace: a grant in another database waits in Review Changes, only there (\(sql))")
        roles.setDatabasePrivilegeMy("INSERT", false, in: otherDB)
        check(ws.staged.items.isEmpty, "\(name) workspace: setting it back unstages it")
        roles.choosePrivilegesDatabase(otherDB)
        _ = spin(10, until: { roles.tables?.database == otherDB && !roles.detailLoading })
        check(roles.myPrivilegeDatabases == [otherDB] && roles.tables?.database == otherDB && roles.tables?.tables.contains { $0.name == "t" } == true,
              "\(name) workspace: picking a database shows only it, and its tables (\(roles.tables?.database ?? "none"))")
        roles.choosePrivilegesDatabase(nil)
        _ = spin(10, until: { roles.tables?.database == home && !roles.detailLoading })
        check(roles.privilegesFilter == nil && roles.myPrivilegeDatabases.count > 1 && (home.isEmpty || roles.tables?.database == home),
              "\(name) workspace: back to every database, the tables are the tab's own database's (\(roles.tables?.database ?? "none"))")
    }

    @MainActor
    private static func mysqlLive(_ c: ConnectionConfig, _ check: (Bool, String) -> Void) {
        let name = c.kind.rawValue
        let d = MySQLDriver(config: c)
        let a = MySQLAccountRef(user: "niu_test_a'b`c d", host: "%")
        let renamed = MySQLAccountRef(user: "niu_test_renamed", host: "%")
        let lim = MySQLAccountRef(user: "niu_test_lim", host: "%")
        let tdb = "niu_test_db"
        let role = c.kind == .mariadb ? MySQLAccountRef(user: "niu_test_role'x", host: "", hostless: true)
                                      : MySQLAccountRef(user: "niu_test_role'x", host: "%")
        func cleanup() {
            for x in [a, renamed, lim] { _ = try? d.execute("DROP USER IF EXISTS \(MySQLAccountSQL.account(x))") }
            _ = try? d.execute("DROP ROLE IF EXISTS \(MySQLAccountSQL.account(role))")
            _ = try? d.execute("DROP DATABASE IF EXISTS \(tdb)")
            _ = try? d.execute("DROP PROCEDURE IF EXISTS niu_test_proc")
            _ = try? d.execute("DROP FUNCTION IF EXISTS niu_test_fn")
        }
        do { try d.connect() } catch { check(false, "\(name) admin: connect (\(error))"); return }
        cleanup()
        defer {
            cleanup()
            let left = (try? d.strings("""
                SELECT (SELECT COUNT(*) FROM mysql.user WHERE User LIKE 'niu\\_test\\_%')
                     + (SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_NAME LIKE 'niu\\_test\\_%')
                     + (SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME LIKE 'niu\\_test\\_%')
                """).first) ?? "?"
            check(left == "0", "\(name) admin: nothing named niu_test_* is left on the server (\(left))")
            d.close()
        }
        guard let snap = try? MySQLAccounts.load(d) else { check(false, "\(name) users: load"); return }
        let nbe = snap.noBackslashEscapes, flavor = snap.flavor
        check(flavor == (c.kind == .mariadb ? .mariadb : .mysql) && snap.canManageAccounts && snap.current != nil && snap.limited == nil
              && snap.accounts.contains { $0.ref == snap.current },
              "\(name) users: the list, the flavour (\(snap.version)) and who is connected")
        // The header counts what the list shows: the server's own accounts are hidden until ticked.
        let listed = snap.accounts.filter { !RolesTabModel.isSystemAccount($0.ref) }
        let users = listed.filter { !$0.isRole }.count, allUsers = snap.accounts.filter { !$0.isRole }.count
        let summary = RolesTabModel.accountCount(shown: listed, all: snap.accounts)
        check(users < allUsers && summary.hasPrefix(String(format: L("%d of %d accounts"), users, allUsers))
              && RolesTabModel.accountCount(shown: snap.accounts, all: snap.accounts).hasPrefix(String(format: L("%d accounts"), allUsers)),
              "\(name) users: the header counts the listed accounts, and how many there are (\(summary))")
        func apply(_ ss: [PreparedStatement?]) -> PendingApply.Outcome {
            let list = ss.compactMap { $0 }
            return PendingApply.run(d, kind: c.kind, statements: list.map(\.sql), inTransaction: list.allSatisfy(\.transactional))
        }
        func account(_ r: MySQLAccountRef) -> MySQLAccount? { (try? MySQLAccounts.load(d))?.accounts.first { $0.ref == r } }
        func login(_ r: MySQLAccountRef, _ pw: String) -> String {
            var lc = c
            lc.user = r.user; lc.password = pw; lc.database = ""
            let ld = MySQLDriver(config: lc)
            defer { ld.close() }
            do { try ld.connect(); return (try ld.strings("SELECT CURRENT_USER()").first) ?? "?" } catch { return "error: " + error.localizedDescription }
        }
        let pw1 = "My-pw-1'\\x", pw2 = "My-pw-2\"y"
        let made = apply([MySQLAccountSQL.create(a, password: pw1, noBackslashEscapes: nbe)])
        let acc = account(a)
        check(made.ok && !made.atomic && acc?.locked == false && acc?.plugin.isEmpty == false,
              "\(name) users: CREATE USER with a hostile name, one by one (\(made.error ?? acc?.plugin ?? "-"))")
        let first = login(a, pw1)
        check(first.hasPrefix(a.user + "@"), "\(name) users: it logs in with its password (\(first))")
        let pluginBefore = acc?.plugin
        let changed = apply([MySQLAccountSQL.setPassword(a, pw2, flavor: flavor, noBackslashEscapes: nbe)])
        check(changed.ok && login(a, pw2).hasPrefix(a.user + "@") && !login(a, pw1).hasPrefix(a.user + "@") && account(a)?.plugin == pluginBefore,
              "\(name) users: the new password works, the old one not, the plugin stays (\(pluginBefore ?? "-"))")
        let locked = apply([MySQLAccountSQL.lock(a, true)])
        let lockedLogin = login(a, pw2)
        check(locked.ok && account(a)?.locked == true && lockedLogin.hasPrefix("error"),
              "\(name) users: a locked account is shown locked and cannot log in (\(QueryRecorder.oneLine(lockedLogin)))")
        _ = apply([MySQLAccountSQL.lock(a, false)])
        check(account(a)?.locked == false, "\(name) users: unlocked")

        // Grants: global, per database (escaped name), read back and revoked with the stored pattern.
        let g1 = apply([MySQLAccountSQL.privilege("PROCESS", database: nil, account: a, grant: true),
                        MySQLAccountSQL.privilege("SELECT", database: tdb, account: a, grant: true),
                        MySQLAccountSQL.privilege("INSERT", database: tdb, account: a, grant: true)])
        let grants = try? MySQLAccounts.grants(d, a, noBackslashEscapes: nbe)
        let pattern = grants?.databases.keys.first { MySQLAccountSQL.databaseName(ofPattern: $0) == tdb }
        check(g1.ok && grants?.global.contains("PROCESS") == true && pattern == "niu\\_test\\_db"
              && grants?.databases[pattern ?? ""] == ["SELECT", "INSERT"] && grants?.lines.count ?? 0 >= 2,
              "\(name) grants: global and per-database grants read back; the database grant names only \(tdb) (\(pattern ?? "-"))")
        let hash = try! NSRegularExpression(pattern: "\\*[0-9A-F]{40}|\\$A\\$[0-9]{3}\\$")
        check(grants?.lines.contains { hash.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) != nil } == false,
              "\(name) grants: SHOW GRANTS is shown without password hashes")
        let g2 = apply([MySQLAccountSQL.privilege("PROCESS", database: nil, account: a, grant: false),
                        MySQLAccountSQL.privilege("SELECT", database: tdb, pattern: pattern, account: a, grant: false),
                        MySQLAccountSQL.privilege("INSERT", database: tdb, pattern: pattern, account: a, grant: false)])
        let after = try? MySQLAccounts.grants(d, a, noBackslashEscapes: nbe)
        check(g2.ok && after?.global.contains("PROCESS") == false && after?.databases.isEmpty == true, "\(name) grants: revoked")

        // An account without privileges sees only itself, and may not manage others.
        let limMade = apply([MySQLAccountSQL.create(lim, password: pw1, noBackslashEscapes: nbe)])
        var lc = c
        lc.user = lim.user; lc.password = pw1; lc.database = ""
        let ld = MySQLDriver(config: lc)
        if limMade.ok, (try? ld.connect()) != nil {
            let ls = try? MySQLAccounts.load(ld)
            check(ls?.limited != nil && ls?.accounts.map(\.ref) == [lim] && ls?.canManageAccounts == false,
                  "\(name) users: an account that cannot read mysql.user sees only itself (\(ls?.limited.map { QueryRecorder.oneLine($0) } ?? "-"))")
            let own = try? MySQLAccounts.grants(ld, lim, noBackslashEscapes: nbe)
            check(own?.lines.isEmpty == false, "\(name) users: and its own SHOW GRANTS")
            ld.close()
        } else { check(false, "\(name) users: limited account login (\(limMade.error ?? "connect failed"))") }

        // Roles: create, grant to the account, make it the default, give it a privilege; then take it all back.
        let rmade = apply([MySQLAccountSQL.createRole(role), MySQLAccountSQL.role(role, to: a, grant: true),
                           MySQLAccountSQL.defaultRoles([role], for: a, flavor: flavor),
                           MySQLAccountSQL.privilege("SELECT", database: tdb, account: role, grant: true)])
        let rs = try? MySQLAccounts.load(d)
        let roleGrants = try? MySQLAccounts.grants(d, role, noBackslashEscapes: nbe)
        check(rmade.ok && rs?.rolesReadable == true && rs?.roles.contains { $0.ref == role } == true
              && rs?.accounts.first { $0.ref == a }?.isRole == false
              && rs?.roleGrants[a]?.contains { $0.role == role } == true && rs?.defaultRoles[a] == [role]
              && rs?.members(of: role).contains(a) == true && roleGrants?.databases.values.contains { $0.contains("SELECT") } == true,
              "\(name) roles: CREATE ROLE, GRANT role TO user, default role and a privilege of the role, read back (\(rmade.error ?? role.display))")
        let rback = apply([MySQLAccountSQL.defaultRoles([], for: a, flavor: flavor), MySQLAccountSQL.role(role, to: a, grant: false)])
        let rs2 = try? MySQLAccounts.load(d)
        check(rback.ok && rs2?.defaultRoles[a] == nil && rs2?.roleGrants[a] == nil, "\(name) roles: default NONE and REVOKE (\(rback.error ?? "ok"))")
        let rdrop = apply([MySQLAccountSQL.dropRole(role)])
        check(rdrop.ok && (try? MySQLAccounts.load(d))?.accounts.contains { $0.ref == role } == false, "\(name) roles: DROP ROLE")

        // Limits, password lifetime and expiry, TLS required.
        let lim1 = apply(MySQLAccountSQL.Limit.allCases.enumerated().map { MySQLAccountSQL.limit($1, $0 + 3, for: a) })
        let la = account(a)
        check(lim1.ok && la?.limits == [.queries: 3, .updates: 4, .connections: 5, .userConnections: 6],
              "\(name) users: the four resource limits read back (\(la?.limits.map { "\($0.key.rawValue)=\($0.value)" }.sorted() ?? []))")
        _ = apply(MySQLAccountSQL.Limit.allCases.map { MySQLAccountSQL.limit($0, 0, for: a) })
        check(account(a)?.limits.values.allSatisfy { $0 == 0 } == true, "\(name) users: limits back to none")
        let e1 = apply([MySQLAccountSQL.expiry(.days(30), for: a)]); let e1a = account(a)
        let e2 = apply([MySQLAccountSQL.expiry(.never, for: a)]); let e2a = account(a)
        let e3 = apply([MySQLAccountSQL.expiry(.serverDefault, for: a)]); let e3a = account(a)
        check(e1.ok && e2.ok && e3.ok && e1a?.lifetimeKnown == true && e1a?.passwordLifetime == 30 && e2a?.passwordLifetime == 0
              && e3a?.passwordLifetime == nil && e3a?.passwordExpired == false && (try? MySQLAccounts.load(d))?.defaultPasswordLifetime != nil,
              "\(name) users: password lifetime every 30 days, never, the server's default")
        let now = apply([MySQLAccountSQL.expiry(.now, for: a)])
        let expired = account(a)?.passwordExpired
        let renewed = apply([MySQLAccountSQL.setPassword(a, pw2, flavor: flavor, noBackslashEscapes: nbe)])
        check(now.ok && expired == true && renewed.ok && account(a)?.passwordExpired == false,
              "\(name) users: PASSWORD EXPIRE marks it expired; a new password ends it")
        let tls = apply([MySQLAccountSQL.require(.ssl, for: a)])
        let tlsAccount = account(a)
        let plainLogin = c.useTLS ? "skipped" : login(a, pw2)
        check(tls.ok && tlsAccount?.sslType == "ANY" && tlsAccount.flatMap { $0.sslType.flatMap(MySQLAccountSQL.Require.init(sslType:)) } == .ssl
              && (c.useTLS || plainLogin.hasPrefix("error")),
              "\(name) users: REQUIRE SSL is read back, and a login without TLS is refused (\(QueryRecorder.oneLine(plainLogin)))")
        _ = apply([MySQLAccountSQL.require(.none, for: a)])
        check(account(a)?.sslType == "" && login(a, pw2).hasPrefix(a.user + "@"), "\(name) users: REQUIRE NONE lets it in again")

        // Table privileges: one table, one view; read back per database, kept by the server when the table goes.
        var tsetup: String?
        for st in ["CREATE DATABASE \(tdb)", "CREATE TABLE \(tdb).niu_test_t (id int)", "CREATE VIEW \(tdb).niu_test_v AS SELECT 1 AS x"] {
            do { _ = try d.execute(st) } catch { tsetup = error.localizedDescription }
        }
        let tg = apply([MySQLAccountSQL.tablePrivilege("SELECT", database: tdb, table: "niu_test_t", account: a, grant: true),
                        MySQLAccountSQL.tablePrivilege("UPDATE", database: tdb, table: "niu_test_t", account: a, grant: true),
                        MySQLAccountSQL.tablePrivilege("SHOW VIEW", database: tdb, table: "niu_test_v", account: a, grant: true)])
        let tl = try? MySQLAccounts.tables(d, a, database: tdb, noBackslashEscapes: nbe)
        check(tsetup == nil && tg.ok && tl?.tables.map(\.name) == ["niu_test_t", "niu_test_v"]
              && tl?.tables.first?.privileges == ["SELECT", "UPDATE"] && tl?.tables.last?.privileges == ["SHOW VIEW"] && tl?.tables.last?.isView == true,
              "\(name) tables: grants on a table and a view of \(tdb) read back (\(tsetup ?? tg.error ?? "ok"))")
        _ = try? d.execute("DROP TABLE \(tdb).niu_test_t")
        let gone = try? MySQLAccounts.tables(d, a, database: tdb, noBackslashEscapes: nbe)
        let ghost = gone?.tables.first { $0.name == "niu_test_t" }
        check(ghost?.exists == false && ghost?.privileges == ["SELECT", "UPDATE"], "\(name) tables: a dropped table's grants stay listed as gone")
        let tr = apply([MySQLAccountSQL.tablePrivilege("SELECT", database: tdb, table: "niu_test_t", account: a, grant: false),
                        MySQLAccountSQL.tablePrivilege("UPDATE", database: tdb, table: "niu_test_t", account: a, grant: false),
                        MySQLAccountSQL.tablePrivilege("SHOW VIEW", database: tdb, table: "niu_test_v", account: a, grant: false)])
        let tl2 = try? MySQLAccounts.tables(d, a, database: tdb, noBackslashEscapes: nbe)
        check(tr.ok && tl2?.tables.map(\.name) == ["niu_test_v"] && tl2?.tables.allSatisfy { $0.privileges.isEmpty } == true,
              "\(name) tables: revoked, also on the table that is gone (\(tr.error ?? "ok"))")

        // Rename and drop.
        let ren = apply([MySQLAccountSQL.rename(a, to: renamed)])
        check(ren.ok && account(a) == nil && account(renamed) != nil, "\(name) users: rename")
        let dropped = apply([MySQLAccountSQL.drop(renamed), MySQLAccountSQL.drop(lim)])
        check(dropped.ok && account(renamed) == nil && account(lim) == nil, "\(name) users: drop")

        // Routines of the current database: list, definition, Run All of the editable text, drop.
        do {
            _ = try d.execute("CREATE PROCEDURE niu_test_proc(IN a INT, OUT b INT) BEGIN SET b = a + 1; SELECT b; END")
            _ = try d.execute("CREATE FUNCTION niu_test_fn(x INT) RETURNS INT DETERMINISTIC RETURN x * 2")
            let list = try d.routines(schema: nil, includeExtensions: false).filter { $0.name.hasPrefix("niu_test_") }
            let proc = list.first { $0.name == "niu_test_proc" }, fn = list.first { $0.name == "niu_test_fn" }
            // MariaDB writes int(11).
            let args = proc?.arguments.lowercased().replacingOccurrences(of: "(11)", with: "")
            check(proc?.kind == .procedure && args == "in a int, out b int" && fn?.kind == .function && fn?.result.lowercased().hasPrefix("int") == true,
                  "\(name) functions: procedures and functions with their parameters (\(list.map(\.signature)))")
            if let proc {
                let def = try d.routineDefinition(proc)
                _ = try d.execute(def.editable)
                let still = try d.routines(schema: nil, includeExtensions: false).contains { $0.name == "niu_test_proc" }
                check(def.text.contains("BEGIN") && still && def.editable.contains(flavor == .mariadb ? "CREATE OR REPLACE" : "DROP PROCEDURE IF EXISTS"),
                      "\(name) functions: the definition runs again as one script (\(flavor == .mariadb ? "OR REPLACE" : "DROP + CREATE"))")
                let r = apply([RoutineSQL.drop(proc, dialect: .mysql)])
                let gone = try !d.routines(schema: nil, includeExtensions: false).contains { $0.name == "niu_test_proc" }
                check(r.ok && !r.atomic && gone,
                      "\(name) functions: DROP PROCEDURE, one by one")
            }
            let cat = try SchemaLoader.load(d)
            check(cat.routines.contains { $0.name == "niu_test_fn" }, "\(name) functions: in the completion catalog")
        } catch { check(false, "\(name) functions: \(error)") }
    }
}
