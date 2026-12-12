import Foundation

// Import CSV… of a table tab: the file's encoding, delimiter, quote and header guessed from its first bytes (and
// changeable), its columns mapped to the table's, every cell turned into a typed literal, and the rows inserted,
// updated by key or upserted in the engine's own way, in one transaction or committed every N rows. Pure parts (sniffing,
// mapping, conversion, statements) are what the self-test runs; `TableImportJob.execute` runs on a session's queue.

// MARK: - Encodings

enum CSVEncoding: String, CaseIterable, Sendable {
    case utf8, utf16LE, utf16BE, latin1

    var title: String {
        switch self {
        case .utf8: return "UTF-8"
        case .utf16LE: return "UTF-16 LE"
        case .utf16BE: return "UTF-16 BE"
        case .latin1: return L("Latin-1 (Windows-1252)")
        }
    }
}

/// Turns blocks of a file in `encoding` into UTF-8 for `CSVRowReader`, a block at a time (a UTF-16 unit or surrogate
/// pair split between blocks is carried over).
struct CSVTranscoder {
    let encoding: CSVEncoding
    private var carry: [UInt8] = []

    init(_ encoding: CSVEncoding) { self.encoding = encoding }

    /// Windows-1252 for 0x80…0xFF (ISO 8859-1 for the five bytes it leaves undefined), as UTF-8.
    private static let latin1: [[UInt8]] = (0..<256).map { b in
        if b < 0x80 { return [UInt8(b)] }
        let s = String(bytes: [UInt8(b)], encoding: .windowsCP1252) ?? String(bytes: [UInt8(b)], encoding: .isoLatin1) ?? "\u{FFFD}"
        return Array(s.utf8)
    }

    mutating func utf8<C: Collection>(_ bytes: C) -> [UInt8] where C.Element == UInt8 {
        switch encoding {
        case .utf8:
            return Array(bytes)
        case .latin1:
            var out: [UInt8] = []
            out.reserveCapacity(bytes.count + bytes.count / 8)
            for b in bytes { if b < 0x80 { out.append(b) } else { out += Self.latin1[Int(b)] } }
            return out
        case .utf16LE, .utf16BE:
            var all = carry
            all.append(contentsOf: bytes)
            var units: [UInt16] = []
            units.reserveCapacity(all.count / 2)
            var i = 0
            while i + 1 < all.count {
                let u = encoding == .utf16LE ? UInt16(all[i]) | UInt16(all[i + 1]) << 8 : UInt16(all[i]) << 8 | UInt16(all[i + 1])
                units.append(u)
                i += 2
            }
            carry = Array(all[i...])
            // A high surrogate at the end waits for its pair.
            if let last = units.last, (0xD800...0xDBFF).contains(last) {
                units.removeLast()
                let b = encoding == .utf16LE ? [UInt8(last & 0xFF), UInt8(last >> 8)] : [UInt8(last >> 8), UInt8(last & 0xFF)]
                carry = b + carry
            }
            return Array(String(decoding: units, as: UTF16.self).utf8)
        }
    }

    /// What is left at the end (an odd byte or a lone surrogate) as U+FFFD.
    mutating func finish() -> [UInt8] {
        defer { carry = [] }
        return carry.isEmpty ? [] : Array("\u{FFFD}".utf8)
    }
}

// MARK: - Format detection

struct CSVImportSettings: Sendable, Equatable {
    var encoding = CSVEncoding.utf8
    var delimiter: Character = ","
    var quote: Character = "\""
    var hasHeader = true
    /// Decimal and floating-point cells written with a comma (`1.234,5`).
    var decimalComma = false
    /// An unquoted cell that is the text NULL means NULL.
    var nullText = true
}

enum CSVSniffer {
    /// UTF-8 or UTF-16 by their byte order mark, UTF-16 without one by its zero bytes, UTF-8 when the bytes are valid
    /// UTF-8, Latin-1 otherwise.
    static func encoding(_ b: [UInt8]) -> CSVEncoding {
        if b.starts(with: [0xEF, 0xBB, 0xBF]) { return .utf8 }
        if b.starts(with: [0xFF, 0xFE]) { return .utf16LE }
        if b.starts(with: [0xFE, 0xFF]) { return .utf16BE }
        let sample = b.prefix(4096)
        if sample.count >= 4 {
            var even = 0, odd = 0
            for (i, x) in sample.enumerated() where x == 0 { if i % 2 == 0 { even += 1 } else { odd += 1 } }
            let half = sample.count / 2
            if odd * 10 > half * 3 && even * 10 < half { return .utf16LE }
            if even * 10 > half * 3 && odd * 10 < half { return .utf16BE }
        }
        // The sample may end in the middle of a character: up to three bytes at the end are left out of the check.
        for cut in 0...min(3, b.count) where String(validating: b.dropLast(cut), as: UTF8.self) != nil { return .utf8 }
        return .latin1
    }

    /// The sample as text in `encoding`.
    static func text(_ b: [UInt8], _ e: CSVEncoding) -> String {
        var t = CSVTranscoder(e)
        var u = t.utf8(b)
        u += t.finish()
        return String(decoding: u, as: UTF8.self)
    }

    /// `"` unless the sample quotes with `'` (a `'` right after a delimiter or at a line start, and no `"` there).
    static func quote(_ text: String, delimiter: Character) -> Character {
        var double = 0, single = 0
        var prev: Character = "\n"
        for c in text.prefix(20000) {
            if prev == delimiter || prev == "\n" || prev == "\r" {
                if c == "\"" { double += 1 } else if c == "'" { single += 1 }
            }
            prev = c
        }
        return single > 0 && double == 0 ? "'" : "\""
    }

    /// Whether the first row is a header: one of its cells names a table column, or none of them is a number.
    static func hasHeader(_ first: [String], columns: [String]) -> Bool {
        let names = Set(columns.map { CSVMapping.normalised($0) })
        if first.contains(where: { names.contains(CSVMapping.normalised($0)) }) { return true }
        return !first.contains { looksLikeValue($0) }
    }

    private static func looksLikeValue(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return false }
        return DumpLiteral.isPlainNumber(t) || SQLValue.isDate(t) || SQLValue.isTimestamp(t) || SQLValue.isUUID(t)
    }

    /// Every setting guessed from the first bytes of a file.
    static func sniff(_ sample: [UInt8], fileExtension: String, columns: [String]) -> CSVImportSettings {
        var s = CSVImportSettings()
        s.encoding = encoding(sample)
        let text = self.text(sample, s.encoding)
        s.delimiter = CSVParser.detectDelimiter(text, fileExtension: fileExtension)
        s.quote = quote(text, delimiter: s.delimiter)
        let rows = (try? CSVImportFile.rows(utf8: Array(text.utf8), settings: s, limit: 2)) ?? []
        if let first = rows.first { s.hasHeader = hasHeader(first.fields.map(\.text), columns: columns) }
        return s
    }
}

// MARK: - Reading

enum CSVImportFile {
    /// Rows of UTF-8 text already in memory (sniffing), at most `limit`.
    static func rows(utf8: [UInt8], settings: CSVImportSettings, limit: Int) throws -> [CSVRowReader.Row] {
        var r = CSVRowReader(delimiter: settings.delimiter, quote: settings.quote)
        var out: [CSVRowReader.Row] = []
        r.feed(utf8, into: &out)
        if out.count < limit { try? r.finish(into: &out) }
        return Array(out.prefix(limit))
    }

    /// The first rows of a file (the header among them when there is one), reading no more than 8 MB.
    static func preview(_ url: URL, settings: CSVImportSettings, limit: Int) throws -> [CSVRowReader.Row] {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var t = CSVTranscoder(settings.encoding)
        var r = CSVRowReader(delimiter: settings.delimiter, quote: settings.quote)
        var out: [CSVRowReader.Row] = []
        var read = 0
        while out.count < limit, read < 8 << 20 {
            guard let chunk = try h.read(upToCount: 256 << 10), !chunk.isEmpty else {
                r.feed(t.finish(), into: &out)
                try r.finish(into: &out)
                break
            }
            read += chunk.count
            r.feed(t.utf8(chunk), into: &out)
        }
        return Array(out.prefix(limit))
    }

    static func sample(_ url: URL, bytes: Int = 64 << 10) -> [UInt8] {
        guard let h = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? h.close() }
        return Array((try? h.read(upToCount: bytes)) ?? Data())
    }
}

// MARK: - Mapping

enum CSVMapping {
    /// Lower case, without spaces, underscores, hyphens and dots: `Customer ID` matches `customer_id`.
    static func normalised(_ s: String) -> String {
        s.lowercased().filter { !($0.isWhitespace || $0 == "_" || $0 == "-" || $0 == ".") }
    }

    /// The table column of each CSV column (nil: skipped). With a header: by name, exact first, then ignoring case,
    /// then normalised; each table column used once. Without one: by position.
    static func automatic(header: [String]?, count: Int, columns: [String]) -> [String?] {
        guard let header else { return (0..<count).map { $0 < columns.count ? columns[$0] : nil } }
        var out = [String?](repeating: nil, count: count)
        var used = Set<String>()
        let passes: [(String) -> String] = [{ $0 }, { $0.lowercased() }, normalised]
        for f in passes {
            for i in 0..<count where out[i] == nil && i < header.count {
                let key = f(header[i].trimmingCharacters(in: .whitespaces))
                if let c = columns.first(where: { !used.contains($0) && f($0) == key }) { out[i] = c; used.insert(c) }
            }
        }
        return out
    }
}

// MARK: - Plan and conversion

enum ImportMode: String, CaseIterable, Sendable {
    case insert, update, upsert

    var title: String {
        switch self {
        case .insert: return L("Insert")
        case .update: return L("Update")
        case .upsert: return L("Upsert")
        }
    }
}

/// A table column fed from a CSV column.
struct ImportTarget: Sendable, Equatable {
    var csvIndex: Int
    var name: String
    var typeName: String
    /// An empty cell means NULL; otherwise the empty string.
    var emptyIsNull: Bool
}

struct ImportIssue: Error, Sendable, Equatable {
    var line: Int
    var column: String
    var value: String
    var message: String
}

struct ImportPlan: Sendable, Equatable {
    var url: URL
    var settings: CSVImportSettings
    var targets: [ImportTarget]
    var mode: ImportMode
    var keys: [String]
    var dialect: SQLDialect
    var kind: DBKind
    var table: TableRef
    /// All or nothing; otherwise committed every `commitEvery` rows, going on past rows that fail.
    var oneTransaction = true
    var commitEvery = 1000

    var keyTargets: [ImportTarget] { keys.compactMap { k in targets.first { $0.name == k } } }
    var setTargets: [ImportTarget] { targets.filter { !keys.contains($0.name) } }

    /// Why the plan can't run, in plain words, or nil.
    var problem: String? {
        if kind == .csv { return L("A CSV connection's tables are its files: importing into them is not available.") }
        if targets.isEmpty { return L("Map at least one CSV column to a column of the table.") }
        if kind == .bigquery && mode != .insert { return L("BigQuery imports insert rows only.") }
        if mode != .insert {
            if keys.isEmpty { return L("Choose the key columns that find each row.") }
            if keyTargets.count != keys.count { return L("Every key column must be fed from a CSV column.") }
            if mode == .update && setTargets.isEmpty { return L("Map at least one column besides the key: it is what the update changes.") }
        }
        return nil
    }

    var hasTransactions: Bool { PendingApply.transaction(for: kind) != nil }
}

/// Turns CSV rows into one literal per target column, or the issue of the first cell that does not read.
struct ImportConverter: Sendable {
    let plan: ImportPlan
    private let classes: [SQLTypeClass]

    init(_ plan: ImportPlan) {
        self.plan = plan
        classes = plan.targets.map { SQLTypeClass.of($0.typeName, dialect: plan.dialect) }
    }

    func convert(_ row: CSVRowReader.Row) -> Result<[String], ImportIssue> {
        var out: [String] = []
        out.reserveCapacity(plan.targets.count)
        for (i, t) in plan.targets.enumerated() {
            let f = t.csvIndex < row.fields.count ? row.fields[t.csvIndex] : CSVRowReader.Field(text: "", quoted: false)
            do { out.append(try literal(f, t, classes[i])) } catch {
                return .failure(ImportIssue(line: row.line, column: t.name, value: f.text, message: error.localizedDescription))
            }
        }
        return .success(out)
    }

    /// An empty cell: NULL or the empty string as the column says (a text column's quoted `""` is always the empty
    /// string). The text NULL, unquoted, is NULL when the settings say so. Anything else is a typed literal; dates and
    /// times are left to the server to read.
    func literal(_ f: CSVRowReader.Field, _ t: ImportTarget, _ c: SQLTypeClass) throws -> String {
        let d = plan.dialect
        if f.text.isEmpty {
            if c.isTextLike && (f.quoted || !t.emptyIsNull) { return d.literal("") }
            if t.emptyIsNull { return "NULL" }
            return try SQLValue.literal("", type: c, typeName: t.typeName, dialect: d, options: options)
        }
        if plan.settings.nullText && !f.quoted && f.text == "NULL" { return "NULL" }
        return try SQLValue.literal(f.text, type: c, typeName: t.typeName, dialect: d, options: options)
    }

    private var options: SQLValue.Options { SQLValue.Options(decimalComma: plan.settings.decimalComma, strict: false) }
}

// MARK: - Statements

enum ImportSQL {
    static func insert(_ t: TableRef, columns: [String], rows: [[String]], dialect d: SQLDialect) -> String {
        let names = columns.map { d.quoteIdent($0) }.joined(separator: ", ")
        let values = rows.map { "(" + $0.joined(separator: ", ") + ")" }.joined(separator: ",\n")
        return "INSERT INTO \(d.qualified(t)) (\(names)) VALUES\n\(values)"
    }

    static func keyCondition(_ keys: [(String, String)], dialect d: SQLDialect) -> String {
        keys.map { "\(d.quoteIdent($0.0)) = \($0.1)" }.joined(separator: " AND ")
    }

    static func update(_ t: TableRef, set: [(String, String)], keys: [(String, String)], dialect d: SQLDialect) -> String {
        let sets = set.map { "\(d.quoteIdent($0.0)) = \($0.1)" }.joined(separator: ", ")
        return "UPDATE \(d.qualified(t)) SET \(sets) WHERE \(keyCondition(keys, dialect: d))"
    }

    /// The engine's own upsert of `rows`: ON CONFLICT (PostgreSQL, SQLite), ON DUPLICATE KEY UPDATE (MySQL, MariaDB),
    /// MERGE (SQL Server). Nil where there is none (BigQuery, here).
    static func upsert(_ t: TableRef, columns: [String], keys: [String], rows: [[String]], dialect d: SQLDialect) -> String? {
        let q = d.quoteIdent
        let others = columns.filter { !keys.contains($0) }
        switch d {
        case .postgres, .sqlite:
            let conflict = keys.map(q).joined(separator: ", ")
            let excluded = d == .postgres ? "EXCLUDED" : "excluded"
            let action = others.isEmpty ? "DO NOTHING" : "DO UPDATE SET " + others.map { "\(q($0)) = \(excluded).\(q($0))" }.joined(separator: ", ")
            return insert(t, columns: columns, rows: rows, dialect: d) + "\nON CONFLICT (\(conflict)) \(action)"
        case .mysql:
            let sets = (others.isEmpty ? [keys[0]] : others).map { "\(q($0)) = VALUES(\(q($0)))" }.joined(separator: ", ")
            return insert(t, columns: columns, rows: rows, dialect: d) + "\nON DUPLICATE KEY UPDATE \(sets)"
        case .sqlserver:
            let names = columns.map(q).joined(separator: ", ")
            let values = rows.map { "(" + $0.joined(separator: ", ") + ")" }.joined(separator: ",\n")
            let on = keys.map { "tgt.\(q($0)) = src.\(q($0))" }.joined(separator: " AND ")
            var sql = "MERGE INTO \(d.qualified(t)) AS tgt\nUSING (VALUES\n\(values)) AS src (\(names))\nON \(on)"
            if !others.isEmpty { sql += "\nWHEN MATCHED THEN UPDATE SET " + others.map { "tgt.\(q($0)) = src.\(q($0))" }.joined(separator: ", ") }
            sql += "\nWHEN NOT MATCHED THEN INSERT (\(names)) VALUES (" + columns.map { "src.\(q($0))" }.joined(separator: ", ") + ");"
            return sql
        case .bigquery:
            return nil
        }
    }

    /// One 0/1 column per row: whether the table has a row with that key.
    static func exists(_ t: TableRef, keys: [String], rows: [[String]], dialect d: SQLDialect) -> String {
        let table = d.qualified(t)
        let cols = rows.enumerated().map { i, vals in
            "CASE WHEN EXISTS (SELECT 1 FROM \(table) WHERE \(keyCondition(Array(zip(keys, vals)), dialect: d))) THEN 1 ELSE 0 END AS e\(i)"
        }
        return "SELECT " + cols.joined(separator: ", ")
    }

    /// Whether a unique index (or the primary key) covers exactly `keys`.
    static func keyIsUnique(_ keys: [String], primaryKey: [String], indexes: [IndexDef]) -> Bool {
        let k = Set(keys)
        if !primaryKey.isEmpty && Set(primaryKey) == k { return true }
        return indexes.contains { ($0.unique || $0.primary) && Set($0.columns) == k }
    }

    /// What to say before an upsert whose key has no unique index, or nil.
    static func uniqueWarning(_ d: SQLDialect, keys: [String], primaryKey: [String], indexes: [IndexDef]) -> String? {
        guard !keys.isEmpty, !keyIsUnique(keys, primaryKey: primaryKey, indexes: indexes) else { return nil }
        switch d {
        case .postgres, .sqlite:
            return L("No primary key or unique index covers exactly these key columns: the server refuses ON CONFLICT without one, so the upsert will fail.")
        case .mysql:
            return L("No primary key or unique index covers exactly these key columns: ON DUPLICATE KEY UPDATE acts on the table's own unique keys, so rows may be inserted instead of updated.")
        case .sqlserver:
            return L("No primary key or unique index covers exactly these key columns: MERGE updates every row that has the key, and fails when the file repeats one.")
        case .bigquery:
            return nil
        }
    }
}

// MARK: - Running

/// What an import (or its dry run) did.
struct ImportReport: Sendable, Equatable {
    var rows = 0
    var inserted = 0
    var updated = 0
    /// Update: rows whose key matches nothing (listed in `issues` too).
    var notFound = 0
    /// Rows left out: cells that do not read, statements the server refused.
    var failed = 0
    var issues: [ImportIssue] = []
    var dryRun = false
    var cancelled = false
    /// Nothing was kept: the transaction was rolled back.
    var rolledBack = false
    /// What stopped it.
    var error: String?

    static let issueCap = 100_000

    mutating func add(_ i: ImportIssue) { if issues.count < Self.issueCap { issues.append(i) } }

    /// The issues as a CSV file: line, column, value, reason.
    var issuesCSV: String {
        var s = ["line", "column", "value", "reason"].joined(separator: ",") + "\r\n"
        for i in issues {
            s += [String(i.line), MongoCSV.field(i.column, delimiter: ","), MongoCSV.field(i.value, delimiter: ","),
                  MongoCSV.field(i.message, delimiter: ",")].joined(separator: ",") + "\r\n"
        }
        return s
    }
}

enum TableImportJob {
    static let insertBatch = 200
    static let updateBatch = 100

    private struct Pending {
        var line: Int
        var values: [String]
        var exists = false
    }

    /// Reads the file and imports it (or, `dryRun`, only counts what would be inserted and updated). Runs on the
    /// session queue of `d`, with nothing else using it. Statements are not logged one by one: one entry says what was
    /// done.
    static func execute(_ plan: ImportPlan, dryRun: Bool, driver d: SQLDriver, counters: BackupCounters) -> ImportReport {
        var report = ImportReport()
        report.dryRun = dryRun
        let started = Date()
        let wasMuted = d.tap.muted
        d.tap.muted = true
        defer {
            d.tap.muted = wasMuted
            if !dryRun {
                var text = String(format: "Import %@ into %@ (%@): %d inserted, %d updated", plan.url.lastPathComponent,
                                  plan.dialect.qualified(plan.table), plan.mode.rawValue, report.inserted, report.updated)
                if report.failed > 0 { text += String(format: ", %d failed", report.failed) }
                if report.notFound > 0 { text += String(format: ", %d not found", report.notFound) }
                if report.rolledBack { text += ", rolled back" }
                d.tap.note(text, database: d.currentDatabase, started: started, rows: report.rows,
                           affected: report.rolledBack ? 0 : report.inserted + report.updated,
                           error: report.cancelled ? L("Cancelled.") : report.error)
            }
        }
        if let p = plan.problem { report.error = p; return report }
        let converter = ImportConverter(plan)
        let tx = PendingApply.transaction(for: plan.kind)
        let atomic = plan.oneTransaction && tx != nil
        let columns = plan.targets.map(\.name)
        let keyIdx = plan.keys.compactMap { k in plan.targets.firstIndex { $0.name == k } }
        let setIdx = plan.targets.indices.filter { !keyIdx.contains($0) }
        let batchSize = plan.mode == .update ? updateBatch : insertBatch
        var seenKeys = Set<String>()
        var batch: [Pending] = []
        /// Rows sent since the last COMMIT (continue mode: replayed one by one when a batch fails).
        var chunk: [Pending] = []
        var chunkCounts = (inserted: 0, updated: 0)
        var inTransaction = false

        func send(_ sql: String) throws { _ = try d.send(sql) }
        func begin() throws {
            guard let tx, !dryRun, !inTransaction else { return }
            try send(tx.begin)
            d.tap.holdConnection = true
            inTransaction = true
        }
        func commit() throws {
            guard let tx, inTransaction else { return }
            try send(tx.commit)
            inTransaction = false
            d.tap.holdConnection = false
        }
        func rollback() {
            guard let tx, inTransaction else { return }
            _ = try? d.send(tx.rollback)
            inTransaction = false
            d.tap.holdConnection = false
        }
        func keyValues(_ p: Pending) -> [(String, String)] { keyIdx.map { (columns[$0], p.values[$0]) } }
        func keyText(_ p: Pending) -> String { keyIdx.map { p.values[$0] }.joined(separator: "\u{1}") }

        /// Marks which rows of `rows` have a key the table (or an earlier row of the file) has.
        func checkKeys(_ rows: inout [Pending]) throws {
            guard plan.mode != .insert, !rows.isEmpty else { return }
            // Upsert: a key an earlier row of the file had is there by the time this row runs (that row inserted it).
            // Update: only the table counts, as the earlier row changed a row that was there or nothing.
            var ask: [Int] = []
            var inBatch = Set<String>()
            for i in rows.indices {
                if keyIdx.contains(where: { rows[i].values[$0] == "NULL" }) { rows[i].exists = false; continue }
                let k = keyText(rows[i])
                if plan.mode == .upsert && (seenKeys.contains(k) || inBatch.contains(k)) { rows[i].exists = true; continue }
                inBatch.insert(k)
                ask.append(i)
            }
            if !ask.isEmpty {
                let sql = ImportSQL.exists(plan.table, keys: plan.keys, rows: ask.map { i in keyIdx.map { rows[i].values[$0] } }, dialect: plan.dialect)
                let r = try d.send(sql).last(where: { !$0.columns.isEmpty })
                let flags = r?.rows.first ?? []
                for (n, i) in ask.enumerated() { rows[i].exists = n < flags.count && (flags[n] == "1" || flags[n] == "true") }
            }
            if plan.mode == .upsert { seenKeys.formUnion(inBatch) }
        }

        /// The statement(s) of `rows`, and how many each kind they insert and update.
        func statements(_ rows: [Pending]) -> (sql: String, inserted: Int, updated: Int) {
            switch plan.mode {
            case .insert:
                return (ImportSQL.insert(plan.table, columns: columns, rows: rows.map(\.values), dialect: plan.dialect), rows.count, 0)
            case .update:
                let found = rows.filter(\.exists)
                let sql = found.map { p in
                    ImportSQL.update(plan.table, set: setIdx.map { (columns[$0], p.values[$0]) }, keys: keyValues(p), dialect: plan.dialect)
                }.joined(separator: ";\n")
                return (sql, 0, found.count)
            case .upsert:
                let sql = ImportSQL.upsert(plan.table, columns: columns, keys: plan.keys, rows: rows.map(\.values), dialect: plan.dialect) ?? ""
                let up = rows.filter(\.exists).count
                return (sql, rows.count - up, up)
            }
        }

        func lines(_ rows: [Pending]) -> String {
            guard let a = rows.first?.line, let b = rows.last?.line else { return "" }
            return a == b ? String(format: L("Line %d"), a) : String(format: L("Lines %d–%d"), a, b)
        }

        /// Continue mode: the rows of the rolled-back chunk again, each on its own; those the server refuses are listed.
        func replay(_ rows: [Pending]) throws {
            for p in rows {
                try counters.check()
                let s = statements([p])
                if s.sql.isEmpty { continue }
                do {
                    try send(s.sql)
                    report.inserted += s.inserted
                    report.updated += s.updated
                } catch {
                    report.failed += 1
                    report.add(ImportIssue(line: p.line, column: "", value: "", message: error.localizedDescription))
                }
            }
        }

        func flush() throws {
            guard !batch.isEmpty else { return }
            try checkKeys(&batch)
            if plan.mode == .update {
                for p in batch where !p.exists {
                    report.notFound += 1
                    report.add(ImportIssue(line: p.line, column: plan.keys.joined(separator: ", "),
                                           value: keyValues(p).map(\.1).joined(separator: ", "), message: L("No row of the table has this key.")))
                }
            }
            let rows = plan.mode == .update ? batch.filter(\.exists) : batch
            batch = []
            let s = statements(rows)
            if dryRun {
                report.inserted += s.inserted
                report.updated += s.updated
                return
            }
            guard !s.sql.isEmpty else { return }
            try begin()
            do {
                try send(s.sql)
                chunk += rows
                chunkCounts.inserted += s.inserted
                chunkCounts.updated += s.updated
            } catch {
                if atomic {
                    rollback()
                    report.rolledBack = true
                    report.inserted = 0; report.updated = 0
                    throw DBError(lines(rows) + ": " + error.localizedDescription)
                }
                // Continue mode: the chunk goes back and its rows run one by one.
                rollback()
                let again = chunk + rows
                chunk = []
                chunkCounts = (0, 0)
                try replay(again)
                return
            }
            if !atomic && (tx == nil || chunk.count >= plan.commitEvery) {
                try commit()
                report.inserted += chunkCounts.inserted
                report.updated += chunkCounts.updated
                chunk = []
                chunkCounts = (0, 0)
            }
        }

        do {
            let fileSize = ((try? FileManager.default.attributesOfItem(atPath: plan.url.path))?[.size] as? NSNumber)?.int64Value ?? 0
            counters.update { $0.bytesTotal = fileSize; $0.phase = dryRun ? L("Checking") : L("Importing") }
            let h = try FileHandle(forReadingFrom: plan.url)
            defer { try? h.close() }
            var transcoder = CSVTranscoder(plan.settings.encoding)
            var reader = CSVRowReader(delimiter: plan.settings.delimiter, quote: plan.settings.quote)
            var headerSkipped = !plan.settings.hasHeader
            var bytes: Int64 = 0
            var done = false
            while !done {
                try counters.check()
                var rows: [CSVRowReader.Row] = []
                if let chunk = try h.read(upToCount: 1 << 20), !chunk.isEmpty {
                    bytes += Int64(chunk.count)
                    reader.feed(transcoder.utf8(chunk), into: &rows)
                } else {
                    reader.feed(transcoder.finish(), into: &rows)
                    try reader.finish(into: &rows)
                    done = true
                }
                for row in rows {
                    if !headerSkipped { headerSkipped = true; continue }
                    try counters.check()
                    report.rows += 1
                    switch converter.convert(row) {
                    case .success(let v):
                        batch.append(Pending(line: row.line, values: v))
                    case .failure(let issue):
                        report.failed += 1
                        report.add(issue)
                        if atomic && !dryRun {
                            throw DBError(String(format: L("Line %d"), issue.line) + ": " + issue.message)
                        }
                    }
                    if batch.count >= batchSize { try flush() }
                }
                let n = report.rows, b = bytes
                counters.update { $0.rows = Int64(n); $0.bytes = b }
            }
            try flush()
            if !dryRun {
                try commit()
                report.inserted += chunkCounts.inserted
                report.updated += chunkCounts.updated
            }
        } catch is BackupCancelled {
            report.cancelled = true
            if inTransaction {
                rollback()
                if atomic { report.rolledBack = true; report.inserted = 0; report.updated = 0 }
            }
        } catch {
            if inTransaction {
                rollback()
                if atomic { report.rolledBack = true; report.inserted = 0; report.updated = 0 }
            }
            if atomic && !dryRun { report.rolledBack = true; report.inserted = 0; report.updated = 0 }
            report.error = error.localizedDescription
        }
        return report
    }
}
