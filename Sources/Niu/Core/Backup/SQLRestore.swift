import Foundation

/// Runs a SQL file against a connection, statement by statement, read and split a block at a time
/// (`ScriptSplitter`). Runs on the session queue (one `perform`) with a session of its own.
///
/// PostgreSQL and SQLite: everything inside one transaction; the first error rolls it all back. MySQL and MariaDB:
/// statement by statement (DDL commits by itself there); what ran before an error stays. Statements are not logged one
/// by one: the query log gets one entry for the run.
///
/// In a file Niu wrote, the statements between `-- niu:drops-begin` and `drops-end` run only when the
/// person ticked "drop first".
enum SQLRestore {
    struct Options: Sendable {
        var dropExisting = false
    }

    struct Outcome: Sendable {
        var statements = 0
        var skippedDrops = 0
        var error: String?
        /// Line of the file where the failing statement starts.
        var errorLine: Int?
        var cancelled = false
        /// PostgreSQL and SQLite: an error or cancel undid everything.
        var rolledBack = false
        var transactional = false
    }

    static func dialect(_ kind: DBKind) -> ScriptSplitter.Dialect {
        switch kind {
        case .mysql, .mariadb: return .mysql
        case .sqlite, .csv: return .sqlite
        default: return .postgres
        }
    }

    static func transactional(_ kind: DBKind) -> Bool { kind == .postgres || kind == .sqlite }

    /// Why a statement can't be run by the app (psql meta-commands, COPY from the client's input).
    static func unsupported(_ s: String, kind: DBKind) -> String? {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if kind == .postgres {
            if t.hasPrefix("\\") {
                return L("A psql command (starting with a backslash) can't run here: restore this file with psql (Official tool).")
            }
            let upper = t.prefix(400).uppercased()
            if upper.hasPrefix("COPY "), upper.contains("FROM STDIN") {
                return L("COPY … FROM stdin can't run here: restore this file with psql (Official tool), or dump it again with pg_dump --inserts.")
            }
        }
        return nil
    }

    static func run(driver: SQLDriver, kind: DBKind, url: URL, options: Options, counters: BackupCounters) -> Outcome {
        var out = Outcome()
        out.transactional = transactional(kind)
        let started = Date()
        let tap = driver.tap
        let database = driver.currentDatabase
        var splitter = ScriptSplitter(dialect: dialect(kind))
        let source: BackupSource
        do { source = try BackupSource(url: url) } catch { out.error = error.localizedDescription; return out }
        counters.update { $0.bytesTotal = source.fileSize; $0.phase = L("Running the statements…") }
        tap.holdConnection = true
        tap.muted = true
        defer { tap.muted = false; tap.holdConnection = false }
        var inDrops = false
        var failed = false
        func runOne(_ item: ScriptSplitter.Item) throws {
            switch item {
            case .directive(let text, _):
                if text.hasPrefix(SQLDumpHeader.dropsBegin) { inDrops = true }
                if text.hasPrefix(SQLDumpHeader.dropsEnd) { inDrops = false }
            case .statement(let sql, let line):
                if inDrops && !options.dropExisting { out.skippedDrops += 1; return }
                try counters.check()
                if let why = unsupported(sql, kind: kind) { out.errorLine = line; throw DBError(why) }
                do { _ = try driver.execute(sql) } catch {
                    out.errorLine = line
                    throw error
                }
                out.statements += 1
                if out.statements % 50 == 0 { let n = out.statements; counters.update { $0.statements = n } }
            }
        }
        do {
            if out.transactional { _ = try driver.execute("BEGIN") }
            var items: [ScriptSplitter.Item] = []
            while let block = try source.read() {
                splitter.feed(block, into: &items)
                for i in items { try runOne(i) }
                items.removeAll(keepingCapacity: true)
                let read = source.fileBytesRead
                counters.update { $0.bytes = read }
            }
            splitter.finish(into: &items)
            for i in items { try runOne(i) }
            try counters.check()
            if out.transactional { _ = try driver.execute("COMMIT") }
        } catch {
            failed = true
            if error is BackupCancelled { out.cancelled = true } else { out.error = error.localizedDescription }
            if out.transactional {
                _ = try? driver.execute("ROLLBACK")
                out.rolledBack = true
            }
        }
        let n = out.statements
        counters.update { $0.statements = n; $0.bytes = source.fileBytesRead }
        tap.muted = false
        var text = "-- Niu restore: \(out.statements) statements from \(url.lastPathComponent)"
        if out.skippedDrops > 0 { text += " (\(out.skippedDrops) DROP statements skipped)" }
        if let line = out.errorLine, failed { text += ", stopped at line \(line)" }
        if out.cancelled { text += ", cancelled" }
        if out.rolledBack { text += ", rolled back" }
        tap.note(text, database: database, started: started, affected: out.statements, error: out.error)
        return out
    }
}
