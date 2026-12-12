import Foundation

// Pure pieces of structure management (triggers, auto-increment, sequences, identity columns, enum types): the SQL each
// engine takes, and the parsing of what the catalogs return. No connection here: `StructureCatalog` reads, the tabs
// stage what these build.

// MARK: - Triggers

struct TriggerInfo: Identifiable, Equatable, Sendable {
    var name: String
    /// BEFORE, AFTER or INSTEAD OF.
    var timing: String
    /// INSERT, UPDATE, DELETE, TRUNCATE in that order.
    var events: [String]
    /// UPDATE OF these columns (empty: any).
    var updateColumns: [String] = []
    var forEachRow = true
    /// nil where the engine has no switch (MySQL, MariaDB, SQLite).
    var enabled: Bool?
    /// The CREATE TRIGGER statement as the server gives it (or as rebuilt from the catalog for MySQL).
    var definition: String
    /// PostgreSQL: the function it executes (qualified) and its arguments, as written in the definition.
    var function: String = ""
    var functionArgs: String = ""
    var whenClause: String = ""
    /// MySQL, MariaDB, SQLite: the body (`BEGIN … END` or one statement).
    var body: String = ""
    /// nil: can be edited here; otherwise why not (constraint trigger, transition tables, engine).
    var notEditable: String?
    var id: String { name }

    var eventsText: String {
        events.map { $0 == "UPDATE" && !updateColumns.isEmpty ? "UPDATE OF " + updateColumns.joined(separator: ", ") : $0 }
            .joined(separator: " OR ")
    }

    /// What the editor starts from.
    var draft: TriggerDraft {
        TriggerDraft(name: name, timing: timing, events: Set(events), updateColumns: updateColumns, forEachRow: forEachRow,
                     whenClause: whenClause, body: body, function: function, functionArgs: functionArgs)
    }
}

/// What the trigger editor edits.
struct TriggerDraft: Equatable, Sendable {
    var name = ""
    var timing = "BEFORE"
    var events: Set<String> = ["INSERT"]
    var updateColumns: [String] = []
    var forEachRow = true
    /// The condition, without `WHEN (` `)`.
    var whenClause = ""
    var body = ""
    /// PostgreSQL: the function to execute (qualified, as `quoteIdent` writes it) and its arguments.
    var function = ""
    var functionArgs = ""

    static let eventOrder = ["INSERT", "UPDATE", "DELETE", "TRUNCATE"]
    var orderedEvents: [String] { Self.eventOrder.filter { events.contains($0) } }
}

/// A trigger function written in the trigger sheet (PostgreSQL): created before the trigger, in the same save.
struct TriggerFunctionDraft: Equatable, Sendable {
    var schema = "public"
    var name = ""
    var body = "BEGIN\n  -- NEW is the row being written\n  RETURN NEW;\nEND;"
}

enum TriggerSQL {
    /// What each engine lets the editor do.
    struct Abilities: Equatable {
        var create = true
        var multipleEvents = false
        var statementLevel = false
        var instead = false
        var truncate = false
        var updateOf = false
        var when = false
        var rename = false
        var enable = false
    }

    static func abilities(_ kind: DBKind) -> Abilities {
        switch kind {
        case .postgres: return Abilities(create: true, multipleEvents: true, statementLevel: true, instead: true, truncate: true,
                                         updateOf: true, when: true, rename: true, enable: true)
        case .sqlite: return Abilities(create: true, instead: true, updateOf: true, when: true)
        case .mysql, .mariadb: return Abilities(create: true)
        case .sqlserver: return Abilities(create: false, enable: true)
        default: return Abilities(create: false)
        }
    }

    /// Why the draft cannot be saved, or nil.
    static func problem(_ d: TriggerDraft, kind: DBKind) -> String? {
        if d.name.trimmingCharacters(in: .whitespaces).isEmpty { return L("The trigger needs a name.") }
        if d.events.isEmpty { return L("Choose at least one event.") }
        let a = abilities(kind)
        if !a.multipleEvents && d.events.count > 1 { return L("This database takes one event per trigger.") }
        if kind == .postgres {
            if d.function.trimmingCharacters(in: .whitespaces).isEmpty { return L("Choose the trigger function, or write a new one.") }
            if d.timing == "INSTEAD OF" && !d.forEachRow { return L("INSTEAD OF triggers run for each row.") }
            if d.events.contains("TRUNCATE") && d.forEachRow { return L("TRUNCATE triggers run for each statement.") }
        } else if d.body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return L("Write the body of the trigger.")
        }
        return nil
    }

    static func create(_ d: TriggerDraft, table: TableRef, kind: DBKind, dialect: SQLDialect, orReplace: Bool = false,
                       pgVersion: Int = 0) -> String {
        let q = dialect.quoteIdent, on = dialect.qualified(table)
        let name = q(d.name.trimmingCharacters(in: .whitespaces))
        let head = "CREATE " + (orReplace ? "OR REPLACE " : "") + "TRIGGER " + name
        switch kind {
        case .postgres:
            let events = d.orderedEvents.map { e -> String in
                e == "UPDATE" && !d.updateColumns.isEmpty ? "UPDATE OF " + d.updateColumns.map(q).joined(separator: ", ") : e
            }.joined(separator: " OR ")
            var s = "\(head)\n  \(d.timing) \(events) ON \(on)\n  FOR EACH \(d.forEachRow ? "ROW" : "STATEMENT")"
            let w = d.whenClause.trimmingCharacters(in: .whitespacesAndNewlines)
            if !w.isEmpty { s += "\n  WHEN (\(w))" }
            s += "\n  EXECUTE \(pgVersion > 0 && pgVersion < 110000 ? "PROCEDURE" : "FUNCTION") \(d.function)(\(d.functionArgs))"
            return s
        case .sqlite:
            let ev = d.orderedEvents.first ?? "INSERT"
            let events = ev == "UPDATE" && !d.updateColumns.isEmpty ? "UPDATE OF " + d.updateColumns.map(q).joined(separator: ", ") : ev
            var s = "\(head)\n  \(d.timing) \(events) ON \(q(table.name))\n  FOR EACH ROW"
            let w = d.whenClause.trimmingCharacters(in: .whitespacesAndNewlines)
            if !w.isEmpty { s += "\n  WHEN \(w)" }
            return s + "\n" + sqliteBody(d.body)
        default:   // MySQL, MariaDB: one event, for each row, one statement or BEGIN … END
            let ev = d.orderedEvents.first ?? "INSERT"
            return "\(head)\n  \(d.timing) \(ev) ON \(on)\n  FOR EACH ROW\n\(d.body.trimmingCharacters(in: .whitespacesAndNewlines))"
        }
    }

    /// SQLite wants `BEGIN … END` around the statements.
    static func sqliteBody(_ body: String) -> String {
        let b = body.trimmingCharacters(in: .whitespacesAndNewlines)
        let up = b.uppercased()
        if up.hasPrefix("BEGIN") && (up.hasSuffix("END") || up.hasSuffix("END;")) {
            return up.hasSuffix(";") ? String(b.dropLast()) : b
        }
        return "BEGIN\n  " + (b.hasSuffix(";") ? b : b + ";") + "\nEND"
    }

    static func drop(_ name: String, table: TableRef, kind: DBKind, dialect: SQLDialect) -> String {
        let q = dialect.quoteIdent
        switch kind {
        case .postgres: return "DROP TRIGGER \(q(name)) ON \(dialect.qualified(table))"
        case .sqlserver: return "DROP TRIGGER " + (table.schema.map { q($0) + "." } ?? "") + q(name)
        case .mysql, .mariadb: return "DROP TRIGGER " + (table.schema.map { q($0) + "." } ?? "") + q(name)
        default: return "DROP TRIGGER \(q(name))"
        }
    }

    static func setEnabled(_ name: String, _ on: Bool, table: TableRef, kind: DBKind, dialect: SQLDialect) -> String? {
        let q = dialect.quoteIdent
        switch kind {
        case .postgres: return "ALTER TABLE \(dialect.qualified(table)) \(on ? "ENABLE" : "DISABLE") TRIGGER \(q(name))"
        case .sqlserver: return "\(on ? "ENABLE" : "DISABLE") TRIGGER \(q(name)) ON \(dialect.qualified(table))"
        default: return nil
        }
    }

    /// The statements that turn `original` (nil: a new trigger) into `draft`, as one staged change; nil when nothing
    /// changes. MySQL and MariaDB commit trigger DDL by themselves: the change is not transactional there.
    static func save(original: TriggerInfo?, draft: TriggerDraft, table: TableRef, kind: DBKind, dialect: SQLDialect,
                     pgVersion: Int = 0, newFunction: TriggerFunctionDraft? = nil) -> PreparedStatement? {
        var out: [String] = []
        if let f = newFunction, kind == .postgres { out.append(pgFunction(f, dialect: dialect)) }
        let transactional = !(kind == .mysql || kind == .mariadb)
        guard let o = original else {
            out.append(create(draft, table: table, kind: kind, dialect: dialect, pgVersion: pgVersion))
            return PreparedStatement(out.joined(separator: ";\n") + ";", transactional: transactional)
        }
        let renamed = draft.name.trimmingCharacters(in: .whitespaces) != o.name
        var same = draft; same.name = o.name
        let changed = same != o.draft
        guard renamed || changed || !out.isEmpty else { return nil }
        switch kind {
        case .postgres:
            if renamed { out.append("ALTER TRIGGER \(dialect.quoteIdent(o.name)) ON \(dialect.qualified(table)) RENAME TO \(dialect.quoteIdent(draft.name))") }
            if changed {
                if pgVersion >= 140000 {
                    out.append(create(draft, table: table, kind: kind, dialect: dialect, orReplace: true, pgVersion: pgVersion))
                } else {
                    out.append(drop(draft.name, table: table, kind: kind, dialect: dialect))
                    out.append(create(draft, table: table, kind: kind, dialect: dialect, pgVersion: pgVersion))
                }
                // A trigger made again starts enabled: keep it disabled when it was.
                if o.enabled == false, let s = setEnabled(draft.name, false, table: table, kind: kind, dialect: dialect) { out.append(s) }
            }
        case .mariadb where !renamed:
            out.append(create(draft, table: table, kind: kind, dialect: dialect, orReplace: true))
        default:
            if renamed || changed {
                out.append(drop(o.name, table: table, kind: kind, dialect: dialect))
                out.append(create(draft, table: table, kind: kind, dialect: dialect))
            }
        }
        return PreparedStatement(out.joined(separator: ";\n") + ";", transactional: transactional)
    }

    /// `CREATE OR REPLACE FUNCTION … RETURNS trigger` in PL/pgSQL, the body in dollar quotes whose tag it does not hold.
    static func pgFunction(_ f: TriggerFunctionDraft, dialect: SQLDialect) -> String {
        var tag = "$fn$", n = 1
        while f.body.contains(tag) { tag = "$fn\(n)$"; n += 1 }
        let name = (f.schema.isEmpty ? "" : dialect.quoteIdent(f.schema) + ".") + dialect.quoteIdent(f.name.trimmingCharacters(in: .whitespaces))
        return "CREATE OR REPLACE FUNCTION \(name)()\n  RETURNS trigger LANGUAGE plpgsql AS \(tag)\n\(f.body)\n\(tag)"
    }

    // MARK: parsing

    /// From `pg_get_triggerdef`: the WHEN condition (without its parentheses), the function and its arguments.
    static func parsePostgres(definition: String) -> (when: String, function: String, args: String) {
        let s = definition
        var when = ""
        var function = "", args = ""
        // EXECUTE FUNCTION|PROCEDURE name(args) is at the end.
        if let r = s.range(of: " EXECUTE FUNCTION ", options: .backwards) ?? s.range(of: " EXECUTE PROCEDURE ", options: .backwards) {
            let call = String(s[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
            if let open = call.firstIndex(of: "("), call.hasSuffix(")") {
                function = String(call[..<open])
                args = String(call[call.index(after: open)..<call.index(before: call.endIndex)])
            } else { function = call }
            let head = s[..<r.lowerBound]
            if let w = head.range(of: " WHEN (") {
                var cond = String(head[w.upperBound...]).trimmingCharacters(in: .whitespaces)
                if cond.hasSuffix(")") { cond.removeLast() }
                when = cond
            }
        }
        return (when, function, args)
    }

    /// From pg_trigger.tgtype.
    static func pgType(_ t: Int) -> (timing: String, events: [String], row: Bool) {
        let timing = t & 64 != 0 ? "INSTEAD OF" : (t & 2 != 0 ? "BEFORE" : "AFTER")
        var ev: [String] = []
        if t & 4 != 0 { ev.append("INSERT") }
        if t & 16 != 0 { ev.append("UPDATE") }
        if t & 8 != 0 { ev.append("DELETE") }
        if t & 32 != 0 { ev.append("TRUNCATE") }
        return (timing, ev, t & 1 != 0)
    }

    /// A SQLite `CREATE TRIGGER` from sqlite_master: timing, event, UPDATE OF columns, WHEN and body.
    static func parseSQLite(name: String, sql: String) -> TriggerInfo {
        let toks = SQLTokens.scan(sql)
        var info = TriggerInfo(name: name, timing: "BEFORE", events: [], definition: sql)
        var i = 0
        func word(_ k: Int) -> String { k < toks.count ? toks[k].upper : "" }
        // Skip to the trigger name.
        while i < toks.count && word(i) != "TRIGGER" { i += 1 }
        i += 1
        if word(i) == "IF" { i += 3 }
        i += 1
        if word(i) == "." { i += 2 }
        switch word(i) {
        case "BEFORE": info.timing = "BEFORE"; i += 1
        case "AFTER": info.timing = "AFTER"; i += 1
        case "INSTEAD": info.timing = "INSTEAD OF"; i += 2
        default: info.timing = "BEFORE"
        }
        let ev = word(i)
        info.events = [ev]
        i += 1
        if ev == "UPDATE" && word(i) == "OF" {
            i += 1
            while i < toks.count && word(i) != "ON" {
                if toks[i].text != "," { info.updateColumns.append(toks[i].identifier) }
                i += 1
            }
        }
        // ON table [FOR EACH ROW] [WHEN expr] BEGIN
        while i < toks.count && word(i) != "BEGIN" && word(i) != "WHEN" { i += 1 }
        if word(i) == "WHEN", i + 1 < toks.count {
            let start = toks[i + 1].start
            var j = i + 1
            while j < toks.count && word(j) != "BEGIN" { j += 1 }
            if j < toks.count {
                info.whenClause = sql.utf16Slice(start, toks[j].start).trimmingCharacters(in: .whitespacesAndNewlines)
                i = j
            }
        }
        if i < toks.count { info.body = sql.utf16Slice(toks[i].start, sql.utf16.count).trimmingCharacters(in: .whitespacesAndNewlines) }
        return info
    }
}

/// A small SQL tokenizer for parsing what catalogs return (not a validator): words, quoted identifiers, literals,
/// punctuation; comments skipped.
struct SQLTokens {
    struct Token { var text: String; var start: Int; var quoted: Bool
        var upper: String { quoted ? "" : text.uppercased() }
        /// The identifier without its quotes.
        var identifier: String {
            guard quoted, let f = text.first else { return text }
            let close: Character = f == "[" ? "]" : f
            return String(text.dropFirst().dropLast()).replacingOccurrences(of: String(close) + String(close), with: String(close))
        }
    }

    static func scan(_ s: String) -> [Token] {
        let u = Array(s.utf16)
        var out: [Token] = []
        var i = 0
        func isWord(_ c: UInt16) -> Bool { (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 || c >= 0x80 }
        while i < u.count {
            let c = u[i]
            if c <= 32 { i += 1; continue }
            if c == 45, i + 1 < u.count, u[i + 1] == 45 { while i < u.count && u[i] != 10 { i += 1 }; continue }
            if c == 47, i + 1 < u.count, u[i + 1] == 42 {
                i += 2
                while i + 1 < u.count && !(u[i] == 42 && u[i + 1] == 47) { i += 1 }
                i += 2; continue
            }
            if c == 34 || c == 96 || c == 39 || c == 91 {
                let close: UInt16 = c == 91 ? 93 : c
                var j = i + 1
                while j < u.count {
                    if u[j] == close { if j + 1 < u.count && u[j + 1] == close { j += 2; continue }; break }
                    j += 1
                }
                let end = min(j + 1, u.count)
                out.append(Token(text: String(decoding: u[i..<end], as: UTF16.self), start: i, quoted: c != 39))
                i = end; continue
            }
            if isWord(c) {
                var j = i
                while j < u.count && isWord(u[j]) { j += 1 }
                out.append(Token(text: String(decoding: u[i..<j], as: UTF16.self), start: i, quoted: false))
                i = j; continue
            }
            out.append(Token(text: String(decoding: [c], as: UTF16.self), start: i, quoted: false))
            i += 1
        }
        return out
    }
}

extension String {
    /// The text between two UTF-16 offsets.
    func utf16Slice(_ a: Int, _ b: Int) -> String {
        let u = Array(utf16)
        let lo = max(0, min(a, u.count)), hi = max(lo, min(b, u.count))
        return String(decoding: u[lo..<hi], as: UTF16.self)
    }
}

// MARK: - Sequences, identity, auto-increment

/// A PostgreSQL sequence's settings. `next` is the value the next nextval() returns.
struct SequenceOptions: Equatable, Sendable {
    var dataType = "bigint"
    var increment: Int64 = 1
    var minValue: Int64 = 1
    var maxValue: Int64 = Int64.max
    var start: Int64 = 1
    var cache: Int64 = 1
    var cycle = false
    var next: Int64 = 1
}

struct SequenceInfo: Identifiable, Equatable, Sendable {
    var schema: String
    var name: String
    var options: SequenceOptions
    /// "table.column" when a column owns it (serial or identity).
    var ownedBy: String?
    /// The owner is an identity column: change it through the column.
    var identity = false
    var id: String { schema + "." + name }
}

enum SequenceSQL {
    static func qualified(_ schema: String, _ name: String, _ d: SQLDialect) -> String {
        (schema.isEmpty ? "" : d.quoteIdent(schema) + ".") + d.quoteIdent(name)
    }

    /// The largest value of a sequence type (its default MAXVALUE).
    static func typeMax(_ type: String) -> Int64 {
        switch type { case "smallint": return Int64(Int16.max); case "integer": return Int64(Int32.max); default: return Int64.max }
    }

    /// The clauses that turn `old` into `new` (only those that change): `INCREMENT BY 2 RESTART WITH 10`. Creating,
    /// `old` is nil and the server's defaults are left out.
    static func clauses(from old: SequenceOptions?, to new: SequenceOptions, create: Bool) -> [String] {
        let base = old ?? SequenceOptions(dataType: "bigint", increment: 1, minValue: 1, maxValue: typeMax(new.dataType),
                                          start: 1, cache: 1, cycle: false, next: 1)
        var c: [String] = []
        if base.dataType != new.dataType { c.append("AS \(new.dataType)") }
        if base.increment != new.increment { c.append("INCREMENT BY \(new.increment)") }
        if base.minValue != new.minValue { c.append("MINVALUE \(new.minValue)") }
        if base.maxValue != new.maxValue { c.append("MAXVALUE \(new.maxValue)") }
        if create { c.append("START WITH \(new.next)") } else if base.next != new.next { c.append("RESTART WITH \(new.next)") }
        if base.cache != new.cache { c.append("CACHE \(new.cache)") }
        if base.cycle != new.cycle { c.append(new.cycle ? "CYCLE" : "NO CYCLE") }
        return c
    }

    static func create(schema: String, name: String, _ o: SequenceOptions, dialect: SQLDialect) -> String {
        let c = clauses(from: nil, to: o, create: true)
        return "CREATE SEQUENCE \(qualified(schema, name, dialect))" + (c.isEmpty ? "" : "\n  " + c.joined(separator: "\n  "))
    }

    /// nil when nothing changes. A rename comes after the other changes (they name the sequence as it is).
    static func alter(schema: String, name: String, from old: SequenceOptions, to new: SequenceOptions, newName: String? = nil,
                      dialect: SQLDialect) -> String? {
        var out: [String] = []
        let c = clauses(from: old, to: new, create: false)
        if !c.isEmpty { out.append("ALTER SEQUENCE \(qualified(schema, name, dialect)) " + c.joined(separator: " ")) }
        if let n = newName?.trimmingCharacters(in: .whitespaces), !n.isEmpty, n != name {
            out.append("ALTER SEQUENCE \(qualified(schema, name, dialect)) RENAME TO \(dialect.quoteIdent(n))")
        }
        return out.isEmpty ? nil : out.joined(separator: ";\n") + ";"
    }

    static func drop(schema: String, name: String, dialect: SQLDialect) -> String {
        "DROP SEQUENCE \(qualified(schema, name, dialect));"
    }

    static func problem(_ o: SequenceOptions) -> String? {
        if o.increment == 0 { return L("The increment cannot be 0.") }
        if o.minValue >= o.maxValue { return L("The minimum must be below the maximum.") }
        if o.next < o.minValue || o.next > o.maxValue { return L("The next value must be between the minimum and the maximum.") }
        return nil
    }
}

/// PostgreSQL identity columns.
enum IdentitySQL {
    enum Kind: String, CaseIterable, Sendable { case always = "ALWAYS", byDefault = "BY DEFAULT" }

    static func kind(extra: String) -> Kind? {
        if extra.contains("GENERATED ALWAYS AS IDENTITY") { return .always }
        if extra.contains("GENERATED BY DEFAULT AS IDENTITY") { return .byDefault }
        return nil
    }

    /// A nullable column is made NOT NULL first (an identity column cannot hold nulls).
    static func add(table: TableRef, column: String, kind: Kind, start: Int64?, nullable: Bool, dialect: SQLDialect) -> String {
        let col = dialect.quoteIdent(column)
        var parts: [String] = []
        if nullable { parts.append("ALTER COLUMN \(col) SET NOT NULL") }
        parts.append("ALTER COLUMN \(col) ADD GENERATED \(kind.rawValue) AS IDENTITY" + (start.map { " (START WITH \($0))" } ?? ""))
        return "ALTER TABLE \(dialect.qualified(table))\n  " + parts.joined(separator: ",\n  ") + ";"
    }

    static func drop(table: TableRef, column: String, dialect: SQLDialect) -> String {
        "ALTER TABLE \(dialect.qualified(table)) ALTER COLUMN \(dialect.quoteIdent(column)) DROP IDENTITY;"
    }

    /// Kind and sequence settings of an identity column, through the column (not ALTER SEQUENCE).
    static func alter(table: TableRef, column: String, kindFrom: Kind, kindTo: Kind, from old: SequenceOptions, to new: SequenceOptions,
                      dialect: SQLDialect) -> String? {
        var c: [String] = []
        if kindFrom != kindTo { c.append("SET GENERATED \(kindTo.rawValue)") }
        if old.increment != new.increment { c.append("SET INCREMENT BY \(new.increment)") }
        if old.minValue != new.minValue { c.append("SET MINVALUE \(new.minValue)") }
        if old.maxValue != new.maxValue { c.append("SET MAXVALUE \(new.maxValue)") }
        if old.cache != new.cache { c.append("SET CACHE \(new.cache)") }
        if old.cycle != new.cycle { c.append(new.cycle ? "SET CYCLE" : "SET NO CYCLE") }
        if old.next != new.next { c.append("RESTART WITH \(new.next)") }
        guard !c.isEmpty else { return nil }
        return "ALTER TABLE \(dialect.qualified(table)) ALTER COLUMN \(dialect.quoteIdent(column)) " + c.joined(separator: " ") + ";"
    }
}

/// MySQL and MariaDB AUTO_INCREMENT; SQLite's sqlite_sequence.
enum AutoIncrementSQL {
    /// `AUTO_INCREMENT=n` of SHOW CREATE TABLE (the information_schema value may be a cached one). nil: the table has
    /// none written, which means 1.
    static func mysqlNext(fromCreate s: String) -> Int64? {
        guard let close = s.range(of: ")", options: .backwards) else { return nil }
        let tail = s[close.upperBound...]
        guard let r = tail.range(of: "AUTO_INCREMENT=") else { return nil }
        let digits = tail[r.upperBound...].prefix { $0.isNumber }
        return Int64(digits)
    }

    /// The column's line in SHOW CREATE TABLE, without the comma at its end.
    static func mysqlColumnLine(fromCreate s: String, column: String) -> String? {
        let head = "`" + column.replacingOccurrences(of: "`", with: "``") + "` "
        for raw in s.components(separatedBy: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix(head) { return line.hasSuffix(",") ? String(line.dropLast()) : line }
        }
        return nil
    }

    /// The column definition with AUTO_INCREMENT added or taken out (outside quotes). Adding takes out a DEFAULT (an
    /// auto-increment column has none) and puts the word before COMMENT.
    static func mysqlColumnLine(_ line: String, autoIncrement on: Bool) -> String {
        let toks = SQLTokens.scan(line)
        // Work on ranges of the original string.
        var remove: [Range<Int>] = []
        var insertAt: Int?
        let n = toks.count
        var i = 0
        while i < n {
            let w = toks[i].upper
            if w == "AUTO_INCREMENT" { remove.append(spanWithSpace(line, toks[i].start, toks[i].start + toks[i].text.utf16.count)) }
            if on && w == "DEFAULT", i + 1 < n {
                var j = i + 1
                // DEFAULT value: a literal, a word, a signed number, or a parenthesised expression.
                if toks[j].text == "-" || toks[j].text == "+" { j += 1 }
                if j < n && toks[j].text == "(" {
                    var depth = 0
                    while j < n { if toks[j].text == "(" { depth += 1 } else if toks[j].text == ")" { depth -= 1; if depth == 0 { break } }; j += 1 }
                } else if j + 1 < n && toks[j + 1].text == "(" {   // a function call: CURRENT_TIMESTAMP(3)
                    j += 1
                    var depth = 0
                    while j < n { if toks[j].text == "(" { depth += 1 } else if toks[j].text == ")" { depth -= 1; if depth == 0 { break } }; j += 1 }
                } else if j + 2 < n && toks[j + 1].text == "." { j += 2 }   // 1.5
                let end = j < n ? toks[j].start + toks[j].text.utf16.count : line.utf16.count
                remove.append(spanWithSpace(line, toks[i].start, end))
                i = j + 1
                continue
            }
            if on && insertAt == nil && w == "COMMENT" { insertAt = toks[i].start }
            i += 1
        }
        // Apply removals from the end.
        var u = Array(line.utf16)
        var at = insertAt
        for r in remove.sorted(by: { $0.lowerBound > $1.lowerBound }) {
            u.removeSubrange(r)
            if let a = at, a >= r.upperBound { at = a - r.count }
        }
        var s = String(decoding: u, as: UTF16.self).trimmingCharacters(in: .whitespaces)
        if on {
            if let a = at {
                let uu = Array(s.utf16)
                let pos = min(a, uu.count)
                s = String(decoding: uu[..<pos], as: UTF16.self).trimmingCharacters(in: .whitespaces) + " AUTO_INCREMENT "
                    + String(decoding: uu[pos...], as: UTF16.self).trimmingCharacters(in: .whitespaces)
            } else { s += " AUTO_INCREMENT" }
        }
        return s
    }

    private static func spanWithSpace(_ line: String, _ a: Int, _ b: Int) -> Range<Int> {
        let u = Array(line.utf16)
        var lo = a
        while lo > 0 && u[lo - 1] == 32 { lo -= 1 }
        return lo..<b
    }

    static func mysqlModify(table: TableRef, line: String, dialect: SQLDialect) -> String {
        "ALTER TABLE \(dialect.qualified(table)) MODIFY COLUMN \(line);"
    }

    static func mysqlSetNext(table: TableRef, _ n: Int64, dialect: SQLDialect) -> String {
        "ALTER TABLE \(dialect.qualified(table)) AUTO_INCREMENT = \(n);"
    }

    /// Whether a SQLite CREATE TABLE has the AUTOINCREMENT keyword (outside quotes and comments).
    static func sqliteHasAutoincrement(_ createSQL: String) -> Bool {
        SQLTokens.scan(createSQL).contains { $0.upper == "AUTOINCREMENT" }
    }

    /// SQLite hands out max(seq, largest rowid) + 1: `seq` is set to the value before the next one.
    static func sqliteSetNext(table: String, _ n: Int64, rowExists: Bool, dialect: SQLDialect) -> String {
        let name = dialect.literal(table)
        return rowExists ? "UPDATE sqlite_sequence SET seq = \(n - 1) WHERE name = \(name);"
                         : "INSERT INTO sqlite_sequence (name, seq) VALUES (\(name), \(n - 1));"
    }

    /// The warning shown (not blocking) when the next value would not be above what the column holds.
    static func lowWarning(next: Int64, max: Int64?) -> String? {
        guard let m = max, next <= m else { return nil }
        return String(format: L("The column already holds %@: a next value of %@ or less may collide with existing rows (MySQL, MariaDB and SQLite move it above the largest value by themselves)."),
                      String(m), String(next))
    }
}

// MARK: - Enum types

struct EnumTypeInfo: Identifiable, Equatable, Sendable {
    var schema: String
    var name: String
    var labels: [String]
    /// "table.column" of every column that uses it (or an array of it).
    var usedBy: [String] = []
    var id: String { schema + "." + name }
}

enum EnumSQL {
    static func qualified(_ schema: String, _ name: String, _ d: SQLDialect) -> String { SequenceSQL.qualified(schema, name, d) }

    static func create(schema: String, name: String, labels: [String], dialect: SQLDialect) -> String {
        "CREATE TYPE \(qualified(schema, name, dialect)) AS ENUM (" + labels.map { dialect.literal($0) }.joined(separator: ", ") + ");"
    }

    enum Position: Equatable, Sendable { case end, before(String), after(String) }

    /// Runs first, on its own (see `PendingChange.runsFirst`).
    static func addValue(schema: String, name: String, label: String, at p: Position, dialect: SQLDialect) -> PreparedStatement {
        var s = "ALTER TYPE \(qualified(schema, name, dialect)) ADD VALUE \(dialect.literal(label))"
        switch p {
        case .end: break
        case .before(let l): s += " BEFORE \(dialect.literal(l))"
        case .after(let l): s += " AFTER \(dialect.literal(l))"
        }
        return PreparedStatement(s + ";", runsFirst: true)
    }

    static func renameValue(schema: String, name: String, from: String, to: String, dialect: SQLDialect) -> String {
        "ALTER TYPE \(qualified(schema, name, dialect)) RENAME VALUE \(dialect.literal(from)) TO \(dialect.literal(to));"
    }

    static func rename(schema: String, name: String, to: String, dialect: SQLDialect) -> String {
        "ALTER TYPE \(qualified(schema, name, dialect)) RENAME TO \(dialect.quoteIdent(to));"
    }

    /// No CASCADE: a type in use is refused by the server, whose message is shown as it is.
    static func drop(schema: String, name: String, dialect: SQLDialect) -> String {
        "DROP TYPE \(qualified(schema, name, dialect));"
    }

    static func labelProblem(_ label: String, existing: [String]) -> String? {
        if label.isEmpty { return L("A value cannot be empty.") }
        if label.utf8.count > 63 { return L("PostgreSQL takes values of at most 63 bytes.") }
        if existing.contains(label) { return String(format: L("“%@” is already a value of this type."), label) }
        return nil
    }

    // MySQL / MariaDB ENUM columns

    /// The labels of `enum('a','b''c')` (COLUMN_TYPE), or nil when the type is not an enum.
    static func mysqlLabels(_ type: String) -> [String]? {
        let t = type.trimmingCharacters(in: .whitespaces)
        guard t.lowercased().hasPrefix("enum("), t.hasSuffix(")") else { return nil }
        let inner = Array(t.dropFirst(5).dropLast())
        var out: [String] = [], cur = "", inQ = false, i = 0
        while i < inner.count {
            let c = inner[i]
            if inQ {
                if c == "\\", i + 1 < inner.count { cur.append(inner[i + 1]); i += 2; continue }
                if c == "'" {
                    if i + 1 < inner.count && inner[i + 1] == "'" { cur.append("'"); i += 2; continue }
                    inQ = false; out.append(cur); cur = ""
                } else { cur.append(c) }
            } else if c == "'" { inQ = true }
            i += 1
        }
        return out
    }

    static func mysqlType(_ labels: [String]) -> String {
        "enum(" + labels.map { "'" + $0.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "''") + "'" }.joined(separator: ",") + ")"
    }

    /// The column's SHOW CREATE TABLE line with its enum(...) replaced.
    static func mysqlColumnLine(_ line: String, labels: [String]) -> String? {
        let toks = SQLTokens.scan(line)
        guard let i = toks.firstIndex(where: { $0.upper == "ENUM" }), i + 1 < toks.count, toks[i + 1].text == "(" else { return nil }
        var j = i + 1, depth = 0
        while j < toks.count {
            if toks[j].text == "(" { depth += 1 } else if toks[j].text == ")" { depth -= 1; if depth == 0 { break } }
            j += 1
        }
        guard j < toks.count else { return nil }
        return line.utf16Slice(0, toks[i].start) + mysqlType(labels) + line.utf16Slice(toks[j].start + 1, line.utf16.count)
    }
}
