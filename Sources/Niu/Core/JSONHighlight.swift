import Foundation

/// The colour spans of a JSON text (coloured with `JSONColors`, as the JSON view): keys, strings, numbers, true / false,
/// null, and the Extended JSON wrappers of ObjectIds, dates and long numbers (`{"$oid": "…"}`: key and value as an
/// ObjectId). A lenient scan, not a parser: invalid JSON still gets its strings and numbers coloured, and nothing is
/// changed. Ranges in UTF-16 units. Pure: tested.
enum JSONHighlight {
    struct Span: Equatable { var range: NSRange; var kind: ValueColors.Kind }

    /// Extended JSON wrapper keys (quoted, UTF-16) and what their key and value are coloured as.
    private static let wrappers: [[UInt16]: ValueColors.Kind] = [
        "\"$oid\"": .objectId, "\"$date\"": .date, "\"$numberLong\"": .number, "\"$numberInt\"": .number,
        "\"$numberDouble\"": .number, "\"$numberDecimal\"": .number,
    ].reduce(into: [:]) { $0[Array($1.key.utf16)] = $1.value }

    static func spans(_ s: String) -> [Span] {
        let u = Array(s.utf16)
        var out: [Span] = []
        var i = 0
        /// The wrapper whose value comes next (`{"$oid": "…"}`).
        var wrapper: ValueColors.Kind?
        func isDigit(_ c: UInt16) -> Bool { c >= 48 && c <= 57 }
        func isWord(_ c: UInt16) -> Bool { (c >= 97 && c <= 122) || (c >= 65 && c <= 90) }
        while i < u.count {
            let c = u[i]
            if c == 34 {   // "
                var j = i + 1
                while j < u.count, u[j] != 34 { j += u[j] == 92 ? 2 : 1 }
                let end = min(j + 1, u.count)
                // A key: the next character that is not white space is a colon.
                var k = end
                while k < u.count, u[k] == 32 || u[k] == 9 || u[k] == 10 || u[k] == 13 { k += 1 }
                let isKey = k < u.count && u[k] == 58
                var kind: ValueColors.Kind = isKey ? .key : .string
                if isKey {
                    wrapper = end - i <= 20 ? wrappers[Array(u[i..<end])] : nil
                    if let w = wrapper { kind = w }
                } else if let w = wrapper {
                    kind = w
                    wrapper = nil
                }
                out.append(Span(range: NSRange(location: i, length: end - i), kind: kind))
                i = end
                continue
            }
            if isDigit(c) || (c == 45 && i + 1 < u.count && isDigit(u[i + 1])) {
                var j = i + 1
                while j < u.count, isDigit(u[j]) || u[j] == 46 || u[j] == 101 || u[j] == 69 || u[j] == 43 || u[j] == 45 { j += 1 }
                out.append(Span(range: NSRange(location: i, length: j - i), kind: .number))
                i = j
                continue
            }
            if isWord(c) {
                var j = i
                while j < u.count, isWord(u[j]) { j += 1 }
                let w = String(utf16CodeUnits: Array(u[i..<j]), count: j - i)
                if w == "true" || w == "false" { out.append(Span(range: NSRange(location: i, length: j - i), kind: .bool)) }
                else if w == "null" { out.append(Span(range: NSRange(location: i, length: j - i), kind: .null)) }
                i = j
                continue
            }
            i += 1
        }
        return out
    }
}
