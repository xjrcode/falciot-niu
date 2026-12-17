import Foundation
import Security

// MARK: - ObjectId

struct ObjectId: Hashable, Sendable {
    var bytes: [UInt8]

    private static let processUnique: [UInt8] = {
        var b = [UInt8](repeating: 0, count: 5)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        return b
    }()
    private static let counter = LockedValue<UInt32>({
        var b = [UInt8](repeating: 0, count: 4)
        _ = SecRandomCopyBytes(kSecRandomDefault, b.count, &b)
        return b.reduce(0) { $0 << 8 | UInt32($1) } & 0xFFFFFF
    }())

    /// A new id: 4-byte seconds, 5 random process bytes, 3-byte counter.
    init() {
        let t = UInt32(truncatingIfNeeded: Int(Date().timeIntervalSince1970))
        let c = ObjectId.counter.update { $0 = ($0 + 1) & 0xFFFFFF; return $0 }
        bytes = [UInt8(t >> 24), UInt8((t >> 16) & 0xff), UInt8((t >> 8) & 0xff), UInt8(t & 0xff)]
            + ObjectId.processUnique
            + [UInt8(c >> 16), UInt8((c >> 8) & 0xff), UInt8(c & 0xff)]
    }

    init?(hex: String) {
        let chars = Array(hex.utf8)
        guard chars.count == 24 else { return nil }
        var out = [UInt8]()
        out.reserveCapacity(12)
        var i = 0
        while i < 24 {
            guard let hi = bsonHexNibble(chars[i]), let lo = bsonHexNibble(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        bytes = out
    }

    init(raw: [UInt8]) { bytes = raw }

    var hex: String { bytes.hex }

    var date: Date {
        let t = bytes.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        return Date(timeIntervalSince1970: TimeInterval(t))
    }
}

func bsonHexNibble(_ c: UInt8) -> UInt8? {
    switch c {
    case 48...57: return c - 48
    case 65...70: return c - 55
    case 97...102: return c - 87
    default: return nil
    }
}

// MARK: - Values

enum BSON: Equatable, Sendable {
    case double(Double), string(String), document(BSONDocument), array([BSON]), binary(UInt8, Data), undefined,
         objectId(ObjectId), bool(Bool), datetime(Int64), null, regex(String, String), dbPointer(String, ObjectId),
         javascript(String), symbol(String), codeWithScope(String, BSONDocument),
         int32(Int32), timestamp(UInt32, UInt32), int64(Int64), decimal128([UInt8]), minKey, maxKey

    var typeName: String {
        switch self {
        case .double: return "Double"
        case .string: return "String"
        case .document: return "Object"
        case .array: return "Array"
        case .binary: return "Binary"
        case .undefined: return "Undefined"
        case .objectId: return "ObjectId"
        case .bool: return "Boolean"
        case .datetime: return "Date"
        case .null: return "Null"
        case .regex: return "Regex"
        case .dbPointer: return "DBPointer"
        case .javascript: return "JavaScript"
        case .symbol: return "Symbol"
        case .codeWithScope: return "JavaScript with scope"
        case .int32: return "Int32"
        case .timestamp: return "Timestamp"
        case .int64: return "Int64"
        case .decimal128: return "Decimal128"
        case .minKey: return "MinKey"
        case .maxKey: return "MaxKey"
        }
    }

    var isContainer: Bool {
        switch self {
        case .document, .array: return true
        default: return false
        }
    }

    /// Any numeric value as an integer (counts and sizes come back as int32, int64 or double).
    var intValue: Int? {
        switch self {
        case .int32(let v): return Int(v)
        case .int64(let v): return Int(v)
        case .double(let v) where v.isFinite: return Int(exactly: v.rounded(.towardZero))
        case .bool(let b): return b ? 1 : 0
        default: return nil
        }
    }

    var stringValue: String? {
        if case .string(let s) = self { return s }
        return nil
    }

    var documentValue: BSONDocument? {
        if case .document(let d) = self { return d }
        return nil
    }

    var arrayValue: [BSON]? {
        if case .array(let a) = self { return a }
        return nil
    }

    static func == (a: BSON, b: BSON) -> Bool {
        switch (a, b) {
        case let (.double(x), .double(y)): return x == y || (x.isNaN && y.isNaN)
        case let (.string(x), .string(y)): return x == y
        case let (.document(x), .document(y)): return x == y
        case let (.array(x), .array(y)): return x == y
        case let (.binary(s1, d1), .binary(s2, d2)): return s1 == s2 && d1 == d2
        case (.undefined, .undefined), (.null, .null), (.minKey, .minKey), (.maxKey, .maxKey): return true
        case let (.objectId(x), .objectId(y)): return x == y
        case let (.bool(x), .bool(y)): return x == y
        case let (.datetime(x), .datetime(y)): return x == y
        case let (.regex(p1, o1), .regex(p2, o2)): return p1 == p2 && o1 == o2
        case let (.dbPointer(ns1, id1), .dbPointer(ns2, id2)): return ns1 == ns2 && id1 == id2
        case let (.javascript(x), .javascript(y)): return x == y
        case let (.symbol(x), .symbol(y)): return x == y
        case let (.codeWithScope(x, a), .codeWithScope(y, b)): return x == y && a == b
        case let (.int32(x), .int32(y)): return x == y
        case let (.timestamp(t1, i1), .timestamp(t2, i2)): return t1 == t2 && i1 == i2
        case let (.int64(x), .int64(y)): return x == y
        case let (.decimal128(x), .decimal128(y)): return x == y
        default: return false
        }
    }
}

// MARK: - Documents

struct BSONDocument: Equatable, Sendable {
    // Spelled Array<...> on purpose: `[(key:value:)]` here trips a "circular reference" bug in the Swift 6.4 compiler.
    var elements: Array<(key: String, value: BSON)>

    init() { elements = [] }
    init(_ pairs: [(String, BSON)]) { elements = pairs.map { (key: $0.0, value: $0.1) } }

    subscript(key: String) -> BSON? {
        get { elements.first(where: { $0.key == key })?.value }
        set {
            if let i = elements.firstIndex(where: { $0.key == key }) {
                if let v = newValue { elements[i].value = v } else { elements.remove(at: i) }
            } else if let v = newValue {
                elements.append((key: key, value: v))
            }
        }
    }

    var keys: [String] { elements.map { $0.key } }
    var count: Int { elements.count }
    var isEmpty: Bool { elements.isEmpty }

    static func == (a: BSONDocument, b: BSONDocument) -> Bool {
        guard a.elements.count == b.elements.count else { return false }
        for (x, y) in zip(a.elements, b.elements) where x.key != y.key || x.value != y.value { return false }
        return true
    }

    // MARK: encoding

    func encode() -> [UInt8] {
        var w = ByteWriter()
        BSONDocument.write(self, into: &w)
        return w.bytes
    }

    private static func write(_ d: BSONDocument, into w: inout ByteWriter) {
        let start = w.bytes.count
        w.i32le(0)
        for e in d.elements { writeElement(e.key, e.value, into: &w) }
        w.u8(0)
        let len = Int32(w.bytes.count - start)
        patch(&w, at: start, len)
    }

    private static func writeArray(_ a: [BSON], into w: inout ByteWriter) {
        let start = w.bytes.count
        w.i32le(0)
        for (i, v) in a.enumerated() { writeElement(String(i), v, into: &w) }
        w.u8(0)
        patch(&w, at: start, Int32(w.bytes.count - start))
    }

    private static func patch(_ w: inout ByteWriter, at i: Int, _ v: Int32) {
        let u = UInt32(bitPattern: v)
        for b in 0..<4 { w.bytes[i + b] = UInt8((u >> (8 * UInt32(b))) & 0xff) }
    }

    private static func writeString(_ s: String, into w: inout ByteWriter) {
        let u = Array(s.utf8)
        w.i32le(Int32(u.count + 1))
        w.append(u)
        w.u8(0)
    }

    /// Keys and regex parts are C strings: an embedded NUL would corrupt the document, so it is dropped.
    private static func cstr(_ s: String) -> String { s.replacingOccurrences(of: "\0", with: "") }

    private static func writeElement(_ key: String, _ v: BSON, into w: inout ByteWriter) {
        func head(_ t: UInt8) { w.u8(t); w.cstring(cstr(key)) }
        switch v {
        case .double(let d): head(0x01); w.u64le(d.bitPattern)
        case .string(let s): head(0x02); writeString(s, into: &w)
        case .document(let d): head(0x03); write(d, into: &w)
        case .array(let a): head(0x04); writeArray(a, into: &w)
        case .binary(let sub, let data):
            head(0x05)
            if sub == 2 {
                w.i32le(Int32(data.count + 4)); w.u8(sub); w.i32le(Int32(data.count))
            } else {
                w.i32le(Int32(data.count)); w.u8(sub)
            }
            w.append(data)
        case .undefined: head(0x06)
        case .objectId(let o): head(0x07); w.append(o.bytes.count == 12 ? o.bytes : [UInt8](repeating: 0, count: 12))
        case .bool(let b): head(0x08); w.u8(b ? 1 : 0)
        case .datetime(let ms): head(0x09); w.i64le(ms)
        case .null: head(0x0A)
        case .regex(let p, let o):
            head(0x0B); w.cstring(cstr(p)); w.cstring(String(cstr(o).sorted()))
        case .dbPointer(let ns, let id):
            head(0x0C); writeString(ns, into: &w); w.append(id.bytes)
        case .javascript(let s): head(0x0D); writeString(s, into: &w)
        case .symbol(let s): head(0x0E); writeString(s, into: &w)
        case .codeWithScope(let code, let scope):
            head(0x0F)
            let start = w.bytes.count
            w.i32le(0)
            writeString(code, into: &w)
            write(scope, into: &w)
            patch(&w, at: start, Int32(w.bytes.count - start))
        case .int32(let i): head(0x10); w.i32le(i)
        case .timestamp(let t, let i): head(0x11); w.u32le(i); w.u32le(t)
        case .int64(let i): head(0x12); w.i64le(i)
        case .decimal128(let b): head(0x13); w.append(b.count == 16 ? b : [UInt8](repeating: 0, count: 16))
        case .minKey: head(0xFF)
        case .maxKey: head(0x7F)
        }
    }

    // MARK: decoding

    static func decode(_ bytes: [UInt8]) throws -> BSONDocument {
        var r = ByteReader(bytes)
        return try readDocument(&r, depth: 0)
    }

    private static func readDocument(_ r: inout ByteReader, depth: Int) throws -> BSONDocument {
        guard depth < 200 else { throw DBError("BSON nested too deeply") }
        let start = r.pos
        let len = Int(try r.i32le())
        guard len >= 5, start + len <= r.bytes.count else { throw DBError("Invalid BSON document length") }
        let end = start + len - 1
        var doc = BSONDocument()
        while r.pos < end {
            let type = try r.u8()
            let key = try r.cstring()
            doc.elements.append((key: key, value: try readValue(type, &r, depth: depth)))
        }
        guard r.pos == end, try r.u8() == 0 else { throw DBError("Invalid BSON document terminator") }
        return doc
    }

    private static func readString(_ r: inout ByteReader) throws -> String {
        let len = Int(try r.i32le())
        guard len >= 1, len <= r.remaining else { throw DBError("Invalid BSON string length") }
        let b = try r.take(len)
        return String(decoding: b.dropLast(), as: UTF8.self)
    }

    private static func readValue(_ type: UInt8, _ r: inout ByteReader, depth: Int) throws -> BSON {
        switch type {
        case 0x01: return .double(Double(bitPattern: try r.u64le()))
        case 0x02: return .string(try readString(&r))
        case 0x03: return .document(try readDocument(&r, depth: depth + 1))
        case 0x04: return .array(try readDocument(&r, depth: depth + 1).elements.map { $0.value })
        case 0x05:
            let len = Int(try r.i32le())
            guard len >= 0 else { throw DBError("Invalid BSON binary length") }
            let sub = try r.u8()
            var data = try r.take(len)
            if sub == 2, data.count >= 4 { data.removeFirst(4) }
            return .binary(sub, Data(data))
        case 0x06: return .undefined
        case 0x07: return .objectId(ObjectId(raw: try r.take(12)))
        case 0x08: return .bool(try r.u8() != 0)
        case 0x09: return .datetime(try r.i64le())
        case 0x0A: return .null
        case 0x0B: return .regex(try r.cstring(), try r.cstring())
        case 0x0C: // DBPointer (deprecated)
            let ns = try readString(&r)
            let oid = ObjectId(raw: try r.take(12))
            return .dbPointer(ns, oid)
        case 0x0D: return .javascript(try readString(&r))
        case 0x0E: return .symbol(try readString(&r))
        case 0x0F:
            let start = r.pos
            let length = Int(try r.i32le())
            let code = try readString(&r)
            let scope = try readDocument(&r, depth: depth + 1)
            guard r.pos - start == length else { throw DBError("Invalid BSON code with scope length") }
            return .codeWithScope(code, scope)
        case 0x10: return .int32(try r.i32le())
        case 0x11:
            let i = try r.u32le()
            let t = try r.u32le()
            return .timestamp(t, i)
        case 0x12: return .int64(try r.i64le())
        case 0x13: return .decimal128(try r.take(16))
        case 0xFF: return .minKey
        case 0x7F: return .maxKey
        default: throw DBError(String(format: "Unknown BSON type 0x%02x", type))
        }
    }
}

// MARK: - Decimal128 text conversion (IEEE 754-2008 BID)

enum Decimal128Text {
    private struct U128 { var hi: UInt64; var lo: UInt64 }

    private static func mul10add(_ v: inout U128, _ d: UInt64) -> Bool {
        let lo = v.lo.multipliedFullWidth(by: 10)
        let hi = v.hi.multipliedFullWidth(by: 10)
        guard hi.high == 0 else { return false }
        var newLo = lo.low
        var carry = lo.high
        let (s, o) = newLo.addingReportingOverflow(d)
        newLo = s
        if o { carry += 1 }
        let (h, o2) = hi.low.addingReportingOverflow(carry)
        guard !o2 else { return false }
        v = U128(hi: h, lo: newLo)
        return true
    }

    private static func divmod10(_ v: inout U128) -> UInt64 {
        let qh = v.hi / 10, rh = v.hi % 10
        let (ql, rl) = UInt64(10).dividingFullWidth((high: rh, low: v.lo))
        v = U128(hi: qh, lo: ql)
        return rl
    }

    static func toString(_ bytes: [UInt8]) -> String {
        guard bytes.count == 16 else { return "NaN" }
        var lo: UInt64 = 0, hi: UInt64 = 0
        for i in 0..<8 { lo |= UInt64(bytes[i]) << (8 * UInt64(i)) }
        for i in 0..<8 { hi |= UInt64(bytes[8 + i]) << (8 * UInt64(i)) }
        let negative = hi >> 63 == 1
        let sign = negative ? "-" : ""
        var exponent: Int
        var coeff: U128
        if (hi >> 61) & 0b11 == 0b11 {
            if (hi >> 58) & 0b11111 == 0b11110 { return sign + "Infinity" }
            if (hi >> 58) & 0b11111 == 0b11111 { return "NaN" }
            // Non-canonical large coefficient: value is zero.
            exponent = Int((hi >> 47) & 0x3FFF) - 6176
            coeff = U128(hi: 0, lo: 0)
        } else {
            exponent = Int((hi >> 49) & 0x3FFF) - 6176
            coeff = U128(hi: hi & 0x1_FFFF_FFFF_FFFF, lo: lo)
            if coeff.hi > 0x1_ED09_BEAD_87C0 || (coeff.hi == 0x1_ED09_BEAD_87C0 && coeff.lo > 0x378D_8E63_FFFF_FFFF) {
                coeff = U128(hi: 0, lo: 0) // above 10^34 - 1: non-canonical, treated as zero
            }
        }
        var digits = ""
        if coeff.hi == 0 && coeff.lo == 0 {
            digits = "0"
        } else {
            var c = coeff
            var rev = [Character]()
            while c.hi != 0 || c.lo != 0 { rev.append(Character(String(divmod10(&c)))) }
            digits = String(rev.reversed())
        }
        let adjusted = exponent + digits.count - 1
        if exponent > 0 || adjusted < -6 {
            var s = sign + String(digits.first!)
            if digits.count > 1 { s += "." + digits.dropFirst() }
            s += "E" + (adjusted >= 0 ? "+" : "") + String(adjusted)
            return s
        }
        if exponent == 0 { return sign + digits }
        let pointPos = digits.count + exponent
        if pointPos > 0 {
            let idx = digits.index(digits.startIndex, offsetBy: pointPos)
            return sign + digits[..<idx] + "." + digits[idx...]
        }
        return sign + "0." + String(repeating: "0", count: -pointPos) + digits
    }

    static func parse(_ text: String) -> [UInt8]? {
        var s = text.trimmingCharacters(in: .whitespaces)
        var negative = false
        if s.hasPrefix("-") { negative = true; s.removeFirst() } else if s.hasPrefix("+") { s.removeFirst() }
        let lower = s.lowercased()
        func pack(hi: UInt64, lo: UInt64) -> [UInt8] {
            var out = [UInt8]()
            for i in 0..<8 { out.append(UInt8((lo >> (8 * UInt64(i))) & 0xff)) }
            for i in 0..<8 { out.append(UInt8((hi >> (8 * UInt64(i))) & 0xff)) }
            return out
        }
        if lower == "inf" || lower == "infinity" {
            return pack(hi: (negative ? 1 << 63 : 0) | 0x7800_0000_0000_0000, lo: 0)
        }
        if lower == "nan" { return pack(hi: 0x7C00_0000_0000_0000, lo: 0) }
        var mantissa = s
        var exp = 0
        if let e = s.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            guard let ev = Int(s[s.index(after: e)...]) else { return nil }
            exp = ev
            mantissa = String(s[..<e])
        }
        var digits = ""
        var seenPoint = false
        for ch in mantissa {
            if ch == "." { if seenPoint { return nil }; seenPoint = true; continue }
            guard ch.isASCII, ch.isNumber else { return nil }
            digits.append(ch)
            if seenPoint { exp -= 1 }
        }
        guard !digits.isEmpty else { return nil }
        while digits.count > 1 && digits.first == "0" { digits.removeFirst() }
        // Too many digits: drop trailing zeros into the exponent.
        while digits.count > 34 && digits.last == "0" { digits.removeLast(); exp += 1 }
        guard digits.count <= 34 else { return nil }
        // Clamp a too-small exponent using trailing zeros of zero values.
        if digits == "0" { exp = min(max(exp, -6176), 6111) }
        guard exp >= -6176, exp <= 6111 else { return nil }
        var c = U128(hi: 0, lo: 0)
        for ch in digits { guard mul10add(&c, UInt64(ch.asciiValue! - 48)) else { return nil } }
        let biased = UInt64(exp + 6176)
        let hi = (negative ? UInt64(1) << 63 : 0) | (biased << 49) | c.hi
        return pack(hi: hi, lo: c.lo)
    }
}
