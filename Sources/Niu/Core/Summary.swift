import Foundation

/// How a summary's value is worked out from the rows of each group.
enum SummaryFunction: String, CaseIterable, Sendable {
    case count = "Count", distinct = "Count distinct", sum = "Sum", average = "Average", min = "Minimum", max = "Maximum"

    /// Needs a column of numbers (Count and Count distinct take any column; Count takes none too: the rows).
    var needsNumbers: Bool { self == .sum || self == .average || self == .min || self == .max }
}

/// How the dates of a dimension are grouped.
enum SummaryDates: String, CaseIterable, Sendable {
    case year = "By year", quarter = "By quarter", month = "By month", day = "By day", exact = "Each value"

    /// `2026-03-14…` as this group's label; a text that is not a date is its own group.
    func label(_ s: String) -> String {
        guard self != .exact, Summary.looksLikeDate(s) else { return s }
        switch self {
        case .year: return String(s.prefix(4))
        case .month: return String(s.prefix(7))
        case .day: return String(s.prefix(10))
        case .quarter:
            let month = Int(s.dropFirst(5).prefix(2)) ?? 1
            return s.prefix(4) + "-Q\((month - 1) / 3 + 1)"
        case .exact: return s
        }
    }
}

enum SummarySort: String, CaseIterable, Sendable { case label = "By name", value = "By value" }

/// One value of a summary: a function over a column, or the row count.
struct SummaryValue: Equatable, Hashable, Sendable {
    /// The column the function reads; nil: the rows themselves are counted.
    var column: String?
    var function = SummaryFunction.count
}

/// What a pivot or a chart shows of a grid's rows: the columns whose values make the groups down (one to
/// `maxRows`) and across (none to `maxColumns`), and the values worked out for each group (one to `maxValues`).
struct SummarySpec: Equatable, Sendable {
    var rows: [String] = []
    var columns: [String] = []
    var values: [SummaryValue] = [SummaryValue()]
    var dates = SummaryDates.month
    var sort = SummarySort.label

    static let maxRows = 4, maxColumns = 2, maxValues = 4

    init() {}

    init(rows: [String], columns: [String] = [], values: [SummaryValue], dates: SummaryDates = .month, sort: SummarySort = .label) {
        self.rows = rows; self.columns = columns; self.values = values; self.dates = dates; self.sort = sort
    }

    /// One column across at most and one value.
    init(rows: [String], column: String? = nil, value: String? = nil, function: SummaryFunction = .count,
         dates: SummaryDates = .month, sort: SummarySort = .label) {
        self.init(rows: rows, columns: column.map { [$0] } ?? [], values: [SummaryValue(column: value, function: function)], dates: dates, sort: sort)
    }

    /// Whether every column it names is among `columns` and each function has what it needs.
    func fits(_ columns: [String]) -> Bool {
        guard !rows.isEmpty, rows.count <= Self.maxRows, self.columns.count <= Self.maxColumns,
              !values.isEmpty, values.count <= Self.maxValues else { return false }
        let named = rows + self.columns + values.compactMap(\.column)
        return named.allSatisfy(columns.contains) && values.allSatisfy { $0.column != nil || $0.function == .count }
    }

    /// A first summary of these rows: down, the first column of dates, else the text column with the fewest different
    /// values (two at least); the value, the sum of the first column of numbers that is not a key, else the row count.
    static func suggested(columns: [String], rows: [[Cell]]) -> SummarySpec {
        var spec = SummarySpec()
        guard !columns.isEmpty else { return spec }
        let sample = rows.prefix(2000)
        var numbers: [Int] = [], dates: [Int] = [], texts: [(Int, Int)] = []
        for c in columns.indices {
            var seen = Set<String>(), allNumbers = true, allDates = true, any = false
            for r in sample where c < r.count {
                guard let v = r[c] else { continue }
                any = true
                if allNumbers && Summary.number(v) == nil { allNumbers = false }
                if allDates && !Summary.looksLikeDate(v) { allDates = false }
                if seen.count <= 200 { seen.insert(v) }
            }
            guard any else { continue }
            if allNumbers { numbers.append(c) } else if allDates { dates.append(c) } else { texts.append((c, seen.count)) }
        }
        let down = dates.first ?? texts.filter { $0.1 >= 2 && $0.1 <= 200 }.min { $0.1 < $1.1 }?.0 ?? texts.first?.0 ?? 0
        spec.rows = [columns[down]]
        let measure = numbers.first { c in
            let n = columns[c].lowercased()
            return c != down && n != "id" && !n.hasSuffix("_id") && !n.hasSuffix(" id") && !n.hasSuffix("no.")
        }
        if let measure { spec.values = [SummaryValue(column: columns[measure], function: .sum)] }
        return spec
    }
}

/// A grid's rows summarised: one row per group down, one value per group across, and their totals.
struct Summary: Sendable {
    struct Row: Sendable, Equatable {
        var labels: [String]
        /// One per group across and value (`columnKeys.count × valueTitles.count`, a group's values together; with
        /// nothing across, one per value); nil: no row of the grid falls there.
        var values: [Decimal?]
        /// The row's own total, one per value.
        var totals: [Decimal?]
        var total: Decimal? { totals.first ?? nil }
    }

    /// The names of the columns down.
    var rowTitles: [String] = []
    /// The groups across (two columns across: both names joined); empty when nothing goes across.
    var columnKeys: [String] = []
    /// "Sum · amount", "Rows": one per value.
    var valueTitles: [String] = []
    var rows: [Row] = []
    /// As a row's `values`: each group across's total, per value.
    var totals: [Decimal?] = []
    /// One per value.
    var grands: [Decimal?] = []
    var grand: Decimal? { grands.first ?? nil }
    var valueTitle: String { valueTitles.first ?? "" }
    /// Values that are not numbers, left out of a function that needs them.
    var skipped = 0
    /// Groups across left out: only the `maxColumns` with the most are kept.
    var columnsLeftOut = 0
    /// Whether the first column down holds dates (a chart draws it as a line by default and keeps its order).
    var datesDown = false
    /// One per column down: whether its dates were grouped (it holds nothing but dates).
    var rowDated: [Bool] = []

    static let nullLabel = "NULL"
    static let maxColumns = 60

    /// `2026-03-14`, alone or followed by a time.
    static func looksLikeDate(_ s: String) -> Bool {
        let u = Array(s.utf8.prefix(11))
        guard u.count >= 10 else { return false }
        func digit(_ i: Int) -> Bool { u[i] >= 0x30 && u[i] <= 0x39 }
        guard digit(0), digit(1), digit(2), digit(3), u[4] == 0x2D, digit(5), digit(6), u[7] == 0x2D, digit(8), digit(9) else { return false }
        return u.count == 10 || u[10] == 0x20 || u[10] == 0x54
    }

    /// A plain number (`-12`, `3.50`, `1e6`), nothing else: no spaces, no thousands separators.
    static func number(_ s: String) -> Decimal? {
        var digits = false, dot = false, exponent = false
        for (i, b) in s.utf8.enumerated() {
            switch b {
            case 0x30...0x39: digits = true
            case 0x2D, 0x2B: guard i == 0 || exponent else { return nil }
            case 0x2E: guard !dot, !exponent else { return nil }; dot = true
            case 0x45, 0x65: guard digits, !exponent else { return nil }; exponent = true
            default: return nil
            }
        }
        guard digits, s.utf8.count <= 40 else { return nil }
        return Decimal(string: s, locale: Locale(identifier: "en_US_POSIX"))
    }

    struct Tally: Sendable {
        var n = 0
        var sum = Decimal(0)
        var lo: Decimal?, hi: Decimal?
        var seen: Set<String> = []
        /// The different values, counted somewhere else (a server's COUNT(DISTINCT …)): it stands for `seen`.
        var distinct: Decimal?

        /// Another group's rows added to this one's (the different values of both can't be had this way).
        mutating func add(_ o: Tally) {
            n += o.n; sum += o.sum
            if let l = o.lo, lo.map({ l < $0 }) ?? true { lo = l }
            if let h = o.hi, hi.map({ h > $0 }) ?? true { hi = h }
        }

        func value(_ f: SummaryFunction) -> Decimal? {
            switch f {
            case .count: return Decimal(n)
            case .distinct: return distinct ?? Decimal(seen.count)
            case .sum: return n == 0 ? nil : sum
            case .average: return n == 0 ? nil : sum / Decimal(n)
            case .min: return lo
            case .max: return hi
            }
        }
    }

    /// The summary `spec` asks of `rows` (`columns`: their names). A spec that names a column not there gives an
    /// empty summary.
    static func make(columns: [String], rows: [[Cell]], spec: SummarySpec) -> Summary {
        var out = Summary()
        guard spec.fits(columns) else { return out }
        let down = spec.rows.compactMap { columns.firstIndex(of: $0) }
        let across = spec.columns.compactMap { columns.firstIndex(of: $0) }
        let measures = spec.values.map { v in (column: v.column.flatMap { columns.firstIndex(of: $0) }, f: v.function) }
        let count = measures.count
        out.rowTitles = spec.rows
        out.valueTitles = spec.values.map { v in v.column.map { L(v.function.rawValue) + " · " + $0 } ?? L("Rows") }

        let dated = Set((down + across).filter { holdsDates($0, rows) })
        out.datesDown = dated.contains(down[0])
        out.rowDated = down.map { dated.contains($0) && spec.dates != .exact }
        func label(_ r: [Cell], _ c: Int) -> String {
            guard c < r.count, let v = r[c] else { return nullLabel }
            return dated.contains(c) ? spec.dates.label(v) : v
        }

        let empty = [Tally](repeating: Tally(), count: count)
        var rowIndex: [[String]: Int] = [:], rowLabels: [[String]] = []
        var colIndex: [String: Int] = [:], colLabels: [String] = [], colParts: [[String]] = []
        var cells: [[Int: [Tally]]] = [], rowTally: [[Tally]] = [], colTally: [[Tally]] = [], grand = empty
        if across.isEmpty { colLabels = [""]; colParts = [[]]; colTally = [empty] }
        for (n, r) in rows.enumerated() {
            // Worked out in a task for many rows: one that is cancelled stops here, with nothing.
            if n & 0x3FFF == 0x3FFF, Task.isCancelled { return Summary() }
            let key = down.map { label(r, $0) }
            let ri: Int
            if let i = rowIndex[key] { ri = i } else {
                ri = rowLabels.count; rowIndex[key] = ri; rowLabels.append(key); cells.append([:]); rowTally.append(empty)
            }
            var ci = 0
            if !across.isEmpty {
                let parts = across.map { label(r, $0) }, k = parts.joined(separator: " · ")
                if let i = colIndex[k] { ci = i } else {
                    ci = colLabels.count; colIndex[k] = ci; colLabels.append(k); colParts.append(parts); colTally.append(empty)
                }
            }
            for (v, m) in measures.enumerated() {
                var text: String?, number: Decimal?
                if let c = m.column {
                    guard c < r.count, let s = r[c] else { continue }
                    if m.f.needsNumbers {
                        guard let d = Self.number(s) else { out.skipped += 1; continue }
                        number = d
                    } else if m.f == .distinct { text = s }
                }
                func add(_ t: inout Tally) {
                    t.n += 1
                    if let number {
                        t.sum += number
                        if t.lo.map({ number < $0 }) ?? true { t.lo = number }
                        if t.hi.map({ number > $0 }) ?? true { t.hi = number }
                    }
                    if let text { t.seen.insert(text) }
                }
                add(&cells[ri][ci, default: empty][v]); add(&rowTally[ri][v]); add(&colTally[ci][v]); add(&grand[v])
            }
        }
        assemble(&out, spec: spec, down: down.count, hasAcross: !across.isEmpty,
                 groups: Groups(rowLabels: rowLabels, colLabels: colLabels, colParts: colParts, cells: cells,
                                rowTally: rowTally, colTally: colTally, grand: grand))
        return out
    }

    /// The groups of a summary as they are counted, before they are put in order.
    struct Groups: Sendable {
        var rowLabels: [[String]] = []
        /// One per group across (its names joined, and apart); with nothing across, one: "".
        var colLabels: [String] = [], colParts: [[String]] = []
        /// Per row, its tallies by group across (one tally per value).
        var cells: [[Int: [Tally]]] = []
        var rowTally: [[Tally]] = [], colTally: [[Tally]] = [], grand: [Tally] = []
    }

    /// Whether column `c` of `rows` holds nothing but dates (its first rows are looked at).
    static func holdsDates(_ c: Int, _ rows: [[Cell]]) -> Bool {
        var any = false
        for r in rows.prefix(2000) where c < r.count {
            guard let v = r[c] else { continue }
            guard looksLikeDate(v) else { return false }
            any = true
        }
        return any
    }

    /// The columns down and across of `spec` whose dates are grouped: those that hold nothing but dates.
    static func dated(columns: [String], rows: [[Cell]], spec: SummarySpec) -> Set<String> {
        Set((spec.rows + spec.columns).filter { name in columns.firstIndex(of: name).map { holdsDates($0, rows) } ?? false })
    }

    /// Puts counted groups in the summary's order: the groups across by name (the `maxColumns` with the most), the
    /// rows as `spec.sort` says.
    static func assemble(_ out: inout Summary, spec: SummarySpec, down: Int, hasAcross: Bool, groups g: Groups) {
        let functions = spec.values.map(\.function)
        let rowLabels = g.rowLabels, colLabels = g.colLabels, colParts = g.colParts, cells = g.cells
        let rowTally = g.rowTally, colTally = g.colTally, grand = g.grand
        func values(_ t: [Tally]?) -> [Decimal?] { functions.indices.map { t?[$0].value(functions[$0]) } }
        let first = functions[0]

        // Across: by name; only the `maxColumns` with the most (of the first value) when there are more.
        var kept = Array(colLabels.indices)
        if hasAcross {
            if kept.count > maxColumns {
                out.columnsLeftOut = kept.count - maxColumns
                // Groups with as much: by name, so the same ones are kept however the rows came.
                kept = Array(kept.sorted {
                    let x = magnitude(colTally[$0][0].value(first)), y = magnitude(colTally[$1][0].value(first))
                    return x != y ? x > y : colLabels[$0] < colLabels[$1]
                }.prefix(maxColumns))
            }
            kept.sort { a, b in
                for (x, y) in zip(colParts[a], colParts[b]) where x != y { return before(x, y) }
                return false
            }
            out.columnKeys = kept.map { colLabels[$0] }
        }
        out.totals = kept.flatMap { values(colTally[$0]) }
        out.grands = values(grand)

        var order = Array(rowLabels.indices)
        switch spec.sort {
        case .label:
            order.sort { a, b in
                for (x, y) in zip(rowLabels[a], rowLabels[b]) where x != y { return before(x, y) }
                return false
            }
        case .value:
            // By the first value. Several columns down: each level's groups by their own total, largest first, so a
            // group's rows stay together.
            var groups: [[String]: Decimal] = [:]
            for i in order {
                let m = magnitude(rowTally[i][0].value(first))
                for depth in 1..<max(1, down) { groups[Array(rowLabels[i].prefix(depth)), default: 0] += m }
            }
            order.sort { a, b in
                let la = rowLabels[a], lb = rowLabels[b]
                for depth in 0..<la.count where la[depth] != lb[depth] {
                    let x: Decimal, y: Decimal
                    if depth == la.count - 1 {
                        x = rowTally[a][0].value(first) ?? 0; y = rowTally[b][0].value(first) ?? 0
                    } else {
                        x = groups[Array(la.prefix(depth + 1))] ?? 0; y = groups[Array(lb.prefix(depth + 1))] ?? 0
                    }
                    return x != y ? x > y : before(la[depth], lb[depth])
                }
                return false
            }
        }
        out.rows = order.map { i in
            Row(labels: rowLabels[i], values: kept.flatMap { values(cells[i][$0]) }, totals: values(rowTally[i]))
        }
    }

    private static func magnitude(_ d: Decimal?) -> Decimal { d.map { $0 < 0 ? -$0 : $0 } ?? 0 }

    /// Names in order: numbers by their value, anything else as Finder sorts names; NULL last.
    static func before(_ a: String, _ b: String) -> Bool {
        if a == nullLabel || b == nullLabel { return b == nullLabel && a != nullLabel }
        if let x = number(a), let y = number(b) { return x < y }
        return a.localizedStandardCompare(b) == .orderedAscending
    }
}
