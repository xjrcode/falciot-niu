import Foundation

/// The built-in PostgreSQL backup: DDL rebuilt from the catalogs and the rows as INSERT statements, read inside one
/// `REPEATABLE READ READ ONLY` transaction so the file is one consistent snapshot. Runs on the session queue (one
/// `perform`) with a session of its own; never holds a whole table (rows are streamed, see `SQLDriver.stream`).
///
/// Carried: schemas, extensions (`CREATE EXTENSION IF NOT EXISTS`, version not pinned), enum, domain and composite
/// types, sequences (options, owner column, current value), tables (columns, types, collations, defaults, NOT NULL,
/// identity, generated columns, UNLOGGED, storage parameters, comments), CHECK, PRIMARY KEY, UNIQUE, EXCLUDE and
/// FOREIGN KEY constraints, indexes, views and materialized views (with data), functions and procedures, triggers
/// (and whether they are disabled), the rows. Not carried (listed in the file and the report when the database has
/// them): owners and privileges, row-level security policies and the RLS switch, large objects, event triggers,
/// publications, aggregates, operators, range types, rules other than views', foreign tables, extended statistics.
/// Refused: partitioned tables and table inheritance (pg_dump handles them).
struct PostgresDump {
    let driver: PostgresDriver
    let sink: BackupSink
    let counters: BackupCounters
    let source: [String: String]
    /// Rows per batch read from the server.
    var readBatch = 1000

    private var d: SQLDialect { .postgres }
    private func id(_ s: String) -> String { d.quoteIdent(s) }
    private func q(_ schema: String, _ name: String) -> String { id(schema) + "." + id(name) }
    private func rows(_ sql: String) throws -> [[Cell]] { try driver.query(sql).rows }

    /// Namespaces that belong to the database (not the system's, not an extension's own).
    static let scope = """
        n.nspname NOT IN ('pg_catalog', 'information_schema') AND n.nspname NOT LIKE 'pg\\_toast%' AND n.nspname NOT LIKE 'pg\\_temp%'
        """
    static func notExtension(_ catalog: String, _ oid: String) -> String {
        "NOT EXISTS (SELECT 1 FROM pg_depend e WHERE e.classid = '\(catalog)'::regclass AND e.objid = \(oid) AND e.deptype = 'e')"
    }

    // MARK: catalog

    struct Column {
        var name: String
        var type: String
        var notNull: Bool
        var defaultExpr: String?
        var identity: String      // "", "a" (ALWAYS), "d" (BY DEFAULT)
        var generated: String     // "", "s" (STORED), "v" (VIRTUAL)
        var comment: String?
        var collation: String?
        var category: String
    }

    struct Table {
        var oid: String
        var schema: String
        var name: String
        var unlogged: Bool
        var options: String?
        var comment: String?
        var estimate: Int64
        var columns: [Column] = []
        var references: Set<String> = []
        var qualified: String { schema + "." + name }
    }

    struct Sequence {
        var schema: String
        var name: String
        var type: String
        var start: String, increment: String, max: String, min: String, cache: String
        var cycle: Bool
        var ownerSchema: String?
        var ownerTable: String?
        var ownerColumn: String?
        var identity: Bool
        var lastValue: String?
    }

    // MARK: run

    func run() throws -> DumpReport {
        var report = DumpReport()
        let version = try driver.serverVersionNumber()
        guard version >= 100000 else { throw DBError(L("The built-in backup needs PostgreSQL 10 or later.")) }
        counters.update { $0.phase = L("Reading the schema…") }
        // One snapshot for everything read; names written in full (search_path pg_catalog) so the definitions read
        // the same in any database; text forms that read back to the same values.
        _ = try driver.execute("""
            BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
            SET LOCAL search_path = pg_catalog; SET LOCAL TimeZone = 'UTC'; SET LOCAL DateStyle = 'ISO, YMD';
            SET LOCAL IntervalStyle = 'postgres'; SET LOCAL extra_float_digits = 3; SET LOCAL bytea_output = 'hex'
            """)
        // A dropped connection fails the backup instead of reopening silently outside the snapshot.
        driver.tap.holdConnection = true
        defer {
            _ = try? driver.execute("ROLLBACK")
            driver.tap.holdConnection = false
        }

        let scope = Self.scope
        // Refused before anything is written.
        let inherited = try rows("""
            SELECT n.nspname || '.' || c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE \(scope) AND (c.relkind = 'p' OR c.relispartition OR EXISTS (SELECT 1 FROM pg_inherits i WHERE i.inhrelid = c.oid OR i.inhparent = c.oid))
            ORDER BY 1 LIMIT 20
            """).compactMap { $0[0] }
        if !inherited.isEmpty {
            throw DBError(String(format: L("The built-in backup doesn't handle partitioned tables or table inheritance (%@). Use pg_dump (Official tool)."),
                                 inherited.joined(separator: ", ")))
        }

        let schemas = try rows("""
            SELECT n.nspname FROM pg_namespace n WHERE \(scope) AND \(Self.notExtension("pg_namespace", "n.oid")) ORDER BY n.nspname
            """).compactMap { $0[0] }
        let extensions = try rows("""
            SELECT e.extname, n.nspname FROM pg_extension e JOIN pg_namespace n ON n.oid = e.extnamespace
            WHERE e.extname <> 'plpgsql' ORDER BY e.extname
            """)

        // Types: enums first, then domains and composite types in creation order.
        let enums = try rows("""
            SELECT n.nspname, t.typname, array_to_json(ARRAY(SELECT e.enumlabel FROM pg_enum e WHERE e.enumtypid = t.oid ORDER BY e.enumsortorder))::text
            FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
            WHERE t.typtype = 'e' AND \(scope) AND \(Self.notExtension("pg_type", "t.oid")) ORDER BY t.oid
            """)
        let otherTypes = try rows("""
            SELECT t.typtype::text, n.nspname, t.typname, format_type(t.typbasetype, t.typtypmod), t.typnotnull, t.typdefault,
                   (SELECT json_agg(json_build_array(c.conname, pg_get_constraintdef(c.oid)) ORDER BY c.conname)::text
                      FROM pg_constraint c WHERE c.contypid = t.oid AND c.contype = 'c'),
                   CASE WHEN t.typtype = 'd' AND t.typcollation <> 0 AND t.typcollation <> (SELECT b.typcollation FROM pg_type b WHERE b.oid = t.typbasetype)
                        THEN (SELECT quote_ident(cn.nspname) || '.' || quote_ident(co.collname) FROM pg_collation co JOIN pg_namespace cn ON cn.oid = co.collnamespace WHERE co.oid = t.typcollation) END,
                   (SELECT json_agg(json_build_array(a.attname, format_type(a.atttypid, a.atttypmod)) ORDER BY a.attnum)::text
                      FROM pg_attribute a WHERE a.attrelid = t.typrelid AND a.attnum > 0 AND NOT a.attisdropped)
            FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace
            LEFT JOIN pg_class r ON r.oid = t.typrelid
            WHERE (t.typtype = 'd' OR (t.typtype = 'c' AND r.relkind = 'c')) AND \(scope) AND \(Self.notExtension("pg_type", "t.oid"))
            ORDER BY t.oid
            """)

        let sequences: [Sequence] = try rows("""
            SELECT n.nspname, c.relname, format_type(s.seqtypid, NULL), s.seqstart::text, s.seqincrement::text, s.seqmax::text, s.seqmin::text,
                   s.seqcache::text, s.seqcycle, tn.nspname, tc.relname, ta.attname, dep.deptype = 'i', ps.last_value::text
            FROM pg_sequence s JOIN pg_class c ON c.oid = s.seqrelid JOIN pg_namespace n ON n.oid = c.relnamespace
            LEFT JOIN pg_depend dep ON dep.classid = 'pg_class'::regclass AND dep.objid = c.oid AND dep.refclassid = 'pg_class'::regclass AND dep.deptype IN ('a', 'i')
            LEFT JOIN pg_class tc ON tc.oid = dep.refobjid LEFT JOIN pg_namespace tn ON tn.oid = tc.relnamespace
            LEFT JOIN pg_attribute ta ON ta.attrelid = dep.refobjid AND ta.attnum = dep.refobjsubid
            LEFT JOIN pg_sequences ps ON ps.schemaname = n.nspname AND ps.sequencename = c.relname
            WHERE \(scope) AND \(Self.notExtension("pg_class", "c.oid"))
            ORDER BY n.nspname, c.relname
            """).map { r in
            Sequence(schema: r[0] ?? "", name: r[1] ?? "", type: r[2] ?? "bigint", start: r[3] ?? "1", increment: r[4] ?? "1",
                     max: r[5] ?? "", min: r[6] ?? "", cache: r[7] ?? "1", cycle: r[8] == "t", ownerSchema: r[9] ?? nil,
                     ownerTable: r[10] ?? nil, ownerColumn: r[11] ?? nil, identity: r[12] == "t", lastValue: r[13] ?? nil)
        }

        var tables: [Table] = try rows("""
            SELECT c.oid::text, n.nspname, c.relname, c.relpersistence = 'u', array_to_string(c.reloptions, ', '),
                   obj_description(c.oid, 'pg_class'), greatest(c.reltuples, 0)::bigint::text
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind = 'r' AND \(scope) AND \(Self.notExtension("pg_class", "c.oid"))
            ORDER BY n.nspname, c.relname
            """).map { r in
            Table(oid: r[0] ?? "", schema: r[1] ?? "", name: r[2] ?? "", unlogged: r[3] == "t", options: (r[4] ?? nil).flatMap { $0.isEmpty ? nil : $0 },
                  comment: r[5] ?? nil, estimate: Int64(r[6] ?? "0") ?? 0)
        }
        let tableIndex = Dictionary(uniqueKeysWithValues: tables.enumerated().map { ($1.oid, $0) })
        let oidList = tables.isEmpty ? "0" : tables.map(\.oid).joined(separator: ",")
        for r in try rows("""
            SELECT a.attrelid::text, a.attname, format_type(a.atttypid, a.atttypmod), a.attnotnull, pg_get_expr(ad.adbin, ad.adrelid),
                   a.attidentity::text, a.attgenerated::text, col_description(a.attrelid, a.attnum),
                   CASE WHEN a.attcollation <> 0 AND a.attcollation <> t.typcollation
                        THEN (SELECT quote_ident(cn.nspname) || '.' || quote_ident(co.collname) FROM pg_collation co JOIN pg_namespace cn ON cn.oid = co.collnamespace WHERE co.oid = a.attcollation) END,
                   t.typcategory::text
            FROM pg_attribute a JOIN pg_type t ON t.oid = a.atttypid LEFT JOIN pg_attrdef ad ON ad.adrelid = a.attrelid AND ad.adnum = a.attnum
            WHERE a.attrelid IN (\(oidList)) AND a.attnum > 0 AND NOT a.attisdropped
            ORDER BY a.attrelid, a.attnum
            """) {
            guard let i = tableIndex[r[0] ?? ""] else { continue }
            tables[i].columns.append(Column(name: r[1] ?? "", type: r[2] ?? "", notNull: r[3] == "t", defaultExpr: r[4] ?? nil,
                                            identity: r[5] ?? "", generated: r[6] ?? "", comment: r[7] ?? nil,
                                            collation: r[8] ?? nil, category: r[9] ?? ""))
        }
        // Constraints: CHECK, PRIMARY KEY, UNIQUE, EXCLUDE, then FOREIGN KEY; NOT NULL lives in the column.
        let constraints = try rows("""
            SELECT con.conrelid::text, con.conname, con.contype::text, pg_get_constraintdef(con.oid), con.confrelid::text
            FROM pg_constraint con WHERE con.conrelid IN (\(oidList)) AND con.contype IN ('c', 'p', 'u', 'x', 'f')
            ORDER BY con.conrelid, CASE con.contype WHEN 'p' THEN 0 WHEN 'u' THEN 1 WHEN 'x' THEN 2 WHEN 'c' THEN 3 ELSE 4 END, con.conname
            """)
        for c in constraints where c[2] == "f" {
            if let i = tableIndex[c[0] ?? ""], let j = tableIndex[c[4] ?? ""], i != j { tables[i].references.insert(tables[j].qualified) }
        }

        let views = try rows("""
            SELECT c.oid::text, n.nspname, c.relname, c.relkind::text, pg_get_viewdef(c.oid), array_to_string(c.reloptions, ', '),
                   obj_description(c.oid, 'pg_class')
            FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
            WHERE c.relkind IN ('v', 'm') AND \(scope) AND \(Self.notExtension("pg_class", "c.oid"))
            ORDER BY n.nspname, c.relname
            """)
        let viewDeps = try rows("""
            SELECT DISTINCT r.ev_class::text, d.refobjid::text FROM pg_rewrite r
            JOIN pg_depend d ON d.classid = 'pg_rewrite'::regclass AND d.objid = r.oid AND d.refclassid = 'pg_class'::regclass
            WHERE d.refobjid <> r.ev_class
            """)
        let viewOids = Set(views.compactMap { $0[0] })
        var viewDependsOn: [String: Set<String>] = [:]
        for r in viewDeps { if let a = r[0], let b = r[1], viewOids.contains(a), viewOids.contains(b) { viewDependsOn[a, default: []].insert(b) } }
        let viewOrder = DependencyOrder.sort(views.compactMap { $0[0] }, dependsOn: viewDependsOn)
        let viewByOid = Dictionary(uniqueKeysWithValues: views.map { ($0[0] ?? "", $0) })
        let relOids = oidList + (viewOids.isEmpty ? "" : "," + viewOids.joined(separator: ","))

        let indexes = try rows("""
            SELECT i.indrelid::text, pg_get_indexdef(i.indexrelid) FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid
            WHERE i.indrelid IN (\(relOids))
              AND NOT EXISTS (SELECT 1 FROM pg_constraint c WHERE c.conindid = i.indexrelid AND c.contype IN ('p', 'u', 'x'))
            ORDER BY i.indrelid, ic.relname
            """)
        let kind = version >= 110000 ? "p.prokind::text" : "CASE WHEN p.proisagg THEN 'a' WHEN p.proiswindow THEN 'w' ELSE 'f' END"
        let functions = try rows("""
            SELECT n.nspname, p.proname, pg_get_function_identity_arguments(p.oid), \(kind), pg_get_functiondef(p.oid)
            FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
            WHERE \(scope) AND \(Self.notExtension("pg_proc", "p.oid")) AND \(kind) IN ('f', 'p', 'w')
            ORDER BY p.oid
            """)
        let triggers = try rows("""
            SELECT t.tgrelid::text, t.tgname, pg_get_triggerdef(t.oid), t.tgenabled::text
            FROM pg_trigger t WHERE NOT t.tgisinternal AND t.tgrelid IN (\(relOids)) ORDER BY t.tgrelid, t.tgname
            """)
        report.notCarried = try notCarried()

        // Order: tables after those they reference (any order works, the keys are added after the data).
        var refs: [String: Set<String>] = [:]
        for t in tables { refs[t.qualified] = t.references }
        let tableOrder = DependencyOrder.sort(tables.map(\.qualified), dependsOn: refs)
        let tableByName = Dictionary(uniqueKeysWithValues: tables.map { ($0.qualified, $0) })
        let ordered = tableOrder.compactMap { tableByName[$0] }

        // MARK: header and DROP section
        var objects = DumpObjects()
        objects.tables = ordered.map(\.qualified)
        objects.views = viewOrder.compactMap { viewByOid[$0].map { ($0[1] ?? "") + "." + ($0[2] ?? "") } }
        objects.functions = functions.map { ($0[0] ?? "") + "." + ($0[1] ?? "") + "(" + ($0[2] ?? "") + ")" }
        objects.sequences = sequences.filter { $0.ownerTable == nil }.map { $0.schema + "." + $0.name }
        objects.types = enums.map { ($0[0] ?? "") + "." + ($0[1] ?? "") } + otherTypes.map { ($0[1] ?? "") + "." + ($0[2] ?? "") }
        report.objects = objects

        var head = SQLDumpHeader.firstLine(dialect: "postgres")
        head += "-- niu:source " + SQLDumpHeader.json(source.merging(["server": "PostgreSQL \(version)"]) { a, _ in a }) + "\n"
        head += "-- niu:objects " + SQLDumpHeader.json(objects.json) + "\n"
        head += "--\n-- Written by Niu's built-in backup, not pg_dump. Restore it with Niu (Restore…) or psql.\n"
        for line in report.notCarried { head += "-- Not carried: \(line)\n" }
        head += """

            SET client_encoding = 'UTF8';
            SET standard_conforming_strings = on;
            SET check_function_bodies = false;
            SET client_min_messages = warning;
            SET search_path = pg_catalog, public;
            SET TimeZone = 'UTC';
            SET DateStyle = 'ISO, YMD';
            SET IntervalStyle = 'postgres';
            SET extra_float_digits = 3;

            -- niu:\(SQLDumpHeader.dropsBegin)

            """
        for oid in viewOrder.reversed() {
            guard let v = viewByOid[oid] else { continue }
            head += "DROP \(v[3] == "m" ? "MATERIALIZED VIEW" : "VIEW") IF EXISTS \(q(v[1] ?? "", v[2] ?? ""));\n"
        }
        for t in ordered.reversed() { head += "DROP TABLE IF EXISTS \(q(t.schema, t.name));\n" }
        for f in functions.reversed() {
            head += "DROP \(f[3] == "p" ? "PROCEDURE" : "FUNCTION") IF EXISTS \(q(f[0] ?? "", f[1] ?? ""))(\(f[2] ?? ""));\n"
        }
        for s in sequences where s.ownerTable == nil { head += "DROP SEQUENCE IF EXISTS \(q(s.schema, s.name));\n" }
        for t in otherTypes.reversed() { head += "DROP \(t[0] == "d" ? "DOMAIN" : "TYPE") IF EXISTS \(q(t[1] ?? "", t[2] ?? ""));\n" }
        for e in enums.reversed() { head += "DROP TYPE IF EXISTS \(q(e[0] ?? "", e[1] ?? ""));\n" }
        head += "-- niu:\(SQLDumpHeader.dropsEnd)\n\n"
        try sink.write(head)

        // MARK: definitions before the data
        var ddl = ""
        for s in schemas where s != "public" { ddl += "CREATE SCHEMA IF NOT EXISTS \(id(s));\n" }
        for e in extensions { ddl += "CREATE EXTENSION IF NOT EXISTS \(id(e[0] ?? "")) WITH SCHEMA \(id(e[1] ?? ""));\n" }
        for e in enums {
            let labels = (try? JSONSerialization.jsonObject(with: Data((e[2] ?? "[]").utf8)) as? [String]) ?? []
            ddl += "CREATE TYPE \(q(e[0] ?? "", e[1] ?? "")) AS ENUM (\(labels.map(DumpLiteral.pgQuote).joined(separator: ", ")));\n"
            report.types += 1
        }
        for t in otherTypes {
            let name = q(t[1] ?? "", t[2] ?? "")
            if t[0] == "d" {
                var s = "CREATE DOMAIN \(name) AS \(t[3] ?? "")"
                if let coll = t[7] ?? nil { s += " COLLATE \(coll)" }
                if let def = t[5] ?? nil { s += " DEFAULT \(def)" }
                if t[4] == "t" { s += " NOT NULL" }
                let checks = (try? JSONSerialization.jsonObject(with: Data((t[6] ?? "[]").utf8)) as? [[String]]) ?? []
                for c in checks where c.count == 2 { s += " CONSTRAINT \(id(c[0])) \(c[1])" }
                ddl += s + ";\n"
            } else {
                let fields = (try? JSONSerialization.jsonObject(with: Data((t[8] ?? "[]").utf8)) as? [[String]]) ?? []
                ddl += "CREATE TYPE \(name) AS (\(fields.filter { $0.count == 2 }.map { id($0[0]) + " " + $0[1] }.joined(separator: ", ")));\n"
            }
            report.types += 1
        }
        for s in sequences where !s.identity {
            ddl += "CREATE SEQUENCE \(q(s.schema, s.name)) AS \(s.type)\(sequenceOptions(s));\n"
            report.sequences += 1
        }
        for f in functions {
            ddl += (f[4] ?? "").trimmingCharacters(in: .whitespacesAndNewlines) + ";\n"
            report.functions += 1
        }
        for t in ordered {
            ddl += "\n" + createTable(t, sequences: sequences) + "\n"
            if let c = t.comment { ddl += "COMMENT ON TABLE \(q(t.schema, t.name)) IS \(DumpLiteral.pgQuote(c));\n" }
            for c in t.columns { if let cm = c.comment { ddl += "COMMENT ON COLUMN \(q(t.schema, t.name)).\(id(c.name)) IS \(DumpLiteral.pgQuote(cm));\n" } }
        }
        for s in sequences where !s.identity {
            if let os = s.ownerSchema, let ot = s.ownerTable, let col = s.ownerColumn {
                ddl += "ALTER SEQUENCE \(q(s.schema, s.name)) OWNED BY \(q(os, ot)).\(id(col));\n"
            }
        }
        try sink.write(ddl + "\n")

        // MARK: data
        let estimate = ordered.reduce(Int64(0)) { $0 + $1.estimate }
        counters.update { $0.phase = L("Writing the rows…"); $0.itemsTotal = ordered.count; $0.rowsEstimate = estimate }
        for t in ordered {
            try counters.check()
            counters.update { $0.item = t.qualified }
            report.rows += try dumpRows(t)
            report.tables += 1
            counters.update { $0.itemsDone += 1 }
        }

        // MARK: after the data
        counters.update { $0.phase = L("Writing keys, indexes, views and triggers…") }
        var post = "\n-- Sequence values\n"
        for s in sequences {
            let name = DumpLiteral.pgQuote(q(s.schema, s.name))
            if let v = s.lastValue { post += "SELECT pg_catalog.setval(\(name), \(v), true);\n" }
            else { post += "SELECT pg_catalog.setval(\(name), \(s.start), false);\n" }
        }
        post += "\n-- Keys and constraints\n"
        let names = Dictionary(uniqueKeysWithValues: tables.map { ($0.oid, q($0.schema, $0.name)) })
        for c in constraints where c[2] != "f" {
            guard let t = names[c[0] ?? ""] else { continue }
            post += "ALTER TABLE ONLY \(t) ADD CONSTRAINT \(id(c[1] ?? "")) \(c[3] ?? "");\n"
        }
        for c in constraints where c[2] == "f" {
            guard let t = names[c[0] ?? ""] else { continue }
            post += "ALTER TABLE ONLY \(t) ADD CONSTRAINT \(id(c[1] ?? "")) \(c[3] ?? "");\n"
        }
        post += "\n-- Indexes\n"
        for i in indexes where !viewOids.contains(i[0] ?? "") { post += (i[1] ?? "") + ";\n"; report.indexes += 1 }
        post += "\n-- Views\n"
        for oid in viewOrder {
            guard let v = viewByOid[oid] else { continue }
            let name = q(v[1] ?? "", v[2] ?? "")
            var def = (v[4] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            if def.hasSuffix(";") { def.removeLast() }
            let with = (v[5] ?? nil).flatMap { $0.isEmpty ? nil : " WITH (\($0))" } ?? ""
            if v[3] == "m" {
                post += "CREATE MATERIALIZED VIEW \(name)\(with) AS\n\(def)\nWITH DATA;\n"
            } else {
                post += "CREATE VIEW \(name)\(with) AS\n\(def);\n"
            }
            if let c = v[6] ?? nil { post += "COMMENT ON \(v[3] == "m" ? "MATERIALIZED VIEW" : "VIEW") \(name) IS \(DumpLiteral.pgQuote(c));\n" }
            report.views += 1
        }
        for i in indexes where viewOids.contains(i[0] ?? "") { post += (i[1] ?? "") + ";\n"; report.indexes += 1 }
        post += "\n-- Triggers\n"
        let allNames = names.merging(Dictionary(uniqueKeysWithValues: views.map { ($0[0] ?? "", q($0[1] ?? "", $0[2] ?? "")) })) { a, _ in a }
        for t in triggers {
            post += (t[2] ?? "") + ";\n"
            if t[3] == "D", let rel = allNames[t[0] ?? ""] { post += "ALTER TABLE \(rel) DISABLE TRIGGER \(id(t[1] ?? ""));\n" }
            report.triggers += 1
        }
        try sink.write(post)
        counters.update { $0.item = "" }
        return report
    }

    private func sequenceOptions(_ s: Sequence) -> String {
        " START WITH \(s.start) INCREMENT BY \(s.increment) MINVALUE \(s.min) MAXVALUE \(s.max) CACHE \(s.cache)\(s.cycle ? " CYCLE" : " NO CYCLE")"
    }

    private func createTable(_ t: Table, sequences: [Sequence]) -> String {
        var lines: [String] = []
        for c in t.columns {
            var l = "    \(id(c.name)) \(c.type)"
            if let coll = c.collation { l += " COLLATE \(coll)" }
            if c.generated == "s" || c.generated == "v" {
                l += " GENERATED ALWAYS AS (\(c.defaultExpr ?? "NULL")) \(c.generated == "s" ? "STORED" : "VIRTUAL")"
            } else if c.identity == "a" || c.identity == "d" {
                l += c.identity == "a" ? " GENERATED ALWAYS AS IDENTITY" : " GENERATED BY DEFAULT AS IDENTITY"
                if let s = sequences.first(where: { $0.identity && $0.ownerSchema == t.schema && $0.ownerTable == t.name && $0.ownerColumn == c.name }) {
                    l += " (SEQUENCE NAME \(q(s.schema, s.name))\(sequenceOptions(s)))"
                }
            } else if let d = c.defaultExpr {
                l += " DEFAULT \(d)"
            }
            if c.notNull { l += " NOT NULL" }
            lines.append(l)
        }
        let with = t.options.map { " WITH (\($0))" } ?? ""
        return "CREATE \(t.unlogged ? "UNLOGGED " : "")TABLE \(q(t.schema, t.name)) (\n\(lines.joined(separator: ",\n"))\n)\(with);"
    }

    private func dumpRows(_ t: Table) throws -> Int64 {
        let cols = t.columns.filter { $0.generated.isEmpty }
        let name = q(t.schema, t.name)
        var n: Int64 = 0
        try sink.write("\n-- Data of \(name)\n")
        if cols.isEmpty {
            // A table whose every column is generated (or that has none): one DEFAULT VALUES per row.
            let cell = try driver.query("SELECT count(*) FROM ONLY \(name)").rows.first?.first ?? nil
            let count = Int64(cell ?? "0") ?? 0
            var text = ""
            for _ in 0..<count { text += "INSERT INTO \(name) DEFAULT VALUES;\n" }
            try sink.write(text)
            counters.update { $0.rows += count }
            return count
        }
        let kinds: [LiteralKind] = cols.map { c in
            switch c.category {
            case "B": return .boolean
            case "N": return .number
            default: return .text
            }
        }
        let overriding = cols.contains { $0.identity == "a" } ? " OVERRIDING SYSTEM VALUE" : ""
        var batcher = InsertBatcher(head: "INSERT INTO \(name) (\(cols.map { id($0.name) }.joined(separator: ", ")))\(overriding) VALUES")
        let select = "SELECT \(cols.map { id($0.name) }.joined(separator: ", ")) FROM ONLY \(name)"
        let sink = self.sink, counters = self.counters
        _ = try driver.stream(select, batch: readBatch) { batch in
            try counters.check()
            var text = ""
            for row in batch {
                var values: [String] = []
                values.reserveCapacity(row.count)
                for (i, v) in row.enumerated() { values.append(DumpLiteral.postgres(v, kinds[i])) }
                if let s = batcher.add(values) { text += s }
            }
            try sink.write(text)
            n += Int64(batch.count)
            counters.update { $0.rows += Int64(batch.count); $0.bytes = sink.fileBytes }
        }
        if let s = batcher.flush() { try sink.write(s) }
        return n
    }

    /// One line per kind of object the database has and the file leaves out.
    private func notCarried() throws -> [String] {
        let scope = Self.scope
        let aggregate = try driver.serverVersionNumber() >= 110000 ? "p.prokind = 'a'" : "p.proisagg"
        let r = try rows("""
            SELECT
              (SELECT count(*) FROM pg_policy pol JOIN pg_class c ON c.oid = pol.polrelid JOIN pg_namespace n ON n.oid = c.relnamespace WHERE \(scope)),
              (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relrowsecurity AND \(scope)),
              (SELECT count(*) FROM pg_largeobject_metadata),
              (SELECT count(*) FROM pg_event_trigger),
              (SELECT count(*) FROM pg_publication),
              (SELECT count(*) FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace WHERE \(scope) AND \(Self.notExtension("pg_proc", "p.oid")) AND \(aggregate)),
              (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relkind = 'f' AND \(scope)),
              (SELECT count(*) FROM pg_rewrite rw JOIN pg_class c ON c.oid = rw.ev_class JOIN pg_namespace n ON n.oid = c.relnamespace WHERE rw.rulename <> '_RETURN' AND \(scope)),
              (SELECT count(*) FROM pg_type t JOIN pg_namespace n ON n.oid = t.typnamespace WHERE t.typtype = 'r' AND \(scope) AND \(Self.notExtension("pg_type", "t.oid"))),
              (SELECT count(*) FROM pg_operator o JOIN pg_namespace n ON n.oid = o.oprnamespace WHERE \(scope) AND \(Self.notExtension("pg_operator", "o.oid"))),
              (SELECT count(*) FROM pg_statistic_ext s JOIN pg_namespace n ON n.oid = s.stxnamespace WHERE \(scope)),
              (SELECT count(*) FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.relacl IS NOT NULL AND \(scope))
            """).first ?? []
        let labels = [L("row-level security policies"), L("tables with row-level security on"), L("large objects"), L("event triggers"),
                      L("publications"), L("aggregates"), L("foreign tables"), L("rules"), L("range types"), L("operators"),
                      L("extended statistics"), L("tables and views with granted privileges")]
        var out: [String] = []
        for (i, label) in labels.enumerated() where i < r.count {
            if let n = Int(r[i] ?? "0"), n > 0 { out.append("\(n) \(label)") }
        }
        return out
    }
}
