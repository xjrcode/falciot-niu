import Foundation

/// What a database already holds, named the way a backup file's `objects` line names things, so the restore sheet
/// can say before anything runs which of the file's objects exist already (and would be dropped with “Drop them
/// first”) and whether the database is empty.
enum BackupInspect {
    struct Target: Sendable, Equatable {
        /// Tables (or collections) in the database: 0 means empty.
        var tables = 0
        var views = 0
        var others = 0
        /// Every object, in the file's naming: `schema.name` and `schema.fn(args)` (PostgreSQL), `name` (MySQL,
        /// MongoDB, SQLite).
        var names: Set<String> = []

        var isEmpty: Bool { tables == 0 && views == 0 && others == 0 }

        /// The file's objects that are already there, in the file's order.
        func collisions(with objects: DumpObjects) -> [String] { objects.all.filter { names.contains($0) } }
    }

    static func postgresSQL() -> String {
        let user = "n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\\_%'"
        let notExt = { (oid: String) in "NOT EXISTS (SELECT 1 FROM pg_depend e WHERE e.objid = \(oid) AND e.deptype = 'e')" }
        return """
            SELECT CASE WHEN c.relkind IN ('r', 'p', 'f') THEN 't' WHEN c.relkind IN ('v', 'm') THEN 'v' ELSE 'o' END, n.nspname || '.' || c.relname
              FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
             WHERE c.relkind IN ('r', 'p', 'f', 'v', 'm', 'S') AND \(user) AND \(notExt("c.oid"))
            UNION ALL
            SELECT 'o', n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')'
              FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE \(user) AND \(notExt("p.oid"))
            UNION ALL
            SELECT 'o', n.nspname || '.' || t.typname FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
             WHERE \(user) AND \(notExt("t.oid"))
               AND (t.typtype IN ('e', 'd') OR (t.typtype = 'c' AND EXISTS (SELECT 1 FROM pg_class r WHERE r.oid = t.typrelid AND r.relkind = 'c')))
            """
    }

    static let mysqlSQL = """
        SELECT CASE WHEN TABLE_TYPE = 'VIEW' THEN 'v' WHEN TABLE_TYPE = 'SEQUENCE' THEN 'o' ELSE 't' END, TABLE_NAME
          FROM information_schema.TABLES WHERE TABLE_SCHEMA = DATABASE()
        UNION ALL
        SELECT 'o', ROUTINE_NAME FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = DATABASE()
        """

    static let sqliteSQL = """
        SELECT CASE type WHEN 'table' THEN 't' WHEN 'view' THEN 'v' ELSE 'o' END, name FROM sqlite_master
         WHERE name NOT LIKE 'sqlite\\_%' ESCAPE '\\' AND type IN ('table', 'view', 'trigger')
        """

    static func tally(_ rows: [(String, String)]) -> Target {
        var t = Target()
        for (kind, name) in rows {
            switch kind {
            case "t": t.tables += 1
            case "v": t.views += 1
            default: t.others += 1
            }
            t.names.insert(name)
        }
        return t
    }

    /// Opens a session of its own on `database` and reads what it holds.
    @concurrent static func read(_ config: ConnectionConfig, database: String) async throws -> Target {
        let s = try await BackupJob.open(config, database: database)
        defer { s.close() }
        switch s.backend {
        case .sql(let d):
            let sql: String
            switch config.kind {
            case .postgres: sql = postgresSQL()
            case .mysql, .mariadb: sql = mysqlSQL
            case .sqlite: sql = sqliteSQL
            default: return Target()
            }
            let rows = try await s.perform(origin: .app) { try d.query(sql).rows }
            return tally(rows.map { ($0.first.flatMap { $0 } ?? "o", $0.count > 1 ? ($0[1] ?? "") : "") })
        case .mongo(let m):
            let infos = try await s.perform(origin: .app) { try m.listCollections(db: database) }
            return tally(infos.filter { !$0.name.hasPrefix("system.") }.map { ($0.type == "view" ? "v" : "t", $0.name) })
        case .redis, .api:
            return Target()
        }
    }
}
