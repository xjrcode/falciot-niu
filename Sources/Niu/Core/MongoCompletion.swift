import Foundation

/// Completion for the MongoDB fields written in the shell's syntax (filter, projection, sort, pipelines): the names
/// of the fields seen in the documents on screen, as dotted paths, and the operators after a `$`. It answers with
/// the SQL editor's types, so the same list shows it (`CompletingTextView`).
///
/// The fields are those of the page shown, not of the whole collection (that would be a query of its own): a field
/// no document on screen has is not offered. A path with a dot is put in quotes, as the shell needs it.
///
/// In a filter (and a pipeline's `$match`) it reads where the cursor is: a key or a value, and of which field. A value
/// offers what the field's type can take (a date's days by name, true and false) and the operators, written whole
/// (`{ $gte: | }`); they are found by their plain words too (`equal`, `igual`).
enum MongoCompletion {
    /// `filter`: the find's filter. `names`: projection and sort, only names. `pipeline`: stages and expressions too.
    enum Mode: Sendable { case filter, names, pipeline }

    struct Field: Equatable, Sendable {
        let path: String
        let type: String
    }

    static let maxFields = 600

    /// A field's path written as a key: as it is when it is a plain name, else in quotes (`'address.city'`).
    static func keyText(_ path: String) -> String {
        let plain = !path.isEmpty && path.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "_" || $0 == "$" }
        return plain ? path : "'" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }

    /// The paths of the fields of `docs`, in the order first seen: fields of documents, and of the documents inside
    /// arrays (under the array's own path, as queries name them). Bounded, so a huge document costs little.
    static func fields(_ docs: [BSONDocument], maxDepth: Int = 5) -> [Field] {
        var seen: [String: Int] = [:]
        var out: [Field] = []
        var budget = 40_000
        func walk(_ d: BSONDocument, _ prefix: String, _ depth: Int) {
            for (k, v) in d.elements {
                guard budget > 0, out.count < maxFields else { return }
                budget -= 1
                let path = prefix.isEmpty ? k : prefix + "." + k
                if let i = seen[path] {
                    // Null in the first document, something else later: the type that says more.
                    if out[i].type == "Null", v != .null { out[i] = Field(path: path, type: v.typeName) }
                } else {
                    seen[path] = out.count
                    out.append(Field(path: path, type: v.typeName))
                }
                guard depth < maxDepth else { continue }
                switch v {
                case .document(let inner): walk(inner, path, depth + 1)
                case .array(let a):
                    for case .document(let inner) in a.prefix(20) { walk(inner, path, depth + 1) }
                default: break
                }
            }
        }
        for d in docs.prefix(200) { walk(d, "", 1) }
        return out
    }

    static let queryOperators = [
        "$eq", "$ne", "$gt", "$gte", "$lt", "$lte", "$in", "$nin", "$and", "$or", "$nor", "$not", "$exists", "$type",
        "$regex", "$options", "$expr", "$elemMatch", "$all", "$size", "$mod", "$text", "$search", "$where",
    ]
    static let stages = [
        "$match", "$project", "$group", "$sort", "$limit", "$skip", "$unwind", "$lookup", "$addFields", "$set", "$unset",
        "$count", "$facet", "$replaceRoot", "$replaceWith", "$sample", "$sortByCount", "$bucket", "$bucketAuto",
        "$unionWith", "$merge", "$out", "$graphLookup", "$geoNear", "$densify", "$fill", "$setWindowFields", "$redact",
    ]
    static let expressions = [
        "$sum", "$avg", "$min", "$max", "$first", "$last", "$push", "$addToSet", "$cond", "$ifNull", "$concat",
        "$toString", "$toInt", "$toDouble", "$toDate", "$toObjectId", "$dateToString", "$dateTrunc", "$year", "$month",
        "$dayOfMonth", "$hour", "$size", "$filter", "$map", "$reduce", "$arrayElemAt", "$mergeObjects", "$substr",
        "$toLower", "$toUpper", "$trim", "$split", "$add", "$subtract", "$multiply", "$divide", "$round",
    ]

    /// The sign an operator shows in the list, what it says, and the plain words that also find it.
    private static let about: [String: (sign: String, says: String, words: String)] = [
        "$eq": ("=", "equal to", "equal equals igual"),
        "$ne": ("≠", "not equal to", "not equal different distinto diferent"),
        "$gt": (">", "greater than", "greater after mayor major después després"),
        "$gte": ("≥", "greater than or equal to", "greater equal from since mayor major igual desde des"),
        "$lt": ("<", "less than", "less before menor antes abans"),
        "$lte": ("≤", "less than or equal to", "less equal until menor igual hasta fins"),
        "$in": ("∈", "one of a list", "one any list alguno algun lista llista"),
        "$nin": ("∉", "none of a list", "none list ninguno cap lista llista"),
        "$and": ("&", "all of these", ""), "$or": ("|", "any of these", ""), "$nor": ("⊽", "none of these", ""),
        "$not": ("!", "the opposite", ""),
        "$exists": ("∃", "the field is there", "existe existeix"),
        "$regex": (".*", "matches a pattern", "contains like match contiene conté"),
        "$elemMatch": ("[ ]", "an element matches", "element elemento"),
        "$all": ("∀", "has all of a list", "todos tots"), "$size": ("#", "array of that length", "length count longitud"),
        "$mod": ("%", "", ""), "$type": ("T", "", "tipo tipus"), "$expr": ("ƒ", "", ""), "$text": ("“”", "", ""), "$where": ("ƒ", "", ""),
        "$sum": ("Σ", "", ""), "$add": ("+", "", ""), "$subtract": ("−", "", ""), "$multiply": ("×", "", ""), "$divide": ("÷", "", ""),
        "$sort": ("↕", "", ""),
    ]
    /// What a field can be matched with, and how each is written whole (nil: `{ $op:  }`), the cursor `back` from the end.
    private static let fieldOperators = ["$eq", "$ne", "$gt", "$gte", "$lt", "$lte", "$in", "$nin", "$exists", "$regex", "$not", "$elemMatch",
                                         "$all", "$size", "$type", "$mod"]
    private static let whole: [String: (text: String, back: Int)] = [
        "$in": ("{ $in: [] }", 3), "$nin": ("{ $nin: [] }", 3), "$all": ("{ $all: [] }", 3), "$regex": ("{ $regex: '' }", 3),
        "$not": ("{ $not: {  } }", 4), "$elemMatch": ("{ $elemMatch: {  } }", 4), "$exists": ("{ $exists: true }", 0), "$mod": ("{ $mod: [] }", 3),
    ]
    private static let logical = ["$and", "$or", "$nor", "$expr", "$text", "$where"]
    private static let stageSet = Set(stages), expressionSet = Set(expressions)

    private static func operatorItem(_ name: String, whole wrap: Bool = false) -> SQLCompletion.Suggestion {
        let a = about[name]
        let sign = a?.sign ?? (stageSet.contains(name) ? "▸" : expressionSet.contains(name) ? "ƒ" : "$")
        let says = a.map { $0.says.isEmpty ? "" : L($0.says) } ?? ""
        guard wrap else { return .init(text: name, kind: .keyword, detail: says, badge: sign) }
        let w = whole[name] ?? ("{ " + name + ":  }", 2)
        return .init(text: w.text, kind: .keyword, detail: says, label: name, badge: sign, caretBack: w.back)
    }

    /// How an operator answers to a word typed without its `$`: 0 by its name, 1 by a plain word; nil: not at all.
    private static func operatorRank(_ name: String, _ lower: String) -> Int? {
        if lower.isEmpty { return 0 }
        if lower.hasPrefix("$") { return name.lowercased().hasPrefix(lower) ? 0 : nil }
        if name.dropFirst().lowercased().hasPrefix(lower) { return 0 }
        return (about[name]?.words ?? "").split(separator: " ").contains { $0.hasPrefix(lower) } ? 1 : nil
    }

    /// Where the cursor is in the query before it.
    struct Place: Equatable {
        /// At a key of a document (else at a value).
        var key = true
        /// The keys that lead here, outermost first, without the one being typed.
        var keys: [String] = []
        /// Directly inside an array.
        var inArray = false
        /// A value whose place is already taken (`{ paid: true | }`): nothing more fits before a comma.
        var filled = false

        /// The field: the keys that are not operators, after the last `$match` of a pipeline.
        var path: String { queryKeys.filter { !$0.hasPrefix("$") }.joined(separator: ".") }
        var queryKeys: [String] { keys.lastIndex(of: "$match").map { Array(keys[($0 + 1)...]) } ?? keys }
        /// The operator the place belongs to: the last key, when it is one.
        var op: String? { queryKeys.last.flatMap { $0.hasPrefix("$") ? $0 : nil } }
    }

    /// Reads the text up to `end`. nil inside a string, a regular expression, or a call (`ISODate(`): nothing to say.
    static func place(_ text: String, upTo end: Int) -> Place? {
        enum Frame { case object(key: String, colon: Bool), array, call }
        let u = Array((text as NSString).substring(to: min(max(0, end), (text as NSString).length)).utf16)
        var frames: [Frame] = []
        var i = 0
        var last: UInt16 = 0    // the last character that is not a space
        func setKey(_ k: String) { if case .object(_, false)? = frames.last { frames[frames.count - 1] = .object(key: k, colon: false) } }
        while i < u.count {
            let c = u[i]
            switch c {
            case 32, 9, 10, 13: i += 1; continue
            case 123: frames.append(.object(key: "", colon: false))
            case 91: frames.append(.array)
            case 40: frames.append(.call)
            case 125, 93, 41: _ = frames.popLast()
            case 58: if case .object(let k, false)? = frames.last { frames[frames.count - 1] = .object(key: k, colon: true) }
            case 44: if case .object? = frames.last { frames[frames.count - 1] = .object(key: "", colon: false) }
            case 34, 39:
                var j = i + 1
                while j < u.count, u[j] != c { j += u[j] == 92 ? 2 : 1 }
                guard j < u.count else { return nil }
                setKey(String(decoding: u[(i + 1)..<j], as: UTF16.self))
                i = j
            case 47 where last == 58 || last == 91 || last == 44 || last == 40:
                var j = i + 1
                while j < u.count, u[j] != 47 { j += u[j] == 92 ? 2 : 1 }
                guard j < u.count else { return nil }
                i = j
            default:
                if isWord(c) {
                    var j = i
                    while j < u.count, isWord(u[j]) { j += 1 }
                    setKey(String(decoding: u[i..<j], as: UTF16.self))
                    i = j - 1
                }
            }
            last = c
            i += 1
        }
        var p = Place()
        for f in frames {
            if case .object(let k, true) = f { p.keys.append(k) }
        }
        switch frames.last {
        case .call?: return nil
        case .array?: p.key = false; p.inArray = true; p.filled = last != 91 && last != 44
        case .object(_, let colon)?: p.key = !colon; p.filled = colon && last != 58
        case nil: break
        }
        return p
    }

    /// What a value of a field of `type` can be (nil: the field is not known).
    private static func values(type: String?, lower: String, now: Date, calendar: Calendar) -> [SQLCompletion.Suggestion] {
        var out: [SQLCompletion.Suggestion] = []
        if type == "Date" {
            out = DateWord.matching(lower).map {
                let t = $0.isoDate(now: now, calendar: calendar)
                return .init(text: t, kind: .value, detail: t, label: $0.rawValue, badge: "#")
            }
        }
        if type == "ObjectId", "objectid".hasPrefix(lower) {
            out.append(.init(text: "ObjectId('')", kind: .value, label: "ObjectId('…')", badge: "#", caretBack: 2))
        }
        if type == "Boolean" || ((type == nil || type == "Null") && !lower.isEmpty) {
            out += booleans(lower)
        }
        if !lower.isEmpty, "null".hasPrefix(lower) { out.append(.init(text: "null", kind: .value, badge: "∅")) }
        return out
    }

    private static func booleans(_ lower: String) -> [SQLCompletion.Suggestion] {
        [("true", "✓"), ("false", "✗")].filter { $0.0.hasPrefix(lower) }.map { .init(text: $0.0, kind: .value, badge: $0.1) }
    }

    /// At a value of a filter: what the field's type can take, then (right after `field:`) the operators.
    private static func valueItems(_ p: Place, lower: String, fields: [Field], now: Date, calendar: Calendar)
        -> (values: [SQLCompletion.Suggestion], operators: [SQLCompletion.Suggestion]) {
        if p.op == "$exists" { return (booleans(lower), []) }
        let compared: Set<String> = ["$eq", "$ne", "$gt", "$gte", "$lt", "$lte"]
        guard p.op == nil || compared.contains(p.op!) || (p.inArray && ["$in", "$nin", "$all"].contains(p.op!)), !p.path.isEmpty else { return ([], []) }
        let values = values(type: fields.first { $0.path == p.path }?.type, lower: lower, now: now, calendar: calendar)
        guard p.op == nil, !p.inArray else { return (values, []) }
        let ops = fieldOperators.enumerated().compactMap { i, n in operatorRank(n, lower).map { (rank: $0, order: i, name: n) } }
            .sorted { ($0.rank, $0.order) < ($1.rank, $1.order) }
        return (values, ops.map { operatorItem($0.name, whole: true) })
    }

    private static func isWord(_ c: unichar) -> Bool {
        (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 46 || c == 36 || c == 45 || c == 64
    }

    /// What to offer at `cursor` (UTF-16). In a pipeline, stages and expression operators too, and `$field` references.
    static func suggest(text: String, cursor: Int, fields all: [Field], mode: Mode = .names,
                        now: Date = Date(), calendar: Calendar = .current) -> SQLCompletion.Result? {
        let pipeline = mode == .pipeline
        let s = text as NSString
        guard cursor >= 0, cursor <= s.length else { return nil }
        var start = cursor
        while start > 0, isWord(s.character(at: start - 1)) { start -= 1 }
        var end = cursor
        while end < s.length, isWord(s.character(at: end)) { end += 1 }
        let typed = s.substring(with: NSRange(location: start, length: cursor - start))
        let range = NSRange(location: start, length: end - start)
        let before: unichar? = start > 0 ? s.character(at: start - 1) : nil
        let quoted = before == 34 || before == 39   // " '
        let lower = typed.lowercased()

        // In a query (not in an expression, where a value can be anything) the place says what fits.
        let at = mode == .names ? nil : place(text, upTo: quoted ? start - 1 : start)
        if mode == .filter, at == nil { return nil }
        let query = at.flatMap { p in
            (mode == .filter || p.keys.contains("$match")) && !p.keys.contains("$expr") && !p.keys.contains("$where") ? p : nil
        }
        if let p = query, !p.key {
            guard !quoted, !p.filled else { return nil }
            let found = valueItems(p, lower: lower, fields: all, now: now, calendar: calendar)
            let items = found.values + found.operators
            guard !items.isEmpty else { return nil }
            return SQLCompletion.Result(range: range, items: items, prefix: typed, qualified: typed == "$", values: !found.values.isEmpty)
        }
        // Inside a field's own document (`address: { | }`, `lines: { $elemMatch: { | } }`) its fields go by their own name.
        var fields = all
        let inner = query.map(\.path) ?? ""
        if !inner.isEmpty {
            fields = all.filter { $0.path.hasPrefix(inner + ".") }.map { Field(path: String($0.path.dropFirst(inner.count + 1)), type: $0.type) }
        }

        /// 0: starts with what was typed; 1: one of its parts does; 2: has it inside; nil: no match.
        func rank(_ name: String) -> Int? {
            if lower.isEmpty { return 0 }
            let n = name.lowercased()
            if n.hasPrefix(lower) { return 0 }
            if n.split(separator: ".").contains(where: { $0.hasPrefix(lower) }) { return 1 }
            return n.contains(lower) ? 2 : nil
        }

        var items: [(rank: Int, order: Int, s: SQLCompletion.Suggestion)] = []
        if typed.hasPrefix("$") {
            var names = queryOperators
            if pipeline { names = stages + expressions + queryOperators }
            var seen = Set<String>()
            for (i, n) in names.enumerated() where seen.insert(n).inserted {
                if let r = rank(n), r < 2 || lower.count > 2 { items.append((r, i, operatorItem(n))) }
            }
            // In a pipeline `$name` is also a field's value.
            if pipeline {
                let word = String(lower.dropFirst())
                for (i, f) in fields.enumerated() where word.isEmpty || f.path.lowercased().hasPrefix(word) {
                    items.append((1, 10_000 + i, .init(text: "$" + f.path, kind: .column, detail: f.type)))
                }
            }
        } else {
            let next: unichar? = end < s.length ? s.character(at: end) : nil
            for (i, f) in fields.enumerated() {
                guard let r = rank(f.path) else { continue }
                // A path with a dot (or a dash) is a key only inside quotes.
                let plain = f.path.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "_" }
                var insert = f.path
                if quoted {
                    if let before, next != before { insert += String(utf16CodeUnits: [before], count: 1) }
                } else if !plain {
                    insert = "\"" + f.path + "\""
                }
                items.append((r, i, .init(text: insert, kind: .column, detail: f.type)))
            }
            // Operators without their `$`: a field's comparisons inside its document, and / or / nor beside the fields,
            // the stages in a pipeline.
            if !quoted, let at {
                let names = query != nil ? (inner.isEmpty ? (lower.isEmpty ? [] : logical) : fieldOperators)
                    : (at.keys.isEmpty && at.key && !lower.isEmpty ? stages : [])
                let first = !inner.isEmpty
                for (i, n) in names.enumerated() {
                    if let r = operatorRank(n, lower) { items.append((first ? r - 2 : r, 10_000 + i, operatorItem(n))) }
                }
            }
        }
        guard !items.isEmpty else { return nil }
        items.sort { ($0.rank, $0.order) < ($1.rank, $1.order) }
        return SQLCompletion.Result(range: range, items: items.prefix(SQLCompletion.maxItems).map(\.s), prefix: typed,
                                    qualified: typed.hasSuffix(".") || typed == "$")
    }
}
