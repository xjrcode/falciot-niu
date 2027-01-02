import FalciotBusinessCentral
import Foundation

// Filters of a table tab, typed SQL literals, and the small value helpers the grid and the row detail use (NULL,
// DEFAULT, empty string, JSON pretty-print and minify). Pure: no AppKit, no driver; the self-test runs every rule.

// MARK: - Column types

/// What kind of value a column holds, from its type name, as far as literals and checks need to know.
enum SQLTypeClass: String, Sendable, Equatable {
    case integer, decimal, float, boolean, date, timestamp, time, uuid, json, binary, text, other

    var isNumber: Bool { self == .integer || self == .decimal || self == .float }
    /// Compared as text: an empty value means the empty string.
    var isTextLike: Bool { self == .text || self == .other }

    static func of(_ typeName: String, dialect: SQLDialect) -> SQLTypeClass {
        let t = typeName.lowercased().trimmingCharacters(in: .whitespaces)
        if t.isEmpty { return .other }
        if t.hasSuffix("[]") || t.hasPrefix("_") || t.hasPrefix("array") || t.hasPrefix("struct") || t.hasPrefix("record") { return .other }
        var base = t
        if let p = base.firstIndex(of: "(") { base = String(base[..<p]) }
        base = base.replacingOccurrences(of: " unsigned", with: "").replacingOccurrences(of: " zerofill", with: "")
            .trimmingCharacters(in: .whitespaces)
        if dialect == .sqlite {
            // SQLite's affinity rules (section 3.1 of its datatype page), plus the names people give dates.
            if base.contains("int") { return .integer }
            if base.contains("char") || base.contains("clob") || base.contains("text") { return .text }
            if base.contains("blob") { return .binary }
            if base.contains("real") || base.contains("floa") || base.contains("doub") { return .float }
            if base == "uuid" { return .text }
            if base == "json" { return .json }
            if base.contains("date") || base.contains("time") || base.contains("bool") { return .other }
            return .decimal
        }
        switch base {
        case "smallint", "integer", "int", "bigint", "int2", "int4", "int8", "tinyint", "mediumint", "serial", "bigserial",
             "smallserial", "int64", "oid", "year":
            return .integer
        case "decimal", "numeric", "dec", "number", "bignumeric", "bigdecimal", "smallmoney":
            return .decimal
        case "real", "float", "double", "double precision", "float4", "float8", "float64":
            return .float
        case "bool", "boolean":
            return .boolean
        case "bit":
            if dialect == .sqlserver { return .boolean }
            return dialect == .mysql ? .binary : .other
        case "date":
            return .date
        case "timestamp", "timestamptz", "timestamp with time zone", "timestamp without time zone", "datetime", "datetime2",
             "smalldatetime", "datetimeoffset":
            return .timestamp
        case "time", "timetz", "time with time zone", "time without time zone":
            return .time
        case "uuid", "uniqueidentifier":
            return .uuid
        case "json", "jsonb":
            return .json
        case "bytea", "blob", "tinyblob", "mediumblob", "longblob", "binary", "varbinary", "image", "bytes":
            return .binary
        case "text", "varchar", "char", "character varying", "character", "nvarchar", "nchar", "ntext", "string", "clob",
             "bpchar", "name", "citext", "tinytext", "mediumtext", "longtext", "enum", "set", "xml", "sysname":
            return .text
        default:
            return .other
        }
    }
}

// MARK: - Typed literals

/// A value that does not read as its column's type: shown next to the filter row or with the import row.
struct ValueProblem: LocalizedError, Equatable {
    let message: String
    var errorDescription: String? { message }
}

enum SQLValue {
    /// Options of a conversion. `strict` (filters): dates, times and bytes are checked here; off (imports), dates and times are left
    /// to the server and bytes not written in hex are sent as text.
    struct Options: Sendable, Equatable {
        var decimalComma = false
        var strict = true
    }

    static func isInteger(_ s: String) -> Bool {
        var u = Substring(s)
        if u.first == "+" || u.first == "-" { u = u.dropFirst() }
        return !u.isEmpty && u.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// `1 234,5` / `1.234,5` → `1234.5` when the decimal separator is a comma; otherwise only spaces go.
    static func normalisedNumber(_ s: String, decimalComma: Bool) -> String {
        var t = s.trimmingCharacters(in: .whitespaces)
        if decimalComma {
            t = t.replacingOccurrences(of: ".", with: "").replacingOccurrences(of: ",", with: ".")
        }
        t = t.replacingOccurrences(of: "\u{00A0}", with: "").replacingOccurrences(of: " ", with: "")
        if t.hasPrefix("+") { t.removeFirst() }
        return t
    }

    static func boolValue(_ s: String) -> Bool? {
        switch s.trimmingCharacters(in: .whitespaces).lowercased() {
        case "true", "t", "yes", "y", "1", "on": return true
        case "false", "f", "no", "n", "0", "off": return false
        default: return nil
        }
    }

    private static func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: pattern, options: .regularExpression) != nil
    }

    static func isDate(_ s: String) -> Bool { matches(s, #"^\d{4}-\d{2}-\d{2}$"#) }
    static func isTimestamp(_ s: String) -> Bool {
        matches(s, #"^\d{4}-\d{2}-\d{2}([ T]\d{2}:\d{2}(:\d{2}(\.\d{1,9})?)?)?\s*(Z|[+-]\d{2}(:?\d{2})?)?$"#)
    }
    static func isTime(_ s: String) -> Bool { matches(s, #"^\d{1,2}:\d{2}(:\d{2}(\.\d{1,9})?)?\s*(Z|[+-]\d{2}(:?\d{2})?)?$"#) }
    /// `2024-01-31T10:00:00Z`, a moment as MongoDB's dates show.
    static func isISOMoment(_ s: String) -> Bool { matches(s, #"^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(\.\d{1,9})?Z$"#) }
    static func isUUID(_ s: String) -> Bool {
        matches(s, #"^\{?[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\}?$"#)
    }

    /// The hex digits of `0x…` or `\x…`, or nil when `s` is not written that way.
    static func hexDigits(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard t.hasPrefix("0x") || t.hasPrefix("0X") || t.hasPrefix("\\x") else { return nil }
        let h = t.dropFirst(2)
        guard h.count % 2 == 0, h.allSatisfy(\.isHexDigit) else { return nil }
        return String(h)
    }

    static func isJSON(_ s: String) -> Bool {
        guard let d = s.data(using: .utf8) else { return false }
        return (try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed])) != nil
    }

    static func binaryLiteral(hex: String, dialect: SQLDialect) -> String {
        let h = hex.uppercased()
        switch dialect {
        case .postgres: return "decode('\(h)', 'hex')"
        case .mysql, .sqlite: return "X'\(h)'"
        case .sqlserver: return "0x" + h
        case .bigquery: return "FROM_HEX('\(h)')"
        }
    }

    /// The SQL literal of `raw` for a column of class `type` (and type name `typeName`, which BigQuery's typed
    /// literals need). Throws a `ValueProblem` when the text does not read as that type.
    static func literal(_ raw: String, type: SQLTypeClass, typeName: String = "", dialect: SQLDialect, options: Options = Options()) throws -> String {
        let s = raw.trimmingCharacters(in: .whitespaces)
        switch type {
        case .integer:
            let n = normalisedNumber(raw, decimalComma: false)
            guard isInteger(n) else { throw ValueProblem(message: String(format: L("“%@” is not a whole number."), raw)) }
            return n
        case .decimal, .float:
            let n = normalisedNumber(raw, decimalComma: options.decimalComma)
            if DumpLiteral.isPlainNumber(n) {
                if DumpLiteral.isNegativeZero(n) && (dialect == .postgres || dialect == .mysql) { return dialect.literal(n) }
                return n
            }
            if type == .float, ["nan", "infinity", "-infinity", "inf", "-inf"].contains(n.lowercased()) {
                let word = n.lowercased() == "nan" ? "NaN" : (n.hasPrefix("-") ? "-Infinity" : "Infinity")
                switch dialect {
                case .postgres: return "'\(word)'"
                case .bigquery: return "CAST('\(word == "Infinity" ? "inf" : word == "-Infinity" ? "-inf" : "NaN")' AS FLOAT64)"
                default: throw ValueProblem(message: String(format: L("%@ has no “%@”."), dialectTitle(dialect), raw))
                }
            }
            throw ValueProblem(message: String(format: L("“%@” is not a number."), raw))
        case .boolean:
            guard let b = boolValue(raw) else { throw ValueProblem(message: String(format: L("“%@” is not true or false."), raw)) }
            switch dialect {
            case .postgres, .bigquery: return b ? "TRUE" : "FALSE"
            case .mysql, .sqlite, .sqlserver: return b ? "1" : "0"
            }
        case .date:
            if options.strict && !isDate(s) && !(dialect == .postgres && ["infinity", "-infinity"].contains(s.lowercased())) {
                throw ValueProblem(message: String(format: L("“%@” is not a date (yyyy-mm-dd)."), raw))
            }
            return dialect == .bigquery ? "DATE " + dialect.literal(s) : dialect.literal(s)
        case .timestamp:
            if options.strict && !isTimestamp(s) && !(dialect == .postgres && ["infinity", "-infinity"].contains(s.lowercased())) {
                throw ValueProblem(message: String(format: L("“%@” is not a date and time (yyyy-mm-dd hh:mm:ss)."), raw))
            }
            if dialect == .bigquery {
                return (typeName.lowercased().hasPrefix("datetime") ? "DATETIME " : "TIMESTAMP ") + dialect.literal(s)
            }
            return dialect.literal(s)
        case .time:
            if options.strict && !isTime(s) { throw ValueProblem(message: String(format: L("“%@” is not a time (hh:mm:ss)."), raw)) }
            return dialect == .bigquery ? "TIME " + dialect.literal(s) : dialect.literal(s)
        case .uuid:
            guard isUUID(s) else { throw ValueProblem(message: String(format: L("“%@” is not a UUID."), raw)) }
            return dialect.literal(s)
        case .json:
            guard isJSON(raw) else { throw ValueProblem(message: String(format: L("“%@” is not valid JSON."), String(raw.prefix(80)))) }
            return dialect == .bigquery ? "JSON " + dialect.literal(raw) : dialect.literal(raw)
        case .binary:
            if let h = hexDigits(raw) { return binaryLiteral(hex: h, dialect: dialect) }
            if options.strict { throw ValueProblem(message: String(format: L("Write the bytes of “%@” in hex: 0x…"), String(raw.prefix(40)))) }
            return dialect == .bigquery ? "CAST(\(dialect.literal(raw)) AS BYTES)" : dialect.literal(raw)
        case .text, .other:
            return dialect.literal(raw)
        }
    }

    static func dialectTitle(_ d: SQLDialect) -> String {
        switch d {
        case .postgres: return "PostgreSQL"
        case .mysql: return "MySQL"
        case .sqlserver: return "SQL Server"
        case .sqlite: return "SQLite"
        case .bigquery: return "BigQuery"
        }
    }
}

// MARK: - Filter rows

/// What a filter row looks at.
enum FilterTarget: Hashable, Sendable {
    /// Matches when any column matches.
    case any
    /// A WHERE fragment typed by the person, used as it is.
    case raw
    case column(String)
}

enum FilterOp: String, CaseIterable, Identifiable, Sendable {
    case equal = "=", notEqual = "<>", less = "<", greater = ">", lessEq = "<=", greaterEq = ">="
    case inList = "IN", notInList = "NOT IN", isNull = "IS NULL", isNotNull = "IS NOT NULL"
    case between = "BETWEEN", notBetween = "NOT BETWEEN", like = "LIKE", notLike = "NOT LIKE", ilike = "ILIKE"
    case contains = "Contains", notContains = "Not contains", prefix = "Has prefix", suffix = "Has suffix"
    case empty = "Is empty", notEmpty = "Is not empty"
    var id: String { rawValue }
    var needsValue: Bool { ![.isNull, .isNotNull, .empty, .notEmpty].contains(self) }
    var needsSecondValue: Bool { self == .between || self == .notBetween }

    /// The operators offered for a dialect (ILIKE only where the database has it).
    static func offered(_ d: SQLDialect) -> [FilterOp] { allCases.filter { $0 != .ilike || d == .postgres } }
    /// A Business Central table's: OData has no LIKE.
    static var offeredOData: [FilterOp] { allCases.filter { ![.like, .notLike, .ilike].contains($0) } }
    /// A GraphQL table's: what the search syntax of its list's `query` can say (`FilterGraphQL`).
    static var offeredGraphQL: [FilterOp] {
        [.equal, .notEqual, .less, .greater, .lessEq, .greaterEq, .inList, .notInList, .isNull, .isNotNull, .between, .notBetween, .prefix]
    }
}

enum FilterCombine: String, CaseIterable, Sendable { case and = "AND", or = "OR" }

/// One row of the filter bar.
struct FilterRule: Identifiable, Equatable, Sendable {
    var id = UUID()
    var enabled = true
    var target: FilterTarget = .any
    var op: FilterOp = .equal
    var value = ""
    var value2 = ""
}

// Kept per table between launches (`TableFilterMemory`). Written as plain names so a file stays readable; read one
// field at a time so a value the app no longer knows drops only what holds it.

extension FilterTarget: Codable {
    private enum Keys: String, CodingKey { case kind, column }

    /// `{"kind": "any"}`, `{"kind": "raw"}`, `{"kind": "column", "column": "email"}`; anything else does not read.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        switch try c.decode(String.self, forKey: .kind) {
        case "any": self = .any
        case "raw": self = .raw
        case "column": self = .column(try c.decode(String.self, forKey: .column))
        case let k: throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown filter target \(k)")
        }
    }

    func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: Keys.self)
        switch self {
        case .any: try c.encode("any", forKey: .kind)
        case .raw: try c.encode("raw", forKey: .kind)
        case .column(let n): try c.encode("column", forKey: .kind); try c.encode(n, forKey: .column)
        }
    }
}

/// By its raw value ("=", "IN", "Contains"…): an operator a later version adds does not read here.
extension FilterOp: Codable {}

/// An unknown way of combining reads as AND.
extension FilterCombine: Codable {
    init(from d: Decoder) throws { self = FilterCombine(rawValue: (try? d.singleValueContainer().decode(String.self)) ?? "") ?? .and }
}

extension FilterRule: Codable {
    private enum Keys: String, CodingKey { case id, enabled, target, op, value, value2 }

    /// The target and the operator must read (else the row does not); the rest keeps its default when missing.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: Keys.self)
        target = try c.decode(FilterTarget.self, forKey: .target)
        op = try c.decode(FilterOp.self, forKey: .op)
        id = ((try? c.decodeIfPresent(UUID.self, forKey: .id)) ?? nil) ?? UUID()
        enabled = ((try? c.decodeIfPresent(Bool.self, forKey: .enabled)) ?? nil) ?? true
        value = ((try? c.decodeIfPresent(String.self, forKey: .value)) ?? nil) ?? ""
        value2 = ((try? c.decodeIfPresent(String.self, forKey: .value2)) ?? nil) ?? ""
    }

    func encode(to e: Encoder) throws {
        var c = e.container(keyedBy: Keys.self)
        try c.encode(id, forKey: .id)
        try c.encode(enabled, forKey: .enabled)
        try c.encode(target, forKey: .target)
        try c.encode(op, forKey: .op)
        try c.encode(value, forKey: .value)
        if !value2.isEmpty { try c.encode(value2, forKey: .value2) }
    }

    /// The rows of `list` that read, each on its own (one that does not is left out, never the others).
    static func readable(_ list: [LossyRule]) -> [FilterRule] { list.compactMap(\.rule) }
}

/// One stored row, read without failing: `rule` is nil when it does not read.
struct LossyRule: Decodable {
    let rule: FilterRule?
    init(from d: Decoder) throws { rule = try? FilterRule(from: d) }
}

struct FilterColumn: Sendable, Equatable {
    var name: String
    var type: String
}

/// Why a filter row can't be applied, shown under that row (nothing is sent to the server).
struct FilterError: LocalizedError, Equatable {
    let rule: UUID
    let message: String
    var errorDescription: String? { message }
}

/// Builds the WHERE of a table tab from its filter rows. Every value is written as a literal of its column's type
/// (`SQLValue`), never spliced; only a Raw SQL row is used as typed.
enum FilterSQL {
    /// `a, b, 'c, d', "e"` → ["a", "b", "c, d", "e"]: commas separate; quotes keep commas inside a value.
    static func list(_ s: String) -> [String] {
        var out: [String] = []
        var cur = ""
        var quote: Character?
        var quotedItem = false
        var it = Array(s)
        it.append(",")
        var i = 0
        while i < it.count {
            let c = it[i]
            if let q = quote {
                if c == q {
                    if i + 1 < it.count, it[i + 1] == q { cur.append(q); i += 2; continue }
                    quote = nil
                } else { cur.append(c) }
                i += 1; continue
            }
            if (c == "'" || c == "\"") && cur.trimmingCharacters(in: .whitespaces).isEmpty {
                quote = c; quotedItem = true; cur = ""; i += 1; continue
            }
            if c == "," {
                let v = quotedItem ? cur : cur.trimmingCharacters(in: .whitespaces)
                if quotedItem || !v.isEmpty { out.append(v) }
                cur = ""; quotedItem = false; i += 1; continue
            }
            if !quotedItem { cur.append(c) }
            i += 1
        }
        return out
    }

    /// The text form of a column, for LIKE and the "contains" family.
    static func text(_ col: String, _ d: SQLDialect) -> String { d.asText(col) }

    /// A LIKE pattern that finds `v` literally (its `%`, `_` and escape characters escaped) with `%` around it as asked,
    /// and the ESCAPE clause it needs.
    static func likePattern(_ v: String, leading: Bool, trailing: Bool, dialect d: SQLDialect) -> (pattern: String, escape: String) {
        var p = ""
        if d == .bigquery {
            // BigQuery has no ESCAPE clause: a backslash escapes in its LIKE (and is doubled again in the literal).
            for c in v {
                if c == "\\" || c == "%" || c == "_" { p.append("\\") }
                p.append(c)
            }
            return ((leading ? "%" : "") + p + (trailing ? "%" : ""), "")
        }
        for c in v {
            if c == "!" || c == "%" || c == "_" || (d == .sqlserver && c == "[") { p.append("!") }
            p.append(c)
        }
        return ((leading ? "%" : "") + p + (trailing ? "%" : ""), " ESCAPE '!'")
    }

    /// The condition of `rule` on one column. Throws `ValueProblem` when the value does not fit the column.
    static func columnClause(_ r: FilterRule, column c: FilterColumn, dialect d: SQLDialect) throws -> String {
        let q = d.quoteIdent(c.name)
        let cls = SQLTypeClass.of(c.type, dialect: d)
        let txt = text(c.name, d)
        // PostgreSQL's json has no equality: it is compared as text.
        let lhs = (cls == .json && d == .postgres) ? txt : q
        func lit(_ v: String) throws -> String {
            if cls == .json && d == .postgres { return d.literal(v) }
            // `today` and its like in a date column: the date of the moment the filter runs.
            if let kind = SQLDateKind.of(c.type, dialect: d), let word = DateWord.named(v) {
                return try SQLValue.literal(word.sqlText(kind, dialect: d), type: cls, typeName: c.type, dialect: d)
            }
            return try SQLValue.literal(v, type: cls, typeName: c.type, dialect: d)
        }
        func value() throws -> String {
            if r.value.isEmpty {
                if cls.isTextLike || cls == .json { return d.literal("") }
                throw ValueProblem(message: L("Type a value."))
            }
            return try lit(r.value)
        }
        switch r.op {
        case .equal, .notEqual, .less, .greater, .lessEq, .greaterEq:
            return "\(lhs) \(r.op.rawValue) \(try value())"
        case .inList, .notInList:
            let items = list(r.value)
            if items.isEmpty { throw ValueProblem(message: L("List at least one value, separated by commas.")) }
            let lits = try items.map { try lit($0) }
            return "\(lhs) \(r.op == .inList ? "IN" : "NOT IN") (\(lits.joined(separator: ", ")))"
        case .between, .notBetween:
            if r.value.isEmpty || r.value2.isEmpty { throw ValueProblem(message: L("Type both values.")) }
            return "\(lhs) \(r.op == .between ? "BETWEEN" : "NOT BETWEEN") \(try lit(r.value)) AND \(try lit(r.value2))"
        case .isNull: return "\(q) IS NULL"
        case .isNotNull: return "\(q) IS NOT NULL"
        case .like, .notLike, .ilike:
            if r.op == .ilike && d != .postgres { throw ValueProblem(message: L("ILIKE is PostgreSQL's: use LIKE.")) }
            let op = r.op == .ilike ? "ILIKE" : (r.op == .like ? "LIKE" : "NOT LIKE")
            return "\(txt) \(op) \(d.literal(r.value))"
        case .contains, .notContains, .prefix, .suffix:
            if r.value.isEmpty { throw ValueProblem(message: L("Type a value.")) }
            let (p, esc) = likePattern(r.value, leading: r.op != .prefix, trailing: r.op != .suffix, dialect: d)
            let op = (r.op == .notContains ? "NOT " : "") + d.likeOperator
            return "\(txt) \(op) \(d.literal(p))\(esc)"
        case .empty: return "(\(q) IS NULL OR \(txt) = '')"
        case .notEmpty: return "(\(q) IS NOT NULL AND \(txt) <> '')"
        }
    }

    /// Columns "any column" can look at (BigQuery's arrays and structs have no text form).
    static func searchable(_ c: FilterColumn, _ d: SQLDialect) -> Bool {
        guard d == .bigquery else { return true }
        let t = c.type.uppercased()
        return !(t.hasPrefix("ARRAY") || t.hasPrefix("STRUCT") || t.hasPrefix("RECORD") || t.hasPrefix("GEOGRAPHY"))
    }

    /// The condition of one row, or nil for a row that says nothing (an empty Raw SQL row is an error instead).
    static func clause(_ r: FilterRule, columns: [FilterColumn], dialect d: SQLDialect) throws -> String {
        do {
            switch r.target {
            case .raw:
                let t = r.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty { throw ValueProblem(message: L("Type a condition, as after WHERE.")) }
                if SQLSplitter.split(t).count > 1 { throw ValueProblem(message: L("One condition only: a semicolon would start another statement.")) }
                return "(\(t))"
            case .column(let name):
                guard let c = columns.first(where: { $0.name == name }) else {
                    throw ValueProblem(message: String(format: L("The column %@ is not in this table."), name))
                }
                return try columnClause(r, column: c, dialect: d)
            case .any:
                var parts: [String] = []
                for c in columns where searchable(c, d) {
                    if let s = try? columnClause(r, column: c, dialect: d) { parts.append(s) }
                }
                if parts.isEmpty {
                    if r.op.needsValue && r.value.isEmpty { throw ValueProblem(message: L("Type a value.")) }
                    throw ValueProblem(message: String(format: L("No column of this table can hold “%@”."), r.value))
                }
                let joiner = (r.op == .notEqual || r.op == .notContains || r.op == .notInList || r.op == .notLike || r.op == .notBetween
                              || r.op == .isNotNull || r.op == .notEmpty) ? " AND " : " OR "
                return parts.count == 1 ? parts[0] : "(" + parts.joined(separator: joiner) + ")"
            }
        } catch let p as ValueProblem {
            throw FilterError(rule: r.id, message: p.message)
        }
    }

    /// The WHERE (without the keyword) of `rules`, joined with `combine`; nil when there is none.
    static func build(_ rules: [FilterRule], combine: FilterCombine, columns: [FilterColumn], dialect d: SQLDialect) throws -> String? {
        let parts = try rules.map { try clause($0, columns: columns, dialect: d) }
        if parts.isEmpty { return nil }
        if parts.count == 1 { return parts[0] }
        return parts.map { $0.hasPrefix("(") && $0.hasSuffix(")") ? $0 : "(\($0))" }.joined(separator: " \(combine.rawValue) ")
    }
}

/// Settings of the filter bar and of the table tabs (Settings are kept with the rest in `settings.json`).
struct TableSettings: Codable, Equatable, Sendable {
    enum DefaultColumn: String, Codable, CaseIterable, Sendable { case first, primaryKey, lastUsed, any }
    enum DefaultOperator: String, Codable, CaseIterable, Sendable { case equal, contains, lastUsed }
    enum ColumnOrder: String, Codable, CaseIterable, Sendable { case table, alphabetical }
    enum DefaultSort: String, Codable, CaseIterable, Sendable { case keyAscending, keyDescending, none }

    var filterColumn = DefaultColumn.first
    var filterOperator = DefaultOperator.equal
    var filterNewRowTicked = true
    var filterColumnOrder = ColumnOrder.table
    /// The order of the Row panel's fields (its own choice, beside its search field).
    var rowPanelColumnOrder = ColumnOrder.table
    /// The grid's column order for a table that has none of its own (`GridColumnChoice.order` nil).
    var gridColumnOrder = ColumnOrder.table
    var defaultSort = DefaultSort.keyAscending
    /// MongoDB JSON view: a string's line breaks are shown as lines (false: as JSON writes them, `\n`). Also the
    /// view's own button.
    var mongoJSONLineBreaks = false
    /// MongoDB tree: smaller text and tighter rows. Also the view's own button.
    var mongoTreeCompact = false
    /// MongoDB cards: values as the shell writes them (false: written for reading). Also the view's own button.
    var mongoCardsRaw = false
    /// MongoDB shell: how many documents a find or an aggregate without a `.limit()` of its own brings at first;
    /// Load More brings as many again, Show All the rest. Also the menu under the shell's results.
    var mongoShellLimit = 50

    static let mongoShellLimits = [20, 50, 100, 200, 500, 1000, 5000]

    init() {}

    /// Each field on its own: an unknown or mistyped value keeps its default.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        func v<T: Decodable>(_ k: CodingKeys, _ f: T) -> T { ((try? c.decodeIfPresent(T.self, forKey: k)) ?? nil) ?? f }
        filterColumn = v(.filterColumn, .first)
        filterOperator = v(.filterOperator, .equal)
        filterNewRowTicked = v(.filterNewRowTicked, true)
        filterColumnOrder = v(.filterColumnOrder, .table)
        rowPanelColumnOrder = v(.rowPanelColumnOrder, .table)
        gridColumnOrder = v(.gridColumnOrder, .table)
        defaultSort = v(.defaultSort, .keyAscending)
        mongoJSONLineBreaks = v(.mongoJSONLineBreaks, false)
        mongoTreeCompact = v(.mongoTreeCompact, false)
        mongoCardsRaw = v(.mongoCardsRaw, false)
        mongoShellLimit = max(1, min(100_000, v(.mongoShellLimit, 50)))
    }
}

/// The table settings in use, and how they are saved: set by the main model from the settings store. The last column
/// and operator applied live only while the app runs. `value` is observed: a view that reads it in its body is drawn
/// again when it changes (Settings and the in-place column order controls show the same setting live).
@MainActor
enum TablePrefs {
    @MainActor @Observable final class Box { var value = TableSettings() }
    static let box = Box()
    static var value: TableSettings {
        get { box.value }
        set { box.value = newValue }
    }
    static var save: ((TableSettings) -> Void)?
    static var lastColumn: String?
    static var lastOperator: FilterOp?

    static func update(_ change: (inout TableSettings) -> Void) {
        change(&value)
        save?(value)
    }
}

// MARK: - Special values of a cell

extension ColumnDef {
    /// The column has a default or is filled by the database (identity, auto-increment, serial, generated).
    var hasDefaultOrGenerated: Bool {
        if let d = defaultValue, !d.isEmpty, d.uppercased() != "NULL" { return true }
        return isGenerated
    }

    var isGenerated: Bool {
        let e = extra.lowercased()
        return e.contains("identity") || e.contains("auto_increment") || e.contains("generated") || e.contains("default_generated")
    }
}

/// JSON re-spaced without being parsed into values: strings, numbers and key order stay exactly as they were.
enum JSONFormat {
    /// Valid JSON whose top level is an object or an array (what Pretty-print and Minify are offered for).
    static func isDocument(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let f = t.first, f == "{" || f == "[" else { return false }
        return SQLValue.isJSON(t)
    }

    static func minify(_ s: String) -> String { reformat(s, indent: nil) }
    static func pretty(_ s: String, indent: String = "  ") -> String { reformat(s, indent: indent) }

    private static func reformat(_ s: String, indent: String?) -> String {
        var copy = s
        return copy.withUTF8 { reformatBytes($0, indent: indent.map { Array($0.utf8) }) } ?? reformatCharacters(s, indent: indent)
    }

    /// `reformatCharacters` on UTF-8 bytes, ten times faster. nil where the two could differ: a letter outside ASCII
    /// outside a string (Unicode spaces), or one next to a quote or backslash in a string (a combining mark makes
    /// them one character with it, which the character-by-character reading does not take as a quote).
    private static func reformatBytes(_ b: UnsafeBufferPointer<UInt8>, indent: [UInt8]?) -> String? {
        var out: [UInt8] = []
        out.reserveCapacity(b.count + b.count / 2)
        var depth = 0
        var inString = false, escaped = false
        func newline() {
            guard let indent else { return }
            out.append(10)
            for _ in 0..<depth { out.append(contentsOf: indent) }
        }
        func space(_ c: UInt8) -> Bool { c == 32 || (c >= 9 && c <= 13) }
        // Whether the ASCII byte at `k` makes one character with the letter after or before it.
        func joins(_ k: Int) -> Bool {
            if k + 1 < n, b[k + 1] >= 128 {
                var e = k + 2
                while e < n, b[e] & 0xC0 == 0x80 { e += 1 }
                if String(decoding: UnsafeBufferPointer(rebasing: b[k..<e]), as: UTF8.self).count == 1 { return true }
            }
            if k > 0, b[k - 1] >= 128 {
                var start = k - 1
                while start > 0, b[start] & 0xC0 == 0x80 { start -= 1 }
                if String(decoding: UnsafeBufferPointer(rebasing: b[start...k]), as: UTF8.self).count == 1 { return true }
            }
            return false
        }
        let n = b.count
        var i = 0
        while i < n {
            let c = b[i]
            if inString {
                if (c == 34 || c == 92), joins(i) { return nil }
                out.append(c)
                if escaped { escaped = false } else if c == 92 { escaped = true } else if c == 34 { inString = false }
                i += 1; continue
            }
            if c >= 128 { return nil }
            switch c {
            case 34:
                if joins(i) { return nil }
                inString = true; out.append(c)
            case 123, 91:
                // An empty object or array stays on one line.
                var j = i + 1
                while j < n, space(b[j]) { j += 1 }
                if j < n, (c == 123 && b[j] == 125) || (c == 91 && b[j] == 93) {
                    out.append(c); out.append(b[j]); i = j + 1; continue
                }
                out.append(c); depth += 1; newline()
            case 125, 93:
                depth = max(0, depth - 1); newline(); out.append(c)
            case 44: out.append(c); newline()
            case 58: out.append(c); if indent != nil { out.append(32) }
            case _ where space(c): break
            default: out.append(c)
            }
            i += 1
        }
        return String(decoding: out, as: UTF8.self)
    }

    static func reformatCharacters(_ s: String, indent: String?) -> String {
        var out = ""
        var depth = 0
        var inString = false
        var escaped = false
        let chars = Array(s)
        func newline() { if let indent { out += "\n" + String(repeating: indent, count: depth) } }
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if inString {
                out.append(c)
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { inString = false }
                i += 1; continue
            }
            switch c {
            case "\"": inString = true; out.append(c)
            case "{", "[":
                // An empty object or array stays on one line.
                var j = i + 1
                while j < chars.count, chars[j].isWhitespace { j += 1 }
                if j < chars.count, (c == "{" && chars[j] == "}") || (c == "[" && chars[j] == "]") {
                    out.append(c); out.append(chars[j]); i = j + 1; continue
                }
                out.append(c); depth += 1; newline()
            case "}", "]":
                depth = max(0, depth - 1); newline(); out.append(c)
            case ",": out.append(c); newline()
            case ":": out.append(c); if indent != nil { out.append(" ") }
            case _ where c.isWhitespace: break
            default: out.append(c)
            }
            i += 1
        }
        return out
    }
}

/// The filter rows of a Business Central table as an OData `$filter` (the same rows, operators and values as a SQL
/// table's): `eq`, `ne`, `lt`… with each value written as its column's Edm type wants it; a list as `or`, BETWEEN as
/// `ge … and le`, the text operators as `contains`, `startswith`, `endswith`. LIKE has no OData form. A raw row is an
/// OData expression, as after `$filter=`. Column types are the driver's labels (`String`, `Int32`, an enum's name).
enum FilterOData {
    static let primitives: Set<String> = ["String", "Guid", "Boolean", "Int16", "Int32", "Int64", "Byte", "SByte", "Decimal",
                                          "Double", "Single", "Date", "DateTimeOffset", "TimeOfDay", "Binary", "Duration"]

    /// A type label as the Edm type the literal follows (an enum or other label: quoted text).
    static func edm(_ label: String) -> String { primitives.contains(label) ? "Edm." + label : label }

    static func isText(_ label: String) -> Bool { label == "String" || !primitives.contains(label) && !label.hasPrefix("[") }

    /// `name` as OData writes a property in an expression (BC's web services have names with spaces and dots, which
    /// are written as `_x0020_` and `_x002E_` there; the API's are plain).
    static func path(_ name: String) -> String { name }

    static func columnClause(_ r: FilterRule, column c: FilterColumn, enums: [String: [String]] = [:]) throws -> String {
        let p = path(c.name)
        let type = edm(c.type)
        if c.type.hasPrefix("[") { throw ValueProblem(message: L("A list column can't be filtered.")) }
        func lit(_ v: String) throws -> String {
            // An enum's value as the $metadata names its member (a space as _x0020_).
            if let m = enums[c.name] { return OData.quoted(BusinessCentralDriver.encodeName(v, members: m)) }
            if let kind = SQLDateKind.ofLabel(c.type), let word = DateWord.named(v) { return word.odataText(kind) }
            let l = OData.literal(v, type: type)
            // A number or a key that does not read as one goes in quotes: say so here instead of sending it.
            if l.hasPrefix("'") && !isText(c.type) && type != "Edm.Boolean" {
                throw ValueProblem(message: String(format: L("“%@” is not a value of type %@."), v, c.type))
            }
            return l
        }
        func value() throws -> String {
            if r.value.isEmpty {
                if isText(c.type) { return "''" }
                throw ValueProblem(message: L("Type a value."))
            }
            return try lit(r.value)
        }
        func text(_ fn: String) throws -> String {
            guard isText(c.type) else { throw ValueProblem(message: String(format: L("%@ only applies to text columns."), L(r.op.rawValue))) }
            if r.value.isEmpty { throw ValueProblem(message: L("Type a value.")) }
            return "\(fn)(\(p),\(OData.quoted(r.value)))"
        }
        switch r.op {
        case .equal: return "\(p) eq \(try value())"
        case .notEqual: return "\(p) ne \(try value())"
        case .less: return "\(p) lt \(try value())"
        case .greater: return "\(p) gt \(try value())"
        case .lessEq: return "\(p) le \(try value())"
        case .greaterEq: return "\(p) ge \(try value())"
        case .inList, .notInList:
            let items = FilterSQL.list(r.value)
            if items.isEmpty { throw ValueProblem(message: L("List at least one value, separated by commas.")) }
            let lits = try items.map { try lit($0) }
            if r.op == .inList { return "(" + lits.map { "\(p) eq \($0)" }.joined(separator: " or ") + ")" }
            return "(" + lits.map { "\(p) ne \($0)" }.joined(separator: " and ") + ")"
        case .between, .notBetween:
            if r.value.isEmpty || r.value2.isEmpty { throw ValueProblem(message: L("Type both values.")) }
            let a = try lit(r.value), b = try lit(r.value2)
            return r.op == .between ? "(\(p) ge \(a) and \(p) le \(b))" : "(\(p) lt \(a) or \(p) gt \(b))"
        case .isNull: return "\(p) eq null"
        case .isNotNull: return "\(p) ne null"
        case .like, .notLike, .ilike:
            throw ValueProblem(message: L("OData has no LIKE: use Contains, Has prefix or Has suffix."))
        case .contains: return try text("contains")
        case .notContains: return "not " + (try text("contains"))
        case .prefix: return try text("startswith")
        case .suffix: return try text("endswith")
        case .empty: return isText(c.type) ? "(\(p) eq null or \(p) eq '')" : "\(p) eq null"
        case .notEmpty: return isText(c.type) ? "(\(p) ne null and \(p) ne '')" : "\(p) ne null"
        }
    }

    static func clause(_ r: FilterRule, columns: [FilterColumn], enums: [String: [String]] = [:]) throws -> String {
        do {
            switch r.target {
            case .raw:
                let t = r.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if t.isEmpty { throw ValueProblem(message: L("Type a condition, as after $filter=.")) }
                return "(\(t))"
            case .column(let name):
                guard let c = columns.first(where: { $0.name == name }) else {
                    throw ValueProblem(message: String(format: L("The column %@ is not in this table."), name))
                }
                return try columnClause(r, column: c, enums: enums)
            case .any:
                var parts: [String] = []
                for c in columns where !c.type.hasPrefix("[") && c.type != "JSON" {
                    if let s = try? columnClause(r, column: c, enums: enums) { parts.append(s) }
                }
                if parts.isEmpty {
                    if r.op.needsValue && r.value.isEmpty { throw ValueProblem(message: L("Type a value.")) }
                    throw ValueProblem(message: String(format: L("No column of this table can hold “%@”."), r.value))
                }
                let joiner = [.notEqual, .notContains, .notInList, .notLike, .notBetween, .isNotNull, .notEmpty].contains(r.op) ? " and " : " or "
                return parts.count == 1 ? parts[0] : "(" + parts.joined(separator: joiner) + ")"
            }
        } catch let p as ValueProblem {
            throw FilterError(rule: r.id, message: p.message)
        }
    }

    /// The `$filter` of `rules`, joined with `combine`; nil when there is none. Pure: tested.
    static func build(_ rules: [FilterRule], combine: FilterCombine, columns: [FilterColumn],
                      enums: [String: [String]] = [:]) throws -> String? {
        let parts = try rules.map { try clause($0, columns: columns, enums: enums) }
        if parts.isEmpty { return nil }
        if parts.count == 1 { return parts[0] }
        let j = combine == .and ? " and " : " or "
        return parts.map { $0.hasPrefix("(") && $0.hasSuffix(")") ? $0 : "(\($0))" }.joined(separator: j)
    }
}
