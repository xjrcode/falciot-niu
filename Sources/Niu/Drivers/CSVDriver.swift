import Foundation
import SQLite3

/// Opens a CSV file (or a folder of CSV files) as a database: each file becomes a table of an in-memory SQLite
/// database, so every SQL feature works on it. A change to a table that came from a file reaches the file in the same
/// operation: every statement runs through `run(_:_:)`, which learns from SQLite itself (an authorizer, at prepare
/// time) which tables it writes. A statement outside a transaction runs in a savepoint and the files are written
/// before it is released; in a transaction the files are written just before COMMIT. A file that cannot be written
/// (changed on disk since it was read, gone, read-only, a character its encoding lacks) undoes the change in the table
/// too, and the statement fails with the reason. The file keeps its delimiter, header row, encoding, byte order mark
/// and line breaks (`CSVFileFormat`), and is replaced atomically (a temporary file beside it, then a rename).
final class CSVDriver: SQLDriver, @unchecked Sendable {   // @unchecked: confined to its DBSession's queue (every call goes through `perform`, `close` or the keep-alive)
    let dialect = SQLDialect.sqlite
    let tap = QueryTap()
    /// Shares `tap`: what the engine runs (catalog queries, CREATE TABLE, the row loading) is logged once, as this
    /// connection's. `send` goes to the engine's `send`, so a statement is not recorded twice.
    private let engine: SQLiteDriver
    let path: String
    let delimiterOption: String
    let hasHeader: Bool
    let readOptions: CSVReadOptions
    private(set) var files: [String: URL] = [:]
    /// How each file is written, as it was read.
    private(set) var formats: [String: CSVFileFormat] = [:]
    private var log = CSVWriteLog()
    /// Tables whose next write may replace a file changed on disk (Overwrite, after `conflict`).
    private var overwrite: Set<String> = []
    /// The table whose file had changed on disk, when the last write was refused for that (see `takeConflict`).
    private var conflict: String?
    private var isFolder = false
    var currentDatabase: String { (path as NSString).lastPathComponent }

    init(config: ConnectionConfig) {
        path = (config.filePath as NSString).expandingTildeInPath
        delimiterOption = config.opt("csv.delimiter", "auto")
        hasHeader = config.opt("csv.header", "yes") != "no"
        readOptions = CSVReadOptions(config.options)
        engine = SQLiteDriver(path: ":memory:", tap: tap)
    }

    func connect() throws {
        close()
        var ready = false
        defer { if !ready { close() } }
        try engine.connect()
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            throw DBError("The file \(path) doesn't exist")
        }
        isFolder = isDir.boolValue
        let urls = isFolder ? try Self.files(inFolder: path) : [URL(fileURLWithPath: path)]
        if urls.isEmpty { throw DBError("The folder has no CSV files") }
        for url in urls { try load(url) }
        guard let db = engine.db else { throw DBError("The connection is closed") }
        let ctx = Unmanaged.passUnretained(log).toOpaque()
        sqlite3_set_authorizer(db, { ctx, code, a1, a2, _, _ in
            if let ctx { Unmanaged<CSVWriteLog>.fromOpaque(ctx).takeUnretainedValue().note(code, a1, a2) }
            return SQLITE_OK
        }, ctx)
        // A transaction that ends other than by COMMIT or END (RELEASE of its outermost savepoint) with tables not yet
        // written is turned into a rollback: the table never holds what its file does not.
        sqlite3_commit_hook(db, { ctx in
            guard let ctx else { return 0 }
            let log = Unmanaged<CSVWriteLog>.fromOpaque(ctx).takeUnretainedValue()
            if log.unwritten.isEmpty { return 0 }
            log.vetoed = true
            return 1
        }, ctx)
        log.recording = true
        engine.statementRunner = { [unowned self] s, step in try self.run(s, step) }
        ready = true
    }

    func close() {
        engine.statementRunner = nil
        engine.close()
        log = CSVWriteLog()
        files.removeAll()
        formats.removeAll()
        overwrite.removeAll()
        conflict = nil
    }

    static func files(inFolder path: String) throws -> [URL] {
        try FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: path), includingPropertiesForKeys: nil)
            .filter { ["csv", "tsv", "txt"].contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func tableName(for url: URL) -> String {
        var base = url.deletingPathExtension().lastPathComponent
        base = base.replacingOccurrences(of: " ", with: "_")
        var name = base
        var i = 2
        while files[name] != nil { name = "\(base)_\(i)"; i += 1 }
        return name
    }

    /// Reads `url` into a table (`fixedName`, or one made from the file's name) and notes how the file is written.
    private func load(_ url: URL, as fixedName: String? = nil) throws {
        let data = try Data(contentsOf: url)
        var format = CSVFileFormat(delimiter: ",")
        let text: String
        if let t = String(data: data, encoding: .utf8) {
            text = t
        } else if let t = String(data: data, encoding: .isoLatin1) {
            text = t
            format.latin1 = true
        } else {
            throw DBError("Can't read \(url.lastPathComponent) as text")
        }
        format.bom = data.starts(with: [0xEF, 0xBB, 0xBF])
        if let lf = data.firstIndex(of: 0x0A) { format.crlf = lf > data.startIndex && data[data.index(before: lf)] == 0x0D }
        format.finalLineBreak = data.isEmpty || data.last == 0x0A
        format.delimiter = CSVParser.delimiter(delimiterOption, text, fileExtension: url.pathExtension)
        let name = fixedName ?? tableName(for: url)
        var rows = CSVParser.parse(text, delimiter: format.delimiter)
        if rows.isEmpty {
            _ = try engine.execute("CREATE TABLE \(dialect.quoteIdent(name)) (\"column1\" TEXT)")
            format.names = ["column1"]
        } else {
            let width = rows.map(\.count).max() ?? 0
            let header = hasHeader ? rows.removeFirst() : []
            format.names = CSVParser.uniqueNames(header, width: width)
            if hasHeader { format.header = header }
            let kinds = readOptions.columns[isFolder ? url.lastPathComponent : ""] ?? [:]
            let read = CSVColumnReader.read(rows, names: format.names, options: readOptions, kinds: kinds)
            let cols = zip(format.names, read).map { "\(dialect.quoteIdent($0)) \($1.type)" }.joined(separator: ", ")
            _ = try engine.execute("CREATE TABLE \(dialect.quoteIdent(name)) (\(cols))")
            let cells: [[String?]] = rows.map { r in
                read.indices.map { i in i < r.count && !r[i].isEmpty ? read[i].value(r[i]) : nil }
            }
            try engine.insertRows(table: name, columns: format.names, rows: cells, types: read.map(\.type))
            format.columns = read.map(\.format)
            for i in read.indices where read[i].chosen { try keepOriginals(&format.columns[i], of: i, rows, table: name, names: format.names) }
            format.current = format.names
        }
        format.stamp = CSVFileStamp.of(url.resolvingSymlinksInPath())
        files[name] = url
        formats[name] = format
    }

    /// Notes the cells of a column read as the person chose that `format` would write another way, with the value the
    /// table gives back for them (the row ids of a table just filled are its rows' numbers).
    private func keepOriginals(_ format: inout CSVColumnFormat, of i: Int, _ rows: [[String]], table: String, names: [String]) throws {
        let column = dialect.quoteIdent(names[i])
        guard let rs = try engine.send("SELECT \(column) FROM \(dialect.quoteIdent(table)) NOT INDEXED").last else { return }
        for (n, r) in rs.rows.enumerated() where n < rows.count && i < rows[n].count {
            guard let value = r.first ?? nil, format.text(value) != rows[n][i] else { continue }
            format.originals[Int64(n + 1)] = CSVColumnFormat.Original(value: value, text: rows[n][i])
        }
    }

    func databases() throws -> [String] { [currentDatabase] }
    func useDatabase(_ name: String) throws {}
    func tables(schema: String?) throws -> [TableRef] { try engine.tables(schema: nil).filter { $0.kind != .system } }
    func columns(of table: TableRef) throws -> [ColumnDef] { try engine.columns(of: table) }
    func indexes(of table: TableRef) throws -> [IndexDef] { try engine.indexes(of: table) }
    func ddl(of table: TableRef) throws -> String { try engine.ddl(of: table) }
    func send(_ sql: String) throws -> [ResultSet] { try engine.send(sql) }

    // MARK: writing back

    /// The table whose file had changed on disk when the last write was refused for that, once (the caller offers
    /// Overwrite or Reload). Cleared by the next statement that writes a file's table.
    func takeConflict() -> String? {
        defer { conflict = nil }
        return conflict
    }

    /// The next write of `table` may replace its file even though it changed on disk.
    func allowOverwrite(_ table: String) { overwrite.insert(table) }

    /// Reads `table`'s file again, in place of what the table holds.
    func reload(table: String) throws {
        guard let url = files[table] else { throw DBError(String(format: L("%@ has no file to read."), table)) }
        log.recording = false
        defer { log.recording = true; _ = log.take() }
        _ = try engine.execute("DROP TABLE IF EXISTS \(dialect.quoteIdent(table))")
        files[table] = nil
        formats[table] = nil
        overwrite.remove(table)
        try load(url, as: table)
    }

    /// Every statement of the connection passes through here (SQLiteDriver.statementRunner).
    private func run(_ s: OpaquePointer, _ step: () throws -> Void) throws {
        guard let db = engine.db else { try step(); return }
        var noted = log.take()
        let tables = noted.tables.filter { files[$0] != nil }
        if !tables.isEmpty || noted.commit { conflict = nil }
        if noted.commit && sqlite3_get_autocommit(db) == 0 {
            // COMMIT or END: the files first. One that cannot be written undoes the transaction.
            let pending = log.unwritten
            log.unwritten = []
            do { try writeBack(pending) } catch {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                throw error
            }
            try step()
            unlinkGone(pending)
            return
        }
        guard !tables.isEmpty else {
            do { try step() } catch { throw vetoed(error) }
            if sqlite3_get_autocommit(db) != 0 { log.unwritten = [] }
            return
        }
        let before = sqlite3_total_changes(db)
        if sqlite3_get_autocommit(db) == 0 {
            try step()
            noted.merge(log.take())
            if noted.ddl || sqlite3_total_changes(db) != before { log.unwritten.formUnion(noted.tables.filter { files[$0] != nil }) }
            return
        }
        // Outside a transaction: in a savepoint of its own, released once the files are written.
        sqlite3_exec(db, "SAVEPOINT niu_csv_write", nil, nil, nil)
        var written: Set<String> = []
        do {
            try step()
            noted.merge(log.take())
            if noted.ddl || sqlite3_total_changes(db) != before {
                written = noted.tables.filter { files[$0] != nil }
                try writeBack(written)
            }
        } catch {
            sqlite3_exec(db, "ROLLBACK TO niu_csv_write; RELEASE niu_csv_write", nil, nil, nil)
            throw error
        }
        sqlite3_exec(db, "RELEASE niu_csv_write", nil, nil, nil)
        unlinkGone(written)
    }

    private func vetoed(_ error: Error) -> Error {
        guard log.vetoed else { return error }
        log.vetoed = false
        log.unwritten = []
        return DBError(L("A change to a CSV table reaches its file when its transaction ends with COMMIT; this one ended another way, so it was undone."))
    }

    private func exists(_ table: String) -> Bool {
        let rs = try? engine.send("SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = \(dialect.literal(table))").last
        return !(rs?.rows.isEmpty ?? true)
    }

    /// A table dropped or renamed by SQL is no longer tied to its file (the file stays as it was).
    private func unlinkGone(_ tables: Set<String>) {
        for t in tables where files[t] != nil && !exists(t) {
            files[t] = nil
            formats[t] = nil
        }
    }

    /// The file's bytes for what `table` holds now, written as the file was.
    func render(_ table: String) throws -> Data {
        guard let f = formats[table] else { throw DBError(String(format: L("%@ has no file to read."), table)) }
        guard var rs = try engine.send("SELECT * FROM \(dialect.quoteIdent(table)) NOT INDEXED").last else { return Data() }
        let names = rs.columns.map(\.name)
        let columns = f.columns(for: names)
        // The row ids, for the cells kept as they were (none when the table no longer has them, or hides them).
        var ids: [Int64?] = []
        if columns.contains(where: { !$0.originals.isEmpty }), !names.contains(where: { $0.lowercased() == "_rowid_" }),
           let with = try? engine.send("SELECT _rowid_, * FROM \(dialect.quoteIdent(table)) NOT INDEXED").last {
            ids = with.rows.map { $0.first.flatMap { $0 }.flatMap { Int64($0) } }
            rs.rows = with.rows.map { Array($0.dropFirst()) }
        }
        var lines: [String] = []
        if hasHeader { lines.append(CSVParser.record(names == f.names ? (f.header ?? names) : names, delimiter: f.delimiter)) }
        for (n, r) in rs.rows.enumerated() {
            let id = n < ids.count ? ids[n] : nil
            let values = r.enumerated().map { i, v in v.map { i < columns.count ? columns[i].text($0, row: id) : $0 } ?? "" }
            lines.append(CSVParser.record(values, delimiter: f.delimiter))
        }
        let eol = f.crlf ? "\r\n" : "\n"
        var text = lines.joined(separator: eol)
        if !lines.isEmpty && f.finalLineBreak { text += eol }
        if f.latin1 {
            guard let d = text.data(using: .isoLatin1) else {
                let bad = text.first { String($0).data(using: .isoLatin1) == nil }.map(String.init) ?? "?"
                throw DBError(String(format: L("%@ is in Latin-1 (ISO 8859-1), which has no “%@”, so it was not written and the change was undone."),
                                     files[table]?.lastPathComponent ?? table, bad))
            }
            return d
        }
        return (f.bom ? Data([0xEF, 0xBB, 0xBF]) : Data()) + Data(text.utf8)
    }

    /// A column renamed, added or removed: the ones that stay keep how they are written.
    private func followColumns(_ table: String) {
        guard let f = formats[table], let names = (try? engine.columns(of: TableRef(schema: nil, name: table)))?.map(\.name), names != f.current else { return }
        formats[table]?.columns = f.columns(for: names)
        formats[table]?.current = names
    }

    /// Writes the files of `tables` (those still there and tied to one), all or none: every file is checked and its
    /// temporary copy written before the first one is replaced.
    private func writeBack(_ tables: Set<String>) throws {
        let fm = FileManager.default
        var plans: [(table: String, target: URL, data: Data)] = []
        for t in tables.sorted() {
            guard let url = files[t], let f = formats[t], exists(t) else { continue }
            let target = url.resolvingSymlinksInPath()
            let data = try render(t)
            let name = url.lastPathComponent
            guard let now = CSVFileStamp.of(target) else {
                throw DBError(String(format: L("%@ is no longer there, so it was not written and the change was undone."), name))
            }
            // Already what it would become: nothing to write (whoever changed it on disk changed it the same way).
            if (try? Data(contentsOf: target)) == data {
                formats[t]?.stamp = now
                followColumns(t)
                overwrite.remove(t)
                continue
            }
            if now != f.stamp && !overwrite.contains(t) {
                conflict = t
                throw DBError(String(format: L("%@ was changed on disk after Niu read it, so it was not written and the change was undone. Connect again to read the file as it is now."), name))
            }
            guard fm.isWritableFile(atPath: target.path) else {
                throw DBError(String(format: L("%@ is read-only, so it was not written and the change was undone."), name))
            }
            plans.append((t, target, data))
        }
        var temps: [URL] = []
        do {
            for p in plans {
                let tmp = p.target.deletingLastPathComponent()
                    .appendingPathComponent(".\(p.target.lastPathComponent).niu-\(UUID().uuidString.prefix(8)).tmp")
                try p.data.write(to: tmp, options: .withoutOverwriting)
                temps.append(tmp)
                // The file's extended attributes (Finder tags) and ACL, then its permissions, go on to the new one.
                _ = copyfile(p.target.path, tmp.path, nil, copyfile_flags_t(COPYFILE_ACL | COPYFILE_XATTR))
                if let mode = try fm.attributesOfItem(atPath: p.target.path)[.posixPermissions] {
                    try fm.setAttributes([.posixPermissions: mode], ofItemAtPath: tmp.path)
                }
            }
        } catch {
            for t in temps { try? fm.removeItem(at: t) }
            let name = plans[min(temps.count, plans.count - 1)].target.lastPathComponent
            throw DBError(String(format: L("%@ could not be written (%@), so the change was undone."), name, error.localizedDescription))
        }
        var done: [String] = []
        for (p, tmp) in zip(plans, temps) {
            if rename(tmp.path, p.target.path) != 0 {
                let reason = String(cString: strerror(errno))
                for t in temps.dropFirst(done.count) { try? fm.removeItem(at: t) }
                if done.isEmpty {
                    throw DBError(String(format: L("%@ could not be written (%@), so the change was undone."), p.target.lastPathComponent, reason))
                }
                throw DBError(String(format: L("%@ were written, but %@ could not be (%@): the change was undone in the tables, so those files now differ from them."),
                                     done.joined(separator: ", "), p.target.lastPathComponent, reason))
            }
            done.append(p.target.lastPathComponent)
            formats[p.table]?.stamp = CSVFileStamp.of(p.target)
            followColumns(p.table)
            overwrite.remove(p.table)
        }
    }
}

/// How a CSV file is written, as it was read: kept so that writing it back changes only what the table changed.
struct CSVFileFormat: Equatable, Sendable {
    var delimiter: Character
    /// Read as Latin-1 (it was not UTF-8); written in it too, or not at all.
    var latin1 = false
    /// Began with a UTF-8 byte order mark.
    var bom = false
    /// Its first line ended with CR LF.
    var crlf = false
    /// Ended with a line break.
    var finalLineBreak = true
    /// The header row as it was in the file (nil: no header row, or an empty file).
    var header: [String]?
    /// The column names made from it; while the table's columns are these, the header row is written as it was.
    var names: [String] = []
    /// How each column of `current` is written: its decimals, separators, sign or date order.
    var columns: [CSVColumnFormat] = []
    /// The table's columns when the file was last read or written (`names` until one is added, renamed or removed).
    var current: [String] = []
    /// The file as last read or written: a different one on disk means another program changed it.
    var stamp: CSVFileStamp?

    /// The formats of `columns` for the table's columns as they are now: by name, or by place for one renamed (its old
    /// name gone and its new one unknown).
    func columns(for names: [String]) -> [CSVColumnFormat] {
        if names == current { return columns }
        let known = Dictionary(zip(current, columns), uniquingKeysWith: { a, _ in a }), now = Set(names)
        return names.enumerated().map { i, n in
            if let f = known[n] { return f }
            return i < current.count && !now.contains(current[i]) ? columns[i] : CSVColumnFormat()
        }
    }
}

struct CSVFileStamp: Equatable, Sendable {
    let modified: Date
    let size: Int

    static func of(_ url: URL) -> CSVFileStamp? {
        guard let a = try? FileManager.default.attributesOfItem(atPath: url.path),
              let m = a[.modificationDate] as? Date, let n = a[.size] as? NSNumber else { return nil }
        return CSVFileStamp(modified: m, size: n.intValue)
    }
}

/// What SQLite's authorizer reports while statements are prepared: the tables they write. Used on the session's queue
/// only (the authorizer and the commit hook run within the calls made there).
final class CSVWriteLog: @unchecked Sendable {
    struct Noted {
        var tables: Set<String> = []
        /// ALTER, CREATE or DROP TABLE: the file changes even with no row changed.
        var ddl = false
        var commit = false
        mutating func merge(_ o: Noted) {
            tables.formUnion(o.tables)
            ddl = ddl || o.ddl
            commit = commit || o.commit
        }
    }
    var recording = false
    private var noted = Noted()
    /// Tables of files changed in the open transaction and not written yet.
    var unwritten: Set<String> = []
    /// The commit hook turned a commit into a rollback.
    var vetoed = false

    func take() -> Noted {
        defer { noted = Noted() }
        return noted
    }

    func note(_ code: Int32, _ a1: UnsafePointer<CChar>?, _ a2: UnsafePointer<CChar>?) {
        guard recording else { return }
        switch code {
        case SQLITE_INSERT, SQLITE_UPDATE, SQLITE_DELETE:
            if let a1 { noted.tables.insert(String(cString: a1)) }
        case SQLITE_CREATE_TABLE, SQLITE_DROP_TABLE:
            if let a1 { noted.tables.insert(String(cString: a1)); noted.ddl = true }
        case SQLITE_ALTER_TABLE:
            if let a2 { noted.tables.insert(String(cString: a2)); noted.ddl = true }
        case SQLITE_TRANSACTION:
            if let a1, String(cString: a1) == "COMMIT" { noted.commit = true }
        default: break
        }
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

    /// The delimiter an option names ("auto": detected).
    static func delimiter(_ option: String, _ text: String, fileExtension: String) -> Character {
        switch option {
        case "tab", "\\t": return "\t"
        case "auto", "": return detectDelimiter(text, fileExtension: fileExtension)
        default: return option.first ?? ","
        }
    }

    /// RFC 4180 parsing: quoted fields, doubled quotes, newlines inside quotes, CRLF.
    static func parse(_ text: String, delimiter: Character) -> [[String]] {
        // Read as UTF-8 bytes (the delimiter, quotes and line breaks are ASCII, so a field never splits a letter),
        // the same steps as `parseScalars`, five times faster.
        guard delimiter.unicodeScalars.count == 1, let d = delimiter.asciiValue else { return parseScalars(text, delimiter: delimiter) }
        var text = text
        return text.withUTF8 { parseBytes($0, delimiter: d) }
    }

    private static func parseBytes(_ b: UnsafeBufferPointer<UInt8>, delimiter d: UInt8) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field: [UInt8] = []
        field.reserveCapacity(256)
        var inQuotes = false, fieldStarted = false
        func take() -> String { defer { field.removeAll(keepingCapacity: true) }; return String(decoding: field, as: UTF8.self) }
        let n = b.count
        var i = 0
        while i < n {
            let c = b[i]
            i += 1
            if inQuotes {
                if c == 34 {
                    if i < n {
                        if b[i] == 34 { field.append(34); i += 1 } else { inQuotes = false }
                    } else { inQuotes = false }
                } else {
                    field.append(c)
                }
                continue
            }
            switch c {
            case 34 where field.isEmpty:
                inQuotes = true; fieldStarted = true
            case d:
                row.append(take()); fieldStarted = true
            case 13:
                continue
            case 10:
                row.append(take())
                if !(row.count == 1 && row[0].isEmpty && !fieldStarted) { rows.append(row) }
                let width = row.count
                row = []; row.reserveCapacity(width); fieldStarted = false
            case 0xEF where i + 1 < n && b[i] == 0xBB && b[i + 1] == 0xBF && rows.isEmpty && row.isEmpty && field.isEmpty:
                i += 2   // a byte order mark at the start
            default:
                field.append(c); fieldStarted = true
            }
        }
        if fieldStarted || !field.isEmpty || !row.isEmpty {
            row.append(take())
            rows.append(row)
        }
        return rows
    }

    /// `parse` scalar by scalar, for a delimiter outside ASCII.
    static func parseScalars(_ text: String, delimiter: Character) -> [[String]] {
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
        var nextSuffix: [String: Int] = [:]
        return (0..<width).map { i in
            var base = i < header.count ? header[i].trimmingCharacters(in: .whitespaces) : ""
            if base.isEmpty { base = "column\(i + 1)" }
            let key = base.lowercased()
            if used.insert(key).inserted { return base }
            var n = nextSuffix[key] ?? 2
            while !used.insert("\(key)_\(n)").inserted { n += 1 }
            nextSuffix[key] = n + 1
            return "\(base)_\(n)"
        }
    }

    /// A column is a number only when every value in it, in every row, is written back as it was, so that a file
    /// keeps its numbers ("007", "+5" or "1e3" make the column TEXT). INTEGER: whole numbers; REAL: decimals as the
    /// table gives them back ("12.5", "3.0"), or all with the same number of decimals ("84.80", "59.00": `decimals`,
    /// written with them again); NUMERIC: whole numbers with decimals that are not whole ("3" and "4.5"; not "4.0",
    /// which NUMERIC would keep as 4).
    /// Numbers written another way ("1.234,50") come here plain (`CSVColumnReader`).
    static func inferType(_ rows: [[String]], column i: Int) -> (type: String, decimals: Int?) {
        var allInt = true, allReal = true, allNumeric = true, any = false
        var places: Int?? = .none   // not seen yet; .some(nil): not the same for every value
        for r in rows where i < r.count {
            let v = r[i]
            if v.isEmpty { continue }
            any = true
            let n = Double(v).flatMap { $0.isFinite ? $0 : nil }
            let int = Int64(v).map { String($0) == v } ?? false
            let real = n.map { String($0) == v } ?? false
            if !int { allInt = false }
            if !real { allReal = false }
            if !(int || (real && n.map { $0 != $0.rounded() } ?? false)) { allNumeric = false }
            if places != .some(nil) {
                let d = v.split(separator: ".", omittingEmptySubsequences: false)
                let fits = d.count == 2 && !d[1].isEmpty && n.map { fixed(String($0), d[1].count) == v } ?? false
                places = fits && (places == .none || places == .some(d[1].count)) ? .some(d[1].count) : .some(nil)
            }
            if !allInt && !allReal && !allNumeric && places == .some(nil) { break }
        }
        if !any { return ("TEXT", nil) }
        if allInt { return ("INTEGER", nil) }
        if case .some(.some(let d)) = places { return ("REAL", d) }
        return (allReal ? "REAL" : (allNumeric ? "NUMERIC" : "TEXT"), nil)
    }

    /// A number written with `places` decimals, when that reads back as the same number ("84.8" → "84.80"); anything
    /// else as it is (a value typed with more decimals is never rounded).
    static func fixed(_ value: String, _ places: Int?) -> String {
        guard let places, let x = Double(value), x.isFinite else { return value }
        let s = String(format: "%.\(places)f", x)
        return Double(s) == x ? s : value
    }

    /// A value as a field: quoted only when it holds the delimiter, a quote or a line break.
    static func field(_ f: String, delimiter: Character) -> String {
        let d = delimiter.unicodeScalars.first
        guard f.unicodeScalars.contains(where: { $0 == "\"" || $0 == "\n" || $0 == "\r" || $0 == d }) else { return f }
        return "\"" + f.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }

    /// A row as a line, without its line break. A row of one empty value is `""`: an empty line is not read as a row.
    static func record(_ fields: [String], delimiter: Character) -> String {
        if fields.count == 1 && fields[0].isEmpty { return "\"\"" }
        return fields.map { field($0, delimiter: delimiter) }.joined(separator: String(delimiter))
    }

    static func line(_ fields: [String], delimiter: Character) -> String {
        fields.map { field($0, delimiter: delimiter) }.joined(separator: String(delimiter)) + "\n"
    }
}
