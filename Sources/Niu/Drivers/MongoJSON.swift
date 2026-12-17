import Foundation

/// Shell-style JSON for documents: what the person reads and edits.
///
/// Formatting rules (chosen so every value parses back to the same BSON type):
/// - Int32 plain (`42`), Int64 `Long('42')`, Decimal128 `Decimal128('1.50')`.
/// - Doubles always carry a fraction or exponent: an integral double prints as `1.0`, so editing
///   a document never turns a double into an int. NaN/Infinity print as `NaN`, `Infinity`, `-Infinity`.
/// - Dates `ISODate('2024-01-31T10:00:00.000Z')`, ids `ObjectId('…')`, UUID binaries `UUID('…')`,
///   other binaries `BinData(sub, 'base64')`, regexes `/re/flags`, timestamps `Timestamp({ t: 1, i: 2 })`.
enum MongoJSON {

    // MARK: formatting

    static func format(_ d: BSONDocument, pretty: Bool = true) -> String {
        var out = ""
        write(.document(d), pretty: pretty, indent: 0, into: &out)
        return out
    }

    static func format(_ v: BSON, pretty: Bool = true) -> String {
        var out = ""
        write(v, pretty: pretty, indent: 0, into: &out)
        return out
    }

    /// One-line preview for tree and table cells.
    static func shortValue(_ v: BSON, max: Int = 120) -> String {
        let s: String
        switch v {
        case .document(let d): s = "{ \(d.count) field\(d.count == 1 ? "" : "s") }"
        case .array(let a): s = "[ \(a.count) element\(a.count == 1 ? "" : "s") ]"
        case .string(let str): s = str.replacingOccurrences(of: "\n", with: "⏎ ")
        default: s = format(v, pretty: false)
        }
        guard s.count > max else { return s }
        return String(s.prefix(max)) + "…"
    }

    static func isIdentifier(_ k: String) -> Bool {
        guard let f = k.unicodeScalars.first, f == "_" || f == "$" || (f.isASCII && CharacterSet.letters.contains(f)) else { return false }
        return k.unicodeScalars.allSatisfy { $0 == "_" || $0 == "$" || ($0.isASCII && CharacterSet.alphanumerics.contains($0)) }
    }

    static func quote(_ s: String, _ q: Character = "'") -> String {
        // Nearly every key and value needs no escape: one pass over the bytes, no per-character work (most of the time a
        // large document's JSON took went here). Byte 0xE2 starts U+2028 and U+2029, so it takes the slow path.
        if let qa = q.asciiValue, !s.utf8.contains(where: { $0 < 0x20 || $0 == 0x5C || $0 == qa || $0 == 0xE2 }) {
            let qs = String(q)
            return qs + s + qs
        }
        var out = String(q)
        for u in s.unicodeScalars {
            switch u {
            case "\\": out += "\\\\"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            default:
                if Character(u) == q { out += "\\" + String(q) }
                else if u.value < 0x20 || u.value == 0x2028 || u.value == 0x2029 { out += String(format: "\\u%04x", u.value) }
                else { out.unicodeScalars.append(u) }
            }
        }
        out.append(q)
        return out
    }

    static func formatDouble(_ d: Double) -> String {
        if d.isNaN { return "NaN" }
        if d.isInfinite { return d < 0 ? "-Infinity" : "Infinity" }
        if d == d.rounded(), abs(d) < 1e16 {
            return (d == 0 && d.sign == .minus) ? "-0.0" : "\(Int64(d)).0"
        }
        return "\(d)"
    }

    /// Whole seconds in UTC ("yyyy-MM-ddTHH:mm:ssZ"). A value type, safe to share across the session queues (a shared
    /// ISO8601DateFormatter is a class not documented as thread-safe).
    private static let isoSeconds = Date.ISO8601FormatStyle(timeZone: TimeZone(identifier: "UTC")!)

    /// "yyyy-MM-ddTHH:mm:ss.SSSZ" in UTC: byte for byte what the ISO8601DateFormatter used before wrote
    /// (`.withInternetDateTime, .withFractionalSeconds`), checked over the whole range (see SelfTestConcurrency).
    static func isoString(ms: Int64) -> String? {
        // Years 0...9999 only; others fall back to a number of milliseconds.
        guard ms >= -62_167_219_200_000, ms <= 253_402_300_799_999 else { return nil }
        // Milliseconds from the integer: going through a Double date can round 0.123 down to 0.122.
        var secs = ms / 1000, frac = ms % 1000
        if frac < 0 { frac += 1000; secs -= 1 }
        var s = Date(timeIntervalSince1970: Double(secs)).formatted(isoSeconds)
        // The old formatter wrote the year as year-of-era, so 1 BC came out as 0001 (FormatStyle writes 0000). Kept.
        if s.hasPrefix("0000-") { s = "0001" + s.dropFirst(4) }
        s.removeLast()   // "Z"
        let f = String(frac)
        return s + "." + String(repeating: "0", count: 3 - f.count) + f + "Z"
    }

    static func uuidString(_ d: Data) -> String {
        let h = [UInt8](d).hex
        let c = Array(h)
        return String(c[0..<8]) + "-" + String(c[8..<12]) + "-" + String(c[12..<16]) + "-" + String(c[16..<20]) + "-" + String(c[20..<32])
    }

    private static func write(_ v: BSON, pretty: Bool, indent: Int, into out: inout String) {
        let pad = String(repeating: "  ", count: indent + 1)
        let closePad = String(repeating: "  ", count: indent)
        switch v {
        case .document(let d):
            if d.isEmpty { out += "{}"; return }
            out += pretty ? "{\n" : "{ "
            for (i, e) in d.elements.enumerated() {
                let k = e.key, val = e.value
                if pretty { out += pad }
                out += isIdentifier(k) ? k : quote(k)
                out += ": "
                write(val, pretty: pretty, indent: indent + 1, into: &out)
                if i < d.count - 1 { out += pretty ? ",\n" : ", " }
            }
            out += pretty ? "\n" + closePad + "}" : " }"
        case .array(let a):
            if a.isEmpty { out += "[]"; return }
            // Short arrays of scalars stay on one line.
            let inline = !pretty || (a.count <= 8 && a.allSatisfy { !$0.isContainer && format($0, pretty: false).count < 40 })
            out += inline ? "[ " : "[\n"
            for (i, val) in a.enumerated() {
                if !inline { out += pad }
                write(val, pretty: pretty, indent: indent + 1, into: &out)
                if i < a.count - 1 { out += inline ? ", " : ",\n" }
            }
            out += inline ? " ]" : "\n" + closePad + "]"
        case .double(let d): out += formatDouble(d)
        case .string(let s): out += quote(s)
        case .binary(let sub, let data):
            if sub == 4 && data.count == 16 { out += "UUID('\(uuidString(data))')" }
            else { out += "BinData(\(sub), '\(data.base64EncodedString())')" }
        case .undefined: out += "undefined"
        case .objectId(let o): out += "ObjectId('\(o.hex)')"
        case .bool(let b): out += b ? "true" : "false"
        case .datetime(let ms):
            if let iso = isoString(ms: ms) { out += "ISODate('\(iso)')" } else { out += "new Date(\(ms))" }
        case .null: out += "null"
        case .regex(let p, let o):
            if p.contains("\\/") || p.isEmpty || p.contains("\n") {
                out += "{ $regularExpression: { pattern: \(quote(p)), options: \(quote(o)) } }"
            } else {
                var esc = ""
                var prevBackslashes = 0
                for ch in p {
                    if ch == "/" && prevBackslashes % 2 == 0 { esc += "\\/" } else { esc.append(ch) }
                    prevBackslashes = ch == "\\" ? prevBackslashes + 1 : 0
                }
                out += "/\(esc)/\(o)"
            }
        case .javascript(let s): out += "Code(\(quote(s)))"
        case .symbol, .dbPointer: out += MongoEJSON.compact(v)
        case .codeWithScope(let code, let scope):
            out += "Code(\(quote(code)), "
            write(.document(scope), pretty: pretty, indent: indent, into: &out)
            out += ")"
        case .int32(let i): out += String(i)
        case .timestamp(let t, let i): out += "Timestamp({ t: \(t), i: \(i) })"
        case .int64(let i): out += "Long('\(i)')"
        case .decimal128(let b): out += "Decimal128('\(Decimal128Text.toString(b))')"
        case .minKey: out += "MinKey()"
        case .maxKey: out += "MaxKey()"
        }
    }

    // MARK: canonical Extended JSON (export)

    static func toEJSONCanonical(_ d: BSONDocument) -> String {
        var out = ""
        canonical(.document(d), into: &out)
        return out
    }

    private static func canonical(_ v: BSON, into out: inout String) {
        func j(_ s: String) -> String { quote(s, "\"") }
        switch v {
        case .document(let d):
            out += "{"
            for (i, e) in d.elements.enumerated() {
                let k = e.key, val = e.value
                out += j(k) + ":"
                canonical(val, into: &out)
                if i < d.count - 1 { out += "," }
            }
            out += "}"
        case .array(let a):
            out += "["
            for (i, val) in a.enumerated() { canonical(val, into: &out); if i < a.count - 1 { out += "," } }
            out += "]"
        case .double(let d):
            let s = d.isNaN ? "NaN" : d.isInfinite ? (d < 0 ? "-Infinity" : "Infinity") : formatDouble(d)
            out += "{\"$numberDouble\":\(j(s))}"
        case .string(let s): out += j(s)
        case .binary(let sub, let data):
            out += "{\"$binary\":{\"base64\":\(j(data.base64EncodedString())),\"subType\":\(j(String(format: "%02x", sub)))}}"
        case .undefined: out += "{\"$undefined\":true}"
        case .objectId(let o): out += "{\"$oid\":\(j(o.hex))}"
        case .bool(let b): out += b ? "true" : "false"
        case .datetime(let ms): out += "{\"$date\":{\"$numberLong\":\(j(String(ms)))}}"
        case .null: out += "null"
        case .regex(let p, let o): out += "{\"$regularExpression\":{\"pattern\":\(j(p)),\"options\":\(j(o))}}"
        case .javascript(let s): out += "{\"$code\":\(j(s))}"
        case .symbol, .dbPointer: out += MongoEJSON.compact(v)
        case .codeWithScope(let code, let scope):
            out += "{\"$code\":\(j(code)),\"$scope\":"
            canonical(.document(scope), into: &out)
            out += "}"
        case .int32(let i): out += "{\"$numberInt\":\(j(String(i)))}"
        case .timestamp(let t, let i): out += "{\"$timestamp\":{\"t\":\(t),\"i\":\(i)}}"
        case .int64(let i): out += "{\"$numberLong\":\(j(String(i)))}"
        case .decimal128(let b): out += "{\"$numberDecimal\":\(j(Decimal128Text.toString(b)))}"
        case .minKey: out += "{\"$minKey\":1}"
        case .maxKey: out += "{\"$maxKey\":1}"
        }
    }

    // MARK: parsing

    static func parse(_ text: String) throws -> BSON {
        var p = MongoJSONParser(text)
        let v = try p.parseValue()
        p.skipSpace()
        guard p.atEnd else { throw p.error("Unexpected text after the value") }
        return v
    }

    static func parseDocument(_ text: String) throws -> BSONDocument {
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return BSONDocument() }
        guard case .document(let d) = try parse(text) else { throw DBError("Expected a document in { }") }
        return d
    }
}

/// Recursive-descent reader for JSON plus mongosh syntax. Also used by the shell to read arguments.
struct MongoJSONParser {
    let chars: [Unicode.Scalar]
    var pos = 0
    /// How deep the value being read is nested (documents, arrays, function arguments).
    private var depth = 0
    /// Deeper text is refused with an error instead of recursing until the thread's stack runs out (BSON itself
    /// allows 100 levels; MongoDB refuses more).
    static let maxDepth = 200

    init(_ text: String) { chars = Array(text.unicodeScalars) }

    var atEnd: Bool { pos >= chars.count }
    func peek(_ o: Int = 0) -> Unicode.Scalar? { pos + o < chars.count ? chars[pos + o] : nil }

    func error(_ msg: String) -> DBError {
        var line = 1, col = 1
        for i in 0..<min(pos, chars.count) {
            if chars[i] == "\n" { line += 1; col = 1 } else { col += 1 }
        }
        return DBError("\(msg) at line \(line), column \(col)")
    }

    mutating func skipSpace() {
        while let c = peek() {
            if c == " " || c == "\t" || c == "\n" || c == "\r" || c == "\u{FEFF}" || c == "\u{A0}" { pos += 1; continue }
            if c == "/" && peek(1) == "/" {
                while let d = peek(), d != "\n" { _ = d; pos += 1 }
                continue
            }
            if c == "/" && peek(1) == "*" {
                pos += 2
                while pos < chars.count && !(chars[pos] == "*" && peek(1) == "/") { pos += 1 }
                pos = min(pos + 2, chars.count)
                continue
            }
            break
        }
    }

    mutating func expect(_ c: Unicode.Scalar) throws {
        skipSpace()
        guard peek() == c else { throw error("Expected '\(c)'") }
        pos += 1
    }

    mutating func consume(_ c: Unicode.Scalar) -> Bool {
        skipSpace()
        if peek() == c { pos += 1; return true }
        return false
    }

    static func isIdentStart(_ c: Unicode.Scalar) -> Bool {
        c == "_" || c == "$" || CharacterSet.letters.contains(c)
    }
    static func isIdentPart(_ c: Unicode.Scalar) -> Bool {
        isIdentStart(c) || CharacterSet.decimalDigits.contains(c)
    }

    mutating func identifier() -> String? {
        skipSpace()
        guard let c = peek(), Self.isIdentStart(c) else { return nil }
        var s = ""
        while let d = peek(), Self.isIdentPart(d) { s.unicodeScalars.append(d); pos += 1 }
        return s
    }

    mutating func parseValue() throws -> BSON {
        skipSpace()
        guard let c = peek() else { throw error("Expected a value") }
        depth += 1
        defer { depth -= 1 }
        if depth > Self.maxDepth { throw error("Nested more than \(Self.maxDepth) levels deep") }
        switch c {
        case "{": return try parseObject()
        case "[": return try parseArray()
        case "\"", "'": return .string(try parseString())
        case "/": return try parseRegex()
        case "-", "+", "0"..."9", ".": return try parseNumber()
        default:
            guard Self.isIdentStart(c) else { throw error("Unexpected character '\(c)'") }
            return try parseWord()
        }
    }

    mutating func parseString() throws -> String {
        skipSpace()
        guard let q = peek(), q == "\"" || q == "'" else { throw error("Expected a string") }
        pos += 1
        var s = String.UnicodeScalarView()
        while true {
            guard let c = peek() else { throw error("Unterminated string") }
            pos += 1
            if c == q { break }
            if c == "\\" {
                guard let e = peek() else { throw error("Unterminated string") }
                pos += 1
                switch e {
                case "n": s.append("\n")
                case "t": s.append("\t")
                case "r": s.append("\r")
                case "b": s.append("\u{8}")
                case "f": s.append("\u{C}")
                case "v": s.append("\u{B}")
                case "0": s.append("\0")
                case "\n": break
                case "x":
                    guard let v = hexValue(2) else { throw error("Bad \\x escape") }
                    s.append(Unicode.Scalar(v)!)
                case "u":
                    var v: UInt32
                    if peek() == "{" {
                        pos += 1
                        var h = ""
                        while let d = peek(), d != "}" { h.unicodeScalars.append(d); pos += 1 }
                        pos += 1
                        guard let x = UInt32(h, radix: 16) else { throw error("Bad \\u escape") }
                        v = x
                    } else {
                        guard let x = hexValue(4) else { throw error("Bad \\u escape") }
                        v = x
                        if (0xD800...0xDBFF).contains(v), peek() == "\\", peek(1) == "u" {
                            pos += 2
                            guard let lo = hexValue(4), (0xDC00...0xDFFF).contains(lo) else { throw error("Bad surrogate pair") }
                            v = 0x10000 + ((v - 0xD800) << 10) + (lo - 0xDC00)
                        }
                    }
                    s.append(Unicode.Scalar(v) ?? "\u{FFFD}")
                default: s.append(e)
                }
            } else {
                s.append(c)
            }
        }
        return String(s)
    }

    private mutating func hexValue(_ n: Int) -> UInt32? {
        guard pos + n <= chars.count else { return nil }
        var v: UInt32 = 0
        for _ in 0..<n {
            guard chars[pos].isASCII, let d = bsonHexNibble(UInt8(chars[pos].value)) else { return nil }
            v = v << 4 | UInt32(d)
            pos += 1
        }
        return v
    }

    mutating func parseNumber() throws -> BSON {
        skipSpace()
        let start = pos
        var negative = false
        if peek() == "+" || peek() == "-" { negative = peek() == "-"; pos += 1 }
        if let w = identifierAhead(), w == "Infinity" {
            pos += w.unicodeScalars.count
            return .double(negative ? -.infinity : .infinity)
        }
        if peek() == "0", peek(1) == "x" || peek(1) == "X" {
            pos += 2
            var h = ""
            while let c = peek(), c.isASCII, bsonHexNibble(UInt8(c.value)) != nil { h.unicodeScalars.append(c); pos += 1 }
            guard let v = Int64(h, radix: 16) else { throw error("Bad hex number") }
            return Self.intBSON(negative ? -v : v)
        }
        var isFloat = false
        while let c = peek() {
            if CharacterSet.decimalDigits.contains(c) { pos += 1 }
            else if c == "." { isFloat = true; pos += 1 }
            else if c == "e" || c == "E" {
                isFloat = true; pos += 1
                if peek() == "+" || peek() == "-" { pos += 1 }
            } else if c == "_" { pos += 1 }
            else { break }
        }
        let text = String(String.UnicodeScalarView(chars[start..<pos])).replacingOccurrences(of: "_", with: "")
        if !isFloat, let v = Int64(text) { return Self.intBSON(v) }
        guard let d = Double(text) else { throw error("Bad number '\(text)'") }
        return .double(d)
    }

    static func intBSON(_ v: Int64) -> BSON {
        if v >= Int64(Int32.min) && v <= Int64(Int32.max) { return .int32(Int32(v)) }
        return .int64(v)
    }

    private func identifierAhead() -> String? {
        var i = pos
        var s = ""
        while i < chars.count, Self.isIdentPart(chars[i]) { s.unicodeScalars.append(chars[i]); i += 1 }
        return s.isEmpty ? nil : s
    }

    mutating func parseRegex() throws -> BSON {
        pos += 1
        var pattern = ""
        var inClass = false
        while true {
            guard let c = peek(), c != "\n" else { throw error("Unterminated regular expression") }
            pos += 1
            if c == "\\" {
                guard let n = peek() else { throw error("Unterminated regular expression") }
                pos += 1
                if n == "/" { pattern += "/" } else { pattern.unicodeScalars.append(c); pattern.unicodeScalars.append(n) }
                continue
            }
            if c == "[" { inClass = true } else if c == "]" { inClass = false }
            if c == "/" && !inClass { break }
            pattern.unicodeScalars.append(c)
        }
        var flags = ""
        while let c = peek(), CharacterSet.letters.contains(c) { flags.unicodeScalars.append(c); pos += 1 }
        return .regex(pattern, String(flags.sorted()))
    }

    mutating func parseArray() throws -> BSON {
        try expect("[")
        var items: [BSON] = []
        while true {
            skipSpace()
            if consume("]") { break }
            items.append(try parseValue())
            skipSpace()
            if consume(",") { continue }
            if consume("]") { break }
            throw error("Expected ',' or ']' in array")
        }
        return .array(items)
    }

    mutating func parseKey() throws -> String {
        skipSpace()
        guard let c = peek() else { throw error("Expected a field name") }
        if c == "\"" || c == "'" { return try parseString() }
        if let id = identifier() { return id }
        if CharacterSet.decimalDigits.contains(c) || c == "-" {
            var s = ""
            while let d = peek(), CharacterSet.decimalDigits.contains(d) || d == "." || d == "-" { s.unicodeScalars.append(d); pos += 1 }
            return s
        }
        throw error("Expected a field name")
    }

    mutating func parseObject() throws -> BSON {
        try expect("{")
        var doc = BSONDocument()
        while true {
            skipSpace()
            if consume("}") { break }
            let key = try parseKey()
            try expect(":")
            doc.elements.append((key: key, value: try parseValue()))
            skipSpace()
            if consume(",") { continue }
            if consume("}") { break }
            throw error("Expected ',' or '}' in object")
        }
        return try Self.fromExtendedJSON(doc).map { $0 } ?? .document(doc)
    }

    // MARK: constructors and keywords

    mutating func parseArgs() throws -> [BSON] {
        try expect("(")
        var args: [BSON] = []
        while true {
            skipSpace()
            if consume(")") { break }
            args.append(try parseValue())
            if consume(",") { continue }
            if consume(")") { break }
            throw error("Expected ',' or ')'")
        }
        return args
    }

    mutating func parseWord() throws -> BSON {
        let wordStart = pos
        guard var word = identifier() else { throw error("Expected a value") }
        if word == "new" {
            guard let w = identifier() else { throw error("Expected a constructor after 'new'") }
            word = w
        }
        switch word {
        case "true": return .bool(true)
        case "false": return .bool(false)
        case "null": return .null
        case "undefined": return .undefined
        case "NaN": return .double(.nan)
        case "Infinity": return .double(.infinity)
        default: break
        }
        skipSpace()
        let args: [BSON] = peek() == "(" ? try parseArgs() : []
        func str(_ i: Int) -> String? { i < args.count ? args[i].stringValue : nil }
        func num(_ i: Int) -> Int64? {
            guard i < args.count else { return nil }
            switch args[i] {
            case .int32(let v): return Int64(v)
            case .int64(let v): return v
            case .double(let d) where d.isFinite: return Int64(d)
            case .string(let s): return Int64(s)
            default: return nil
            }
        }
        switch word {
        case "ObjectId", "ObjectID":
            guard let h = str(0) else { return .objectId(ObjectId()) }
            guard let o = ObjectId(hex: h) else { throw error("ObjectId needs 24 hex characters") }
            return .objectId(o)
        case "ISODate", "Date":
            if args.isEmpty { return .datetime(Int64(Date().timeIntervalSince1970 * 1000)) }
            if let s = str(0) {
                guard let ms = Self.parseDate(s) else { throw error("Can't read the date '\(s)'") }
                return .datetime(ms)
            }
            if args.count >= 2, let y = num(0), let mo = num(1) {
                var dc = DateComponents()
                dc.year = Int(y); dc.month = Int(mo) + 1; dc.day = Int(num(2) ?? 1)
                dc.hour = Int(num(3) ?? 0); dc.minute = Int(num(4) ?? 0); dc.second = Int(num(5) ?? 0)
                var cal = Calendar(identifier: .gregorian)
                cal.timeZone = TimeZone(identifier: "UTC")!
                let ms = Int64((cal.date(from: dc)?.timeIntervalSince1970 ?? 0) * 1000) + (num(6) ?? 0)
                return .datetime(ms)
            }
            if let n = num(0) { return .datetime(n) }
            throw error("Date needs a string or milliseconds")
        case "NumberLong", "Long", "Int64":
            if let s = str(0) {
                guard let v = Int64(s.trimmingCharacters(in: .whitespaces)) else { throw error("Bad Long '\(s)'") }
                return .int64(v)
            }
            guard let v = num(0) else { throw error("Long needs a number") }
            return .int64(v)
        case "NumberInt", "Int32":
            guard let v = num(0), let i = Int32(exactly: v) else { throw error("Int32 needs a 32-bit number") }
            return .int32(i)
        case "Double":
            guard !args.isEmpty else { throw error("Double needs a number") }
            switch args[0] {
            case .int32(let v): return .double(Double(v))
            case .int64(let v): return .double(Double(v))
            case .double(let d): return .double(d)
            case .string(let s): if let d = Double(s) { return .double(d) }
            default: break
            }
            throw error("Double needs a number")
        case "NumberDecimal", "Decimal128":
            let s: String
            switch args.first {
            case .string(let v)?: s = v
            case .int32(let v)?: s = String(v)
            case .int64(let v)?: s = String(v)
            case .double(let d)?: s = String(d)
            default: s = "0"
            }
            guard let b = Decimal128Text.parse(s) else { throw error("Bad Decimal128 '\(s)'") }
            return .decimal128(b)
        case "UUID":
            guard let s = str(0) else {
                return .binary(4, withUnsafeBytes(of: UUID().uuid) { Data($0) })
            }
            guard let d = Self.uuidData(s) else { throw error("Bad UUID '\(s)'") }
            return .binary(4, d)
        case "BinData":
            guard let sub = num(0), let b64 = str(1), let d = Data(base64Encoded: b64) else { throw error("BinData needs (subtype, 'base64')") }
            return .binary(UInt8(truncatingIfNeeded: sub), d)
        case "HexData":
            guard let sub = num(0), let hex = str(1), let d = Self.hexData(hex) else { throw error("HexData needs (subtype, 'hex')") }
            return .binary(UInt8(truncatingIfNeeded: sub), d)
        case "Timestamp":
            if case .document(let d)? = args.first {
                return .timestamp(UInt32(truncatingIfNeeded: d["t"]?.intValue ?? 0), UInt32(truncatingIfNeeded: d["i"]?.intValue ?? 0))
            }
            return .timestamp(UInt32(truncatingIfNeeded: num(0) ?? 0), UInt32(truncatingIfNeeded: num(1) ?? 0))
        case "MinKey": return .minKey
        case "MaxKey": return .maxKey
        case "Code":
            if args.count == 2, let code = str(0), let scope = args[1].documentValue { return .codeWithScope(code, scope) }
            guard args.count == 1 else { throw error("Code needs a string and an optional scope document") }
            return .javascript(str(0) ?? "")
        case "RegExp":
            guard let p = str(0) else { throw error("RegExp needs a pattern") }
            return .regex(p, String((str(1) ?? "").sorted()))
        default:
            pos = wordStart
            throw error("Unknown value '\(word)'")
        }
    }

    static func uuidData(_ s: String) -> Data? {
        let hex = s.replacingOccurrences(of: "-", with: "")
        guard hex.count == 32 else { return nil }
        return hexData(hex)
    }

    static func hexData(_ s: String) -> Data? {
        let u = Array(s.utf8)
        guard u.count % 2 == 0 else { return nil }
        var out = Data()
        var i = 0
        while i < u.count {
            guard let h = bsonHexNibble(u[i]), let l = bsonHexNibble(u[i + 1]) else { return nil }
            out.append(h << 4 | l)
            i += 2
        }
        return out
    }

    /// ISO 8601 with or without fraction/zone, or a bare date.
    static func parseDate(_ s: String) -> Int64? {
        let t = s.trimmingCharacters(in: .whitespaces)
        if let ms = fastISODate(t) { return ms }
        let f = ISO8601DateFormatter()
        f.timeZone = TimeZone(identifier: "UTC")
        let options: [ISO8601DateFormatter.Options] = [
            [.withInternetDateTime, .withFractionalSeconds],
            [.withInternetDateTime],
            [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate, .withFractionalSeconds],
            [.withFullDate, .withTime, .withColonSeparatorInTime, .withDashSeparatorInDate],
            [.withFullDate, .withDashSeparatorInDate],
        ]
        var candidates = [t, t.replacingOccurrences(of: " ", with: "T")]
        if t.hasSuffix("+00:00") { candidates.append(String(t.dropLast(6)) + "Z") }
        for c in candidates {
            for o in options {
                f.formatOptions = o
                if let d = f.date(from: c) { return Int64((d.timeIntervalSince1970 * 1000).rounded()) }
            }
        }
        if let ms = Int64(t) { return ms }
        return nil
    }

    /// `yyyy-MM-ddTHH:mm:ss[.f{1,3}]Z` for years 1600–9999, without a formatter (an import reads one date per cell or
    /// field, and making an ISO8601DateFormatter costs more than the rest of the document). The same milliseconds as the
    /// formatter path (the self-test compares them); anything else goes that way.
    static func fastISODate(_ s: String) -> Int64? {
        let u = Array(s.utf8)
        guard u.count >= 20, u.count <= 24, u[4] == 0x2D, u[7] == 0x2D, u[10] == 0x54, u[13] == 0x3A, u[16] == 0x3A,
              u[u.count - 1] == 0x5A else { return nil }
        func num(_ at: Int, _ n: Int) -> Int? {
            var v = 0
            for i in at..<(at + n) {
                let d = Int(u[i]) - 48
                guard d >= 0, d <= 9 else { return nil }
                v = v * 10 + d
            }
            return v
        }
        guard let y = num(0, 4), let mo = num(5, 2), let d = num(8, 2), let h = num(11, 2), let mi = num(14, 2),
              let se = num(17, 2) else { return nil }
        var ms = 0
        if u.count > 20 {
            let digits = u.count - 21
            guard u[19] == 0x2E, digits >= 1, digits <= 3, let f = num(20, digits) else { return nil }
            ms = f * [100, 10, 1][digits - 1]
        }
        guard y >= 1600, (1...12).contains(mo), h < 24, mi < 60, se < 60 else { return nil }
        let leap = (y % 4 == 0 && y % 100 != 0) || y % 400 == 0
        let dim = [31, leap ? 29 : 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31][mo - 1]
        guard d >= 1, d <= dim else { return nil }
        // Days from 1970-01-01 in the proleptic Gregorian calendar (H. Hinnant's days_from_civil).
        let yy = mo <= 2 ? y - 1 : y
        let era = yy / 400
        let yoe = yy - era * 400
        let doy = (153 * ((mo + 9) % 12) + 2) / 5 + d - 1
        let days = era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468
        return Int64(days) * 86_400_000 + Int64(h * 3600 + mi * 60 + se) * 1000 + Int64(ms)
    }

    // MARK: Extended JSON

    /// Turns `{ "$oid": … }` and the other Extended JSON wrappers into typed values.
    static func fromExtendedJSON(_ d: BSONDocument) throws -> BSON? {
        guard let first = d.elements.first, first.key.hasPrefix("$") else { return nil }
        let v = first.value
        func s(_ b: BSON?) -> String? {
            switch b {
            case .string(let x)?: return x
            case .int32(let i)?: return String(i)
            case .int64(let i)?: return String(i)
            case .double(let x)?: return String(x)
            default: return nil
            }
        }
        switch (first.key, d.count) {
        case ("$oid", 1):
            guard let h = s(v), let o = ObjectId(hex: h) else { throw DBError("Bad $oid") }
            return .objectId(o)
        case ("$date", 1):
            switch v {
            case .string(let x): guard let ms = parseDate(x) else { throw DBError("Bad $date '\(x)'") }; return .datetime(ms)
            case .int32(let i): return .datetime(Int64(i))
            case .int64(let i): return .datetime(i)
            case .double(let x): return .datetime(Int64(x))
            case .document(let inner): if let l = s(inner["$numberLong"]), let ms = Int64(l) { return .datetime(ms) }
            default: break
            }
            throw DBError("Bad $date")
        case ("$numberLong", 1):
            guard let x = s(v), let i = Int64(x) else { throw DBError("Bad $numberLong") }
            return .int64(i)
        case ("$numberInt", 1):
            guard let x = s(v), let i = Int32(x) else { throw DBError("Bad $numberInt") }
            return .int32(i)
        case ("$numberDouble", 1):
            guard let x = s(v) else { throw DBError("Bad $numberDouble") }
            switch x {
            case "Infinity": return .double(.infinity)
            case "-Infinity": return .double(-.infinity)
            case "NaN": return .double(.nan)
            default: guard let dv = Double(x) else { throw DBError("Bad $numberDouble") }; return .double(dv)
            }
        case ("$numberDecimal", 1):
            guard let x = s(v), let b = Decimal128Text.parse(x) else { throw DBError("Bad $numberDecimal") }
            return .decimal128(b)
        case ("$binary", 1):
            guard case .document(let inner) = v, let b64 = s(inner["base64"]), let data = Data(base64Encoded: b64),
                  let st = s(inner["subType"]), let sub = UInt8(st, radix: 16) else { throw DBError("Bad $binary") }
            return .binary(sub, data)
        case ("$binary", 2):
            guard let b64 = s(v), let data = Data(base64Encoded: b64), let st = s(d["$type"]), let sub = UInt8(st, radix: 16) else { return nil }
            return .binary(sub, data)
        case ("$uuid", 1):
            guard let x = s(v), let data = uuidData(x) else { throw DBError("Bad $uuid") }
            return .binary(4, data)
        case ("$timestamp", 1):
            guard case .document(let inner) = v else { throw DBError("Bad $timestamp") }
            return .timestamp(UInt32(truncatingIfNeeded: inner["t"]?.intValue ?? 0), UInt32(truncatingIfNeeded: inner["i"]?.intValue ?? 0))
        case ("$regularExpression", 1):
            guard case .document(let inner) = v, let p = s(inner["pattern"]) else { throw DBError("Bad $regularExpression") }
            return .regex(p, String((s(inner["options"]) ?? "").sorted()))
        case ("$minKey", 1): return .minKey
        case ("$maxKey", 1): return .maxKey
        case ("$undefined", 1): return .undefined
        case ("$dbPointer", 1):
            guard case .document(let p) = v, p.count == 2, case .string(let ns)? = p["$ref"],
                  case .objectId(let id)? = p["$id"] else { throw DBError("Bad $dbPointer") }
            return .dbPointer(ns, id)
        case ("$symbol", 1): return s(v).map { .symbol($0) }
        case ("$code", 1): return s(v).map { .javascript($0) }
        case ("$code", 2), ("$scope", 2):
            guard case .string(let code)? = d["$code"], case .document(let scope)? = d["$scope"] else { return nil }
            return .codeWithScope(code, scope)
        default: return nil
        }
    }
}
