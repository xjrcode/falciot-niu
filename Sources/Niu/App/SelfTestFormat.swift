import Foundation
import AppKit
import SwiftUI

/// SQL that formatters get wrong: dollar quoting, nested subqueries, CTEs, CASE, window functions, backticks,
/// brackets, comments in awkward places, escapes, operators glued to their operands, parameters.
enum FormatCorpus {
    static let all: [(SQLDialect, String)] = [
        (.postgres, "select a, b as \"Total\", count(*) filter (where x > 1) from public.orders o left join customers c on c.id = o.customer_id and c.active where o.total between 1 and 10 and o.status in ('paid','it''s') or o.id = $1 group by a, b order by a desc limit 10"),
        (.postgres, "with recursive t(n) as (select 1 union all select n+1 from t where n < 5), u as (select * from t) select n, case when n > 2 then 'big' when n = 2 then case when true then 'two' end else 'small' end as size, sum(n) over (partition by n % 2 order by n rows between unbounded preceding and current row) from u"),
        (.postgres, "create or replace function f() returns int as $body$ select 1; -- inside\n $body$ language sql; select $$a;b$$::text, $tag$ it's $$ $tag$, E'x\\'y', x::int from (select 1 as x) s -- trailing\n where x = 1 /* block /* nested */ still */"),
        (.postgres, "select * from (select * from (select id from t where id in (select id from u)) a) b where exists (select 1 from v where v.id=b.id) and b.data->>'k' = 'v' and b.tags @> array['x'] and b.j #>> '{a,b}' is not null"),
        (.postgres, "SELECT \"select\", \"From\".\"where\" FROM \"From\" WHERE \"select\" ILIKE '%--not a comment%' AND note = '/* nor this */'"),
        (.postgres, "update orders set status = 'shipped', updated_at = now() where id = any($1) returning id, status; delete from orders where id = 1"),
        (.postgres, "insert into t (a, b) values (1, 'x'), (2, 'y') on conflict (a) do update set b = excluded.b"),
        (.postgres, "select percentile_cont(0.5) within group (order by x) from t group by rollup (a, b) having count(*) > 1"),
        (.postgres, "select-1 as neg, 2*-3, a||b, x<>y, 1.5e-3, .5, 0x1F from t"),
        (.postgres, "select a -- first\n, b -- second\nfrom t -- the table\n-- a whole line\nwhere a = 1"),
        (.mysql, "select `order`.id, \"str\", 'a\\'b' from `order` where `order`.`total`>5 # hash comment\n and id in (select id from t2) ;update t set a=1, b=2 where id=3"),
        (.mysql, "select @x := 1, @@session.sql_mode, 5--1, n'nat', x'4142', b'01' from dual where a like 'x\\_%' escape '\\\\'"),
        (.mysql, "select /*! STRAIGHT_JOIN */ a from t1 join t2 using (id) where t1.a = 'x' -- comment\n order by a limit 5 offset 10"),
        (.mysql, "insert into t (a) values (1) on duplicate key update a = values(a)"),
        (.sqlserver, "select top 10 [first name], @p, #tmp.x from [dbo].[t] with (nolock) inner join #tmp on #tmp.id = t.id order by 1 offset 0 rows fetch next 5 rows only"),
        (.sqlserver, "select [a]]b], N'unicode', case when x is null then 0 else 1 end from t cross join u /* c /* nested */ */ where y = 'z'"),
        (.sqlserver, "with c as (select row_number() over (partition by a order by b) rn, * from t) select * from c where rn = 1"),
        (.bigquery, "select r'raw\\d', '''tri\nple''', \"\"\"dq\"\"\", `proj.ds.t`.x from `proj.ds.t` where x like 'a%' qualify row_number() over (partition by x) = 1"),
        (.bigquery, "select * from unnest([1, 2, 3]) as n # comment\n where n > @min order by n"),
        (.sqlite, "insert into t (a, b) values (1, 'x'), (2, [y]); delete from t where a not in (select a from u where b is not null)"),
        (.sqlite, "select `a`, \"b\", [c] from t natural join u left outer join v on v.id = t.id union select 1, 2, 3 except select 4, 5, 6"),
        (.sqlite, "select case x when 1 then 'one' when 2 then 'two' end, glob('a*', y), x between 1 and 2 and y between 3 and 4 from t where z = 1 and (a or b)"),
    ]
}

/// Format / Compact (⌘I / ⇧⌘I in the query editor). Offline.
enum SelfTestFormat {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        var broken: [String] = [], unstable: [String] = []
        for (n, (d, s)) in FormatCorpus.all.enumerated() {
            let f = SQLFormatter.format(s, dialect: d)
            let c = SQLFormatter.format(s, dialect: d, options: .init(indent: "  ", compact: true))
            let t = SQLFormatter.format(s, dialect: d, options: .init(indent: "\t", compact: false))
            if !SQLFormatter.sameTokens(s, f, dialect: d) || !SQLFormatter.sameTokens(s, c, dialect: d) || !SQLFormatter.sameTokens(s, t, dialect: d) { broken.append("\(n)") }
            if SQLFormatter.format(f, dialect: d) != f || SQLFormatter.format(c, dialect: d, options: .init(compact: true)) != c
                || SQLFormatter.format(c, dialect: d) != f || t.replacingOccurrences(of: "\t", with: "  ") != f { unstable.append("\(n)") }
        }
        check(broken.isEmpty, "format: over the corpus (\(FormatCorpus.all.count) statements, every dialect), Format, Compact and tab indentation keep the tokens (\(broken))")
        check(unstable.isEmpty, "format: formatting twice changes nothing; Compact then Format is Format; tabs are the same layout (\(unstable))")

        // The layout.
        let q = "select a, b as total from orders o left join customers c on c.id = o.customer_id and c.active where o.total between 1 and 10 and o.status = 'paid' order by a"
        check(SQLFormatter.format(q, dialect: .postgres) == """
            SELECT
              a,
              b AS total
            FROM orders o
              LEFT JOIN customers c ON c.id = o.customer_id
                AND c.active
            WHERE o.total BETWEEN 1 AND 10
              AND o.status = 'paid'
            ORDER BY a
            """, "format: one clause per line, the select list, joins and conditions indented, BETWEEN … AND kept together")
        check(SQLFormatter.format("SELECT  a ,b\n FROM t  WHERE x=1", dialect: .postgres, options: .init(compact: true)) == "SELECT a, b FROM t WHERE x=1",
              "format: Compact puts the statement on one line")
        check(SQLFormatter.format("select x from (select 1 as x) s", dialect: .postgres, options: .init(indent: "    ")) == "SELECT\n    x\nFROM (\n    SELECT\n        1 AS x\n) s",
              "format: a subquery opens a level; the indentation is the setting's")
        check(SQLFormatter.format("select a -- why\nfrom t", dialect: .postgres, options: .init(compact: true)) == "SELECT a -- why\nFROM t",
              "format: a line comment still ends its line in Compact")
        // Case: reserved words only, never names.
        let names = SQLFormatter.format("select t.first, x as last, \"Select\" from t where t.select_me = 'select'", dialect: .postgres)
        check(names.contains("t.first") && names.contains("AS last") && names.contains("\"Select\"") && names.contains("'select'") && names.contains("t.select_me"),
              "format: names after a dot or AS, quoted names and strings keep their case (\(names.replacingOccurrences(of: "\n", with: " ")))")
        let ss = SQLFormatter.format("select top 5 a from t order by a offset 0 rows fetch next 5 rows only", dialect: .sqlserver)
        check(ss.contains("SELECT TOP 5") && ss.contains("offset 0 rows") && ss.contains("FETCH next"),
              "format: SQL Server changes the case of its reserved words only (names may be case-sensitive there)")
        check(SQLFormatter.format("select a from range, last", dialect: .postgres).contains("FROM range, last"), "format: table names in FROM keep their case")
        // The guard.
        check(!SQLFormatter.sameTokens("select 'a'", "select 'A'", dialect: .postgres) && !SQLFormatter.sameTokens("select a -- x", "select a -- X", dialect: .postgres)
              && !SQLFormatter.sameTokens("select a+b", "select a + +b", dialect: .postgres) && !SQLFormatter.sameTokens("select $1", "select $ 1", dialect: .postgres)
              && !SQLFormatter.sameTokens("select Name", "select NAME", dialect: .postgres) && SQLFormatter.sameTokens("select a", "SELECT a", dialect: .postgres),
              "format: the check refuses any change to strings, comments, names, operators or glued tokens")
        // Tokens: each dialect's quoting.
        let kinds = { (s: String, d: SQLDialect) in SQLFormatter.tokens(s, dialect: d).map(\.kind) }
        check(kinds("`a b` [c d]", .mysql) == [.quoted, .op, .word, .word, .op] && kinds("[c d]", .sqlserver) == [.quoted]
              && kinds("$x$ a $x$", .postgres) == [.string] && kinds("a[1]", .postgres) == [.word, .op, .number, .op]
              && kinds("'a\\'b'", .mysql) == [.string] && kinds("5--1", .mysql) == [.number, .op, .op, .number] && kinds("5-- 1", .mysql) == [.number, .lineComment]
              && kinds("# x", .mysql) == [.lineComment] && kinds("#tmp", .sqlserver) == [.word] && kinds("/* a /* b */ c */", .postgres) == [.comment],
              "format: the tokens follow each engine's quoting and comments")

        undo(check)
    }

    /// The editor: Format replaces the statement under the cursor; one Undo puts it back.
    @MainActor
    static func undo(_ check: (Bool, String) -> Void) {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        w.isReleasedWhenClosed = false
        let tv = NSTextView(frame: w.contentLayoutRect)
        tv.allowsUndo = true
        w.contentView = tv
        let first = "select 1;\n", second = "select a,b from t where x=1 and y=2"
        tv.string = first + second
        tv.setSelectedRange(NSRange(location: (first as NSString).length + 3, length: 0))
        let h = EditorHandle()
        h.textView = tv
        guard let r = h.currentStatementRange else { check(false, "format: the statement under the cursor"); return }
        let formatted = SQLFormatter.format(second, dialect: .sqlite)
        h.replace(r, with: formatted)
        check(tv.string == first + formatted, "format: only the statement under the cursor is replaced")
        check(tv.selectedRange() == NSRange(location: (tv.string as NSString).length, length: 0),
              "format: the cursor is left after the formatted text, nothing selected (\(tv.selectedRange()))")
        tv.undoManager?.undo()
        check(tv.string == first + second, "format: one Undo restores the original (\(tv.undoManager == nil ? "no undo manager" : "undone"))")
        w.close()

        // The band behind the statement Run would send.
        let two = "select 1;\n\nselect 2;"
        let at = { (c: Int) in EditorHandle.statementRange(in: two, cursor: c) }
        check(at(3).range == NSRange(location: 0, length: 8) && at(3).count == 2, "run band: the first statement (\(String(describing: at(3).range)))")
        check(at(9).range == NSRange(location: 0, length: 8), "run band: just after its semicolon, still the first")
        check(at(20).range.map { (two as NSString).substring(with: $0) } == "select 2", "run band: the second statement")
        check(EditorHandle.statementRange(in: "select 1", cursor: 2).count == 1, "run band: one statement, no band needed")
        let bw = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: [.titled], backing: .buffered, defer: true)
        bw.isReleasedWhenClosed = false
        var text = two
        let host = NSHostingView(rootView: CodeEditor(text: Binding(get: { text }, set: { text = $0 }), onRun: {}))
        host.frame = bw.contentLayoutRect
        bw.contentView = host
        host.layoutSubtreeIfNeeded()
        func find(_ v: NSView) -> CompletingTextView? {
            if let t = v as? CompletingTextView { return t }
            for s in v.subviews { if let t = find(s) { return t } }
            return nil
        }
        let bare = CompletingTextView(frame: NSRect(x: 0, y: 0, width: 300, height: 100))
        let newer = bare.textLayoutManager != nil
        bare.string = two
        bare.statementBand = NSRange(location: 0, length: 8)
        _ = bare.statementBandRect
        print("   run band: a text view left alone starts on the \(newer ? "newer" : "older") text system; after the band's rectangle is read it is on the \(bare.textLayoutManager != nil ? "newer" : "older") one")
        check(RedisDriver.helloFailed(DBError("Connection lost (Connection reset by peer)"), tls: false).localizedDescription.contains("TLS")
              && RedisDriver.helloFailed(DBError("Connection lost (Connection reset by peer)"), tls: true).localizedDescription.contains("TLS") == false
              && RedisDriver.helloFailed(DBError("NOAUTH Authentication required."), tls: false).localizedDescription.hasPrefix("NOAUTH"),
              "redis: a first exchange the server drops on a plain connection points at TLS")
        if let ed = find(host) {
            check(ed.textLayoutManager == nil, "run band: the editor is on the layout manager before it first draws")
            ed.setSelectedRange(NSRange(location: 3, length: 0))
            let firstBand = ed.statementBandRect
            check(ed.statementBand == NSRange(location: 0, length: 8) && (firstBand?.width ?? 0) > 300,
                  "run band: drawn behind the statement under the cursor, as wide as the text (\(String(describing: firstBand)))")
            ed.setSelectedRange(NSRange(location: 20, length: 0))
            check((ed.statementBandRect?.minY ?? 0) > (firstBand?.maxY ?? .infinity), "run band: follows the cursor to the next statement")
            ed.setSelectedRange(NSRange(location: 0, length: 6))
            check(ed.statementBand == nil, "run band: none while there is a selection (the selection runs)")
            ed.string = "select 1"
            ed.didChangeText()
            check(ed.statementBand == nil, "run band: none with a single statement")
        } else {
            check(false, "run band: the editor's text view")
        }
        bw.close()
    }
}
