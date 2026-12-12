import SwiftUI
import AppKit

// Sheets of a collection tab for pasting, exporting and importing documents, and the progress strip of a running one.

/// The running paste, import, export or Copy All, with its Cancel button.
struct MongoTransferStrip: View {
    let progress: MongoTransferProgress

    var body: some View {
        HStack(spacing: 10) {
            Text(verbatim: progress.title).lineLimit(1)
            if let f = progress.fraction { ProgressView(value: f).frame(maxWidth: 240) } else { ProgressView().controlSize(.small) }
            Text(verbatim: countText).monospacedDigit().foregroundStyle(.secondary)
            Spacer()
            Button(progress.cancelRequested ? "Cancelling…" : "Cancel") { progress.cancel() }
                .disabled(progress.cancelRequested)
        }
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    private var countText: String {
        if let t = progress.total { return String(format: L("%d of %d documents"), progress.done, t) }
        return String(format: L("%d documents"), progress.done)
    }
}

/// A short preview of documents, one per line.
private struct DocumentPreview: View {
    let docs: [BSONDocument]
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(docs.enumerated()), id: \.offset) { _, d in
                    Text(verbatim: MongoTablePreview.text(.document(d), max: 400))
                        .font(.system(size: 11, design: .monospaced)).lineLimit(2).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(8)
        }
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: .separatorColor)))
    }
}

// MARK: - Paste

struct MongoPasteSheet: View {
    @State var draft: PasteDraft
    let model: MongoCollectionModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: String(format: L("Paste %d documents into %@"), draft.parsed.docs.count, model.collection)).font(.headline)
            Text(verbatim: shapeText).foregroundStyle(.secondary)
            Text(verbatim: draft.parsed.docs.count > 5 ? L("The first 5:") : L("Documents:")).font(.subheadline)
            DocumentPreview(docs: Array(draft.parsed.docs.prefix(5))).frame(minHeight: 110, maxHeight: 180)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: idText).fixedSize(horizontal: false, vertical: true)
                Picker("", selection: $draft.newIDs) {
                    Text("Keep their _id (a document whose _id already exists fails and is listed)").tag(false)
                    Text("Give every document a new _id").tag(true)
                }
                .pickerStyle(.radioGroup).labelsHidden()
                .disabled(draft.withID == 0)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button { model.insertPasted(draft); dismiss() } label: {
                    Text(verbatim: String(format: L("Insert %d Documents"), draft.parsed.docs.count))
                }
                .primaryAction()
            }
        }
        .padding(18)
        .frame(width: 560)
        .onChange(of: model.pasteDraft?.existing) { _, n in draft.existing = n; draft.checked = model.pasteDraft?.checked ?? 0 }
    }

    private var shapeText: String {
        switch draft.parsed.shape {
        case .array: return L("Read as a JSON array.")
        case .single: return L("Read as one document.")
        case .lines: return L("Read as one document per line (NDJSON).")
        }
    }

    private var idText: String {
        let n = draft.withID
        if n == 0 { return L("None of them has an _id: the server gives each one a new ObjectId.") }
        var s = String(format: L("%d of them have an _id."), n)
        if let e = draft.existing {
            if e == 0 { s += " " + L("None of those _ids is in the collection yet.") }
            else { s += " " + String(format: L("%d of those _ids are already in the collection."), e) }
            if draft.checked < n { s += " " + String(format: L("(Checked the first %d.)"), draft.checked) }
        } else {
            s += " " + L("Checking the collection for those _ids…")
        }
        if draft.repeated > 0 { s += " " + String(format: L("%d _ids are repeated in the pasted text."), draft.repeated) }
        return s
    }
}

// MARK: - Export

struct MongoExportSheet: View {
    @State var draft: ExportDraft
    let model: MongoCollectionModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: String(format: L("Export %@"), model.collection)).font(.headline)
            Form {
                Picker("Documents", selection: $draft.wholeCollection) {
                    Text(verbatim: L("Current query") + count(draft.queryCount)).tag(false)
                    Text(verbatim: L("Whole collection") + count(draft.collectionCount)).tag(true)
                }
                .pickerStyle(.radioGroup)
                if !draft.wholeCollection {
                    Text(verbatim: draft.query).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                        .lineLimit(3).textSelection(.enabled)
                    Text("Filter, projection and sort of the tab; every page.").font(.caption).foregroundStyle(.secondary)
                }
                Picker("File format", selection: $draft.options.format) {
                    ForEach(MongoExportFormat.allCases, id: \.self) { Text(verbatim: $0.title).tag($0) }
                }.valuePopUp()
                if draft.options.format == .csv {
                    Picker("Delimiter", selection: $draft.options.delimiter) {
                        Text("Comma").tag(Character(","))
                        Text("Semicolon").tag(Character(";"))
                        Text("Tab").tag(Character("\t"))
                    }.valuePopUp()
                    Toggle("Begin with a byte order mark (for Excel)", isOn: $draft.options.bom)
                    Toggle("Protect against formulas", isOn: $draft.options.formulaGuard)
                        .help("Text that starts with = + - or @ gets a ' in front, so a spreadsheet shows it instead of running it. Numbers are left as they are.")
                }
            }
            .formStyle(.grouped)
            Text(verbatim: formatNote).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Export…") { let d = draft; dismiss(); DispatchQueue.main.async { model.runExport(d) } }.primaryAction()
            }
        }
        .padding(18)
        .frame(width: 520)
        .onChange(of: model.exportDraft?.queryCount) { _, n in draft.queryCount = n }
        .onChange(of: model.exportDraft?.collectionCount) { _, n in draft.collectionCount = n }
    }

    private func count(_ n: Int?) -> String {
        guard let n else { return "" }
        return " · " + String(format: L("%d documents"), n)
    }

    private var formatNote: String {
        switch draft.options.format {
        case .json: return L("One JSON array of relaxed Extended JSON: ObjectId, dates, Int64, Decimal128 and binary keep their types when imported again.")
        case .ndjson: return L("One relaxed Extended JSON document per line, as mongoimport reads it. Types are kept.")
        case .csv: return L("One column per field, nested fields as dotted columns (address.city), arrays as JSON text. UTF-8, quoted as RFC 4180 says. Types are not stored: importing infers them again.")
        }
    }
}

// MARK: - Import

struct MongoImportSheet: View {
    @Bindable var model: MongoCollectionModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let draft = model.importDraft {
            content(draft)
        }
    }

    private func content(_ draft: ImportDraft) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: String(format: L("Import %@ into %@"), draft.url.lastPathComponent, model.collection)).font(.headline)
            if let p = draft.preview, p.fileSize > 0 {
                Text(verbatim: formatBytes(p.fileSize) + " · " + (draft.isCSV ? "CSV" : L("JSON or NDJSON"))).foregroundStyle(.secondary)
            }
            if draft.isCSV { csvOptions }
            preview(draft)
            Picker("_id", selection: binding(\.newIDs)) {
                Text("Keep the _id of the file (a document whose _id already exists fails and is listed)").tag(false)
                Text("Give every document a new _id").tag(true)
            }
            .pickerStyle(.radioGroup)
            HStack {
                Text("Documents are inserted in batches of 1,000; one that fails does not stop the others.")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Cancel") { model.importDraft = nil; dismiss() }.keyboardShortcut(.cancelAction)
                Button("Import") { model.runImport(draft); dismiss() }
                    .primaryAction()
                    .disabled(draft.preview?.error != nil || draft.preview == nil)
            }
        }
        .padding(18)
        .frame(width: 720)
        .frame(minHeight: 480)
    }

    private func binding<T>(_ key: WritableKeyPath<ImportDraft, T>) -> Binding<T> {
        Binding(get: { model.importDraft![keyPath: key] }, set: { model.importDraft?[keyPath: key] = $0 })
    }

    private var csvOptions: some View {
        HStack(spacing: 16) {
            Picker("Delimiter", selection: Binding(get: { model.importDraft?.csv.delimiter ?? "," },
                                                   set: { model.importDraft?.csv.delimiter = $0; model.loadImportPreview() })) {
                Text("Comma").tag(Character(","))
                Text("Semicolon").tag(Character(";"))
                Text("Tab").tag(Character("\t"))
                Text(verbatim: "|").tag(Character("|"))
            }.valuePopUp()
            .fixedSize()
            Picker("Empty cells", selection: Binding(get: { model.importDraft?.csv.empty ?? .omit },
                                                     set: { model.importDraft?.csv.empty = $0; model.loadImportPreview() })) {
                Text("Leave the field out").tag(MongoCSV.EmptyCells.omit)
                Text("null").tag(MongoCSV.EmptyCells.null)
                Text("Empty string").tag(MongoCSV.EmptyCells.emptyString)
            }.valuePopUp()
            .fixedSize()
            Toggle("Detect types", isOn: Binding(get: { model.importDraft?.csv.detectTypes ?? true },
                                                 set: { model.importDraft?.csv.detectTypes = $0; model.loadImportPreview() }))
            .help("Numbers, true/false, null, 24-hex ObjectIds, ISO dates and JSON objects or arrays; otherwise every cell is a string")
        }
        .controlSize(.small)
    }

    @ViewBuilder private func preview(_ draft: ImportDraft) -> some View {
        if let p = draft.preview {
            if let e = p.error {
                Text(verbatim: e).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else {
                let docs = p.items.compactMap { if case .document(let d, _, _) = $0 { return d } else { return nil } }
                let failures = p.items.compactMap { if case .failure(let line, let m) = $0 { return String(format: L("Line %d"), line) + ": " + m } else { return nil } }
                Text(verbatim: String(format: L("The first %d documents as they will be inserted:"), docs.count)).font(.subheadline)
                if draft.isCSV { CSVPreviewTable(header: p.header, paths: (try? MongoCSV.headerPaths(p.header))?.paths ?? [], docs: docs) }
                else { DocumentPreview(docs: docs).frame(minHeight: 160) }
                if !failures.isEmpty {
                    Text(verbatim: failures.prefix(3).joined(separator: "\n")).font(.caption).foregroundStyle(.red).lineLimit(4)
                }
            }
        } else {
            ProgressView().frame(maxWidth: .infinity, minHeight: 160)
        }
    }
}

/// The first rows of a CSV import: one column per header field with the type inferred for each cell.
private struct CSVPreviewTable: View {
    let header: [String]
    let paths: [[String]]
    let docs: [BSONDocument]

    var body: some View {
        ScrollView([.horizontal, .vertical]) {
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 3) {
                GridRow {
                    ForEach(Array(paths.enumerated()), id: \.offset) { _, p in
                        Text(verbatim: p.joined(separator: ".")).font(.system(size: 11, weight: .semibold, design: .monospaced))
                    }
                }
                GridRow {
                    ForEach(Array(paths.enumerated()), id: \.offset) { _, p in
                        Text(verbatim: columnType(p)).font(.system(size: 10)).foregroundStyle(.secondary)
                    }
                }
                Divider()
                ForEach(Array(docs.prefix(12).enumerated()), id: \.offset) { _, d in
                    GridRow {
                        ForEach(Array(paths.enumerated()), id: \.offset) { _, p in
                            let v = MongoTable.lookup(d, p)
                            let (text, kind) = MongoTable.cell(v)
                            Text(verbatim: v == nil ? "—" : text).font(.system(size: 11, design: .monospaced)).lineLimit(1)
                                .foregroundStyle(v == nil ? Color.secondary : Color(nsColor: DataGrid.Coordinator.color(kind)))
                                .italic(kind == .null)
                                .frame(maxWidth: 220, alignment: .leading)
                        }
                    }
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .defaultScrollAnchor(.topLeading)
        .frame(minHeight: 180)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: .separatorColor)))
    }

    /// The types found in the column, most frequent first ("Int32, String").
    private func columnType(_ p: [String]) -> String {
        var counts: [String: Int] = [:], order: [String] = []
        for d in docs {
            let t = MongoCSV.typeLabel(MongoTable.lookup(d, p))
            if counts[t] == nil { order.append(t) }
            counts[t, default: 0] += 1
        }
        return order.sorted { counts[$0]! > counts[$1]! }.joined(separator: ", ")
    }
}

// MARK: - Report

struct MongoReportSheet: View {
    let report: TransferReport
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: report.title).font(.headline)
            ForEach(Array(report.lines.enumerated()), id: \.offset) { _, l in Text(verbatim: l).fixedSize(horizontal: false, vertical: true) }
            if !report.failures.isEmpty {
                Text(verbatim: report.failed > report.failures.count
                     ? String(format: L("The first %d failures:"), report.failures.count) : L("Failures:")).font(.subheadline)
                ScrollView {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(report.failures.enumerated()), id: \.offset) { _, f in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Text(verbatim: f.place).bold()
                                Text(verbatim: f.message)
                            }
                            .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(8)
                }
                .frame(minHeight: 100, maxHeight: 260)
                .background(Color(nsColor: .textBackgroundColor))
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: .separatorColor)))
            }
            HStack {
                if !report.failures.isEmpty {
                    Button("Copy Report") { copyToPasteboard(text) }
                }
                Spacer()
                Button("OK") { dismiss() }.primaryAction()
            }
        }
        .padding(18)
        .frame(width: 560)
    }

    private var text: String {
        ([report.title] + report.lines + report.failures.map { $0.place + ": " + $0.message }).joined(separator: "\n")
    }
}
