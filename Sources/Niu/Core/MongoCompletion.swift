import Foundation

/// Completion for the MongoDB fields written in the shell's syntax (filter, projection, sort, pipelines): the names
/// of the fields seen in the documents on screen, as dotted paths, and the operators after a `$`. It answers with
/// the SQL editor's types, so the same list shows it (`CompletingTextView`).
///
/// The fields are those of the page shown, not of the whole collection (that would be a query of its own): a field
/// no document on screen has is not offered. A path with a dot is put in quotes, as the shell needs it.
enum MongoCompletion {
    struct Field: Equatable, Sendable {
        let path: String
        let type: String
    }

    static let maxFields = 600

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

    private static func isWord(_ c: unichar) -> Bool {
        (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 46 || c == 36 || c == 45
    }

    /// What to offer at `cursor` (UTF-16). `pipeline`: stages and expression operators too, and `$field` references.
    static func suggest(text: String, cursor: Int, fields: [Field], pipeline: Bool = false) -> SQLCompletion.Result? {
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
                if let r = rank(n), r < 2 || lower.count > 2 { items.append((r, i, .init(text: n, kind: .keyword))) }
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
        }
        guard !items.isEmpty else { return nil }
        items.sort { ($0.rank, $0.order) < ($1.rank, $1.order) }
        return SQLCompletion.Result(range: range, items: items.prefix(SQLCompletion.maxItems).map(\.s), prefix: typed,
                                    qualified: typed.hasSuffix(".") || typed == "$")
    }
}
