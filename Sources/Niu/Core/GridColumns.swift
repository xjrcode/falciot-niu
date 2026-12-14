import Foundation

/// Which of a table's columns its tab reads and shows, and in which order (the bottom bar's Columns popover). Kept per
/// table of a connection (`GridColumnChoices`). The columns left out are stored, not those chosen, so a column added
/// to the table later is shown; a stored name the table no longer has is ignored. An order dragged by hand in the
/// grid goes over it, kept with the table's filter (`TableFilterState.columnOrder`, `GridColumns.arranged`).
struct GridColumnChoice: Codable, Equatable, Sendable {
    var hidden: [String] = []
    /// The table's own order; nil follows the default in Settings (`TableSettings.gridColumnOrder`).
    var order: TableSettings.ColumnOrder?

    init(hidden: [String] = [], order: TableSettings.ColumnOrder? = nil) {
        self.hidden = hidden
        self.order = order
    }

    /// Each field on its own: an unknown order or a mistyped list keeps its default.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        hidden = ((try? c.decodeIfPresent([String].self, forKey: .hidden)) ?? nil) ?? []
        order = (try? c.decodeIfPresent(TableSettings.ColumnOrder.self, forKey: .order)) ?? nil
    }
}

/// The SELECT a table tab runs for a choice (`GridColumnChoice`). Pure: tested.
///
/// Edits and deletes find their row by the primary key, or by every column of a table without one
/// (`TableTabModel.whereFor`): those columns are always read, whatever the choice says ("locked"), so a statement
/// never targets a row by fewer columns than before. A view is read-only in the tab: none is locked.
enum GridColumns {
    /// The columns that are always read.
    static func locked(columns: [String], primaryKey: [String], isView: Bool) -> Set<String> {
        if isView { return [] }
        return Set(primaryKey.isEmpty ? columns : primaryKey)
    }

    /// The columns left out: those of `choice.hidden` the table has, the locked ones never.
    static func hidden(columns: [String], choice: GridColumnChoice, locked: Set<String>) -> Set<String> {
        Set(choice.hidden).intersection(columns).subtracting(locked)
    }

    /// The columns read, in the order the grid shows them: the table's own order, or `defaultOrder` (Settings).
    static func shown(columns: [String], choice: GridColumnChoice, locked: Set<String>,
                      defaultOrder: TableSettings.ColumnOrder = .table) -> [String] {
        let out = hidden(columns: columns, choice: choice, locked: locked)
        return ColumnChoices.ordered(columns.filter { !out.contains($0) }, choice.order ?? defaultOrder)
    }

    /// The SELECT list: nil for `*` (every column in the table's order, or the columns not known yet).
    static func selectList(columns: [String], choice: GridColumnChoice, locked: Set<String>,
                           defaultOrder: TableSettings.ColumnOrder = .table) -> [String]? {
        guard !columns.isEmpty else { return nil }
        let list = shown(columns: columns, choice: choice, locked: locked, defaultOrder: defaultOrder)
        return list == columns ? nil : list
    }

    /// What is kept for the table: the names left out that it has (others dropped), in the table's order.
    static func pruned(_ choice: GridColumnChoice, columns: [String]) -> GridColumnChoice {
        let h = Set(choice.hidden)
        return GridColumnChoice(hidden: columns.filter { h.contains($0) }, order: choice.order)
    }

    /// What the Columns popover's Apply keeps for an order chosen there: nothing of its own when it is the default in
    /// Settings (the table follows that default from then on), the order otherwise (the table keeps it whatever the
    /// default becomes).
    static func own(_ chosen: TableSettings.ColumnOrder, defaultOrder: TableSettings.ColumnOrder) -> TableSettings.ColumnOrder? {
        chosen == defaultOrder ? nil : chosen
    }

    // MARK: The order dragged by hand (`TableFilterState.columnOrder`)

    /// The columns `shown` (in the table's own order: what the page reads) in the order the person dragged them to
    /// (`remembered`, by name): those it names, in its order; one it does not name (added to the table since) right
    /// after the column before it in `shown`, wherever that one went, or first when it is the first. Names
    /// `remembered` has and `shown` has not (left out by the Columns popover, or gone from the table) are skipped.
    static func arranged(_ remembered: [String]?, shown: [String]) -> [String] {
        guard let remembered, !remembered.isEmpty else { return shown }
        let wanted = Set(shown)
        var out: [String] = []
        var placed = Set<String>()
        for n in remembered where wanted.contains(n) && !placed.contains(n) {
            out.append(n)
            placed.insert(n)
        }
        for i in shown.indices where !placed.contains(shown[i]) {
            let at = i == 0 ? 0 : (out.firstIndex(of: shown[i - 1]).map { $0 + 1 } ?? out.count)
            out.insert(shown[i], at: at)
            placed.insert(shown[i])
        }
        return out
    }

    /// What is kept once the person dragged a column: `moved` (the grid's columns as they stand now), with the table's
    /// other columns (those the Columns popover leaves out) after the column they followed in the order kept before
    /// (`previous`, over `own`). Nil when that is `own`, every column of the table in its own order: nothing to keep.
    static func kept(moved: [String], previous: [String]?, own: [String]) -> [String]? {
        let before = arranged(previous, shown: own)
        var out = moved
        var placed = Set(moved)
        for i in before.indices where !placed.contains(before[i]) {
            let at = i == 0 ? 0 : (out.firstIndex(of: before[i - 1]).map { $0 + 1 } ?? out.count)
            out.insert(before[i], at: at)
            placed.insert(before[i])
        }
        return out == own ? nil : out
    }

    /// A remembered order read back for a table whose columns are `own` (in its own order): the names it no longer
    /// has dropped; nil when what is left puts the columns in their own order anyway.
    static func pruned(order: [String]?, own: [String]) -> [String]? {
        guard let order else { return nil }
        let has = Set(own)
        var seen = Set<String>()
        let left = order.filter { has.contains($0) && seen.insert($0).inserted }
        return left.isEmpty || arranged(left, shown: own) == own ? nil : left
    }
}

/// The grids' column choices, by table (`ColumnWidths.key`: the connection, the database, the schema, the table), in
/// `grid-columns.json` in the app's folder (or the `--profile` one). Written when a choice changes (only by the
/// person); the least recently changed tables go first past `maxKeys`.
@MainActor
enum GridColumnChoices {
    static var file: URL { Paths.support.appendingPathComponent("grid-columns.json") }
    static let maxKeys = 400

    private struct Stored: Codable { var keys: [String] = []; var choices: [String: GridColumnChoice] = [:] }
    private static var stored: Stored?

    private static func load() -> Stored {
        if let s = stored { return s }
        let s = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) } ?? Stored()
        stored = s
        return s
    }

    static func choice(_ key: String) -> GridColumnChoice { load().choices[key] ?? GridColumnChoice() }

    static func set(_ key: String, _ choice: GridColumnChoice) {
        var s = load()
        s.keys.removeAll { $0 == key }
        if choice == GridColumnChoice() {
            s.choices[key] = nil
        } else {
            s.choices[key] = choice
            s.keys.append(key)
        }
        while s.keys.count > maxKeys { s.choices[s.keys.removeFirst()] = nil }
        stored = s
        if ReadOnlyRun.blocksWrite("grid columns") { return }
        if let data = try? JSONEncoder().encode(s) { try? data.write(to: file, options: .atomic) }
    }

    /// Forgets what is in memory (the self-test reads the file again).
    static func reloadForTesting() { stored = nil }
}
