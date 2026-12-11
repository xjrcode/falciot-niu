import Foundation

/// Opens a CSV file (or a folder of CSV files) as a database: each file becomes a table in an
/// in-memory SQLite database, so every SQL feature works on it. Changes stay in memory until
/// they are written back with `save(table:)`.
final class CSVDriver: SQLDriver, @unchecked Sendable {   // @unchecked: confined to its DBSession's queue (every call goes through `perform`, `close` or the keep-alive)
    let dialect = SQLDialect.sqlite
    let tap = QueryTap()
    /// Shares `tap`: what the engine runs (catalog queries, CREATE TABLE, the row loading) is logged once, as this
    /// connection's. `send` goes to the engine's `send`, so a statement is not recorded twice.
    private let engine: SQLiteDriver
    let path: String
    let delimiterOption: String
    let hasHeader: Bool
    private(set) var files: [String: URL] = [:]
    private(set) var delimiters: [String: Character] = [:]
    var currentDatabase: String { (path as NSString).lastPathComponent }

    init(config: ConnectionConfig) {
        path = (config.filePath as NSString).expandingTildeInPath
        delimiterOption = config.opt("csv.delimiter", "auto")
        hasHeader = config.opt("csv.header", "yes") != "no"
        engine = SQLiteDriver(path: ":memory:", tap: tap)
    }

    func connect() throws {
        try engine.connect()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            throw DBError("The file \(path) doesn't exist")
        }
        var urls: [URL] = []
        if isDir.boolValue {
            let items = try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil)
            urls = items.filter { ["csv", "tsv", "txt"].contains($0.pathExtension.lowercased()) }.sorted { $0.lastPathComponent < $1.lastPathComponent }
            if urls.isEmpty { throw DBError("The folder has no CSV files") }
        } else {
            urls = [URL(fileURLWithPath: path)]
        }
        for url in urls { try load(url) }
    }

    func close() { engine.close() }

    private func tableName(for url: URL) -> String {
        var base = url.deletingPathExtension().lastPathComponent
        base = base.replacingOccurrences(of: " ", with: "_")
        var name = base
        var i = 2
        while files[name] != nil { name = "\(base)_\(i)"; i += 1 }
        return name
    }

    private func load(_ url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
            throw DBError("Can't read \(url.lastPathComponent) as text")
        }
        let delim: Character
        switch delimiterOption {
        case "tab", "\\t": delim = "\t"
        case "auto", "": delim = CSVParser.detectDelimiter(text, fileExtension: url.pathExtension)
        default: delim = delimiterOption.first ?? ","
        }
        var rows = CSVParser.parse(text, delimiter: delim)
        guard !rows.isEmpty else {
            let name = tableName(for: url)
            _ = try engine.execute("CREATE TABLE \(dialect.quoteIdent(name)) (\"column1\" TEXT)")
            files[name] = url; delimiters[name] = delim
            return
        }
        let width = rows.map(\.count).max() ?? 0
        var header: [String]
        if hasHeader {
            header = rows.removeFirst()
        } else {
            header = []
        }
        header = CSVParser.uniqueNames(header, width: width)
        let types = CSVParser.inferTypes(rows, width: width)
        let name = tableName(for: url)
        let cols = zip(header, types).map { "\(dialect.quoteIdent($0)) \($1)" }.joined(separator: ", ")
        _ = try engine.execute("CREATE TABLE \(dialect.quoteIdent(name)) (\(cols))")
        let cells: [[String?]] = rows.map { r in (0..<width).map { i in i < r.count ? (r[i].isEmpty ? nil : r[i]) : nil } }
        try engine.insertRows(table: name, columns: header, rows: cells, types: types)
        files[name] = url
        delimiters[name] = delim
    }

    func databases() throws -> [String] { [currentDatabase] }
    func useDatabase(_ name: String) throws {}
    func tables(schema: String?) throws -> [TableRef] { try engine.tables(schema: nil).filter { $0.kind != .system } }
    func columns(of table: TableRef) throws -> [ColumnDef] { try engine.columns(of: table) }
    func indexes(of table: TableRef) throws -> [IndexDef] { try engine.indexes(of: table) }
    func ddl(of table: TableRef) throws -> String { try engine.ddl(of: table) }
    func send(_ sql: String) throws -> [ResultSet] { try engine.send(sql) }

    /// Writes a table back to its CSV file (or to `url`).
    func save(table: String, to url: URL? = nil) throws {
        guard let target = url ?? files[table] else { throw DBError("\(table) has no CSV file; use Export instead") }
        let rs = try engine.query("SELECT * FROM \(dialect.quoteIdent(table))")
        let delim = delimiters[table] ?? ","
        var out = ""
        if hasHeader { out += CSVParser.line(rs.columns.map(\.name), delimiter: delim) }
        for r in rs.rows { out += CSVParser.line(r.map { $0 ?? "" }, delimiter: delim) }
        try out.write(to: target, atomically: true, encoding: .utf8)
    }
}

enum CSVParser {
    static func detectDelimiter(_ text: String, fileExtension: String) -> Character {
        if fileExtension.lowercased() == "tsv" { return "\t" }
        let sample = text.prefix(20000).split(separator: "\n", maxSplits: 20, omittingEmptySubsequences: true).prefix(10)
        var best: Character = ","
        var bestScore = -1
        for cand in [",", ";", "\t", "|"] as [Character] {
            let counts = sample.map { line in line.filter { $0 == cand }.count }
            guard let first = counts.first, first > 0 else { continue }
            let consistent = counts.filter { $0 == first }.count
            let score = consistent * 100 + first
            if score > bestScore { bestScore = score; best = cand }
        }
        return best
    }

    /// RFC 4180 parsing: quoted fields, doubled quotes, newlines inside quotes, CRLF.
    static func parse(_ text: String, delimiter: Character) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        var iter = text.unicodeScalars.makeIterator()
        let d = delimiter.unicodeScalars.first!
        var pending: Unicode.Scalar? = nil
        var fieldStarted = false
        func next() -> Unicode.Scalar? {
            if let p = pending { pending = nil; return p }
            return iter.next()
        }
        while let c = next() {
            if inQuotes {
                if c == "\"" {
                    if let n = next() {
                        if n == "\"" { field.unicodeScalars.append("\"") } else { inQuotes = false; pending = n }
                    } else { inQuotes = false }
                } else {
                    field.unicodeScalars.append(c)
                }
                continue
            }
            switch c {
            case "\"" where field.isEmpty:
                inQuotes = true; fieldStarted = true
            case d:
                row.append(field); field = ""; fieldStarted = true
            case "\r":
                continue
            case "\n":
                row.append(field)
                if !(row.count == 1 && row[0].isEmpty && !fieldStarted) { rows.append(row) }
                row = []; field = ""; fieldStarted = false
            case "\u{FEFF}" where rows.isEmpty && row.isEmpty && field.isEmpty:
                continue
            default:
                field.unicodeScalars.append(c); fieldStarted = true
            }
        }
        if fieldStarted || !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }

    static func uniqueNames(_ header: [String], width: Int) -> [String] {
        var used = Set<String>()
        return (0..<width).map { i in
            var base = i < header.count ? header[i].trimmingCharacters(in: .whitespaces) : ""
            if base.isEmpty { base = "column\(i + 1)" }
            var name = base
            var n = 2
            while used.contains(name.lowercased()) { name = "\(base)_\(n)"; n += 1 }
            used.insert(name.lowercased())
            return name
        }
    }

    static func inferTypes(_ rows: [[String]], width: Int) -> [String] {
        (0..<width).map { i in
            var allInt = true, allNum = true, any = false
            for r in rows.prefix(5000) where i < r.count {
                let v = r[i]
                if v.isEmpty { continue }
                any = true
                if allInt && (Int64(v) == nil || (v.count > 1 && v.hasPrefix("0"))) { allInt = false }
                if allNum && Double(v) == nil { allNum = false }
                if !allInt && !allNum { break }
            }
            if !any { return "TEXT" }
            return allInt ? "INTEGER" : (allNum ? "REAL" : "TEXT")
        }
    }

    static func line(_ fields: [String], delimiter: Character) -> String {
        fields.map { f in
            if f.contains(delimiter) || f.contains("\"") || f.contains("\n") || f.contains("\r") {
                return "\"" + f.replacingOccurrences(of: "\"", with: "\"\"") + "\""
            }
            return f
        }.joined(separator: String(delimiter)) + "\n"
    }
}
