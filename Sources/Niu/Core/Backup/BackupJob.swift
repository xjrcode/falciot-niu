import Foundation

/// Which engine makes or reads the file.
enum BackupEngine: String, Sendable, CaseIterable {
    /// Niu's own, over its driver connection (works through SSH and TLS with nothing installed).
    case builtIn
    /// pg_dump, mysqldump, mongodump… when they are on this Mac.
    case tool
}

/// What can be backed up: PostgreSQL, MySQL, MariaDB, SQLite and MongoDB. The rest say why not.
enum BackupSupport {
    static func supported(_ kind: DBKind) -> Bool { [.postgres, .mysql, .mariadb, .sqlite, .mongo].contains(kind) }

    static func reason(_ kind: DBKind) -> String? {
        switch kind {
        case .postgres, .mysql, .mariadb, .sqlite, .mongo: return nil
        case .sqlserver: return L("Backups are not available for SQL Server.")
        case .bigquery: return L("Backups are not available for BigQuery.")
        case .csv: return L("A CSV connection is its files: copy them instead.")
        case .redis: return L("Backups are not available for Redis.")
        case .duckdb, .steampipe, .pawrly, .openapi, .odata, .graphql: return L("Read-only connection")
        case .businesscentral: return L("Backups are not available for Business Central.")
        }
    }

    /// Why Restore… is not offered for the connection's engine, or nil. A connection tagged Production is not refused:
    /// the sheet asks for an explicit confirmation that names it (`productionWarning`).
    static func restoreRefusal(_ c: ConnectionConfig) -> String? {
        reason(c.kind)
    }

    /// What the restore sheet says, and has accepted, before writing into a connection tagged Production; nil for
    /// other tags.
    static func productionWarning(_ c: ConnectionConfig, database: String) -> String? {
        guard c.tag == .production else { return nil }
        let name = c.name.isEmpty ? c.kind.title : c.name
        return String(format: L("%@ is tagged Production. Restoring writes into %@ on it."), name, database.isEmpty ? name : database)
    }

    /// File extension of a backup.
    static func fileExtension(kind: DBKind, engine: BackupEngine, gzip: Bool) -> String {
        let gz = gzip ? ".gz" : ""
        switch (kind, engine) {
        case (.sqlite, _): return "sqlite"
        case (.postgres, .tool): return "dump"
        case (.mongo, .builtIn): return "mongo.ndjson" + gz
        case (.mongo, .tool): return "archive" + gz
        default: return "sql" + gz
        }
    }

    /// pg_dump's custom format compresses itself; SQLite backups are database files.
    static func canCompress(kind: DBKind, engine: BackupEngine) -> Bool {
        !(kind == .sqlite || (kind == .postgres && engine == .tool))
    }

    /// What a backup keeps and leaves out, in one or two plain sentences (the sheet and MECHANICS.md say the same).
    static func fidelity(kind: DBKind, engine: BackupEngine) -> String {
        switch (kind, engine) {
        case (.postgres, .builtIn):
            return L("Plain SQL rebuilt from the catalogs: schemas, tables and their rows, sequences with their values, views, materialized views, indexes, constraints, functions, triggers, enum, domain and composite types, comments and extensions. It is not pg_dump: owners, privileges, row-level security, large objects, publications, event triggers, aggregates, operators, range types, rules, foreign tables and extended statistics are left out, and partitioned or inherited tables make it stop.")
        case (.mysql, .builtIn), (.mariadb, .builtIn):
            return L("Plain SQL: every table as SHOW CREATE TABLE gives it, its rows, views, functions, procedures, triggers and sequences, read in one consistent snapshot of the InnoDB tables. Events, accounts and privileges, DEFINER clauses and the history rows of system-versioned tables are left out.")
        case (.sqlite, _):
            return L("A copy of the database file made with VACUUM INTO: everything in it, as it was at one moment.")
        case (.mongo, .builtIn):
            return L("One file with every collection's documents (every BSON type kept), their options and indexes, and the views. Users and roles are left out, and each collection is read when its turn comes, not as one snapshot of the database.")
        case (.postgres, .tool):
            return L("pg_dump's custom format: everything pg_dump carries. Restore it with pg_restore (Restore… does).")
        case (.mysql, .tool), (.mariadb, .tool):
            return L("The dump of the tool with --single-transaction, routines, triggers and events, compressed by Niu if you ask.")
        case (.mongo, .tool):
            return L("mongodump's archive of the database, compressed by Niu if you ask. Restore it with mongorestore (Restore… does).")
        default:
            return reason(kind) ?? ""
        }
    }

    /// Why `engine` can't restore `file` into a `kind` connection, or nil.
    static func restoreIssue(kind: DBKind, file: BackupFileKind, engine: BackupEngine) -> String? {
        let dialectOK: Bool
        switch file {
        case .unknown: return L("Niu doesn't recognise this file as a backup.")
        case .sqliteFile: dialectOK = kind == .sqlite
        case .niuSQL(let d): dialectOK = (d == "postgres" && kind == .postgres) || (d == "mysql" && (kind == .mysql || kind == .mariadb)) || (d == "sqlite" && kind == .sqlite)
        case .pgCustom: dialectOK = kind == .postgres
        case .niuMongo, .mongoArchive: dialectOK = kind == .mongo
        case .foreignSQL: dialectOK = [.postgres, .mysql, .mariadb, .sqlite].contains(kind)
        }
        guard dialectOK else { return String(format: L("This file is not for a %@ connection."), kind.title) }
        switch engine {
        case .builtIn:
            if file == .pgCustom { return L("pg_dump archives are read by pg_restore only: choose Official tool.") }
            if file == .mongoArchive { return L("mongodump archives are read by mongorestore only: choose Official tool.") }
            return nil
        case .tool:
            if kind == .sqlite { return L("SQLite needs no tool: the built-in engine copies the file.") }
            if case .niuSQL = file { return L("Niu's own files are restored by the built-in engine, which runs their DROP section only when asked.") }
            if file == .niuMongo { return L("Niu's own MongoDB files are restored by the built-in engine.") }
            return nil
        }
    }

    /// What happens when a statement fails half way, for the restore sheet.
    static func restoreAtomicity(kind: DBKind, file: BackupFileKind, engine: BackupEngine) -> String {
        switch (engine, kind) {
        case (.builtIn, .sqlite) where file == .sqliteFile:
            return L("The database file of this connection is replaced by the backup as a whole, in one step.")
        case (.builtIn, .postgres), (.builtIn, .sqlite):
            return L("It runs in one transaction: if a statement fails, the database is left as it was.")
        case (.builtIn, .mysql), (.builtIn, .mariadb), (.tool, .mysql), (.tool, .mariadb):
            return L("MySQL and MariaDB commit every CREATE, ALTER and DROP at once: if a statement fails, what ran before it stays.")
        case (.builtIn, .mongo):
            return L("MongoDB has no transaction here: if the restore stops half way, the collections restored so far stay.")
        case (.tool, .postgres):
            return L("It runs in one transaction (--single-transaction) and stops at the first error: then nothing is changed.")
        case (.tool, .mongo):
            return L("mongorestore has no transaction: what it restored before an error stays.")
        default:
            return ""
        }
    }
}

struct BackupRequest: Sendable {
    var config: ConnectionConfig
    var database: String
    var engine: BackupEngine
    var tool: DumpTools.Found?
    var gzip: Bool
    var target: URL
}

struct RestoreRequest: Sendable {
    var config: ConnectionConfig
    var database: String
    /// Create `database` first (it does not exist yet).
    var createDatabase = false
    var file: URL
    var fileKind: BackupFileKind
    var engine: BackupEngine
    var tool: DumpTools.Found?
    var dropExisting = false
    /// The person read the list of psql commands of the file (`JobResult.clientCommands`) and chose to run them.
    var allowClientCommands = false
}

/// How a backup or restore ended and what it did, for the sheet's final report.
struct JobResult: Sendable {
    var ending: MongoTransfer.Ending = .finished
    var report = DumpReport()
    var fileBytes: Int64 = 0
    var seconds: TimeInterval = 0
    var statements = 0
    var errorLine: Int?
    var rolledBack = false
    var transactional = false
    var skippedDrops = 0
    var documents = 0
    var failedDocuments = 0
    var firstFailure: String?
    var toolLines: [String] = []
    /// psql commands of the file that act on this Mac: nothing was done, the sheet asks first.
    var clientCommands: [PsqlScan.Finding] = []
}

/// Runs backups and restores with a session of their own (never the window's: a long transaction there would hold
/// the tabs' statements, and theirs would land inside it). Sessions share the connection's query log.
enum BackupJob {
    static func source(_ r: BackupRequest) -> [String: String] {
        let f = ISO8601DateFormatter()
        return ["connection": r.config.name, "database": r.database, "created": f.string(from: Date()), "kind": r.config.kind.rawValue]
    }

    /// Opens a session on `config`, in `database`.
    @concurrent static func open(_ config: ConnectionConfig, database: String) async throws -> DBSession {
        var c = config
        if !database.isEmpty && c.kind != .mongo && c.kind != .sqlite { c.database = database }
        let s = DBSession(config: c, origin: .app)
        do {
            try await s.connect()
            if let d = s.sql, !database.isEmpty, c.kind != .sqlite, d.currentDatabase != database {
                try await s.perform { try d.useDatabase(database) }
            }
        } catch {
            s.close()
            throw error
        }
        return s
    }

    /// `target`, refused where a tool would go round the tunnel: a MongoDB connection string through SSH (its hosts,
    /// or its SRV name, would be used by the tool directly; only the built-in engine goes through the SSH server).
    static func toolTarget(_ s: DBSession, database: String) throws -> DumpTools.Target {
        if s.config.kind == .mongo, s.tunnelLocalPort != nil, !s.config.opt("mongo.uri").isEmpty {
            throw DBError(L("Through SSH, the official MongoDB tools can't use a connection string: use the built-in engine, or host and port."))
        }
        return target(s, database: database)
    }

    /// Where a tool connects: the tunnel's local port when the session has one.
    static func target(_ s: DBSession, database: String) -> DumpTools.Target {
        let c = s.config
        var host = c.host.isEmpty ? "127.0.0.1" : c.host
        var port = c.port == 0 ? c.kind.defaultPort : c.port
        if let local = s.tunnelLocalPort { host = "127.0.0.1"; port = local }
        return DumpTools.Target(kind: c.kind, host: host, port: port, user: c.user.isEmpty ? (c.kind == .postgres ? "postgres" : c.kind == .mongo ? "" : "root") : c.user,
                                password: c.password, database: database, tls: c.useTLS,
                                tlsInsecure: c.tlsSkipVerify || c.opt("mongo.tlsInsecure") == "true",
                                tlsHost: c.host.isEmpty ? "127.0.0.1" : c.host, tunnelled: s.tunnelLocalPort != nil,
                                caFile: c.kind == .mongo ? c.opt("mongo.tlsCAFile") : "",
                                mongoURI: c.opt("mongo.uri"), authSource: c.opt("mongo.authSource"))
    }

    // MARK: backup

    @concurrent static func backup(_ r: BackupRequest, counters: BackupCounters) async -> JobResult {
        let started = Date()
        var result = JobResult()
        var session: DBSession?
        var sink: BackupSink?
        do {
            counters.update { $0.phase = L("Connecting…") }
            let s = try await open(r.config, database: r.database)
            session = s
            let src = source(r)
            switch r.engine {
            case .builtIn:
                switch s.backend {
                case .sql(let d):
                    if let lite = d as? SQLiteDriver {
                        let target = r.target
                        result.report = try await s.perform { try SQLiteBackup.backup(driver: lite, to: target, counters: counters) }
                    } else {
                        let out = try BackupSink(target: r.target, gzip: r.gzip)
                        sink = out
                        let report = try await s.perform { () throws -> DumpReport in
                            let begun = Date()
                            let rep: DumpReport
                            if let pg = d as? PostgresDriver {
                                rep = try PostgresDump(driver: pg, sink: out, counters: counters, source: src).run()
                            } else if let my = d as? MySQLDriver {
                                rep = try MySQLDump(driver: my, sink: out, counters: counters, source: src).run()
                            } else {
                                throw DBError(BackupSupport.reason(r.config.kind) ?? "")
                            }
                            try out.finish()
                            d.tap.note("-- Niu backup: \(rep.tables) tables, \(rep.rows) rows, \(rep.views) views, \(rep.functions) functions, \(rep.triggers) triggers → \(r.target.lastPathComponent)",
                                       database: d.currentDatabase, started: begun, rows: Int(clamping: rep.rows))
                            return rep
                        }
                        result.report = report
                    }
                case .mongo(let m):
                    let out = try BackupSink(target: r.target, gzip: r.gzip)
                    sink = out
                    let db = r.database
                    result.report = try await s.perform { () throws -> DumpReport in
                        let rep = try MongoBackup.dump(driver: m, db: db, sink: out, counters: counters, source: src)
                        try out.finish()
                        return rep
                    }
                case .redis:
                    throw DBError(BackupSupport.reason(.redis) ?? "")
                case .api:
                    throw DBError(BackupSupport.reason(.businesscentral) ?? "")
                }
            case .tool:
                guard let tool = r.tool else { throw DBError(L("No tool was chosen.")) }
                let inv = try DumpTools.backup(tool, toolTarget(s, database: r.database))
                let out = try BackupSink(target: r.target, gzip: r.gzip)
                sink = out
                counters.update { $0.phase = String(format: L("Running %@…"), tool.tool.rawValue) }
                let begun = Date()
                // The tool runs to its end: waited for on a thread of its own, not on the concurrency pool.
                let run = try await onBlockingThread { () throws -> ToolRunner.Result in
                    defer { DumpTools.cleanUp(inv) }
                    return try ToolRunner.run(inv, output: out, input: nil, counters: counters)
                }
                result.toolLines = run.lastLines
                let summary = "-- Niu backup with \(tool.tool.rawValue) → \(r.target.lastPathComponent): exit \(run.status)"
                if run.cancelled { throw BackupCancelled() }
                if run.status != 0 {
                    let msg = run.lastLines.suffix(6).joined(separator: "\n")
                    try? await s.perform { s.sqlTap?.note(summary, database: r.database, started: begun, error: msg) }
                    throw DBError(String(format: L("%@ failed (exit %d):\n%@"), tool.tool.rawValue, run.status, msg))
                }
                try out.finish()
                try? await s.perform { s.sqlTap?.note(summary, database: r.database, started: begun) }
            }
            result.fileBytes = ((try? FileManager.default.attributesOfItem(atPath: r.target.path))?[.size] as? NSNumber)?.int64Value ?? 0
        } catch {
            sink?.abandon()
            result.ending = error is BackupCancelled || counters.isCancelled ? .cancelled : .failed(error.localizedDescription)
        }
        session?.close()
        result.seconds = Date().timeIntervalSince(started)
        return result
    }

    // MARK: restore

    @concurrent static func restore(_ r: RestoreRequest, counters: BackupCounters) async -> JobResult {
        let started = Date()
        var result = JobResult()
        var session: DBSession?
        do {
            // psql runs the backslash commands of the file on this Mac: read it first, before anything is done.
            var restrictLines: [Int]?
            if r.engine == .tool, r.tool?.tool == .psql, !r.allowClientCommands {
                counters.update { $0.phase = L("Checking the file for psql commands…") }
                let file = r.file
                let scan = try await onBlockingThread { try PsqlScan.scan(file, check: counters.check) }
                if !scan.findings.isEmpty {
                    result.clientCommands = scan.findings
                    result.ending = .cancelled
                    result.seconds = Date().timeIntervalSince(started)
                    return result
                }
                // Restricted psql refuses every command, harmless ones too: only for files with none of their own.
                if !scan.otherCommands { restrictLines = scan.restrictLines }
            }
            counters.update { $0.phase = L("Connecting…") }
            if r.createDatabase && r.config.kind != .mongo && r.config.kind != .sqlite {
                let admin = try await open(r.config, database: "")
                defer { admin.close() }
                guard let d = admin.sql else { throw DBError("No SQL driver") }
                let name = r.database
                try await admin.perform(origin: .user) { _ = try d.execute("CREATE DATABASE \(d.dialect.quoteIdent(name))") }
            }
            let s = try await open(r.config, database: r.database)
            session = s
            let file = r.file
            switch r.engine {
            case .builtIn:
                switch s.backend {
                case .sql(let d):
                    if let lite = d as? SQLiteDriver, r.fileKind == .sqliteFile {
                        let o = try await s.perform { SQLiteBackup.restore(driver: lite, from: file, counters: counters) }
                        if o.cancelled { result.ending = .cancelled } else if let e = o.error { result.ending = .failed(e) }
                    } else {
                        let kind = r.config.kind, opts = SQLRestore.Options(dropExisting: r.dropExisting)
                        let o = try await s.perform { SQLRestore.run(driver: d, kind: kind, url: file, options: opts, counters: counters) }
                        result.statements = o.statements
                        result.errorLine = o.errorLine
                        result.rolledBack = o.rolledBack
                        result.transactional = o.transactional
                        result.skippedDrops = o.skippedDrops
                        if o.cancelled { result.ending = .cancelled } else if let e = o.error { result.ending = .failed(e) }
                    }
                case .mongo(let m):
                    let db = r.database, drop = r.dropExisting
                    let o = try await s.perform { MongoBackup.restore(driver: m, db: db, url: file, dropExisting: drop, counters: counters) }
                    result.documents = o.documents
                    result.failedDocuments = o.failedDocuments
                    result.firstFailure = o.firstFailure
                    result.errorLine = o.errorLine
                    result.report.collections = o.collections
                    result.report.views = o.views
                    result.report.indexes = o.indexes
                    if o.cancelled { result.ending = .cancelled } else if let e = o.error { result.ending = .failed(e) }
                case .redis:
                    throw DBError(BackupSupport.reason(.redis) ?? "")
                case .api:
                    throw DBError(BackupSupport.reason(.businesscentral) ?? "")
                }
            case .tool:
                guard let tool = r.tool else { throw DBError(L("No tool was chosen.")) }
                let sourceDB = r.fileKind == .mongoArchive ? archiveDatabase(file) : nil
                var inv = try DumpTools.restore(tool, toolTarget(s, database: r.database), dropExisting: r.dropExisting, sourceDatabase: sourceDB)
                // A file read and found clean runs restricted when this psql can: psql refuses any command the reading
                // missed. One the person chose to run with its commands runs as it is.
                if let lines = restrictLines, DumpTools.psqlRestricts(tool) { inv.inputFilter = DumpTools.restrictedInput(dropping: lines) }
                let invocation = inv
                counters.update { $0.phase = String(format: L("Running %@…"), tool.tool.rawValue) }
                let begun = Date()
                let run = try await onBlockingThread { () throws -> ToolRunner.Result in
                    defer { DumpTools.cleanUp(invocation) }
                    return try ToolRunner.run(invocation, output: nil, input: file, counters: counters)
                }
                result.toolLines = run.lastLines
                let summary = "-- Niu restore with \(tool.tool.rawValue) from \(file.lastPathComponent): exit \(run.status)"
                if run.cancelled { result.ending = .cancelled }
                else if run.status != 0 {
                    let msg = run.lastLines.suffix(6).joined(separator: "\n")
                    result.ending = .failed(String(format: L("%@ failed (exit %d):\n%@"), tool.tool.rawValue, run.status, msg))
                }
                let failed: String? = { if case .failed(let m) = result.ending { return m }; return nil }()
                try? await s.perform { s.sqlTap?.note(summary, database: r.database, started: begun, error: failed) }
            }
        } catch {
            result.ending = error is BackupCancelled || counters.isCancelled ? .cancelled : .failed(error.localizedDescription)
        }
        session?.close()
        result.seconds = Date().timeIntervalSince(started)
        return result
    }

    /// The database a mongodump archive holds (from its first collection header), so it can be restored under
    /// another name.
    static func archiveDatabase(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard var bytes = try? h.read(upToCount: 1 << 20).map({ [UInt8]($0) }), bytes.count > 8 else { return nil }
        if bytes[0] == 0x1f && bytes[1] == 0x8b, let p = BackupSource.peek(url, count: 1 << 20) { bytes = p.bytes }
        guard bytes.starts(with: [0x6d, 0xe2, 0x99, 0x81]) else { return nil }
        var i = 4
        while i + 4 <= bytes.count {
            let len = Int(bytes[i]) | Int(bytes[i + 1]) << 8 | Int(bytes[i + 2]) << 16 | Int(bytes[i + 3]) << 24
            guard len >= 5, i + len <= bytes.count else { return nil }
            if let doc = try? BSONDocument.decode(Array(bytes[i..<(i + len)])), let db = doc["db"]?.stringValue, !db.isEmpty { return db }
            i += len
        }
        return nil
    }
}

extension DBSession {
    /// The driver's log hook, for the summary entries of backups and restores. Only on the session queue.
    var sqlTap: QueryTap? {
        switch backend {
        case .sql(let d): return d.tap
        case .mongo(let d): return d.tap
        case .redis(let d): return d.tap
        case .api(let d): return d.tap
        }
    }
}
