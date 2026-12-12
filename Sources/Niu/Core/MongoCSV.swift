import Foundation

/// CSV for MongoDB collections: documents flattened to dotted columns on export, rows turned back into documents on
/// import. Pure: no AppKit, no driver; the self-test runs every rule here.
///
/// Export cells: strings as they are (an empty string as `""`, quoted, so it differs from a missing field, which is an
/// empty unquoted cell); numbers as numbers (a double keeps its fraction: `2.0`); `true` / `false`; `null`; ObjectId as
/// its 24 hex digits; dates as ISO 8601 in UTC with milliseconds; sub-documents flattened into `parent.child` columns
/// (an empty one is `{}`); arrays, and the types CSV has no text for (binary, regex, timestamp, code, MinKey, MaxKey,
/// undefined), as compact Extended JSON.
enum MongoCSV {

    // MARK: export

    /// The leaves of a document: sub-documents opened into dotted paths, everything else (arrays included) a leaf.
    static func flatten(_ d: BSONDocument, prefix: String = "", into out: inout [(path: String, value: BSON)]) {
        for e in d.elements {
            let path = prefix.isEmpty ? e.key : prefix + "." + e.key
            if case .document(let sub) = e.value, !sub.isEmpty {
                flatten(sub, prefix: path, into: &out)
            } else {
                out.append((path, e.value))
            }
        }
    }

    /// Dates of these years are written as ISO 8601 text; the import reads that text back to the same millisecond.
    static let isoCellRange: ClosedRange<Int64> = -11_676_096_000_000...253_402_300_799_999   // 1600-01-01 … 9999

    static func cellText(_ v: BSON) -> String {
        switch v {
        case .string(let s): return s
        case .int32(let i): return String(i)
        case .int64(let i): return String(i)
        case .double(let d):
            if d.isNaN { return "NaN" }
            if d.isInfinite { return d < 0 ? "-Infinity" : "Infinity" }
            return MongoJSON.formatDouble(d)
        case .decimal128(let b): return Decimal128Text.toString(b)
        case .bool(let b): return b ? "true" : "false"
        case .null: return "null"
        case .objectId(let o): return o.hex
        case .datetime(let ms):
            if isoCellRange.contains(ms), let iso = MongoJSON.isoString(ms: ms) { return iso }
            return MongoEJSON.compact(v)
        case .document(let d) where d.isEmpty: return "{}"
        default: return MongoEJSON.compact(v)
        }
    }

    /// One field, quoted when RFC 4180 needs it (delimiter, quote, CR or LF in it) or when it is an empty string.
    static func field(_ s: String, delimiter: Character, emptyString: Bool = false) -> String {
        if s.isEmpty { return emptyString ? "\"\"" : "" }
        // Bytes, not Characters: "\r\n" is one Character, so `contains("\n")` misses it.
        let d = delimiter.asciiValue ?? 0x2C
        if s.utf8.contains(where: { $0 == d || $0 == 0x22 || $0 == 0x0A || $0 == 0x0D }) {
            return "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return s
    }

    /// Columns seen so far, in the order they first appeared (`_id` first), and each document as its row of cells.
    struct Columns: Sendable {
        private(set) var names: [String] = []
        private var index: [String: Int] = [:]

        init(startingWith first: [String] = []) { for n in first { add(n) } }

        @discardableResult mutating func add(_ name: String) -> Int {
            if let i = index[name] { return i }
            index[name] = names.count
            names.append(name)
            return names.count - 1
        }

        /// The cells of `d`, one per column known after it (new columns are added at the end); a missing field is nil.
        mutating func row(_ d: BSONDocument) -> [BSON?] {
            var leaves: [(path: String, value: BSON)] = []
            MongoCSV.flatten(d, into: &leaves)
            if index["_id"] == nil, leaves.contains(where: { $0.path == "_id" }), names.isEmpty { add("_id") }
            var cells = [BSON?](repeating: nil, count: names.count)
            for (path, value) in leaves {
                let i = add(path)
                if i >= cells.count { cells.append(contentsOf: [BSON?](repeating: nil, count: i - cells.count + 1)) }
                cells[i] = value
            }
            return cells
        }
    }

    /// A row of cells as one CSV line ending in CRLF; `width` pads it with empty cells.
    /// `guardFormulas`: string values get `CSVFormulaGuard`; numbers and other types never do.
    static func line(_ cells: [BSON?], width: Int, delimiter: Character, guardFormulas: Bool = false) -> String {
        var out = ""
        let d = String(delimiter)
        for i in 0..<max(width, cells.count) {
            if i > 0 { out += d }
            guard i < cells.count, let v = cells[i] else { continue }
            if case .string(let s) = v { out += field(guardFormulas ? CSVFormulaGuard.protect(s) : s, delimiter: delimiter, emptyString: true) }
            else { out += field(cellText(v), delimiter: delimiter) }
        }
        return out + "\r\n"
    }

    static func headerLine(_ names: [String], delimiter: Character) -> String {
        names.map { field($0, delimiter: delimiter) }.joined(separator: String(delimiter)) + "\r\n"
    }

    // MARK: import

    /// What an empty cell (unquoted, nothing in it) becomes. A quoted empty cell (`""`) is always an empty string.
    enum EmptyCells: String, Sendable, CaseIterable {
        case omit, null, emptyString
    }

    struct ImportOptions: Sendable, Equatable {
        var delimiter: Character = ","
        var empty: EmptyCells = .omit
        /// Off: every cell is a string.
        var detectTypes = true
    }

    /// The column names as paths: `address.city` → ["address", "city"]. Blank names become `field<N>`; a repeated name
    /// gets `_2`, `_3`…; a name that is both a value and the parent of another column (`a` and `a.b`) is refused.
    static func headerPaths(_ header: [String]) throws -> (names: [String], paths: [[String]]) {
        var names: [String] = []
        var used = Set<String>()
        for (i, raw) in header.enumerated() {
            var base = raw.trimmingCharacters(in: .whitespaces)
            if base.isEmpty { base = "field\(i + 1)" }
            var name = base, n = 2
            while used.contains(name) { name = "\(base)_\(n)"; n += 1 }
            used.insert(name)
            names.append(name)
        }
        let paths = names.map { $0.split(separator: ".", omittingEmptySubsequences: false).map(String.init) }
        for p in paths where p.contains(where: \.isEmpty) {
            throw DBError(String(format: L("The column “%@” has an empty part in its dotted name."), p.joined(separator: ".")))
        }
        let set = Set(names)
        for p in paths where p.count > 1 {
            for k in 1..<p.count {
                let parent = p[0..<k].joined(separator: ".")
                if set.contains(parent) {
                    throw DBError(String(format: L("The columns “%@” and “%@” would both be the field %@: rename one of them."),
                                         parent, p.joined(separator: "."), parent))
                }
            }
        }
        return (names, paths)
    }

    /// A row as a document. Trailing extra cells that are empty are ignored; extra cells with something in them are an
    /// error (the row is reported, not cut).
    static func document(paths: [[String]], row: [CSVRowReader.Field], options: ImportOptions) throws -> BSONDocument {
        if row.count > paths.count, row[paths.count...].contains(where: { !$0.text.isEmpty || $0.quoted }) {
            throw DBError(String(format: L("%d cells, but the header has %d columns"), row.count, paths.count))
        }
        var doc = BSONDocument()
        for (i, path) in paths.enumerated() {
            let cell = i < row.count ? row[i] : CSVRowReader.Field(text: "", quoted: false)
            guard let v = value(cell, options: options) else { continue }
            insert(v, at: path[...], into: &doc)
        }
        return doc
    }

    private static func insert(_ v: BSON, at path: ArraySlice<String>, into doc: inout BSONDocument) {
        guard let key = path.first else { return }
        if path.count == 1 { doc[key] = v; return }
        var sub = doc[key]?.documentValue ?? BSONDocument()
        insert(v, at: path.dropFirst(), into: &sub)
        doc[key] = .document(sub)
    }

    /// The value of one cell; nil leaves the field out.
    static func value(_ cell: CSVRowReader.Field, options: ImportOptions) -> BSON? {
        if cell.text.isEmpty {
            if cell.quoted { return .string("") }
            switch options.empty {
            case .omit: return nil
            case .null: return .null
            case .emptyString: return .string("")
            }
        }
        return options.detectTypes ? infer(cell.text) : .string(cell.text)
    }

    /// The type a cell's text reads as:
    /// - `true` / `false` (any case) → Boolean; `null` → null
    /// - an integer without leading zeros or `+` → Int32, or Int64 past the Int32 range (longer ones stay text)
    /// - a number with a fraction or an exponent, `NaN`, `Infinity`, `-Infinity` → Double
    /// - 24 hexadecimal digits → ObjectId
    /// - a date and time in ISO 8601 with `Z` or an offset → Date
    /// - text that starts with `{` or `[` and reads as Extended JSON (or shell syntax) → that value
    /// - anything else → String (so `007`, `+34…`, `2024-01-31` stay text)
    static func infer(_ s: String) -> BSON {
        let u = Array(s.utf8)
        guard let first = u.first else { return .string(s) }
        switch s {
        case "null": return .null
        case "NaN": return .double(.nan)
        case "Infinity": return .double(.infinity)
        case "-Infinity": return .double(-.infinity)
        default: break
        }
        if u.count == 4 || u.count == 5 {
            let l = s.lowercased()
            if l == "true" { return .bool(true) }
            if l == "false" { return .bool(false) }
        }
        if first == 0x2D || (first >= 0x30 && first <= 0x39) {
            if let n = number(u) { return n }
        }
        if u.count == 24, u.allSatisfy({ bsonHexNibble($0) != nil }), let o = ObjectId(hex: s) { return .objectId(o) }
        if u.count >= 16, isDateTime(u), let ms = MongoJSONParser.parseDate(s) { return .datetime(ms) }
        if first == 0x7B || first == 0x5B, let last = u.last, last == 0x7D || last == 0x5D, let v = try? MongoJSON.parse(s) {
            return v
        }
        return .string(s)
    }

    private static func number(_ u: [UInt8]) -> BSON? {
        var i = 0
        if u[0] == 0x2D { i = 1 }
        guard i < u.count else { return nil }
        let intStart = i
        while i < u.count, u[i] >= 0x30, u[i] <= 0x39 { i += 1 }
        let intDigits = i - intStart
        guard intDigits > 0 else { return nil }
        if intDigits > 1 && u[intStart] == 0x30 { return nil }   // leading zero: a code, not a number
        var isFloat = false
        if i < u.count, u[i] == 0x2E {
            i += 1
            let f = i
            while i < u.count, u[i] >= 0x30, u[i] <= 0x39 { i += 1 }
            guard i > f else { return nil }
            isFloat = true
        }
        if i < u.count, u[i] == 0x65 || u[i] == 0x45 {
            i += 1
            if i < u.count, u[i] == 0x2B || u[i] == 0x2D { i += 1 }
            let e = i
            while i < u.count, u[i] >= 0x30, u[i] <= 0x39 { i += 1 }
            guard i > e else { return nil }
            isFloat = true
        }
        guard i == u.count else { return nil }
        let text = String(decoding: u, as: UTF8.self)
        if !isFloat {
            guard let v = Int64(text) else { return nil }   // longer than Int64: stays text, nothing is rounded
            return MongoJSONParser.intBSON(v)
        }
        guard let d = Double(text), d.isFinite else { return nil }
        return .double(d)
    }

    /// `yyyy-mm-ddThh:mm` (seconds and fraction optional) followed by `Z` or `±hh:mm` / `±hhmm`.
    private static func isDateTime(_ u: [UInt8]) -> Bool {
        func digit(_ i: Int) -> Bool { i < u.count && u[i] >= 0x30 && u[i] <= 0x39 }
        guard digit(0), digit(1), digit(2), digit(3), u[4] == 0x2D, digit(5), digit(6), u[7] == 0x2D, digit(8), digit(9),
              u[10] == 0x54, digit(11), digit(12), u[13] == 0x3A, digit(14), digit(15) else { return false }
        var i = 16
        if i < u.count, u[i] == 0x3A {
            guard digit(i + 1), digit(i + 2) else { return false }
            i += 3
            if i < u.count, u[i] == 0x2E {
                i += 1
                let f = i
                while digit(i) { i += 1 }
                guard i > f else { return false }
            }
        }
        guard i < u.count else { return false }
        if u[i] == 0x5A { return i == u.count - 1 }
        guard u[i] == 0x2B || u[i] == 0x2D else { return false }
        let rest = u.count - i - 1
        return (rest == 5 && digit(i + 1) && digit(i + 2) && u[i + 3] == 0x3A && digit(i + 4) && digit(i + 5))
            || (rest == 4 && digit(i + 1) && digit(i + 2) && digit(i + 3) && digit(i + 4))
    }

    /// Short name of a value's type, for the import preview.
    static func typeLabel(_ v: BSON?) -> String {
        guard let v else { return L("(left out)") }
        switch v {
        case .document: return L("Object")
        case .array: return L("Array")
        default: return v.typeName
        }
    }
}

/// RFC 4180 reader fed with bytes, so a file of any size is read a block at a time: quoted fields with doubled quotes,
/// line breaks inside quotes, CRLF, LF or CR line ends, a UTF-8 byte order mark at the start. A cell that is not valid
/// UTF-8 is read as Windows-1252 (and counted). Blank lines are skipped and counted.
struct CSVRowReader {
    struct Field: Sendable, Equatable {
        var text: String
        /// Written between quotes (`""` is an empty string, an empty unquoted cell is nothing).
        var quoted: Bool
    }

    struct Row: Sendable {
        var fields: [Field]
        /// Line (from 1) the row starts on.
        var line: Int
    }

    private enum State { case fieldStart, unquoted, quoted, quoteInQuoted }

    let delimiter: UInt8
    /// The quote character (`"`, or `'` in files that quote with it).
    let quote: UInt8
    private var state = State.fieldStart
    private var field: [UInt8] = []
    private var fieldQuoted = false
    private var row: [Field] = []
    private var line = 1
    private var rowLine = 1
    private var sawCR = false
    private var leading = true
    private(set) var blankLines = 0
    private(set) var nonUTF8Cells = 0
    /// Rows read so far.
    private(set) var rows = 0

    init(delimiter: Character, quote: Character = "\"") {
        self.delimiter = delimiter.asciiValue ?? 0x2C
        self.quote = quote.asciiValue ?? 0x22
    }

    mutating func feed<S: Sequence>(_ bytes: S, into out: inout [Row]) where S.Element == UInt8 {
        for c in bytes { step(c, &out) }
    }

    /// The last row; throws when a quoted field is still open (the rest of the file would be one cell).
    mutating func finish(into out: inout [Row]) throws {
        if leading && !held.isEmpty {
            leading = false
            let replay = held
            held = []
            for h in replay { step(h, &out) }
        }
        if state == .quoted { throw DBError(String(format: L("A quoted cell that starts on line %d is never closed."), rowLine)) }
        if state != .fieldStart || !row.isEmpty || fieldQuoted { endRow(&out) }
    }

    private mutating func endField() {
        let text: String
        if let s = String(validating: field, as: UTF8.self) { text = s }
        else { text = String(bytes: field, encoding: .windowsCP1252) ?? String(decoding: field, as: UTF8.self); nonUTF8Cells += 1 }
        row.append(Field(text: text, quoted: fieldQuoted))
        field.removeAll(keepingCapacity: true)
        fieldQuoted = false
        state = .fieldStart
    }

    private mutating func endRow(_ out: inout [Row]) {
        endField()
        if row.count == 1 && row[0].text.isEmpty && !row[0].quoted {
            blankLines += 1
        } else {
            out.append(Row(fields: row, line: rowLine))
            rows += 1
        }
        row = []
        rowLine = line
    }

    private mutating func step(_ c: UInt8, _ out: inout [Row]) {
        if leading {
            // EF BB BF at the very start is a byte order mark; anything else is replayed as text.
            let bom: [UInt8] = [0xEF, 0xBB, 0xBF]
            if c == bom[held.count] {
                held.append(c)
                if held.count == 3 { leading = false; held = [] }
                return
            }
            leading = false
            let replay = held
            held = []
            for h in replay { step(h, &out) }
        }
        if sawCR {
            sawCR = false
            if c == 0x0A { return }   // the LF of a CRLF
        }
        switch state {
        case .quoted:
            if c == quote { state = .quoteInQuoted } else { field.append(c) }
            if c == 0x0A { line += 1 }
            return
        case .quoteInQuoted:
            if c == quote { field.append(c); state = .quoted; return }   // doubled quote
            state = .unquoted   // the closing quote; what follows is handled below
        default: break
        }
        switch c {
        case delimiter:
            endField()
        case 0x0A:
            line += 1
            endRow(&out)
        case 0x0D:
            line += 1
            sawCR = true
            endRow(&out)
        case quote where state == .fieldStart:
            state = .quoted
            fieldQuoted = true
        default:
            field.append(c)   // a quote in the middle of an unquoted cell is kept as it is
            state = .unquoted
        }
    }

    private var held: [UInt8] = []

    /// The delimiter a text sample most likely uses: `,` `;` tab or `|` (tab for `.tsv`).
    static func detectDelimiter(_ sample: [UInt8], fileExtension: String) -> Character {
        CSVParser.detectDelimiter(String(decoding: sample, as: UTF8.self), fileExtension: fileExtension)
    }
}
