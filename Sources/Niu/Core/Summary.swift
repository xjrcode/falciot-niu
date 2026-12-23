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

/// What a pivot or a chart shows of a grid's rows: the columns whose values make the groups down (one or two) and
/// across (none or one), and the value worked out for each group.
struct SummarySpec: Equatable, Sendable {
    var rows: [String] = []
    var column: String?
    /// The column the function reads; nil: the rows themselves are counted.
    var value: String?
    var function = SummaryFunction.count
    var dates = SummaryDates.month
    var sort = SummarySort.label

    /// Whether every column it names is among `columns` and the function has what it needs.
    func fits(_ columns: [String]) -> Bool {
        guard let first = rows.first, !first.isEmpty, rows.count <= 2 else { return false }
        let named = rows + [column, value].compactMap { $0 }
        return named.allSatisfy(columns.contains) && (value != nil || function == .count)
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
        if let measure { spec.value = columns[measure]; spec.function = .sum }
        return spec
    }
}

/// A grid's rows summarised: one row per group down, one value per group across, and their totals.
struct Summary: Sendable {
    struct Row: Sendable, Equatable {
        var labels: [String]
        /// One per `columnKeys` (one alone when nothing goes across); nil: no row of the grid falls there.
        var values: [Decimal?]
        var total: Decimal?
    }

    /// The names of the columns down.
    var rowTitles: [String] = []
    /// The groups across; empty when nothing goes across.
    var columnKeys: [String] = []
    var rows: [Row] = []
    /// One per `columnKeys` (one alone when nothing goes across).
    var totals: [Decimal?] = []
    var grand: Decimal?
    /// "Sum of amount", "Rows".
    var valueTitle = ""
    /// Values that are not numbers, left out of a function that needs them.
    var skipped = 0
    /// Groups across left out: only the `maxColumns` with the most are kept.
    var columnsLeftOut = 0
    /// Whether the first column down holds dates (a chart draws it as a line by default and keeps its order).
    var datesDown = false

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

    private struct Tally {
        var n = 0
        var sum = Decimal(0)
        var lo: Decimal?, hi: Decimal?
        var seen: Set<String> = []

        func value(_ f: SummaryFunction) -> Decimal? {
            switch f {
            case .count: return Decimal(n)
            case .distinct: return Decimal(seen.count)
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
        let down = spec.rows.compactMap { columns.firstIndex(of: $0) }
        guard !down.isEmpty, down.count == spec.rows.count else { return out }
        let across = spec.column.flatMap { columns.firstIndex(of: $0) }
        let measure = spec.value.flatMap { columns.firstIndex(of: $0) }
        if spec.value != nil && measure == nil { return out }
        if measure == nil && spec.function != .count { return out }
        out.rowTitles = spec.rows
        out.valueTitle = spec.value.map { L(spec.function.rawValue) + " · " + $0 } ?? L("Rows")

        // Dates are grouped only in a column that holds nothing but dates.
        func holdsDates(_ c: Int) -> Bool {
            var any = false
            for r in rows.prefix(2000) where c < r.count {
                guard let v = r[c] else { continue }
                guard looksLikeDate(v) else { return false }
                any = true
            }
            return any
        }
        let dated = Set((down + [across].compactMap { $0 }).filter(holdsDates))
        out.datesDown = dated.contains(down[0])
        func label(_ r: [Cell], _ c: Int) -> String {
            guard c < r.count, let v = r[c] else { return nullLabel }
            return dated.contains(c) ? spec.dates.label(v) : v
        }

        var rowIndex: [[String]: Int] = [:], rowLabels: [[String]] = []
        var colIndex: [String: Int] = [:], colLabels: [String] = []
        var cells: [[Int: Tally]] = [], rowTally: [Tally] = [], colTally: [Tally] = [], grand = Tally()
        if across == nil { colLabels = [""]; colTally = [Tally()] }
        let f = spec.function
        for r in rows {
            let key = down.map { label(r, $0) }
            let ri: Int
            if let i = rowIndex[key] { ri = i } else {
                ri = rowLabels.count; rowIndex[key] = ri; rowLabels.append(key); cells.append([:]); rowTally.append(Tally())
            }
            var ci = 0
            if let across {
                let k = label(r, across)
                if let i = colIndex[k] { ci = i } else { ci = colLabels.count; colIndex[k] = ci; colLabels.append(k); colTally.append(Tally()) }
            }
            var text: String?, number: Decimal?
            if let measure {
                guard measure < r.count, let v = r[measure] else { continue }
                if f.needsNumbers {
                    guard let d = Self.number(v) else { out.skipped += 1; continue }
                    number = d
                } else if f == .distinct { text = v }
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
            add(&cells[ri][ci, default: Tally()]); add(&rowTally[ri]); add(&colTally[ci]); add(&grand)
        }

        // Across: by name; only the `maxColumns` with the most when there are more.
        var kept = Array(colLabels.indices)
        if across != nil {
            if kept.count > maxColumns {
                out.columnsLeftOut = kept.count - maxColumns
                kept = Array(kept.sorted { magnitude(colTally[$0].value(f)) > magnitude(colTally[$1].value(f)) }.prefix(maxColumns))
            }
            kept.sort { before(colLabels[$0], colLabels[$1]) }
            out.columnKeys = kept.map { colLabels[$0] }
        }
        out.totals = kept.map { colTally[$0].value(f) }
        out.grand = grand.value(f)

        var order = Array(rowLabels.indices)
        switch spec.sort {
        case .label:
            order.sort { a, b in
                for (x, y) in zip(rowLabels[a], rowLabels[b]) where x != y { return before(x, y) }
                return false
            }
        case .value:
            // Two columns down: the first one's groups by their own total, then each group's rows by theirs.
            var outer: [String: Decimal] = [:]
            if down.count > 1 {
                var tallies: [String: [Decimal]] = [:]
                for i in order { tallies[rowLabels[i][0], default: []].append(magnitude(rowTally[i].value(f))) }
                outer = tallies.mapValues { $0.reduce(0, +) }
            }
            order.sort { a, b in
                if down.count > 1, rowLabels[a][0] != rowLabels[b][0] {
                    let x = outer[rowLabels[a][0]] ?? 0, y = outer[rowLabels[b][0]] ?? 0
                    return x != y ? x > y : before(rowLabels[a][0], rowLabels[b][0])
                }
                let x = rowTally[a].value(f) ?? 0, y = rowTally[b].value(f) ?? 0
                return x != y ? x > y : before(rowLabels[a].last ?? "", rowLabels[b].last ?? "")
            }
        }
        out.rows = order.map { i in
            Row(labels: rowLabels[i], values: kept.map { cells[i][$0]?.value(f) }, total: rowTally[i].value(f))
        }
        return out
    }

    private static func magnitude(_ d: Decimal?) -> Decimal { d.map { $0 < 0 ? -$0 : $0 } ?? 0 }

    /// Names in order: numbers by their value, anything else as Finder sorts names; NULL last.
    static func before(_ a: String, _ b: String) -> Bool {
        if a == nullLabel || b == nullLabel { return b == nullLabel && a != nullLabel }
        if let x = number(a), let y = number(b) { return x < y }
        return a.localizedStandardCompare(b) == .orderedAscending
    }
}
