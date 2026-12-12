import Foundation

// Shared pieces of the built-in SQL backup: the file header Niu recognises, value literals per engine, the
// INSERT batcher, progress counters and the report.

/// First lines of a SQL file Niu writes:
///
///     -- Niu backup v1 dialect=postgres
///     -- niu:source {"connection":…,"database":…,"server":…,"created":…}
///     -- niu:objects {"tables":[…],"views":[…],…}
///
/// and around the DROP statements that run only when the person asks for them:
///
///     -- niu:drops-begin
///     -- niu:drops-end
enum SQLDumpHeader {
    static let magic = "-- Niu backup v1"
    /// The word before `:` in the directive and header lines this build writes (`-- niu:drops-begin`).
    static let directiveWord = "niu"
    static let dropsBegin = "drops-begin"
    static let dropsEnd = "drops-end"

    /// The dialect named by a first line of this format: `-- <Name> backup v1 dialect=<dialect>`, `<Name>` one word of
    /// letters. The shape is what is recognised, not the name, so a file this app wrote under another name reads the
    /// same way. nil: not this format; "" when the line has no dialect.
    static func dialect(firstLine: Substring) -> String? {
        let parts = firstLine.split(separator: " ", omittingEmptySubsequences: false)
        guard parts.count >= 4, parts[0] == "--", isWord(parts[1]), parts[2] == "backup", parts[3] == "v1" else { return nil }
        return parts.dropFirst(4).first { $0.hasPrefix("dialect=") }.map { String($0.dropFirst(8)) } ?? ""
    }

    /// A word of 1 to 32 ASCII letters (the app's name in a first line, lowercased in directives).
    static func isWord(_ s: Substring, lowercase: Bool = false) -> Bool {
        !s.isEmpty && s.count <= 32 && s.unicodeScalars.allSatisfy { ("a"..."z").contains($0) || (!lowercase && ("A"..."Z").contains($0)) }
    }

    /// `<word>:` at the start of a header or directive line (after `-- ` or `# `): the rest of the line, or nil.
    static func directive(_ line: Substring) -> Substring? {
        guard let colon = line.firstIndex(of: ":"), isWord(line[..<colon], lowercase: true) else { return nil }
        return line[line.index(after: colon)...]
    }

    /// The length of a directive mark (`-- `, one lowercase word, `:`) starting at `i` in `bytes`, or nil.
    static func directiveMarkLength(_ bytes: [UInt8], at i: Int) -> Int? {
        guard i + 3 < bytes.count, bytes[i] == 45, bytes[i + 1] == 45, bytes[i + 2] == 32 else { return nil }
        var k = i + 3
        while k < bytes.count, k - (i + 3) <= 32, bytes[k] >= 97, bytes[k] <= 122 { k += 1 }
        guard k > i + 3, k - (i + 3) <= 32, k < bytes.count, bytes[k] == 58 else { return nil }
        return k + 1 - i
    }

    static func firstLine(dialect: String) -> String { "\(magic) dialect=\(dialect)\n" }

    static func json(_ v: Any) -> String {
        guard let d = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "{}" }
        return String(decoding: d, as: UTF8.self)
    }
}

/// What a file says it creates (its `objects` line), to compare with what a database already has.
struct DumpObjects: Equatable, Sendable {
    /// Qualified names as written in the file's header: `schema.name` (PostgreSQL) or `name` (MySQL).
    var tables: [String] = []
    var views: [String] = []
    var functions: [String] = []
    var sequences: [String] = []
    var types: [String] = []
    var collections: [String] = []

    var all: [String] { tables + views + functions + sequences + types + collections }
    var count: Int { all.count }

    var json: [String: Any] {
        ["tables": tables, "views": views, "functions": functions, "sequences": sequences, "types": types, "collections": collections]
    }

    init() {}

    init(json text: String) {
        guard let d = text.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return }
        func list(_ k: String) -> [String] { (o[k] as? [String]) ?? [] }
        tables = list("tables"); views = list("views"); functions = list("functions")
        sequences = list("sequences"); types = list("types"); collections = list("collections")
    }
}

/// How a column's values are written in INSERT statements.
enum LiteralKind: Sendable, Equatable {
    /// Quoted text, which the server casts to the column type (most PostgreSQL types, MySQL strings, dates, JSON).
    case text
    /// Written bare when it reads as a number, quoted otherwise (NaN, Infinity, money).
    case number
    /// PostgreSQL boolean: `t`/`f` from the server, TRUE/FALSE in the file.
    case boolean
    /// MySQL binary strings, BIT and geometry: the driver gives `0x…`, written as X'…'.
    case binaryHex
}

enum DumpLiteral {
    /// A plain number: optional minus, digits, optional fraction and exponent. Anything else is quoted.
    static func isPlainNumber(_ s: String) -> Bool {
        var it = s.utf8.makeIterator()
        var c = it.next()
        if c == UInt8(ascii: "-") { c = it.next() }
        var digits = 0
        while let x = c, x >= 48 && x <= 57 { digits += 1; c = it.next() }
        if c == UInt8(ascii: ".") {
            c = it.next()
            while let x = c, x >= 48 && x <= 57 { digits += 1; c = it.next() }
        }
        guard digits > 0 else { return false }
        if c == UInt8(ascii: "e") || c == UInt8(ascii: "E") {
            c = it.next()
            if c == UInt8(ascii: "-") || c == UInt8(ascii: "+") { c = it.next() }
            var exp = 0
            while let x = c, x >= 48 && x <= 57 { exp += 1; c = it.next() }
            guard exp > 0 else { return false }
        }
        return c == nil
    }

    /// `-0`, `-0.0`, `-0e5`…: a bare literal would be the integer 0 and lose the sign of a float's negative zero, so
    /// these are quoted (the server then reads them as the column's type).
    static func isNegativeZero(_ s: String) -> Bool {
        guard s.hasPrefix("-") else { return false }
        for b in s.utf8.dropFirst() {
            if b == UInt8(ascii: "e") || b == UInt8(ascii: "E") { break }
            if b >= 49 && b <= 57 { return false }
        }
        return true
    }

    /// PostgreSQL with `standard_conforming_strings = on` (the file sets it): quotes doubled, nothing else escaped.
    static func postgres(_ v: Cell, _ kind: LiteralKind) -> String {
        guard let s = v else { return "NULL" }
        switch kind {
        case .number where isPlainNumber(s) && !isNegativeZero(s): return s
        case .boolean: return s == "t" ? "TRUE" : s == "f" ? "FALSE" : pgQuote(s)
        default: return pgQuote(s)
        }
    }

    static func pgQuote(_ s: String) -> String {
        if !s.contains("'") { return "'" + s + "'" }
        return "'" + s.replacingOccurrences(of: "'", with: "''") + "'"
    }

    /// MySQL and MariaDB, the way mysqldump escapes (the file's sql_mode never has NO_BACKSLASH_ESCAPES).
    static func mysql(_ v: Cell, _ kind: LiteralKind) -> String {
        guard let s = v else { return "NULL" }
        switch kind {
        case .number where isPlainNumber(s) && !isNegativeZero(s): return s
        case .binaryHex:
            if s.hasPrefix("0x") { return "X'" + s.dropFirst(2) + "'" }
            return mysqlQuote(s)
        default: return mysqlQuote(s)
        }
    }

    static func mysqlQuote(_ s: String) -> String {
        var needs = false
        for b in s.utf8 where b == 0 || b == 10 || b == 13 || b == 26 || b == 34 || b == 39 || b == 92 { needs = true; break }
        if !needs { return "'" + s + "'" }
        var out = [UInt8]()
        out.reserveCapacity(s.utf8.count + 16)
        out.append(39)
        for b in s.utf8 {
            switch b {
            case 0: out += [92, 48]          // \0
            case 10: out += [92, 110]        // \n
            case 13: out += [92, 114]        // \r
            case 26: out += [92, 90]         // \Z
            case 34: out += [92, 34]         // \"
            case 39: out += [92, 39]         // \'
            case 92: out += [92, 92]         // \\
            default: out.append(b)
            }
        }
        out.append(39)
        return String(decoding: out, as: UTF8.self)
    }
}

/// Collects rows into multi-row INSERT statements of at most `maxRows` rows or `maxBytes` of text.
struct InsertBatcher {
    let head: String
    let maxRows: Int
    let maxBytes: Int
    private var body = ""
    private var rows = 0

    init(head: String, maxRows: Int = 500, maxBytes: Int = 1 << 20) {
        self.head = head
        self.maxRows = maxRows
        self.maxBytes = maxBytes
    }

    /// Adds a row (its values already literals); returns a finished statement when the batch is full.
    mutating func add(_ values: [String]) -> String? {
        var tuple = "("
        tuple += values.joined(separator: ", ")
        tuple += ")"
        var out: String?
        if rows > 0 && (rows >= maxRows || body.utf8.count + tuple.utf8.count > maxBytes) { out = flush() }
        body += rows == 0 ? tuple : ",\n" + tuple
        rows += 1
        return out
    }

    mutating func flush() -> String? {
        guard rows > 0 else { return nil }
        let s = head + "\n" + body + ";\n"
        body = ""
        rows = 0
        return s
    }
}

/// Counters of a running backup or restore, written on the session queue (or a tool's reader thread) and read by the
/// sheet a few times a second. Cancel is asked here too.
final class BackupCounters: @unchecked Sendable {   // every stored property is behind `lock`
    struct Snapshot: Sendable {
        var phase = ""
        var item = ""
        var itemsDone = 0
        var itemsTotal = 0
        var rows: Int64 = 0
        var rowsEstimate: Int64 = 0
        var bytes: Int64 = 0
        var bytesTotal: Int64 = 0
        var statements = 0
        var toolLines: [String] = []
        var cancelled = false
    }
    private let lock = NSLock()
    private var s = Snapshot()

    func snapshot() -> Snapshot { lock.withLock { s } }
    func update(_ body: (inout Snapshot) -> Void) { lock.withLock { body(&s) } }
    func cancel() { lock.withLock { s.cancelled = true } }
    var isCancelled: Bool { lock.withLock { s.cancelled } }

    /// Throws when cancel was asked: called between rows and statements.
    func check() throws { if isCancelled { throw BackupCancelled() } }

    /// A line of a tool's output (the last 200 are kept).
    func toolLine(_ line: String) {
        lock.withLock {
            s.toolLines.append(line)
            if s.toolLines.count > 200 { s.toolLines.removeFirst(s.toolLines.count - 200) }
        }
    }
}

struct BackupCancelled: LocalizedError {
    var errorDescription: String? { L("Cancelled.") }
}

/// What a finished backup says.
struct DumpReport: Sendable {
    var tables = 0
    var rows: Int64 = 0
    var views = 0
    var functions = 0
    var triggers = 0
    var sequences = 0
    var types = 0
    var indexes = 0
    var collections = 0
    var documents: Int64 = 0
    /// Things the database has that the file does not carry, one line each (also written in the file's header).
    var notCarried: [String] = []
    var objects = DumpObjects()
}

/// Orders names so each comes after those it depends on; what is left in a cycle keeps its original order at the end.
enum DependencyOrder {
    static func sort(_ names: [String], dependsOn: [String: Set<String>]) -> [String] {
        var out: [String] = []
        var done = Set<String>()
        var left = names
        let known = Set(names)
        while !left.isEmpty {
            var progressed = false
            var next: [String] = []
            for n in left {
                let deps = (dependsOn[n] ?? []).filter { $0 != n && known.contains($0) }
                if deps.isSubset(of: done) { out.append(n); done.insert(n); progressed = true } else { next.append(n) }
            }
            if !progressed { out += next; break }
            left = next
        }
        return out
    }
}
