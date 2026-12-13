import Foundation

/// The table view of documents: one row per document, one column per top-level field (`_id` first, then in the order
/// fields first appear). Objects stay in one cell as a short preview; a column of objects can be flattened one level
/// into a column per field (`address.city`), and again for deeper levels. Arrays are never flattened: their length
/// differs from document to document. Built off the main thread.
struct MongoTable: Sendable {
    /// Path of each column from the document root.
    var paths: [[String]] = []
    /// Columns flattened into their fields that also keep values that are not objects (shown here; objects are not).
    var keptParents: Set<Int> = []
    /// Columns with at least one non-empty object: they can be flattened.
    var flattenable: Set<Int> = []
    var grid = GridData()
    /// Columns left out past `maxColumns`.
    var hiddenColumns = 0

    static let maxColumns = 500
    /// Text of a cell is cut here (the whole value is one Copy Value away).
    static let maxCellText = 10_000

    func name(_ column: Int) -> String { paths[column].joined(separator: ".") }

    static func lookup(_ d: BSONDocument, _ path: [String]) -> BSON? {
        var v: BSON = .document(d)
        for k in path {
            guard case .document(let sub) = v, let next = sub[k] else { return nil }
            v = next
        }
        return v
    }

    /// The value of a cell (nil: the field is missing, or the object is shown in flattened columns).
    func value(_ d: BSONDocument, column: Int) -> BSON? {
        let v = Self.lookup(d, paths[column])
        if keptParents.contains(column), case .document? = v { return nil }
        return v
    }

    static func build(_ docs: [BSONDocument], flattened: Set<[String]>, version: Int, sorted: (path: String, ascending: Bool)?) -> MongoTable {
        var top: [String] = [], seen = Set<String>()
        for d in docs { for k in d.keys where seen.insert(k).inserted { top.append(k) } }
        if let i = top.firstIndex(of: "_id"), i > 0 { top.remove(at: i); top.insert("_id", at: 0) }

        var t = MongoTable()
        var all: [(path: [String], kept: Bool)] = []
        func expand(_ path: [String]) {
            guard flattened.contains(path) else { all.append((path, false)); return }
            var keys: [String] = [], seen = Set<String>(), other = false
            for d in docs {
                switch lookup(d, path) {
                case .document(let sub)?: for k in sub.keys where seen.insert(k).inserted { keys.append(k) }
                case nil: break
                default: other = true
                }
            }
            if keys.isEmpty { all.append((path, false)); return }
            if other { all.append((path, true)) }
            for k in keys { expand(path + [k]) }
        }
        for k in top { expand([k]) }
        t.hiddenColumns = max(0, all.count - maxColumns)
        if all.count > maxColumns { all.removeLast(all.count - maxColumns) }
        t.paths = all.map(\.path)
        for (i, c) in all.enumerated() where c.kept { t.keptParents.insert(i) }

        var rows: [[Cell]] = [], kinds: [[GridCellKind]] = []
        rows.reserveCapacity(docs.count)
        kinds.reserveCapacity(docs.count)
        for d in docs {
            var r: [Cell] = [], k: [GridCellKind] = []
            r.reserveCapacity(all.count)
            k.reserveCapacity(all.count)
            for (i, _) in all.enumerated() {
                let v = t.value(d, column: i)
                if case .document(let sub)? = v, !sub.isEmpty { t.flattenable.insert(i) }
                let (text, kind) = cell(v)
                r.append(text)
                k.append(kind)
            }
            rows.append(r)
            kinds.append(k)
        }
        let names = t.paths.map { $0.joined(separator: ".") }
        var columns: [ColumnInfo] = []
        for (i, n) in names.enumerated() {
            columns.append(ColumnInfo(name: n, typeName: t.flattenable.contains(i) ? L("Object") : ""))
        }
        t.grid = GridData(columns: columns, rows: rows, version: version)
        t.grid.kinds = kinds
        t.grid.numberColumns = GridData.numberColumns(kinds: kinds)
        if let s = sorted, let i = names.firstIndex(of: s.path) { t.grid.sorted = GridSort(column: i, ascending: s.ascending) }
        return t
    }

    /// Text and kind of a cell. Missing fields are empty; null is written `null` (in italics), so they never look alike.
    static func cell(_ v: BSON?) -> (String, GridCellKind) {
        guard let v else { return ("", .missing) }
        switch v {
        case .null: return ("null", .null)
        case .undefined: return ("undefined", .null)
        case .string(let s): return (s.count > maxCellText ? String(s.prefix(maxCellText)) + "…" : s, .string)
        case .int32(let i): return (String(i), .number)
        case .int64(let i): return (String(i), .number)
        case .double(let d): return (MongoJSON.formatDouble(d), .number)
        case .decimal128(let b): return (Decimal128Text.toString(b), .number)
        case .bool(let b): return (b ? "true" : "false", .bool)
        case .objectId(let o): return (o.hex, .objectId)
        case .datetime(let ms): return (MongoJSON.isoString(ms: ms) ?? MongoTablePreview.text(v, max: 60), .date)
        case .document, .array: return (MongoTablePreview.text(v, max: 200), .container)
        default: return (MongoTablePreview.text(v, max: 200), .other)
        }
    }
}
