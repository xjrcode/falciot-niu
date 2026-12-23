import SwiftUI
import AppKit

@Observable @MainActor
final class QueryTabModel: PendingSource {
    /// The result grid's place (`GridMemory`), one per result: kept while the tab lives.
    @ObservationIgnored let gridActions = GridActions()
    /// The Pivot and Chart views of the result shown.
    let summary = SummaryModel()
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
    /// When the run under way began (the results show how long it has taken, and Cancel); nil: nothing runs.
    var runStarted: Date?
    /// The latest run: an older one, no longer waited for, shows nothing when it ends.
    @ObservationIgnored private var runToken = 0
    var elapsed: TimeInterval = 0
    var gridVersion = 0
    /// The text of the last run (Export… runs the statement of a result again when it is read-only).
    var lastRun = ""
    var exportSheet: TableExportModel?
    /// The workspace's schema catalog, for completion.
    @ObservationIgnored var catalog: () -> SchemaCatalog = { .empty }
    /// Asks for the columns of the tables a text names, where the catalog lists tables without them.
    @ObservationIgnored var needColumns: (String) -> Void = { _ in }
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

    // Row panel and edits (see `QueryResultSource`): one model per result with rows, in the same places as `results`.
    /// The rows of each result as the Row panel shows them, read-only or editable through their table.
    private(set) var editors: [TableTabModel?] = []
    /// The Row panel beside the results is shown.
    var showRowPanel = true
    /// The Row panel's width as last dragged.
    @ObservationIgnored var rowPanelWidth: CGFloat = 280
    /// The latest run's check of which results can be edited: an older one still running stops writing.
    @ObservationIgnored private var resolveToken = 0
    /// The statement each result came from, as it now stands in the editor (`QueryRewrite` changes it); nil when it is
    /// not known (a script whose results do not map one to one onto its statements).
    @ObservationIgnored private var statements: [String?] = []
    /// The order of the select list's items of a result's statement, by result column name, once a drag rewrote it.
    @ObservationIgnored private var statementOrders: [Int: [String]] = [:]
    /// The order a result's columns were dragged to (the grid keeps it through `DataGrid.arranged`).
    var columnOrders: [Int: [String]] = [:]
    /// The column a result was sorted by from its title (its ORDER BY), shown on the header.
    @ObservationIgnored private var resultSorts: [Int: GridSort] = [:]
    /// Asks before something that would drop unsaved edits (set by the window).
    @ObservationIgnored var ask: ((Confirmation) -> Void)?
    /// Saves every pending change of the window (⌘S), as a table tab does.
    @ObservationIgnored var saveAll: (() -> Void)?
    /// Opens Review Changes.
    @ObservationIgnored var review: (() -> Void)?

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
        // Rows read in another database: what an edit would name is not this connection's.
        if editors.contains(where: { $0 != nil }) {
            resolveToken &+= 1
            editors = results.enumerated().map { i, r in
                r.columns.isEmpty ? nil : readOnlyEditor(r, note: L("Read-only: run the query again to edit its rows in this database."), at: i)
            }
        }
    }

    // MARK: Row panel and edits

    /// The Row panel's model of result `i`.
    func editor(_ i: Int) -> TableTabModel? { editors.indices.contains(i) ? editors[i] : nil }

    var hasChanges: Bool { editors.contains { $0?.hasChanges == true } }

    var pendingChanges: [PendingChange] { editors.compactMap { $0 }.flatMap(\.gridChanges) }

    func pendingSaveFinished() { for e in editors { e?.pendingSaveFinished() } }

    /// Discard in the header: every result's edits.
    func discardEdits() { for e in editors { e?.discard() } }

    /// ⌘S / Save Changes: the window saves every pending change (Review Changes' order).
    func commit() { saveAll?() }

    /// Runs `action` (which replaces the results, or moves the tab) at once, or after asking when edits are not saved.
    func guarded(_ action: @escaping () -> Void) {
        let n = pendingChanges.count
        guard n > 0, let ask else { action(); return }
        let tables = Set(editors.compactMap { $0?.hasChanges == true ? $0?.label : nil }).sorted().joined(separator: ", ")
        ask(Confirmation(title: String(format: L("Discard %d unsaved changes in %@?"), n, tables),
                         message: L("The changes made to this query's rows that are not saved yet are lost."),
                         button: L("Discard Changes"), action: action))
    }

    /// Grid versions of the results' models: each new model's grid is a new one to the result grid (its edits count
    /// up from there).
    private static var gridVersions = 0
    private static func nextGridVersion() -> Int { gridVersions += 1; return gridVersions << 24 }

    private func readOnlyEditor(_ r: ResultSet, note: String, at i: Int? = nil) -> TableTabModel {
        let m = TableTabModel(session: session, driver: driver, result: r, table: nil, note: note)
        dress(m, at: i)
        return m
    }

    /// What a result's model shows of the tab's own state: its grid version, the sort its statement has, the column order.
    private func dress(_ m: TableTabModel, at i: Int?) {
        m.database = database
        m.grid.version = Self.nextGridVersion()
        if let i {
            m.grid.sorted = resultSorts[i]
            m.showColumnOrder(columnOrders[i])
        }
    }

    /// A run's results: read-only at once, then each one checked (on the connection) for a table it can be edited
    /// through, and its model replaced when it can (or when the reason is known).
    private func makeEditors(_ rs: [ResultSet], sql: String) {
        resolveToken &+= 1
        let token = resolveToken
        let statements = SQLSplitter.split(sql)
        self.statements = rs.indices.map { i in statements.count == rs.count ? statements[i] : (statements.count == 1 ? statements[0] : nil) }
        editors = rs.enumerated().map { i, r in r.columns.isEmpty ? nil : readOnlyEditor(r, note: QueryResultSource.checking, at: i) }
        let d = driver, kind = session.config.kind, session = self.session, database = self.database
        for (i, r) in rs.enumerated() where !r.columns.isEmpty {
            let statement = statements.count == rs.count ? statements[i] : (statements.count == 1 ? statements[0] : nil)
            Task {
                let out = (try? await session.perform(origin: .app) {
                    QueryResultSource.resolve(d, kind: kind, result: r, statement: statement, database: database)
                }) ?? .readOnly(QueryResultSource.unclear)
                guard token == resolveToken, editors.indices.contains(i), let old = editors[i] else { return }
                let m: TableTabModel
                switch out {
                case .editable(let t, let cols, let sources, let note):
                    m = TableTabModel(session: session, driver: d, result: r, table: t, columns: cols, sources: sources, note: note)
                    dress(m, at: i)
                case .readOnly(let why):
                    m = readOnlyEditor(r, note: why, at: i)
                }
                m.selection = old.selection
                m.detailSearch = old.detailSearch
                m.rowPanelScroll = old.rowPanelScroll
                editors[i] = m
            }
        }
    }

    /// Completion for the editor: the catalog of the moment, the driver's dialect.
    func complete(_ text: String, _ cursor: Int) -> SQLCompletion.Result? {
        needColumns(text)
        return SQLCompletion.suggest(text: text, cursor: cursor, catalog: catalog(), dialect: driver.dialect)
    }

    /// Format (⌘I) / Compact (⇧⌘I): the selection, else the statement under the cursor, in place, as one edit
    /// (Undo restores it). A result that would not be the same statement (`SQLFormatter.sameTokens`) is not applied.
    func format(compact: Bool, indent: String) {
        if let n = EditorFormat.apply(editor, dialect: driver.dialect, compact: compact, indent: indent) { note = n }
    }

    // MARK: the statement follows the grid (`QueryRewrite`)

    /// A click on result `i`'s column title: the column goes into the statement's ORDER BY, in the editor, and the
    /// query runs again (asking first about unsaved edits). Refused (with a note) when the statement can't be found or
    /// rewritten, or when the run holds statements that write.
    func sortResult(_ i: Int, column c: Int, ascending: Bool) {
        // The header shows the result's own sort until the new rows are in.
        editor(i)?.grid.sortToken += 1
        guard results.indices.contains(i), statements.indices.contains(i), let st = statements[i] else {
            note = L("The query was not changed: the statement that gave this result is not known."); return
        }
        let names = results[i].columns.map(\.name)
        switch QueryRewrite.orderBy(st, column: c, names: names, ascending: ascending, ordinal: statementOrders[i] == nil, dialect: driver.dialect) {
        case .refused(let why): note = why
        case .rewritten(let new):
            // SQL Server takes no ORDER BY inside the statement the first rows are read from.
            if sampled != nil, driver.dialect == .sqlserver {
                note = L("On SQL Server a Run as Pivot result is not sorted from its titles: sort the Pivot, or Run the statement.")
                return
            }
            let run = Self.replacingOnce(st, with: new, in: lastRun)
            guard SQLSplitter.split(run).allSatisfy({ SQLReadOnly.check($0, dialect: driver.dialect).readOnly }) else {
                note = L("The query was not changed: sorting runs it again, and not every statement of the run only reads."); return
            }
            let name = names[c]
            guarded { [weak self] in
                guard let self else { return }
                guard self.rewriteInEditor(st, with: new) else { return }
                self.note = nil
                self.execute(run, select: i, sort: (i, name, ascending), sample: self.sampled != nil)
            }
        }
    }

    /// Result `i`'s columns dragged to `shown` (names): the select list of its statement follows, in the editor (the
    /// rows are not read again). Refused (with a note) when it can't be; the grid keeps the order either way.
    func columnsMoved(_ i: Int, _ shown: [String]) {
        columnOrders[i] = shown
        editor(i)?.showColumnOrder(shown)
        guard results.indices.contains(i), statements.indices.contains(i), let st = statements[i] else {
            note = L("The query was not changed: the statement that gave this result is not known."); return
        }
        let current = statementOrders[i] ?? results[i].columns.map(\.name)
        guard current != shown else { return }
        switch QueryRewrite.reorder(st, from: current, to: shown, dialect: driver.dialect) {
        case .refused(let why): note = why
        case .rewritten(let new):
            guard rewriteInEditor(st, with: new) else { return }
            note = nil
            statements[i] = new
            statementOrders[i] = shown
            lastRun = Self.replacingOnce(st, with: new, in: lastRun)
        }
    }

    /// Replaces the statement `old` in the editor by `new`, as one change Undo takes back. False (with a note) when
    /// `old` is not in the editor exactly once (the text was edited since it ran).
    private func rewriteInEditor(_ old: String, with new: String) -> Bool {
        guard let tv = editor.textView, let r = Self.soleRange(of: old, in: tv.string),
              editor.replace(r, with: new, action: L("Change Query")) else {
            note = L("The query was not changed: the editor no longer holds the statement as it ran. Run it again first.")
            return false
        }
        return true
    }

    /// Where `statement` stands in `text`, when it stands there once and not as part of a longer name.
    nonisolated static func soleRange(of statement: String, in text: String) -> NSRange? {
        let s = text as NSString
        guard !statement.isEmpty else { return nil }
        var found: NSRange?
        var from = 0
        func wordUnit(_ c: unichar) -> Bool {
            (c >= 48 && c <= 57) || (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || c == 36 || c >= 0x80
        }
        while from < s.length {
            let r = s.range(of: statement, options: [], range: NSRange(location: from, length: s.length - from))
            guard r.location != NSNotFound else { break }
            let before = r.location > 0 && wordUnit(s.character(at: r.location - 1))
            let after = NSMaxRange(r) < s.length && wordUnit(s.character(at: NSMaxRange(r)))
            if !before && !after {
                if found != nil { return nil }
                found = r
            }
            from = r.location + 1
        }
        return found
    }

    /// `text` with its one occurrence of `old` replaced (else `text` itself, when it is `old`; else unchanged).
    nonisolated static func replacingOnce(_ old: String, with new: String, in text: String) -> String {
        guard let r = soleRange(of: old, in: text) else { return text == old ? new : text }
        return (text as NSString).replacingCharacters(in: r, with: new)
    }

    /// Runs the selection, else the statement under the cursor (all = whole editor); asks first when the rows of the
    /// results on screen have unsaved edits.
    func run(all: Bool) {
        let sql: String
        if all { sql = text } else { sql = editor.selectedText ?? editor.currentStatement ?? text }
        let trimmed = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guarded { [weak self] in self?.execute(trimmed) }
    }

    /// `select`: the result to show (else the last with rows); `sort`: the result and column (by name) its ORDER BY
    /// now names, shown on that result's header.
    /// `sample`: only the first rows of `trimmed` (one statement that reads) are read, and its summaries are the server's.
    private func execute(_ trimmed: String, select: Int? = nil, sort: (result: Int, column: String, ascending: Bool)? = nil, sample: Bool = false) {
        let d = driver
        let source = sample ? SummarySQL.bare(trimmed) : nil
        let sent = source.map { SummarySQL.first(SummarySQL.sample, of: $0, dialect: d.dialect) } ?? trimmed
        running = true
        error = nil
        let start = Date()
        runToken &+= 1
        let token = runToken
        runStarted = start
        let config = session.config, session = self.session, home = restoring, bound = self.database
        // Statements that change data go to Change History (`SQLChangeCapture`) when it records this connection.
        let history: SQLChangeCapture.Mode? = config.kind.readOnlySource || !ChangeHistoryStore.shared.records(config)
            ? nil : ChangeHistoryStore.shared.sqlMode
        let sessionKey = SQLChangeCapture.sessionKey(session)
        Task {
            defer { if token == runToken { running = false; runStarted = nil } }
            // BigQuery: the dataset (its connection's database is the project).
            let database = config.kind == .bigquery && !bound.isEmpty ? bound
                : ((try? await session.perform { d.currentDatabase }) ?? config.database)
            do {
                let (rs, left, kept) = try await session.perform(origin: .user) { () throws -> ([ResultSet], String?, SQLChangeCapture.Kept?) in
                    let rs: [ResultSet], kept: SQLChangeCapture.Kept?
                    if let mode = history, source == nil {
                        let o = try SQLChangeCapture.run(d, kind: config.kind, session: sessionKey, sql: trimmed, mode: mode)
                        rs = o.results
                        kept = o.captured.map { SQLChangeCapture.Kept(captured: $0, database: d.currentDatabase) }
                    } else {
                        rs = try d.execute(sent)
                        kept = nil
                    }
                    // A `USE` in the text moved the connection: back to the tab's database, said below the header. The
                    // driver only knows the database it chose itself, so after a `USE` the server is asked.
                    guard let home else { return (rs, nil, kept) }
                    let saysUse = trimmed.range(of: #"(?im)(^|;)\s*use\s+"#, options: .regularExpression) != nil
                    guard saysUse || d.currentDatabase != home else { return (rs, nil, kept) }
                    let ask = config.kind == .sqlserver ? "SELECT DB_NAME()" : "SELECT DATABASE()"
                    let now = ((try? d.query(ask))?.rows.first?.first ?? nil) ?? d.currentDatabase
                    guard now != home else { return (rs, nil, kept) }
                    try? d.useDatabase(home)
                    return (rs, now, kept)
                }
                if let kept { ChangeHistoryStore.shared.record(kept.entry(config, source: ChangeEntry.sqlSource)) }
                // What ran, ran: it is in the history and the sidebar follows it even when its rows are no longer wanted.
                let took = Date().timeIntervalSince(start)
                QueryHistoryStore.shared.record(sql: trimmed, connection: config.name, connectionID: config.id.uuidString, database: database,
                                                millis: Int(took * 1000), rows: Self.rowCount(rs), error: nil)
                if Self.changesObjects(trimmed) { objectsChanged() }
                guard token == runToken else { return }
                note = left.map { String(format: L("The statements ran in %@ (USE); this tab stays on %@. To work in %@, choose it in the tab's database menu."), $0, bound, $0) }
                lastRun = trimmed
                results = rs
                summary.rowsReplaced()
                sampled = source
                // Run again, the statement's summary is asked for again.
                summary.remote = nil
                summary.remote = source.map(remote)
                if source != nil {
                    summary.view = summary.view == .chart ? .chart : .pivot
                    note = String(format: L("Only the first %d rows were read. The Pivot and the Chart are worked out by the server over every row; Run reads them all."), SummarySQL.sample)
                    // The server reads the statement inside another, where a column is known by its name alone.
                    let unusable = SummarySQL.unusable(rs.last(where: { !$0.columns.isEmpty })?.columns.map(\.name) ?? [])
                    if !unusable.isEmpty {
                        note = String(format: L("The Pivot can't tell these columns apart: %@. Give each a name of its own (AS) and run it again."),
                                      unusable.map { $0.isEmpty ? L("(no name)") : $0 }.joined(separator: ", "))
                    }
                }
                columnOrders = [:]
                statementOrders = [:]
                resultSorts = [:]
                if let sort, rs.indices.contains(sort.result),
                   let c = rs[sort.result].columns.firstIndex(where: { $0.name == sort.column }) {
                    resultSorts[sort.result] = GridSort(column: c, ascending: sort.ascending)
                }
                makeEditors(rs, sql: trimmed)
                selectedResult = select.flatMap { rs.indices.contains($0) && !rs[$0].columns.isEmpty ? $0 : nil }
                    ?? rs.lastIndex(where: { !$0.columns.isEmpty }) ?? max(0, rs.count - 1)
                gridVersion += 1
                elapsed = took
            } catch {
                guard token == runToken else { return }
                self.error = error.localizedDescription
                // The server's own words stay; what Run as Pivot asks of a statement is said after them.
                if source != nil {
                    self.error = error.localizedDescription + "\n" + L("Run as Pivot reads the statement inside another one: each of its columns needs a name of its own (AS), and no two the same.")
                }
                // PostgreSQL, SQLSTATE 22P02 naming an enum type: its labels, read from the catalog, appended.
                if config.kind == .postgres, (error as? DBError)?.sqlState == EnumErrorHint.sqlState {
                    if let sql = EnumErrorHint.labelsSQL(message: error.localizedDescription),
                       let row = (try? await session.perform(origin: .app, { try d.query(sql) }))?.rows.first, row.count == 2,
                       let type = row[0], let l = row[1], !l.isEmpty {
                        self.error = error.localizedDescription + "\n" + String(format: L("Valid values of %@: %@"), type, l)
                    }
                }
                results = []
                summary.rowsReplaced()
                sampled = nil
                summary.remote = nil
                resolveToken &+= 1
                editors = []
                elapsed = Date().timeIntervalSince(start)
                QueryHistoryStore.shared.record(sql: trimmed, connection: config.name, connectionID: config.id.uuidString, database: database,
                                                millis: Int(elapsed * 1000), rows: nil, error: error.localizedDescription)
            }
        }
    }

    /// Stops waiting for the run under way: what it brings back is not shown.
    func cancelRun() {
        guard runStarted != nil else { return }
        runToken &+= 1
        running = false
        runStarted = nil
        note = L("Stopped waiting. The server may still be working on that request; the next one starts after it.")
    }

    /// The statement whose first rows the results hold (Run as Pivot): its Pivot and Chart are the server's. Nil: the
    /// results hold every row.
    private(set) var sampled: String?

    /// Runs the selection, else the statement under the cursor, as a pivot: its first rows are read (they say what
    /// its columns are) and the Pivot and the Chart are worked out by the server, so its rows are never all loaded.
    func runAsPivot() {
        let sql = (editor.selectedText ?? editor.currentStatement ?? text).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sql.isEmpty else { return }
        guard SQLSplitter.split(sql).count == 1, SQLReadOnly.check(sql, dialect: driver.dialect).readOnly, SummarySQL.bare(sql) != nil else {
            note = L("Run as Pivot takes one statement that only reads: select it, or put the cursor in it.")
            return
        }
        guarded { [weak self] in self?.execute(sql, sample: true) }
    }

    /// The server's summaries of `statement`, on this tab's connection.
    private func remote(_ statement: String) -> SummaryRemote {
        let d = driver, session = self.session
        return SummaryRemote(id: statement) { spec, dated in
            try await session.perform(origin: .user) {
                try SummarySQL.make(statement: statement, spec: spec, dated: dated, dialect: d.dialect) { try d.query($0).rows }
            }
        }
    }

    /// The statement result `i` came from, when it is known.
    func statement(of i: Int) -> String? { statements.indices.contains(i) ? statements[i] : nil }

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
                // Edits made in the Row panel: saved with the window's other changes, as a table tab's.
                if model.hasChanges {
                    Button("Discard") { model.discardEdits() }
                    if let review = model.review { Button("Review…") { review() } }
                    Button("Save Changes") { model.commit() }.keyboardShortcut("s", modifiers: .command).primaryButton()
                }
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
                Button { model.runAsPivot() } label: { Label("Run as Pivot", systemImage: "tablecells") }
                    .help("Summarise the statement on the server: a pivot or a chart of all its rows, without reading them")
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
                        .overlay {
                            if model.runStarted != nil {
                                RunningOverlay(started: model.runStarted, what: L("Running the statements…")) { model.cancelRun() }
                            }
                        }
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
                    let ed = model.editor(min(model.selectedResult, model.results.count - 1))
                    if let e = ed?.error { ErrorBanner(text: e) { ed?.error = nil }; Divider() }
                    if model.summary.view != .grid {
                        SummaryPane(model: model.summary,
                                    data: ed?.grid ?? GridData(columns: r.columns, rows: r.rows, version: model.gridVersion * 1000 + model.selectedResult),
                                    widthKey: "summary|query|\(ObjectIdentifier(model).hashValue)|\(model.selectedResult)", actions: model.gridActions,
                                    drill: SummaryDrill(dialect: model.driver.dialect,
                                                        select: { SummaryFilter.select(statement: model.statement(of: min(model.selectedResult, model.results.count - 1)), condition: $0) },
                                                        open: { model.openInNewTab($0) },
                                                        grouped: { spec, dated in
                                                            SummarySQL.readable(statement: model.statement(of: min(model.selectedResult, model.results.count - 1)),
                                                                                spec: spec, dated: dated, dialect: model.driver.dialect)
                                                        }))
                    } else {
                    SidePaneSplit(edge: .trailing, width: model.rowPanelWidth, minWidth: 200, maxWidth: 560,
                                  showSide: model.showRowPanel && ed != nil, keepsSide: true, onResize: { model.rowPanelWidth = $0 }) {
                        if let ed { RowDetail(model: ed, shown: model.showRowPanel).id(ObjectIdentifier(ed)) }
                    } main: {
                        let idx = min(model.selectedResult, model.results.count - 1)
                        let editable = ed?.queryEditable == true
                        DataGrid(data: ed?.grid ?? GridData(columns: r.columns, rows: r.rows, version: model.gridVersion * 1000 + model.selectedResult,
                                                            numberColumns: GridData.numberColumns(r.columns, dialect: model.driver.dialect)),
                                 editable: editable, selection: ed?.selection,
                                 callbacks: GridCallbacks(
                                    onEdit: { row, c, v in ed?.edit(row: row, col: c, value: v) },
                                    onSelect: { ed?.selection = $0 },
                                    onSort: { c, asc in model.sortResult(idx, column: c, ascending: asc) },
                                    onDeleteRows: editable ? { ed?.deleteRows($0) } : nil,
                                    cellMenu: editable ? { rows, c in ed.map { CellValueMenu.items($0, rows: rows, col: c) } ?? [] } : nil,
                                    tailMenu: {
                                        [GridMenuItem(title: L("Export Rows…")) {
                                            model.exportSheet = TableExportModel(query: model, result: idx)
                                        }]
                                    },
                                    valueChoices: { row, c in ed?.valueChoices(row: row, col: c) },
                                    onChoose: { row, c, ch in ed?.choose(row: row, col: c, ch) },
                                    onColumnsMoved: { model.columnsMoved(idx, $0) }), actions: model.gridActions)
                        .widths("query|\(ObjectIdentifier(model).hashValue)|\(model.selectedResult)", persist: false)
                        .remembers("result \(model.selectedResult)")
                        .arranged(model.columnOrders[idx])
                    }
                    }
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
                    if !r.columns.isEmpty, model.error == nil { ResultViewPicker(model: model.summary) }
                    Text(verbatim: r.columns.isEmpty ? (r.message ?? "")
                         : String(format: model.sampled != nil ? L("First %d rows") : L("%d rows"), r.rows.count)).foregroundStyle(.secondary)
                }
                Spacer()
                ElapsedText(seconds: model.elapsed)
                if let r = current, !r.columns.isEmpty {
                    Button { model.exportSheet = TableExportModel(query: model, result: min(model.selectedResult, model.results.count - 1)) } label: {
                        Image(systemName: "square.and.arrow.up")
                    }
                    .iconControl(L("Export Rows…"), help: L("Export this result to a CSV, JSON or SQL file (⌥⌘E)"))
                    if model.summary.view == .grid {
                        Button { model.showRowPanel.toggle() } label: { Image(systemName: "sidebar.right") }.iconControl(L("Row detail"))
                            .accessibilityAddTraits(model.showRowPanel ? .isSelected : [])
                    }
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
                    Button { model.guarded { model.chooseDatabase(db) } } label: {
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

