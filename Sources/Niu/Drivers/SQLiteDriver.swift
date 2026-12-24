import Foundation
import SQLite3
import NiuSQLiteShim

private let SQLITE_TRANSIENT_PTR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// SQLite through the system library. Also the engine behind CSV files (see CSVDriver).
final class SQLiteDriver: SQLDriver, @unchecked Sendable {   // @unchecked: confined to its DBSession's queue (every call goes through `perform`, `close` or the keep-alive)
    let dialect = SQLDialect.sqlite
    private(set) var db: OpaquePointer?
    let path: String
    var currentDatabase: String { "main" }
    let tap: QueryTap
    /// Set by CSVDriver: each statement `send` runs is run through it (the prepared statement, and the step that runs
    /// it), so a change to a table that came from a file reaches the file in the same operation.
    var statementRunner: ((_ statement: OpaquePointer, _ run: () throws -> Void) throws -> Void)?

    /// `tap`: CSVDriver hands its own, so the statements its engine runs are logged as the CSV connection's.
    init(path: String, tap: QueryTap = QueryTap()) { self.path = path; self.tap = tap }
    convenience init(config: ConnectionConfig) { self.init(path: (config.filePath as NSString).expandingTildeInPath) }

    deinit { close() }

    func connect() throws {
        close()
        if path != ":memory:" && !FileManager.default.fileExists(atPath: path) {
            throw DBError("The file \(path) doesn't exist")
        }
        let rc = sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        if rc != SQLITE_OK {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "error \(rc)"
            close()
            throw DBError("Can't open the database: \(msg)")
        }
        sqlite3_busy_timeout(db, 5000)
        // A file from elsewhere can't run functions with side effects from its own views and triggers, and no SQL
        // typed here can corrupt the file (writable_schema, sqlite_dbpage).
        if let d = db, niu_sqlite_harden(d) != SQLITE_OK {
            let msg = String(cString: sqlite3_errmsg(d))
            close()
            throw DBError("Can't open the database: \(msg)")
        }
    }

    func close() {
        if let d = db { sqlite3_close_v2(d) }
        db = nil
    }

    func databases() throws -> [String] {
        let names = try query("PRAGMA database_list").rows.compactMap { $0.count > 1 ? $0[1] : nil }
        return names.isEmpty ? ["main"] : names
    }

    func useDatabase(_ name: String) throws {}

    func tables(schema: String?) throws -> [TableRef] {
        let rs = try query("SELECT name, type FROM sqlite_master WHERE type IN ('table','view') ORDER BY type, name")
        return rs.rows.compactMap { r in
            guard let n = r[0] else { return nil }
            let sys = n.hasPrefix("sqlite_")
            return TableRef(schema: nil, name: n, kind: sys ? .system : (r[1] == "view" ? .view : .table))
        }
    }

    /// The table column result column `i` comes from (SQLite's column metadata, in the system library): nil names
    /// mean an expression. "main" is the database a table tab's table is in: no schema then.
    static func source(_ s: OpaquePointer, _ i: Int32) -> ColumnSource {
        guard let t = sqlite3_column_table_name(s, i), let c = sqlite3_column_origin_name(s, i) else { return .computed }
        let db = sqlite3_column_database_name(s, i).map { String(cString: $0) }
        return .table(schema: db == "main" ? nil : db, table: String(cString: t), column: String(cString: c))
    }

    func columns(of table: TableRef) throws -> [ColumnDef] {
        let rs = try query("PRAGMA table_xinfo(\(dialect.quoteIdent(table.name)))")
        // cid, name, type, notnull, dflt_value, pk, hidden
        return rs.rows.compactMap { r in
            guard let name = r[1] else { return nil }
            var extra = ""
            if r.count > 6, let h = r[6], h != "0" { extra = h == "1" ? "hidden" : "generated" }
            return ColumnDef(name: name, type: r[2] ?? "", nullable: r[3] == "0", defaultValue: r[4],
                             isPrimaryKey: (r[5] ?? "0") != "0", extra: extra)
        }
    }

    func indexes(of table: TableRef) throws -> [IndexDef] {
        let list = try query("PRAGMA index_list(\(dialect.quoteIdent(table.name)))")
        // seq, name, unique, origin, partial
        return try list.rows.compactMap { r in
            guard let name = r[1] else { return nil }
            let cols = try query("PRAGMA index_info(\(dialect.quoteIdent(name)))").rows.compactMap { $0[2] }
            return IndexDef(name: name, columns: cols, unique: r[2] == "1", primary: r[3] == "pk", method: r[3] ?? "")
        }
    }

    func ddl(of table: TableRef) throws -> String {
        var parts = try strings("SELECT sql FROM sqlite_master WHERE tbl_name = \(dialect.literal(table.name)) AND sql IS NOT NULL ORDER BY type DESC")
        parts = parts.map { $0.hasSuffix(";") ? $0 : $0 + ";" }
        return parts.joined(separator: "\n\n")
    }

    func send(_ sql: String) throws -> [ResultSet] {
        guard let db else { throw DBError("The connection is closed") }
        guard !sql.utf8.contains(0) else { throw DBError("SQLite statements cannot contain a NUL character") }
        var results: [ResultSet] = []
        var remaining = Array(sql.utf8)
        while true {
            let text = String(decoding: remaining, as: UTF8.self)
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { break }
            let start = Date()
            var stmt: OpaquePointer?
            var consumed = 0
            let rc: Int32 = text.withCString { cstr in
                var tail: UnsafePointer<CChar>?
                let r = sqlite3_prepare_v2(db, cstr, -1, &stmt, &tail)
                if let t = tail { consumed = cstr.distance(to: t) }
                return r
            }
            if rc != SQLITE_OK { throw DBError(String(cString: sqlite3_errmsg(db))) }
            let utf8 = Array(text.utf8)
            remaining = consumed > 0 && consumed <= utf8.count ? Array(utf8[consumed...]) : []
            guard let s = stmt else { continue } // comment-only tail
            defer { sqlite3_finalize(s) }
            var rs = ResultSet()
            let n = sqlite3_column_count(s)
            for i in 0..<n {
                let name = String(cString: sqlite3_column_name(s, i))
                let type = sqlite3_column_decltype(s, i).map { String(cString: $0) } ?? ""
                rs.columns.append(ColumnInfo(name: name, typeName: type, source: Self.source(s, i)))
            }
            // What the values of each column are, by SQLite's own storage classes: numbers, and anything else.
            var numbers = [Bool](repeating: false, count: Int(n)), others = numbers
            let changesBefore = sqlite3_total_changes(db)
            func steps() throws {
                while true {
                    let step = sqlite3_step(s)
                    if step == SQLITE_ROW {
                        var row: [Cell] = []
                        row.reserveCapacity(Int(n))
                        for i in 0..<n {
                            switch sqlite3_column_type(s, i) {
                            case SQLITE_NULL: break
                            case SQLITE_INTEGER, SQLITE_FLOAT: numbers[Int(i)] = true
                            default: others[Int(i)] = true
                            }
                            row.append(Self.cell(s, i))
                        }
                        rs.rows.append(row)
                    } else if step == SQLITE_DONE {
                        break
                    } else {
                        throw DBError(String(cString: sqlite3_errmsg(db)))
                    }
                }
            }
            if let runner = statementRunner { try runner(s, steps) } else { try steps() }
            for i in rs.columns.indices where numbers[i] && !others[i] {
                rs.columns[i].holdsNumbers = SQLTypeClass.of(rs.columns[i].typeName, dialect: .sqlite) == .other
            }
            if n == 0 {
                let changed = Int(sqlite3_total_changes(db) - changesBefore)
                rs.affectedRows = changed
                rs.message = "\(changed) row(s) affected"
            }
            rs.elapsed = Date().timeIntervalSince(start)
            results.append(rs)
        }
        return results
    }

    private static func cell(_ s: OpaquePointer, _ i: Int32) -> Cell {
        switch sqlite3_column_type(s, i) {
        case SQLITE_NULL: return nil
        case SQLITE_INTEGER: return String(sqlite3_column_int64(s, i))
        case SQLITE_FLOAT: return String(sqlite3_column_double(s, i))
        case SQLITE_BLOB:
            let len = Int(sqlite3_column_bytes(s, i))
            guard let p = sqlite3_column_blob(s, i) else { return "0x" }
            return "0x" + Array(UnsafeRawBufferPointer(start: p, count: min(len, 4096))).hex
        default:
            guard let t = sqlite3_column_text(s, i) else { return "" }
            let bytes = UnsafeBufferPointer(start: t, count: Int(sqlite3_column_bytes(s, i)))
            return String(decoding: bytes, as: UTF8.self)
        }
    }

    /// Fast bulk insert used when loading CSV files: one prepared statement run once per row, logged once.
    func insertRows(table: String, columns: [String], rows: [[String?]], types: [String]) throws {
        let cols = columns.map { dialect.quoteIdent($0) }.joined(separator: ",")
        let marks = Array(repeating: "?", count: columns.count).joined(separator: ",")
        let sql = "INSERT INTO \(dialect.quoteIdent(table)) (\(cols)) VALUES (\(marks))"
        try tap.record(sql, database: currentDatabase, summary: { (_: Void) in QueryTap.Outcome(affected: rows.count) }) {
            try insertPrepared(sql, columns: columns, rows: rows, types: types)
        }
    }

    private func insertPrepared(_ sql: String, columns: [String], rows: [[String?]], types: [String]) throws {
        guard let db else { throw DBError("The connection is closed") }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DBError(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        func check(_ rc: Int32) throws {
            guard rc == SQLITE_OK else { throw DBError(String(cString: sqlite3_errmsg(db))) }
        }
        try check(sqlite3_exec(db, "BEGIN", nil, nil, nil))
        var committed = false
        defer { if !committed { sqlite3_exec(db, "ROLLBACK", nil, nil, nil) } }
        for row in rows {
            try check(sqlite3_reset(stmt))
            for i in 0..<columns.count {
                let idx = Int32(i + 1)
                guard i < row.count, let v = row[i] else { try check(sqlite3_bind_null(stmt, idx)); continue }
                if types[i] == "INTEGER", let n = Int64(v) {
                    try check(sqlite3_bind_int64(stmt, idx, n))
                } else if types[i] == "REAL", let d = Double(v) {
                    try check(sqlite3_bind_double(stmt, idx, d))
                } else {
                    try check(sqlite3_bind_text64(stmt, idx, v, UInt64(v.utf8.count), SQLITE_TRANSIENT_PTR, UInt8(SQLITE_UTF8)))
                }
            }
            if sqlite3_step(stmt) != SQLITE_DONE {
                throw DBError(String(cString: sqlite3_errmsg(db)))
            }
        }
        try check(sqlite3_exec(db, "COMMIT", nil, nil, nil))
        committed = true
    }
}
