import Foundation

/// Keeps a query tab's statement what its grid shows: a click on a column title writes that column into the statement's
/// ORDER BY (the query then runs again), a column title dragged elsewhere moves its item in the select list (a lone
/// `*` is written out as the result's column names). Only the parts it changes are rewritten; the rest of the text
/// (comments, case, layout) stays character for character. What it is not sure about is refused, with the reason.
enum QueryRewrite {
    enum Outcome: Equatable { case rewritten(String), refused(String) }

    static var notSelect: String { L("The query was not changed: it is not a single SELECT.") }
    static var mismatch: String { L("The query was not changed: its column list does not match the result's columns.") }

    private struct Tok {
        var kind: SQLCompletion.Token.K
        var start: Int
        var end: Int
        /// Words upper-cased; other tokens as written.
        var text: String
        /// Parentheses around it ("(" and ")" count at the outer level).
        var depth: Int
        var closed: Bool
        func isWord(_ w: String) -> Bool { kind == .word && text == w }
        func isPunct(_ p: String) -> Bool { kind == .punct && text == p }
    }

    private static func tokens(_ u: [UInt16], _ d: SQLDialect) -> [Tok] {
        var out: [Tok] = []
        var depth = 0
        for t in SQLCompletion.tokenize(u, dialect: d) where t.k != .comment {
            let end = min(t.end, u.count)
            let raw = String(decoding: u[t.start..<end], as: UTF16.self)
            if t.k == .punct && raw == ")" { depth -= 1 }
            out.append(Tok(kind: t.k, start: t.start, end: end, text: t.k == .word ? raw.uppercased() : raw, depth: depth, closed: t.closed))
            if t.k == .punct && raw == "(" { depth += 1 }
        }
        while out.last?.isPunct(";") == true { out.removeLast() }
        return out
    }

    /// The statement's own SELECT (after a WITH's definitions); nil when the statement is not a query.
    private static func mainSelect(_ t: [Tok]) -> Int? {
        guard let first = t.first, t.allSatisfy(\.closed), !t.contains(where: { $0.isPunct(";") }) else { return nil }
        if first.isWord("SELECT") { return 0 }
        guard first.isWord("WITH") else { return nil }
        for (i, x) in t.enumerated() where i > 0 && x.depth == 0 && x.kind == .word {
            if x.text == "SELECT" { return i }
            if ["INSERT", "UPDATE", "DELETE", "MERGE"].contains(x.text) { return nil }
        }
        return nil
    }

    /// BigQuery's `* EXCEPT (…)` is not the set operator.
    private static func isSetOperator(_ t: [Tok], _ i: Int) -> Bool {
        guard t[i].depth == 0, t[i].kind == .word else { return false }
        if ["UNION", "INTERSECT", "MINUS"].contains(t[i].text) { return true }
        return t[i].text == "EXCEPT" && !(i > 0 && t[i - 1].isPunct("*"))
    }

    private static func closing(_ t: [Tok], _ open: Int) -> Int? {
        t.indices.first { $0 > open && t[$0].isPunct(")") && t[$0].depth == t[open].depth }
    }

    private static func splice(_ u: [UInt16], _ from: Int, _ to: Int, _ text: String) -> String {
        String(decoding: Array(u[..<from]) + Array(text.utf16) + Array(u[to...]), as: UTF16.self)
    }

    /// A statement as SQL Server takes it inside another: its WITH definitions apart (they go before the statement
    /// that reads it, never inside one), and its own ORDER BY made legal there with OFFSET 0 ROWS (unless a TOP
    /// already makes it so). Other engines, and what is not understood: the statement as it is.
    static func nested(_ sql: String, dialect d: SQLDialect) -> (definitions: String?, body: String) {
        guard d == .sqlserver else { return (nil, sql) }
        let u = Array(sql.utf16)
        let t = tokens(u, d)
        guard let s = mainSelect(t), let last = t.last else { return (nil, sql) }
        let definitions = s > 0 ? String(decoding: u[t[0].start..<t[s - 1].end], as: UTF16.self) : nil
        var body = String(decoding: u[t[s].start..<last.end], as: UTF16.self)
        var order: Int?
        for k in t.indices where k > s && k + 1 < t.count && t[k].depth == 0 && t[k].isWord("ORDER") && t[k + 1].isWord("BY") { order = k }
        if let o = order {
            let paged = t.indices.contains { $0 > o && t[$0].depth == 0 && (t[$0].isWord("OFFSET") || t[$0].isWord("FOR") || t[$0].isWord("OPTION")) }
            let sets = t.indices.contains { $0 > s && isSetOperator(t, $0) }
            let top = !sets && t.indices.contains { $0 > s && $0 <= s + 2 && t[$0].isWord("TOP") }
            if !paged && !top { body += " OFFSET 0 ROWS" }
        }
        return (definitions, body)
    }

    private static let unsafeNames: Set<String> = [
        "ORDER", "BY", "ASC", "DESC", "KEY", "USER", "DEFAULT", "TABLE", "INDEX", "CHECK", "PRIMARY", "UNIQUE", "AND", "OR",
        "IN", "IS", "LIKE", "BETWEEN", "WHEN", "THEN", "ELSE", "END", "VALUES", "SET", "UPDATE", "DELETE", "INSERT", "GRANT",
        "COLUMN", "RANGE", "ROWS", "PARTITION", "OVER", "CURRENT_DATE", "CURRENT_TIME", "CURRENT_TIMESTAMP", "CURRENT_USER",
    ]

    /// A result column's name as the statement may write it: bare when it is a plain name the engine reads as written
    /// (PostgreSQL: lower case), quoted otherwise.
    static func ident(_ name: String, _ d: SQLDialect) -> String {
        let pattern = d == .postgres ? "^[a-z_][a-z0-9_]*$" : "^[A-Za-z_][A-Za-z0-9_]*$"
        let up = name.uppercased()
        let plain = name.range(of: pattern, options: .regularExpression) != nil
            && !SelectParse.reserved.contains(up) && !unsafeNames.contains(up)
        return plain ? name : d.quoteIdent(name)
    }

    /// The statement sorted by result column `i` (of `names`): its top-level ORDER BY replaced, or one added before
    /// LIMIT / OFFSET / FETCH / FOR / OPTION / LOCK or at the end. The column is named by its result name; one without
    /// a usable name by its position when `ordinal` (the statement lists the columns in the result's order) and the
    /// engine takes one.
    static func orderBy(_ sql: String, column i: Int, names: [String], ascending: Bool, ordinal: Bool, dialect d: SQLDialect) -> Outcome {
        let u = Array(sql.utf16)
        let t = tokens(u, d)
        guard let s = mainSelect(t) else { return .refused(notSelect) }
        guard names.indices.contains(i) else { return .refused(mismatch) }
        let name = names[i]
        let expr: String
        if !name.isEmpty, name != "?column?", names.filter({ $0 == name }).count == 1 { expr = ident(name, d) }
        else if ordinal && d != .bigquery { expr = String(i + 1) }
        else { return .refused(L("The query was not changed: give this column a name (AS) to sort by it.")) }
        let clause = "ORDER BY \(expr) \(ascending ? "ASC" : "DESC")"
        var order: Int?
        for k in t.indices where k > s && k + 1 < t.count && t[k].depth == 0 && t[k].isWord("ORDER") && t[k + 1].isWord("BY") { order = k }
        // Without an ORDER BY, the clauses after it are looked for after FROM (a column may be called `offset`).
        let from = order ?? t.indices.first { $0 > s && t[$0].depth == 0 && t[$0].isWord("FROM") } ?? s
        let enders: Set<String> = ["LIMIT", "OFFSET", "FETCH", "FOR", "OPTION", "LOCK"]
        let end = t.indices.first { $0 > from && t[$0].depth == 0 && t[$0].kind == .word && enders.contains(t[$0].text) }
        if let o = order {
            let stop = end.map { t[$0 - 1].end } ?? t[t.count - 1].end
            return .rewritten(splice(u, t[o].start, stop, clause))
        }
        if let e = end { return .rewritten(splice(u, t[e].start, t[e].start, clause + " ")) }
        let last = t[t.count - 1].end
        return .rewritten(splice(u, last, last, (sql.contains("\n") ? "\n" : " ") + clause))
    }

    /// The statement with its select list in the order `wanted` (result column names), the items being in the order
    /// `current` now. A lone `*` (or `t.*`) becomes the names, written out.
    static func reorder(_ sql: String, from current: [String], to wanted: [String], dialect d: SQLDialect) -> Outcome {
        let u = Array(sql.utf16)
        let t = tokens(u, d)
        guard let s = mainSelect(t) else { return .refused(notSelect) }
        guard !t.indices.contains(where: { $0 > s && isSetOperator(t, $0) }) else {
            return .refused(L("The query was not changed: the columns of a query with UNION, INTERSECT or EXCEPT are not moved."))
        }
        guard Set(current).count == current.count, current.sorted() == wanted.sorted() else { return .refused(mismatch) }
        // What may come between SELECT and its list.
        let mysqlWords: Set<String> = ["HIGH_PRIORITY", "STRAIGHT_JOIN", "SQL_SMALL_RESULT", "SQL_BIG_RESULT", "SQL_BUFFER_RESULT",
                                       "SQL_NO_CACHE", "SQL_CACHE", "SQL_CALC_FOUND_ROWS"]
        var i = s + 1
        while i < t.count {
            if t[i].isWord("ALL") || (t[i].kind == .word && mysqlWords.contains(t[i].text)) { i += 1; continue }
            if t[i].isWord("DISTINCT") {
                i += 1
                if i + 1 < t.count, t[i].isWord("ON"), t[i + 1].isPunct("(") {
                    guard let c = closing(t, i + 1) else { return .refused(mismatch) }
                    i = c + 1
                }
                continue
            }
            if t[i].isWord("TOP") {
                i += 1
                if i < t.count, t[i].isPunct("(") {
                    guard let c = closing(t, i) else { return .refused(mismatch) }
                    i = c + 1
                } else if i < t.count, t[i].kind == .number { i += 1 } else { return .refused(mismatch) }
                if i < t.count, t[i].isWord("PERCENT") { i += 1 }
                if i + 1 < t.count, t[i].isWord("WITH"), t[i + 1].isWord("TIES") { i += 2 }
                continue
            }
            if t[i].isWord("AS") { return .refused(mismatch) }   // BigQuery SELECT AS STRUCT / VALUE
            break
        }
        let stops: Set<String> = ["FROM", "INTO", "WHERE", "GROUP", "HAVING", "WINDOW", "QUALIFY", "ORDER", "LIMIT", "OFFSET",
                                  "FETCH", "FOR", "OPTION", "UNION", "INTERSECT", "MINUS", "LOCK"]
        let e = t.indices.first { k in
            k >= i && t[k].depth == 0 && t[k].kind == .word && (stops.contains(t[k].text) || isSetOperator(t, k))
        } ?? t.count
        guard e > i else { return .refused(mismatch) }
        // The items, as token ranges (first...last), split on top-level commas.
        var items: [(a: Int, b: Int)] = []
        var a = i
        for k in i..<e where t[k].depth == 0 && t[k].isPunct(",") {
            guard k > a else { return .refused(mismatch) }
            items.append((a, k - 1)); a = k + 1
        }
        guard a < e else { return .refused(mismatch) }
        items.append((a, e - 1))
        func text(_ from: Int, _ to: Int) -> String { String(decoding: u[from..<to], as: UTF16.self) }
        // `*`, `t.*`, `s.t.*`: what comes before the star ("", "t.", "s.t.").
        func star(_ r: (a: Int, b: Int)) -> String? {
            guard t[r.b].isPunct("*") else { return nil }
            if r.a == r.b { return "" }
            let n = r.b - r.a
            guard n == 2 || n == 4 else { return nil }
            for k in r.a..<r.b {
                let dot = (k - r.a) % 2 == 1
                if dot ? !t[k].isPunct(".") : !(t[k].kind == .word || t[k].kind == .quoted) { return nil }
            }
            return text(t[r.a].start, t[r.b].start)
        }
        if items.count == 1, let q = star(items[0]) {
            guard wanted.allSatisfy({ !$0.isEmpty && $0 != "?column?" }) else { return .refused(mismatch) }
            let list = wanted.map { q + ident($0, d) }.joined(separator: ", ")
            return .rewritten(splice(u, t[items[0].a].start, t[items[0].b].end, list))
        }
        guard !items.contains(where: { star($0) != nil }) else {
            return .refused(L("The query was not changed: its column list has * among other columns."))
        }
        guard items.count == current.count else { return .refused(mismatch) }
        let texts = items.map { text(t[$0.a].start, t[$0.b].end) }
        let order = wanted.compactMap { current.firstIndex(of: $0) }
        guard order.count == items.count else { return .refused(mismatch) }
        // Each item into the slot of the one it replaces; what is between items (commas, line breaks, comments) stays.
        var out = Array(u[..<t[items[0].a].start])
        for k in items.indices {
            out += Array(texts[order[k]].utf16)
            if k + 1 < items.count { out += Array(u[t[items[k].b].end..<t[items[k + 1].a].start]) }
        }
        out += Array(u[t[items[items.count - 1].b].end...])
        return .rewritten(String(decoding: out, as: UTF16.self))
    }
}
