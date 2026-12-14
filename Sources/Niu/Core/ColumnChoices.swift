import Foundation

/// Typing in a list's search field (an enum cell's values, a filter row's columns): the entries whose title contains
/// the text anywhere, case and accents ignored; those that start with it first, then the others, each group in the
/// list's own order. Surrounding spaces are ignored; nothing typed keeps the whole list. Pure: tested.
enum SearchMatch {
    static let options: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]

    static func matches(_ title: String, _ query: String) -> Bool {
        let q = query.trimmingCharacters(in: .whitespaces)
        return q.isEmpty || title.range(of: q, options: options) != nil
    }

    static func ranked<T>(_ items: [T], _ query: String, title: (T) -> String) -> [T] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return items }
        var starts: [T] = [], others: [T] = []
        for it in items {
            let t = title(it)
            guard t.range(of: q, options: options) != nil else { continue }
            if t.range(of: q, options: options.union(.anchored)) != nil { starts.append(it) } else { others.append(it) }
        }
        return starts + others
    }
}

/// Where a list's highlight starts and how ↑ ↓ move it (`SearchList`). Pure: tested.
enum ListHighlight {
    /// On the current entry; the first when none is current; 0 for an empty list.
    static func start<T>(_ list: [T], isCurrent: (T) -> Bool) -> Int { list.firstIndex(where: isCurrent) ?? 0 }

    /// One step up or down, stopping at the first and the last entry (no wrap).
    static func moved(_ index: Int, by step: Int, count: Int) -> Int { max(0, min(index + step, count - 1)) }
}

/// An entry of the Column list is its own identity (no two entries name the same target).
extension FilterTarget: Identifiable {
    var id: FilterTarget { self }
}

/// The Column pop-up of a filter row (`ColumnChoiceList`): "Any column" and "Raw SQL" in that order, then the table's
/// columns in the order Settings keep (`TableSettings.filterColumnOrder`: the table's own, or alphabetical). Typing
/// keeps "Any column" and "Raw SQL" while their title contains the text, and ranks the columns (`SearchMatch`).
/// Pure: tested.
enum ColumnChoices {
    /// `names` in the table's order, or alphabetical as Finder sorts (`localizedStandardCompare`: case ignored, digits
    /// as numbers); names that compare the same keep the table's order.
    static func ordered(_ names: [String], _ order: TableSettings.ColumnOrder) -> [String] { ordered(names, order) { $0 } }

    /// Anything named by a column (the Row panel's fields, the grid's columns) in that order, `name` giving its column.
    /// The one ordering the filter's Column list, the Row panel and the grid's columns share.
    static func ordered<T>(_ items: [T], _ order: TableSettings.ColumnOrder, name: (T) -> String) -> [T] {
        guard order == .alphabetical else { return items }
        return items.enumerated().sorted { a, b in
            let c = name(a.element).localizedStandardCompare(name(b.element))
            return c == .orderedSame ? a.offset < b.offset : c == .orderedAscending
        }.map(\.element)
    }

    /// What the list shows for `query`, in order.
    static func list(_ names: [String], order: TableSettings.ColumnOrder, query: String) -> [FilterTarget] {
        let specials = [FilterTarget.any, .raw].filter { SearchMatch.matches(title($0), query) }
        let columns = SearchMatch.ranked(ordered(names, order), query) { $0 }
        return specials + columns.map { FilterTarget.column($0) }
    }

    /// The line under the list when text is typed and no column matches it ("Any column" or "Raw SQL" may still be
    /// listed); nil otherwise.
    static func noMatch(_ query: String, _ list: [FilterTarget]) -> String? {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty, !list.contains(where: { if case .column = $0 { return true }; return false }) else { return nil }
        return String(format: L("No column matches “%@”."), q)
    }

    /// The entry's title, as the list and the pop-up show it.
    static func title(_ t: FilterTarget) -> String {
        switch t {
        case .any: return L("Any column")
        case .raw: return L("Raw SQL")
        case .column(let name): return name
        }
    }
}
