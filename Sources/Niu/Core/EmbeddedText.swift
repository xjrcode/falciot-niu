import Foundation
import Yams

/// A text that is itself a document: JSON (it starts with `{` or `[`) or YAML (several lines, the first one `---`
/// or a `key:`), read into values so a view can show it opened out instead of as one long line. Only an object or
/// an array counts; anything that does not read whole is just a text.
enum EmbeddedText {
    /// Longer texts are not tried (a view asks for every text of a page).
    static let maxLength = 1_000_000

    static func parse(_ text: String) -> (value: BSON, kind: String)? {
        guard text.utf8.count <= maxLength, let first = text.first(where: { !$0.isWhitespace }) else { return nil }
        if first == "{" || first == "[" {
            var p = JSONReader(Array(text.utf8))
            if let v = p.document() { return (v, "JSON") }
            return nil
        }
        if let v = yaml(text) { return (v, "YAML") }
        return nil
    }

    // MARK: YAML

    /// YAML is tried only where it looks like it: any text at all is a YAML scalar, and a sentence with a colon
    /// reads as a mapping.
    private static func yaml(_ text: String) -> BSON? {
        guard text.utf8.count <= 200_000, text.contains("\n") else { return nil }
        let lines = text.split(whereSeparator: \.isNewline)
        guard let head = lines.first.map(String.init) else { return nil }
        let marked = head.trimmingCharacters(in: .whitespaces) == "---"
        if !marked {
            // Every line that starts at the margin is a `key:` or a `- item`: prose has lines that are neither.
            let key = try? NSRegularExpression(pattern: #"^(?:[A-Za-z_][A-Za-z0-9_.\-]*:(?:\s|$)|- |#)"#)
            for l in lines where !(l.first?.isWhitespace ?? true) {
                let s = String(l)
                guard key?.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil else { return nil }
            }
            guard lines.count >= 2 else { return nil }
        }
        guard let node = try? Yams.compose(yaml: text) else { return nil }
        // A budget of nodes: aliases are walked as many times as they are named, and a few lines of them nested
        // would otherwise take for ever (and all the memory).
        var budget = 50_000
        let v = value(node, depth: 0, budget: &budget)
        switch v {
        case .document(let d)? where !d.isEmpty: return v
        case .array(let a)? where !a.isEmpty: return v
        default: return nil
        }
    }

    private static func value(_ node: Node, depth: Int, budget: inout Int) -> BSON? {
        guard depth < 64, budget > 0 else { return nil }
        budget -= 1
        switch node {
        case .mapping(let m):
            var pairs: [(String, BSON)] = []
            for (k, v) in m {
                guard let key = k.scalar?.string, let value = value(v, depth: depth + 1, budget: &budget) else { return nil }
                pairs.append((key, value))
            }
            return .document(BSONDocument(pairs))
        case .sequence(let s):
            var out: [BSON] = []
            for n in s {
                guard let v = value(n, depth: depth + 1, budget: &budget) else { return nil }
                out.append(v)
            }
            return .array(out)
        case .scalar(let s):
            switch Tag.Name(rawValue: node.tag.rawValue) {
            case .null: return .null
            case .bool: return node.bool.map(BSON.bool) ?? .string(s.string)
            case .int: return node.int.map { .int64(Int64($0)) } ?? .string(s.string)
            case .float: return node.float.map(BSON.double) ?? .string(s.string)
            default: return .string(s.string)
            }
        default:
            return nil
        }
    }
}

/// Strict JSON into values, keeping the order of the keys (Foundation's reader does not).
private struct JSONReader {
    private let b: [UInt8]
    private var i = 0
    init(_ bytes: [UInt8]) { b = bytes }

    /// The whole text as one object or array, or nil.
    mutating func document() -> BSON? {
        space()
        guard i < b.count, b[i] == UInt8(ascii: "{") || b[i] == UInt8(ascii: "["), let v = value(0) else { return nil }
        space()
        return i == b.count ? v : nil
    }

    private mutating func space() {
        while i < b.count, b[i] == 0x20 || b[i] == 0x0A || b[i] == 0x0D || b[i] == 0x09 { i += 1 }
    }

    private mutating func eat(_ c: Character) -> Bool {
        guard i < b.count, b[i] == c.asciiValue else { return false }
        i += 1
        return true
    }

    private mutating func word(_ w: String) -> Bool {
        let u = Array(w.utf8)
        guard i + u.count <= b.count, Array(b[i..<(i + u.count)]) == u else { return false }
        i += u.count
        return true
    }

    private mutating func value(_ depth: Int) -> BSON? {
        guard depth < 200, i < b.count else { return nil }
        switch b[i] {
        case UInt8(ascii: "{"):
            i += 1
            var pairs: [(String, BSON)] = []
            space()
            if eat("}") { return .document(BSONDocument()) }
            while true {
                space()
                guard let k = string() else { return nil }
                space()
                guard eat(":") else { return nil }
                space()
                guard let v = value(depth + 1) else { return nil }
                pairs.append((k, v))
                space()
                if eat(",") { continue }
                return eat("}") ? .document(BSONDocument(pairs)) : nil
            }
        case UInt8(ascii: "["):
            i += 1
            var out: [BSON] = []
            space()
            if eat("]") { return .array([]) }
            while true {
                space()
                guard let v = value(depth + 1) else { return nil }
                out.append(v)
                space()
                if eat(",") { continue }
                return eat("]") ? .array(out) : nil
            }
        case UInt8(ascii: "\""): return string().map(BSON.string)
        case UInt8(ascii: "t"): return word("true") ? .bool(true) : nil
        case UInt8(ascii: "f"): return word("false") ? .bool(false) : nil
        case UInt8(ascii: "n"): return word("null") ? .null : nil
        default: return number()
        }
    }

    private mutating func number() -> BSON? {
        let start = i
        var whole = true
        while i < b.count {
            let c = b[i]
            if c == UInt8(ascii: "-") || c == UInt8(ascii: "+") || (c >= 0x30 && c <= 0x39) { i += 1 }
            else if c == UInt8(ascii: ".") || c == UInt8(ascii: "e") || c == UInt8(ascii: "E") { whole = false; i += 1 }
            else { break }
        }
        guard i > start, let s = String(bytes: b[start..<i], encoding: .utf8) else { return nil }
        // JSON's own grammar (no `+1`, `01`, `.5` nor `1.`).
        guard s.range(of: #"^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil else { return nil }
        if whole {
            // An integer too long for 64 bits would show rounded, and copy so: such a text stays a text.
            guard let n = Int64(s) else { return nil }
            return .int64(n)
        }
        guard let d = Double(s), d.isFinite else { return nil }
        return .double(d)
    }

    private mutating func hex4() -> UInt32? {
        guard i + 4 <= b.count, b[i..<(i + 4)].allSatisfy({ ($0 >= 0x30 && $0 <= 0x39) || ($0 | 0x20 >= 0x61 && $0 | 0x20 <= 0x66) }),
              let s = String(bytes: b[i..<(i + 4)], encoding: .utf8), let v = UInt32(s, radix: 16) else { return nil }
        i += 4
        return v
    }

    private mutating func string() -> String? {
        guard eat("\"") else { return nil }
        var out: [UInt8] = []
        while i < b.count {
            let c = b[i]
            i += 1
            if c == UInt8(ascii: "\"") { return String(bytes: out, encoding: .utf8) }
            if c < 0x20 { return nil }
            guard c == UInt8(ascii: "\\") else { out.append(c); continue }
            guard i < b.count else { return nil }
            let e = b[i]
            i += 1
            switch e {
            case UInt8(ascii: "\""), UInt8(ascii: "\\"), UInt8(ascii: "/"): out.append(e)
            case UInt8(ascii: "b"): out.append(0x08)
            case UInt8(ascii: "f"): out.append(0x0C)
            case UInt8(ascii: "n"): out.append(0x0A)
            case UInt8(ascii: "r"): out.append(0x0D)
            case UInt8(ascii: "t"): out.append(0x09)
            case UInt8(ascii: "u"):
                guard var u = hex4() else { return nil }
                // A pair of surrogates is one character.
                if u >= 0xD800, u <= 0xDBFF, i + 1 < b.count, b[i] == UInt8(ascii: "\\"), b[i + 1] == UInt8(ascii: "u") {
                    let back = i
                    i += 2
                    if let low = hex4(), low >= 0xDC00, low <= 0xDFFF { u = 0x10000 + ((u - 0xD800) << 10) + (low - 0xDC00) } else { i = back }
                }
                guard let scalar = Unicode.Scalar(u) else { out.append(contentsOf: Array("\u{FFFD}".utf8)); continue }
                out.append(contentsOf: Array(String(Character(scalar)).utf8))
            default: return nil
            }
        }
        return nil
    }
}
