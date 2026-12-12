import Foundation

/// A function, procedure or aggregate of the current database, with its argument signature (PostgreSQL overloads
/// share a name and differ by it).
struct RoutineRef: Hashable, Identifiable, Sendable {
    enum Kind: String, Sendable {
        case function, procedure, aggregate, window

        var title: String {
            switch self {
            case .function: return L("Function")
            case .procedure: return L("Procedure")
            case .aggregate: return L("Aggregate")
            case .window: return L("Window function")
            }
        }
    }

    var schema: String?
    var name: String
    /// The identity arguments as the server writes them (`a integer, b text`); "" for none.
    var arguments: String = ""
    var kind: Kind = .function
    /// The return type, for display.
    var result: String = ""
    /// PostgreSQL oid, SQL Server object_id: digits only, used to read the definition.
    var objectID: String?
    /// Owned by an extension (PostgreSQL): hidden unless asked for.
    var fromExtension = false

    var signature: String { name + "(" + arguments + ")" }
    var id: String { (schema.map { $0 + "." } ?? "") + signature }
    var icon: String {
        switch kind {
        case .procedure: return "gearshape"
        case .aggregate: return "sum"
        default: return "function"
        }
    }
}

/// A routine's definition as the server gives it, and the text a query tab gets to change it.
struct RoutineDefinition: Sendable, Equatable {
    var text: String
    /// Runs as a whole (Run All): CREATE OR REPLACE (PostgreSQL, MariaDB), CREATE OR ALTER (SQL Server), or DROP and
    /// CREATE (MySQL, which has no CREATE OR REPLACE for routines).
    var editable: String
}

enum RoutineSQL {
    static func keyword(_ k: RoutineRef.Kind) -> String {
        switch k {
        case .procedure: return "PROCEDURE"
        case .aggregate: return "AGGREGATE"
        case .function, .window: return "FUNCTION"
        }
    }

    /// `DROP FUNCTION "s"."f"(a integer)`: the arguments pick the overload (they come from the server's own
    /// `pg_get_function_identity_arguments`). MySQL: DROP commits by itself.
    static func drop(_ r: RoutineRef, dialect: SQLDialect) -> PreparedStatement {
        let name = dialect.qualified(TableRef(schema: r.schema, name: r.name))
        switch dialect {
        case .postgres: return PreparedStatement("DROP \(keyword(r.kind)) \(name)(\(r.arguments))")
        case .mysql: return PreparedStatement("DROP \(keyword(r.kind)) \(name)", transactional: false)
        default: return PreparedStatement("DROP \(keyword(r.kind)) \(name)")
        }
    }

    /// The first `CREATE` of the text (after comments and white space) becomes `CREATE <replacement>`; nil when the text
    /// does not start with CREATE.
    static func replacingCreate(_ text: String, with replacement: String) -> String? {
        let u = Array(text.utf16)
        var i = 0
        while i < u.count {
            if u[i] == 32 || u[i] == 9 || u[i] == 10 || u[i] == 13 { i += 1; continue }
            if u[i] == 45, i + 1 < u.count, u[i + 1] == 45 { while i < u.count && u[i] != 10 { i += 1 }; continue }
            if u[i] == 47, i + 1 < u.count, u[i + 1] == 42 {
                i += 2
                while i + 1 < u.count && !(u[i] == 42 && u[i + 1] == 47) { i += 1 }
                i += 2; continue
            }
            break
        }
        guard i + 6 <= u.count, String(decoding: u[i..<(i + 6)], as: UTF16.self).uppercased() == "CREATE" else { return nil }
        if i + 6 < u.count, let c = Unicode.Scalar(u[i + 6]), CharacterSet.alphanumerics.contains(c) || c == "_" { return nil }
        let rest = String(decoding: u[(i + 6)...], as: UTF16.self)
        // Already "CREATE OR REPLACE" / "CREATE OR ALTER".
        if rest.trimmingCharacters(in: .whitespaces).uppercased().hasPrefix("OR ") { return text }
        return String(decoding: u[..<i], as: UTF16.self) + "CREATE " + replacement + rest
    }

    /// MariaDB: `CREATE OR REPLACE …`; MySQL: `DROP … IF EXISTS` first. Both as one script for Run All.
    static func mysqlEditable(_ create: String, _ r: RoutineRef, database: String, mariadb: Bool) -> String {
        let body = create.trimmingCharacters(in: .whitespacesAndNewlines)
        if mariadb, let replaced = replacingCreate(body, with: "OR REPLACE") {
            return L("-- Run All: the body may have semicolons of its own.") + "\n" + replaced + ";\n"
        }
        let name = SQLDialect.mysql.quoteIdent(database) + "." + SQLDialect.mysql.quoteIdent(r.name)
        return L("-- MySQL cannot replace a routine: Run All drops it and creates it again (its grants go with it).") + "\n"
            + "DROP \(keyword(r.kind)) IF EXISTS \(name);\n" + body + ";\n"
    }

    /// The definition of a PostgreSQL aggregate (pg_get_functiondef refuses them), rebuilt from pg_aggregate.
    static func pgAggregate(_ r: RoutineRef, transition: String, stateType: String, final: String?, combine: String?,
                            initial: String?, sortOperator: String?) -> String {
        var opts = ["    SFUNC = \(transition)", "    STYPE = \(stateType)"]
        if let f = final, !f.isEmpty { opts.append("    FINALFUNC = \(f)") }
        if let c = combine, !c.isEmpty { opts.append("    COMBINEFUNC = \(c)") }
        if let i = initial { opts.append("    INITCOND = \(PGRoleSQL.literal(i))") }
        if let s = sortOperator, !s.isEmpty { opts.append("    SORTOP = \(s)") }
        let name = SQLDialect.postgres.qualified(TableRef(schema: r.schema, name: r.name))
        return L("-- Rebuilt from pg_aggregate: transition, final and combine functions, state type, initial value and sort operator.")
            + "\nCREATE OR REPLACE AGGREGATE \(name)(\(r.arguments)) (\n" + opts.joined(separator: ",\n") + "\n)"
    }

    /// Digits only (an oid or object_id spliced into a statement).
    static func isNumericID(_ s: String?) -> Bool { s.map { !$0.isEmpty && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) } ?? false }
}
