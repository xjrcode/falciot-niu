import Foundation

// Global SQL: one query over several open databases (MECHANICS.md, "Global SQL").
//
//     WITH clients AT @shop AS ( SELECT id, name FROM customers ),
//          orders  AT @erp  AS ( SELECT customer_id, total FROM orders ),
//          totals AS ( SELECT customer_id, SUM(total) AS total FROM orders GROUP BY customer_id )
//     SELECT c.name, t.total FROM clients c JOIN totals t ON t.customer_id = c.id
//
// A block with `AT @alias` (or just `@alias`) runs on that open database, in its own SQL (MongoDB: a find or aggregate
// in shell syntax); its rows become a table of a local SQLite database named after the block. The blocks without an
// alias and the final statement run there, as plain SQLite.

/// One parsed Global SQL text. Offsets are UTF-16 offsets into the text (the editor's `NSRange` units).
struct GlobalSQLQuery: Equatable {
    struct Block: Equatable {
        /// The block's name as written, without quotes: the local table's name.
        var name: String
        /// `name (a, b) AS …`: the names its columns take (empty: the result's own names).
        var columns: [String]
        /// The open database it runs on; nil: a local CTE, run by SQLite with the final statement.
        var alias: String?
        /// The text inside the parentheses.
        var body: String
        var bodyStart: Int
        /// Local CTEs: the whole definition as written (`name (cols) AS MATERIALIZED ( … )`), kept for the local SQL.
        var definition: String
    }

    var recursive: Bool
    var blocks: [Block]
    /// The statement after the blocks, without a trailing `;`.
    var final: String
    var finalStart: Int

    var sources: [Block] { blocks.filter { $0.alias != nil } }

    /// What runs on the local database: the local CTEs (if any), then the final statement.
    var localSQL: String {
        let local = blocks.filter { $0.alias == nil }
        guard !local.isEmpty else { return final }
        return "WITH " + (recursive ? "RECURSIVE " : "") + local.map(\.definition).joined(separator: ",\n") + "\n" + final
    }
}

struct GlobalSQLError: Error, LocalizedError, Equatable {
    var message: String
    /// UTF-16 offset of the problem in the editor's text, when known.
    var offset: Int?
    var errorDescription: String? { message }
}

/// Reads a Global SQL text: the blocks, which database each runs on, and the final statement. Pure (the self-test
/// checks it). Each block's body is read with the quoting and comment rules of the database it runs on (backticks
/// and `#` comments for MySQL, `$$` strings for PostgreSQL, `[…]` for SQL Server, `//` comments for MongoDB), so a
/// parenthesis inside a string or comment never closes it.
enum GlobalSQLParser {
    enum Rules: Equatable {
        case sql(SQLDialect)
        case mongo
    }

    /// `rules`: how the body of a block that runs on `alias` is read (nil: the alias is unknown; read as SQLite and
    /// reported by the caller).
    static func parse(_ text: String, rules: (String) -> Rules?) throws -> GlobalSQLQuery {
        var s = Scanner(Array(text.utf16))
        let outer = Rules.sql(.sqlite)
        s.skipTrivia(outer)
        guard s.word() == "WITH" else {
            throw GlobalSQLError(message: L("A Global SQL query starts with WITH: a block for each database (name AT @alias AS ( … )), then the final SELECT."), offset: s.i)
        }
        s.skipTrivia(outer)
        var recursive = false
        let mark = s.i
        if s.word() == "RECURSIVE" { recursive = true } else { s.i = mark }
        var blocks: [GlobalSQLQuery.Block] = []
        var names = Set<String>()
        while true {
            s.skipTrivia(outer)
            let start = s.i
            guard let name = s.identifier() else {
                throw GlobalSQLError(message: L("Expected the name of a WITH block."), offset: s.i)
            }
            guard names.insert(name.lowercased()).inserted else {
                throw GlobalSQLError(message: String(format: L("There are two blocks named %@."), name), offset: start)
            }
            s.skipTrivia(outer)
            var columns: [String] = []
            if s.peek("(") {
                let open = s.i
                s.i += 1
                guard let close = s.matchingClose(outer) else { throw GlobalSQLError(message: L("A parenthesis is not closed."), offset: open) }
                var inner = Scanner(Array(s.u[(open + 1)..<close]))
                while true {
                    inner.skipTrivia(outer)
                    guard let c = inner.identifier() else { break }
                    columns.append(c)
                    inner.skipTrivia(outer)
                    if inner.peek(",") { inner.i += 1 } else { break }
                }
                s.i = close + 1
                s.skipTrivia(outer)
            }
            var alias: String?
            let beforeAt = s.i
            if s.word() == "AT" { s.skipTrivia(outer) } else { s.i = beforeAt }
            if s.peek("@") {
                let at = s.i
                s.i += 1
                let a = s.aliasName()
                guard !a.isEmpty else { throw GlobalSQLError(message: L("Write the database's alias after @."), offset: at) }
                alias = a
                s.skipTrivia(outer)
            } else if s.i != beforeAt {
                throw GlobalSQLError(message: L("Write the database's alias after AT, such as AT @shop."), offset: s.i)
            }
            let asAt = s.i
            guard s.word() == "AS" else {
                throw GlobalSQLError(message: String(format: L("Expected AS after %@."), name), offset: asAt)
            }
            s.skipTrivia(outer)
            let beforeMat = s.i
            let w = s.word()
            if w == "NOT" {
                s.skipTrivia(outer)
                guard s.word() == "MATERIALIZED" else { throw GlobalSQLError(message: L("Expected MATERIALIZED after NOT."), offset: s.i) }
                s.skipTrivia(outer)
            } else if w == "MATERIALIZED" {
                s.skipTrivia(outer)
            } else {
                s.i = beforeMat
            }
            guard s.peek("(") else {
                throw GlobalSQLError(message: String(format: L("Expected ( after AS in %@."), name), offset: s.i)
            }
            let open = s.i
            s.i += 1
            let bodyRules = alias.flatMap(rules) ?? outer
            guard let close = s.matchingClose(bodyRules) else {
                throw GlobalSQLError(message: String(format: L("The block %@ is not closed: a parenthesis, string or comment is left open."), name), offset: open)
            }
            let body = s.string(open + 1, close)
            if alias != nil, body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                throw GlobalSQLError(message: String(format: L("The block %@ is empty."), name), offset: open)
            }
            blocks.append(.init(name: name, columns: columns, alias: alias, body: body, bodyStart: open + 1,
                                definition: alias == nil ? s.string(start, close + 1) : ""))
            s.i = close + 1
            s.skipTrivia(outer)
            if s.peek(",") { s.i += 1; continue }
            break
        }
        let finalStart = s.i
        var final = s.string(finalStart, s.u.count).trimmingCharacters(in: .whitespacesAndNewlines)
        while final.hasSuffix(";") { final = String(final.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !final.isEmpty else {
            throw GlobalSQLError(message: L("Write the final SELECT after the WITH blocks."), offset: finalStart)
        }
        guard SQLSplitter.split(final).count == 1 else {
            throw GlobalSQLError(message: L("After the WITH blocks there can be only one statement."), offset: finalStart)
        }
        guard blocks.contains(where: { $0.alias != nil }) else {
            throw GlobalSQLError(message: L("No block names a database: write AT @alias after a block's name."), offset: 0)
        }
        return GlobalSQLQuery(recursive: recursive, blocks: blocks, final: final, finalStart: finalStart)
    }

    /// The 1-based line of a UTF-16 offset, for messages.
    static func line(of offset: Int, in text: String) -> Int {
        var n = 1
        for (i, u) in text.utf16.enumerated() {
            if i >= offset { break }
            if u == 10 { n += 1 }
        }
        return n
    }

    /// The text the editor's completion reads: every `AT @alias` (or bare `@alias`) of a block header replaced by
    /// spaces, so the WITH reads as plain SQL and offsets stay where they are.
    static func plainForCompletion(_ text: String) -> String {
        let pattern = #"(?i)(?:\bAT\s+)?(?<![A-Za-z0-9_@])@[A-Za-z0-9_]+(?=\s+AS\b)"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return text }
        let ns = NSMutableString(string: text)
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
            ns.replaceCharacters(in: m.range, with: String(repeating: " ", count: m.range.length))
        }
        return ns as String
    }

    // MARK: - Scanner

    /// Walks UTF-16 units. Every character that matters to the syntax is ASCII; anything else is part of a word.
    struct Scanner {
        let u: [UInt16]
        var i = 0
        init(_ u: [UInt16]) { self.u = u }

        func at(_ k: Int) -> UInt16? { k < u.count ? u[k] : nil }
        func peek(_ c: Character) -> Bool { at(i) == c.utf16.first }
        func string(_ a: Int, _ b: Int) -> String { String(decoding: u[max(0, a)..<min(b, u.count)], as: UTF16.self) }

        static func isSpace(_ c: UInt16) -> Bool { c == 32 || c == 9 || c == 10 || c == 13 || c == 12 || c == 11 }
        static func isWordStart(_ c: UInt16) -> Bool { (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c >= 128 }
        static func isWordPart(_ c: UInt16) -> Bool { isWordStart(c) || (c >= 48 && c <= 57) || c == 36 }

        /// A bare word, upper-cased (nil when none starts here; the position is left after it).
        mutating func word() -> String? {
            guard let c = at(i), Self.isWordStart(c) else { return nil }
            let a = i
            while let x = at(i), Self.isWordPart(x) { i += 1 }
            return string(a, i).uppercased()
        }

        /// A bare word as written, or a quoted identifier ("…", `…`, […]) without its quotes.
        mutating func identifier() -> String? {
            guard let c = at(i) else { return nil }
            let close: UInt16
            switch c {
            case 34: close = 34
            case 96: close = 96
            case 91: close = 93
            default:
                guard Self.isWordStart(c) else { return nil }
                let a = i
                while let x = at(i), Self.isWordPart(x) { i += 1 }
                return string(a, i)
            }
            var out: [UInt16] = []
            var k = i + 1
            while k < u.count {
                if u[k] == close {
                    if at(k + 1) == close { out.append(close); k += 2; continue }
                    i = k + 1
                    return out.isEmpty ? nil : String(decoding: out, as: UTF16.self)
                }
                out.append(u[k]); k += 1
            }
            return nil
        }

        mutating func aliasName() -> String {
            let a = i
            while let x = at(i), (x >= 65 && x <= 90) || (x >= 97 && x <= 122) || (x >= 48 && x <= 57) || x == 95 { i += 1 }
            return string(a, i)
        }

        /// Blank space and comments, as `rules` reads them. An unterminated `/*` moves past the end (`matchingClose`
        /// then fails).
        mutating func skipTrivia(_ rules: Rules) {
            let o = Self.options(rules)
            while let c = at(i) {
                if Self.isSpace(c) { i += 1; continue }
                if c == 45, at(i + 1) == 45, rules != .mongo {   // --
                    if o.strictDashComments, let n = at(i + 2), !Self.isSpace(n) { break }
                    while let x = at(i), x != 10 { i += 1 }
                    continue
                }
                if c == 35, o.hashComments {   // #
                    while let x = at(i), x != 10 { i += 1 }
                    continue
                }
                if c == 47, at(i + 1) == 47, rules == .mongo {   // //
                    while let x = at(i), x != 10 { i += 1 }
                    continue
                }
                if c == 47, at(i + 1) == 42 {   // /* */
                    var depth = 1
                    i += 2
                    while depth > 0, i < u.count {
                        if u[i] == 42, at(i + 1) == 47 { depth -= 1; i += 2; continue }
                        if o.nestedComments, u[i] == 47, at(i + 1) == 42 { depth += 1; i += 2; continue }
                        i += 1
                    }
                    if depth > 0 { i = u.count + 1; return }
                    continue
                }
                break
            }
        }

        /// With `i` just after an opening parenthesis: the offset of the one that closes it, or nil when a
        /// parenthesis, string or comment is left open.
        mutating func matchingClose(_ rules: Rules) -> Int? {
            let o = Self.options(rules)
            var depth = 1
            while i < u.count {
                let before = i
                skipTrivia(rules)
                if i > u.count { return nil }
                if i != before { continue }
                let c = u[i]
                switch c {
                case 40: depth += 1; i += 1
                case 41:
                    depth -= 1
                    if depth == 0 { return i }
                    i += 1
                case 39:   // '…'
                    let escapes: Bool
                    switch o.single {
                    case .always: escapes = true
                    case .never: escapes = false
                    case .ePrefixOnly: escapes = i > 0 && (u[i - 1] == 69 || u[i - 1] == 101) && (i < 2 || !Self.isWordPart(u[i - 2]))
                    }
                    guard skipQuoted(close: 39, backslash: escapes) else { return nil }
                case 34:
                    guard skipQuoted(close: 34, backslash: o.double) else { return nil }
                case 96:
                    guard skipQuoted(close: 96, backslash: rules == .mongo) else { return nil }
                case 91 where o.bracketIdentifiers:
                    guard skipQuoted(close: 93, backslash: false) else { return nil }
                case 36 where o.dollarQuotes:
                    var j = i + 1
                    if let f = at(j), Self.isWordStart(f) { while let x = at(j), Self.isWordPart(x), x != 36 { j += 1 } }
                    if at(j) == 36 {
                        let tag = Array(u[i...j])
                        var k = j + 1
                        var found = false
                        while k + tag.count <= u.count {
                            if Array(u[k..<(k + tag.count)]) == tag { found = true; break }
                            k += 1
                        }
                        guard found else { return nil }
                        i = k + tag.count
                    } else {
                        i += 1
                    }
                default: i += 1
                }
            }
            return nil
        }

        /// From an opening quote at `i` to just after its closing one; false when it is never closed.
        private mutating func skipQuoted(close: UInt16, backslash: Bool) -> Bool {
            var k = i + 1
            while k < u.count {
                let c = u[k]
                if backslash, c == 92 { k += 2; continue }
                if c == close {
                    if at(k + 1) == close { k += 2; continue }   // '' "" `` ]] stand for one
                    i = k + 1
                    return true
                }
                k += 1
            }
            return false
        }

        static func options(_ rules: Rules) -> SQLReadOnly.Lexer.Options {
            switch rules {
            case .sql(let d): return .native(d)
            case .mongo:
                return SQLReadOnly.Lexer.Options(single: .always, double: true, hashComments: false, nestedComments: false,
                                                 strictDashComments: false, dollarQuotes: false, bracketIdentifiers: false)
            }
        }
    }
}

// MARK: - Aliases

/// The short names (`@shop`) the blocks use for open databases.
enum GlobalSQLAlias {
    /// A connection's (or database's) name folded to `a–z0-9_`.
    static func slug(_ name: String) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: Locale(identifier: "en"))
            .lowercased()
        var out = ""
        var lastUnderscore = false
        for ch in folded.unicodeScalars {
            if (ch.value >= 97 && ch.value <= 122) || (ch.value >= 48 && ch.value <= 57) {
                out.unicodeScalars.append(ch); lastUnderscore = false
            } else if !lastUnderscore, !out.isEmpty {
                out.append("_"); lastUnderscore = true
            }
        }
        while out.hasSuffix("_") { out.removeLast() }
        if out.isEmpty { out = "db" }
        if let f = out.unicodeScalars.first, f.value >= 48 && f.value <= 57 { out = "db_" + out }
        return out
    }

    /// One alias per open database, in order: the connection's slug, plus `_<database>` when the connection has more
    /// than one open; `_2`, `_3`… for a name already taken.
    static func make(_ items: [(connection: String, database: String, connectionHasSeveral: Bool)]) -> [String] {
        var used = Set<String>()
        return items.map { item in
            var base = slug(item.connection)
            if item.connectionHasSeveral, !item.database.isEmpty { base += "_" + slug(item.database) }
            var name = base
            var n = 2
            while used.contains(name) { name = "\(base)_\(n)"; n += 1 }
            used.insert(name)
            return name
        }
    }
}

// MARK: - Values in the local database

/// How a source column is stored in the local SQLite database. The tables are STRICT: numbers and booleans go in
/// `ANY` columns (bound as integer or real when they read as one exactly, else kept as text, so a long decimal or an
/// unsigned 64-bit number never loses digits), everything else in TEXT columns (so `007` stays `007`). A plain
/// NUMERIC column would round a decimal past 15 digits and turn `007` into 7.
enum GlobalSQLValues {
    enum Local: Equatable, Sendable {
        case null, integer(Int64), real(Double), text(String)
    }

    /// The column's declared type in the local table.
    static func declared(_ c: SQLTypeClass) -> String {
        switch c {
        case .integer, .decimal, .float, .boolean: return "ANY"
        default: return "TEXT"
        }
    }

    /// A source cell as the local database keeps it.
    static func local(_ v: Cell, _ c: SQLTypeClass) -> Local {
        guard let v else { return .null }
        switch c {
        case .integer:
            if let n = Int64(v) { return .integer(n) }
            return .text(v)
        case .float:
            if let d = Double(v), d.isFinite { return .real(d) }
            return .text(v)
        case .decimal:
            // Exactly an integer, or at most 15 significant digits (what a double keeps): a number; else the text.
            if let n = Int64(v) { return .integer(n) }
            if significantDigits(v) <= 15, let d = Double(v), d.isFinite { return .real(d) }
            return .text(v)
        case .boolean:
            switch v.lowercased() {
            case "t", "true", "1", "yes", "on": return .integer(1)
            case "f", "false", "0", "no", "off": return .integer(0)
            default: return .text(v)
            }
        case .timestamp, .time:
            return .text(isoOffset(v))
        default:
            return .text(v)
        }
    }

    /// Digits of a decimal written plainly, without leading zeros, sign or point (99 for anything that is not one).
    static func significantDigits(_ v: String) -> Int {
        var digits = 0
        var leading = true
        for ch in v.utf8 {
            switch ch {
            case 48:
                if !leading { digits += 1 }
            case 49...57:
                leading = false; digits += 1
            case 43, 45, 46: continue
            default: return 99
            }
        }
        return digits
    }

    /// PostgreSQL writes an offset as `+01`; SQLite's date functions read `+01:00`.
    static func isoOffset(_ v: String) -> String {
        let u = Array(v.utf8)
        let n = u.count
        guard n >= 4 else { return v }
        let sign = u[n - 3]
        if sign == 43 || sign == 45, (48...57).contains(u[n - 2]), (48...57).contains(u[n - 1]), (48...57).contains(u[n - 4]) {
            return v + ":00"
        }
        return v
    }
}

// MARK: - The columns a block will return

/// The column names a block's SELECT will most likely return, before it is read: for completion in the final
/// statement. Its select list's names and aliases, and `*` / `t.*` from the source's catalog. A guess: what it cannot
/// name (an expression without an alias) is left out, and once the block is read its real columns are used instead.
enum GlobalSQLColumns {
    static func guess(_ body: String, catalog: SchemaCatalog) -> [String] {
        let u = Array(body.utf16)
        guard let (listStart, listEnd) = selectList(u) else { return [] }
        let items = split(u, listStart, listEnd)
        let tables = fromTables(String(decoding: u[listEnd..<u.count], as: UTF16.self), catalog: catalog)
        var out: [String] = []
        for (n, raw) in items.enumerated() {
            var item = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if n == 0, let re = try? NSRegularExpression(pattern: #"(?i)^(?:DISTINCT|ALL)\s+|^TOP\s*\(?\s*\d+\s*\)?\s+"#) {
                while let m = re.firstMatch(in: item, range: NSRange(location: 0, length: (item as NSString).length)) {
                    item = (item as NSString).substring(from: m.range.length)
                }
            }
            if item == "*" {
                for t in tables { out += t.table.columns }
            } else if item.hasSuffix(".*") {
                let q = unquote(String(item.dropLast(2)).components(separatedBy: ".").last ?? "").lowercased()
                if let t = tables.first(where: { $0.alias?.lowercased() == q || $0.table.name.lowercased() == q }) { out += t.table.columns }
            } else if let name = name(of: item) {
                out.append(name)
            }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.lowercased()).inserted }
    }

    /// The name an item of the select list gets: its alias (`… AS x`, `… x`), else the column it names (`t.x`).
    static func name(of item: String) -> String? {
        let ident = #"(?:[A-Za-z_][A-Za-z0-9_$]*|"(?:[^"]|"")+"|`(?:[^`]|``)+`|\[[^\]]+\])"#
        let ns = item as NSString
        let all = NSRange(location: 0, length: ns.length)
        if let re = try? NSRegularExpression(pattern: "^(?:" + ident + #"\s*\.\s*)*("# + ident + ")$"),
           let m = re.firstMatch(in: item, range: all) {
            return unquote(ns.substring(with: m.range(at: 1)))
        }
        // An alias: after AS, or right after a name, a closing bracket or quote (`a + b` has none).
        if let re = try? NSRegularExpression(pattern: #"(?i)(?:\sAS\s+|[A-Za-z0-9_)'"`\]]\s+)("# + ident + ")$"),
           let m = re.firstMatch(in: item, range: all) {
            let n = unquote(ns.substring(with: m.range(at: 1)))
            let words: Set<String> = ["end", "null", "true", "false", "desc", "asc"]
            return words.contains(n.lowercased()) ? nil : n
        }
        return nil
    }

    static func unquote(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.count >= 2, let f = t.first, let l = t.last else { return t }
        if (f == "\"" && l == "\"") || (f == "`" && l == "`") || (f == "[" && l == "]") {
            let inner = String(t.dropFirst().dropLast())
            return f == "[" ? inner : inner.replacingOccurrences(of: String(f) + String(f), with: String(f))
        }
        return t
    }

    /// Where the first top-level select list starts and ends (at its FROM, or the end of the text).
    private static func selectList(_ u: [UInt16]) -> (Int, Int)? {
        var start: Int?
        var depth = 0
        var i = 0
        while i < u.count {
            let c = u[i]
            if c == 39 || c == 34 || c == 96 || c == 91 {   // ' " ` [
                let close: UInt16 = c == 91 ? 93 : c
                i += 1
                while i < u.count && u[i] != close { i += 1 }
                i += 1; continue
            }
            if c == 45, i + 1 < u.count, u[i + 1] == 45 { while i < u.count && u[i] != 10 { i += 1 }; continue }
            if c == 40 { depth += 1 } else if c == 41 { depth -= 1 }
            if depth == 0, isWordStart(u, i) {
                if start == nil, word(u, i, "select") { start = i + 6 }
                else if let s = start, word(u, i, "from") { return (s, i) }
            }
            i += 1
        }
        return start.map { ($0, u.count) }
    }

    private static func isWordStart(_ u: [UInt16], _ i: Int) -> Bool {
        i == 0 || !isWordChar(u[i - 1])
    }
    private static func isWordChar(_ c: UInt16) -> Bool {
        (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36
    }
    private static func word(_ u: [UInt16], _ i: Int, _ w: String) -> Bool {
        let wu = Array(w.utf16)
        guard i + wu.count <= u.count else { return false }
        for k in 0..<wu.count where (u[i + k] | 0x20) != wu[k] { return false }
        return i + wu.count == u.count || !isWordChar(u[i + wu.count])
    }

    /// The select list's items, split at its top-level commas.
    private static func split(_ u: [UInt16], _ a: Int, _ b: Int) -> [String] {
        var out: [String] = []
        var depth = 0, from = a, i = a
        while i < b {
            let c = u[i]
            if c == 39 || c == 34 || c == 96 || c == 91 {
                let close: UInt16 = c == 91 ? 93 : c
                i += 1
                while i < b && u[i] != close { i += 1 }
            } else if c == 40 { depth += 1 } else if c == 41 { depth -= 1 } else if c == 44 && depth == 0 {
                out.append(String(decoding: u[from..<i], as: UTF16.self)); from = i + 1
            }
            i += 1
        }
        out.append(String(decoding: u[from..<min(b, u.count)], as: UTF16.self))
        return out
    }

    /// The tables after FROM and JOIN that the catalog knows, with their alias.
    private static func fromTables(_ rest: String, catalog: SchemaCatalog) -> [(table: SchemaCatalog.Table, alias: String?)] {
        let ident = #"(?:[A-Za-z_][A-Za-z0-9_$]*|"(?:[^"]|"")+"|`(?:[^`]|``)+`|\[[^\]]+\])"#
        let pattern = #"(?i)\b(?:FROM|JOIN)\s+((?:"# + ident + #"\s*\.\s*)*"# + ident + #")(?:\s+(?:AS\s+)?([A-Za-z_][A-Za-z0-9_]*))?"#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
        let keywords: Set<String> = ["where", "join", "left", "right", "inner", "outer", "full", "cross", "on", "using",
                                     "group", "order", "limit", "having", "union", "natural", "window", "offset", "fetch"]
        let ns = rest as NSString
        var out: [(SchemaCatalog.Table, String?)] = []
        for m in re.matches(in: rest, range: NSRange(location: 0, length: ns.length)) {
            let parts = ns.substring(with: m.range(at: 1)).components(separatedBy: ".").map(unquote)
            let name = parts.last?.lowercased() ?? ""
            let schema = parts.count > 1 ? parts[parts.count - 2].lowercased() : nil
            let found = catalog.tables.first { $0.name.lowercased() == name && (schema == nil || $0.schema?.lowercased() == schema) }
                ?? catalog.tables.first { $0.name.lowercased() == name }
            guard let t = found else { continue }
            var alias: String?
            if m.range(at: 2).location != NSNotFound {
                let a = ns.substring(with: m.range(at: 2))
                if !keywords.contains(a.lowercased()) { alias = a }
            }
            out.append((t, alias))
        }
        return out
    }
}
