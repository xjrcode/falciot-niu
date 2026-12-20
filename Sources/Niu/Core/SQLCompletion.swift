import Foundation

/// What the SQL editor offers while typing. Pure: the text, the cursor (UTF-16 offset), the schema catalog and the
/// dialect in; the suggestions, best first, and the range they replace out. Nothing is offered inside a string or a
/// comment.
///
/// Context rules: after `schema.` its tables; after `table.` or `alias.` (aliases come from FROM/JOIN/UPDATE/INTO of the
/// statement under the cursor) that table's columns; after FROM, JOIN, INTO, UPDATE, TABLE (and a comma in a FROM list)
/// tables first; elsewhere the columns of the tables the statement names first, then aliases, keywords, tables,
/// functions (once a letter is typed) and schemas. The statement's tables are those of the query the cursor is in
/// (its parenthesis block) and of the queries around it, not those of a query beside or inside it. A WITH query is a
/// table by its name, with the columns its SELECT list names (aliases, plain columns, `*` of its tables) or the
/// column list written after its name. The columns of tables the statement does not name are offered only
/// when it names none the catalog knows. Names match what was typed, case-insensitive, at their start, at the start
/// of one of their words (`customer_name`, `customerName`), anywhere inside, or (columns of the named tables only)
/// as letters in order; within a kind the closer match comes first. Keywords match at their start only. Identifiers
/// that need quoting are offered quoted for the dialect; keywords follow the case of what was typed.
enum SQLCompletion {
    enum Kind: Int, Sendable { case column, alias, table, view, schema, keyword, function, value }

    struct Suggestion: Equatable, Sendable {
        /// What is inserted (quoted when it must be).
        let text: String
        let kind: Kind
        /// The table a column belongs to, the schema of a table.
        var detail: String = ""
        /// What the list shows when it is not what is inserted (`today` for a date); empty: `text`.
        var label = ""
        /// The sign in place of the kind's letter (`≥`); empty: the letter.
        var badge = ""
        /// How far before the end of `text` the cursor is left (inside `{ $gte: | }`).
        var caretBack = 0

        var shown: String { label.isEmpty ? text : label }
    }

    struct Result: Equatable, Sendable {
        var range: NSRange
        var items: [Suggestion]
        /// What was typed of the word (without an opening quote).
        var prefix: String
        /// The word follows a dot (`alias.`, `schema.`).
        var qualified: Bool
        /// The list leads with a column's values (after `status = `, inside its quotes): shown without a word typed.
        var values = false
        /// A Business Central block: the list also opens right after `?`, `&`, `=` and `,` (`ODataCompletion`).
        var odata = false
    }

    static let maxItems = 80

    // MARK: tokens

    struct Token {
        enum K { case word, quoted, string, number, punct, comment }
        var k: K
        var start: Int
        var end: Int
        var closed = true
    }

    private static func isWordUnit(_ c: UInt16) -> Bool {
        (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 || c >= 0x80
    }

    private static func identOpeners(_ d: SQLDialect) -> [UInt16: UInt16] {
        switch d {
        case .postgres: return [34: 34]
        case .sqlite: return [34: 34, 96: 96, 91: 93]
        case .mysql, .bigquery: return [96: 96]
        case .sqlserver: return [91: 93, 34: 34]
        }
    }

    static func tokenize(_ u: [UInt16], dialect d: SQLDialect) -> [Token] {
        var out: [Token] = []
        let n = u.count
        let idents = identOpeners(d)
        let stringQuotes: Set<UInt16> = d == .mysql ? [39, 34] : [39]
        let backslash = d == .mysql || d == .bigquery
        var i = 0
        while i < n {
            let c = u[i]
            if c == 32 || c == 9 || c == 10 || c == 13 { i += 1; continue }
            if c == 45, i + 1 < n, u[i + 1] == 45 {
                let s = i
                while i < n && u[i] != 10 { i += 1 }
                out.append(Token(k: .comment, start: s, end: i)); continue
            }
            if c == 35 && d == .mysql {
                let s = i
                while i < n && u[i] != 10 { i += 1 }
                out.append(Token(k: .comment, start: s, end: i)); continue
            }
            if c == 47, i + 1 < n, u[i + 1] == 42 {
                let s = i
                i += 2
                var closed = false
                while i + 1 < n { if u[i] == 42 && u[i + 1] == 47 { closed = true; break }; i += 1 }
                i = closed ? i + 2 : n
                out.append(Token(k: .comment, start: s, end: i, closed: closed)); continue
            }
            if stringQuotes.contains(c) || idents[c] != nil {
                let close = idents[c] ?? c
                let isString = stringQuotes.contains(c) && idents[c] == nil || (c == 34 && d == .mysql)
                let s = i
                var j = i + 1
                var closed = false
                while j < n {
                    if backslash && isString && u[j] == 92 { j += 2; continue }
                    if u[j] == close {
                        if j + 1 < n && u[j + 1] == close { j += 2; continue }
                        closed = true; break
                    }
                    j += 1
                }
                i = closed ? j + 1 : n
                out.append(Token(k: isString ? .string : .quoted, start: s, end: i, closed: closed)); continue
            }
            if c == 36 && d == .postgres, i + 1 < n, !isWordUnit(i > 0 ? u[i - 1] : 32) {
                var j = i + 1
                while j < n && isWordUnit(u[j]) && u[j] != 36 { j += 1 }
                if j < n && u[j] == 36 {
                    let tag = Array(u[i...j])
                    var k = j + 1, found = -1
                    while k + tag.count <= n { if Array(u[k..<(k + tag.count)]) == tag { found = k; break }; k += 1 }
                    let s = i
                    i = found >= 0 ? found + tag.count : n
                    out.append(Token(k: .string, start: s, end: i, closed: found >= 0)); continue
                }
            }
            if c >= 48 && c <= 57 {
                let s = i
                while i < n && (isWordUnit(u[i]) || u[i] == 46) { i += 1 }
                out.append(Token(k: .number, start: s, end: i)); continue
            }
            if isWordUnit(c) {
                let s = i
                while i < n && isWordUnit(u[i]) { i += 1 }
                out.append(Token(k: .word, start: s, end: i)); continue
            }
            out.append(Token(k: .punct, start: i, end: i + 1))
            i += 1
        }
        return out
    }

    // MARK: suggest

    /// What completes at `cursor`. After a comparison with an enum or boolean column (`status = `, `status <> `,
    /// `status IN (`, `status NOT IN ('a', `, also inside the quotes), the column's values come first (an enum's
    /// labels as quoted literals; TRUE / FALSE, or 1 / 0 on SQL Server), then what completes there otherwise; inside
    /// the quotes, only the labels. A date column offers `today`, `yesterday`, `tomorrow` and `now` (`DateWord`), also
    /// after `<`, `>`, `<=`, `>=` and BETWEEN, and writes the date as a literal.
    static func suggest(text: String, cursor rawCursor: Int, catalog: SchemaCatalog, dialect d: SQLDialect,
                        now: Date = Date(), calendar: Calendar = .current) -> Result? {
        let u = Array(text.utf16)
        let cursor = min(max(0, rawCursor), u.count)
        let all = tokenize(u, dialect: d)
        var stmtStart = 0, stmtEnd = all.count
        for (i, t) in all.enumerated() where t.k == .punct && u[t.start] == 59 {
            if t.end <= cursor { stmtStart = i + 1 } else { stmtEnd = i; break }
        }
        let toks = Array(all[stmtStart..<stmtEnd])
        let values = valueSuggestions(u, toks, cursor: cursor, catalog: catalog, dialect: d, now: now, calendar: calendar)
        if let v = values, v.inString { return v.items.isEmpty ? nil : v.result }
        let plain = suggestPlain(u, toks, cursor: cursor, catalog: catalog, dialect: d)
        guard let v = values, !v.items.isEmpty else { return plain }
        // The values replace what the plain list replaces (the word being typed), or are inserted at the cursor.
        var r = plain ?? v.result
        r.values = true
        let texts = Set(v.items.map(\.text))
        r.items = Array((v.items + r.items.filter { !texts.contains($0.text) }).prefix(maxItems))
        return r
    }

    /// Values of the column compared just before the cursor; `inString`: the cursor is inside a string literal.
    private static func valueSuggestions(_ u: [UInt16], _ toks: [Token], cursor: Int, catalog: SchemaCatalog, dialect d: SQLDialect,
                                 now: Date = Date(), calendar: Calendar = .current)
        -> (result: Result, items: [Suggestion], inString: Bool)? {
        guard !catalog.values.isEmpty else { return nil }
        func str(_ t: Token) -> String { String(decoding: u[t.start..<t.end], as: UTF16.self) }
        func name(_ t: Token) -> String {
            guard t.k == .quoted else { return str(t) }
            let inner = u[(t.start + 1)..<(t.closed ? t.end - 1 : t.end)]
            return String(decoding: inner, as: UTF16.self)
        }
        // Where the value starts: a string the cursor is in, a word being typed, or nothing yet.
        var anchor = toks.firstIndex { $0.start >= cursor } ?? toks.count
        var typed = ""
        var range = NSRange(location: cursor, length: 0)
        var inString = false
        if let i = toks.firstIndex(where: { $0.k == .string && $0.start < cursor && (cursor < $0.end || (!$0.closed && cursor <= $0.end)) }) {
            guard u[toks[i].start] == 39 else { return nil }   // not a '…' literal (dollar quoting)
            inString = true
            anchor = i
            typed = String(decoding: u[(toks[i].start + 1)..<cursor], as: UTF16.self)
            range = NSRange(location: toks[i].start, length: (toks[i].closed ? toks[i].end : cursor) - toks[i].start)
        } else if let i = toks.lastIndex(where: { $0.end == cursor && $0.k == .word }), toks[i].start < cursor {
            anchor = i
            typed = str(toks[i])
            range = NSRange(location: toks[i].start, length: cursor - toks[i].start)
        }
        // Back over an IN list's earlier values: `'a', 'b', `.
        var k = anchor - 1
        func punct(_ i: Int) -> String? { i >= 0 && toks[i].k == .punct ? str(toks[i]) : nil }
        func word(_ i: Int) -> String? { i >= 0 && toks[i].k == .word ? str(toks[i]).uppercased() : nil }
        var ordered = false   // a comparison only a date's words complete (an order, a range)
        while k >= 1, punct(k) == ",", toks[k - 1].k == .string || toks[k - 1].k == .number || word(k - 1) != nil { k -= 2 }
        if punct(k) == "(", word(k - 1) == "IN" {
            k -= 2
            if word(k) == "NOT" { k -= 1 }
        } else if word(k) == "BETWEEN" || (word(k) == "AND" && k >= 2 && toks[k - 1].k == .string && word(k - 2) == "BETWEEN") {
            ordered = true
            k -= word(k) == "AND" ? 3 : 1
            if word(k) == "NOT" { k -= 1 }
        } else {
            // =, <>, !=
            var op = ""
            while k >= 0, let p = punct(k), ["=", "<", ">", "!"].contains(p), op.count < 2 { op = p + op; k -= 1 }
            guard ["=", "<>", "!=", "<", ">", "<=", ">="].contains(op) else { return nil }
            ordered = !["=", "<>", "!="].contains(op)
        }
        // The column: `name`, or `alias.name` / `table.name`.
        guard k >= 0, toks[k].k == .word || toks[k].k == .quoted else { return nil }
        let column = name(toks[k])
        var qualifier: String?
        if k >= 2, punct(k - 1) == ".", toks[k - 2].k == .word || toks[k - 2].k == .quoted { qualifier = name(toks[k - 2]) }
        let mentions = Self.mentions(toks, partial: nil, str: str, name: name, u: u)
        var values: SchemaCatalog.ColumnValues?
        let candidates = qualifier.map { q in mentions.filter { $0.alias?.lowercased() == q.lowercased() || $0.table.lowercased() == q.lowercased() } } ?? mentions
        for m in candidates {
            let schema = m.schema ?? catalog.defaultSchema
            if let v = catalog.values[SchemaCatalog.valuesKey(schema, m.table, column)] ?? catalog.values[SchemaCatalog.valuesKey(nil, m.table, column)] {
                values = v
                break
            }
        }
        guard let v = values, !ordered || v.date != nil else { return nil }
        var items: [Suggestion] = []
        let lt = typed.lowercased()
        if let kind = v.date {
            items = DateWord.matching(typed).filter { kind != .day || $0 != .now }.map {
                let literal = "'" + $0.sqlText(kind, dialect: d, now: now, calendar: calendar) + "'"
                return Suggestion(text: literal, kind: .value, detail: literal, label: $0.rawValue, badge: "#")
            }
        } else if v.boolean {
            guard !inString else { return nil }
            let lits = d == .sqlserver ? ["1", "0"] : (typed == typed.lowercased() && !typed.isEmpty ? ["true", "false"] : ["TRUE", "FALSE"])
            items = lits.filter { lt.isEmpty || $0.lowercased().hasPrefix(lt) }
                .map { Suggestion(text: $0, kind: .value, detail: column, badge: $0 == "1" || $0.lowercased() == "true" ? "✓" : "✗") }
        } else {
            items = v.labels.filter { lt.isEmpty || $0.lowercased().hasPrefix(lt) }
                .map { Suggestion(text: "'" + $0.replacingOccurrences(of: "'", with: "''") + "'", kind: .value, detail: column) }
        }
        return (Result(range: range, items: items, prefix: typed, qualified: false, values: true), items, inString)
    }

    private static func suggestPlain(_ u: [UInt16], _ toks: [Token], cursor: Int, catalog: SchemaCatalog, dialect d: SQLDialect) -> Result? {
        func str(_ t: Token) -> String { String(decoding: u[t.start..<t.end], as: UTF16.self) }
        func name(_ t: Token) -> String {
            guard t.k == .quoted else { return str(t) }
            let inner = u[(t.start + 1)..<(t.closed ? t.end - 1 : t.end)]
            let s = String(decoding: inner, as: UTF16.self)
            let close = String(decoding: [identOpeners(d)[u[t.start]] ?? u[t.start]], as: UTF16.self)
            return s.replacingOccurrences(of: close + close, with: close)
        }

        // Inside a string or a comment: nothing.
        for t in toks where t.start < cursor {
            switch t.k {
            case .string, .comment:
                if cursor < t.end || (!t.closed && cursor <= t.end) || (t.k == .comment && u[t.start] != 47 && cursor <= t.end) { return nil }
            case .number:
                if cursor <= t.end && cursor > t.start { return nil }
            default: break
            }
        }


        // The word being typed.
        var partialIndex: Int?
        var replaceFrom = cursor
        var prefix = ""
        var openQuote = false
        if let i = toks.lastIndex(where: { $0.end == cursor && ($0.k == .word || ($0.k == .quoted && !$0.closed)) }), toks[i].start < cursor {
            partialIndex = i
            replaceFrom = toks[i].start
            prefix = name(toks[i])
            openQuote = toks[i].k == .quoted
        } else if toks.contains(where: { $0.k == .quoted && $0.end == cursor }) {
            return nil   // right after a closed quoted name
        }
        let before = partialIndex ?? toks.firstIndex(where: { $0.start >= cursor }) ?? toks.count

        // `a.b.` qualifiers right before it.
        var quals: [String] = []
        var j = before - 1
        let anchor = partialIndex.map { toks[$0].start } ?? cursor
        var edge = anchor
        while j >= 1, toks[j].k == .punct, u[toks[j].start] == 46, toks[j].end == edge,
              toks[j - 1].k == .word || toks[j - 1].k == .quoted, toks[j - 1].end == toks[j].start {
            quals.insert(name(toks[j - 1]), at: 0)
            edge = toks[j - 1].start
            j -= 2
        }
        let qualStart = j + 1   // index of the first token of `a.b.` (or of the word)
        let prev = qualStart - 1 >= 0 ? toks[qualStart - 1] : nil
        let prevWord = prev.flatMap { $0.k == .word ? str($0).uppercased() : nil }

        // Parenthesis blocks: for each token the "(" that encloses it (-1: none), and each "(" its own.
        var block = [Int](repeating: -1, count: toks.count)
        var parent: [Int: Int] = [:]
        var open: [Int] = []
        var cursorBlock = -1
        for (i, t) in toks.enumerated() {
            let c: UInt16 = t.k == .punct ? u[t.start] : 0
            if c == 41, !open.isEmpty { open.removeLast() }
            block[i] = open.last ?? -1
            if c == 40 { parent[i] = open.last ?? -1; open.append(i) }
            if t.end <= cursor, i != partialIndex { cursorBlock = open.last ?? -1 }
        }

        // Tables named in the statement, and their aliases. Those that count where the cursor is: the ones of its
        // own query (its parenthesis block) first, then of the queries around it; not those of a query beside it
        // or inside it (a WITH query's own tables, a subquery's).
        let allMentions = Self.mentionsAt(toks, partial: partialIndex, str: str, name: name, u: u)
        let mentions = allMentions.map(\.mention)
        var scoped: [Mention] = []
        var at = cursorBlock
        while true {
            for m in allMentions where block[m.at] == at { scoped.append(m.mention) }
            guard at != -1 else { break }
            at = parent[at] ?? -1
        }
        if scoped.isEmpty { scoped = mentions }
        var byAlias: [String: (schema: String?, table: String)] = [:]
        for m in mentions + scoped.reversed() {
            byAlias[m.table.lowercased()] = (m.schema, m.table)
            if let a = m.alias { byAlias[a.lowercased()] = (m.schema, m.table) }
        }
        // WITH queries: their names, and the columns their SELECT list gives (filled below).
        var ctes: [String: [String]] = [:]
        var cteNames: [String] = []
        func findTable(schema: String?, _ t: String) -> SchemaCatalog.Table? {
            let lt = t.lowercased()
            if schema == nil, let cols = ctes[lt] { return SchemaCatalog.Table(schema: nil, name: t, isView: false, columns: cols) }
            let candidates = catalog.tables(named: lt)
            if let s = schema?.lowercased() { return candidates.first { $0.schema?.lowercased() == s } }
            return candidates.first { $0.schema == nil || $0.schema == catalog.defaultSchema } ?? candidates.first
        }

        func isPunct(_ i: Int, _ c: UInt16) -> Bool { i >= 0 && i < toks.count && toks[i].k == .punct && u[toks[i].start] == c }
        func upper(_ i: Int) -> String? { i >= 0 && i < toks.count && toks[i].k == .word ? str(toks[i]).uppercased() : nil }
        func isName(_ i: Int) -> Bool {
            guard i >= 0, i < toks.count, i != partialIndex else { return false }
            return toks[i].k == .word || (toks[i].k == .quoted && toks[i].closed)
        }
        /// The ")" that closes the "(" at `i` (the end of the tokens if it is not closed).
        func closing(_ i: Int) -> Int {
            var depth = 0
            var k = i
            while k < toks.count {
                if isPunct(k, 40) { depth += 1 } else if isPunct(k, 41) { depth -= 1; if depth == 0 { return k } }
                k += 1
            }
            return toks.count
        }
        /// The names a query's SELECT list gives its columns, for the query between tokens `a` and `b` (inside the
        /// parenthesis at `a - 1`): an alias, a plain or dotted column's own name; `*` and `t.*` are the columns of
        /// the query's tables. An expression without an alias has no name to offer.
        func selectColumns(from a: Int, to b: Int) -> [String] {
            guard a < b, upper(a) == "SELECT" else { return [] }
            var k = a + 1
            if upper(k) == "DISTINCT" || upper(k) == "ALL" { k += 1 }
            var cols: [String] = []
            var item: [Int] = []
            var depth = 0
            func flush() {
                defer { item = [] }
                guard let last = item.last else { return }
                let t = toks[last]
                if isPunct(last, 42) {
                    var qualifier: String?
                    if item.count >= 3, isPunct(item[item.count - 2], 46) { qualifier = name(toks[item[item.count - 3]]).lowercased() }
                    guard item.count == 1 || qualifier != nil else { return }
                    for m in allMentions where m.at >= a && m.at < b && block[m.at] == a - 1 {
                        if let q = qualifier, m.mention.alias?.lowercased() != q, m.mention.table.lowercased() != q { continue }
                        if let source = findTable(schema: m.mention.schema, m.mention.table) { cols.append(contentsOf: source.columns) }
                    }
                    return
                }
                guard isName(last) else { return }
                if t.k == .word, reserved.contains(str(t).uppercased()) { return }
                cols.append(name(t))
            }
            while k < b {
                if isPunct(k, 40) { depth += 1 } else if isPunct(k, 41) { depth -= 1 }
                else if isPunct(k, 44), depth == 0 { flush(); k += 1; continue }
                else if depth == 0, upper(k) == "FROM" { break }
                item.append(k)
                k += 1
            }
            flush()
            return cols
        }
        // WITH [RECURSIVE] name [(columns)] AS [[NOT] MATERIALIZED] ( query ) [, …]
        var scan = 0
        while scan < toks.count {
            guard upper(scan) == "WITH" else { scan += 1; continue }
            var k = scan + 1
            if upper(k) == "RECURSIVE" { k += 1 }
            while isName(k) {
                let cteName = name(toks[k])
                k += 1
                var explicit: [String] = []
                if isPunct(k, 40) {
                    let e = closing(k)
                    var j = k + 1
                    while j < min(e, toks.count) { if isName(j) { explicit.append(name(toks[j])) }; j += 1 }
                    k = e + 1
                }
                guard upper(k) == "AS" else { break }
                k += 1
                if upper(k) == "NOT" { k += 1 }
                if upper(k) == "MATERIALIZED" { k += 1 }
                guard isPunct(k, 40) else { break }
                let e = closing(k)
                ctes[cteName.lowercased()] = explicit.isEmpty ? selectColumns(from: k + 1, to: min(e, toks.count)) : explicit
                cteNames.append(cteName)
                k = e + 1
                guard isPunct(k, 44) else { break }
                k += 1
            }
            scan = max(k, scan + 1)
        }

        var items: [(Suggestion, rank: Int, tier: Int)] = []
        let lp = prefix.lowercased()
        let typedUnits = Array(prefix.utf16)
        let typedASCII = typedUnits.allSatisfy { $0 < 128 } ? typedUnits.map { UInt8($0 >= 65 && $0 <= 90 ? $0 + 32 : $0) } : nil
        func tier(_ s: String, loose: Bool = false) -> Int? {
            guard let typedASCII, !typedASCII.isEmpty else { return matchTier(s, typed: typedUnits, loose: loose) }
            var s = s
            let t = s.withUTF8 { asciiTier($0, lowered: typedASCII, loose: loose) }
            return t < 0 ? nil : t
        }
        func ident(_ s: String) -> String { openQuote || needsQuote(s, d) ? d.quoteIdent(s) : s }
        func addColumns(_ t: SchemaCatalog.Table, rank: Int, loose: Bool = false) {
            for c in t.columns {
                guard let m = tier(c, loose: loose) else { continue }
                items.append((Suggestion(text: ident(c), kind: .column, detail: t.name), rank, m))
            }
        }
        func addTables(schema: String?, rank: Int, qualifyOthers: Bool) {
            for t in catalog.tables {
                let inDefault = t.schema == nil || t.schema == catalog.defaultSchema
                if let schema, t.schema?.lowercased() != schema.lowercased() { continue }
                if schema == nil && !inDefault && !qualifyOthers { continue }
                if schema == nil && !inDefault {
                    guard let s = t.schema else { continue }
                    let both = [tier(s + "." + t.name), tier(t.name)].compactMap { $0 }
                    guard let m = both.min() else { continue }
                    items.append((Suggestion(text: ident(s) + "." + ident(t.name), kind: t.isView ? .view : .table, detail: s), rank + 1, m))
                } else if let m = tier(t.name) {
                    items.append((Suggestion(text: ident(t.name), kind: t.isView ? .view : .table, detail: t.schema ?? ""), rank, m))
                }
            }
        }
        func addSchemas(rank: Int) {
            for s in catalog.schemas { if let m = tier(s) { items.append((Suggestion(text: ident(s), kind: .schema), rank, m)) } }
        }
        /// Routines of `schema`, or of the default one (only once something is typed: there can be many).
        func addRoutines(schema: String?, rank: Int) {
            guard !lp.isEmpty || schema != nil else { return }
            for r in catalog.routines {
                guard let m = tier(r.name) else { continue }
                if let schema { guard r.schema?.lowercased() == schema.lowercased() else { continue } }
                else if !(r.schema == nil || r.schema == catalog.defaultSchema) { continue }
                items.append((Suggestion(text: ident(r.name), kind: .function, detail: r.schema ?? ""), rank, m))
            }
        }
        func addKeywords(rank: Int) {
            guard !lp.isEmpty, !openQuote else { return }
            let lower = prefix == prefix.lowercased()
            for k in keywords where k.lowercased().hasPrefix(lp) { items.append((Suggestion(text: lower ? k.lowercased() : k, kind: .keyword), rank, 0)) }
        }

        if !quals.isEmpty {
            if quals.count >= 2 {
                if let t = findTable(schema: quals[quals.count - 2], quals[quals.count - 1]) { addColumns(t, rank: 0, loose: true) }
            } else {
                let q = quals[0]
                if let m = byAlias[q.lowercased()], let t = findTable(schema: m.schema, m.table) { addColumns(t, rank: 0, loose: true) }
                else if let t = findTable(schema: nil, q) { addColumns(t, rank: 0, loose: true) }
                for i in catalog.tableIndices(in: q) {
                    let t = catalog.tables[i]
                    guard let m = tier(t.name) else { continue }
                    items.append((Suggestion(text: ident(t.name), kind: t.isView ? .view : .table, detail: q), 1, m))
                }
                if catalog.routineSchemas.contains(q.lowercased()) { addRoutines(schema: q, rank: 2) }
            }
        } else {
            let tableWords: Set<String> = ["FROM", "JOIN", "INTO", "UPDATE", "TABLE", "DESCRIBE", "TRUNCATE"]
            var tableContext = prevWord.map { tableWords.contains($0) } ?? false
            if !tableContext, let p = prev, p.k == .punct, u[p.start] == 44 {   // a comma in a FROM list
                tableContext = clause(before: qualStart - 1, toks, str: str) == "FROM"
            }
            if tableContext {
                for c in cteNames { if let m = tier(c) { items.append((Suggestion(text: ident(c), kind: .table, detail: "WITH"), -1, m)) } }
                addTables(schema: nil, rank: 0, qualifyOthers: true)
                addSchemas(rank: 2)
                addKeywords(rank: 3)
            } else {
                var named = Set<String>()
                for m in scoped {
                    guard let t = findTable(schema: m.schema, m.table) else { continue }
                    let key = (t.schema ?? "") + "." + t.name
                    if named.insert(key).inserted { addColumns(t, rank: 0, loose: true) }
                }
                for m in scoped {
                    if let a = m.alias, let mt = tier(a) { items.append((Suggestion(text: ident(a), kind: .alias, detail: m.table), 1, mt)) }
                }
                addKeywords(rank: 2)
                addTables(schema: nil, rank: 3, qualifyOthers: false)
                addRoutines(schema: nil, rank: 4)
                addSchemas(rank: 5)
                // The statement names no table the catalog knows: any table's columns, so a column can be typed first.
                if !lp.isEmpty, named.isEmpty {
                    var seen = Set<String>()
                    for t in catalog.tables {
                        for c in t.columns {
                            guard let m = tier(c), seen.insert(c.lowercased()).inserted else { continue }
                            items.append((Suggestion(text: ident(c), kind: .column, detail: t.name), 6, m))
                        }
                        if seen.count > 400 { break }
                    }
                }
            }
        }

        let typed = String(decoding: u[replaceFrom..<cursor], as: UTF16.self)
        // Within a rank: a name exactly as typed first, then the closer match; then columns in table order (as the table
        // defines them), the rest alphabetically. The name typed in full stays in the list: a short column (`no`) among
        // longer ones that contain it (`ref_no`) is then still the one Return takes.
        let typedLower = typed.lowercased()
        // The same names participate in many comparisons, especially after FROM on large catalogs.
        let lowerNames = items.map { $0.0.text.lowercased() }
        // The order above, ties kept in the order the items were added (a stable sort's).
        func ahead(_ x: Int, _ y: Int) -> Bool {
            let a = items[x], b = items[y]
            if a.rank != b.rank { return a.rank < b.rank }
            let ae = lowerNames[x] == typedLower, be = lowerNames[y] == typedLower
            if ae != be { return ae }
            if a.tier != b.tier { return a.tier < b.tier }
            let ac = a.0.kind == .column, bc = b.0.kind == .column
            if ac != bc { return ac }
            if !ac, lowerNames[x] != lowerNames[y] { return lowerNames[x] < lowerNames[y] }
            return x < y
        }
        // Only the first `maxItems` texts are shown: they are kept as they come (each text's best item), instead of
        // sorting every item; after FROM in a catalog of 20,000 tables that took 60 ms a keystroke.
        var top: [Int] = []
        var kept: [String: Int] = [:]   // text → its item in `top`
        top.reserveCapacity(maxItems + 1)
        for i in items.indices {
            let text = items[i].0.text
            if let j = kept[text] {
                guard ahead(i, j) else { continue }
                top.remove(at: top.firstIndex(of: j)!)
            } else if top.count == maxItems {
                guard ahead(i, top[maxItems - 1]) else { continue }
            }
            var lo = 0, hi = top.count
            while lo < hi { let mid = (lo + hi) / 2; if ahead(top[mid], i) { lo = mid + 1 } else { hi = mid } }
            top.insert(i, at: lo)
            kept[text] = i
            if top.count > maxItems { kept[items[top.removeLast()].0.text] = nil }
        }
        let ranked = top.map { items[$0].0 }
        // Only the name typed in full: nothing to offer.
        guard !ranked.isEmpty, !(ranked.count == 1 && ranked[0].text == typed) else { return nil }
        return Result(range: NSRange(location: replaceFrom, length: cursor - replaceFrom), items: ranked,
                      prefix: prefix, qualified: !quals.isEmpty)
    }

    /// How well `name` matches what was typed, lower is closer; nil: it does not. 0 at its start, 1 at the start of
    /// one of its words (after `_`, `-`, `.`, a space, or a capital after a small letter or digit), 2 anywhere
    /// inside, 3 (`loose` only, from two letters typed) its letters in order. Case-insensitive.
    static func matchTier(_ name: String, typed: [UInt16], loose: Bool) -> Int? {
        guard !typed.isEmpty else { return 0 }
        // Typed in ASCII: compared with the name's UTF-8 bytes, without copying it (a byte of a letter outside ASCII
        // never equals an ASCII one, as its UTF-16 unit never does, so the tiers are the same).
        if typed.allSatisfy({ $0 < 128 }) {
            var name = name
            let lowered = typed.map { UInt8($0 >= 65 && $0 <= 90 ? $0 + 32 : $0) }
            let tier = name.withUTF8 { asciiTier($0, lowered: lowered, loose: loose) }
            return tier < 0 ? nil : tier
        }
        func lower(_ c: UInt16) -> UInt16 { c >= 65 && c <= 90 ? c + 32 : c }
        let raw = Array(name.utf16)
        let n = raw.map(lower), t = typed.map(lower)
        guard t.count <= n.count else { return nil }
        func at(_ i: Int) -> Bool {
            for k in 0..<t.count where n[i + k] != t[k] { return false }
            return true
        }
        if at(0) { return 0 }
        var inside = false
        if n.count > t.count {
            for i in 1...(n.count - t.count) where at(i) {
                let p = raw[i - 1], c = raw[i]
                let separator = p == 95 || p == 45 || p == 46 || p == 32
                let hump = c >= 65 && c <= 90 && ((p >= 97 && p <= 122) || (p >= 48 && p <= 57))
                if separator || hump { return 1 }
                inside = true
            }
        }
        if inside { return 2 }
        guard loose, t.count >= 2 else { return nil }
        var k = 0
        for c in n where c == t[k] { k += 1; if k == t.count { return 3 } }
        return nil
    }

    /// `matchTier` on UTF-8 bytes for ASCII typing; -1: no match.
    private static func asciiTier(_ n: UnsafeBufferPointer<UInt8>, lowered t: [UInt8], loose: Bool) -> Int {
        func lower(_ c: UInt8) -> UInt8 { c >= 65 && c <= 90 ? c + 32 : c }
        guard t.count <= n.count else { return -1 }
        func at(_ i: Int) -> Bool {
            for k in 0..<t.count where lower(n[i + k]) != t[k] { return false }
            return true
        }
        if at(0) { return 0 }
        var inside = false
        if n.count > t.count {
            for i in 1...(n.count - t.count) where at(i) {
                let p = n[i - 1], c = n[i]
                let separator = p == 95 || p == 45 || p == 46 || p == 32
                let hump = c >= 65 && c <= 90 && ((p >= 97 && p <= 122) || (p >= 48 && p <= 57))
                if separator || hump { return 1 }
                inside = true
            }
        }
        if inside { return 2 }
        guard loose, t.count >= 2 else { return -1 }
        var k = 0
        for c in n where lower(c) == t[k] { k += 1; if k == t.count { return 3 } }
        return -1
    }

    /// The last clause keyword before token `i`, at the same parenthesis depth.
    private static func clause(before i: Int, _ toks: [Token], str: (Token) -> String) -> String? {
        let clauses: Set<String> = ["SELECT", "FROM", "WHERE", "GROUP", "ORDER", "HAVING", "SET", "VALUES", "ON", "JOIN", "LIMIT", "USING", "RETURNING", "INTO", "UPDATE"]
        var depth = 0
        var k = i - 1
        while k >= 0 {
            let t = toks[k]
            if t.k == .punct {
                let s = str(t)
                if s == ")" { depth += 1 } else if s == "(" { if depth == 0 { return nil }; depth -= 1 }
            } else if t.k == .word, depth == 0 {
                let w = str(t).uppercased()
                if clauses.contains(w) { return w == "JOIN" ? "FROM" : w }
            }
            k -= 1
        }
        return nil
    }

    struct Mention: Equatable { var schema: String?; var table: String; var alias: String? }

    /// Tables after FROM, JOIN, UPDATE and INTO (and after commas in a FROM list), with their aliases.
    static func mentions(_ toks: [Token], partial: Int?, str: (Token) -> String, name: (Token) -> String, u: [UInt16]) -> [Mention] {
        mentionsAt(toks, partial: partial, str: str, name: name, u: u).map(\.mention)
    }

    /// `mentions`, each with the index of the token its name starts at.
    static func mentionsAt(_ toks: [Token], partial: Int?, str: (Token) -> String, name: (Token) -> String, u: [UInt16])
        -> [(mention: Mention, at: Int)] {
        let stop: Set<String> = ["WHERE", "ON", "JOIN", "LEFT", "RIGHT", "INNER", "OUTER", "FULL", "CROSS", "NATURAL", "GROUP", "ORDER",
                                 "LIMIT", "SET", "USING", "UNION", "HAVING", "WINDOW", "VALUES", "SELECT", "LATERAL", "AS", "WITH",
                                 "RETURNING", "OFFSET", "FETCH", "FOR", "EXCEPT", "INTERSECT", "DEFAULT", "OUTPUT", "WHEN", "STRAIGHT_JOIN"]
        var out: [(mention: Mention, at: Int)] = []
        var clause = ""
        var i = 0
        func isIdent(_ k: Int) -> Bool {
            guard k < toks.count, k != partial else { return false }
            if toks[k].k == .quoted { return toks[k].closed }
            return toks[k].k == .word && !stop.contains(str(toks[k]).uppercased())
        }
        while i < toks.count {
            let t = toks[i]
            var start: Int?
            if t.k == .word {
                let w = str(t).uppercased()
                if ["SELECT", "FROM", "WHERE", "GROUP", "ORDER", "HAVING", "SET", "VALUES", "ON", "LIMIT"].contains(w) { clause = w }
                if ["FROM", "JOIN", "UPDATE", "INTO"].contains(w) { clause = w == "JOIN" ? "FROM" : w; start = i + 1 }
            } else if t.k == .punct && u[t.start] == 44 && clause == "FROM" {
                start = i + 1
            }
            guard var k = start, isIdent(k) else { i += 1; continue }
            let first = k
            var parts = [name(toks[k])]
            k += 1
            while k + 1 < toks.count, toks[k].k == .punct, u[toks[k].start] == 46, isIdent(k + 1) {
                parts.append(name(toks[k + 1])); k += 2
            }
            if k < toks.count, k == partial || (toks[k].k == .punct && u[toks[k].start] == 46) { i = k; continue }   // still being typed
            var alias: String?
            if k < toks.count, toks[k].k == .word, str(toks[k]).uppercased() == "AS" { k += 1 }
            if isIdent(k) { alias = name(toks[k]); k += 1 }
            out.append((Mention(schema: parts.count >= 2 ? parts[parts.count - 2] : nil, table: parts[parts.count - 1], alias: alias), first))
            i = k
        }
        return out
    }

    // MARK: quoting

    static func needsQuote(_ s: String, _ d: SQLDialect) -> Bool {
        // ASCII letters, digits and `_` only (what the general rule below allows), read as bytes.
        var copy = s
        if let fast = copy.withUTF8({ b -> Bool? in
            guard let f = b.first, f == 95 || (f | 32 >= 97 && f | 32 <= 122) else { return true }
            var upper = false
            for c in b {
                if c >= 65 && c <= 90 { upper = true } else if !(c == 95 || (c >= 97 && c <= 122) || (c >= 48 && c <= 57)) { return nil }
            }
            if d == .postgres && upper { return true }
            guard b.count <= 10 else { return false }   // the longest reserved word has 10 letters
            let lower = String(unsafeUninitializedCapacity: b.count) { out in
                for (i, c) in b.enumerated() { out[i] = c >= 65 && c <= 90 ? c + 32 : c }
                return b.count
            }
            return reservedLower.contains(lower)
        }) { return fast }
        guard let f = s.unicodeScalars.first, f == "_" || (f.isASCII && f.properties.isAlphabetic) else { return true }
        for c in s.unicodeScalars where !(c == "_" || (c.isASCII && (c.properties.isAlphabetic || (c.value >= 48 && c.value <= 57)))) { return true }
        if d == .postgres && s != s.lowercased() { return true }
        return reserved.contains(s.uppercased())
    }

    private static let reservedLower = Set(reserved.map { $0.lowercased() })

    /// Words that must be quoted to be used as names (the common core of the dialects).
    static let reserved: Set<String> = [
        "ALL", "AND", "ANY", "AS", "ASC", "BETWEEN", "BY", "CASE", "CHECK", "COLUMN", "CONSTRAINT", "CREATE", "CROSS", "DEFAULT",
        "DELETE", "DESC", "DISTINCT", "DROP", "ELSE", "END", "EXISTS", "FALSE", "FOR", "FOREIGN", "FROM", "FULL", "GRANT", "GROUP",
        "HAVING", "IN", "INNER", "INSERT", "INTO", "IS", "JOIN", "KEY", "LEFT", "LIKE", "LIMIT", "NOT", "NULL", "ON", "OR", "ORDER",
        "OUTER", "PRIMARY", "REFERENCES", "RIGHT", "SELECT", "SET", "TABLE", "THEN", "TO", "TRUE", "UNION", "UNIQUE", "UPDATE",
        "USER", "USING", "VALUES", "WHEN", "WHERE", "WITH",
    ]

    static let keywords: [String] = [
        "SELECT", "FROM", "WHERE", "AND", "OR", "NOT", "NULL", "IS", "IN", "LIKE", "ILIKE", "BETWEEN", "EXISTS", "ORDER BY", "GROUP BY",
        "HAVING", "LIMIT", "OFFSET", "INSERT INTO", "VALUES", "UPDATE", "SET", "DELETE FROM", "CREATE TABLE", "CREATE INDEX",
        "CREATE VIEW", "ALTER TABLE", "DROP TABLE", "DROP VIEW", "TRUNCATE", "JOIN", "LEFT JOIN", "RIGHT JOIN", "INNER JOIN",
        "FULL JOIN", "CROSS JOIN", "ON", "AS", "DISTINCT", "UNION", "UNION ALL", "CASE", "WHEN", "THEN", "ELSE", "END", "WITH",
        "RETURNING", "ASC", "DESC", "COUNT", "SUM", "AVG", "MIN", "MAX", "COALESCE", "CAST", "BEGIN", "COMMIT", "ROLLBACK",
        "EXPLAIN", "SHOW", "DESCRIBE", "USE", "PRIMARY KEY", "FOREIGN KEY", "REFERENCES", "DEFAULT", "UNIQUE", "TRUE", "FALSE",
    ]
}
