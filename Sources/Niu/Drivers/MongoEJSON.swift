import Foundation

/// Relaxed Extended JSON (v2): the JSON Niu shows in the JSON view and copies, pastes, exports and imports.
/// Plain JSON that mongosh, Compass, mongoimport and Niu itself read back to the same BSON.
///
/// - Strings, booleans, null, Int32 and finite doubles are plain JSON. A double always keeps a fraction or an exponent
///   (`1.0`, `1e+16`), so it reads back as a double, never as an integer.
/// - Int64 stays `{"$numberLong": "42"}`. Relaxed mode would write a bare number, which reads back as an Int32 or a
///   double: this is the one deviation from relaxed mode, so that every value round-trips.
/// - ObjectId `{"$oid"}`; dates `{"$date": "2024-01-31T10:00:00.000Z"}` for years 1970–9999 and
///   `{"$date": {"$numberLong": "…"}}` outside them (as the spec says); Decimal128 `{"$numberDecimal"}`; binary
///   `{"$binary": {"base64", "subType"}}`; NaN and the infinities `{"$numberDouble"}`; timestamps, regexes, code,
///   MinKey, MaxKey and undefined in their canonical wrappers.
/// - Keys are always quoted; strings escape `"`, `\`, control characters and U+2028/2029.
enum MongoEJSON {
    /// One value on one line, without spaces (NDJSON lines, cells, the clipboard of one value).
    static func compact(_ v: BSON) -> String {
        var w = EJSONWriter(pretty: false, tracking: false)
        w.value(v, indent: 0, depth: 0)
        return w.out
    }

    static func compact(_ d: BSONDocument) -> String { compact(.document(d)) }

    /// Indented by two spaces (Copy Document).
    static func pretty(_ d: BSONDocument) -> String { pretty(.document(d)) }

    static func pretty(_ v: BSON) -> String {
        var w = EJSONWriter(pretty: true, tracking: false)
        w.value(v, indent: 0, depth: 0)
        return w.out
    }

    /// A JSON array of documents, indented: what Copy Page, Copy All and the JSON export write, and what the JSON view
    /// shows.
    static func array(_ docs: [BSONDocument]) -> String {
        var w = EJSONWriter(pretty: true, tracking: false)
        w.documents(docs)
        return w.out
    }

    /// One document of a JSON array export, indented as `array` indents it (two spaces deeper than the brackets).
    static func arrayElement(_ d: BSONDocument) -> String {
        var w = EJSONWriter(pretty: true, tracking: false)
        w.emit("  ")
        w.value(.document(d), indent: 1, depth: 1)
        return w.out
    }

    /// Dates between these (years 1970–9999) are written as ISO-8601 text.
    static let isoDateRange: ClosedRange<Int64> = 0...253_402_300_799_999

    static func quote(_ s: String) -> String { MongoJSON.quote(s, "\"") }
}

/// Text of a JSON array of documents with what the JSON view needs to colour, number and fold it. Built in one pass with
/// the text (nothing is scanned afterwards), off the main thread. Offsets are UTF-16 units, as NSString counts them.
struct EJSONLayout: Sendable {
    enum Kind: UInt8, Sendable { case key, string, number, keyword, objectId, date, other }

    struct Token: Sendable {
        var start: Int32
        var length: Int32
        var kind: Kind
    }

    /// An object or array that opens on one line and closes on a later one. Collapsed, its first line keeps the text up
    /// to `prefixEnd` (the bracket), then a placeholder, then line `endLine` from `suffixStart` (`}`, `},`).
    struct Fold: Sendable {
        var endLine: Int
        var prefixEnd: Int
        var suffixStart: Int
        /// Fields of an object, elements of an array.
        var count: Int
        var isArray: Bool
        /// 0: the outer array; 1: a document; deeper: inside a document.
        var depth: Int
        /// For a document (depth 1): its position in the result.
        var document: Int
    }

    var text: String
    var length: Int
    var lineStarts: [Int]
    var tokens: [Token]
    /// One per line: the fold that opens on it.
    var folds: FoldTable
    /// Dotted path of the field that starts on each line ("" for none).
    var linePaths: LinePaths
    /// The line each document starts on.
    var documentLines: [Int]
    /// The `_id` of each document as a short text ("" when it has none), for the collapsed line.
    var documentIDs: [String]

    var lineCount: Int { lineStarts.count }
    var hasFolds: Bool { folds.hasAny }

    func lineLength(_ i: Int) -> Int {
        let end = i + 1 < lineStarts.count ? lineStarts[i + 1] - 1 : length
        return end - lineStarts[i]
    }

    func line(at offset: Int) -> Int { Self.lastIndex(lineStarts, notAbove: offset) }

    /// The document that line `line` belongs to, if any.
    func document(atLine line: Int) -> Int? {
        guard let first = documentLines.first, line >= first, line < lineCount - 1 else { return nil }
        return Self.lastIndex(documentLines, notAbove: line)
    }

    /// Index of the last element of the sorted `list` that is <= `value` (0 when none is).
    static func lastIndex(_ list: [Int], notAbove value: Int) -> Int {
        var lo = 0, hi = list.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if list[mid] <= value { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// The layout of `docs`. Several documents are laid out each on its own, at once on all cores, and joined: the same
    /// layout as one pass (`makeInOnePass`, checked by the self-test), several times sooner (a page of fifty 11 MB
    /// documents took 49 s in one pass). `progress` gets how many documents are done, from any thread.
    static func make(_ docs: [BSONDocument], progress: (@Sendable (Int) -> Void)? = nil) -> EJSONLayout {
        makeForView(docs, progress: progress, store: false).layout
    }

    /// `make`, and the text as the JSON view keeps it (`store`): an NSString of one byte per character when the text is
    /// ASCII, written straight from the parts, so the joined text never exists twice (`layout.text` is then empty); a
    /// page of large documents peaked at 5.7 GB with a String and its copy side by side.
    static func makeForView(_ docs: [BSONDocument], progress: (@Sendable (Int) -> Void)? = nil,
                            store: Bool = true) -> (layout: EJSONLayout, text: NSString?) {
        guard docs.count > 1 else {
            var l = makeInOnePass(docs)
            guard store else { return (l, nil) }
            let t = textStore(l.text)
            l.text = ""
            return (l, t)
        }
        final class Parts: @unchecked Sendable {
            let lock = NSLock()
            var list: [EJSONWriter?]
            var ascii: [Bool]
            var done = 0
            var next = 0
            init(_ n: Int) { list = Array(repeating: nil, count: n); ascii = Array(repeating: false, count: n) }
        }
        let parts = Parts(docs.count)
        // Two cores are left free: with every core busy, the main thread waited for one (a 108 ms stall of which it
        // ran 44 ms, switching to JSON).
        let workers = max(1, min(docs.count, ProcessInfo.processInfo.activeProcessorCount - 2))
        let count = docs.count
        let next: @Sendable () -> Int? = { parts.lock.withLock { () -> Int? in guard parts.next < count else { return nil }; defer { parts.next += 1 }; return parts.next } }
        DispatchQueue.concurrentPerform(iterations: workers) { _ in
            while let i = next() {
                var w = EJSONWriter(pretty: true, tracking: true)
                w.alone(docs[i], index: i, last: i == docs.count - 1)
                let ascii = store && isASCII(w.out)
                let n = parts.lock.withLock { parts.list[i] = w; parts.ascii[i] = ascii; parts.done += 1; return parts.done }
                progress?(n)
            }
        }
        var list = parts.list
        parts.list = []
        return join(&list, allASCII: store && !parts.ascii.contains(false), ids: ids(docs))
    }

    /// Whether `text` is all ASCII, eight bytes at a time.
    static func isASCII(_ text: String) -> Bool {
        var t = text
        return t.withUTF8 { b in
            guard let base = b.baseAddress else { return true }
            let raw = UnsafeRawPointer(base)
            var i = 0
            while i + 8 <= b.count {
                if raw.loadUnaligned(fromByteOffset: i, as: UInt64.self) & 0x8080_8080_8080_8080 != 0 { return false }
                i += 8
            }
            while i < b.count { if b[i] >= 0x80 { return false }; i += 1 }
            return true
        }
    }

    /// The text the JSON view draws from, by UTF-16 offset: one byte per character when it is ASCII (as a large result
    /// nearly always is), two otherwise.
    static func textStore(_ text: String) -> NSString {
        if isASCII(text) {
            var t = text
            if let s = t.withUTF8({ b in b.baseAddress.flatMap { NSString(bytes: $0, length: b.count, encoding: String.Encoding.ascii.rawValue) } }) {
                return s
            }
        }
        return NSMutableString(string: text) as NSString
    }

    static func makeInOnePass(_ docs: [BSONDocument]) -> EJSONLayout {
        var w = EJSONWriter(pretty: true, tracking: true)
        w.documents(docs)
        return EJSONLayout(text: w.out, length: w.u16, lineStarts: w.lineStarts, tokens: w.tokens, folds: w.folds,
                           linePaths: w.linePaths, documentLines: w.documentLines, documentIDs: ids(docs))
    }

    private static func ids(_ docs: [BSONDocument]) -> [String] {
        docs.map { d in d["_id"].map { MongoTablePreview.text($0, max: 40) } ?? "" }
    }

    /// Documents laid out on their own (`EJSONWriter.alone`) put together as `EJSONWriter.documents` writes them: `[`, each
    /// on the lines after, `]` on a line of its own; offsets and line numbers moved to where each part lands. Each part
    /// is let go once copied. `allASCII`: the text goes into one byte buffer for the view instead.
    private static func join(_ parts: inout [EJSONWriter?], allASCII: Bool, ids: [String]) -> (layout: EJSONLayout, text: NSString?) {
        let lines = parts.reduce(2) { $0 + ($1?.lineStarts.count ?? 0) }
        let bytes = parts.reduce(3) { $0 + 1 + ($1?.out.utf8.count ?? 0) }
        var text = ""
        var buffer: UnsafeMutablePointer<UInt8>?
        if allASCII { buffer = .allocate(capacity: bytes) } else { text.reserveCapacity(bytes) }
        var at = 0
        func put(_ s: String) {
            if let buffer {
                var t = s
                t.withUTF8 { b in if let base = b.baseAddress { (buffer + at).update(from: base, count: b.count) }; at += b.count }
            } else {
                text += s
            }
        }
        put("[")
        var u16 = 1
        var lineStarts = [0], folds = FoldTable(), paths = LinePaths(), tokens: [Token] = [], documentLines: [Int] = []
        folds.appendLine(); paths.appendLine()
        lineStarts.reserveCapacity(lines); folds.reserve(lines); paths.reserve(lines)
        tokens.reserveCapacity(parts.reduce(0) { $0 + ($1?.tokens.count ?? 0) })
        for i in parts.indices {
            guard let p = parts[i] else { continue }
            parts[i] = nil
            put("\n")
            u16 += 1
            let baseLine = lineStarts.count, base = u16
            documentLines.append(baseLine)
            lineStarts.append(contentsOf: p.lineStarts.lazy.map { $0 + base })
            folds.append(p.folds, lineShift: baseLine)
            paths.append(p.linePaths, lineShift: baseLine)
            let b32 = Int32(base)
            tokens.append(contentsOf: p.tokens.lazy.map { Token(start: $0.start + b32, length: $0.length, kind: $0.kind) })
            put(p.out)
            u16 += p.u16
        }
        put("\n")
        u16 += 1
        let last = lineStarts.count
        lineStarts.append(u16); folds.appendLine(); paths.appendLine()
        put("]")
        u16 += 1
        folds.set(0, Fold(endLine: last, prefixEnd: 1, suffixStart: 0, count: documentLines.count, isArray: true, depth: 0, document: -1))
        var stored: NSString?
        if let buffer {
            stored = NSString(bytesNoCopy: buffer, length: at, encoding: String.Encoding.ascii.rawValue, freeWhenDone: true)
            if stored == nil { buffer.deallocate() }
        }
        let layout = EJSONLayout(text: text, length: u16, lineStarts: lineStarts, tokens: tokens, folds: folds, linePaths: paths,
                                 documentLines: documentLines, documentIDs: ids)
        return (layout, stored)
    }
}

/// Writes relaxed Extended JSON; with `tracking`, also the layout the JSON view uses.
struct EJSONWriter {
    let pretty: Bool
    let tracking: Bool
    private(set) var out = ""
    private(set) var u16 = 0
    private(set) var lineStarts = [0]
    private(set) var tokens: [EJSONLayout.Token] = []
    private(set) var folds = FoldTable()
    private(set) var linePaths = LinePaths()
    private(set) var documentLines: [Int] = []

    init(pretty: Bool, tracking: Bool) {
        self.pretty = pretty
        self.tracking = tracking
        if tracking { folds.appendLine(); linePaths.appendLine() }
    }

    private var line: Int { lineStarts.count - 1 }
    private var column: Int { u16 - lineStarts[line] }
    private var colon: String { pretty ? ": " : ":" }
    private var comma: String { pretty ? ", " : "," }

    mutating func emit(_ s: String) {
        out += s
        if tracking { u16 += s.utf16.count }
    }

    private mutating func emit(_ s: String, _ kind: EJSONLayout.Kind) {
        let start = u16
        emit(s)
        if tracking { tokens.append(EJSONLayout.Token(start: Int32(start), length: Int32(u16 - start), kind: kind)) }
    }

    private mutating func newline(_ indent: Int) {
        out += "\n"
        if tracking {
            u16 += 1
            lineStarts.append(u16)
            folds.appendLine()
            linePaths.appendLine()
        }
        if indent > 0 { emit(String(repeating: "  ", count: indent)) }
    }

    /// `[` documents `]`, one per line group.
    mutating func documents(_ docs: [BSONDocument]) {
        if docs.isEmpty { emit("[]"); return }
        let open = line, prefix = column + 1
        emit("[")
        for (i, d) in docs.enumerated() {
            newline(1)
            if tracking { documentLines.append(line) }
            document(d, indent: 1, depth: 1, index: i)
            if i < docs.count - 1 { emit(",") }
        }
        newline(0)
        let suffix = column
        emit("]")
        if tracking {
            folds.set(open, EJSONLayout.Fold(endLine: line, prefixEnd: prefix, suffixStart: suffix, count: docs.count, isArray: true,
                                           depth: 0, document: -1))
        }
    }

    /// Document `index` of a result as `documents` writes it, alone: from its indent (the line starts there) to the
    /// comma after it, unless it is the `last`.
    mutating func alone(_ d: BSONDocument, index: Int, last: Bool) {
        emit("  ")
        document(d, indent: 1, depth: 1, index: index)
        if !last { emit(",") }
    }

    mutating func value(_ v: BSON, indent: Int, depth: Int) {
        switch v {
        case .document(let d): document(d, indent: indent, depth: depth, index: -1)
        case .array(let a): array(a, indent: indent, depth: depth)
        default: scalar(v)
        }
    }

    private mutating func document(_ d: BSONDocument, indent: Int, depth: Int, index: Int) {
        if d.isEmpty { emit("{}"); return }
        if !pretty {
            emit("{")
            for (i, e) in d.elements.enumerated() {
                if i > 0 { emit(",") }
                emit(MongoEJSON.quote(e.key), .key)
                emit(":")
                value(e.value, indent: 0, depth: depth + 1)
            }
            emit("}")
            return
        }
        let open = line, prefix = column + 1
        emit("{")
        for (i, e) in d.elements.enumerated() {
            newline(indent + 1)
            if tracking { linePaths.set(line, parent: open, key: e.key) }
            emit(MongoEJSON.quote(e.key), .key)
            emit(": ")
            value(e.value, indent: indent + 1, depth: depth + 1)
            if i < d.count - 1 { emit(",") }
        }
        newline(indent)
        let suffix = column
        emit("}")
        if tracking {
            folds.set(open, EJSONLayout.Fold(endLine: line, prefixEnd: prefix, suffixStart: suffix, count: d.count, isArray: false,
                                           depth: depth, document: index))
        }
    }

    private mutating func array(_ a: [BSON], indent: Int, depth: Int) {
        if a.isEmpty { emit("[]"); return }
        // Short arrays of scalars stay on one line.
        let inline = !pretty || (a.count <= 8 && a.allSatisfy { !$0.isContainer && MongoEJSON.compact($0).count < 40 })
        if inline {
            emit("[")
            for (i, v) in a.enumerated() {
                if i > 0 { emit(comma) }
                value(v, indent: indent, depth: depth + 1)
            }
            emit("]")
            return
        }
        let open = line, prefix = column + 1
        emit("[")
        for (i, v) in a.enumerated() {
            newline(indent + 1)
            if tracking { linePaths.set(line, parent: open, index: i) }
            value(v, indent: indent + 1, depth: depth + 1)
            if i < a.count - 1 { emit(",") }
        }
        newline(indent)
        let suffix = column
        emit("]")
        if tracking {
            folds.set(open, EJSONLayout.Fold(endLine: line, prefixEnd: prefix, suffixStart: suffix, count: a.count, isArray: true,
                                           depth: depth, document: -1))
        }
    }

    private func q(_ s: String) -> String { MongoEJSON.quote(s) }

    private mutating func wrapper(_ key: String, _ inner: String, _ kind: EJSONLayout.Kind) {
        emit("{\"" + key + "\"" + colon + inner + "}", kind)
    }

    private mutating func scalar(_ v: BSON) {
        switch v {
        case .string(let s): emit(q(s), .string)
        case .int32(let i): emit(String(i), .number)
        case .double(let d):
            if d.isFinite { emit(MongoJSON.formatDouble(d), .number) }
            else { wrapper("$numberDouble", q(d.isNaN ? "NaN" : d < 0 ? "-Infinity" : "Infinity"), .number) }
        case .bool(let b): emit(b ? "true" : "false", .keyword)
        case .null: emit("null", .keyword)
        case .objectId(let o): wrapper("$oid", q(o.hex), .objectId)
        case .datetime(let ms):
            if MongoEJSON.isoDateRange.contains(ms), let iso = MongoJSON.isoString(ms: ms) { wrapper("$date", q(iso), .date) }
            else { wrapper("$date", "{\"$numberLong\"" + colon + q(String(ms)) + "}", .date) }
        case .int64(let i): wrapper("$numberLong", q(String(i)), .number)
        case .decimal128(let b): wrapper("$numberDecimal", q(Decimal128Text.toString(b)), .number)
        case .binary(let sub, let data):
            wrapper("$binary", "{\"base64\"" + colon + q(data.base64EncodedString()) + comma + "\"subType\"" + colon
                    + q(String(format: "%02x", sub)) + "}", .other)
        case .timestamp(let t, let i):
            wrapper("$timestamp", "{\"t\"" + colon + String(t) + comma + "\"i\"" + colon + String(i) + "}", .other)
        case .regex(let p, let o):
            wrapper("$regularExpression", "{\"pattern\"" + colon + q(p) + comma + "\"options\"" + colon + q(o) + "}", .other)
        case .javascript(let s): wrapper("$code", q(s), .other)
        case .symbol(let s): wrapper("$symbol", q(s), .other)
        case .dbPointer(let ns, let id):
            wrapper("$dbPointer", "{\"$ref\"" + colon + q(ns) + comma + "\"$id\"" + colon
                    + "{\"$oid\"" + colon + q(id.hex) + "}}", .other)
        case .codeWithScope(let code, let scope):
            emit("{\"$code\"" + colon + q(code) + comma + "\"$scope\"" + colon + MongoEJSON.compact(scope) + "}", .other)
        case .minKey: wrapper("$minKey", "1", .other)
        case .maxKey: wrapper("$maxKey", "1", .other)
        case .undefined: wrapper("$undefined", "true", .other)
        case .document, .array: break
        }
    }
}

/// Short one-line text of a value for table cells and collapsed lines: shell syntax, cut at `max` characters without
/// writing out the rest of a large value.
enum MongoTablePreview {
    static func text(_ v: BSON, max: Int) -> String {
        var out = ""
        write(v, into: &out, max: max)
        if out.count > max { out = String(out.prefix(max)) + "…" }
        return out
    }

    private static func write(_ v: BSON, into out: inout String, max: Int) {
        if out.count > max { return }
        switch v {
        case .document(let d):
            if d.isEmpty { out += "{}"; return }
            out += "{ "
            for (i, e) in d.elements.enumerated() {
                if out.count > max { return }
                if i > 0 { out += ", " }
                out += MongoJSON.isIdentifier(e.key) ? e.key : MongoJSON.quote(e.key)
                out += ": "
                write(e.value, into: &out, max: max)
            }
            out += " }"
        case .array(let a):
            if a.isEmpty { out += "[]"; return }
            out += "[ "
            for (i, e) in a.enumerated() {
                if out.count > max { return }
                if i > 0 { out += ", " }
                write(e, into: &out, max: max)
            }
            out += " ]"
        case .string(let s):
            let cut = s.count > max ? String(s.prefix(max + 1)) : s
            out += MongoJSON.quote(cut)
        case .objectId(let o): out += o.hex
        default: out += MongoJSON.format(v, pretty: false)
        }
    }
}

// MARK: - Reading documents from text

/// Splits a stream of bytes into its top-level JSON values without parsing them, so a file of any size is read one
/// document at a time. Two shapes: a JSON array (`[ {…}, {…} ]`: its elements) or values one after the other (NDJSON,
/// or documents separated by blank lines or commas). Strings in double or single quotes are honoured (shell syntax
/// pastes too); comments and regex literals are not (a bracket inside a regex literal would unbalance it).
struct JSONValueSplitter {
    enum Shape: Sendable { case unknown, array, sequence }

    struct Value: Sendable {
        var bytes: [UInt8]
        /// Line (from 1) where the value starts.
        var line: Int
    }

    private(set) var shape: Shape = .unknown
    private var arrayClosed = false
    private var buf: [UInt8] = []
    private var started = false
    private var depth = 0
    private var quote: UInt8 = 0
    private var escaped = false
    private var line = 1
    private var valueLine = 1
    private var leading = true
    private var afterComma = false
    /// Values emitted so far.
    private(set) var count = 0
    /// A value larger than this is refused (MongoDB documents are at most 16 MB).
    static let maxValueBytes = 17 << 20

    init() {}

    mutating func feed<S: Sequence>(_ bytes: S, into out: inout [Value]) throws where S.Element == UInt8 {
        for c in bytes { try step(c, &out) }
    }

    mutating func finish(into out: inout [Value]) throws {
        if quote != 0 { throw DBError(String(format: L("Unterminated string in the value that starts on line %d"), valueLine)) }
        if depth > 0 { throw DBError(String(format: L("The value that starts on line %d is not closed"), valueLine)) }
        if shape == .array && !arrayClosed { throw DBError(L("The JSON array is not closed with ]")) }
        if started { emit(&out) }
    }

    private mutating func emit(_ out: inout [Value]) {
        while let last = buf.last, last == 0x20 || last == 0x09 || last == 0x0A || last == 0x0D { buf.removeLast() }
        out.append(Value(bytes: buf, line: valueLine))
        count += 1
        buf = []
        started = false
        afterComma = false
    }

    private mutating func step(_ c: UInt8, _ out: inout [Value]) throws {
        if c == 0x0A { line += 1 }
        if leading {
            // A UTF-8 byte order mark before the first value.
            if c == 0xEF || c == 0xBB || c == 0xBF { return }
            leading = false
        }
        if quote != 0 {
            append(c)
            if escaped { escaped = false } else if c == 0x5C { escaped = true } else if c == quote { quote = 0 }
            if buf.count > Self.maxValueBytes { throw DBError(String(format: L("The value that starts on line %d is larger than 16 MB"), valueLine)) }
            return
        }
        let space = c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D
        if arrayClosed {
            if !space { throw DBError(String(format: L("Unexpected text after the closing ] on line %d"), line)) }
            return
        }
        if !started {
            if space { return }
            switch shape {
            case .unknown:
                if c == 0x5B { shape = .array; return }   // [
                shape = .sequence
            case .array:
                if c == 0x5D { arrayClosed = true; return }   // ] (also after a trailing comma)
                if c == 0x2C {
                    if afterComma || count == 0 { throw DBError(String(format: L("Empty element in the array on line %d"), line)) }
                    afterComma = true
                    return
                }
            case .sequence:
                if c == 0x2C { return }   // documents separated by commas
            }
            started = true
            valueLine = line
        }
        // Inside a value.
        if depth == 0 && shape == .array && (c == 0x2C || c == 0x5D) {
            emit(&out)
            if c == 0x5D { arrayClosed = true } else { afterComma = true }
            return
        }
        if depth == 0 && shape == .sequence && (space || c == 0x2C) {
            emit(&out)   // a bare scalar ends at a space; the caller says it is not a document
            return
        }
        append(c)
        switch c {
        case 0x22, 0x27: quote = c   // " '
        case 0x7B, 0x5B: depth += 1   // { [
        case 0x7D, 0x5D:              // } ]
            depth -= 1
            if depth < 0 { throw DBError(String(format: L("Unbalanced %@ on line %d"), String(UnicodeScalar(c)), line)) }
            if depth == 0 && shape == .sequence { emit(&out) }
        default: break
        }
        if buf.count > Self.maxValueBytes { throw DBError(String(format: L("The value that starts on line %d is larger than 16 MB"), valueLine)) }
    }

    private mutating func append(_ c: UInt8) { buf.append(c) }
}

/// Documents pasted from the clipboard: a JSON array, one document, or one document per line (NDJSON). Extended JSON
/// (relaxed and canonical) and shell syntax are read.
enum MongoPaste {
    enum Shape: Sendable, Equatable { case array, single, lines }

    struct Parsed: Sendable {
        var docs: [BSONDocument]
        var shape: Shape
    }

    static func parse(_ text: String) throws -> Parsed {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DBError(L("The clipboard has no text.")) }
        var s = JSONValueSplitter()
        var values: [JSONValueSplitter.Value] = []
        try s.feed(text.utf8, into: &values)
        try s.finish(into: &values)
        var docs: [BSONDocument] = []
        docs.reserveCapacity(values.count)
        for (i, v) in values.enumerated() { docs.append(try document(v, number: i + 1)) }
        guard !docs.isEmpty else { throw DBError(L("There are no documents in the text.")) }
        let shape: Shape = s.shape == .array ? .array : docs.count == 1 ? .single : .lines
        return Parsed(docs: docs, shape: shape)
    }

    /// One value of the splitter as a document; the error names the document and its line.
    static func document(_ v: JSONValueSplitter.Value, number: Int) throws -> BSONDocument {
        guard let text = String(validating: v.bytes, as: UTF8.self) else {
            throw DBError(String(format: L("Document %d (line %d) is not UTF-8 text"), number, v.line))
        }
        do {
            guard case .document(let d) = try MongoJSON.parse(text) else {
                throw DBError(L("It is not a document { … }"))
            }
            return d
        } catch {
            throw DBError(String(format: L("Document %d (line %d): %@"), number, v.line, error.localizedDescription))
        }
    }
}

/// The folds of a layout, one line at most each: most lines open none, so each line holds only the place of its fold in a
/// list (4 bytes, not a 56-byte optional), which matters at 17 million lines.
struct FoldTable: RandomAccessCollection, Sendable {
    private var slot: [Int32] = []
    private var list: [EJSONLayout.Fold] = []

    var startIndex: Int { 0 }
    var endIndex: Int { slot.count }
    subscript(i: Int) -> EJSONLayout.Fold? {
        let k = slot[i]
        return k < 0 ? nil : list[Int(k)]
    }
    var hasAny: Bool { !list.isEmpty }

    mutating func reserve(_ lines: Int) { slot.reserveCapacity(lines) }
    mutating func appendLine() { slot.append(-1) }
    mutating func set(_ line: Int, _ f: EJSONLayout.Fold) {
        slot[line] = Int32(list.count)
        list.append(f)
    }
    /// `other`'s lines after these, their line numbers moved by `lineShift`.
    mutating func append(_ other: FoldTable, lineShift: Int) {
        let base = Int32(list.count)
        slot.append(contentsOf: other.slot.lazy.map { $0 < 0 ? -1 : $0 + base })
        list.append(contentsOf: other.list.lazy.map { var g = $0; g.endLine += lineShift; return g })
    }
}

/// The dotted path of the field or element each line starts ("" for none), made when asked. A line keeps the line its
/// container opens on and its own step (a key, or an index in an array): 8 bytes, where a string each took about 70 and
/// most of a large result's layout time.
struct LinePaths: RandomAccessCollection, Sendable {
    private var parent: [Int32] = []
    /// >= 0: `keys[step]`; below: the array index -(step + 1); `none`: the line starts no field.
    private var step: [Int32] = []
    private var keys: [String] = []
    private var keyIndex: [String: Int32] = [:]
    private static let none = Int32.min

    var startIndex: Int { 0 }
    var endIndex: Int { step.count }
    subscript(i: Int) -> String {
        let s = step[i]
        guard s != Self.none else { return "" }
        let last = s >= 0 ? keys[Int(s)] : String(-(Int(s) + 1))
        let p = Int(parent[i])
        guard p >= 0 else { return last }
        let head = self[p]
        return head.isEmpty ? last : head + "." + last
    }

    mutating func reserve(_ lines: Int) { parent.reserveCapacity(lines); step.reserveCapacity(lines) }
    mutating func appendLine() { parent.append(-1); step.append(Self.none) }
    mutating func set(_ line: Int, parent open: Int, key: String) {
        let k: Int32
        if let known = keyIndex[key] { k = known } else { k = Int32(keys.count); keys.append(key); keyIndex[key] = k }
        parent[line] = Int32(open)
        step[line] = k
    }
    mutating func set(_ line: Int, parent open: Int, index: Int) {
        parent[line] = Int32(open)
        step[line] = -Int32(index) - 1
    }
    /// `other`'s lines after these, their line numbers moved by `lineShift` (its keys joined to these).
    mutating func append(_ other: LinePaths, lineShift: Int) {
        let map = other.keys.map { key -> Int32 in
            if let known = keyIndex[key] { return known }
            let k = Int32(keys.count); keys.append(key); keyIndex[key] = k; return k
        }
        let shift = Int32(lineShift)
        parent.append(contentsOf: other.parent.lazy.map { $0 < 0 ? -1 : $0 + shift })
        step.append(contentsOf: other.step.lazy.map { $0 == Self.none || $0 < 0 ? $0 : map[Int($0)] })
    }
}
