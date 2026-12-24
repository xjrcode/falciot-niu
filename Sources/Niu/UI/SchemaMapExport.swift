import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// The Schema Map as a file: a PDF or a PNG of the map as it is drawn, and a Mermaid `erDiagram` of its tables and
/// relations. All three are of what is on the map (the focused table and its reach, the whole schema, a path), not of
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

    /// The tables on the map with the columns the map shows for them (Keys, All or None) and the relations between
    /// them.
    @MainActor static func mermaid(_ m: SchemaMapModel) -> String {
        let shown = Set(m.visible)
        let tables = m.visible.map { (id: $0, title: m.title($0), rows: m.rows(of: $0).filter { !$0.more }) }
        let relations = m.graph.relations.filter { shown.contains($0.from.id) && shown.contains($0.to.id) }
            .map { (from: $0.from.id, to: $0.to.id, label: $0.columns.joined(separator: ", ")) }
        return mermaid(tables: tables, relations: relations)
    }

    /// A Mermaid word: letters, digits and "_", starting with a letter. Anything else becomes "_".
    nonisolated static func word(_ s: String, start: String) -> String {
        var out = ""
        for u in s.unicodeScalars { out.unicodeScalars.append(u.isASCII && (CharacterSet.alphanumerics.contains(u) || u == "_") ? u : "_") }
        if !(out.unicodeScalars.first.map { CharacterSet.letters.contains($0) } ?? false) { out = start + out }
        return out
    }

    private nonisolated static func quoted(_ s: String) -> String { "\"" + s.replacingOccurrences(of: "\"", with: "'") + "\"" }

    /// An `erDiagram`. The table that holds the key is the "many" end (`}o`) and the one it references the "one"
    /// (`||`), as the map draws them. A name Mermaid cannot take as it is goes as a word of its own, with the real
    /// name beside it: a table's as its alias, a column's as its comment.
    nonisolated static func mermaid(tables: [(id: String, title: String, rows: [SchemaNodeRow])],
                                    relations: [(from: String, to: String, label: String)]) -> String {
        var names: [String: String] = [:]
        var taken = Set<String>()
        var out = ["erDiagram"]
        for t in tables {
            var name = word(t.title, start: "t_")
            var n = 2
            while taken.contains(name) { name = word(t.title, start: "t_") + "_" + String(n); n += 1 }
            taken.insert(name)
            names[t.id] = name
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
            out.append("    " + a + " }o--|| " + b + " : " + quoted(r.label.isEmpty ? "references" : r.label))
        }
        return out.joined(separator: "\n") + "\n"
    }
}

/// The header's Export menu of the Schema Map.
struct SchemaMapExportMenu: View {
    let model: SchemaMapModel

    var body: some View {
        Menu {
            Button { save("pdf", .pdf) { SchemaMapExport.pdf(model) } } label: { Text(verbatim: "PDF…") }
            Button { save("png", .png) { SchemaMapExport.png(model) } } label: { Text(verbatim: "PNG…") }
            Button { save("mmd", UTType(filenameExtension: "mmd") ?? .plainText) { SchemaMapExport.mermaid(model).data(using: .utf8) } } label: { Text(verbatim: "Mermaid…") }
            Divider()
            Button(L("Copy as Image")) { copyImage() }
            Button(L("Copy as Mermaid")) { copyToPasteboard(SchemaMapExport.mermaid(model)) }
        } label: {
            Label(L("Export"), systemImage: "square.and.arrow.up")
        }
        .fixedSize()
        .disabled(model.visible.isEmpty)
        .help(L("Export the map as it is drawn: PDF, PNG or a Mermaid diagram"))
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
