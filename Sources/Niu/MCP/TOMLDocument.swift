import Foundation

/// A TOML 1.0 file read for editing one entry of it (Codex's `config.toml`, see `MCPClients.swift`): every value is
/// parsed and checked, and each table header and each `key = value` keeps the byte range of its lines, so an edit can
/// take out exactly those lines and leave every other byte as it was. TOML 1.1's relaxations that Codex's reader may
/// accept (`\e`, `\xHH`, line breaks and a trailing comma in inline tables, times without seconds) are accepted too.
///
/// Checked: the syntax of keys, strings, numbers, booleans, dates and times, arrays and inline tables; a key defined
/// twice in the same table; a table header (`[a.b]`) written twice. Not checked: the rarer conflicts between a dotted
/// key and a header for the same table, which the client's own reader still refuses.
struct TOMLDocument: Sendable {
    indirect enum Value: Sendable, Equatable {
        case string(String), integer(String), float(String), bool(Bool), datetime(String)
        case array([Value])
        case table([Member])

        var string: String? { if case .string(let s) = self { return s }; return nil }
        var bool: Bool? { if case .bool(let b) = self { return b }; return nil }
    }

    struct Member: Sendable, Equatable {
        let key: String
        let value: Value
    }

    /// `[a.b]` or `[[a.b]]`: its key path and the byte range of its line (`end` is past the line break).
    struct Header: Sendable {
        let path: [String]
        let isArray: Bool
        /// Which element of the array of tables (`[[a.b]]`), counted from 0; 0 for a plain table.
        let element: Int
        let start: Int
        let end: Int
    }

    /// `key = value`: the table it is in (index into `headers`; nil at the top), its key, its whole path from the top,
    /// and the byte range of its lines (from the start of its first line to past the line break after the value).
    struct Pair: Sendable {
        let header: Int?
        let key: [String]
        let path: [String]
        let start: Int
        let end: Int
        let value: Value
    }

    struct ParseError: Error, Sendable, Equatable {
        let line: Int
        let message: String
        var description: String { String(format: L("line %d: %@"), line, message) }
    }

    let bytes: [UInt8]
    let headers: [Header]
    let pairs: [Pair]

    init(_ text: String) throws(ParseError) {
        var parser = TOMLParser(Array(text.utf8))
        try parser.document()
        bytes = parser.b
        headers = parser.headers
        pairs = parser.pairs
    }

    /// Every value that is not a table, with its path from the top (inline tables opened; the element of an array of
    /// tables as a path component `[n]`).
    func leaves() -> [(path: [String], value: Value)] {
        var out: [(path: [String], value: Value)] = []
        func walk(_ path: [String], _ v: Value) {
            if case .table(let members) = v { for m in members { walk(path + [m.key], m.value) } } else { out.append((path, v)) }
        }
        for p in pairs {
            var base: [String] = []
            if let h = p.header {
                base = headers[h].path
                if headers[h].isArray { base.append("[\(headers[h].element)]") }
            }
            walk(base + p.key, p.value)
        }
        return out
    }
}

/// The parser behind `TOMLDocument`: one pass over the bytes.
private struct TOMLParser {
    let b: [UInt8]
    var i = 0
    var headers: [TOMLDocument.Header] = []
    var pairs: [TOMLDocument.Pair] = []

    init(_ bytes: [UInt8]) { b = bytes }

    private static let quote: UInt8 = 0x22, apostrophe: UInt8 = 0x27, backslash: UInt8 = 0x5C, hash: UInt8 = 0x23
    private static let lf: UInt8 = 0x0A, cr: UInt8 = 0x0D, space: UInt8 = 0x20, tab: UInt8 = 0x09

    private func peek(_ o: Int = 0) -> UInt8? { i + o < b.count ? b[i + o] : nil }

    private func fail(_ message: String) -> TOMLDocument.ParseError {
        var line = 1
        for k in 0..<min(i, b.count) where b[k] == Self.lf { line += 1 }
        return TOMLDocument.ParseError(line: line, message: message)
    }

    private mutating func eat(_ c: UInt8) -> Bool {
        if peek() == c { i += 1; return true }
        return false
    }

    private mutating func skipSpaces() { while let c = peek(), c == Self.space || c == Self.tab { i += 1 } }

    /// A control character other than tab is not allowed in comments and strings.
    private static func isControl(_ c: UInt8) -> Bool { (c < 0x20 && c != tab) || c == 0x7F }

    private mutating func skipComment() throws(TOMLDocument.ParseError) {
        guard peek() == Self.hash else { return }
        while let c = peek(), c != Self.lf {
            if c == Self.cr, peek(1) == Self.lf { return }
            if Self.isControl(c) { throw fail(L("a control character in a comment")) }
            i += 1
        }
    }

    /// Spaces, an optional comment, then a line break or the end of the file.
    private mutating func lineEnd() throws(TOMLDocument.ParseError) {
        skipSpaces()
        try skipComment()
        if i >= b.count { return }
        if peek() == Self.lf { i += 1; return }
        if peek() == Self.cr, peek(1) == Self.lf { i += 2; return }
        throw fail(L("expected the end of the line"))
    }

    /// Spaces, comments and line breaks (inside arrays and inline tables).
    private mutating func skipBlank() throws(TOMLDocument.ParseError) {
        while true {
            skipSpaces()
            if peek() == Self.hash { try skipComment() }
            if peek() == Self.lf { i += 1 } else if peek() == Self.cr, peek(1) == Self.lf { i += 2 } else { return }
        }
    }

    // MARK: document

    mutating func document() throws(TOMLDocument.ParseError) {
        var current: Int?
        var tableID = ""
        var tables = Set<String>()
        var arrayCounts: [String: Int] = [:]
        var keys = Set<String>()
        while i < b.count {
            let lineStart = i
            skipSpaces()
            guard let c = peek() else { break }
            if c == Self.hash || c == Self.lf || c == Self.cr { try lineEnd(); continue }
            if c == 0x5B {   // [
                let isArray = peek(1) == 0x5B
                i += isArray ? 2 : 1
                skipSpaces()
                let path = try key()
                guard eat(0x5D), !isArray || eat(0x5D) else { throw fail(L("expected ] after the table name")) }
                try lineEnd()
                let joined = path.joined(separator: "\u{1F}")
                var element = 0
                if isArray {
                    element = arrayCounts[joined, default: 0]
                    arrayCounts[joined] = element + 1
                    tableID = joined + "[\(element)]"
                } else {
                    guard tables.insert(joined).inserted else {
                        throw fail(String(format: L("the table [%@] is defined twice"), path.joined(separator: ".")))
                    }
                    tableID = joined
                }
                headers.append(.init(path: path, isArray: isArray, element: element, start: lineStart, end: i))
                current = headers.count - 1
            } else {
                let k = try key()
                guard eat(0x3D) else { throw fail(L("expected = after the key")) }   // =
                skipSpaces()
                let v = try value(depth: 0)
                try lineEnd()
                guard keys.insert(tableID + "\u{1E}" + k.joined(separator: "\u{1F}")).inserted else {
                    throw fail(String(format: L("the key %@ is defined twice"), k.joined(separator: ".")))
                }
                let base = current.map { headers[$0].path } ?? []
                pairs.append(.init(header: current, key: k, path: base + k, start: lineStart, end: i, value: v))
            }
        }
    }

    // MARK: keys

    private static func isBare(_ c: UInt8) -> Bool {
        (c >= 0x41 && c <= 0x5A) || (c >= 0x61 && c <= 0x7A) || (c >= 0x30 && c <= 0x39) || c == 0x5F || c == 0x2D
    }

    /// A dotted key; leaves the spaces after it consumed.
    private mutating func key() throws(TOMLDocument.ParseError) -> [String] {
        var parts: [String] = []
        repeat {
            skipSpaces()
            parts.append(try simpleKey())
            skipSpaces()
        } while eat(0x2E)   // .
        return parts
    }

    private mutating func simpleKey() throws(TOMLDocument.ParseError) -> String {
        guard let c = peek() else { throw fail(L("expected a key")) }
        if c == Self.quote {
            if peek(1) == Self.quote, peek(2) == Self.quote { throw fail(L("expected a key")) }
            return try basicString()
        }
        if c == Self.apostrophe {
            if peek(1) == Self.apostrophe, peek(2) == Self.apostrophe { throw fail(L("expected a key")) }
            return try literalString()
        }
        let s = i
        while let c = peek(), Self.isBare(c) { i += 1 }
        guard i > s else { throw fail(L("expected a key")) }
        return String(decoding: b[s..<i], as: UTF8.self)
    }

    // MARK: strings

    private mutating func hex(_ n: Int) throws(TOMLDocument.ParseError) -> UInt32 {
        var v: UInt32 = 0
        for _ in 0..<n {
            guard let c = peek(), let d = Self.hexDigit(c) else { throw fail(L("an invalid escape in a string")) }
            v = v * 16 + d
            i += 1
        }
        return v
    }

    private static func hexDigit(_ c: UInt8) -> UInt32? {
        switch c {
        case 0x30...0x39: return UInt32(c - 0x30)
        case 0x41...0x46: return UInt32(c - 0x41 + 10)
        case 0x61...0x66: return UInt32(c - 0x61 + 10)
        default: return nil
        }
    }

    /// After a backslash: the escaped character, appended as UTF-8.
    private mutating func escape(into out: inout [UInt8]) throws(TOMLDocument.ParseError) {
        guard let c = peek() else { throw fail(L("an invalid escape in a string")) }
        i += 1
        let simple: [UInt8: UInt8] = [0x62: 0x08, 0x74: 0x09, 0x6E: 0x0A, 0x66: 0x0C, 0x72: 0x0D, 0x65: 0x1B,
                                      Self.quote: Self.quote, Self.backslash: Self.backslash]
        if let s = simple[c] { out.append(s); return }
        let scalarValue: UInt32
        switch c {
        case 0x75: scalarValue = try hex(4)   // u
        case 0x55: scalarValue = try hex(8)   // U
        case 0x78: scalarValue = try hex(2)   // x
        default: throw fail(L("an invalid escape in a string"))
        }
        guard let scalar = Unicode.Scalar(scalarValue) else { throw fail(L("an invalid escape in a string")) }
        out.append(contentsOf: Array(String(Character(scalar)).utf8))
    }

    private mutating func basicString() throws(TOMLDocument.ParseError) -> String {
        i += 1
        var out: [UInt8] = []
        while true {
            guard let c = peek() else { throw fail(L("a string is not closed")) }
            if c == Self.quote { i += 1; break }
            if c == Self.backslash { i += 1; try escape(into: &out); continue }
            if c == Self.lf || c == Self.cr { throw fail(L("a string is not closed")) }
            if Self.isControl(c) { throw fail(L("a control character in a string")) }
            out.append(c)
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    private mutating func literalString() throws(TOMLDocument.ParseError) -> String {
        i += 1
        let s = i
        while true {
            guard let c = peek() else { throw fail(L("a string is not closed")) }
            if c == Self.apostrophe { break }
            if c == Self.lf || c == Self.cr { throw fail(L("a string is not closed")) }
            if Self.isControl(c) { throw fail(L("a control character in a string")) }
            i += 1
        }
        defer { i += 1 }
        return String(decoding: b[s..<i], as: UTF8.self)
    }

    /// `"""…"""` (escapes on) or `'''…'''` (escapes off). A line break right after the opening quotes is dropped.
    private mutating func multilineString(_ q: UInt8) throws(TOMLDocument.ParseError) -> String {
        i += 3
        if peek() == Self.lf { i += 1 } else if peek() == Self.cr, peek(1) == Self.lf { i += 2 }
        var out: [UInt8] = []
        while true {
            guard let c = peek() else { throw fail(L("a string is not closed")) }
            if c == q, peek(1) == q, peek(2) == q {
                var n = 3
                while peek(n) == q { n += 1 }
                if n > 5 { throw fail(L("a string is not closed")) }
                out.append(contentsOf: [UInt8](repeating: q, count: n - 3))
                i += n
                break
            }
            if q == Self.quote, c == Self.backslash {
                // A backslash at the end of a line trims the line break and the white space after it.
                var j = i + 1
                while j < b.count, b[j] == Self.space || b[j] == Self.tab { j += 1 }
                if j < b.count, b[j] == Self.lf || (b[j] == Self.cr && j + 1 < b.count && b[j + 1] == Self.lf) {
                    i = j
                    while let w = peek(), w == Self.space || w == Self.tab || w == Self.lf || w == Self.cr { i += 1 }
                    continue
                }
                i += 1
                try escape(into: &out)
                continue
            }
            if c == Self.cr, peek(1) == Self.lf { out.append(contentsOf: [Self.cr, Self.lf]); i += 2; continue }
            if c != Self.lf, Self.isControl(c) { throw fail(L("a control character in a string")) }
            out.append(c)
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    // MARK: values

    private mutating func value(depth: Int) throws(TOMLDocument.ParseError) -> TOMLDocument.Value {
        guard depth < 100 else { throw fail(L("values are nested too deeply")) }
        guard let c = peek() else { throw fail(L("expected a value")) }
        switch c {
        case Self.quote:
            if peek(1) == Self.quote, peek(2) == Self.quote { return .string(try multilineString(Self.quote)) }
            return .string(try basicString())
        case Self.apostrophe:
            if peek(1) == Self.apostrophe, peek(2) == Self.apostrophe { return .string(try multilineString(Self.apostrophe)) }
            return .string(try literalString())
        case 0x5B:
            return try array(depth: depth)
        case 0x7B:
            return try inlineTable(depth: depth)
        default:
            return try scalar()
        }
    }

    private mutating func array(depth: Int) throws(TOMLDocument.ParseError) -> TOMLDocument.Value {
        i += 1
        var items: [TOMLDocument.Value] = []
        while true {
            try skipBlank()
            if eat(0x5D) { break }
            items.append(try value(depth: depth + 1))
            try skipBlank()
            if eat(0x2C) { continue }
            if eat(0x5D) { break }
            throw fail(L("expected , or ] in an array"))
        }
        return .array(items)
    }

    private mutating func inlineTable(depth: Int) throws(TOMLDocument.ParseError) -> TOMLDocument.Value {
        i += 1
        var members: [TOMLDocument.Member] = []
        var seen = Set<String>()
        while true {
            try skipBlank()
            if eat(0x7D) { break }
            let k = try key()
            guard eat(0x3D) else { throw fail(L("expected = after the key")) }
            skipSpaces()
            let v = try value(depth: depth + 1)
            guard seen.insert(k.joined(separator: "\u{1F}")).inserted else {
                throw fail(String(format: L("the key %@ is defined twice"), k.joined(separator: ".")))
            }
            Self.insert(k[...], v, into: &members)
            try skipBlank()
            if eat(0x2C) { continue }
            if eat(0x7D) { break }
            throw fail(L("expected , or } in an inline table"))
        }
        return .table(members)
    }

    /// A dotted key inside an inline table (`a.b = 1`) becomes nested tables.
    private static func insert(_ k: ArraySlice<String>, _ v: TOMLDocument.Value, into members: inout [TOMLDocument.Member]) {
        guard let first = k.first else { return }
        if k.count == 1 { members.append(.init(key: first, value: v)); return }
        if let n = members.firstIndex(where: { $0.key == first }), case .table(var inner) = members[n].value {
            insert(k.dropFirst(), v, into: &inner)
            members[n] = .init(key: first, value: .table(inner))
        } else {
            var inner: [TOMLDocument.Member] = []
            insert(k.dropFirst(), v, into: &inner)
            members.append(.init(key: first, value: .table(inner)))
        }
    }

    /// Booleans, numbers, dates and times: a run of the characters they are made of, then checked as a whole.
    private mutating func scalar() throws(TOMLDocument.ParseError) -> TOMLDocument.Value {
        func isTokenChar(_ c: UInt8) -> Bool { Self.isBare(c) || c == 0x2B || c == 0x2E || c == 0x3A }   // + . :
        let s = i
        while let c = peek(), isTokenChar(c) { i += 1 }
        // A date and a time separated by one space: "1979-05-27 07:32:00Z".
        if i - s == 10, peek() == Self.space, let d1 = peek(1), let d2 = peek(2), peek(3) == 0x3A,
           (0x30...0x39).contains(d1), (0x30...0x39).contains(d2) {
            i += 1
            while let c = peek(), isTokenChar(c) { i += 1 }
        }
        let token = String(decoding: b[s..<i], as: UTF8.self)
        if token == "true" { return .bool(true) }
        if token == "false" { return .bool(false) }
        if Self.matches(token, Self.integer) { return .integer(token) }
        if Self.matches(token, Self.float) { return .float(token) }
        if Self.matches(token, Self.dateTime) || Self.matches(token, Self.time) { return .datetime(token) }
        i = s
        throw fail(L("expected a value"))
    }

    private static let integer = #"[+-]?(0|[1-9](_?[0-9])*)|0x[0-9A-Fa-f](_?[0-9A-Fa-f])*|0o[0-7](_?[0-7])*|0b[01](_?[01])*"#
    private static let float = #"[+-]?(inf|nan)|[+-]?(0|[1-9](_?[0-9])*)(\.[0-9](_?[0-9])*([eE][+-]?[0-9](_?[0-9])*)?|[eE][+-]?[0-9](_?[0-9])*)"#
    private static let dateTime = #"[0-9]{4}-[0-9]{2}-[0-9]{2}([Tt ][0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?([Zz]|[+-][0-9]{2}:[0-9]{2})?)?"#
    private static let time = #"[0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?"#

    private static func matches(_ s: String, _ pattern: String) -> Bool {
        guard let re = try? NSRegularExpression(pattern: "^(?:" + pattern + ")$") else { return false }
        return re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }
}
