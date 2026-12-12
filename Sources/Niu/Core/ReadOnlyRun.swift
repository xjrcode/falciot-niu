import Foundation

/// `--perf-probe`: a run on the person's own profile that must change nothing, neither in the profile (settings,
/// connections, secrets, key, history, saved queries, column widths, window position) nor in the databases it opens.
///
/// Read-only by construction, in two locks:
/// - every place the app writes to its folder asks `blocksWrite` first and, in a probe run, skips the write; what was
///   skipped is counted by kind and printed at the end (`probe: writes blocked …`), so a run that tried to write says
///   so even though nothing was written;
/// - every statement or command the drivers send goes through `allows…` first: SQL only when `SQLReadOnly` passes it
///   (or it only sets the session up: SET, USE), MongoDB and Redis commands only from a list that reads, BigQuery query
///   jobs only up to `bigQueryJobs` (each is billed). A refused one throws, is counted, and its first word is printed.
///
/// The probe itself (`PerfProbe`) only connects, lists objects, opens a table or collection the way a sidebar click
/// does, scrolls and switches views.
enum ReadOnlyRun {
    nonisolated static let active = CommandLine.arguments.contains("--perf-probe")

    private static let counts = LockedValue<[String: Int]>([:])
    private static let refusedBox = LockedValue<[String: Int]>([:])

    /// True (and counted) when this run may not write `what`: the caller skips the write.
    static func blocksWrite(_ what: String) -> Bool {
        guard active else { return false }
        counts.update { $0[what, default: 0] += 1 }
        return true
    }

    /// Writes skipped so far, by kind.
    static var blocked: [String: Int] { counts.get() }
    /// Statements and commands refused so far, by engine and first word.
    static var refused: [String: Int] { refusedBox.get() }

    private static func refuse(_ engine: String, _ word: String) -> DBError {
        refusedBox.update { $0["\(engine) \(word)", default: 0] += 1 }
        return DBError("A read-only probe run does not send \(word).")
    }

    /// SQL: what `SQLReadOnly` lets through, or a statement that only sets the session up.
    static func check(sql: String, dialect: SQLDialect) throws {
        guard active else { return }
        if let w = refusal(sql: sql, dialect: dialect) { throw refuse("sql", w) }
    }

    /// The word a probe run refuses `sql` for (its first), nil when it may be sent. Pure: the self-test checks it.
    static func refusal(sql: String, dialect: SQLDialect) -> String? {
        let lead = sql.trimmingCharacters(in: .whitespacesAndNewlines).prefix { $0.isLetter }.uppercased()
        if ["SET", "USE"].contains(lead) { return nil }
        if SQLReadOnly.check(sql, dialect: dialect).readOnly { return nil }
        return lead.isEmpty ? "?" : lead
    }

    /// MongoDB commands that read (and the handshake, sign-in and cursor housekeeping).
    static let mongoCommands: Set<String> = [
        "find", "aggregate", "count", "distinct", "getMore", "killCursors", "listCollections", "listDatabases", "listIndexes",
        "collStats", "dbStats", "hello", "isMaster", "ismaster", "buildInfo", "buildinfo", "ping", "endSessions", "saslStart",
        "saslContinue", "connectionStatus", "serverStatus", "hostInfo", "getParameter", "explain",
    ]

    static func check(mongo name: String, pipelineWrites: Bool) throws {
        guard active else { return }
        if let w = refusal(mongo: name, pipelineWrites: pipelineWrites) { throw refuse("mongo", w) }
    }

    static func refusal(mongo name: String, pipelineWrites: Bool) -> String? {
        if !mongoCommands.contains(name) { return name }
        return pipelineWrites ? "\(name) with $out/$merge" : nil
    }

    /// Redis commands that read without blocking (never KEYS, never a blocking pop, never a write).
    static let redisCommands: Set<String> = [
        "SCAN", "TYPE", "TTL", "PTTL", "EXISTS", "GET", "GETRANGE", "STRLEN", "MGET", "HGET", "HMGET", "HGETALL", "HSCAN", "HLEN",
        "HKEYS", "HVALS", "HSTRLEN", "LRANGE", "LLEN", "LINDEX", "SMEMBERS", "SSCAN", "SCARD", "SISMEMBER", "ZRANGE", "ZREVRANGE",
        "ZRANGEBYSCORE", "ZSCAN", "ZCARD", "ZSCORE", "ZCOUNT", "XRANGE", "XREVRANGE", "XLEN", "XINFO", "INFO", "PING", "AUTH",
        "HELLO", "SELECT", "DBSIZE", "MEMORY", "OBJECT", "CLIENT", "CONFIG", "ECHO", "COMMAND", "JSON.GET", "JSON.TYPE",
        "JSON.OBJKEYS", "JSON.OBJLEN", "JSON.ARRLEN", "JSON.STRLEN",
    ]

    static func check(redis args: [Data]) throws {
        guard active else { return }
        if let w = refusal(redis: args) { throw refuse("redis", w) }
    }

    static func refusal(redis args: [Data]) -> String? {
        guard let first = args.first else { return nil }
        let name = String(decoding: first, as: UTF8.self).uppercased()
        let sub = args.count > 1 ? String(decoding: args[1], as: UTF8.self).uppercased() : ""
        guard redisCommands.contains(name) else { return name }
        // Of the commands with subcommands, only the ones that read.
        let reads: Bool
        switch name {
        case "MEMORY": reads = sub == "USAGE"
        case "OBJECT": reads = ["ENCODING", "IDLETIME", "FREQ", "REFCOUNT"].contains(sub)
        case "CLIENT": reads = ["SETNAME", "GETNAME", "ID", "SETINFO"].contains(sub)
        case "CONFIG": reads = sub == "GET"
        default: reads = true
        }
        return reads ? nil : "\(name) \(sub)"
    }

    /// BigQuery query jobs are billed: at most this many in a probe run.
    nonisolated static let bigQueryJobs = 3
    private static let jobs = LockedValue<[Int64]>([])

    /// Counts a query job before it is sent; refuses the ones over the limit.
    static func checkBigQueryJob(_ sql: String) throws {
        guard active else { return }
        let n = jobs.update { j -> Int in j.append(-1); return j.count }
        if n > bigQueryJobs { throw refuse("bigquery", "query job \(n)") }
    }

    /// What the last job scanned (the job's `totalBytesProcessed`), for the report.
    static func bigQueryScanned(_ bytes: Int64) {
        guard active else { return }
        jobs.update { j in if let i = j.lastIndex(of: -1) { j[i] = bytes } }
    }

    static var bigQueryJobsSent: [Int64] { jobs.get() }
}
