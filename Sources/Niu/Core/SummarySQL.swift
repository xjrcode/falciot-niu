import Foundation

/// A summary worked out by the server: the statement whose rows it summarises goes in as a derived table and the
/// groups are made with GROUP BY, so the rows themselves are never read.
enum SummarySQL {
    /// The rows a query tab reads of a statement run as a pivot: enough to know its columns and what they hold.
    static let sample = 200

    /// `statement` without the semicolons that end it; nil when nothing is left.
    static func bare(_ statement: String?) -> String? {
        guard var s = statement?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        while s.hasSuffix(";") { s = String(s.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        return s.isEmpty ? nil : s
    }

    /// A statement as the rows another reads: what goes before that one's SELECT, and what goes after its FROM.
    struct Source: Equatable {
        var with = ""
        var from: String
    }

    /// `statement` as a derived table called `src`. On SQL Server a statement with WITH can't be one: its
    /// definitions go first and the statement itself after them, as one more (`QueryRewrite.nested`).
    static func source(_ statement: String, dialect d: SQLDialect, indent: String = "") -> Source {
        let n = QueryRewrite.nested(statement, dialect: d)
        func lines(_ s: String) -> String {
            indent.isEmpty ? s : s.split(separator: "\n", omittingEmptySubsequences: false).map { indent + $0 }.joined(separator: "\n")
        }
        guard let definitions = n.definitions else { return Source(from: "(\n\(lines(n.body))\n) AS src") }
        return Source(with: "\(definitions),\nniu_src AS (\n\(lines(n.body))\n)\n", from: "niu_src AS src")
    }

    /// The first rows of `statement`.
    static func first(_ n: Int, of statement: String, dialect: SQLDialect) -> String {
        let s = source(statement, dialect: dialect)
        return dialect == .sqlserver ? "\(s.with)SELECT TOP \(n) * FROM \(s.from)"
                                     : "\(s.with)SELECT * FROM \(s.from) LIMIT \(n)"
    }

    /// A column's values as the groups are named: itself, or, for dates grouped, the start of its text
    /// (`2026`, `2026-03`, `2026-03-14`; a quarter as `2026-Q1`), which is how `SummaryDates.label` names them.
    static func group(_ name: String, dated: Bool, dates: SummaryDates, dialect d: SQLDialect) -> String {
        let col = d.quoteIdent(name)
        guard dated, dates != .exact else { return col }
        let text: String
        switch d {
        case .postgres, .sqlite: text = "CAST(\(col) AS TEXT)"
        case .mysql: text = "CAST(\(col) AS CHAR)"
        // Style 121: yyyy-mm-dd hh:mi:ss.mmm, whatever the session's language.
        case .sqlserver: text = "CONVERT(VARCHAR(23), \(col), 121)"
        case .bigquery: text = "CAST(\(col) AS STRING)"
        }
        func start(_ from: Int, _ n: Int) -> String { (d == .sqlserver ? "SUBSTRING" : "SUBSTR") + "(\(text), \(from), \(n))" }
        switch dates {
        case .year: return start(1, 4)
        case .month: return start(1, 7)
        case .day: return start(1, 10)
        case .exact: return col
        case .quarter:
            let m = start(6, 2)
            let q = "CASE WHEN \(m) IN ('01', '02', '03') THEN '1' WHEN \(m) IN ('04', '05', '06') THEN '2' WHEN \(m) IN ('07', '08', '09') THEN '3' ELSE '4' END"
            switch d {
            case .postgres, .sqlite: return "\(start(1, 4)) || '-Q' || \(q)"
            // `+`, not CONCAT: a date that is NULL stays NULL.
            case .sqlserver: return "\(start(1, 4)) + '-Q' + \(q)"
            case .mysql, .bigquery: return "CONCAT(\(start(1, 4)), '-Q', \(q))"
            }
        }
    }

    /// A column to add up: on SQL Server as a decimal, where an integer's sum overflows as an integer and its average
    /// is cut to one.
    private static func number(_ col: String, _ d: SQLDialect) -> String {
        d == .sqlserver ? "CAST(\(col) AS DECIMAL(38, 6))" : col
    }

    /// What one value asks of the server: the aggregates its tally is read from (`tally`).
    private static func aggregates(_ v: SummaryValue, _ d: SQLDialect) -> [String] {
        guard let name = v.column else { return ["COUNT(*)"] }
        let col = d.quoteIdent(name)
        switch v.function {
        case .count: return ["COUNT(\(col))"]
        case .distinct: return ["COUNT(DISTINCT \(col))"]
        case .sum, .average: return ["SUM(\(number(col, d)))", "COUNT(\(col))"]
        case .min: return ["MIN(\(col))"]
        case .max: return ["MAX(\(col))"]
        }
    }

    /// The groups of `statement`'s rows by the columns `by` (in that order), each with every value's aggregates.
    static func level(statement: String, spec: SummarySpec, dated: Set<String>, by: [String], dialect d: SQLDialect) -> String {
        let groups = by.map { group($0, dated: dated.contains($0), dates: spec.dates, dialect: d) }
        let list = groups.enumerated().map { "\($0.element) AS g\($0.offset)" }
            + spec.values.enumerated().flatMap { i, v in aggregates(v, d).enumerated().map { "\($0.element) AS v\(i)_\($0.offset)" } }
        let s = source(statement, dialect: d)
        return "\(s.with)SELECT \(list.joined(separator: ", ")) FROM \(s.from)"
            + (groups.isEmpty ? "" : " GROUP BY " + groups.joined(separator: ", "))
    }

    /// The summary as a statement to read and change: one row per group down and across, the values named.
    static func readable(statement: String?, spec: SummarySpec, dated: Set<String>, dialect d: SQLDialect) -> String? {
        guard let s = bare(statement), !spec.rows.isEmpty else { return nil }
        let by = spec.rows + spec.columns
        let groups = by.map { group($0, dated: dated.contains($0), dates: spec.dates, dialect: d) }
        var used = Set<String>()
        func alias(_ n: String) -> String {
            var n = n, k = 2
            let base = n
            while !used.insert(n.lowercased()).inserted { n = "\(base)_\(k)"; k += 1 }
            return d.quoteIdent(n)
        }
        var list: [String] = []
        for (g, name) in zip(groups, by) { let a = alias(name); list.append(g == d.quoteIdent(name) ? g : "\(g) AS \(a)") }
        for v in spec.values {
            guard let name = v.column else { list.append("COUNT(*) AS \(alias("rows"))"); continue }
            let col = d.quoteIdent(name)
            switch v.function {
            case .count: list.append("COUNT(\(col)) AS \(alias("count_" + name))")
            case .distinct: list.append("COUNT(DISTINCT \(col)) AS \(alias("distinct_" + name))")
            case .sum: list.append("SUM(\(number(col, d))) AS \(alias("sum_" + name))")
            case .average: list.append("AVG(\(number(col, d))) AS \(alias("avg_" + name))")
            case .min: list.append("MIN(\(col)) AS \(alias("min_" + name))")
            case .max: list.append("MAX(\(col)) AS \(alias("max_" + name))")
            }
        }
        let src = source(s, dialect: d, indent: "  ")
        return src.with + "SELECT\n  " + list.joined(separator: ",\n  ") + "\nFROM \(src.from)\nGROUP BY\n  " + groups.joined(separator: ",\n  ")
            // By position: a grouped date is named as its column, and MySQL would order by that name's expression again.
            + "\nORDER BY\n  " + groups.indices.map { String($0 + 1) }.joined(separator: ", ") + ";"
    }

    /// One value's tally from a level's row, its aggregates starting at `at`; moves `at` past them.
    private static func tally(_ v: SummaryValue, _ row: [Cell], _ at: inout Int) -> Summary.Tally {
        func next() -> Decimal? {
            defer { at += 1 }
            return at < row.count ? row[at].flatMap(Summary.number) : nil
        }
        func whole(_ d: Decimal?) -> Int { d.map { NSDecimalNumber(decimal: $0).intValue } ?? 0 }
        var t = Summary.Tally()
        guard v.column != nil else { t.n = whole(next()); return t }
        switch v.function {
        case .count: t.n = whole(next())
        case .distinct: t.distinct = next() ?? 0
        case .sum, .average: t.sum = next() ?? 0; t.n = whole(next())
        case .min: t.lo = next()
        case .max: t.hi = next()
        }
        return t
    }

    /// The names a statement's columns can't be told apart by inside another statement: the ones there more than
    /// once, and "" for one without a name.
    static func unusable(_ names: [String]) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for n in names {
            let k = n.lowercased()
            if n.isEmpty || n == "?column?" { if !out.contains("") { out.append("") } }
            else if !seen.insert(k).inserted, !out.contains(where: { $0.lowercased() == k }) { out.append(n) }
        }
        return out
    }

    /// Whether totals can't be had by adding the groups up: a count of different values is asked for each of them.
    static func asksTotals(_ spec: SummarySpec) -> Bool { spec.values.contains { $0.column != nil && $0.function == .distinct } }

    /// The summary `spec` asks of `statement`'s rows, read with `query` (one statement in, its rows out): one
    /// GROUP BY, and three more (by row, by column, everything) when totals can't be added up.
    static func make(statement: String, spec: SummarySpec, dated: Set<String>, dialect d: SQLDialect,
                     query: (String) throws -> [[Cell]]) throws -> Summary {
        var out = Summary()
        guard !spec.rows.isEmpty, !spec.values.isEmpty else { return out }
        let down = spec.rows.count, across = spec.columns.count
        out.rowTitles = spec.rows
        out.valueTitles = spec.values.map { v in v.column.map { L(v.function.rawValue) + " · " + $0 } ?? L("Rows") }
        out.datesDown = dated.contains(spec.rows[0])
        out.rowDated = spec.rows.map { dated.contains($0) && spec.dates != .exact }

        func read(_ by: [String]) throws -> [(labels: [String], tallies: [Summary.Tally])] {
            try query(level(statement: statement, spec: spec, dated: dated, by: by, dialect: d)).map { row in
                var at = by.count
                return (by.indices.map { $0 < row.count ? (row[$0] ?? Summary.nullLabel) : Summary.nullLabel },
                        spec.values.map { tally($0, row, &at) })
            }
        }
        let empty = [Summary.Tally](repeating: Summary.Tally(), count: spec.values.count)
        var g = Summary.Groups()
        g.grand = empty
        var rowIndex: [[String]: Int] = [:], colIndex: [String: Int] = [:]
        if across == 0 { g.colLabels = [""]; g.colParts = [[]]; g.colTally = [empty] }
        let added = !asksTotals(spec)
        for cell in try read(spec.rows + spec.columns) {
            let key = Array(cell.labels.prefix(down))
            let ri: Int
            if let i = rowIndex[key] { ri = i } else {
                ri = g.rowLabels.count; rowIndex[key] = ri; g.rowLabels.append(key); g.cells.append([:]); g.rowTally.append(empty)
            }
            var ci = 0
            if across > 0 {
                let parts = Array(cell.labels.dropFirst(down)), k = parts.joined(separator: " · ")
                if let i = colIndex[k] { ci = i } else {
                    ci = g.colLabels.count; colIndex[k] = ci; g.colLabels.append(k); g.colParts.append(parts); g.colTally.append(empty)
                }
            }
            // Two groups the server tells apart and their labels do not (NULL and the text that reads the same): together.
            if var had = g.cells[ri][ci], had.count == cell.tallies.count {
                for v in had.indices { had[v].add(cell.tallies[v]) }
                g.cells[ri][ci] = had
            } else {
                g.cells[ri][ci] = cell.tallies
            }
            guard added else { continue }
            for v in cell.tallies.indices { g.rowTally[ri][v].add(cell.tallies[v]); g.colTally[ci][v].add(cell.tallies[v]); g.grand[v].add(cell.tallies[v]) }
        }
        if !added {
            if across == 0 {
                for i in g.rowLabels.indices { g.rowTally[i] = g.cells[i][0] ?? empty }
            } else {
                for r in try read(spec.rows) { if let i = rowIndex[r.labels] { g.rowTally[i] = r.tallies } }
                for c in try read(spec.columns) { if let i = colIndex[c.labels.joined(separator: " · ")] { g.colTally[i] = c.tallies } }
            }
            g.grand = try read([]).first?.tallies ?? empty
            if across == 0 { g.colTally = [g.grand] }
        }
        Summary.assemble(&out, spec: spec, down: down, hasAcross: across > 0, groups: g)
        return out
    }
}
