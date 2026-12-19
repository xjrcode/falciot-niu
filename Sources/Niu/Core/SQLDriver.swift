import Foundation

/// How a database writes identifiers, literals and paging.
enum SQLDialect {
    case postgres, mysql, sqlserver, sqlite, bigquery

    func quoteIdent(_ s: String) -> String {
        switch self {
        case .postgres, .sqlite: return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        case .mysql, .bigquery: return "`" + s.replacingOccurrences(of: "`", with: "``") + "`"
        case .sqlserver: return "[" + s.replacingOccurrences(of: "]", with: "]]") + "]"
        }
    }

    func qualified(_ t: TableRef) -> String {
        if let s = t.schema, !s.isEmpty { return quoteIdent(s) + "." + quoteIdent(t.name) }
        return quoteIdent(t.name)
    }

    func literal(_ c: Cell) -> String {
        guard let v = c else { return "NULL" }
        switch self {
        case .mysql:
            let esc = v.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "''")
            return "'" + esc + "'"
        case .bigquery:
            let esc = v.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
            return "'" + esc + "'"
        case .sqlserver:
            return "N'" + v.replacingOccurrences(of: "'", with: "''") + "'"
        case .postgres:
            // With `standard_conforming_strings = off` (a session can SET it) a backslash escapes the quote after it
            // in '…', so a value could close the literal and add a statement: a value with a backslash is written as
            // E'…' (backslashes doubled), which reads the same either way.
            let q = v.replacingOccurrences(of: "'", with: "''")
            return v.contains("\\") ? "E'" + q.replacingOccurrences(of: "\\", with: "\\\\") + "'" : "'" + q + "'"
        case .sqlite:
            // SQLite terminates the SQL source at NUL. Keep the value as TEXT even when it contains one.
            if v.utf8.contains(0) { return "CAST(X'\(Array(v.utf8).hex)' AS TEXT)" }
            return "'" + v.replacingOccurrences(of: "'", with: "''") + "'"
        }
    }

    /// SELECT * (or the `columns` given, quoted, in that order) with filter, order and paging in this dialect.
    func selectPage(_ t: TableRef, columns: [String]? = nil, where w: String?, orderBy: String?, limit: Int, offset: Int) -> String {
        let whereSQL = (w?.isEmpty == false) ? " WHERE \(w!)" : ""
        let orderSQL = (orderBy?.isEmpty == false) ? " ORDER BY \(orderBy!)" : ""
        let list = columns.map { $0.map { quoteIdent($0) }.joined(separator: ", ") } ?? "*"
        switch self {
        case .sqlserver:
            let order = orderSQL.isEmpty ? " ORDER BY (SELECT NULL)" : orderSQL
            return "SELECT \(list) FROM \(qualified(t))\(whereSQL)\(order) OFFSET \(offset) ROWS FETCH NEXT \(limit) ROWS ONLY"
        default:
            return "SELECT \(list) FROM \(qualified(t))\(whereSQL)\(orderSQL) LIMIT \(limit) OFFSET \(offset)"
        }
    }

    func count(_ t: TableRef, where w: String?) -> String {
        let whereSQL = (w?.isEmpty == false) ? " WHERE \(w!)" : ""
        return "SELECT COUNT(*) FROM \(qualified(t))\(whereSQL)"
    }

    /// The text form of a column used for "contains"-style filters.
    func asText(_ col: String) -> String {
        switch self {
        case .postgres: return "CAST(\(quoteIdent(col)) AS TEXT)"
        case .mysql: return "CAST(\(quoteIdent(col)) AS CHAR)"
        case .sqlserver: return "CAST(\(quoteIdent(col)) AS NVARCHAR(MAX))"
        case .sqlite: return quoteIdent(col)
        case .bigquery: return "CAST(\(quoteIdent(col)) AS STRING)"
        }
    }

    var likeOperator: String { self == .postgres ? "ILIKE" : "LIKE" }
}

/// A blocking SQL connection. Every call runs on the connection's own background queue,
/// never on the main thread.
protocol SQLDriver: AnyObject, Sendable {
    var dialect: SQLDialect { get }
    /// The database currently in use (may be empty).
    var currentDatabase: String { get }
    func connect() throws
    func close()
    func databases() throws -> [String]
    func useDatabase(_ name: String) throws
    /// Schemas to show in the sidebar; empty when the database has none.
    func schemas() throws -> [String]
    func tables(schema: String?) throws -> [TableRef]
    func columns(of table: TableRef) throws -> [ColumnDef]
    func indexes(of table: TableRef) throws -> [IndexDef]
    /// Sends SQL to the server as it is: one round trip, one result per statement. Only `execute` calls it, so every
    /// statement, the app's own included, goes through the query log (`tap`).
    func send(_ sql: String) throws -> [ResultSet]
    /// The driver's hook into the query log (see `QueryTap`).
    var tap: QueryTap { get }
    /// The CREATE statement or definition text, when the database can give it.
    func ddl(of table: TableRef) throws -> String
    /// Functions and procedures of a schema (MySQL: of the current database). Empty where the engine has none or the
    /// driver does not read them: the sidebar then shows no Functions folder.
    func routines(schema: String?, includeExtensions: Bool) throws -> [RoutineRef]
    func routineDefinition(_ r: RoutineRef) throws -> RoutineDefinition
    /// Runs one statement that returns rows and hands them over in batches of at most `batch` rows as they arrive,
    /// so a table of any size is never held whole. Not recorded in the query log (backups note one entry per phase).
    /// If `onRows` throws, the connection is closed (the rest of the result is never read) and the error rethrown.
    func stream(_ sql: String, batch: Int, _ onRows: ([[Cell]]) throws -> Void) throws -> [ColumnInfo]
}

extension SQLDriver {
    func indexes(of table: TableRef) throws -> [IndexDef] { [] }
    func ddl(of table: TableRef) throws -> String { "" }
    func schemas() throws -> [String] { [] }
    func routines(schema: String?, includeExtensions: Bool) throws -> [RoutineRef] { [] }
    func routineDefinition(_ r: RoutineRef) throws -> RoutineDefinition { throw DBError(L("This database has no routines to show.")) }

    /// Drivers without a streaming reader: the whole result at once.
    func stream(_ sql: String, batch: Int, _ onRows: ([[Cell]]) throws -> Void) throws -> [ColumnInfo] {
        let r = try send(sql)
        let rs = r.last(where: { !$0.columns.isEmpty }) ?? ResultSet()
        var i = 0
        while i < rs.rows.count {
            try onRows(Array(rs.rows[i..<min(rs.rows.count, i + max(1, batch))]))
            i += max(1, batch)
        }
        return rs.columns
    }

    /// Runs one or more statements and returns one result per statement, and records them in the query log. The
    /// catalog methods (`tables`, `columns`…) reach the server through here too.
    func execute(_ sql: String) throws -> [ResultSet] {
        try ReadOnlyRun.check(sql: sql, dialect: dialect)
        return try tap.record(sql, database: currentDatabase, summary: QueryTap.summary) { try send(sql) }
    }

    func query(_ sql: String) throws -> ResultSet {
        let r = try execute(sql)
        return r.last(where: { !$0.columns.isEmpty }) ?? r.last ?? ResultSet()
    }

    /// First column of every row, as non-null strings.
    func strings(_ sql: String) throws -> [String] {
        try query(sql).rows.compactMap { $0.first ?? nil }
    }
}

/// Splits a SQL script into statements on top-level semicolons (ignores quotes and comments).
enum SQLSplitter {
    static func split(_ sql: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var it = Array(sql)
        var i = 0
        var quote: Character? = nil
        var dollarTag: String? = nil
        it.append("\n")
        while i < it.count - 1 {
            let c = it[i], n = it[i + 1]
            if let tag = dollarTag {
                cur.append(c)
                if c == "$" {
                    let rest = String(it[i..<min(it.count, i + tag.count)])
                    if rest == tag { cur.append(contentsOf: tag.dropFirst()); i += tag.count; dollarTag = nil; continue }
                }
                i += 1; continue
            }
            if let q = quote {
                cur.append(c)
                if c == "\\" && q != "\"" && q != "]" { cur.append(n); i += 2; continue }
                if c == q { if n == q { cur.append(n); i += 2; continue }; quote = nil }
                i += 1; continue
            }
            if c == "-" && n == "-" {
                while i < it.count && it[i] != "\n" { cur.append(it[i]); i += 1 }
                continue
            }
            if c == "/" && n == "*" {
                cur.append("/*"); i += 2
                while i < it.count - 1 && !(it[i] == "*" && it[i + 1] == "/") { cur.append(it[i]); i += 1 }
                cur.append("*/"); i += 2; continue
            }
            if c == "'" || c == "\"" || c == "`" { quote = c; cur.append(c); i += 1; continue }
            if c == "$" {
                // $$ or $tag$
                var j = i + 1
                while j < it.count, it[j].isLetter || it[j].isNumber || it[j] == "_" { j += 1 }
                if j < it.count && it[j] == "$" {
                    let tag = String(it[i...j])
                    dollarTag = tag; cur.append(contentsOf: tag); i = j + 1; continue
                }
            }
            if c == ";" {
                let s = cur.trimmingCharacters(in: .whitespacesAndNewlines)
                if !s.isEmpty { out.append(s) }
                cur = ""; i += 1; continue
            }
            cur.append(c); i += 1
        }
        let s = cur.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty { out.append(s) }
        _ = it.removeLast()
        return out
    }
}

/// The SQL driver of a table tab that reads no SQL (a Business Central table, `TableTabModel.api`): nothing it is
/// asked works, so a path that reaches it by mistake fails with a message instead of sending anything.
final class APINoSQLDriver: SQLDriver, @unchecked Sendable {
    static let shared = APINoSQLDriver()
    let tap = QueryTap()
    var dialect: SQLDialect { .postgres }
    var currentDatabase: String { "" }
    private var refusal: DBError { DBError(L("Not available for an API connection.")) }
    func connect() throws {}
    func close() {}
    func databases() throws -> [String] { [] }
    func useDatabase(_ name: String) throws { throw refusal }
    func tables(schema: String?) throws -> [TableRef] { [] }
    func columns(of table: TableRef) throws -> [ColumnDef] { throw refusal }
    func send(_ sql: String) throws -> [ResultSet] { throw refusal }
}
