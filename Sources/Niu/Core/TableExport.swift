import Foundation

// Export… of a table tab or a query result: the rows of the filter (or the whole table, or the statement run again),
// read in batches and written as CSV, JSON or SQL INSERTs to a hidden partial file that takes the chosen name only
// when complete. The writers are pure (the self-test runs every option); the job runs on a session of its own.

enum ExportFormat: String, CaseIterable, Sendable {
    case csv, json, sql

    var title: String {
        switch self {
        case .csv: return "CSV"
        case .json: return "JSON"
        case .sql: return L("SQL INSERTs")
        }
    }

    func fileExtension(ndjson: Bool) -> String {
        switch self {
        case .csv: return "csv"
        case .json: return ndjson ? "ndjson" : "json"
        case .sql: return "sql"
        }
    }
}

struct ExportCSVOptions: Sendable, Equatable {
    /// NULL written as the text `NULL` (a value that is the text NULL is then quoted); otherwise as an empty cell, and
    /// an empty string as `""`.
    var nullLiteral = false
    /// CR and LF inside a value become spaces.
    var flattenLineBreaks = false
    var header = true
    var delimiter: Character = ","
    /// Every value between quotes (NULL as an empty cell stays unquoted), or only those that need it.
    var quoteAlways = false
    var crlf = false
    /// Decimal and floating-point columns written with a comma.
    var decimalComma = false
    var bom = false
    /// "Protect against formulas" (`CSVFormulaGuard`).
    var formulaGuard = true
}

/// A text cell that a spreadsheet would read as a formula (it starts with = + - @, a tab or a CR) gets a `'` in
/// front, so opening an exported file in Excel, Numbers or LibreOffice never runs what a row of the table says
/// (`=HYPERLINK(…)`, `=cmd|…`). Numbers (-5, +3.2, -1,5, 1e-3) are left as they are.
enum CSVFormulaGuard {
    static func protect(_ s: String) -> String {
        guard let first = s.unicodeScalars.first, "=+-@\t\r".unicodeScalars.contains(first) else { return s }
        if isNumber(s) { return s }
        return "'" + s
    }

    /// A plain number with an optional sign, decimal point or comma and exponent.
    static func isNumber(_ s: String) -> Bool {
        var u = Substring(s)
        if let f = u.first, f == "+" || f == "-" { u = u.dropFirst() }
        var digits = 0, sep = false, i = u.startIndex
        while i < u.endIndex {
            let c = u[i]
            if c.isASCII && c.isNumber { digits += 1 }
            else if (c == "." || c == ",") && !sep { sep = true }
            else { break }
            i = u.index(after: i)
        }
        guard digits > 0 else { return false }
        if i < u.endIndex, u[i] == "e" || u[i] == "E" {
            i = u.index(after: i)
            if i < u.endIndex, u[i] == "+" || u[i] == "-" { i = u.index(after: i) }
            var exp = 0
            while i < u.endIndex, u[i].isASCII && u[i].isNumber { exp += 1; i = u.index(after: i) }
            guard exp > 0 else { return false }
        }
        return i == u.endIndex
    }
}

struct ExportOptions: Sendable, Equatable {
    var format = ExportFormat.csv
    var csv = ExportCSVOptions()
    /// JSON: one object per line instead of one array.
    var ndjson = false
    /// SQL: rows per INSERT.
    var sqlBatch = 500
    /// SQL: the table name the INSERTs name (each dot-separated part quoted, unless the text has quotes already).
    var sqlTable = ""
}

/// One column of an export: its name, its type and where it sits in the rows the query returns.
struct ExportColumn: Sendable, Equatable {
    var name: String
    var typeName: String
    var index: Int
}

/// Turns rows into text in one format. Pure: everything it needs is given at init.
struct ExportWriter: Sendable {
    let columns: [ExportColumn]
    let options: ExportOptions
    let dialect: SQLDialect
    private let classes: [SQLTypeClass]
    private let kinds: [LiteralKind]
    private let jsonKeys: [String]
    private let sqlHead: String
    private var batcher: InsertBatcher
    private(set) var rows: Int64 = 0

    init(columns: [ExportColumn], options: ExportOptions, dialect: SQLDialect) {
        self.columns = columns
        self.options = options
        self.dialect = dialect
        classes = columns.map { SQLTypeClass.of($0.typeName, dialect: dialect) }
        kinds = classes.map { DumpLiteral.kind(for: $0, dialect: dialect) }
        // JSON keys must differ: a result with two columns of one name gets `name_2`.
        var seen: [String: Int] = [:]
        jsonKeys = columns.map { c in
            let n = (seen[c.name] ?? 0) + 1
            seen[c.name] = n
            return n == 1 ? c.name : "\(c.name)_\(n)"
        }
        let names = columns.map { dialect.quoteIdent($0.name) }.joined(separator: ", ")
        sqlHead = "INSERT INTO \(Self.tableName(options.sqlTable, dialect: dialect)) (\(names)) VALUES"
        let maxRows = max(1, dialect == .sqlserver ? min(options.sqlBatch, 1000) : options.sqlBatch)
        batcher = InsertBatcher(head: sqlHead, maxRows: maxRows, maxBytes: 4 << 20)
    }

    /// The table name of the INSERTs: typed with quotes, used as it is; otherwise each dot-separated part quoted.
    static func tableName(_ typed: String, dialect: SQLDialect) -> String {
        let t = typed.trimmingCharacters(in: .whitespaces)
        if t.contains("\"") || t.contains("`") || t.contains("[") { return t }
        return t.split(separator: ".", omittingEmptySubsequences: false).map { dialect.quoteIdent(String($0)) }.joined(separator: ".")
    }

    var lineEnd: String { options.format == .csv && options.csv.crlf ? "\r\n" : "\n" }

    /// What comes before the first row.
    func header() -> String {
        switch options.format {
        case .csv:
            var s = options.csv.bom ? "\u{FEFF}" : ""
            if options.csv.header {
                s += columns.map { csvField(options.csv.formulaGuard ? CSVFormulaGuard.protect($0.name) : $0.name, isNumber: false) }
                    .joined(separator: String(options.csv.delimiter)) + lineEnd
            }
            return s
        case .json:
            return options.ndjson ? "" : "["
        case .sql:
            return ""
        }
    }

    /// The text of `batch` (rows as the query returns them; the export's columns are picked from them).
    mutating func write(_ batch: [[Cell]]) -> String {
        var out = ""
        out.reserveCapacity(batch.count * max(16, columns.count * 12))
        for row in batch {
            switch options.format {
            case .csv:
                var parts: [String] = []
                parts.reserveCapacity(columns.count)
                for (i, c) in columns.enumerated() { parts.append(csvCell(c.index < row.count ? row[c.index] : nil, i)) }
                out += parts.joined(separator: String(options.csv.delimiter))
                out += lineEnd
            case .json:
                if !options.ndjson { out += rows == 0 ? "\n" : ",\n" }
                out += "{"
                for (i, c) in columns.enumerated() {
                    if i > 0 { out += ", " }
                    out += Self.jsonString(jsonKeys[i])
                    out += ": "
                    out += jsonValue(c.index < row.count ? row[c.index] : nil, i)
                }
                out += "}"
                if options.ndjson { out += "\n" }
            case .sql:
                let values = columns.enumerated().map { i, c in
                    DumpLiteral.literal(c.index < row.count ? row[c.index] : nil, kinds[i], dialect: dialect)
                }
                if let stmt = batcher.add(values) { out += stmt }
            }
            rows += 1
        }
        return out
    }

    /// What comes after the last row.
    mutating func footer() -> String {
        switch options.format {
        case .csv: return ""
        case .json: return options.ndjson ? "" : (rows == 0 ? "]\n" : "\n]\n")
        case .sql: return batcher.flush() ?? ""
        }
    }

    // MARK: CSV

    private func csvCell(_ v: Cell, _ i: Int) -> String {
        let o = options.csv
        guard var s = v else { return o.nullLiteral ? "NULL" : "" }
        if o.flattenLineBreaks, s.utf8.contains(where: { $0 == 0x0A || $0 == 0x0D }) {
            s = s.replacingOccurrences(of: "\r\n", with: " ").replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        }
        let number = classes[i] == .decimal || classes[i] == .float
        if o.decimalComma && number { s = s.replacingOccurrences(of: ".", with: ",") }
        if o.formulaGuard && !number { s = CSVFormulaGuard.protect(s) }
        return csvField(s, isNumber: number)
    }

    /// One field: quoted when it must be (delimiter, quote, CR, LF; an empty string; the text NULL, so an import that
    /// reads an unquoted NULL as NULL keeps it) or always when asked.
    private func csvField(_ s: String, isNumber: Bool) -> String {
        let o = options.csv
        // Bytes, not Characters: "\r\n" is one Character, so `contains("\n")` misses it.
        let d = o.delimiter.asciiValue ?? 0x2C
        let needs = s.isEmpty || s == "NULL" || s.utf8.contains { $0 == d || $0 == 0x22 || $0 == 0x0A || $0 == 0x0D }
        guard needs || o.quoteAlways else { return s }
        return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    // MARK: JSON

    private func jsonValue(_ v: Cell, _ i: Int) -> String {
        guard let s = v else { return "null" }
        switch classes[i] {
        case .integer, .decimal, .float:
            return Self.isJSONNumber(s) ? s : Self.jsonString(s)
        case .boolean:
            if let b = SQLValue.boolValue(s) { return b ? "true" : "false" }
            return Self.jsonString(s)
        default:
            return Self.jsonString(s)
        }
    }

    /// JSON's number grammar: `-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?`.
    static func isJSONNumber(_ s: String) -> Bool {
        let b = Array(s.utf8)
        var i = 0
        func digit(_ k: Int) -> Bool { k < b.count && b[k] >= 48 && b[k] <= 57 }
        if i < b.count && b[i] == UInt8(ascii: "-") { i += 1 }
        guard digit(i) else { return false }
        if b[i] == 48 { i += 1 } else { while digit(i) { i += 1 } }
        if i < b.count && b[i] == UInt8(ascii: ".") {
            i += 1
            guard digit(i) else { return false }
            while digit(i) { i += 1 }
        }
        if i < b.count && (b[i] == UInt8(ascii: "e") || b[i] == UInt8(ascii: "E")) {
            i += 1
            if i < b.count && (b[i] == UInt8(ascii: "+") || b[i] == UInt8(ascii: "-")) { i += 1 }
            guard digit(i) else { return false }
            while digit(i) { i += 1 }
        }
        return i == b.count
    }

    /// A JSON string literal: quote, backslash and control characters escaped; the rest as UTF-8.
    static func jsonString(_ s: String) -> String {
        var out = "\""
        out.reserveCapacity(s.utf8.count + 2)
        for u in s.unicodeScalars {
            switch u {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case "\u{2028}": out += "\\u2028"
            case "\u{2029}": out += "\\u2029"
            default:
                if u.value < 0x20 { out += String(format: "\\u%04x", u.value) } else { out.unicodeScalars.append(u) }
            }
        }
        return out + "\""
    }
}

extension DumpLiteral {
    /// How a column of class `c` is written in INSERTs of `dialect`.
    static func kind(for c: SQLTypeClass, dialect: SQLDialect) -> LiteralKind {
        switch c {
        case .integer, .decimal, .float: return .number
        case .boolean: return .boolean
        case .binary: return dialect == .postgres ? .text : .binaryHex
        default: return .text
        }
    }

    /// A literal for any dialect: PostgreSQL and MySQL as the backups write them; SQLite, SQL Server and BigQuery with
    /// their own quoting, numbers bare, booleans and bytes in their forms.
    static func literal(_ v: Cell, _ kind: LiteralKind, dialect: SQLDialect) -> String {
        switch dialect {
        case .postgres: return postgres(v, kind)
        case .mysql:
            if kind == .boolean, let s = v, let b = SQLValue.boolValue(s) { return b ? "1" : "0" }
            return mysql(v, kind)
        case .sqlite, .sqlserver, .bigquery:
            guard let s = v else { return "NULL" }
            switch kind {
            case .number where isPlainNumber(s) && !isNegativeZero(s):
                return s
            case .boolean:
                if let b = SQLValue.boolValue(s) { return dialect == .bigquery ? (b ? "TRUE" : "FALSE") : (b ? "1" : "0") }
                return dialect.literal(s)
            case .binaryHex:
                if let h = SQLValue.hexDigits(s) { return SQLValue.binaryLiteral(hex: h, dialect: dialect) }
                return dialect.literal(s)
            default:
                return dialect.literal(s)
            }
        }
    }
}

/// The SELECT an export of a table runs: the chosen columns in their order, the filter and the sort of the tab (or
/// none), no paging. SQLite gives a blob in any column as `0x…` hex text, whole (the grid shows at most 4 KB).
enum ExportQuery {
    static func table(_ t: TableRef, columns: [String], where w: String?, orderBy: String?, dialect: SQLDialect) -> String {
        let list = columns.map { c -> String in
            let q = dialect.quoteIdent(c)
            if dialect == .sqlite { return "CASE WHEN typeof(\(q)) = 'blob' THEN '0x' || hex(\(q)) ELSE \(q) END AS \(q)" }
            return q
        }.joined(separator: ", ")
        var sql = "SELECT \(list.isEmpty ? "*" : list) FROM \(dialect.qualified(t))"
        if let w, !w.isEmpty { sql += " WHERE \(w)" }
        if let o = orderBy, !o.isEmpty { sql += " ORDER BY \(o)" }
        return sql
    }
}

/// What an export reads and where it writes.
struct TableExportRequest: Sendable {
    var config: ConnectionConfig
    var database: String
    /// The statement to run, or nil to write `rows` (a query result that can't be run again).
    var sql: String?
    var countSQL: String?
    var rows: [[Cell]]?
    var columns: [ExportColumn]
    var options: ExportOptions
    var dialect: SQLDialect
    var target: URL
    /// CSV connections live in the window's session (their tables are in its memory): the export uses that one.
    var useWindowSession: Bool
}

enum TableExportJob {
    struct Outcome: Sendable, Equatable {
        var rows: Int64 = 0
        var cancelled = false
        var error: String?
    }

    static let batchRows = 2000
    static let flushBytes = 1 << 20

    /// Runs the export. On success the file has the chosen name; cancelled or failed, nothing is left (the partial file
    /// is removed and a file that was there before keeps its contents).
    @concurrent static func run(_ r: TableExportRequest, window: DBSession, counters: BackupCounters) async -> Outcome {
        let fm = FileManager.default
        let partial = MongoTransfer.partialURL(for: r.target)
        try? fm.removeItem(at: partial)
        guard fm.createFile(atPath: partial.path, contents: nil, attributes: [.posixPermissions: 0o644]),
              let handle = try? FileHandle(forWritingTo: partial) else {
            return Outcome(error: String(format: L("Can't write in %@"), r.target.deletingLastPathComponent().path))
        }
        func fail(_ o: Outcome) -> Outcome {
            try? handle.close()
            try? fm.removeItem(at: partial)
            return o
        }
        counters.update { $0.phase = L("Exporting"); $0.item = r.target.lastPathComponent }

        // Rows given (a query result that is not run again): written off the main thread, no session.
        if let given = r.rows {
            let req = r
            let result: Outcome = await offMain { () -> Outcome in
                var w = ExportWriter(columns: req.columns, options: req.options, dialect: req.dialect)
                do {
                    try handle.write(contentsOf: Data(w.header().utf8))
                    var i = 0
                    while i < given.count {
                        try counters.check()
                        let slice = Array(given[i..<min(given.count, i + batchRows)])
                        try handle.write(contentsOf: Data(w.write(slice).utf8))
                        i += slice.count
                        counters.update { $0.rows = Int64(i) }
                    }
                    try handle.write(contentsOf: Data(w.footer().utf8))
                    return Outcome(rows: w.rows)
                } catch is BackupCancelled {
                    return Outcome(rows: w.rows, cancelled: true)
                } catch {
                    return Outcome(rows: w.rows, error: error.localizedDescription)
                }
            }
            if result.cancelled || result.error != nil { return fail(result) }
            return finish(handle: handle, partial: partial, target: r.target, result)
        }

        guard let sql = r.sql else { return fail(Outcome(error: L("Nothing to export."))) }
        let session: DBSession
        do {
            session = r.useWindowSession ? window : try await BackupJob.open(r.config, database: r.database)
        } catch {
            return fail(Outcome(error: error.localizedDescription))
        }
        defer { if !r.useWindowSession { session.close() } }
        guard let d = session.sql else { return fail(Outcome(error: L("Nothing to export."))) }

        if let c = r.countSQL, let rs = try? await session.perform(origin: .user, { try d.query(c) }),
           let first = rs.rows.first?.first, let text = first, let n = Int64(text) {
            counters.update { $0.rowsEstimate = n }
        }
        let req = r, started = Date()
        let result: Outcome
        do {
            result = try await session.perform(origin: .user) { () -> Outcome in
                var w = ExportWriter(columns: req.columns, options: req.options, dialect: req.dialect)
                var buffer = w.header()
                let label = String(format: "Export to %@: ", req.target.lastPathComponent) + sql
                do {
                    _ = try d.stream(sql, batch: batchRows) { batch in
                        try counters.check()
                        buffer += w.write(batch)
                        if buffer.utf8.count >= flushBytes {
                            try handle.write(contentsOf: Data(buffer.utf8))
                            buffer = ""
                        }
                        let n = w.rows
                        counters.update { $0.rows = n }
                    }
                    buffer += w.footer()
                    try handle.write(contentsOf: Data(buffer.utf8))
                    d.tap.note(label, database: d.currentDatabase, started: started, rows: Int(w.rows))
                    return Outcome(rows: w.rows)
                } catch is BackupCancelled {
                    d.tap.note(label, database: d.currentDatabase, started: started, rows: Int(w.rows), error: L("Cancelled."))
                    return Outcome(rows: w.rows, cancelled: true)
                } catch {
                    d.tap.note(label, database: d.currentDatabase, started: started, rows: Int(w.rows), error: error.localizedDescription)
                    return Outcome(rows: w.rows, error: error.localizedDescription)
                }
            }
        } catch {
            return fail(Outcome(error: error.localizedDescription))
        }
        if result.cancelled || result.error != nil { return fail(result) }
        return finish(handle: handle, partial: partial, target: r.target, result)
    }

    private static func finish(handle: FileHandle, partial: URL, target: URL, _ result: Outcome) -> Outcome {
        do {
            try handle.close()
            if rename(partial.path, target.path) != 0 { throw DBError(String(cString: strerror(errno))) }
            return result
        } catch {
            try? FileManager.default.removeItem(at: partial)
            return Outcome(rows: result.rows, error: error.localizedDescription)
        }
    }
}
