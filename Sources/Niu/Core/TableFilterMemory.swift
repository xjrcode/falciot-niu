import Foundation

/// The column a table's rows are sorted by (the header's click), as kept between launches.
struct TableSort: Codable, Equatable, Sendable {
    var column: String
    var ascending: Bool
}

/// A table tab's filter as kept between launches: the bar's rows, how ticked rows combine, whether the bar is shown,
/// and the filter that runs (the rows as they were applied, and how they combined; nil when none runs). With them, the
/// rows' sort (nil: none chosen, the Settings default applies): what the page query asks for, as the filter is; and the
/// order the grid's column titles were dragged to (`GridColumns.arranged`; nil: the table's own order).
struct TableFilterState: Codable, Equatable, Sendable {
    var rules: [FilterRule] = []
    var combine = FilterCombine.and
    var showBar = false
    var running: [FilterRule]?
    var runningCombine = FilterCombine.and
    var sort: TableSort?
    /// Every column of the table by name, in the order the person put them in by dragging titles (those the Columns
    /// popover leaves out included, where they were). Nil: the table's own order (Table or A–Z, the Columns popover's).
    var columnOrder: [String]?

    init(rules: [FilterRule] = [], combine: FilterCombine = .and, showBar: Bool = false, running: [FilterRule]? = nil,
         runningCombine: FilterCombine = .and, sort: TableSort? = nil, columnOrder: [String]? = nil) {
        self.rules = rules
        self.combine = combine
        self.showBar = showBar
        self.running = running
        self.runningCombine = runningCombine
        self.sort = sort
        self.columnOrder = columnOrder
    }

    /// Nothing worth keeping: no rows, no sort and no column order (the entry is forgotten).
    var isEmpty: Bool { rules.isEmpty && sort == nil && columnOrder == nil }

    private enum Keys: String, CodingKey { case rules, combine, showBar, running, runningCombine, sort, columnOrder }

    /// Field by field: a row that does not read (an operator a later version added, a malformed entry) is left out of
    /// the bar alone. A running filter with such a row is not run at all (what runs would not be what was applied).
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        rules = FilterRule.readable(((try? c.decodeIfPresent([LossyRule].self, forKey: .rules)) ?? nil) ?? [])
        combine = ((try? c.decodeIfPresent(FilterCombine.self, forKey: .combine)) ?? nil) ?? .and
        showBar = ((try? c.decodeIfPresent(Bool.self, forKey: .showBar)) ?? nil) ?? false
        let run = ((try? c.decodeIfPresent([LossyRule].self, forKey: .running)) ?? nil)
        running = run.flatMap { list in list.allSatisfy { $0.rule != nil } && !list.isEmpty ? FilterRule.readable(list) : nil }
        runningCombine = ((try? c.decodeIfPresent(FilterCombine.self, forKey: .runningCombine)) ?? nil) ?? .and
        sort = (try? c.decodeIfPresent(TableSort.self, forKey: .sort)) ?? nil
        // An entry written before the order was kept has none; a list that does not read, or an empty one, is none.
        columnOrder = ((try? c.decodeIfPresent([String].self, forKey: .columnOrder)) ?? nil).flatMap { $0.isEmpty ? nil : $0 }
    }

    func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: Keys.self)
        try c.encode(rules, forKey: .rules)
        try c.encode(combine, forKey: .combine)
        try c.encode(showBar, forKey: .showBar)
        try c.encodeIfPresent(running, forKey: .running)
        try c.encode(runningCombine, forKey: .runningCombine)
        try c.encodeIfPresent(sort, forKey: .sort)
        try c.encodeIfPresent(columnOrder, forKey: .columnOrder)
    }
}

/// The table tabs' filters, by table (`ColumnWidths.key`: the connection, the database, the schema, the table), in
/// `table-filters.json` in the app's folder (or the `--profile` one) and nowhere else. Kept in memory at every change
/// (a value being typed included), written 0.5 s after the last one and when the app quits (`save`), as the column
/// widths are. The rows' sort is kept in the same entry: it is saved and read back at the same moments as the filter,
/// and goes into the same page query. So is the order the grid's columns were dragged to, read back at the same moment
/// (before the first page). A table without rows, sort or column order has no entry; the least recently changed tables
/// go first past `maxKeys`.
@MainActor
enum TableFilterMemory {
    static var file: URL { Paths.support.appendingPathComponent("table-filters.json") }
    static let maxKeys = 400
    static let saveDelay: Duration = .milliseconds(500)

    /// One table's entry, read on its own: one that does not read is left out, never the others.
    private struct LossyState: Decodable {
        let state: TableFilterState?
        init(from d: Decoder) throws { state = try? TableFilterState(from: d) }
    }
    private struct Stored: Codable {
        var keys: [String] = []
        var tables: [String: TableFilterState] = [:]
        init() {}
        private enum Keys: String, CodingKey { case keys, tables }
        init(from d: Decoder) throws {
            let c = try d.container(keyedBy: Keys.self)
            let all = ((try? c.decodeIfPresent([String: LossyState].self, forKey: .tables)) ?? nil) ?? [:]
            tables = all.compactMapValues(\.state)
            keys = (((try? c.decodeIfPresent([String].self, forKey: .keys)) ?? nil) ?? []).filter { tables[$0] != nil }
            for k in tables.keys where !keys.contains(k) { keys.insert(k, at: 0) }
        }
        func encode(to e: Encoder) throws {
            var c = e.container(keyedBy: Keys.self)
            try c.encode(keys, forKey: .keys)
            try c.encode(tables, forKey: .tables)
        }
    }
    private static var stored: Stored?
    private static var saveScheduled = false

    private static func load() -> Stored {
        if let s = stored { return s }
        let s = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) } ?? Stored()
        stored = s
        return s
    }

    static func state(_ key: String) -> TableFilterState? { load().tables[key] }

    /// Keeps `state` for the table (in memory now, on disk shortly); a state without rows, sort or column order forgets
    /// the table.
    static func set(_ key: String, _ state: TableFilterState) {
        var s = load()
        guard s.tables[key] != state || state.isEmpty else { return }
        s.keys.removeAll { $0 == key }
        if state.isEmpty {
            guard s.tables[key] != nil else { return }
            s.tables[key] = nil
        } else {
            s.tables[key] = state
            s.keys.append(key)
        }
        while s.keys.count > maxKeys { s.tables[s.keys.removeFirst()] = nil }
        stored = s
        scheduleSave()
    }

    private static func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        Task { @MainActor in
            try? await Task.sleep(for: saveDelay)
            saveScheduled = false
            save()
        }
    }

    /// Written at once (when the app quits, and the self-test).
    static func save() {
        if ReadOnlyRun.blocksWrite("table filters") { return }
        guard let s = stored, let data = try? JSONEncoder().encode(s) else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// Forgets what is in memory (the self-test reads the file again).
    static func reloadForTesting() { stored = nil }
}
