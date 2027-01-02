import Foundation
import SQLite3

private let TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A closure handed to the store's queue (as `DBSession.perform` does with its own).
private struct StoreJob<T>: @unchecked Sendable {
    let run: () throws -> sending T
}

/// The local database of a Global SQL tab: one table per block that ran on an open database, where the final
/// statement runs. In memory; past `spillBytes` it is copied to a file (SQLite's backup API) and goes on there. The
/// file is owner-only, in a folder of its own in the temporary folder, removed when the tab closes; files left by a
/// Niu that ended without closing them are removed by the next one.
///
/// Every call runs on its own serial queue, one at a time; `interrupt()` may be called from anywhere.
final class GlobalSQLStore: @unchecked Sendable {   // @unchecked: `driver` and `file` are touched only on `queue`
    private let queue = DispatchQueue(label: "niu.globalsql.store", qos: .userInitiated)
    private var driver: SQLiteDriver
    /// The file it moved to, nil while in memory.
    private var file: URL?
    /// The open connection's handle, readable from any thread for `interrupt()`.
    private let handle = LockedValue<OpaquePointer?>(nil)

    nonisolated static let spillBytes: Int64 = 256 << 20
    /// Past this size the database moves to a file (`spillBytes`; the self-test sets a small one).
    private let spillLimit: Int64

    init(spillBytes: Int64 = GlobalSQLStore.spillBytes) throws {
        spillLimit = spillBytes
        driver = SQLiteDriver(path: ":memory:")
        try driver.connect()
        GlobalSQLCollation.add(to: driver.db)
        handle.set(driver.db)
    }

    deinit { driver.close(); if let f = file { try? FileManager.default.removeItem(at: f) } }

    /// Runs `body` on the store's queue.
    func perform<T>(_ body: sending @escaping (SQLiteDriver) throws -> sending T) async throws -> sending T {
        let job = StoreJob(run: { [self] in try body(self.driver) })
        return try await withCheckedThrowingContinuation { cont in
            queue.async { do { cont.resume(returning: try job.run()) } catch { cont.resume(throwing: error) } }
        }
    }

    /// `body` on the store's queue, waiting for it (the self-test).
    func runNow<T>(_ body: (SQLiteDriver) throws -> T) rethrows -> T {
        try queue.sync { try body(driver) }
    }

    /// Where the database lives now: nil while in memory (the self-test).
    var fileURL: URL? { queue.sync { file } }

    /// Stops the statement running on the local database (the final one), from any thread.
    func interrupt() { if let d = handle.get() { sqlite3_interrupt(d) } }

    var isOnDisk: Bool { queue.sync { file != nil } }

    /// Closes the database and removes its file.
    func close() {
        queue.async { [self] in
            driver.close()
            handle.set(nil)
            if let f = file { try? FileManager.default.removeItem(at: f) }
            file = nil
        }
    }

    // MARK: on the queue

    /// Replaces table `name` with one of `columns` (STRICT: see `GlobalSQLValues`) and fills it with `rows`, in
    /// batches of 1,000 rows per transaction. Moves to a file when the database grows past `spillBytes`.
    static func load(_ d: SQLiteDriver, table name: String, columns: [(name: String, type: SQLTypeClass)],
                     rows: [[Cell]], cancelled: () -> Bool) throws {
        let q = { (s: String) in d.dialect.quoteIdent(s) }
        _ = try d.send("DROP TABLE IF EXISTS \(q(name))")
        let defs = columns.map { "\(q($0.name)) \(GlobalSQLValues.declared($0.type))" }.joined(separator: ", ")
        _ = try d.send("CREATE TABLE \(q(name)) (\(defs)) STRICT")
        guard !rows.isEmpty, let db = d.db else { return }
        let sql = "INSERT INTO \(q(name)) VALUES (" + Array(repeating: "?", count: columns.count).joined(separator: ", ") + ")"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let st = stmt else { throw DBError(String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(st) }
        func check(_ rc: Int32) throws { if rc != SQLITE_OK && rc != SQLITE_DONE { throw DBError(String(cString: sqlite3_errmsg(db))) } }
        var i = 0
        while i < rows.count {
            if cancelled() { throw CancellationError() }
            let end = min(rows.count, i + 1000)
            try check(sqlite3_exec(db, "BEGIN", nil, nil, nil))
            do {
                for r in rows[i..<end] {
                    try check(sqlite3_reset(st))
                    for c in 0..<columns.count {
                        let idx = Int32(c + 1)
                        switch GlobalSQLValues.local(c < r.count ? r[c] : nil, columns[c].type) {
                        case .null: try check(sqlite3_bind_null(st, idx))
                        case .integer(let n): try check(sqlite3_bind_int64(st, idx, n))
                        case .real(let x): try check(sqlite3_bind_double(st, idx, x))
                        case .text(let t): try check(sqlite3_bind_text64(st, idx, t, UInt64(t.utf8.count), TRANSIENT, UInt8(SQLITE_UTF8)))
                        }
                    }
                    try check(sqlite3_step(st))
                }
                try check(sqlite3_exec(db, "COMMIT", nil, nil, nil))
            } catch {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                throw error
            }
            i = end
        }
    }

    /// After a load: moves to a file when the database is past `spillBytes`. Runs on the queue.
    func spillIfLarge() throws {
        guard file == nil, let db = driver.db else { return }
        var bytes: Int64 = 0
        let r = try driver.send("SELECT page_count * page_size FROM pragma_page_count(), pragma_page_size()")
        if let v = r.last?.rows.first?.first ?? nil { bytes = Int64(v) ?? 0 }
        guard bytes > spillLimit else { return }
        let dir = try Self.folder()
        let url = dir.appendingPathComponent("\(getpid())-\(UUID().uuidString).sqlite")
        var dest: OpaquePointer?
        guard sqlite3_open_v2(url.path, &dest, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) == SQLITE_OK, let to = dest else {
            sqlite3_close_v2(dest)
            throw DBError(L("The Global SQL data could not be moved to disk."))
        }
        chmod(url.path, 0o600)
        let backup = sqlite3_backup_init(to, "main", db, "main")
        let rc = backup.map { b -> Int32 in let s = sqlite3_backup_step(b, -1); sqlite3_backup_finish(b); return s } ?? SQLITE_ERROR
        sqlite3_close_v2(to)
        guard rc == SQLITE_DONE else {
            try? FileManager.default.removeItem(at: url)
            throw DBError(L("The Global SQL data could not be moved to disk."))
        }
        let next = SQLiteDriver(path: url.path)
        try next.connect()
        GlobalSQLCollation.add(to: next.db)
        driver.close()
        driver = next
        file = url
        handle.set(next.db)
    }

    /// The owner-only folder the files go in; removes the files of Niu processes that are gone.
    static func folder() throws -> URL {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("niu-global-sql", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        removeLeftovers(in: dir)
        return dir
    }

    static func removeLeftovers(in dir: URL) {
        let fm = FileManager.default
        for f in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            guard let pid = Int32(f.lastPathComponent.split(separator: "-").first ?? "") else { continue }
            if pid != getpid(), kill(pid, 0) != 0 { try? fm.removeItem(at: f) }
        }
    }
}

// MARK: - Sources

/// An open database a block can name, as the window has it.
struct GlobalSQLSource {
    var alias: String
    var connectionName: String
    var database: String
    var kind: DBKind
    var tag: EnvTag
    /// The open database's own session: the run opens one beside it (same settings, same SSH tunnel).
    var session: DBSession
    var catalog: SchemaCatalog
    /// The open schema: an API connection's company (Business Central), which its blocks read.
    var schema: String? = nil
    /// Asks the open database for the columns of the tables a block names (`DatabaseSpace.fillColumns`).
    var needColumns: (@MainActor @Sendable (String) -> Void)? = nil
    /// A MongoDB database's collections, as its sidebar lists them.
    var collections: [String] = []

    /// A GraphQL connection's schema, when it has been read (its blocks' completion).
    var graphQLSchema: GraphQLAPI.Schema? {
        if case .api(let d) = session.backend { return d.graph?.loadedSchema }
        return nil
    }

    var rules: GlobalSQLParser.Rules {
        kind == .mongo ? .mongo : kind == .graphql ? .graphql : .sql(Self.dialect(kind))
    }

    static func dialect(_ k: DBKind) -> SQLDialect {
        switch k {
        case .postgres, .steampipe, .duckdb, .pawrly: return .postgres
        case .mysql, .mariadb: return .mysql
        case .sqlserver: return .sqlserver
        case .bigquery: return .bigquery
        default: return .sqlite
        }
    }

    /// Its colour is kept under this: the connection and its database, whatever alias it has now.
    var colourKey: String { session.config.id.uuidString + "/" + database }

    /// "MySQL · Shop" (and the database when it says more).
    var label: String {
        let db = database.isEmpty || database == connectionName ? "" : " / " + database
        return kind.title + " · " + connectionName + db
    }
}

/// What one block read: its columns (with their type class) and rows.
struct GlobalSQLRead: Sendable {
    var columns: [(name: String, type: SQLTypeClass)]
    var rows: [[Cell]]
    /// The size of the values read (UTF-8 bytes), shown beside the block.
    var bytes: Int
    /// Nothing was returned, not even the columns' names (MongoDB, GraphQL): `columns` are the ones it asks for.
    var guessed = false

    init(columns: [(name: String, type: SQLTypeClass)], rows: [[Cell]]) {
        self.columns = columns
        self.rows = rows
        var n = 0
        for row in rows { for c in row { n += c?.utf8.count ?? 0 } }
        bytes = n
    }
}

/// Reads one block on its database, read-only, on a session of its own (closed afterwards). SQL is checked by
/// `SQLReadOnly` first and then runs inside the engine's read-only guard (the same as the MCP server's): PostgreSQL
/// `BEGIN READ ONLY`, MySQL/MariaDB `START TRANSACTION READ ONLY` with `sql_select_limit`, SQLite and CSV
/// `PRAGMA query_only`, SQL Server a transaction that is always rolled back with `SET ROWCOUNT`. MongoDB: only find,
/// findOne, aggregate (without $out or $merge), countDocuments and distinct, and the documents must be flat.
enum GlobalSQLReader {
    struct LimitExceeded: Error, LocalizedError {
        var limit: Int
        var errorDescription: String? {
            String(format: L("It returned more than %@ rows: filter it in its query, or raise the row limit."), limit.formatted())
        }
    }

    /// What to say of a collection that is not among the database's; nil when it is there, or none is known.
    static func missing(_ name: String, in db: String, among names: [String]) -> String? {
        guard !names.isEmpty, !names.contains(name) else { return nil }
        var s = String(format: L("The database %@ has no collection %@."), db, name)
        if let near = MongoShell.closest(name, among: names) { s += " " + String(format: L("Did you mean %@?"), "db." + MongoShell.written(near)) }
        else { s += " " + String(format: L("It has: %@"), names.prefix(12).joined(separator: ", ") + (names.count > 12 ? "…" : "")) }
        return s
    }

    /// `uses`: the other blocks' values its body names, written in their place (`GlobalSQLLinks`).
    static func read(_ body: String, uses: [GlobalSQLLinks.Use] = [], on source: GlobalSQLSource, limit: Int,
                     cancelled: @escaping @Sendable () -> Bool) async throws -> GlobalSQLRead {
        // OData values are written by the driver, which knows the table's columns.
        let style = GlobalSQLListStyle(source.kind)
        let sent = try style.map { $0 == .odata ? body : try GlobalSQLLinks.sent(body, uses, style: $0) } ?? body
        let session = DBSession(config: source.session.config, origin: .user, sharing: source.session)
        defer { session.close() }
        try await session.connect()
        let kind = source.kind, database = source.database
        if kind == .mongo {
            return try await session.perform(origin: .user) { () throws -> GlobalSQLRead in
                guard case .mongo(let d) = session.backend else { throw DBError("Not a MongoDB connection") }
                var db = database.isEmpty ? d.defaultDatabase : database
                let r = try MongoShell.run(sent, driver: d, db: &db, defaultLimit: limit + 1, readOnly: true)
                let read = try flat(r, limit: limit)
                // MongoDB answers a collection that does not exist as an empty one: a wrong name would read as "nothing
                // matches". Asked only when nothing came; a server that does not list its collections changes nothing.
                if read.rows.isEmpty, case .collection(let other, let name, _, _)? = try? MongoShell.parse(sent, readOnly: true),
                   let names = try? d.listCollections(db: other ?? db).map(\.name), let why = missing(name, in: other ?? db, among: names) {
                    throw DBError(why)
                }
                return read
            }
        }
        if kind.isAPI {
            // `GET <table>?<options>` in the open family and company, every page up to the row limit.
            let company = source.schema
            return try await session.perform(origin: .user) { () throws -> GlobalSQLRead in
                guard case .api(let d) = session.backend else { throw DBError("Not an API connection") }
                let (cols, rows) = try d.block(sent, uses: style == .odata ? uses : [], database: database, company: try d.company(named: company),
                                               maxRows: limit, cancelled: cancelled)
                if rows.count > limit { throw LimitExceeded(limit: limit) }
                // An empty GraphQL list names no columns: the caller gives the ones its query asks for.
                guard !cols.isEmpty || kind == .graphql else { throw DBError(L("It returned no columns: a block must return rows (a SELECT).")) }
                return GlobalSQLRead(columns: cols.map { ($0.name, BusinessCentralDriver.typeClass($0.typeName)) }, rows: rows)
            }
        }
        guard kind.isSQL else { throw DBError(String(format: L("%@ cannot be read by Global SQL yet."), kind.title)) }
        let dialect = GlobalSQLSource.dialect(kind)
        // The text that is sent is the one checked, its values included.
        let verdict = SQLReadOnly.check(sent, dialect: dialect, maxLength: uses.isEmpty ? SQLReadOnly.maxLength : style?.maxBytes ?? SQLReadOnly.maxLength)
        guard verdict.readOnly else {
            throw DBError(String(format: L("Only statements that read can run here: %@"), verdict.reason))
        }
        let stmt = verdict.statement
        return try await session.perform(origin: .user) { () throws -> GlobalSQLRead in
            guard case .sql(let d) = session.backend else { throw DBError("Not a SQL connection") }
            var rows: [[Cell]] = []
            func stream() throws -> [ColumnInfo] {
                try d.stream(stmt, batch: 1000) { batch in
                    if cancelled() { throw CancellationError() }
                    rows.append(contentsOf: batch)
                    if rows.count > limit { throw LimitExceeded(limit: limit) }
                }
            }
            let cols: [ColumnInfo]
            switch kind {
            case .postgres, .steampipe:
                _ = try d.execute("BEGIN READ ONLY")
                do { cols = try stream() } catch { _ = try? d.execute("ROLLBACK"); throw error }
                _ = try? d.execute("ROLLBACK")
            case .mysql, .mariadb:
                _ = try d.execute("SET SESSION sql_select_limit = \(limit + 1);\nSTART TRANSACTION READ ONLY")
                do { cols = try stream() } catch { _ = try? d.execute("ROLLBACK"); throw error }
                _ = try? d.execute("ROLLBACK")
            case .sqlite, .csv:
                _ = try d.execute("PRAGMA query_only = 1")
                cols = try stream()
            case .sqlserver:
                _ = try d.execute("SET ROWCOUNT \(limit + 1)")
                _ = try d.execute("BEGIN TRANSACTION")
                defer { _ = try? d.execute("IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION") }
                cols = try stream()
            default:
                cols = try stream()
            }
            guard !cols.isEmpty else { throw DBError(L("It returned no columns: a block must return rows (a SELECT).")) }
            if rows.count > limit { throw LimitExceeded(limit: limit) }
            // SQLite gives no type for a computed column (a total, a count): its values say whether it holds numbers.
            return GlobalSQLRead(columns: cols.map { ($0.name, $0.holdsNumbers ? .decimal : SQLTypeClass.of($0.typeName, dialect: dialect)) }, rows: rows)
        }
    }

    /// MongoDB documents as rows: one column per top-level field, in the order first met. A field holding a document
    /// or an array is refused: the block must return flat documents (a `$project` makes them so).
    static func flat(_ r: MongoShellResult, limit: Int) throws -> GlobalSQLRead {
        let docs: [BSONDocument]
        switch r {
        case .documents(let d): docs = d
        case .value(.document(let d)): docs = [d]
        case .value(let v): docs = [BSONDocument([("value", v)])]
        case .message(let m): throw DBError(m)
        }
        if docs.count > limit { throw LimitExceeded(limit: limit) }
        var names: [String] = []
        var index: [String: Int] = [:]
        var types: [SQLTypeClass?] = []
        for d in docs {
            for (k, v) in d.elements where index[k] == nil {
                index[k] = names.count; names.append(k); types.append(nil)
                _ = v
            }
        }
        var rows: [[Cell]] = []
        rows.reserveCapacity(docs.count)
        for d in docs {
            var row = [Cell](repeating: nil, count: names.count)
            for (k, v) in d.elements {
                guard let i = index[k] else { continue }
                switch v {
                case .document(let inner) where !inner.isEmpty:
                    throw DBError(String(format: L("The field %@ holds a document: a MongoDB block must return flat documents (use $project to pick its fields)."), k))
                case .array:
                    throw DBError(String(format: L("The field %@ holds an array: a MongoDB block must return flat documents (use $project or $unwind)."), k))
                case .null, .undefined: continue
                default: break
                }
                if types[i] == nil { types[i] = typeClass(v) }
                row[i] = MongoCSV.cellText(v)
            }
            rows.append(row)
        }
        return GlobalSQLRead(columns: zip(names, types).map { ($0, $1 ?? .text) }, rows: rows)
    }

    static func typeClass(_ v: BSON) -> SQLTypeClass {
        switch v {
        case .int32, .int64: return .integer
        case .double: return .float
        case .decimal128: return .decimal
        case .bool: return .boolean
        case .datetime: return .timestamp
        default: return .text
        }
    }
}
