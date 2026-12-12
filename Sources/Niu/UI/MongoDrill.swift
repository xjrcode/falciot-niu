import Foundation

// `MongoStep` (one step into a value) is in Core/MongoStaging.swift.

/// Drill-down in the MongoDB Table view: a nested document or array of one document shown as a table of its own.
///
/// - An array of documents: a row per element, an `#` column (its index) and a column per key of any element (in the
///   order they first appear); elements that are not documents show in a `(value)` column.
/// - An array of anything else: `#` and `value`.
/// - A document: a row per field, columns `key`, `value` and `type` (one row per field rather than one wide row: a
///   document is read field by field, and its fields may be nested again).
///
/// Every cell knows its path from the drilled value, so a scalar is edited with `$set` on the full dotted path from
/// the document root (arrays by index), and a container is drilled into again. Pure: tested.
enum MongoDrill {
    enum Shape: Equatable { case documents, values, fields }

    struct Table {
        var shape: Shape = .fields
        var columns: [String] = []
        var rows: [[Cell]] = []
        var kinds: [[GridCellKind]] = []
        /// The value of each cell (nil: missing), and its path from the drilled value (nil: not a value, `#`).
        var values: [[BSON?]] = []
        var paths: [[[MongoStep]?]] = []
    }

    /// The value at `path` inside `v` (nil when a step is missing or crosses a scalar).
    static func value(_ v: BSON, _ path: [MongoStep]) -> BSON? {
        var cur = v
        for s in path {
            switch (s, cur) {
            case (.key(let k), .document(let d)): guard let n = d[k] else { return nil }; cur = n
            case (.index(let i), .array(let a)): guard a.indices.contains(i) else { return nil }; cur = a[i]
            default: return nil
            }
        }
        return cur
    }

    static func value(in doc: BSONDocument, _ path: [MongoStep]) -> BSON? { value(.document(doc), path) }

    /// `items.3.sku`: the path `$set` writes to.
    static func dotted(_ path: [MongoStep]) -> String { path.map(\.dotted).joined(separator: ".") }

    /// A top-level table column (`address.city`) as steps.
    static func steps(_ keys: [String]) -> [MongoStep] { keys.map { .key($0) } }

    /// A non-empty document or array: something to open as a table.
    static func canDrill(_ v: BSON?) -> Bool {
        switch v {
        case .document(let d)?: return !d.isEmpty
        case .array(let a)?: return !a.isEmpty
        default: return false
        }
    }

    /// The breadcrumb: `collection`, `_id=<short>`, then each step.
    static func crumbs(collection: String, id: BSON, path: [MongoStep]) -> [String] {
        [collection, "_id=" + shortID(id)] + path.map(\.crumb)
    }

    /// An `_id` short enough for a crumb: an ObjectId's last 8 hex digits (the counter part, what tells documents of
    /// one batch apart), a string or number as written (cut at 20 characters).
    static func shortID(_ id: BSON) -> String {
        if case .objectId(let o) = id { return "…" + o.hex.suffix(8) }
        let text: String
        switch id {
        case .string(let s): text = s
        default: text = MongoJSON.format(id, pretty: false)
        }
        return text.count > 20 ? String(text.prefix(19)) + "…" : text
    }

    static func build(_ v: BSON) -> Table {
        var t = Table()
        func add(_ cells: [(BSON?, [MongoStep]?)], index: Int?) {
            var r: [Cell] = [], k: [GridCellKind] = [], vs: [BSON?] = [], ps: [[MongoStep]?] = []
            if let index { r.append(String(index)); k.append(.number); vs.append(nil); ps.append(nil) }
            for (value, path) in cells {
                let (text, kind) = MongoTable.cell(value)
                r.append(text); k.append(kind); vs.append(value); ps.append(path)
            }
            t.rows.append(r); t.kinds.append(k); t.values.append(vs); t.paths.append(ps)
        }
        switch v {
        case .array(let a) where !a.isEmpty && a.contains(where: { $0.documentValue != nil }):
            t.shape = .documents
            var keys: [String] = [], seen = Set<String>()
            for e in a { if case .document(let d) = e { for k in d.keys where seen.insert(k).inserted { keys.append(k) } } }
            if let i = keys.firstIndex(of: "_id"), i > 0 { keys.remove(at: i); keys.insert("_id", at: 0) }
            let others = a.contains { $0.documentValue == nil }
            t.columns = ["#"] + keys + (others ? [L("(value)")] : [])
            for (i, e) in a.enumerated() {
                var cells: [(BSON?, [MongoStep]?)] = keys.map { k in
                    (e.documentValue?[k], [.index(i), .key(k)])
                }
                if others { cells.append(e.documentValue == nil ? (e, [.index(i)]) : (nil, nil)) }
                add(cells, index: i)
            }
        case .array(let a):
            t.shape = .values
            t.columns = ["#", "value"]
            for (i, e) in a.enumerated() { add([(e, [.index(i)])], index: i) }
        case .document(let d):
            t.shape = .fields
            t.columns = ["key", "value", "type"]
            for (k, e) in d.elements {
                let (text, kind) = MongoTable.cell(e)
                t.rows.append([k, text, typeLabel(e)])
                t.kinds.append([.string, kind, .other])
                t.values.append([nil, e, nil])
                t.paths.append([[.key(k)], [.key(k)], [.key(k)]])
            }
        default:
            t.shape = .values
            t.columns = ["value"]
            add([(v, [])], index: nil)
        }
        return t
    }

    static func typeLabel(_ v: BSON) -> String {
        switch v {
        case .document(let d): return String(format: L("Object (%d)"), d.count)
        case .array(let a): return String(format: L("Array (%d)"), a.count)
        default: return v.typeName
        }
    }

    /// The rows shown after the level's own filter and sort (indexes into `t.rows`). Filter: rows with a cell that
    /// contains the text, case and accents ignored. Sort: by the column's text, numbers as numbers.
    static func order(_ t: Table, filter: String, sort: (column: Int, ascending: Bool)?) -> [Int] {
        let f = filter.trimmingCharacters(in: .whitespaces)
        var idx = Array(t.rows.indices)
        if !f.isEmpty {
            idx = idx.filter { r in t.rows[r].contains { ($0 ?? "").range(of: f, options: [.caseInsensitive, .diacriticInsensitive]) != nil } }
        }
        if let s = sort, s.column < t.columns.count {
            func key(_ r: Int) -> String { t.rows[r][s.column] ?? "" }
            idx.sort { a, b in
                let x = key(a), y = key(b)
                let c: ComparisonResult
                if let dx = Double(x), let dy = Double(y) { c = dx < dy ? .orderedAscending : dx > dy ? .orderedDescending : .orderedSame }
                else { c = x.localizedStandardCompare(y) }
                if c == .orderedSame { return a < b }
                return s.ascending ? c == .orderedAscending : c == .orderedDescending
            }
        }
        return idx
    }
}
