import Foundation

/// Whether the rows of a query tab's result can be edited from its Row panel, and through which table.
///
/// A result is editable when all its rows come from one table and it holds every column of that table's primary key:
/// each edit is then an UPDATE … WHERE key = …, staged like a table tab's (`TableTabModel` in query-result mode). Where
/// the rows come from is what the driver read with them (`ColumnInfo.source`: PostgreSQL's row description, MySQL /
/// MariaDB's column definitions, SQLite's column metadata). Drivers that say nothing (SQL Server, BigQuery) fall back to
/// reading the statement, conservatively (`SelectParse`): one SELECT from one table, without JOIN, GROUP BY, DISTINCT,
/// UNION or aggregates. Anything else stays read-only, with the reason.
enum QueryResultSource {
    enum Outcome: Sendable {
        /// `sources`: for each result column, the table column it is (nil: not editable). `note`: the columns that
        /// are not editable, said in the panel.
        case editable(table: TableRef, columns: [ColumnDef], sources: [String?], note: String?)
        case readOnly(String)
    }

    static var checking: String { L("Checking whether these rows can be edited…") }
    static var unclear: String {
        L("Read-only: it is not clear which table these rows come from. A SELECT from one table, without JOIN, GROUP BY, DISTINCT, UNION or aggregates, can be edited.")
    }

    /// What the rows of `rs` allow. Runs on the session queue (it may read the catalog). `statement`: the text of the
    /// statement that gave `rs`, when known; `database`: the tab's database (BigQuery: dataset).
    static func resolve(_ d: SQLDriver, kind: DBKind, result rs: ResultSet, statement: String?, database: String) -> Outcome {
        let cols = rs.columns
        guard !cols.isEmpty else { return .readOnly(unclear) }
        let table: TableRef
        var origin: [String?] = []
        var parsed: SelectParse.Select?
        if cols.contains(where: { $0.source != nil }) {
            switch fromDriver(d, cols) {
            case .stop(let why): return .readOnly(why)
            case .found(let t, let o): table = t; origin = o
            }
        } else {
            guard let st = statement, let p = SelectParse.parse(st, dialect: d.dialect) else { return .readOnly(unclear) }
            var t = p.table
            if t.schema == nil {
                switch kind {
                case .sqlserver:
                    // The schema the server finds the name in (the login's default schema, else dbo).
                    let lit = d.dialect.literal(d.dialect.quoteIdent(t.name))
                    guard let s = ((try? d.query("SELECT OBJECT_SCHEMA_NAME(OBJECT_ID(\(lit)))"))?.rows.first?.first ?? nil), !s.isEmpty else {
                        return .readOnly(unclear)
                    }
                    t.schema = s
                case .bigquery:
                    if !database.isEmpty { t.schema = database }
                default: break
                }
            }
            table = t
            parsed = p
        }
        let name = label(table)
        let defs = (try? d.columns(of: table)) ?? []
        guard !defs.isEmpty else { return .readOnly(String(format: L("Read-only: the columns of %@ could not be read."), name)) }
        if let p = parsed {
            guard let o = p.origin(of: cols.map(\.name), tableColumns: defs.map(\.name)) else { return .readOnly(unclear) }
            origin = o
        }
        let pk = defs.filter(\.isPrimaryKey).map(\.name)
        guard !pk.isEmpty else { return .readOnly(String(format: L("Read-only: %@ has no primary key."), name)) }
        // Each table column once: a second result column with the same source is shown but not edited (one UPDATE
        // can't set a column twice).
        let known = Set(defs.map(\.name))
        var sources: [String?] = []
        var seen = Set<String>()
        for o in origin {
            if let c = o, known.contains(c), !seen.contains(c) { sources.append(c); seen.insert(c) } else { sources.append(nil) }
        }
        guard sources.count == cols.count else { return .readOnly(unclear) }
        let missing = pk.filter { !seen.contains($0) }
        guard missing.isEmpty else {
            return .readOnly(String(format: L("Read-only: the result does not include the primary key of %@ (%@)."), name, missing.joined(separator: ", ")))
        }
        // A row met twice (a JOIN that repeats it) would get two edits that each think they are the only one.
        let keyIndexes = pk.compactMap { k in sources.firstIndex(of: k) }
        var keys = Set<[Cell]>()
        for r in rs.rows {
            guard keys.insert(keyIndexes.map { $0 < r.count ? r[$0] : nil }).inserted else {
                return .readOnly(String(format: L("Read-only: the same row of %@ appears more than once in the result."), name))
            }
        }
        let fixed = cols.indices.filter { sources[$0] == nil }.map { cols[$0].name.isEmpty ? "?" : cols[$0].name }
        let note = fixed.isEmpty ? nil : String(format: L("Only the columns of %@ can be edited; these are not: %@."), name, fixed.joined(separator: ", "))
        return .editable(table: table, columns: defs, sources: sources, note: note)
    }

    static func label(_ t: TableRef) -> String { t.schema.map { "\($0).\(t.name)" } ?? t.name }

    private enum Step { case found(TableRef, [String?]), stop(String) }

    /// The table, and each result column's table column, as the driver described the result.
    private static func fromDriver(_ d: SQLDriver, _ cols: [ColumnInfo]) -> Step {
        var oids = Set<UInt32>()
        var tables = Set<TableRef>()
        for c in cols {
            switch c.source {
            case .postgres(let t, _)?: oids.insert(t)
            case .table(let s, let t, _)?: tables.insert(TableRef(schema: s, name: t))
            default: break
            }
        }
        guard oids.count + tables.count <= 1 else { return .stop(L("Read-only: the rows come from more than one table.")) }
        if let oid = oids.first {
            // The OID's schema, name and column names (system columns, attnum < 0, are never editable).
            let sql = """
                SELECT n.nspname, c.relname, a.attnum::text, a.attname
                FROM pg_catalog.pg_class c JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid
                WHERE c.oid = \(oid) AND a.attnum > 0 AND NOT a.attisdropped
                """
            guard let rows = (try? d.query(sql))?.rows, let first = rows.first, first.count == 4,
                  let schema = first[0], let name = first[1] else { return .stop(unclear) }
            var byNumber: [Int16: String] = [:]
            for r in rows { if let n = r[2].flatMap({ Int16($0) }), let a = r[3] { byNumber[n] = a } }
            let origin = cols.map { c -> String? in
                if case .postgres(oid, let n)? = c.source { return byNumber[n] }
                return nil
            }
            return .found(TableRef(schema: schema, name: name), origin)
        }
        if let t = tables.first {
            // SQLite reads a table's columns in the main database only.
            if d.dialect == .sqlite, let s = t.schema {
                return .stop(String(format: L("Read-only: %@ is in an attached database."), s + "." + t.name))
            }
            let origin = cols.map { c -> String? in
                if case .table(_, _, let col)? = c.source { return col }
                return nil
            }
            return .found(t, origin)
        }
        return .stop(L("Read-only: no column of the result comes straight from a table."))
    }
}

/// A conservative reading of `SELECT … FROM one_table …`, for drivers that do not say where result columns come from.
/// Anything it is not sure about gives nil (the rows stay read-only).
enum SelectParse {
    enum Item: Equatable {
        case star
        /// A table column, and the name the result gives it (its alias, else itself).
        case column(String, out: String)
        case computed
    }

    struct Select: Equatable {
        var table: TableRef
        var items: [Item]

        /// The table column of each result column (`names`, in order), with `*` expanded to `tableColumns`; nil when
        /// the count or a name does not match what the statement says (the statement is not what ran, or is read wrong).
        func origin(of names: [String], tableColumns: [String]) -> [String?]? {
            func find(_ c: String) -> String? {
                tableColumns.first { $0 == c } ?? tableColumns.first { $0.caseInsensitiveCompare(c) == .orderedSame }
            }
            var out: [(source: String?, name: String?)] = []
            for it in items {
                switch it {
                case .star: out += tableColumns.map { ($0, $0) }
                case .column(let c, let o):
                    guard let real = find(c) else { return nil }
                    out.append((real, o))
                case .computed: out.append((nil, nil))
                }
            }
            guard out.count == names.count else { return nil }
            for (o, n) in zip(out, names) {
                if let e = o.name, e.caseInsensitiveCompare(n) != .orderedSame { return nil }
            }
            return out.map(\.source)
        }
    }

    struct Token: Equatable {
        enum Kind { case word, ident, string, number, symbol }
        var kind: Kind
        var text: String
        func isWord(_ w: String) -> Bool { kind == .word && text.caseInsensitiveCompare(w) == .orderedSame }
        func isSymbol(_ s: String) -> Bool { kind == .symbol && text == s }
        var isName: Bool { kind == .ident || (kind == .word && !SelectParse.reserved.contains(text.uppercased())) }
    }

    /// Words that end the FROM clause or are never a column's or an alias's bare name.
    static let reserved: Set<String> = [
        "SELECT", "FROM", "WHERE", "ORDER", "LIMIT", "OFFSET", "FETCH", "OPTION", "GROUP", "HAVING", "JOIN", "INNER",
        "LEFT", "RIGHT", "FULL", "CROSS", "OUTER", "NATURAL", "UNION", "EXCEPT", "INTERSECT", "MINUS", "WITH", "FOR",
        "WINDOW", "TABLESAMPLE", "PIVOT", "UNPIVOT", "QUALIFY", "APPLY", "INTO", "AS", "ON", "USING", "DISTINCT", "TOP",
        "ALL", "LATERAL", "CONNECT", "START", "NULL", "TRUE", "FALSE", "CASE", "NOT", "EXISTS",
    ]
    /// Words that, anywhere at the statement's top level, mean the rows are not one table's rows as they are.
    static let forbidden: Set<String> = [
        "JOIN", "UNION", "EXCEPT", "INTERSECT", "MINUS", "GROUP", "HAVING", "INTO", "WINDOW", "PIVOT", "UNPIVOT",
        "APPLY", "FOR", "QUALIFY", "CONNECT", "LATERAL", "DISTINCT", "WITH",
    ]
    static let aggregates: Set<String> = [
        "COUNT", "COUNT_BIG", "SUM", "AVG", "MIN", "MAX", "STRING_AGG", "ARRAY_AGG", "GROUP_CONCAT", "LISTAGG", "STDEV",
        "STDEVP", "VAR", "VARP", "STDDEV", "VARIANCE", "BIT_AND", "BIT_OR", "BOOL_AND", "BOOL_OR", "ANY_VALUE",
        "APPROX_COUNT_DISTINCT", "CHECKSUM_AGG", "GROUPING", "JSON_AGG", "JSON_ARRAYAGG", "JSON_OBJECTAGG",
    ]

    static func parse(_ sql: String, dialect: SQLDialect) -> Select? {
        var t = tokens(sql, dialect: dialect)
        while t.last?.isSymbol(";") == true { t.removeLast() }
        guard !t.isEmpty, !t.contains(where: { $0.isSymbol(";") }) else { return nil }
        // Top-level words only: what is inside parentheses (a subquery in WHERE) does not change the rows' table.
        var depth = 0
        for (i, tok) in t.enumerated() {
            if tok.isSymbol("(") { depth += 1 } else if tok.isSymbol(")") { depth -= 1 }
            guard depth == 0, tok.kind == .word else { continue }
            let up = tok.text.uppercased()
            if forbidden.contains(up) { return nil }
            if aggregates.contains(up), i + 1 < t.count, t[i + 1].isSymbol("(") { return nil }
        }
        guard depth == 0, t[0].isWord("SELECT") else { return nil }
        var i = 1
        if i < t.count, t[i].isWord("ALL") { i += 1 }
        if dialect == .sqlserver, i < t.count, t[i].isWord("TOP") {
            i += 1
            if i < t.count, t[i].isSymbol("(") {
                var d = 0
                while i < t.count {
                    if t[i].isSymbol("(") { d += 1 }
                    if t[i].isSymbol(")") { d -= 1; if d == 0 { i += 1; break } }
                    i += 1
                }
            } else if i < t.count, t[i].kind == .number { i += 1 } else { return nil }
            if i < t.count, t[i].isWord("PERCENT") { i += 1 }
        }
        // The select list, split on top-level commas, up to FROM.
        var items: [[Token]] = [[]]
        depth = 0
        while i < t.count, !(depth == 0 && t[i].isWord("FROM")) {
            let tok = t[i]
            if tok.isSymbol("(") { depth += 1 }
            if tok.isSymbol(")") { depth -= 1 }
            if depth == 0 && tok.isSymbol(",") { items.append([]) } else { items[items.count - 1].append(tok) }
            i += 1
        }
        guard i < t.count, !items.contains(where: \.isEmpty) else { return nil }
        i += 1
        // FROM name [.name] [[AS] alias]
        var parts: [String] = []
        while i < t.count, t[i].isName {
            parts.append(t[i].text)
            i += 1
            guard i < t.count, t[i].isSymbol(".") else { break }
            i += 1
        }
        // BigQuery: `dataset.table` in one pair of backticks.
        if dialect == .bigquery { parts = parts.flatMap { $0.split(separator: ".").map(String.init) } }
        guard parts.count == 1 || parts.count == 2 else { return nil }
        let table = TableRef(schema: parts.count == 2 ? parts[0] : nil, name: parts[parts.count - 1])
        var alias: String?
        if i < t.count, t[i].isWord("AS") {
            i += 1
            guard i < t.count, t[i].isName else { return nil }
            alias = t[i].text; i += 1
        } else if i < t.count, t[i].isName {
            alias = t[i].text; i += 1
        }
        // What may follow: nothing, or a filter, an order, paging.
        if i < t.count {
            guard t[i].kind == .word, ["WHERE", "ORDER", "LIMIT", "OFFSET", "FETCH", "OPTION"].contains(t[i].text.uppercased()) else { return nil }
        }
        let qualifiers = Set([alias, table.name].compactMap { $0?.lowercased() })
        var out: [Item] = []
        for it in items {
            guard let item = item(it, qualifiers: qualifiers, schema: table.schema?.lowercased()) else { return nil }
            out.append(item)
        }
        return Select(table: table, items: out)
    }

    /// One item of the select list; nil when it names another table.
    private static func item(_ t: [Token], qualifiers: Set<String>, schema: String?) -> Item? {
        // The reference itself: [schema.]table.column, qualifier.column, column, or the same with `*`.
        var names: [Token] = []
        var i = 0
        while i < t.count {
            let tok = t[i]
            guard tok.isName || tok.isSymbol("*") else { break }
            names.append(tok)
            i += 1
            if tok.isSymbol("*") { break }
            guard i < t.count, t[i].isSymbol(".") else { break }
            i += 1
        }
        let rest = Array(t[i...])
        // Anything else (a call, an operator, a literal, a cast) after a name: an expression.
        guard !names.isEmpty, names.count <= 3 else { return .computed }
        if let next = rest.first, next.kind == .symbol { return .computed }
        // The qualifier must be the FROM table (by alias or name, and its schema when given).
        if names.count >= 2 {
            guard qualifiers.contains(names[names.count - 2].text.lowercased()) else { return nil }
            if names.count == 3, names[0].text.lowercased() != schema { return nil }
        }
        let last = names[names.count - 1]
        if last.isSymbol("*") { return rest.isEmpty ? .star : .computed }
        // What may follow the column: nothing, `AS alias` or `alias`.
        if rest.isEmpty { return .column(last.text, out: last.text) }
        if rest.count == 2, rest[0].isWord("AS"), rest[1].kind != .symbol, rest[1].kind != .number {
            return .column(last.text, out: rest[1].text)
        }
        if rest.count == 1, rest[0].isName { return .column(last.text, out: rest[0].text) }
        return .computed
    }

    /// The completion's tokens (`SQLCompletion.tokenize`, which knows each dialect's quotes), comments dropped and
    /// quoted names unquoted.
    static func tokens(_ sql: String, dialect: SQLDialect) -> [Token] {
        let u = Array(sql.utf16)
        func text(_ a: Int, _ b: Int) -> String { String(decoding: u[a..<min(b, u.count)], as: UTF16.self) }
        var out: [Token] = []
        for tok in SQLCompletion.tokenize(u, dialect: dialect) {
            switch tok.k {
            case .comment: continue
            case .word: out.append(Token(kind: .word, text: text(tok.start, tok.end)))
            case .number: out.append(Token(kind: .number, text: text(tok.start, tok.end)))
            case .punct: out.append(Token(kind: .symbol, text: text(tok.start, tok.end)))
            case .string: out.append(Token(kind: .string, text: text(tok.start, tok.end)))
            case .quoted:
                // An unclosed name is not one to act on.
                guard tok.closed, tok.end - tok.start >= 2 else { out.append(Token(kind: .symbol, text: "?")); continue }
                let close = u[tok.end - 1]
                let inner = text(tok.start + 1, tok.end - 1)
                let c = String(decoding: [close], as: UTF16.self)
                out.append(Token(kind: .ident, text: inner.replacingOccurrences(of: c + c, with: c)))
            }
        }
        return out
    }
}
