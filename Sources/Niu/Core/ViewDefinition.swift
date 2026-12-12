import Foundation

/// A view's definition as its tab's Definition mode shows and edits it: the query (`body`, what the editor holds) and
/// what the statement that saves it puts around the query, read from the server so that saving keeps what a plain
/// replace would lose:
///
/// - PostgreSQL: `CREATE OR REPLACE VIEW … WITH (<the view's options>) AS <query>`. Owner, grants and comments stay;
///   the options (`security_barrier`, `check_option`, `security_invoker`) would be reset without the WITH, so it
///   carries them. The server refuses a query that drops, renames or retypes a column: its error is shown, the app
///   never drops and creates the view instead. Materialized views are read-only (changing one means DROP and CREATE:
///   its data, indexes and grants go).
/// - MySQL and MariaDB: `CREATE OR REPLACE <ALGORITHM, DEFINER and SQL SECURITY as SHOW CREATE VIEW gives them> VIEW …
///   AS <query>`; the check option is part of the query text, as SHOW CREATE VIEW writes it.
/// - SQL Server: `ALTER VIEW … AS <query>` with the view's own `WITH` options and column list (permissions stay). An
///   indexed view is read-only (ALTER VIEW drops its indexes), and so is an encrypted one (no text to show).
/// - SQLite (no CREATE OR REPLACE VIEW, no ALTER VIEW): `DROP VIEW`, then the view's own CREATE with the new query,
///   then `SELECT * FROM <view> LIMIT 0` (SQLite accepts a view naming a missing column or table and fails only when
///   it is read: this makes the save fail instead), then its triggers again (DROP VIEW drops them), all in the save's
///   one transaction.
/// - Other engines (BigQuery, CSV): the text `ddl(of:)` gives, read-only.
struct ViewDefinition: Sendable, Equatable {
    enum Method: Sendable, Equatable { case createOrReplace, alter, dropAndCreate, none }

    /// The query: what the editor holds, without a trailing semicolon.
    var body: String
    /// What goes before the query in the saving statement ("CREATE OR REPLACE VIEW "public"."v" AS"): shown above the editor.
    var head: String = ""
    /// SQLite: the statement that drops the view first.
    var drop: String? = nil
    /// SQLite: the statement that reads the new view once (an error there rolls the save back).
    var check: String? = nil
    /// SQLite: the view's triggers, created again after it (each a full CREATE TRIGGER, without the final semicolon).
    var triggers: [String] = []
    var method: Method
    /// Why it can't be saved from here; nil: it can.
    var readOnly: String? = nil
    var materialized = false

    var editable: Bool { readOnly == nil && method != .none }

    /// The query as saved: surrounding whitespace and trailing semicolons dropped.
    static func clean(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while t.hasSuffix(";") { t = String(t.dropLast()).trimmingCharacters(in: .whitespacesAndNewlines) }
        return t
    }

    /// Whether `draft` differs from the definition on the server (whitespace around it does not count).
    func changed(_ draft: String) -> Bool { Self.clean(draft) != Self.clean(body) }

    /// The SQL that saves `draft`: one statement, or (SQLite) the drop, the create, the check and the triggers,
    /// separated by semicolons, all run inside the save's transaction.
    func statement(_ draft: String) -> String {
        let create = head + "\n" + Self.clean(draft)
        guard method == .dropAndCreate, let drop else { return create }
        return ([drop, create] + (check.map { [$0] } ?? []) + triggers).map(Self.terminated).joined(separator: "\n")
    }

    /// `sql` ended by a semicolon; on a line of its own when the last line has a `--` comment, which would swallow it.
    static func terminated(_ sql: String) -> String {
        let last = sql.split(separator: "\n", omittingEmptySubsequences: false).last ?? ""
        return sql + (last.contains("--") ? "\n;" : ";")
    }
}

enum ViewDefinitionSQL {
    /// The engines whose views can be edited here.
    static func editable(_ kind: DBKind) -> Bool { [.postgres, .mysql, .mariadb, .sqlserver, .sqlite].contains(kind) }

    /// Reads the definition of view `t` (on the session queue).
    static func load(_ d: SQLDriver, kind: DBKind, view t: TableRef) throws -> ViewDefinition {
        let dl = d.dialect
        switch kind {
        case .postgres:
            let name = dl.qualified(TableRef(schema: t.schema ?? "public", name: t.name))
            let rs = try d.query("""
                SELECT c.relkind::text, pg_get_viewdef(c.oid, true), array_to_string(c.reloptions, ', ')
                FROM pg_class c WHERE c.oid = \(dl.literal(name))::regclass
                """)
            guard let row = rs.rows.first, row.count >= 3 else { throw DBError(L("The view is gone: reload the sidebar.")) }
            let body = ViewDefinition.clean(row[1] ?? "")
            if row[0] == "m" {
                return ViewDefinition(body: body, head: "CREATE MATERIALIZED VIEW \(name) AS", method: .none,
                                      readOnly: L("A materialized view is shown read-only: changing its query means dropping it and creating it again, which loses its data, indexes and grants."),
                                      materialized: true)
            }
            let opts = row[2] ?? ""
            return ViewDefinition(body: body, head: "CREATE OR REPLACE VIEW \(name)\(opts.isEmpty ? "" : " WITH (\(opts))") AS",
                                  method: .createOrReplace)
        case .mysql, .mariadb:
            let name = dl.qualified(t)
            guard let create = try d.query("SHOW CREATE VIEW \(name)").rows.first.flatMap({ $0.count > 1 ? $0[1] : nil }) else {
                throw DBError(L("The server did not return the view's definition."))
            }
            guard let p = parse(create, dialect: dl) else { return unreadable(create) }
            // ALGORITHM, DEFINER and SQL SECURITY exactly as the server wrote them.
            let clauses = p.between.trimmingCharacters(in: .whitespacesAndNewlines)
            return ViewDefinition(body: p.body, head: "CREATE OR REPLACE " + (clauses.isEmpty ? "" : clauses + " ") + "VIEW \(name)\(p.mid)AS",
                                  method: .createOrReplace)
        case .sqlserver:
            let name = dl.qualified(TableRef(schema: t.schema ?? "dbo", name: t.name))
            let rs = try d.query("""
                SELECT OBJECT_DEFINITION(o.object_id), (SELECT COUNT(*) FROM sys.indexes i WHERE i.object_id = o.object_id AND i.index_id > 0)
                FROM sys.objects o WHERE o.object_id = OBJECT_ID(\(dl.literal(name)))
                """)
            guard let row = rs.rows.first, row.count >= 2 else { throw DBError(L("The view is gone: reload the sidebar.")) }
            guard let text = row[0] else {
                return ViewDefinition(body: "", method: .none,
                                      readOnly: L("The server did not return the view's text: it is encrypted, or this account may not see it."))
            }
            guard let p = parse(text, dialect: dl) else { return unreadable(text) }
            let head = p.lead + "ALTER VIEW \(name)\(p.mid)AS"
            if Int(row[1] ?? "0") ?? 0 > 0 {
                return ViewDefinition(body: p.body, head: head, method: .none,
                                      readOnly: L("This view has indexes: ALTER VIEW would drop them, so it is shown read-only."))
            }
            return ViewDefinition(body: p.body, head: head, method: .alter)
        case .sqlite:
            let lit = dl.literal(t.name)
            guard let create = try d.strings("SELECT sql FROM sqlite_master WHERE type = 'view' AND name = \(lit)").first else {
                throw DBError(L("The view is gone: reload the sidebar."))
            }
            guard let p = parse(create, dialect: dl) else { return unreadable(create) }
            let triggers = try d.strings("SELECT sql FROM sqlite_master WHERE type = 'trigger' AND tbl_name = \(lit) AND sql IS NOT NULL ORDER BY name")
                .map(ViewDefinition.clean)
            return ViewDefinition(body: p.body, head: p.lead + "CREATE" + p.between + "VIEW " + dl.qualified(t) + p.mid + "AS",
                                  drop: "DROP VIEW \(dl.qualified(t))", check: "SELECT * FROM \(dl.qualified(t)) LIMIT 0",
                                  triggers: triggers, method: .dropAndCreate)
        default:
            return ViewDefinition(body: try d.ddl(of: t), method: .none,
                                  readOnly: L("Editing a view's definition is not available for this database: it is shown read-only."))
        }
    }

    private static func unreadable(_ text: String) -> ViewDefinition {
        ViewDefinition(body: text, method: .none, readOnly: L("The view's CREATE statement could not be read apart: it is shown read-only."))
    }

    /// The parts of a CREATE VIEW statement: what comes before CREATE (comments), between CREATE and VIEW (MySQL's
    /// ALGORITHM/DEFINER/SQL SECURITY, SQLite's TEMP; an OR REPLACE / OR ALTER is left out), between the view's name
    /// and its AS (a column list, SQL Server's WITH options), and the query after AS. Each part keeps its text as
    /// written; `between` and `mid` are " " at least, with one space on each side. Nil when the text is not a
    /// CREATE … VIEW … AS statement.
    struct Parts: Equatable { var lead: String; var between: String; var mid: String; var body: String }

    static func parse(_ sql: String, dialect: SQLDialect) -> Parts? {
        let toks = SQLFormatter.tokens(sql, dialect: dialect)
        guard let spans = offsets(sql, toks) else { return nil }
        let scalars = Array(sql.unicodeScalars)
        func text(_ a: Int, _ b: Int) -> String {
            var s = String.UnicodeScalarView(); s.append(contentsOf: scalars[max(0, a)..<min(b, scalars.count)]); return String(s)
        }
        func word(_ i: Int) -> String? { i < toks.count && toks[i].kind == .word ? toks[i].text.uppercased() : nil }
        var i = 0
        while i < toks.count, toks[i].kind == .comment || toks[i].kind == .lineComment { i += 1 }
        guard word(i) == "CREATE" else { return nil }
        let create = i
        // CREATE [OR REPLACE | OR ALTER] [ALGORITHM=… DEFINER=… SQL SECURITY …] [TEMP] VIEW
        var v = create + 1, depth = 0
        while v < toks.count, !(depth == 0 && word(v) == "VIEW") {
            if toks[v].kind == .open { depth += 1 } else if toks[v].kind == .close { depth -= 1 }
            v += 1
        }
        guard v < toks.count else { return nil }
        var n = v + 1
        if word(n) == "IF", word(n + 1) == "NOT", word(n + 2) == "EXISTS" { n += 3 }
        // The name: parts joined by dots.
        guard n < toks.count, [.word, .quoted].contains(toks[n].kind) else { return nil }
        var nameEnd = n
        while nameEnd + 2 < toks.count, toks[nameEnd + 1].kind == .dot, [.word, .quoted].contains(toks[nameEnd + 2].kind) { nameEnd += 2 }
        // The first AS outside parentheses after the name.
        var a = nameEnd + 1
        depth = 0
        while a < toks.count, !(depth == 0 && word(a) == "AS") {
            if toks[a].kind == .open { depth += 1 } else if toks[a].kind == .close { depth -= 1 }
            a += 1
        }
        guard a < toks.count, a + 1 < toks.count else { return nil }
        // OR REPLACE / OR ALTER: the saving statement says it itself.
        let from = word(create + 1) == "OR" && create + 2 < v ? create + 2 : create
        let clauses = text(spans[from].end, spans[v].start).trimmingCharacters(in: .whitespacesAndNewlines)
        let between = clauses.isEmpty ? " " : " " + clauses + " "
        let midText = text(spans[nameEnd].end, spans[a].start)
        let mid = midText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? " " : " " + midText.trimmingCharacters(in: .whitespacesAndNewlines) + " "
        let body = ViewDefinition.clean(text(spans[a].end, scalars.count))
        guard !body.isEmpty else { return nil }
        return Parts(lead: text(0, spans[create].start), between: between, mid: mid, body: body)
    }

    /// Where each token starts and ends in `sql` (unicode scalar offsets): tokens follow one another with only
    /// whitespace between them. Nil when the text does not line up (it then is not split).
    private static func offsets(_ sql: String, _ toks: [SQLFormatter.Token]) -> [(start: Int, end: Int)]? {
        let c = Array(sql.unicodeScalars)
        var i = 0
        var out: [(start: Int, end: Int)] = []
        for t in toks {
            while i < c.count, CharacterSet.whitespacesAndNewlines.contains(c[i]) { i += 1 }
            let s = Array(t.text.unicodeScalars)
            guard i + s.count <= c.count, Array(c[i..<(i + s.count)]) == s else { return nil }
            out.append((i, i + s.count))
            i += s.count
        }
        return out
    }
}
