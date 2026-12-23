import Foundation

/// The SQL condition that keeps the rows behind chosen groups of a summary (a stretch marked on a chart).
enum SummaryFilter {
    struct Field: Equatable, Sendable {
        var name: String
        /// Its dates were grouped (`Summary.rowDated`): a label is a year, a quarter, a month or a day.
        var dated = false
        /// The column holds numbers: they are written bare and compared as numbers.
        var numbers = false
    }

    /// The first day of a date group and the first day after it: `2026` → 2026-01-01 and 2027-01-01, `2026-Q2` →
    /// 2026-04-01 and 2026-07-01, `2026-03`, `2026-03-14`. Nil: not such a label (a date with its time, any text).
    static func span(_ label: String) -> (from: String, to: String)? {
        let u = Array(label.utf8)
        func int(_ a: Int, _ n: Int) -> Int? {
            guard a + n <= u.count else { return nil }
            var v = 0
            for b in u[a..<a + n] { guard b >= 0x30, b <= 0x39 else { return nil }; v = v * 10 + Int(b - 0x30) }
            return v
        }
        func day(_ y: Int, _ m: Int, _ d: Int = 1) -> String { String(format: "%04d-%02d-%02d", y, m, d) }
        /// `m` months after year `y`'s January, as a first of month.
        func month(_ y: Int, _ m: Int) -> String { day(y + (m - 1) / 12, (m - 1) % 12 + 1) }
        guard let y = int(0, 4) else { return nil }
        switch u.count {
        case 4: return (day(y, 1), day(y + 1, 1))
        case 7 where u[4] == 0x2D && u[5] == 0x51:
            guard let q = int(6, 1), (1...4).contains(q) else { return nil }
            return (month(y, (q - 1) * 3 + 1), month(y, q * 3 + 1))
        case 7 where u[4] == 0x2D:
            guard let m = int(5, 2), (1...12).contains(m) else { return nil }
            return (month(y, m), month(y, m + 1))
        case 10 where u[4] == 0x2D && u[7] == 0x2D:
            guard let m = int(5, 2), let d = int(8, 2) else { return nil }
            var cal = Calendar(identifier: .gregorian)
            cal.timeZone = TimeZone(identifier: "UTC") ?? .current
            guard let at = cal.date(from: DateComponents(year: y, month: m, day: d)),
                  cal.dateComponents([.year, .month, .day], from: at) == DateComponents(year: y, month: m, day: d),
                  let next = cal.date(byAdding: .day, value: 1, to: at) else { return nil }
            let n = cal.dateComponents([.year, .month, .day], from: next)
            return (day(y, m, d), day(n.year ?? y, n.month ?? m, n.day ?? d))
        default: return nil
        }
    }

    /// What keeps the rows of `groups` (each: one label per field, as `Summary.Row.labels`). `ordered`: the groups
    /// are a stretch of the summary in its fields' own order, so one field's stretch is written as a range (from the
    /// first to the last: what lies between them is in the stretch too). Nil: nothing chosen.
    static func condition(fields: [Field], groups: [[String]], ordered: Bool, dialect: SQLDialect) -> String? {
        let groups = groups.filter { $0.count == fields.count }
        guard !fields.isEmpty, !groups.isEmpty else { return nil }
        if fields.count == 1 { return one(fields[0], groups.map { $0[0] }, ordered: ordered, dialect: dialect) }
        let each = groups.map { g in zip(fields, g).map { one($0, [$1], ordered: false, dialect: dialect) }.joined(separator: " AND ") }
        return each.count == 1 ? each[0] : each.map { "(" + $0 + ")" }.joined(separator: "\n   OR ")
    }

    /// The same as rows of a table's filter bar (which joins them with AND), when it can be said so: one column down
    /// and a single stretch (a range of dates, BETWEEN, one value, or NULL alone). Nil: only `condition` says it.
    static func rules(fields: [Field], groups: [[String]], ordered: Bool) -> [FilterRule]? {
        guard fields.count == 1, let f = fields.first else { return nil }
        let labels = groups.compactMap { $0.count == 1 ? $0[0] : nil }
        let named = labels.filter { $0 != Summary.nullLabel }
        func rule(_ op: FilterOp, _ a: String = "", _ b: String = "") -> FilterRule {
            FilterRule(enabled: true, target: .column(f.name), op: op, value: a, value2: b)
        }
        guard !labels.isEmpty else { return nil }
        if named.isEmpty { return [rule(.isNull)] }
        guard named.count == labels.count else { return nil }
        if let runs = runs(f, named, ordered: ordered) {
            return runs.count == 1 ? [rule(.greaterEq, runs[0].from), rule(.less, runs[0].to)] : nil
        }
        if named.count == 1 { return [rule(.equal, named[0])] }
        if between(f, named, ordered: ordered) {
            let sorted = named.sorted(by: Summary.before)
            return [rule(.between, sorted[0], sorted[sorted.count - 1])]
        }
        return nil
    }

    /// Date groups as stretches of days (each to before its `to`), joined where they touch, or all into one when
    /// `ordered`. Nil: the labels are not all date groups.
    private static func runs(_ f: Field, _ named: [String], ordered: Bool) -> [(from: String, to: String)]? {
        guard f.dated, !named.isEmpty else { return nil }
        let spans = named.compactMap(span)
        guard spans.count == named.count else { return nil }
        var runs: [(from: String, to: String)] = []
        for s in spans.sorted(by: { $0.from < $1.from }) {
            if let last = runs.last, ordered || last.to == s.from { runs[runs.count - 1].to = max(last.to, s.to) } else { runs.append(s) }
        }
        return runs
    }

    /// Numbers, or dates taken one by one, in order: what lies between the first and the last is in the stretch.
    private static func between(_ f: Field, _ named: [String], ordered: Bool) -> Bool {
        ordered && named.count > 1 && (f.numbers ? named.allSatisfy { Summary.number($0) != nil } : named.allSatisfy(Summary.looksLikeDate))
    }

    private static func one(_ f: Field, _ labels: [String], ordered: Bool, dialect: SQLDialect) -> String {
        let col = dialect.quoteIdent(f.name)
        func text(_ s: String) -> String { f.numbers && Summary.number(s) != nil ? s : dialect.literal(s) }
        let null = labels.contains(Summary.nullLabel)
        let named = labels.filter { $0 != Summary.nullLabel }
        var parts: [String] = []
        if let runs = runs(f, named, ordered: ordered) {
            // Date groups: from the first day of a group to before the first day after it, so a time of day on the
            // last day is kept too (BETWEEN two days would stop at its midnight).
            parts = runs.map { "\(col) >= \(dialect.literal($0.from)) AND \(col) < \(dialect.literal($0.to))" }
        } else if between(f, named, ordered: ordered) {
            // Numbers, or dates taken one by one: between the first and the last of the stretch.
            let sorted = named.sorted(by: Summary.before)
            parts = ["\(col) BETWEEN \(text(sorted[0])) AND \(text(sorted[sorted.count - 1]))"]
        } else if named.count == 1 {
            parts = ["\(col) = \(text(named[0]))"]
        } else if !named.isEmpty {
            parts = ["\(col) IN (\(named.map(text).joined(separator: ", ")))"]
        }
        if null { parts.append("\(col) IS NULL") }
        return parts.count == 1 ? parts[0] : "(" + parts.joined(separator: " OR ") + ")"
    }

    /// `SELECT * FROM source WHERE …`: `source` a table's name, with the filter it already has, if any.
    static func select(table: String, filter: String?, condition: String) -> String {
        let has = filter.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        return "SELECT *\nFROM \(table)\nWHERE " + (has.map { "(\($0))\n  AND (\(condition))" } ?? condition) + ";"
    }

    /// The rows of `statement` that `condition` keeps: the statement as a derived table. Nil: no statement.
    static func select(statement: String?, condition: String) -> String? {
        guard var s = statement?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty else { return nil }
        while s.hasSuffix(";") { s = String(s.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        guard !s.isEmpty else { return nil }
        return "SELECT *\nFROM (\n\(s)\n) AS chosen\nWHERE \(condition);"
    }
}
