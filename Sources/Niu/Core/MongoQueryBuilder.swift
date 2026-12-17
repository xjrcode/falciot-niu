import Foundation

/// The MongoDB query builder: conditions (field, operator, value), the fields to return and the sort, turned into the
/// three texts of a find (filter, projection, sort). Pure: the view only edits `State`.
///
/// A value is read by the type the field has in the documents on the page (`sample`): text for a string field, an
/// ObjectId for 24 hex digits in an ObjectId field, a date for an ISO date or a day's name (`today`) in a date field;
/// otherwise shell syntax
/// (`42`, `true`, `null`, `ISODate('…')`) and, when that does not parse, the text itself.
enum MongoQueryBuilder {
    enum Op: String, CaseIterable, Sendable {
        case eq, ne, gt, gte, lt, lte, contains, startsWith, inList, exists, missing, isNull

        var title: String {
            switch self {
            case .eq: return "="
            case .ne: return "≠"
            case .gt: return ">"
            case .gte: return "≥"
            case .lt: return "<"
            case .lte: return "≤"
            case .contains: return L("contains")
            case .startsWith: return L("starts with")
            case .inList: return L("is one of")
            case .exists: return L("exists")
            case .missing: return L("does not exist")
            case .isNull: return L("is null")
            }
        }
        var takesValue: Bool { self != .exists && self != .missing && self != .isNull }
    }

    struct Condition: Identifiable, Equatable, Sendable {
        var id = UUID()
        var field = ""
        var op = Op.eq
        var value = ""
    }

    struct SortKey: Identifiable, Equatable, Sendable {
        var id = UUID()
        var field = ""
        var ascending = true
    }

    struct State: Equatable, Sendable {
        var conditions = [Condition()]
        /// Any condition (`$or`) rather than all of them.
        var any = false
        /// The fields returned; empty: all of them.
        var projected: [String] = []
        var hideID = false
        var sort: [SortKey] = []
        /// The page size as typed; empty (or not a number) keeps the one in use.
        var limit = ""
    }

    /// The dotted paths found in `docs` (objects opened up to `depth` levels, arrays not entered), in the order they
    /// first appear, each with the first value seen that is not null.
    static func fields(_ docs: [BSONDocument], depth: Int = 3, limit: Int = 400) -> [(path: String, sample: BSON)] {
        var order: [String] = [], samples: [String: BSON] = [:]
        func walk(_ d: BSONDocument, _ prefix: String, _ level: Int) {
            for (k, v) in d.elements {
                let path = prefix.isEmpty ? k : prefix + "." + k
                if samples[path] == nil {
                    guard order.count < limit else { return }
                    order.append(path); samples[path] = v
                } else if case .null = samples[path]! { samples[path] = v }
                if case .document(let sub) = v, level < depth { walk(sub, path, level + 1) }
            }
        }
        for d in docs { walk(d, "", 1) }
        return order.map { ($0, samples[$0] ?? .null) }
    }

    static func value(_ text: String, sample: BSON?) -> BSON {
        let t = text.trimmingCharacters(in: .whitespaces)
        switch sample {
        case .string?: return .string(t)
        case .objectId?:
            if t.count == 24, t.allSatisfy(\.isHexDigit), let v = try? MongoJSON.parse("ObjectId('\(t)')") { return v }
        case .datetime?:
            if let word = DateWord.named(t), let v = try? MongoJSON.parse(word.isoDate()) { return v }
            if !t.contains("("), let v = try? MongoJSON.parse("ISODate('\(t)')") { return v }
        default: break
        }
        if let v = try? MongoJSON.parse(t) {
            switch v {
            case .document, .array: break
            default: return v
            }
        }
        return .string(t)
    }

    /// One condition as (field, what the field is matched against); nil while it has no field.
    static func clause(_ c: Condition, sample: BSON?) -> (String, BSON)? {
        let f = c.field.trimmingCharacters(in: .whitespaces)
        guard !f.isEmpty else { return nil }
        func op(_ name: String, _ v: BSON) -> BSON { .document(BSONDocument([(name, v)])) }
        let v = value(c.value, sample: sample)
        let text = c.value.trimmingCharacters(in: .whitespaces)
        switch c.op {
        case .eq: return (f, v)
        case .ne: return (f, op("$ne", v))
        case .gt: return (f, op("$gt", v))
        case .gte: return (f, op("$gte", v))
        case .lt: return (f, op("$lt", v))
        case .lte: return (f, op("$lte", v))
        case .contains: return (f, .regex(NSRegularExpression.escapedPattern(for: text), "i"))
        case .startsWith: return (f, .regex("^" + NSRegularExpression.escapedPattern(for: text), "i"))
        case .inList:
            let items = c.value.split(separator: ",").map { value(String($0), sample: sample) }
            return (f, op("$in", .array(items)))
        case .exists: return (f, op("$exists", .bool(true)))
        case .missing: return (f, op("$exists", .bool(false)))
        case .isNull: return (f, .null)
        }
    }

    /// The find's filter: the conditions in one document when all must match and no field repeats, `$and` when one
    /// does, `$or` when any may match.
    static func filter(_ s: State, samples: [String: BSON]) -> BSONDocument {
        let clauses = s.conditions.compactMap { clause($0, sample: samples[$0.field.trimmingCharacters(in: .whitespaces)]) }
        guard !clauses.isEmpty else { return BSONDocument() }
        let each = clauses.map { BSON.document(BSONDocument([$0])) }
        if clauses.count == 1 { return BSONDocument(clauses) }
        if s.any { return BSONDocument([("$or", .array(each))]) }
        if Set(clauses.map(\.0)).count == clauses.count { return BSONDocument(clauses) }
        return BSONDocument([("$and", .array(each))])
    }

    static func projection(_ s: State) -> BSONDocument {
        var pairs = s.projected.filter { $0 != "_id" || !s.hideID }.map { ($0, BSON.int32(1)) }
        if s.hideID { pairs.append(("_id", .int32(0))) }
        return BSONDocument(pairs)
    }

    static func sort(_ s: State) -> BSONDocument {
        var seen = Set<String>()
        return BSONDocument(s.sort.compactMap { k in
            let f = k.field.trimmingCharacters(in: .whitespaces)
            guard !f.isEmpty, seen.insert(f).inserted else { return nil }
            return (f, .int32(k.ascending ? 1 : -1))
        })
    }

    /// The three fields of the find as text (projection and sort empty when there is none).
    static func texts(_ s: State, samples: [String: BSON]) -> (filter: String, projection: String, sort: String) {
        func text(_ d: BSONDocument, empty: String) -> String { d.isEmpty ? empty : MongoJSON.format(.document(d), pretty: false) }
        return (text(filter(s, samples: samples), empty: "{}"), text(projection(s), empty: ""), text(sort(s), empty: ""))
    }
}
