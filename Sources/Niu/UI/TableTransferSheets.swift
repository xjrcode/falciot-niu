import SwiftUI
import AppKit
import UniformTypeIdentifiers

// Export… (table tabs and query results) and Import… (table tabs): the sheets that set them up, show the progress with
// a Cancel button, and the final report. The work is `TableExportJob` and `TableImportJob` (Core).

// MARK: - Export model

@Observable @MainActor
final class TableExportModel {
    enum Step: Equatable { case setup, running, done(TableExportJob.Outcome) }

    struct Choice: Identifiable, Equatable {
        let id = UUID()
        var column: ExportColumn
        var include = true
    }

    let title: String
    let session: DBSession
    let dialect: SQLDialect
    // A table tab: its filter and sort, or the whole table.
    let table: TableRef?
    let filterSQL: String?
    let orderBy: String?
    let wholeOrderBy: String?
    var filteredCount: Int?
    var wholeCount: Int?
    var wholeTable = false
    // A query result: the statement run again, or the rows on screen.
    let statement: String?
    let loadedRows: [[Cell]]?
    var rerun = true

    var choices: [Choice]
    var options = ExportOptions()
    var fileName: String
    var step = Step.setup
    let counters = BackupCounters()
    var target: URL?

    init(tableTab t: TableTabModel) {
        title = t.table.name
        session = t.session
        dialect = t.dialect
        table = t.table
        filterSQL = t.applied?.sql
        orderBy = t.currentOrderBy
        wholeOrderBy = TableTabModel.orderClause(t.dialect, sort: nil, primaryKey: t.primaryKey)
        filteredCount = t.applied != nil ? t.total : nil
        wholeCount = t.applied == nil ? t.total : nil
        statement = nil
        loadedRows = nil
        // The columns the grid leaves out start unticked (the export reads its own rows: they can be ticked).
        let hidden = t.hiddenColumns
        choices = t.filterColumns.enumerated().map { i, c in
            Choice(column: ExportColumn(name: c.name, typeName: c.type, index: i), include: !hidden.contains(c.name))
        }
        fileName = Self.withExtension(t.table.name, ExportOptions())
        options.sqlTable = t.table.schema.map { "\($0).\(t.table.name)" } ?? t.table.name
        if wholeCount == nil { countWholeTable() }
    }

    /// A query tab's result `index`: run again when it is one read-only statement, else its rows as loaded.
    init(query q: QueryTabModel, result index: Int) {
        let rs = q.results.indices.contains(index) ? q.results[index] : ResultSet()
        title = L("Query result")
        session = q.session
        dialect = q.driver.dialect
        table = nil
        filterSQL = nil
        orderBy = nil
        wholeOrderBy = nil
        let statements = SQLSplitter.split(q.lastRun).filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        let source = statements.count == q.results.count && statements.indices.contains(index) ? statements[index]
            : (q.results.count == 1 ? q.lastRun : "")
        let verdict = SQLReadOnly.check(source, dialect: q.driver.dialect)
        statement = !source.isEmpty && verdict.readOnly ? verdict.statement : nil
        loadedRows = rs.rows
        rerun = statement != nil
        choices = rs.columns.enumerated().map { i, c in Choice(column: ExportColumn(name: c.name, typeName: c.typeName, index: i)) }
        fileName = Self.withExtension(L("query-result"), ExportOptions())
        options.sqlTable = "exported_rows"
    }

    var isTable: Bool { table != nil }
    var included: [Choice] { choices.filter(\.include) }

    static func withExtension(_ base: String, _ o: ExportOptions) -> String {
        let stem = (base as NSString).deletingPathExtension
        return stem + "." + o.format.fileExtension(ndjson: o.ndjson)
    }

    func formatChanged() { fileName = Self.withExtension(fileName.isEmpty ? title : fileName, options) }

    private func countWholeTable() {
        guard let t = table, let d = session.sql else { return }
        let sql = dialect.count(t, where: nil)
        Task {
            if let r = try? await session.perform({ try d.query(sql) }), let v = r.rows.first?.first, let s = v { wholeCount = Int(s) }
        }
    }

    /// The columns the file gets, with where each sits in the rows the query returns.
    var exportColumns: [ExportColumn] {
        if isTable { return included.enumerated().map { i, c in ExportColumn(name: c.column.name, typeName: c.column.typeName, index: i) } }
        return included.map(\.column)
    }

    /// The statement that will run (nil: the rows on screen are written).
    var query: String? {
        if let t = table {
            return ExportQuery.table(t, columns: included.map(\.column.name), where: wholeTable ? nil : filterSQL,
                                     orderBy: wholeTable ? wholeOrderBy : orderBy, dialect: dialect)
        }
        return rerun ? statement : nil
    }

    var problem: String? {
        if included.isEmpty { return L("Choose at least one column.") }
        if fileName.trimmingCharacters(in: .whitespaces).isEmpty { return L("Type a file name.") }
        if options.format == .sql && options.sqlTable.trimmingCharacters(in: .whitespaces).isEmpty { return L("Type the table name the INSERTs use.") }
        return nil
    }

    func move(_ id: UUID, by delta: Int) {
        guard let i = choices.firstIndex(where: { $0.id == id }) else { return }
        let j = i + delta
        guard choices.indices.contains(j) else { return }
        choices.swapAt(i, j)
    }

    func chooseFile() {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = fileName
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.message = String(format: L("Export %@ to:"), title)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run(to: url)
    }

    func run(to url: URL) {
        target = url
        step = .running
        let sql = query, cfg = session.config, window = session, counters = counters
        let rows = sql == nil ? loadedRows ?? [] : nil
        var countSQL: String?
        if let t = table { countSQL = dialect.count(t, where: wholeTable ? nil : filterSQL) }
        let req0 = TableExportRequest(config: cfg, database: "", sql: sql, countSQL: countSQL, rows: rows, columns: exportColumns,
                                      options: options, dialect: dialect, target: url,
                                      useWindowSession: cfg.kind == .csv || cfg.kind == .bigquery)
        if let n = rows?.count { counters.update { $0.rowsEstimate = Int64(n) } }
        Task {
            var req = req0
            if let d = window.sql { req.database = (try? await window.perform { d.currentDatabase }) ?? cfg.database }
            let r = await TableExportJob.run(req, window: window, counters: counters)
            if req.rows != nil, let d = window.sql {
                // Rows written from memory: the query log still gets its one entry.
                let text = String(format: "Export to %@: %d rows on screen", url.lastPathComponent, Int(r.rows)), started = Date()
                _ = try? await window.perform { d.tap.note(text, database: d.currentDatabase, started: started, rows: Int(r.rows), error: r.error) }
            }
            step = .done(r)
        }
    }
}

// MARK: - Export sheet

struct TableExportSheet: View {
    @Bindable var model: TableExportModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: String(format: L("Export %@"), model.title)).font(.headline)
            switch model.step {
            case .setup: setup
            case .running: TransferProgress(counters: model.counters, note: L("Cancel leaves no file behind."))
            case .done(let r): done(r)
            }
        }
        .padding(18)
        .frame(width: 720)
        .interactiveDismissDisabled(model.step == .running)
    }

    @ViewBuilder private var setup: some View {
        HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 10) {
                rowsPicker
                ExportColumnsList(model: model).frame(height: 230)
            }
            .frame(width: 300)
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("File format").fixedSize()
                    SegmentedPicker(selection: $model.options.format, options: ExportFormat.allCases.map { ($0, $0.title) })
                        .accessibilityLabel(Text("File format"))
                    .onChange(of: model.options.format) { _, _ in model.formatChanged() }
                }
                // Sized to its rows (not a scroll view of the leftover height, which centred them).
                ExportFormatOptions(model: model).scrollDisabled(true).fixedSize(horizontal: false, vertical: true)
            }
            // What the sheet leaves after the columns (720 − padding − 300 − spacing), or long labels widen it.
            .frame(width: 368)
            .frame(maxHeight: .infinity, alignment: .top)
        }
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Query").font(.subheadline.weight(.semibold))
                Spacer()
                if let q = model.query {
                    Button("Copy") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(q, forType: .string) }
                        .controlSize(.small)
                }
            }
            if let q = model.query {
                ScrollView { Text(verbatim: q).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(height: 84)
                    .padding(6).background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
            } else {
                Text(verbatim: String(format: L("The %d rows on screen are written as they are; the statement is not run again."), model.loadedRows?.count ?? 0))
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        HStack {
            Text("File name")
            TextField("", text: $model.fileName).textFieldStyle(.roundedBorder).frame(maxWidth: 280)
            if let p = model.problem { Text(verbatim: p).font(.caption).foregroundStyle(.orange) }
            Spacer()
            Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
            Button("Export…") { model.chooseFile() }
                .primaryAction()
                .disabled(model.problem != nil)
        }
    }

    @ViewBuilder private var rowsPicker: some View {
        if model.isTable {
            Picker("Rows", selection: $model.wholeTable) {
                Text(verbatim: (model.filterSQL == nil ? L("Every row, in the grid's order") : L("Rows of the current filter, in the grid's order"))
                     + count(model.filterSQL == nil ? model.wholeCount : model.filteredCount)).tag(false)
                Text(verbatim: L("Whole table, by primary key") + count(model.wholeCount)).tag(true)
            }
            .pickerStyle(.radioGroup)
        } else {
            Picker("Rows", selection: $model.rerun) {
                Text("Run the statement again (every row)").tag(true)
                Text(verbatim: String(format: L("The %d rows on screen"), model.loadedRows?.count ?? 0)).tag(false)
            }
            .pickerStyle(.radioGroup)
            .disabled(model.statement == nil)
            if model.statement == nil {
                Text("Only a single read-only statement can be run again.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func count(_ n: Int?) -> String { n.map { " · " + String(format: L("%@ rows"), $0.grouped) } ?? "" }

    @ViewBuilder private func done(_ r: TableExportJob.Outcome) -> some View {
        if r.cancelled {
            Text("Cancelled. No file was written.")
        } else if let e = r.error {
            Text(verbatim: e).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            Text("No file was written.").foregroundStyle(.secondary)
        } else {
            Text(verbatim: String(format: L("%@ rows written to %@."), r.rows.grouped, model.target?.lastPathComponent ?? ""))
        }
        HStack {
            Spacer()
            if r.error == nil && !r.cancelled, let t = model.target {
                Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([t]) }
            }
            Button("Close") { dismiss() }.primaryAction()
        }
    }
}

/// The columns of an export: ticked or not, in the order the file gets them.
private struct ExportColumnsList: View {
    @Bindable var model: TableExportModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(verbatim: String(format: L("Columns (%d of %d)"), model.included.count, model.choices.count)).font(.subheadline.weight(.semibold))
                Spacer()
                Button("All") { for i in model.choices.indices { model.choices[i].include = true } }.controlSize(.small)
                Button("None") { for i in model.choices.indices { model.choices[i].include = false } }.controlSize(.small)
            }
            List {
                ForEach($model.choices) { $c in
                    HStack(spacing: 6) {
                        Toggle(isOn: $c.include) { Text(verbatim: c.column.name).lineLimit(1) }
                        Spacer()
                        Text(verbatim: c.column.typeName).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                        Button { model.move(c.id, by: -1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.borderless)
                            .iconControl(L("Move up"))
                        Button { model.move(c.id, by: 1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.borderless)
                            .iconControl(L("Move down"))
                    }
                }
                .onMove { from, to in model.choices.move(fromOffsets: from, toOffset: to) }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
        }
    }
}

private struct ExportFormatOptions: View {
    @Bindable var model: TableExportModel

    var body: some View {
        switch model.options.format {
        case .csv:
            Form {
                Picker("Delimiter", selection: $model.options.csv.delimiter) {
                    Text("Comma").tag(Character(","))
                    Text("Semicolon").tag(Character(";"))
                    Text("Tab").tag(Character("\t"))
                    Text(verbatim: "|").tag(Character("|"))
                }.valuePopUp()
                Picker("Quotes", selection: $model.options.csv.quoteAlways) {
                    Text("When needed").tag(false)
                    Text("Always").tag(true)
                }.valuePopUp()
                Picker("NULL", selection: $model.options.csv.nullLiteral) {
                    Text("Empty cell").tag(false)
                    Text(verbatim: "NULL").tag(true)
                }.valuePopUp()
                Picker("Line break", selection: $model.options.csv.crlf) {
                    Text(verbatim: "LF (\\n)").tag(false)
                    Text(verbatim: "CRLF (\\r\\n)").tag(true)
                }.valuePopUp()
                Picker("Decimal separator", selection: $model.options.csv.decimalComma) {
                    Text(verbatim: L("Point") + " (1.5)").tag(false)
                    Text(verbatim: L("Comma") + " (1,5)").tag(true)
                }
                Toggle("Header row", isOn: $model.options.csv.header)
                Toggle("Line breaks in values become spaces", isOn: $model.options.csv.flattenLineBreaks)
                Toggle("Begin with a byte order mark (for Excel)", isOn: $model.options.csv.bom)
                Toggle("Protect against formulas", isOn: $model.options.csv.formulaGuard)
                    .help("Text that starts with = + - or @ gets a ' in front, so a spreadsheet shows it instead of running it. Numbers are left as they are.")
            }
            .formStyle(.grouped).controlSize(.small)
        case .json:
            Form {
                Picker("Layout", selection: $model.options.ndjson) {
                    Text("One array of objects").tag(false)
                    Text("One object per line (NDJSON)").tag(true)
                }
                .pickerStyle(.radioGroup)
                .onChange(of: model.options.ndjson) { _, _ in model.formatChanged() }
                Text("Numbers and booleans are written as JSON numbers and booleans, NULL as null, everything else as text.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .formStyle(.grouped).controlSize(.small)
        case .sql:
            Form {
                TextField("Table name", text: $model.options.sqlTable)
                Stepper(value: $model.options.sqlBatch, in: 1...10_000, step: 100) {
                    Text(verbatim: String(format: L("%d rows per INSERT"), model.options.sqlBatch))
                }
                Text(verbatim: String(format: L("Values written as %@ reads them, the way backups write them."), SQLValue.dialectTitle(model.dialect)))
                    .font(.caption).foregroundStyle(.secondary)
            }
            .formStyle(.grouped).controlSize(.small)
        }
    }
}

/// Progress of an export or import: rows, bytes, and Cancel.
struct TransferProgress: View {
    let counters: BackupCounters
    let note: String

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let s = counters.snapshot()
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: s.phase.isEmpty ? L("Starting…") : s.phase)
                if let f = fraction(s) { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
                Text(verbatim: counts(s)).monospacedDigit().foregroundStyle(.secondary)
                HStack {
                    Text(verbatim: note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(s.cancelled ? L("Cancelling…") : L("Cancel")) { counters.cancel() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(s.cancelled)
                }
            }
        }
    }

    private func fraction(_ s: BackupCounters.Snapshot) -> Double? {
        if s.bytesTotal > 0 { return min(1, Double(s.bytes) / Double(s.bytesTotal)) }
        if s.rowsEstimate > 0 { return min(1, Double(s.rows) / Double(s.rowsEstimate)) }
        return nil
    }

    private func counts(_ s: BackupCounters.Snapshot) -> String {
        if s.rowsEstimate > 0 { return String(format: L("%@ of about %@ rows"), s.rows.grouped, s.rowsEstimate.grouped) }
        var parts = [String(format: L("%@ rows"), s.rows.grouped)]
        if s.bytesTotal > 0 { parts.append(formatBytes(s.bytes) + " / " + formatBytes(s.bytesTotal)) }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Import model

@Observable @MainActor
final class TableImportModel {
    enum Step: Equatable { case setup, running(dry: Bool), done(ImportReport) }

    /// One CSV column: where it goes (nil: skipped) and what an empty cell means.
    struct Mapping: Identifiable, Equatable {
        var id: Int
        var header: String
        var target: String?
        var emptyIsNull = true
    }

    @ObservationIgnored weak var tab: TableTabModel?
    let session: DBSession
    let config: ConnectionConfig
    let dialect: SQLDialect
    let table: TableRef
    let columns: [ColumnDef]
    let primaryKey: [String]
    var indexes: [IndexDef] = []

    var url: URL?
    var fileSize: Int64 = 0
    var settings = CSVImportSettings()
    var preview: [CSVRowReader.Row] = []
    var previewError: String?
    var mappings: [Mapping] = []
    var mode = ImportMode.insert
    var keys: [String]
    var oneTransaction = true
    var commitEvery = 1000
    var productionAccepted = false

    var step = Step.setup
    let counters = BackupCounters()
    var dryRun: ImportReport?
    /// The plan the dry run checked: Import needs it to be the one set now.
    var dryPlan: ImportPlan?

    init(tab t: TableTabModel) {
        tab = t
        session = t.session
        config = t.session.config
        dialect = t.dialect
        table = t.table
        columns = t.columns
        primaryKey = t.primaryKey
        keys = t.primaryKey
        oneTransaction = PendingApply.transaction(for: t.session.config.kind) != nil
        loadIndexes(t.driver)
    }

    var isProduction: Bool { config.tag == .production }

    private func loadIndexes(_ d: SQLDriver) {
        let t = table
        Task { indexes = (try? await session.perform { try d.indexes(of: t) }) ?? [] }
    }

    // MARK: file

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.commaSeparatedText, .tabSeparatedText, .plainText, .text, .data]
        panel.message = String(format: L("A CSV file to import into %@."), table.name)
        guard panel.runModal() == .OK, let u = panel.url else { return }
        load(u)
    }

    func load(_ u: URL) {
        url = u
        fileSize = ((try? FileManager.default.attributesOfItem(atPath: u.path))?[.size] as? NSNumber)?.int64Value ?? 0
        settings = CSVSniffer.sniff(CSVImportFile.sample(u), fileExtension: u.pathExtension, columns: columns.map(\.name))
        mappings = []
        loadPreview()
    }

    /// Reads the first rows again with the settings of the moment (and maps the columns when their headers change).
    func loadPreview() {
        guard let u = url else { return }
        let s = settings
        Task {
            let result: Result<[CSVRowReader.Row], Error> = await offMain {
                Result { try CSVImportFile.preview(u, settings: s, limit: 21) }
            }
            switch result {
            case .success(let rows):
                preview = rows
                previewError = rows.isEmpty ? L("The file has no rows.") : nil
                remap()
            case .failure(let e):
                preview = []
                previewError = e.localizedDescription
            }
        }
    }

    var headerRow: [String]? { settings.hasHeader ? preview.first?.fields.map(\.text) : nil }
    var dataRows: [CSVRowReader.Row] { settings.hasHeader ? Array(preview.dropFirst()) : preview }
    var width: Int { preview.map(\.fields.count).max() ?? 0 }

    private func remap() {
        let names = (0..<width).map { i in headerRow.flatMap { i < $0.count ? $0[i] : nil } ?? String(format: L("Column %d"), i + 1) }
        if mappings.map(\.header) == names { return }
        let auto = CSVMapping.automatic(header: headerRow, count: width, columns: columns.map(\.name))
        mappings = names.enumerated().map { i, n in
            let target = auto[i]
            let def = columns.first { $0.name == target }
            return Mapping(id: i, header: n, target: target, emptyIsNull: def?.nullable ?? true)
        }
    }

    func setTarget(_ id: Int, _ name: String?) {
        guard let i = mappings.firstIndex(where: { $0.id == id }) else { return }
        // A table column takes one CSV column: another that had it is skipped.
        if let name { for j in mappings.indices where j != i && mappings[j].target == name { mappings[j].target = nil } }
        mappings[i].target = name
        if let def = columns.first(where: { $0.name == name }) { mappings[i].emptyIsNull = def.nullable }
    }

    func sample(_ csvIndex: Int) -> String {
        guard let r = dataRows.first, csvIndex < r.fields.count else { return "" }
        return r.fields[csvIndex].text
    }

    // MARK: plan

    var plan: ImportPlan? {
        guard let u = url else { return nil }
        let targets = mappings.compactMap { m -> ImportTarget? in
            guard let t = m.target, let def = columns.first(where: { $0.name == t }) else { return nil }
            return ImportTarget(csvIndex: m.id, name: t, typeName: def.type, emptyIsNull: m.emptyIsNull)
        }
        return ImportPlan(url: u, settings: settings, targets: targets, mode: mode, keys: mode == .insert ? [] : keys,
                          dialect: dialect, kind: config.kind, table: table, oneTransaction: oneTransaction,
                          commitEvery: max(1, commitEvery))
    }

    var problem: String? {
        guard url != nil else { return L("Choose a CSV file.") }
        if let e = previewError { return e }
        return plan?.problem
    }

    var uniqueWarning: String? {
        guard mode == .upsert else { return nil }
        return ImportSQL.uniqueWarning(dialect, keys: keys, primaryKey: primaryKey, indexes: indexes)
    }

    var dryRunIsCurrent: Bool { dryPlan != nil && dryPlan == plan && dryRun?.error == nil }

    var canImport: Bool { problem == nil && dryRunIsCurrent && (!isProduction || productionAccepted) }

    func toggleKey(_ name: String) {
        if keys.contains(name) { keys.removeAll { $0 == name } } else { keys.append(name) }
    }

    // MARK: run

    func run(dry: Bool) {
        guard let p = plan, p.problem == nil else { return }
        let cfg = config, window = session, counters = BackupCounters()
        runningCounters = counters
        step = .running(dry: dry)
        Task {
            let r = await Self.execute(p, dry: dry, config: cfg, window: window, counters: counters)
            if dry {
                dryRun = r
                dryPlan = p
                step = .setup
            } else {
                step = .done(r)
                if r.inserted + r.updated > 0 { tab?.userReload() }
            }
        }
    }

    /// The counters of the run on screen (a new set each run, so a cancelled dry run does not cancel the import).
    var runningCounters: BackupCounters?

    @concurrent nonisolated static func execute(_ p: ImportPlan, dry: Bool, config: ConnectionConfig, window: DBSession,
                                    counters: BackupCounters) async -> ImportReport {
        do {
            var db = config.database
            if let d = window.sql { db = (try? await window.perform { d.currentDatabase }) ?? db }
            let s = try await BackupJob.open(config, database: db)
            defer { s.close() }
            guard let d = s.sql else { return ImportReport(error: L("The connection was closed.")) }
            return try await s.perform(origin: .user) { TableImportJob.execute(p, dryRun: dry, driver: d, counters: counters) }
        } catch {
            var r = ImportReport()
            r.dryRun = dry
            r.error = error.localizedDescription
            return r
        }
    }

    func saveIssues(_ r: ImportReport) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = (url?.deletingPathExtension().lastPathComponent ?? table.name) + "-errors.csv"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let u = panel.url else { return }
        try? Data(r.issuesCSV.utf8).write(to: u, options: .atomic)
    }
}

// MARK: - Import sheet

struct TableImportSheet: View {
    @Bindable var model: TableImportModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: String(format: L("Import CSV into %@"), model.table.name)).font(.headline)
            switch model.step {
            case .setup:
                setup
            case .running(let dry):
                if let c = model.runningCounters {
                    TransferProgress(counters: c, note: dry ? L("Nothing is changed while checking.") : atomicityNote)
                }
            case .done(let r):
                ImportReportView(model: model, report: r)
                HStack {
                    Spacer()
                    if !r.issues.isEmpty { Button("Save Error Report…") { model.saveIssues(r) } }
                    Button("Close") { dismiss() }.primaryAction()
                }
            }
        }
        .padding(18)
        .frame(width: 860)
        .interactiveDismissDisabled({ if case .running = model.step { return true }; return false }())
    }

    private var atomicityNote: String {
        model.oneTransaction && PendingApply.transaction(for: model.config.kind) != nil
            ? L("Cancel rolls everything back: the table stays as it was.")
            : L("Cancel stops after the rows committed so far; they stay.")
    }

    @ViewBuilder private var setup: some View {
        HStack {
            if let u = model.url {
                Image(systemName: "doc.text")
                Text(verbatim: u.lastPathComponent).lineLimit(1).truncationMode(.middle)
                Text(verbatim: formatBytes(model.fileSize)).foregroundStyle(.secondary)
            } else {
                Text("Choose the CSV file to import.").foregroundStyle(.secondary)
            }
            Spacer()
            Button(model.url == nil ? L("Choose File…") : L("Choose Another…")) { model.chooseFile() }
        }
        if model.url != nil {
            ImportFormatBar(model: model)
            ImportPreviewTable(model: model).frame(height: 120)
            ImportMappingList(model: model).frame(height: 170)
            ImportModeBar(model: model)
        }
        ImportFooter(model: model, close: { dismiss() })
    }
}

private struct ImportFormatBar: View {
    @Bindable var model: TableImportModel

    var body: some View {
        VStack(alignment: .leading, spacing: 6) { pickers; ticks }
    }

    private var pickers: some View {
        HStack(spacing: 14) {
            Picker("Encoding", selection: setting(\.encoding)) {
                ForEach(CSVEncoding.allCases, id: \.self) { Text(verbatim: $0.title).tag($0) }
            }.valuePopUp()
            .fixedSize()
            Picker("Delimiter", selection: setting(\.delimiter)) {
                Text("Comma").tag(Character(","))
                Text("Semicolon").tag(Character(";"))
                Text("Tab").tag(Character("\t"))
                Text(verbatim: "|").tag(Character("|"))
            }.valuePopUp()
            .fixedSize()
            Picker("Quote", selection: setting(\.quote)) {
                Text(verbatim: "\"").tag(Character("\""))
                Text(verbatim: "'").tag(Character("'"))
            }.valuePopUp()
            .fixedSize()
            Spacer(minLength: 0)
        }
        .controlSize(.small)
    }

    /// On a line of their own: next to the pickers they wrap in longer languages.
    private var ticks: some View {
        HStack(spacing: 18) {
            Toggle("First row is a header", isOn: setting(\.hasHeader)).fixedSize()
            Toggle("Decimal comma", isOn: setting(\.decimalComma)).fixedSize()
            Toggle("NULL text is NULL", isOn: setting(\.nullText)).fixedSize()
                .help("An unquoted cell that says NULL becomes NULL")
            Spacer(minLength: 0)
        }
        .controlSize(.small)
    }

    private func setting<T: Equatable>(_ k: WritableKeyPath<CSVImportSettings, T>) -> Binding<T> {
        Binding(get: { model.settings[keyPath: k] }, set: { v in
            guard model.settings[keyPath: k] != v else { return }
            model.settings[keyPath: k] = v
            model.loadPreview()
        })
    }
}

/// The first rows of the file as they are read with the settings and the mapping of the moment.
private struct ImportPreviewTable: View {
    let model: TableImportModel

    var body: some View {
        if let e = model.previewError {
            Text(verbatim: e).foregroundStyle(.red).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            DataGrid(data: grid, showRowNumbers: true)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(0.12)))
        }
    }

    private var grid: GridData {
        let names = model.mappings.map(\.header)
        let rows: [[Cell]] = model.dataRows.prefix(20).map { r in (0..<names.count).map { i in i < r.fields.count ? cell(r.fields[i], i) : nil } }
        var h = Hasher()
        h.combine(names)
        h.combine(rows)
        return GridData(columns: names.map { ColumnInfo(name: $0) }, rows: rows, version: h.finalize())
    }

    /// A cell as the import will read it: an empty cell of a column mapped as "empty is NULL" (unless it is a quoted
    /// `""` of a text column), and the unquoted text NULL when the setting says so, show as NULL.
    private func cell(_ f: CSVRowReader.Field, _ i: Int) -> Cell {
        if model.settings.nullText && !f.quoted && f.text == "NULL" { return nil }
        guard f.text.isEmpty, let m = model.mappings.first(where: { $0.id == i }), let t = m.target, m.emptyIsNull else { return f.text }
        let type = model.columns.first { $0.name == t }?.type ?? ""
        return f.quoted && SQLTypeClass.of(type, dialect: model.dialect).isTextLike ? "" : nil
    }
}

private struct ImportMappingList: View {
    @Bindable var model: TableImportModel

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Columns").font(.subheadline.weight(.semibold))
            List {
                ForEach(model.mappings) { m in
                    HStack(spacing: 10) {
                        Text(verbatim: m.header).lineLimit(1).frame(width: 170, alignment: .leading)
                        Text(verbatim: model.sample(m.id)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                            .lineLimit(1).frame(width: 170, alignment: .leading)
                        Image(systemName: "arrow.right").foregroundStyle(.tertiary)
                        Picker("", selection: Binding(get: { m.target }, set: { model.setTarget(m.id, $0) })) {
                            Text("Skip").tag(String?.none)
                            Divider()
                            ForEach(model.columns) { c in Text(verbatim: c.name + "  ·  " + c.type).tag(String?.some(c.name)) }
                        }.valuePopUp()
                        .labelsHidden().frame(width: 220)
                        Picker("", selection: Binding(get: { m.emptyIsNull }, set: { v in
                            if let i = model.mappings.firstIndex(where: { $0.id == m.id }) { model.mappings[i].emptyIsNull = v }
                        })) {
                            Text("Empty is NULL").tag(true)
                            Text("Empty is empty string").tag(false)
                        }.valuePopUp()
                        .labelsHidden().frame(width: 170).disabled(m.target == nil)
                    }
                }
            }
            .listStyle(.bordered(alternatesRowBackgrounds: true))
        }
    }
}

private struct ImportModeBar: View {
    @Bindable var model: TableImportModel

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                SegmentedPicker(L("Mode"), selection: $model.mode, options: ImportMode.allCases.map { ($0, $0.title) })
                if model.mode != .insert {
                    Menu {
                        ForEach(model.columns) { c in
                            Toggle(c.name, isOn: Binding(get: { model.keys.contains(c.name) }, set: { _ in model.toggleKey(c.name) }))
                        }
                    } label: {
                        Text(verbatim: L("Key") + ": " + (model.keys.isEmpty ? L("none") : model.keys.joined(separator: ", ")))
                    }
                    .fixedSize()
                }
                Spacer()
                Text(verbatim: modeNote).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            if let w = model.uniqueWarning {
                Label(w, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 10) {
                Picker("", selection: $model.oneTransaction) {
                    Text("One transaction: every row or none").tag(true)
                    Text("Commit every").tag(false)
                }
                .pickerStyle(.radioGroup).horizontalRadioGroupLayout().labelsHidden()
                .disabled(PendingApply.transaction(for: model.config.kind) == nil)
                TextField("", value: $model.commitEvery, format: .number).frame(width: 70).textFieldStyle(.roundedBorder)
                    .disabled(model.oneTransaction)
                Text("rows and go on past rows that fail").foregroundStyle(model.oneTransaction ? .tertiary : .primary)
            }
        }
    }

    private var modeNote: String {
        switch model.mode {
        case .insert: return L("Every row is inserted.")
        case .update: return L("Rows whose key is in the table are updated; the rest are listed, not inserted.")
        case .upsert:
            switch model.dialect {
            case .postgres, .sqlite: return L("INSERT … ON CONFLICT (key) DO UPDATE.")
            case .mysql: return L("INSERT … ON DUPLICATE KEY UPDATE.")
            case .sqlserver: return L("MERGE on the key.")
            case .bigquery: return ""
            }
        }
    }
}

private struct ImportFooter: View {
    @Bindable var model: TableImportModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let r = model.dryRun, model.dryRunIsCurrent || r.error != nil {
                DryRunSummary(report: r)
            }
            if model.isProduction {
                Toggle(isOn: $model.productionAccepted) {
                    Text(verbatim: String(format: L("%@ is tagged Production. I want to import into %@ of %@."),
                                          model.config.name, model.table.name, model.config.database.isEmpty ? model.config.name : model.config.database))
                        .foregroundStyle(.red)
                }
            }
            HStack {
                if let p = model.problem, model.url != nil {
                    Text(verbatim: p).font(.caption).foregroundStyle(.orange)
                } else if model.url != nil && !model.dryRunIsCurrent {
                    Text("Run the dry run first: it reads every row and counts what changes.").font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
                Button("Dry Run") { model.run(dry: true) }.disabled(model.problem != nil)
                Button("Import") { model.run(dry: false) }
                    .primaryAction()
                    .disabled(!model.canImport)
            }
        }
    }
}

private struct DryRunSummary: View {
    let report: ImportReport

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let e = report.error {
                Text(verbatim: e).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(verbatim: String(format: L("Dry run: %@ rows read · %@ to insert · %@ to update · %@ not found · %@ with errors"),
                                      report.rows.grouped, report.inserted.grouped, report.updated.grouped, report.notFound.grouped,
                                      (report.failed).grouped))
                    .font(.callout.weight(.medium))
                ForEach(Array(report.issues.prefix(3).enumerated()), id: \.offset) { _, i in
                    Text(verbatim: ImportReportView.line(i)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
    }
}

private struct ImportReportView: View {
    let model: TableImportModel
    let report: ImportReport

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if report.cancelled {
                Text(verbatim: report.rolledBack || report.inserted + report.updated == 0
                     ? L("Cancelled. Everything was undone: the table is as it was.") : L("Cancelled. The rows committed before stay."))
            }
            if let e = report.error {
                Text(verbatim: e).foregroundStyle(.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                if report.rolledBack { Text("Everything was undone: the table is as it was.") }
            }
            if !report.rolledBack {
                Text(verbatim: String(format: L("%@ rows read: %@ inserted, %@ updated, %@ not found, %@ failed."),
                                      report.rows.grouped, report.inserted.grouped, report.updated.grouped,
                                      report.notFound.grouped, report.failed.grouped))
            }
            if !report.issues.isEmpty {
                List(Array(report.issues.prefix(500).enumerated()), id: \.offset) { _, i in
                    Text(verbatim: Self.line(i)).font(.system(size: 11, design: .monospaced)).lineLimit(2)
                }
                .listStyle(.bordered(alternatesRowBackgrounds: true))
                .frame(height: 220)
                if report.issues.count > 500 {
                    Text(verbatim: String(format: L("And %d more in the error report."), report.issues.count - 500)).font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    static func line(_ i: ImportIssue) -> String {
        var s = String(format: L("Line %d"), i.line)
        if !i.column.isEmpty { s += " · " + i.column }
        if !i.value.isEmpty { s += " · “" + String(i.value.prefix(60)) + "”" }
        return s + ": " + i.message
    }
}
