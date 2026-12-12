import Foundation
import SQLite3

/// SQLite backups are database files: `VACUUM INTO` writes a consistent, compact copy (it reads inside one
/// transaction), and restoring copies a backup file page by page over the connection's database with SQLite's
/// online backup API, in one step: the database is either the backup or what it was.
enum SQLiteBackup {
    /// Writes a copy of `driver`'s database to `target` (through a hidden partial file renamed when complete).
    static func backup(driver: SQLiteDriver, to target: URL, counters: BackupCounters) throws -> DumpReport {
        let partial = MongoTransfer.partialURL(for: target)
        try? FileManager.default.removeItem(at: partial)
        counters.update { $0.phase = L("Copying the database…") }
        let started = Date()
        let tap = driver.tap
        do {
            tap.muted = true
            defer { tap.muted = false }
            _ = try driver.execute("VACUUM INTO \(SQLDialect.sqlite.literal(partial.path))")
        } catch {
            try? FileManager.default.removeItem(at: partial)
            tap.note("VACUUM INTO …", database: "main", started: started, error: error.localizedDescription)
            throw error
        }
        chmod(partial.path, 0o600)
        if counters.isCancelled { try? FileManager.default.removeItem(at: partial); throw BackupCancelled() }
        if rename(partial.path, target.path) != 0 {
            let msg = String(cString: strerror(errno))
            try? FileManager.default.removeItem(at: partial)
            throw DBError(msg)
        }
        var report = DumpReport()
        // What the copy holds, read from the copy itself.
        var check: OpaquePointer?
        if sqlite3_open_v2(target.path, &check, SQLITE_OPEN_READONLY, nil) == SQLITE_OK {
            var st: OpaquePointer?
            if sqlite3_prepare_v2(check, "SELECT type, count(*) FROM sqlite_master WHERE name NOT LIKE 'sqlite_%' GROUP BY type", -1, &st, nil) == SQLITE_OK {
                while sqlite3_step(st) == SQLITE_ROW {
                    let type = String(cString: sqlite3_column_text(st, 0))
                    let n = Int(sqlite3_column_int64(st, 1))
                    switch type {
                    case "table": report.tables = n
                    case "view": report.views = n
                    case "index": report.indexes = n
                    case "trigger": report.triggers = n
                    default: break
                    }
                }
            }
            sqlite3_finalize(st)
        }
        sqlite3_close_v2(check)
        let size = ((try? FileManager.default.attributesOfItem(atPath: target.path))?[.size] as? NSNumber)?.int64Value ?? 0
        counters.update { $0.bytes = size }
        tap.note("VACUUM INTO '\(target.lastPathComponent)' -- Niu backup: \(report.tables) tables, \(report.views) views",
                 database: "main", started: started)
        return report
    }

    struct Outcome: Sendable {
        var pages = 0
        var error: String?
        var cancelled = false
    }

    /// Replaces the connection's database with the backup file's content (SQLite's backup API, 256 pages a step).
    static func restore(driver: SQLiteDriver, from file: URL, counters: BackupCounters) -> Outcome {
        var out = Outcome()
        let started = Date()
        guard let dest = driver.db else { out.error = L("The database is not open."); return out }
        var src: OpaquePointer?
        guard sqlite3_open_v2(file.path, &src, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            out.error = src.map { String(cString: sqlite3_errmsg($0)) } ?? L("Can't open the backup file.")
            sqlite3_close_v2(src)
            return out
        }
        defer { sqlite3_close_v2(src) }
        // A file that is not a database fails here, before anything is touched.
        var probe: OpaquePointer?
        if sqlite3_prepare_v2(src, "SELECT count(*) FROM sqlite_master", -1, &probe, nil) != SQLITE_OK || sqlite3_step(probe) != SQLITE_ROW {
            out.error = String(cString: sqlite3_errmsg(src))
            sqlite3_finalize(probe)
            return out
        }
        sqlite3_finalize(probe)
        counters.update { $0.phase = L("Copying the backup over the database…") }
        guard let b = sqlite3_backup_init(dest, "main", src, "main") else {
            out.error = String(cString: sqlite3_errmsg(dest))
            return out
        }
        var rc: Int32 = SQLITE_OK
        repeat {
            if counters.isCancelled { out.cancelled = true; break }
            rc = sqlite3_backup_step(b, 256)
            let total = Int64(sqlite3_backup_pagecount(b)), left = Int64(sqlite3_backup_remaining(b))
            counters.update { $0.bytesTotal = total; $0.bytes = total - left }
            if rc == SQLITE_BUSY || rc == SQLITE_LOCKED { sqlite3_sleep(50) }
        } while rc == SQLITE_OK || rc == SQLITE_BUSY || rc == SQLITE_LOCKED
        out.pages = Int(sqlite3_backup_pagecount(b))
        // Finishing early (cancel) leaves the destination as it was: pages are written in one transaction at the end.
        sqlite3_backup_finish(b)
        if !out.cancelled && rc != SQLITE_DONE { out.error = String(cString: sqlite3_errmsg(dest)) }
        driver.tap.note("-- Niu restore: \(file.lastPathComponent) copied over the database (\(out.pages) pages)\(out.cancelled ? ", cancelled" : "")",
                        database: "main", started: started, error: out.error)
        return out
    }
}
