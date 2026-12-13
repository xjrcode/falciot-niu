import SwiftUI
import AppKit

@Observable @MainActor
final class QueryTabModel {
    /// The result grid's place (`GridMemory`), one per result: kept while the tab lives.
    @ObservationIgnored let gridActions = GridActions()
    /// The connection of the tab's database; the database picker in the header moves the tab to another (`rebind`).
    private(set) var session: DBSession
    private(set) var driver: SQLDriver
    /// The database (BigQuery: dataset) the tab is bound to, shown in its header.
    private(set) var database = ""
    /// MySQL, MariaDB, SQL Server: the database the connection is put back on after a run whose `USE` left it on
    /// another, so the tab (and its database's other tabs) stay on theirs. Nil: nothing to put back.
    @ObservationIgnored private(set) var restoring: String?
    /// Said under the header after a run that changed the connection's database (`USE`), which was put back.
    var note: String?
    /// The databases the header's picker offers (empty: no picker).
    @ObservationIgnored var databaseChoices: () -> [String] = { [] }
    /// The picker chose another database: the window moves the tab there.
    @ObservationIgnored var chooseDatabase: (String) -> Void = { _ in }
    let editor = EditorHandle()
    var text: String
    var results: [ResultSet] = []
    var selectedResult = 0
    var error: String?
    var running = false
    var elapsed: TimeInterval = 0
    var gridVersion = 0
    /// The text of the last run (Export… runs the statement of a result again when it is read-only).
    var lastRun = ""
    var exportSheet: TableExportModel?
    /// The workspace's schema catalog, for completion.
    @ObservationIgnored var catalog: () -> SchemaCatalog = { .empty }
    /// After a run that succeeded and created, changed or dropped objects: the workspace reloads its sidebar and catalog.
    @ObservationIgnored var objectsChanged: () -> Void = {}
    /// Opens SQL in a new query tab of the same connection (history and saved queries).
    @ObservationIgnored var openInNewTab: (String) -> Void = { _ in }
    /// The pane at the right of the editor: query history or saved queries; nil: hidden.
    var sidePane: QuerySidePane?
    /// The Save Query sheet, with the text it saves (the editor's, or a history entry's).
    var saveDraft: SavedQueryDraft?
    /// The saved query this tab was opened from (Overwrite saves into it).
    var savedQueryID: SavedQuery.ID?

    init(session: DBSession, driver: SQLDriver, text: String) {
        self.session = session
        self.driver = driver
        self.text = text
    }

    /// Binds the tab to a database's connection (when it opens, and when its picker moves it).
    func rebind(session: DBSession, driver: SQLDriver, database: String, restoring: String?) {
        self.session = session
        self.driver = driver
        self.database = database
        self.restoring = restoring
        note = nil
    }

    /// Completion for the editor: the catalog of the moment, the driver's dialect.
    func complete(_ text: String, _ cursor: Int) -> SQLCompletion.Result? {
        SQLCompletion.suggest(text: text, cursor: cursor, catalog: catalog(), dialect: driver.dialect)
    }

    /// Format (⌘I) / Compact (⇧⌘I): the selection, else the statement under the cursor, in place, as one edit
    /// (Undo restores it). A result that would not be the same statement (`SQLFormatter.sameTokens`) is not applied.
    func format(compact: Bool, indent: String) {
        if let n = EditorFormat.apply(editor, dialect: driver.dialect, compact: compact, indent: indent) { note = n }
    }

    /// Runs the selection, else the statement under the cursor (all = whole editor).
    func run(all: Bool) {
        let sql: String
        if all { sql = text } else { sql = editor.selectedText ?? editor.currentStatement ?? text }
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let d = driver
        running = true
        error = nil
        let start = Date()
        let config = session.config, session = self.session, home = restoring, bound = self.database
        Task {
            defer { running = false }
            // BigQuery: the dataset (its connection's database is the project).
            let database = config.kind == .bigquery && !bound.isEmpty ? bound
                : ((try? await session.perform { d.currentDatabase }) ?? config.database)
            do {
                let (rs, left) = try await session.perform(origin: .user) { () throws -> ([ResultSet], String?) in
                    let rs = try d.execute(trimmed)
                    // A `USE` in the text moved the connection: back to the tab's database, said below the header. The
                    // driver only knows the database it chose itself, so after a `USE` the server is asked.
                    guard let home else { return (rs, nil) }
                    let saysUse = trimmed.range(of: #"(?im)(^|;)\s*use\s+"#, options: .regularExpression) != nil
                    guard saysUse || d.currentDatabase != home else { return (rs, nil) }
                    let ask = config.kind == .sqlserver ? "SELECT DB_NAME()" : "SELECT DATABASE()"
                    let now = ((try? d.query(ask))?.rows.first?.first ?? nil) ?? d.currentDatabase
                    guard now != home else { return (rs, nil) }
                    try? d.useDatabase(home)
                    return (rs, now)
                }
                note = left.map { String(format: L("The statements ran in %@ (USE); this tab stays on %@. To work in %@, choose it in the tab's database menu."), $0, bound, $0) }
                lastRun = trimmed
                results = rs
                selectedResult = rs.lastIndex(where: { !$0.columns.isEmpty }) ?? max(0, rs.count - 1)
                gridVersion += 1
                elapsed = Date().timeIntervalSince(start)
                QueryHistoryStore.shared.record(sql: trimmed, connection: config.name, connectionID: config.id.uuidString, database: database,
                                                millis: Int(elapsed * 1000), rows: Self.rowCount(rs), error: nil)
                if Self.changesObjects(trimmed) { objectsChanged() }
            } catch {
                self.error = error.localizedDescription
                // PostgreSQL, SQLSTATE 22P02 naming an enum type: its labels, read from the catalog, appended.
                if config.kind == .postgres, (error as? DBError)?.sqlState == EnumErrorHint.sqlState {
                    if let sql = EnumErrorHint.labelsSQL(message: error.localizedDescription),
                       let row = (try? await session.perform(origin: .app, { try d.query(sql) }))?.rows.first, row.count == 2,
                       let type = row[0], let l = row[1], !l.isEmpty {
                        self.error = error.localizedDescription + "\n" + String(format: L("Valid values of %@: %@"), type, l)
                    }
                }
                results = []
                elapsed = Date().timeIntervalSince(start)
                QueryHistoryStore.shared.record(sql: trimmed, connection: config.name, connectionID: config.id.uuidString, database: database,
                                                millis: Int(elapsed * 1000), rows: nil, error: error.localizedDescription)
            }
        }
    }

    /// Rows of the last result that has rows, else the rows the statements changed.
    nonisolated static func rowCount(_ rs: [ResultSet]) -> Int? {
        if let r = rs.last(where: { !$0.columns.isEmpty }) { return r.rows.count }
        let n = rs.compactMap(\.affectedRows)
        return n.isEmpty ? nil : n.reduce(0, +)
    }

    /// The text Save Query… starts from: the selection, else the whole editor.
    func beginSave(_ sql: String? = nil) {
        let text = sql ?? editor.selectedText ?? self.text
        saveDraft = SavedQueryDraft(sql: text, connectionID: session.config.id.uuidString, connectionName: session.config.name)
    }

    func toggle(_ pane: QuerySidePane) { sidePane = sidePane == pane ? nil : pane }

    /// Whether `sql` creates, changes or drops objects (a cheap keyword check: a statement of the script starting with
    /// CREATE, ALTER, DROP, RENAME or COMMENT ON). A false positive only costs one more reload of the sidebar.
    nonisolated static func changesObjects(_ sql: String) -> Bool {
        var text = sql
        // Comments out of the way, so `-- create …` or `/* drop */` is not mistaken for a statement.
        while let r = text.range(of: "/*") {
            let end = text.range(of: "*/", range: r.upperBound..<text.endIndex)?.upperBound ?? text.endIndex
            text.replaceSubrange(r.lowerBound..<end, with: " ")
        }
        text = text.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            line.range(of: "--").map { String(line[..<$0.lowerBound]) } ?? String(line)
        }.joined(separator: "\n")
        let verbs: Set<String> = ["create", "alter", "drop", "rename"]
        for statement in text.split(separator: ";") {
            let words = statement.split(whereSeparator: { $0.isWhitespace || $0 == "(" }).prefix(2).map { $0.lowercased() }
            guard let first = words.first else { continue }
            if verbs.contains(first) || (first == "comment" && words.dropFirst().first == "on") { return true }
        }
        return false
    }

    /// The label of result chip `i`, or "" for an index the list no longer has (SwiftUI can still update a chip of the
    /// previous, longer list while a new run replaces it).
    nonisolated static func resultLabel(_ results: [ResultSet], _ i: Int) -> String {
        guard results.indices.contains(i) else { return "" }
        let r = results[i]
        return r.columns.isEmpty ? String(format: L("Result %d: %d affected"), i + 1, r.affectedRows ?? 0)
                                 : String(format: L("Result %d: %d rows"), i + 1, r.rows.count)
    }
}

/// Format in a SQL editor (the query tab's, a view's Definition): the selection, else the statement under the cursor,
/// in place, as one edit (Undo restores it). A result that would not be the same statement (`SQLFormatter.sameTokens`)
/// is not applied: the note to show is returned instead.
@MainActor enum EditorFormat {
    static func apply(_ editor: EditorHandle, dialect: SQLDialect, compact: Bool, indent: String) -> String? {
        guard let tv = editor.textView else { return nil }
        let sel = tv.selectedRange()
        guard let range = sel.length > 0 ? sel : editor.currentStatementRange else { return nil }
        let original = (tv.string as NSString).substring(with: range)
        // The selection's own leading and trailing whitespace stays as it is.
        let core = original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !core.isEmpty, let inner = (original as NSString).range(of: core).nilIfNotFound else { return nil }
        let formatted = SQLFormatter.format(core, dialect: dialect, options: .init(indent: indent, compact: compact))
        guard SQLFormatter.sameTokens(core, formatted, dialect: dialect) else {
            return L("The statement could not be formatted without changing it: it was left as it is.")
        }
        guard formatted != core else { return nil }
        editor.replace(NSRange(location: range.location + inner.location, length: inner.length), with: formatted)
        return nil
    }
}

/// The indentation Format uses (Settings › Appearance › SQL formatting), read when it runs.
@MainActor enum FormatPrefs {
    static var indent: () -> String = { "  " }
}

struct QueryTabView: View {
    @Bindable var model: QueryTabModel
    let title: String

    var body: some View {
        VStack(spacing: 0) {
            TabHeader(title: title, subtitle: model.session.config.kind.title + " · " + model.session.config.name) {
                if model.running { ProgressView().controlSize(.small) }
                QueryDatabaseMenu(model: model)
                Button { model.toggle(.history) } label: { Image(systemName: "clock.arrow.circlepath") }
                    .iconControl(L("Query History"), help: L("Show or hide the query history (⌘Y)"))
                    .accessibilityAddTraits(model.sidePane == .history ? .isSelected : [])
                    .background(model.sidePane == .history ? Color.paletteSelection : .clear, in: RoundedRectangle(cornerRadius: 6))
                Button { model.toggle(.saved) } label: { Image(systemName: "bookmark") }
                    .iconControl(L("Saved Queries"), help: L("Show or hide the saved queries (⌥⌘Y)"))
                    .accessibilityAddTraits(model.sidePane == .saved ? .isSelected : [])
                    .background(model.sidePane == .saved ? Color.paletteSelection : .clear, in: RoundedRectangle(cornerRadius: 6))
                // ⌘I / ⇧⌘I are the editor's own keys (CompletingTextView.onFormat): a tab-wide shortcut would also
                // catch them in the results.
                Button { model.format(compact: false, indent: FormatPrefs.indent()) } label: { Label("Format", systemImage: "text.alignleft") }
                    .help("Format the selection or the statement under the cursor (⌘I; ⇧⌘I: on one line)")
                Button { model.beginSave() } label: { Label("Save Query…", systemImage: "bookmark.circle") }
                    .help("Save the editor's text (or the selection) under a name (⌥⌘S)")
                Button { model.run(all: true) } label: { Label("Run All", systemImage: "forward.fill") }
                    .help("Run every statement in the editor")
                Button { model.run(all: false) } label: { Label("Run", systemImage: "play.fill") }
                    .primaryButton()
                    .help("Run the selection or the statement under the cursor (⌘↩)")
            }
            Divider()
            if let n = model.note {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                    Text(verbatim: n).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    Spacer(minLength: 0)
                    Button { model.note = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless)
                        .iconControl(L("Dismiss"))
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                Divider()
            }
            SidePaneSplit(edge: .trailing, width: 340, minWidth: 260, maxWidth: 620, showSide: model.sidePane != nil) {
                QuerySidePaneView(model: model)
            } main: {
                VSplitView {
                    CodeEditor(text: $model.text, language: .sql, handle: model.editor, onRun: { model.run(all: false) },
                               completion: { model.complete($0, $1) },
                               onFormat: { model.format(compact: $0, indent: FormatPrefs.indent()) })
                        .frame(minHeight: 120, idealHeight: 220)
                    results.frame(minHeight: 140)
                }
            }
        }
        .appSheet(item: $model.saveDraft) { draft in
            SaveQuerySheet(draft: draft) { saved in
                model.saveDraft = nil
                if let saved { model.savedQueryID = saved.id }
            }
            .environment(\.locale, Localization.locale)
        }
    }

    private var current: ResultSet? {
        model.results.isEmpty ? nil : model.results[min(model.selectedResult, model.results.count - 1)]
    }

    private var results: some View {
        VStack(spacing: 0) {
            if let e = model.error {
                ErrorBanner(text: e) { model.error = nil }
                Spacer()
            } else if let r = current {
                if model.results.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(model.results.indices, id: \.self) { i in
                                Button { model.selectedResult = i; model.gridVersion += 1 } label: {
                                    Text(verbatim: label(i)).font(.callout)
                                        .padding(.horizontal, 10).padding(.vertical, 4)
                                        .tabChip(active: i == model.selectedResult)
                                }.buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 12).padding(.vertical, 6)
                    }
                    Divider()
                }
                if r.columns.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "checkmark.circle").font(.system(size: 26)).foregroundStyle(.green)
                        Text(verbatim: r.message ?? (r.affectedRows.map { String(format: L("%d rows affected"), $0) } ?? L("Done")))
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    DataGrid(data: GridData(columns: r.columns, rows: r.rows, version: model.gridVersion * 1000 + model.selectedResult,
                                            numberColumns: GridData.numberColumns(r.columns, dialect: model.driver.dialect)),
                             callbacks: GridCallbacks(tailMenu: {
                                 [GridMenuItem(title: L("Export Rows…")) {
                                     model.exportSheet = TableExportModel(query: model, result: min(model.selectedResult, model.results.count - 1))
                                 }]
                             }), actions: model.gridActions)
                    .widths("query|\(ObjectIdentifier(model).hashValue)|\(model.selectedResult)", persist: false)
                    .remembers("result \(model.selectedResult)")
                }
            } else {
                VStack(spacing: 6) {
                    Text("Results show here").foregroundStyle(.tertiary)
                    Text(verbatim: L("⌘↩ runs the statement under the cursor")).font(.caption).foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            BottomBar {
                if let r = current {
                    Text(verbatim: r.columns.isEmpty ? (r.message ?? "") : String(format: L("%d rows"), r.rows.count)).foregroundStyle(.secondary)
                }
                Spacer()
                Text(verbatim: String(format: L("%d ms"), Int(model.elapsed * 1000))).monospacedDigit().foregroundStyle(.secondary)
                if let r = current, !r.columns.isEmpty {
                    Button { model.exportSheet = TableExportModel(query: model, result: min(model.selectedResult, model.results.count - 1)) } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .iconControl(L("Export Rows…"), help: L("Export this result to a CSV, JSON or SQL file (⌥⌘E)"))
                }
            }
        }
        .appSheet(isPresented: Binding(get: { model.exportSheet != nil }, set: { if !$0 { model.exportSheet = nil } })) {
            if let m = model.exportSheet { TableExportSheet(model: m) }
        }
    }

    private func label(_ i: Int) -> String { QueryTabModel.resultLabel(model.results, i) }
}

/// The database (BigQuery: dataset) a query tab runs in, and a menu to move the tab to another: the tab keeps its
/// text and results; the database is opened beside the others if it isn't open yet.
struct QueryDatabaseMenu: View {
    let model: QueryTabModel

    var body: some View {
        let choices = model.databaseChoices()
        if !model.database.isEmpty {
            Menu {
                ForEach(choices, id: \.self) { db in
                    Button { model.chooseDatabase(db) } label: {
                        if db == model.database { Label(db, systemImage: "checkmark") } else { Text(verbatim: db) }
                    }
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "cylinder").font(.caption)
                    Text(verbatim: model.database).lineLimit(1).truncationMode(.middle)
                    if choices.count > 1 { Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold)) }
                }
                .foregroundStyle(Color.primary)
            }
            .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize().valuePopUp()
            .disabled(choices.count < 2 || model.running)
            .help(model.session.config.kind == .bigquery ? L("The dataset this tab runs in (unqualified table names are looked up there)")
                                                         : L("The database this tab runs in"))
        }
    }
}

