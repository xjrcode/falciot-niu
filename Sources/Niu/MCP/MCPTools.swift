import Foundation

struct MCPToolError: Error { let message: String }

/// The tools an MCP client can call. Argument checks and connection lookup run on the main actor (they read the
/// store); every database call runs inside one `DBSession.perform`, on the session's own queue, so a tool's steps
/// (switch database, open a read-only transaction, run, roll back) never interleave with another call's.
/// Holds a snapshot of the connections taken on the main actor; nothing here touches the store.
struct MCPTools {
    let connections: [ConnectionConfig]
    /// Writes allowed by the settings. A connection tagged production stays read-only whatever this says.
    let allowWrites: Bool
    let pool: MCPSessionPool

    static let defaultRows = 100
    static let maxRows = 1000
    static let maxCellChars = 2000
    /// Total characters of cell text in one answer; rows past it are dropped and `truncated` is set.
    static let maxResultChars = 4_000_000

    // MARK: definitions

    private static func tool(_ name: String, _ description: String, _ props: [String: Any] = [:], required: [String] = []) -> [String: Any] {
        ["name": name, "description": description,
         "inputSchema": ["type": "object", "properties": props, "required": required, "additionalProperties": false] as [String: Any]]
    }
    private static func str(_ d: String) -> [String: Any] { ["type": "string", "description": d] }
    private static var connectionArg: [String: Any] { str("Connection id, or its exact name, from list_connections.") }
    private static var databaseArg: [String: Any] { str("Database to use instead of the connection's own (SQL: database or catalog; BigQuery: project; MongoDB: database; Redis: database number).") }
    private static var limitArg: [String: Any] { ["type": "integer", "minimum": 1, "maximum": maxRows,
                                                  "description": "Maximum rows or documents to return (default \(defaultRows), at most \(maxRows))."] }

    /// Built on each use: `[String: Any]` isn't Sendable, so it can't be a shared static (tools/list is rare).
    static var definitions: [[String: Any]] { [
        tool("list_connections",
             "List the database connections saved in Niu: id, name, kind (postgres, mysql, mariadb, sqlserver, sqlite, csv, bigquery, mongo, redis), group, tag (local, development, testing, staging, production), host, port and database or file path, whether it goes through an SSH tunnel, and whether MCP may write to it. Passwords and other secrets are never returned."),
        tool("list_tables",
             "List the tables and views of a SQL connection (with the schemas available), the collections of a MongoDB database, or, for Redis (which has no tables), its databases with key counts and a sample of keys with their types.",
             ["connection": connectionArg, "database": databaseArg,
              "schema": str("SQL only: schema to list (PostgreSQL default public; SQL Server: all schemas; BigQuery: dataset, default all)."),
              "pattern": str("Redis only: SCAN pattern for the key sample, e.g. user:* (default *).")],
             required: ["connection"]),
        tool("describe_table",
             "Describe a table: columns (type, nullable, default, primary key, extra, comment), primary key, indexes, foreign keys both ways (foreign_keys: this table's columns and the table and columns they reference; referenced_by: the tables and columns that reference it) and, when the database gives it, the CREATE statement. For MongoDB, a collection: its indexes, estimated document count and the fields seen in a sample of documents with their types. For Redis, a key: its type, length and time to live.",
             ["connection": connectionArg, "table": str("Table name (MongoDB: collection; Redis: key)."),
              "schema": str("SQL only: schema of the table (PostgreSQL default public, SQL Server default dbo; BigQuery: dataset)."),
              "database": databaseArg],
             required: ["connection", "table"]),
        tool("run_query",
             "Run one SQL statement on a SQL connection and return columns, rows (cells as text, null for NULL; long cells are cut), the number of rows returned, whether more rows were left out, and the time taken. Read-only unless the person allowed writes in Niu's settings, and always read-only on connections tagged production: then only one statement that reads (SELECT, WITH … SELECT, VALUES, TABLE, SHOW, EXPLAIN, DESCRIBE, read-only PRAGMA) is accepted, and where the database supports it it also runs inside a read-only transaction. Writes are recorded in Niu's Change History, where the person can review and restore them. Database errors come back as tool errors with the database's message.",
             ["connection": connectionArg, "sql": str("The SQL statement, in the connection's dialect."),
              "limit": limitArg, "database": databaseArg],
             required: ["connection", "sql"]),
        tool("mongo_find",
             "Find documents in a MongoDB collection (read-only). Documents come back as JSON: ObjectId as {\"$oid\": …}, dates as {\"$date\": ISO-8601}, other special types as their shell text.",
             ["connection": connectionArg, "collection": str("Collection name."),
              "filter": str("Query filter as JSON or mongosh syntax, e.g. {\"status\": \"active\", \"age\": {\"$gt\": 30}}. Default {}."),
              "projection": str("Optional projection document, e.g. {\"name\": 1, \"_id\": 0}."),
              "sort": str("Optional sort document, e.g. {\"createdAt\": -1}."),
              "limit": limitArg, "database": databaseArg],
             required: ["connection", "collection"]),
    ] }
    static let names = Set(definitions.compactMap { $0["name"] as? String })

    // MARK: dispatch

    func call(_ name: String, _ a: [String: Any]) async throws -> Any {
        switch name {
        case "list_connections": return connections.map { Self.describe($0, allowWrites: allowWrites) }
        case "list_tables": return try await listTables(a)
        case "describe_table": return try await describeTable(a)
        case "run_query": return try await runQuery(a)
        case "mongo_find": return try await mongoFind(a)
        default: throw MCPToolError(message: "Unknown tool: \(name)")
        }
    }

    // MARK: connections

    static func isReadOnly(_ c: ConnectionConfig, allowWrites: Bool) -> Bool { !allowWrites || c.tag == .production }

    /// What a client may know about a connection. Built field by field from what is safe: no password, no SSH
    /// password or key path, no MongoDB URI (it can carry credentials and tokens in its options), no BigQuery key.
    static func describe(_ c: ConnectionConfig, allowWrites: Bool) -> [String: Any] {
        var out: [String: Any] = ["id": c.id.uuidString, "name": c.name, "kind": c.kind.rawValue, "tag": c.tag.rawValue,
                                  "group": c.group, "ssh": c.ssh.enabled, "read_only": isReadOnly(c, allowWrites: allowWrites)]
        switch c.kind {
        case .sqlite, .csv:
            out["file_path"] = c.filePath
        case .bigquery:
            out["project"] = c.opt("bigquery.project")
            if !c.opt("bigquery.location").isEmpty { out["location"] = c.opt("bigquery.location") }
        case .mongo where !c.opt("mongo.uri").isEmpty:
            if let u = try? MongoURI.parse(c.opt("mongo.uri")) {
                out["hosts"] = u.hosts.map { u.isSRV ? $0.host : "\($0.host):\($0.port)" }
                out["srv"] = u.isSRV
                out["database"] = u.database ?? c.database
            }
        default:
            out["host"] = c.host
            out["port"] = c.port
            out["database"] = c.database
        }
        if c.ssh.enabled { out["ssh_host"] = c.ssh.host }
        return out
    }

    private func connection(_ a: [String: Any]) throws -> ConnectionConfig {
        let ref = try string(a, "connection")
        if let c = connections.first(where: { $0.id.uuidString.caseInsensitiveCompare(ref) == .orderedSame }) { return c }
        let named = connections.filter { $0.name.caseInsensitiveCompare(ref) == .orderedSame }
        if named.count == 1 { return named[0] }
        if named.count > 1 { throw MCPToolError(message: "Several connections are named \(ref); use the id from list_connections.") }
        throw MCPToolError(message: "No connection \(ref). Use list_connections to see the ids.")
    }

    private func string(_ a: [String: Any], _ key: String) throws -> String {
        guard let s = a[key] as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw MCPToolError(message: "Missing argument: \(key)")
        }
        return s
    }
    private func optional(_ a: [String: Any], _ key: String) -> String? {
        guard let s = a[key] as? String, !s.trimmingCharacters(in: .whitespaces).isEmpty else { return nil }
        return s
    }
    private func limit(_ a: [String: Any]) -> Int {
        let n = (a["limit"] as? NSNumber)?.intValue ?? Self.defaultRows
        return min(max(n, 1), Self.maxRows)
    }

    // MARK: tools

    private func listTables(_ a: [String: Any]) async throws -> Any {
        let c = try connection(a)
        let database = optional(a, "database"), schema = optional(a, "schema"), pattern = optional(a, "pattern") ?? "*"
        return try await pool.with(c) { s in
            try await s.perform { () throws -> [String: Any] in
                switch s.backend {
                case .sql(let d):
                    try MCPSQLRunner.use(d, database: database, config: c)
                    let schemas = (try? d.schemas()) ?? []
                    let chosen = schema ?? (c.kind == .postgres ? "public" : nil)
                    let tables = try d.tables(schema: chosen).filter { $0.kind != .system }
                    var out: [String: Any] = ["database": d.currentDatabase,
                                              "tables": tables.map { t -> [String: Any] in
                                                  var e: [String: Any] = ["name": t.name, "type": t.kind.rawValue]
                                                  if let s = t.schema { e["schema"] = s }
                                                  return e
                                              }]
                    if let chosen { out["schema"] = chosen }
                    if !schemas.isEmpty { out["schemas"] = schemas }
                    return out
                case .mongo(let d):
                    let db = database ?? d.defaultDatabase
                    var out: [String: Any] = ["database": db,
                                              "collections": try d.listCollections(db: db).map { ["name": $0.name, "type": $0.type] }]
                    if let dbs = try? d.listDatabases() { out["databases"] = dbs.map { $0.name } }
                    return out
                case .redis(let d):
                    try MCPSQLRunner.selectRedis(d, database: database, config: c)
                    let sample = try d.scanAll(match: pattern, limit: 200, type: nil)
                    let info = try d.keyInfo(sample)
                    return ["note": "Redis has no tables: these are its databases and a sample of up to 200 keys of the current one. Use describe_table with a key for more.",
                            "database": d.currentDB,
                            "databases": try d.databases().filter { $0.keys > 0 || $0.index == d.currentDB }.map { ["index": $0.index, "keys": $0.keys] },
                            "keys": info.map { ["key": $0.key, "type": $0.type, "ttl_ms": $0.ttlMs] as [String: Any] }] as [String: Any]
                case .api(let d):
                    // The API families are the databases, the companies the schemas, the entity sets the tables.
                    let families = try d.families().map(\.path)
                    let db = database ?? families.first ?? "api/v2.0"
                    return ["note": d.openAPI != nil ? "OpenAPI GET operations, read-only." : d.graph != nil ? "A GraphQL API read as a database: each list of its query root is a table. Rows are read in Niu, not through run_query." : "Business Central read as a database: each API family is a database, each company a schema, each entity set a table. Rows are read in Niu, not through run_query.",
                            "database": db, "databases": families, "schemas": try d.companies().map(\.schema),
                            "tables": try d.tables(db).map { ["name": $0.name, "type": "table"] }] as [String: Any]
                }
            }
        }
    }

    private func describeTable(_ a: [String: Any]) async throws -> Any {
        let c = try connection(a)
        let name = try string(a, "table")
        let database = optional(a, "database"), schema = optional(a, "schema")
        return try await pool.with(c) { s in
            try await s.perform { () throws -> [String: Any] in
                switch s.backend {
                case .sql(let d):
                    try MCPSQLRunner.use(d, database: database, config: c)
                    let ref = TableRef(schema: schema, name: name)
                    let cols = try d.columns(of: ref)
                    if cols.isEmpty { throw MCPToolError(message: "No table \(schema.map { $0 + "." } ?? "")\(name) (or it has no columns).") }
                    let idx = (try? d.indexes(of: ref)) ?? []
                    var out: [String: Any] = [
                        "table": name, "database": d.currentDatabase,
                        "columns": cols.map { col -> [String: Any] in
                            var e: [String: Any] = ["name": col.name, "type": col.type, "nullable": col.nullable, "primary_key": col.isPrimaryKey]
                            e["default"] = col.defaultValue ?? NSNull()
                            if !col.extra.isEmpty { e["extra"] = col.extra }
                            if !col.comment.isEmpty { e["comment"] = col.comment }
                            return e
                        },
                        "primary_key": idx.first(where: { $0.primary })?.columns ?? cols.filter { $0.isPrimaryKey }.map { $0.name },
                        "indexes": idx.map { ["name": $0.name, "columns": $0.columns, "unique": $0.unique, "primary": $0.primary, "method": $0.method] as [String: Any] },
                    ]
                    if let schema { out["schema"] = schema }
                    // Foreign keys both ways (one catalog query; left out when the engine has none or it fails).
                    if let fks = try? ForeignKeyCatalog.load(d, kind: c.kind, table: ref), !fks.isEmpty {
                        func ref(_ t: TableRef) -> [String: Any] { t.schema.map { ["schema": $0, "table": t.name] } ?? ["table": t.name] }
                        out["foreign_keys"] = fks.outgoing.map { fk -> [String: Any] in
                            ["name": fk.name, "columns": fk.columns, "references": ref(fk.refTable).merging(["columns": fk.refColumns]) { a, _ in a }]
                        }
                        out["referenced_by"] = fks.incoming.map { fk -> [String: Any] in
                            ref(fk.table).merging(["name": fk.name, "columns": fk.columns, "referenced_columns": fk.refColumns]) { a, _ in a }
                        }
                    }
                    if let ddl = try? d.ddl(of: ref), !ddl.isEmpty { out["ddl"] = ddl }
                    return out
                case .mongo(let d):
                    let db = database ?? d.defaultDatabase
                    let sample = try d.find(db: db, coll: name, filter: BSONDocument(), projection: nil, sort: nil, skip: 0, limit: 50)
                    var fields: [String: Set<String>] = [:], order: [String] = []
                    for doc in sample {
                        for (k, v) in doc.elements {
                            if fields[k] == nil { order.append(k) }
                            fields[k, default: []].insert(v.typeName)
                        }
                    }
                    return ["collection": name, "database": db,
                            "estimated_count": (try? d.estimatedCount(db: db, coll: name)).map { $0 as Any } ?? NSNull(),
                            "indexes": try d.indexes(db: db, coll: name).map { MCPJSON.plain(.document($0)) },
                            "sampled_documents": sample.count,
                            "fields": order.map { ["name": $0, "types": fields[$0, default: []].sorted()] as [String: Any] }] as [String: Any]
                case .redis(let d):
                    try MCPSQLRunner.selectRedis(d, database: database, config: c)
                    guard let info = try d.keyInfo([name]).first, info.type != "none" else {
                        throw MCPToolError(message: "No key \(name) in database \(d.currentDB).")
                    }
                    return ["key": name, "database": d.currentDB, "type": info.type, "ttl_ms": info.ttlMs,
                            "length": try d.length(key: name, type: info.type)] as [String: Any]
                case .api(let d):
                    let first = try d.families().first?.path ?? "api/v2.0"
                    let db = database ?? first
                    if d.graph != nil {
                        let keys = try d.foreignKeys(db, name)
                        return ["table": name, "database": db,
                                "columns": try d.columns(db, name).map { ["name": $0.name, "type": $0.type, "nullable": $0.nullable, "primary_key": $0.isPrimaryKey] as [String: Any] },
                                "primary_key": ["id"],
                                "relations": keys.outgoing.map { ["name": $0.name, "column": $0.columns.first ?? "", "table": $0.refTable.name] }] as [String: Any]
                    }
                    if let service = d.openAPI {
                        let endpoint = try service.endpoint(name)
                        return ["table": name, "database": db, "operation": endpoint.key,
                                "columns": endpoint.columns.map { ["name": $0.name, "type": $0.type, "nullable": !$0.required] as [String: Any] },
                                "parameters": endpoint.parameters.map { ["name": $0.name, "in": $0.location, "required": $0.required] as [String: Any] }] as [String: Any]
                    }
                    let e = try d.entity(db, name)
                    return ["table": name, "database": db,
                            "columns": try d.columns(db, name).map { ["name": $0.name, "type": $0.type, "nullable": $0.nullable, "primary_key": $0.isPrimaryKey] as [String: Any] },
                            "primary_key": e.type.key,
                            "relations": e.type.navigation.map { ["name": $0.name, "type": $0.type] }] as [String: Any]
                }
            }
        }
    }

    private func runQuery(_ a: [String: Any]) async throws -> Any {
        let c = try connection(a)
        let sql = try string(a, "sql")
        let max = limit(a), database = optional(a, "database")
        guard !c.kind.readOnlySource else { throw MCPToolError(message: "This connector only runs queries in Niu.") }
        guard c.kind.isSQL else {
            throw MCPToolError(message: c.kind == .mongo ? "run_query is for SQL connections; use mongo_find for MongoDB."
                                                       : "run_query is for SQL connections; Redis commands are not available through MCP (list_tables and describe_table show keys).")
        }
        let readOnly = Self.isReadOnly(c, allowWrites: allowWrites)
        let verdict: SQLReadOnly.Verdict?
        if readOnly {
            let v = SQLReadOnly.check(sql, dialect: MCPSQLRunner.dialect(c.kind))
            guard v.readOnly else {
                let why = c.tag == .production && allowWrites ? " (this connection is tagged production, so it is read-only through MCP)" : ""
                throw MCPToolError(message: "Refused in read-only mode\(why): \(v.reason)")
            }
            verdict = v
        } else {
            verdict = nil
        }
        // Writes go to Change History (`MCPChangeCapture`) when it records this connection.
        let history: MCPChangeCapture.Mode? = readOnly ? nil : await MainActor.run {
            ChangeHistoryStore.shared.records(c) ? ChangeHistoryStore.shared.mcpMode : nil
        }
        let (out, kept) = try await pool.with(c) { s in
            try await s.perform { () throws -> ([String: Any], MCPChangeCapture.Kept?) in
                guard case .sql(let d) = s.backend else { throw MCPToolError(message: "Not a SQL connection") }
                try MCPSQLRunner.use(d, database: database, config: c)
                guard let mode = history else { return (try MCPSQLRunner.run(d, kind: c.kind, sql: sql, readOnly: verdict, limit: max), nil) }
                let started = Date()
                let o = try MCPChangeCapture.run(d, kind: c.kind, connectionID: c.id.uuidString, sql: sql, mode: mode)
                let shown = MCPSQLRunner.output(o.results, elapsed: Date().timeIntervalSince(started), readOnly: nil, kind: c.kind, limit: max)
                return (shown, o.captured.map { MCPChangeCapture.Kept(captured: $0, database: d.currentDatabase) })
            }
        }
        if let kept {
            let k = kept.captured
            let entry = ChangeEntry(connectionID: c.id.uuidString, connection: c.name, tag: c.tag.rawValue, kind: c.kind.rawValue,
                                    database: kept.database, schema: k.schema, table: k.table, op: k.op, rows: k.rows,
                                    source: ChangeEntry.mcpSource, statement: k.statement, affected: k.affected)
            await MainActor.run { ChangeHistoryStore.shared.record(entry) }
        }
        return out
    }

    private func mongoFind(_ a: [String: Any]) async throws -> Any {
        let c = try connection(a)
        guard c.kind == .mongo else { throw MCPToolError(message: "mongo_find is for MongoDB connections; use run_query for SQL.") }
        let coll = try string(a, "collection")
        let max = limit(a), database = optional(a, "database")
        func doc(_ key: String) throws -> BSONDocument? {
            guard let t = optional(a, key) else { return nil }
            do { return try MongoJSON.parseDocument(t) } catch { throw MCPToolError(message: "\(key): \(error.localizedDescription)") }
        }
        let filter = try doc("filter") ?? BSONDocument(), projection = try doc("projection"), sort = try doc("sort")
        return try await pool.with(c) { s in
            try await s.perform { () throws -> [String: Any] in
                guard case .mongo(let d) = s.backend else { throw MCPToolError(message: "Not a MongoDB connection") }
                let db = database ?? d.defaultDatabase
                let started = Date()
                let docs = try d.find(db: db, coll: coll, filter: filter, projection: projection, sort: sort, skip: 0, limit: max + 1)
                let shown = Array(docs.prefix(max))
                return ["database": db, "collection": coll, "documents": shown.map { MCPJSON.plain(.document($0)) },
                        "count": shown.count, "truncated": docs.count > max,
                        "elapsed_ms": (Date().timeIntervalSince(started) * 1000).rounded()] as [String: Any]
            }
        }
    }
}

// MARK: - SQL execution

/// Runs SQL for MCP on the session queue. Which databases get a server-side guarantee in read-only mode:
/// - PostgreSQL: `BEGIN READ ONLY` … `ROLLBACK` in the same message as the statement (so the driver's silent
///   reconnect cannot run it outside the transaction), with a 300 s statement timeout. Plain queries go through a
///   cursor, so only `limit + 1` rows leave the server.
/// - MySQL / MariaDB: `START TRANSACTION READ ONLY` … `ROLLBACK` in the same multi-statement packet, with
///   `sql_select_limit` capping the rows. MySQL still allows writes to TEMPORARY tables in a read-only transaction.
/// - SQLite and CSV: `PRAGMA query_only = 1` on the MCP session's own connection (CSV tables live in memory anyway).
/// - SQL Server: no read-only transaction exists; the statement runs inside `BEGIN TRANSACTION` that is always
///   rolled back, with `SET ROWCOUNT` capping the rows. Writes that a transaction does not cover (sequences,
///   identity values) are not undone; the parser is the main protection.
/// - BigQuery: parser only (no transactions or read-only mode for a query job).
enum MCPSQLRunner {
    static func dialect(_ k: DBKind) -> SQLDialect {
        switch k {
        case .postgres: return .postgres
        case .mysql, .mariadb: return .mysql
        case .sqlserver: return .sqlserver
        case .bigquery: return .bigquery
        default: return .sqlite
        }
    }

    /// What protects a read-only run besides the parser, as reported to the client.
    static func protection(_ k: DBKind) -> String {
        switch k {
        case .postgres, .mysql, .mariadb: return "read-only transaction"
        case .sqlite, .csv: return "PRAGMA query_only"
        case .sqlserver: return "transaction rolled back"
        default: return "statement check only"
        }
    }

    /// Switches to `database` (or back to the connection's own) when needed.
    static func use(_ d: SQLDriver, database: String?, config c: ConnectionConfig) throws {
        let target: String
        switch c.kind {
        case .sqlite, .csv: return
        case .bigquery: target = database ?? c.opt("bigquery.project")
        default: target = database ?? c.database
        }
        if !target.isEmpty && target != d.currentDatabase { try d.useDatabase(target) }
    }

    static func selectRedis(_ d: RedisDriver, database: String?, config c: ConnectionConfig) throws {
        let raw = (database ?? c.database).trimmingCharacters(in: .whitespaces)
        guard let n = raw.isEmpty ? 0 : Int(raw), n >= 0 else { throw MCPToolError(message: "Redis databases are numbers (0, 1, …).") }
        if d.currentDB != n { try d.select(n) }
    }

    /// `readOnly`: the verdict of `SQLReadOnly.check` when the run must not write; nil when writes are allowed.
    static func run(_ d: SQLDriver, kind: DBKind, sql: String, readOnly verdict: SQLReadOnly.Verdict?, limit: Int) throws -> [String: Any] {
        let started = Date()
        var results: [ResultSet]
        if let v = verdict {
            let stmt = v.statement
            switch kind {
            case .postgres:
                var text = "BEGIN READ ONLY;\nSET LOCAL statement_timeout = '300s';\n"
                if v.cursorable { text += "DECLARE niu_mcp NO SCROLL CURSOR FOR\n\(stmt)\n;\nFETCH FORWARD \(limit + 1) FROM niu_mcp;\n" }
                else { text += stmt + "\n;\n" }
                text += "ROLLBACK"
                do { results = try d.execute(text) } catch { _ = try? d.execute("ROLLBACK"); throw error }
                results = Array(results.dropFirst(2).dropLast())
            case .mysql, .mariadb:
                let text = "SET SESSION sql_select_limit = \(limit + 1);\nSTART TRANSACTION READ ONLY;\n\(stmt)\n;\nROLLBACK;\nSET SESSION sql_select_limit = DEFAULT"
                do { results = try d.execute(text) } catch {
                    _ = try? d.execute("ROLLBACK;\nSET SESSION sql_select_limit = DEFAULT")
                    throw error
                }
                results = Array(results.dropFirst(2).dropLast(2))
            case .sqlite, .csv:
                _ = try d.execute("PRAGMA query_only = 1")
                results = try d.execute(stmt)
            case .sqlserver:
                _ = try d.execute("SET ROWCOUNT \(limit + 1)")
                defer { _ = try? d.execute("IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;\nSET ROWCOUNT 0") }
                _ = try d.execute("BEGIN TRANSACTION")
                results = try d.execute(stmt)
            default:
                results = try d.execute(stmt)
            }
        } else {
            if kind == .sqlite || kind == .csv { _ = try d.execute("PRAGMA query_only = 0") }
            results = try d.execute(sql)
        }
        return output(results, elapsed: Date().timeIntervalSince(started), readOnly: verdict, kind: kind, limit: limit)
    }

    /// What the client gets: the last result with columns (else the last one), cut to `limit`.
    static func output(_ results: [ResultSet], elapsed: TimeInterval, readOnly verdict: SQLReadOnly.Verdict?, kind: DBKind, limit: Int) -> [String: Any] {
        let rs = results.last(where: { !$0.columns.isEmpty }) ?? results.last ?? ResultSet()
        var out = MCPJSON.result(rs, limit: limit)
        out["elapsed_ms"] = (elapsed * 1000).rounded()
        out["read_only"] = verdict != nil
        if verdict != nil { out["protection"] = protection(kind) }
        if verdict == nil && results.count > 1 { out["statements"] = results.count }
        return out
    }
}

// MARK: - JSON

enum MCPJSON {
    /// Columns, rows cut to `limit`, long cells cut to `MCPTools.maxCellChars`.
    static func result(_ rs: ResultSet, limit: Int) -> [String: Any] {
        var rows: [[Any]] = []
        var budget = MCPTools.maxResultChars
        var cutCells = 0
        var truncated = rs.rows.count > limit
        for row in rs.rows.prefix(limit) {
            var out: [Any] = []
            out.reserveCapacity(row.count)
            for cell in row {
                guard let v = cell else { out.append(NSNull()); continue }
                if v.count > MCPTools.maxCellChars {
                    cutCells += 1
                    out.append(String(v.prefix(MCPTools.maxCellChars)) + "… [\(v.count) characters, cut]")
                    budget -= MCPTools.maxCellChars
                } else {
                    out.append(v)
                    budget -= v.count
                }
            }
            if budget < 0 { truncated = true; break }
            rows.append(out)
        }
        var r: [String: Any] = ["columns": rs.columns.map { ["name": $0.name, "type": $0.typeName] },
                                "rows": rows, "row_count": rows.count, "truncated": truncated]
        if cutCells > 0 { r["cut_cells"] = cutCells }
        if let n = rs.affectedRows, rs.columns.isEmpty { r["affected_rows"] = n }
        if let m = rs.message, !m.isEmpty { r["message"] = m }
        return r
    }

    /// BSON as plain JSON: numbers, strings, booleans, objects and arrays as themselves; ObjectId as {"$oid"},
    /// dates as {"$date": ISO}; other types as their shell text.
    static func plain(_ v: BSON) -> Any {
        switch v {
        case .double(let d): return d.isFinite ? d : MongoJSON.format(v, pretty: false)
        case .string(let s): return s
        case .int32(let i): return Int(i)
        case .int64(let i): return i
        case .bool(let b): return b
        case .null, .undefined: return NSNull()
        case .objectId(let o): return ["$oid": o.hex]
        case .datetime(let ms): return ["$date": MongoJSON.isoString(ms: ms) ?? String(ms)]
        case .document(let d):
            var out: [String: Any] = [:]
            for (k, x) in d.elements { out[k] = plain(x) }
            return out
        case .array(let a): return a.map(plain)
        default: return MongoJSON.format(v, pretty: false)
        }
    }

    static func text(_ value: Any) -> String {
        guard JSONSerialization.isValidJSONObject(value),
              let d = try? JSONSerialization.data(withJSONObject: value, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return "\(value)" }
        return String(decoding: d, as: UTF8.self)
    }
}
