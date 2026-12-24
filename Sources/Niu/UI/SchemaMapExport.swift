import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The Schema Map as a file: a PDF or a PNG of the map as it is drawn, and its tables and relations as text: a
/// Mermaid `erDiagram`, DBML, a PlantUML entity diagram and SQL `CREATE TABLE`s. All are of what is on the map (the focused table and its reach, the whole schema, a path), not of
/// the whole database, and of all of it, not of the part the window shows.
enum SchemaMapExport {
    static let margin: CGFloat = 48
    /// A PNG is two pixels a point, fewer when its longest side would pass this many pixels.
    static let pixelCap: CGFloat = 8000

    /// A view of its own with the whole map at its natural size, in the light appearance: a file is read on white.
    @MainActor private static func canvas(_ m: SchemaMapModel) -> SchemaMapCanvas? {
        var box = CGRect.null
        for id in m.visible { if let f = m.frame(of: id) { box = box.union(f) } }
        guard !box.isNull else { return nil }
        let v = SchemaMapCanvas(frame: CGRect(x: 0, y: 0, width: (box.width + 2 * margin).rounded(.up), height: (box.height + 2 * margin).rounded(.up)))
        v.appearance = NSAppearance(named: .aqua)
        v.model = m
        v.fixed = (1, CGPoint(x: margin - box.minX, y: margin - box.minY))
        return v
    }

    @MainActor static func pdf(_ m: SchemaMapModel) -> Data? {
        guard let v = canvas(m) else { return nil }
        var data: Data?
        v.effectiveAppearance.performAsCurrentDrawingAppearance { data = v.dataWithPDF(inside: v.bounds) }
        return data
    }

    @MainActor static func png(_ m: SchemaMapModel) -> Data? {
        guard let v = canvas(m) else { return nil }
        let density = min(2, pixelCap / max(v.bounds.width, v.bounds.height))
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((v.bounds.width * density).rounded()), pixelsHigh: Int((v.bounds.height * density).rounded()),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        rep.size = v.bounds.size
        v.effectiveAppearance.performAsCurrentDrawingAppearance { v.cacheDisplay(in: v.bounds, to: rep) }
        return rep.representation(using: .png, properties: [:])
    }

    /// The tables on the map and the relations between them, as the text formats take them. `keys`: with Columns at
    /// None the tables still bring their key columns (DBML and SQL say a relation by its columns).
    @MainActor static func content(_ m: SchemaMapModel, keys: Bool) -> (tables: [SchemaExportTable], relations: [SchemaExportRelation]) {
        let shown = Set(m.visible)
        let current = m.space?.currentSchema
        let tables = m.visible.map { id -> SchemaExportTable in
            let t = m.graph.table(id)
            let schema = t?.schema.flatMap { $0.isEmpty || $0 == current ? nil : $0 }
            return SchemaExportTable(id: id, schema: schema, name: t?.name ?? id, rows: m.exportRows(of: id, keys: keys))
        }
        let relations = m.graph.relations.filter { shown.contains($0.from.id) && shown.contains($0.to.id) }
            .map { SchemaExportRelation(from: $0.from.id, to: $0.to.id, columns: $0.columns, refColumns: $0.refColumns) }
        return (tables, relations)
    }

    @MainActor static func text(_ format: SchemaExportFormat, _ m: SchemaMapModel) -> String {
        switch format {
        case .mermaid: let c = content(m, keys: false); return mermaid(tables: c.tables, relations: c.relations)
        case .plantUML: let c = content(m, keys: false); return plantUML(tables: c.tables, relations: c.relations)
        case .dbml: let c = content(m, keys: true); return dbml(tables: c.tables, relations: c.relations)
        case .sql: let c = content(m, keys: true); return sql(tables: c.tables, relations: c.relations)
        }
    }

    /// A word for Mermaid and PlantUML: letters, digits and "_", starting with a letter. Anything else becomes "_".
    nonisolated static func word(_ s: String, start: String) -> String {
        var out = ""
        for u in s.unicodeScalars { out.unicodeScalars.append(u.isASCII && (CharacterSet.alphanumerics.contains(u) || u == "_") ? u : "_") }
        if !(out.unicodeScalars.first.map { CharacterSet.letters.contains($0) } ?? false) { out = start + out }
        return out
    }

    private nonisolated static func quoted(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "'") + "\"" }
    /// An identifier in double quotes, a quote inside it doubled (SQL).
    private nonisolated static func ident(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }

    /// A word of its own for each table, the same table never twice.
    private nonisolated static func words(_ tables: [SchemaExportTable]) -> [String: String] {
        var names: [String: String] = [:]
        var taken = Set<String>()
        for t in tables {
            let base = word(t.title, start: "t_")
            var name = base
            var n = 2
            while taken.contains(name) { name = base + "_" + String(n); n += 1 }
            taken.insert(name)
            names[t.id] = name
        }
        return names
    }

    /// An `erDiagram`. The table that holds the key is the "many" end (`}o`) and the one it references the "one"
    /// (`||`), as the map draws them. A name Mermaid cannot take as it is goes as a word of its own, with the real
    /// name beside it: a table's as its alias, a column's as its comment.
    nonisolated static func mermaid(tables: [SchemaExportTable], relations: [SchemaExportRelation]) -> String {
        let names = words(tables)
        var out = ["erDiagram"]
        for t in tables {
            let name = names[t.id] ?? t.title
            let head = "    " + name + (name == t.title ? "" : "[" + quoted(t.title) + "]")
            guard !t.rows.isEmpty else { out.append(head); continue }
            out.append(head + " {")
            for r in t.rows {
                let column = word(r.name, start: "c_")
                let type = r.type.isEmpty ? "unknown" : word(r.type.lowercased(), start: "t_").split(separator: "_", omittingEmptySubsequences: true).joined(separator: "_")
                var line = "        " + (type.isEmpty ? "unknown" : type) + " " + column
                let keys = [r.primary ? "PK" : nil, r.foreign ? "FK" : nil].compactMap { $0 }
                if !keys.isEmpty { line += " " + keys.joined(separator: ", ") }
                if column != r.name { line += " " + quoted(r.name) }
                out.append(line)
            }
            out.append("    }")
        }
        for r in relations {
            guard let a = names[r.from], let b = names[r.to] else { continue }
            out.append("    " + a + " }o--|| " + b + " : " + quoted(r.columns.isEmpty ? "references" : r.columns.joined(separator: ", ")))
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// A PlantUML entity diagram in the same notation: each table an `entity` with its real name and a word as its
    /// alias, the primary key above the line, and `}o--||` from the key's table to the one it references.
    nonisolated static func plantUML(tables: [SchemaExportTable], relations: [SchemaExportRelation]) -> String {
        let names = words(tables)
        var out = ["@startuml", "hide circle", "skinparam linetype ortho", ""]
        func line(_ r: SchemaNodeRow) -> String {
            var l = "  " + (r.notNull || r.primary ? "* " : "") + r.name
            if !r.type.isEmpty { l += " : " + r.type.lowercased() }
            if r.primary { l += " <<PK>>" }
            if r.foreign { l += " <<FK>>" }
            return l
        }
        for t in tables {
            out.append("entity " + quoted(t.title) + " as " + (names[t.id] ?? "t") + " {")
            let primary = t.rows.filter(\.primary), rest = t.rows.filter { !$0.primary }
            out += primary.map(line)
            if !primary.isEmpty, !rest.isEmpty { out.append("  --") }
            out += rest.map(line)
            out.append("}")
            out.append("")
        }
        for r in relations {
            guard let a = names[r.from], let b = names[r.to] else { continue }
            out.append(a + " }o--|| " + b + (r.columns.isEmpty ? "" : " : " + r.columns.joined(separator: ", ")))
        }
        out.append("@enduml")
        return out.joined(separator: "\n") + "\n"
    }

    /// A type as DBML takes it: as it is when it is one word (with its size, `varchar(20)`), else in quotes.
    private nonisolated static func dbmlType(_ type: String) -> String {
        let t = type.lowercased()
        guard !t.isEmpty else { return "unknown" }
        let plain = t.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "_(),".unicodeScalars.contains($0)) }
        return plain ? t : quoted(t)
    }

    /// DBML: a `Table` per table and a `Ref` per relation, from the key's columns to the columns they reference
    /// (`>`: many to one). A primary key of several columns is an index marked `pk`.
    nonisolated static func dbml(tables: [SchemaExportTable], relations: [SchemaExportRelation]) -> String {
        var out: [String] = []
        var called: [String: String] = [:]
        for t in tables {
            let name = (t.schema.map { quoted($0) + "." } ?? "") + quoted(t.name)
            called[t.id] = name
            let primary = t.rows.filter(\.primary)
            out.append("Table " + name + " {")
            for r in t.rows {
                var settings: [String] = []
                if r.primary, primary.count == 1 { settings.append("pk") }
                if r.notNull, !(r.primary && primary.count == 1) { settings.append("not null") }
                out.append("  " + quoted(r.name) + " " + dbmlType(r.type) + (settings.isEmpty ? "" : " [" + settings.joined(separator: ", ") + "]"))
            }
            if primary.count > 1 {
                out.append("")
                out.append("  indexes {")
                out.append("    (" + primary.map { quoted($0.name) }.joined(separator: ", ") + ") [pk]")
                out.append("  }")
            }
            out.append("}")
            out.append("")
        }
        func end(_ table: String, _ columns: [String]) -> String {
            table + "." + (columns.count == 1 ? quoted(columns[0]) : "(" + columns.map(quoted).joined(separator: ", ") + ")")
        }
        for r in relations where !r.columns.isEmpty && r.columns.count == r.refColumns.count {
            guard let a = called[r.from], let b = called[r.to] else { continue }
            out.append("Ref: " + end(a, r.columns) + " > " + end(b, r.refColumns))
        }
        return out.joined(separator: "\n") + "\n"
    }

    /// SQL that makes the tables again: `CREATE TABLE` with the columns' own types as the source gives them and the
    /// primary key, then each relation as an `ALTER TABLE … ADD FOREIGN KEY`, so the order of the tables does not
    /// matter. Standard quoting ("name"), whatever the source: it is a description to read or to bring into another
    /// tool, not a backup. A table whose columns are not known is a comment.
    nonisolated static func sql(tables: [SchemaExportTable], relations: [SchemaExportRelation]) -> String {
        var out: [String] = []
        var called: [String: String] = [:]
        for t in tables {
            let name = (t.schema.map { ident($0) + "." } ?? "") + ident(t.name)
            called[t.id] = name
            guard !t.rows.isEmpty else { out.append("-- " + name + ": its columns are not known"); out.append(""); continue }
            var lines = t.rows.map { "    " + ident($0.name) + " " + ($0.type.isEmpty ? "TEXT" : $0.type) + ($0.notNull || $0.primary ? " NOT NULL" : "") }
            let primary = t.rows.filter(\.primary)
            if !primary.isEmpty { lines.append("    PRIMARY KEY (" + primary.map { ident($0.name) }.joined(separator: ", ") + ")") }
            out.append("CREATE TABLE " + name + " (")
            out.append(lines.joined(separator: ",\n"))
            out.append(");")
            out.append("")
        }
        let known = Set(tables.filter { !$0.rows.isEmpty }.map(\.id))
        for r in relations where !r.columns.isEmpty && r.columns.count == r.refColumns.count && known.contains(r.from) && known.contains(r.to) {
            guard let a = called[r.from], let b = called[r.to] else { continue }
            out.append("ALTER TABLE " + a + " ADD FOREIGN KEY (" + r.columns.map(ident).joined(separator: ", ") + ") REFERENCES " + b
                       + " (" + r.refColumns.map(ident).joined(separator: ", ") + ");")
        }
        return out.joined(separator: "\n") + "\n"
    }
}

/// The text formats of the Schema Map's export.
enum SchemaExportFormat: CaseIterable {
    case mermaid, dbml, plantUML, sql

    /// Names of products and of a language: the same in every language of the app.
    var title: String {
        switch self {
        case .mermaid: return "Mermaid"
        case .dbml: return "DBML"
        case .plantUML: return "PlantUML"
        case .sql: return "SQL (CREATE TABLE)"
        }
    }

    var fileExtension: String {
        switch self {
        case .mermaid: return "mmd"
        case .dbml: return "dbml"
        case .plantUML: return "puml"
        case .sql: return "sql"
        }
    }
}

struct SchemaExportTable: Sendable {
    var id: String
    /// Only when it is not the schema on screen.
    var schema: String? = nil
    var name: String
    var rows: [SchemaNodeRow]
    var title: String { (schema.map { $0 + "." } ?? "") + name }
}

struct SchemaExportRelation: Sendable {
    /// The table that holds the key, and the one it references.
    var from: String
    var to: String
    var columns: [String]
    var refColumns: [String]
}

/// The header's Export menu of the Schema Map.
struct SchemaMapExportMenu: View {
    let model: SchemaMapModel

    var body: some View {
        Menu {
            Button { save("pdf", .pdf) { SchemaMapExport.pdf(model) } } label: { Text(verbatim: "PDF…") }
            Button { save("png", .png) { SchemaMapExport.png(model) } } label: { Text(verbatim: "PNG…") }
            ForEach(SchemaExportFormat.allCases, id: \.self) { f in
                Button { save(f.fileExtension, UTType(filenameExtension: f.fileExtension) ?? .plainText) { SchemaMapExport.text(f, model).data(using: .utf8) } } label: { Text(verbatim: f.title + "…") }
            }
            Divider()
            Button(L("Copy as Image")) { copyImage() }
            Menu(L("Copy as Text")) {
                ForEach(SchemaExportFormat.allCases, id: \.self) { f in
                    Button { copyToPasteboard(SchemaMapExport.text(f, model)) } label: { Text(verbatim: f.title) }
                }
            }
        } label: {
            Label(L("Export"), systemImage: "square.and.arrow.up")
        }
        .fixedSize()
        .disabled(model.visible.isEmpty)
        .help(L("Export the map as it is drawn, or its tables and relations as text"))
    }

    private func save(_ ext: String, _ type: UTType, _ make: @escaping @MainActor () -> Data?) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = "schema-map." + ext
        panel.canCreateDirectories = true
        panel.begin { answer in
            guard answer == .OK, let url = panel.url else { return }
            MainActor.assumeIsolated {
                guard let data = make() else { model.error = L("The map could not be exported."); return }
                do { try data.write(to: url, options: .atomic) } catch { model.error = error.localizedDescription }
            }
        }
    }

    private func copyImage() {
        guard let data = SchemaMapExport.png(model), let image = NSImage(data: data) else { model.error = L("The map could not be exported."); return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
    }
}
