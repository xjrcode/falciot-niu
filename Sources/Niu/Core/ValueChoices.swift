import Foundation

/// Boolean columns: which declared types are booleans on each engine, how a stored value reads, and the literal an edit
/// writes. PostgreSQL `boolean` (the server sends `t` / `f`), MySQL and MariaDB `tinyint(1)` / `BOOL` / `BOOLEAN`
/// (stored as tinyint(1)), SQL Server `bit`, SQLite a declared type containing BOOL. Pure: tested.
enum BoolColumn {
    static func isBoolean(type: String, kind: DBKind) -> Bool {
        let t = type.lowercased().trimmingCharacters(in: .whitespaces)
        switch kind {
        case .postgres: return t == "boolean" || t == "bool"
        case .mysql, .mariadb:
            return t == "bool" || t == "boolean" || t.hasPrefix("tinyint(1)")
        case .sqlserver: return t == "bit"
        case .sqlite: return t.contains("bool")
        default: return false
        }
    }

    /// The truth a stored value reads as: t / true / 1 / yes / on, f / false / 0 / no / off (case ignored); nil for
    /// anything else (a tinyint(1) holding 7 is left as it is).
    static func truth(_ v: String?) -> Bool? {
        guard let v else { return nil }
        switch v.trimmingCharacters(in: .whitespaces).lowercased() {
        case "t", "true", "1", "yes", "on": return true
        case "f", "false", "0", "no", "off": return false
        default: return nil
        }
    }

    /// What an edit writes: the engine's own spelling (PostgreSQL's `t` / `f`, as it sends them, so choosing the
    /// value a cell already has stages nothing), 1 / 0 elsewhere.
    static func literal(_ b: Bool, kind: DBKind) -> String {
        kind == .postgres ? (b ? "t" : "f") : (b ? "1" : "0")
    }

    /// How a cell shows it: TRUE / FALSE; nil when the value is not a truth (shown as it is).
    static func display(_ v: String?) -> String? { truth(v).map { $0 ? "TRUE" : "FALSE" } }
}

/// One entry of a cell's value list: a value, NULL, DEFAULT, or "Manage values…".
struct ValueChoice: Equatable, Identifiable {
    enum Kind: Equatable { case value, null, defaultValue, manage }
    var title: String
    var value: Cell
    var kind: Kind
    var id: String { "\(kind)|\(title)" }
}

/// The value list of an enum or boolean cell (the grid's dropdown, the Row panel's field). Pure: tested.
enum ValueChoices {
    /// The enum's labels in order, then NULL (nullable columns), DEFAULT (when it has one), and "Manage values…".
    static func forEnum(_ labels: [String], nullable: Bool, hasDefault: Bool, manage: Bool) -> [ValueChoice] {
        labels.map { ValueChoice(title: $0, value: $0, kind: .value) } + specials(nullable: nullable, hasDefault: hasDefault)
            + (manage ? [ValueChoice(title: L("Manage values…"), value: nil, kind: .manage)] : [])
    }

    /// TRUE, FALSE, then NULL and DEFAULT when they are valid.
    static func forBoolean(kind: DBKind, nullable: Bool, hasDefault: Bool) -> [ValueChoice] {
        [ValueChoice(title: "TRUE", value: BoolColumn.literal(true, kind: kind), kind: .value),
         ValueChoice(title: "FALSE", value: BoolColumn.literal(false, kind: kind), kind: .value)]
            + specials(nullable: nullable, hasDefault: hasDefault)
    }

    private static func specials(nullable: Bool, hasDefault: Bool) -> [ValueChoice] {
        (nullable ? [ValueChoice(title: "NULL", value: nil, kind: .null)] : [])
            + (hasDefault ? [ValueChoice(title: "DEFAULT", value: nil, kind: .defaultValue)] : [])
    }

    /// Typing filters the list: the entries whose title contains the text (case and accents ignored), those that
    /// start with it first; "Manage values…" always stays at the end.
    static func filter(_ list: [ValueChoice], _ query: String) -> [ValueChoice] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return list }
        let opts: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        let hits = list.filter { $0.kind != .manage && $0.title.range(of: q, options: opts) != nil }
        let starts = hits.filter { $0.title.range(of: q, options: opts.union(.anchored)) != nil }
        return starts + hits.filter { !starts.contains($0) } + list.filter { $0.kind == .manage }
    }

    /// A key typed on a focused boolean cell: t / f / n pick TRUE / FALSE / NULL (NULL only when valid); space toggles
    /// (NULL and anything else become TRUE). Nil: the key does nothing.
    static func booleanKey(_ key: String, current: Cell, kind: DBKind, nullable: Bool) -> ValueChoice? {
        let all = forBoolean(kind: kind, nullable: nullable, hasDefault: false)
        switch key.lowercased() {
        case "t": return all[0]
        case "f": return all[1]
        case "n": return nullable ? all[2] : nil
        case " ": return BoolColumn.truth(current) == true ? all[1] : all[0]
        default: return nil
        }
    }
}

/// PostgreSQL's invalid_text_representation (SQLSTATE 22P02) for an enum: the type and its labels, found in the
/// catalog, whatever the server's language. Identifiers are not translated, so the enum types whose name is one of
/// the message's words — outside the quoted value ("…", «…», “…”, which is the rejected input) — are the candidates;
/// the longest name wins. Pure parts tested; the query runs as an app query.
enum EnumErrorHint {
    static let sqlState = "22P02"

    /// The message without its quoted parts (the rejected value must not match a type's name).
    static func unquoted(_ message: String) -> String {
        message.replacingOccurrences(of: #""[^"]*"|«[^»]*»|“[^”]*”"#, with: " ", options: .regularExpression)
    }

    /// The identifier-like words of the unquoted message, each once, in order (schema.name gives both parts).
    static func words(_ message: String) -> [String] {
        var seen = Set<String>(), out: [String] = []
        for w in unquoted(message).split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == "$") }) {
            let s = String(w)
            if seen.insert(s).inserted { out.append(s) }
        }
        return out
    }

    /// The enum type named in `message` and its labels joined by ", " (one row: type, labels; no row when no enum
    /// type's name is a word of it). Nil when the message has no words.
    static func labelsSQL(message: String) -> String? {
        let w = words(message).prefix(200)
        guard !w.isEmpty else { return nil }
        return """
        SELECT format_type(t.oid, NULL), string_agg(e.enumlabel, ', ' ORDER BY e.enumsortorder)
        FROM pg_type t JOIN pg_enum e ON e.enumtypid = t.oid
        WHERE t.typname::text IN (\(w.map { SQLDialect.postgres.literal($0) }.joined(separator: ", ")))
        GROUP BY t.oid, t.typname ORDER BY length(t.typname) DESC, pg_type_is_visible(t.oid) DESC LIMIT 1
        """
    }
}
