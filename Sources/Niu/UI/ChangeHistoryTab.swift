import SwiftUI
import AppKit

/// Change History: the changes saved from grids and document editors (`ChangeHistoryStore`), filtered by connection,
/// table, kind and date; the fields of the one chosen, as they were and as they became; and their restore, which is
/// staged in Review Changes like any other change (nothing runs until Apply), after checking that nothing changed the
/// rows since.
@MainActor @Observable
final class ChangeHistoryTabModel {
    enum Period: String, CaseIterable, Identifiable {
        case today, week, month, all
        var id: String { rawValue }
        var title: String {
            switch self {
            case .today: return L("Today")
            case .week: return L("Last 7 days")
            case .month: return L("Last 30 days")
            case .all: return L("Any date")
            }
        }
        var start: Date? {
            switch self {
            case .today: return Calendar.current.startOfDay(for: Date())
            case .week: return Date().addingTimeInterval(-7 * 86_400)
            case .month: return Date().addingTimeInterval(-30 * 86_400)
            case .all: return nil
            }
        }
    }

    let store = ChangeHistoryStore.shared
    weak var workspace: WorkspaceModel?
    /// The connection of the window: the filter starts on it, and only its changes can be restored here.
    let connectionID: String
    /// nil: every connection.
    var connection: String?
    /// nil: every database of the connection.
    var database: String?
    var tableFilter = ""
    var op: ChangeOp?
    var period = Period.all
    var selection: ChangeEntry.ID?
    /// Only this change and the changes linked to it by restores (see `group`); the other filters wait.
    var related: UUID?
    /// The row of the chosen entry shown in the fields list, and the rows and fields ticked for a restore.
    var row = 0
    var rows: Set<Int> = []
    var fields: Set<String> = []
    var busy = false
    var error: String?
    /// The width of the detail pane, kept while the app runs.
    static var detailWidth: CGFloat = 520
    /// Rows changed since: shown before the restore goes on.
    var conflicts: [String] = []
    @ObservationIgnored var proceed: (() -> Void)?

    init(workspace: WorkspaceModel, database: String? = nil, table: String? = nil) {
        self.workspace = workspace
        connectionID = workspace.session.config.id.uuidString
        connection = connectionID
        self.database = database
        tableFilter = table ?? ""
    }

    var entries: [ChangeEntry] {
        if let related {
            let ids = group(related)
            return store.entries.filter { ids.contains($0.id) }
        }
        let start = period.start, q = tableFilter.trimmingCharacters(in: .whitespaces).lowercased()
        return store.entries.filter { e in
            (connection == nil || e.connectionID == connection)
                && (database == nil || e.database == database)
                && (op == nil || e.op == op)
                && (start.map { e.date >= $0 } ?? true)
                && (q.isEmpty || e.tableLabel.lowercased().contains(q) || e.database.lowercased().contains(q)
                    || (e.statement?.lowercased().contains(q) ?? false))
        }
    }

    var selected: ChangeEntry? { selection.flatMap { id in store.entries.first { $0.id == id } } }

    /// The changes some later change restored.
    var restored: Set<UUID> { Set(store.entries.compactMap(\.restores)) }

    /// `id`, what it restores, what restores it, and so on both ways.
    func group(_ id: UUID) -> Set<UUID> {
        var ids: Set<UUID> = [id], grew = true
        while grew {
            grew = false
            for e in store.entries {
                guard let r = e.restores else { continue }
                if ids.contains(r), ids.insert(e.id).inserted { grew = true }
                if ids.contains(e.id), ids.insert(r).inserted { grew = true }
            }
        }
        return ids
    }

    /// The fields of row `r` of `e` that later changes restored, with the date of the latest restore of each. A
    /// restore of an insert or a delete puts the whole row back: every field counts.
    func restoredFields(_ e: ChangeEntry, _ r: ChangeRow) -> [String: Date] {
        var out: [String: Date] = [:]
        let key = (e.op == .update ? r.keyAfter : r.key).map { [$0.name, $0.value ?? "\u{0}"] }
        for x in store.entries where x.restores == e.id {
            for xr in x.rows {
                let same = r.docID.map { xr.docID == $0 } ?? (!key.isEmpty && xr.key.map { [$0.name, $0.value ?? "\u{0}"] } == key)
                guard same else { continue }
                let names = e.op == .update ? (xr.after + xr.before).map(\.name) : r.fieldNames
                for n in names { out[n] = max(out[n] ?? x.date, x.date) }
            }
        }
        return out
    }

    /// Whether `e` restores another change or was restored: it has related changes to show.
    func isLinked(_ e: ChangeEntry) -> Bool { e.restores != nil || restored.contains(e.id) }

    func showRelated(_ e: ChangeEntry) {
        related = e.id
        if selection != e.id { select(e.id) }
    }

    /// Everything the chosen change has (rows, and an update's fields) is ticked.
    func allTicked(_ e: ChangeEntry) -> Bool {
        rows == Set(e.rows.indices) && (e.op != .update || fields == Set(e.rows.flatMap(\.fieldNames)))
    }

    func nothingTicked(_ e: ChangeEntry) -> Bool { rows.isEmpty || (e.op == .update && fields.isEmpty) }

    /// Ticks everything, or nothing when everything is ticked.
    func toggleAll(_ e: ChangeEntry) {
        if allTicked(e) { rows = []; fields = [] }
        else { rows = Set(e.rows.indices); fields = Set(e.rows.flatMap(\.fieldNames)) }
    }

    /// The connections that have entries (id, name), this window's first.
    var connections: [(id: String, name: String)] {
        var seen = Set<String>(), out: [(String, String)] = []
        for e in store.entries where seen.insert(e.connectionID).inserted { out.append((e.connectionID, e.connection)) }
        return out.sorted { ($0.0 == connectionID ? 0 : 1, $0.1) < ($1.0 == connectionID ? 0 : 1, $1.1) }
    }

    /// The databases with entries in the chosen connection (all connections: none to choose), the tab's own first.
    var databases: [String] {
        guard let connection else { return [] }
        var seen = Set<String>(), out: [String] = []
        for e in store.entries where e.connectionID == connection && seen.insert(e.database).inserted { out.append(e.database) }
        if let d = database, !seen.contains(d) { out.append(d) }
        return out.sorted()
    }

    /// A new entry chosen: every row and field ticked.
    func select(_ id: ChangeEntry.ID?) {
        selection = id
        row = 0
        guard let e = selected else { rows = []; fields = []; return }
        rows = Set(e.rows.indices)
        fields = Set(e.rows.flatMap(\.fieldNames))
    }

    /// Why the chosen entry cannot be restored here; nil when it can.
    func blocker(_ e: ChangeEntry) -> String? {
        if e.rows.isEmpty { return L("Only the statement was kept for this change, so it cannot be restored from here.") }
        if e.connectionID != connectionID { return String(format: L("Open the connection %@ to restore this change."), e.connection) }
        if e.op == .insert && !e.isMongo && e.rows.allSatisfy(\.key.isEmpty) {
            return L("The server made the key of these rows, so they cannot be found again: delete them from the table.")
        }
        return nil
    }

    private func chosenRows(_ e: ChangeEntry) -> [(Int, ChangeRow)] {
        e.rows.enumerated().filter { rows.contains($0.offset) }.map { ($0.offset, $0.element) }
    }

    /// Only an update restores some fields; the others put whole rows back.
    private func chosenFields(_ e: ChangeEntry) -> Set<String>? {
        guard e.op == .update else { return nil }
        let every = Set(e.rows.flatMap(\.fieldNames))
        return fields == every ? nil : fields
    }

    /// The statements that restore the ticked rows (and fields), as text to copy.
    func revertText(_ e: ChangeEntry) -> String {
        let f = chosenFields(e)
        let picked = chosenRows(e)
        if e.isMongo {
            return picked.compactMap { _, r in (try? ChangeRevert.mongo(e, r, fields: f, db: e.database)).flatMap { $0 }.map(ChangeRevert.mongoText) }
                .joined(separator: ";\n") + ";"
        }
        if DBKind(rawValue: e.kind)?.isAPI == true {
            return picked.compactMap { _, r in ChangeRevert.odataText(e, r, fields: f) }.joined(separator: "\n")
        }
        let d = workspace?.session.sql?.dialect ?? dialect(e.kind)
        return picked.compactMap { _, r in ChangeRevert.sql(e, r, fields: f, dialect: d) }.joined(separator: ";\n") + ";"
    }

    private func dialect(_ kind: String) -> SQLDialect {
        switch DBKind(rawValue: kind) {
        case .mysql?, .mariadb?: return .mysql
        case .sqlserver?: return .sqlserver
        case .sqlite?, .csv?: return .sqlite
        case .bigquery?: return .bigquery
        default: return .postgres
        }
    }

    func copy(_ e: ChangeEntry) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(revertText(e), forType: .string)
    }

    /// Checks the rows still hold what the change left, then stages the restore and opens Review Changes. When some
    /// changed since, says how first (`conflicts`) and goes on only if asked.
    func restore(_ e: ChangeEntry) {
        guard let ws = workspace, blocker(e) == nil, !busy else { return }
        let picked = chosenRows(e)
        let f = chosenFields(e)
        guard !picked.isEmpty else { return }
        guard let s = ws.openSpaces.first(where: { $0.name == e.database }) ?? ws.openDatabase(e.database, focus: false) else {
            error = String(format: L("The database %@ could not be opened."), e.database)
            return
        }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            var found: [String] = []
            var api: (place: BusinessCentralDriver.Place, etags: [Int: String])?
            do {
                if let d = s.session.api, d.graph != nil {
                    // GraphQL: its rows carry no version to compare; the restore goes as the inverse mutation.
                    let db = e.database, table = e.table
                    api = (try await s.session.perform(origin: .user) { try d.place(db, company: nil, table: table) }, [:])
                } else if let d = s.session.api {
                    // Each row read by its key as it is now: compared with what the change left, its etag kept for
                    // the request that takes the change back.
                    let db = e.database, company = e.schema, table = e.table
                    let place = try await s.session.perform(origin: .user) { try d.place(db, company: try d.company(named: company), table: table) }
                    var etags: [Int: String] = [:]
                    for (i, r) in picked {
                        let key = ChangeRevert.keyDict(e.op == .update ? r.keyAfter : r.key)
                        guard !key.isEmpty else { continue }
                        let now = try await s.session.perform(origin: .user) { try d.row(db, place: place, key: key) }
                        if let t = now?.etag { etags[i] = t }
                        let cols = ChangeRevert.expected(e, r).map(\.name)
                        let numbers = Set(cols.filter { BusinessCentralDriver.typeClass(BusinessCentralDriver.typeLabel(place.types[$0] ?? "")).isNumber })
                        found += ChangeRevert.conflicts(e, r, found: now.map { v in cols.map { v.values[$0] ?? nil } }, columns: cols, numbers: numbers)
                            .map { Self.line(e, i, $0) }
                    }
                    api = (place, etags)
                } else if let d = s.session.mongo {
                    for (i, r) in picked {
                        guard let idText = r.docID else { continue }
                        let id = try MongoJSON.parse(idText), db = e.database, coll = e.table
                        let doc = try await s.session.perform(origin: .user) {
                            try d.find(db: db, coll: coll, filter: BSONDocument([("_id", id)]), projection: nil, sort: nil, skip: 0, limit: 1).first
                        }
                        found += ChangeRevert.mongoConflicts(e, r, found: doc).map { Self.line(e, i, $0) }
                    }
                } else if let d = s.session.sql {
                    for (i, r) in picked {
                        guard let p = ChangeRevert.probe(e, r, dialect: d.dialect) else { continue }
                        let sql = p.sql
                        let rs = try await s.session.perform(origin: .user) { try d.query(sql) }
                        if rs.rows.count > 1 { found.append(Self.line(e, i, L("More than one row has this key now."))); continue }
                        let numbers = Set(zip(p.columns, rs.columns).filter { SQLTypeClass.of($0.1.typeName, dialect: d.dialect).isNumber }.map(\.0))
                        found += ChangeRevert.conflicts(e, r, found: rs.rows.first, columns: p.columns, numbers: numbers).map { Self.line(e, i, $0) }
                    }
                } else {
                    error = L("This database cannot be changed from here.")
                    return
                }
            } catch {
                self.error = error.localizedDescription
                return
            }
            let go: () -> Void = { [weak self] in self?.stage(e, picked, fields: f, in: s, api: api) }
            if found.isEmpty { go() } else { conflicts = found; proceed = go }
        }
    }

    /// A GraphQL change taken back: the old values written by the update mutation, a deleted row created again, an
    /// inserted row deleted. nil: the table has no such mutation (or mutations are off).
    static func graphRevert(_ g: GraphQLAPI, _ e: ChangeEntry, _ r: ChangeRow, fields f: Set<String>?) -> BusinessCentralDriver.Write? {
        func id(_ vs: [ChangeValue]) -> String? { vs.first { $0.name == "id" }?.value ?? nil }
        switch e.op {
        case .statement: return nil
        case .update:
            return g.write(.update, table: e.table, id: id(r.keyAfter), values: r.before.filter { f?.contains($0.name) ?? true }.map { ($0.name, $0.value) })
        case .delete: return g.write(.create, table: e.table, id: nil, values: r.before.map { ($0.name, $0.value) })
        case .insert: return g.write(.delete, table: e.table, id: id(r.key), values: [])
        }
    }

    private static func line(_ e: ChangeEntry, _ i: Int, _ text: String) -> String {
        e.rows.count > 1 ? String(format: L("Row %d: %@"), i + 1, text) : text
    }

    /// Puts the restore in Review Changes, one change per row, and opens it.
    private func stage(_ e: ChangeEntry, _ picked: [(Int, ChangeRow)], fields f: Set<String>?, in s: DatabaseSpace,
                       api: (place: BusinessCentralDriver.Place, etags: [Int: String])? = nil) {
        conflicts = []
        proceed = nil
        let label = e.tableLabel + " · " + L("restore")
        for (i, r) in picked {
            let history = ChangeDraft(op: ChangeRevert.inverse(e.op), schema: e.schema, table: e.table,
                                      rows: [ChangeRevert.draft(e, r, fields: f)], restores: e.id)
            let key = "history:\(e.id.uuidString):\(i)"
            if let api {
                let write = s.session.api?.graph.map { Self.graphRevert($0, e, r, fields: f) }
                    ?? ChangeRevert.odata(e, r, fields: f, place: api.place, etag: api.etags[i])
                guard let w = write else { continue }
                s.staged.stage(key: key, subject: "history:\(e.id.uuidString)", label: label, icon: "clock.arrow.circlepath",
                               scope: .database, PreparedStatement(w.display, transactional: false), odata: w, history: history)
            } else if e.isMongo {
                guard let w = (try? ChangeRevert.mongo(e, r, fields: f, db: e.database)).flatMap({ $0 }) else { continue }
                s.staged.stage(key: key, subject: "history:\(e.id.uuidString)", label: label, icon: "clock.arrow.circlepath",
                               scope: .database, PreparedStatement(ChangeRevert.mongoText(w), transactional: false), mongo: w, history: history)
            } else if let d = s.session.sql, let sql = ChangeRevert.sql(e, r, fields: f, dialect: d.dialect) {
                s.staged.stage(key: key, subject: "history:\(e.id.uuidString)", label: label, icon: "clock.arrow.circlepath",
                               scope: .database, PreparedStatement(sql), history: history)
            }
        }
        workspace?.reviewing = true
    }
}

/// A change's date and time in the app's language, which may not be the system's.
private func dateText(_ d: Date, _ date: Date.FormatStyle.DateStyle = .abbreviated) -> String {
    d.formatted(Date.FormatStyle(date: date, time: .standard).locale(Localization.locale))
}

struct ChangeHistoryTabView: View {
    @Bindable var model: ChangeHistoryTabModel
    @Environment(ConnectionStore.self) private var connections

    private var recording: Bool {
        connections.settings.changeHistoryEnabled && !connections.settings.changeHistoryOff.contains(model.connectionID)
    }

    var body: some View {
        VStack(spacing: 0) {
            TabHeader(title: L("Change History"), subtitle: subtitle) {
                Toggle(L("Record this connection"), isOn: Binding(get: { recording }, set: { setRecording($0) }))
                    .toggleStyle(.switch).controlSize(.small)
                    .disabled(!connections.settings.changeHistoryEnabled)
                    .help(L("Keeps the rows and documents changed from the grids of this connection (Settings › General turns it off everywhere)"))
            }
            Divider()
            filters
            Divider()
            if let e = model.error { ErrorBanner(text: e) { model.error = nil }; Divider() }
            if SecretStore.keys == nil {
                notice(L("No encryption key is in use: changes are not recorded and the history cannot be read."))
            } else if model.store.unreadable > 0 {
                notice(String(format: L("%d entries were sealed with another key and cannot be read."), model.store.unreadable))
            }
            SidePaneSplit(edge: .trailing, width: ChangeHistoryTabModel.detailWidth, minWidth: 360, maxWidth: 900,
                          onResize: { ChangeHistoryTabModel.detailWidth = $0 }) {
                detail.frame(maxHeight: .infinity)
            } main: {
                list
            }
        }
        .task { await model.store.load() }
        .alert(L("Some rows changed after this change"), isPresented: Binding(get: { !model.conflicts.isEmpty }, set: { if !$0 { model.conflicts = []; model.proceed = nil } })) {
            Button(L("Restore Anyway"), role: .destructive) { model.proceed?() }
            Button("Cancel", role: .cancel) { model.conflicts = []; model.proceed = nil }
        } message: {
            Text(verbatim: model.conflicts.prefix(8).joined(separator: "\n") + (model.conflicts.count > 8 ? "\n…" : "")
                 + "\n\n" + L("Restoring writes the old values over what is there now."))
        }
    }

    private var subtitle: String {
        let n = model.entries.count
        return n == 1 ? L("1 change") : String(format: L("%d changes"), n)
    }

    private func setRecording(_ on: Bool) {
        var off = Set(connections.settings.changeHistoryOff)
        if on { off.remove(model.connectionID) } else { off.insert(model.connectionID) }
        connections.settings.changeHistoryOff = off.sorted()
        connections.settings.save()
    }

    private func notice(_ text: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "lock.trianglebadge.exclamationmark").foregroundStyle(.orange)
            Text(verbatim: text).font(.callout)
            Spacer()
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }

    @ViewBuilder private var filters: some View {
        if model.related != nil {
            HStack(spacing: 8) {
                Image(systemName: GridCell.outSymbol).foregroundStyle(.secondary)
                Text("A change and the changes that restore it").font(.callout)
                Button { model.related = nil } label: { Label("Show All Changes", systemImage: "xmark.circle.fill") }
                    .buttonStyle(.borderless).controlSize(.small)
                Spacer()
            }
            .padding(.horizontal, 12).padding(.vertical, 7)
        } else {
            filterBar
        }
    }

    private var filterBar: some View {
        HStack(spacing: 10) {
            Picker(L("Connection"), selection: $model.connection) {
                Text("All connections").tag(String?.none)
                ForEach(model.connections, id: \.id) { c in Text(verbatim: c.name).tag(String?.some(c.id)) }
                if !model.connections.contains(where: { $0.id == model.connectionID }) {
                    Text(verbatim: model.workspace?.session.config.name ?? "").tag(String?.some(model.connectionID))
                }
            }
            .fixedSize()
            .onChange(of: model.connection) { _, c in if c == nil { model.database = nil } }
            if model.connection != nil {
                Picker(L("Database"), selection: $model.database) {
                    Text("All databases").tag(String?.none)
                    ForEach(model.databases, id: \.self) { d in Text(verbatim: d.isEmpty ? "—" : d).tag(String?.some(d)) }
                }
                .fixedSize()
            }
            TextField(L("Table"), text: $model.tableFilter, prompt: Text("Table or database"))
                .textFieldStyle(.roundedBorder).frame(maxWidth: 200)
            Picker(L("Operation"), selection: $model.op) {
                Text("Any operation").tag(ChangeOp?.none)
                ForEach(ChangeOp.allCases, id: \.self) { o in Text(verbatim: o.title).tag(ChangeOp?.some(o)) }
            }
            .fixedSize()
            Picker(L("Date"), selection: $model.period) {
                ForEach(ChangeHistoryTabModel.Period.allCases) { p in Text(verbatim: p.title).tag(p) }
            }
            .fixedSize()
            Spacer()
        }
        .labelsHidden()
        .controlSize(.small)
        .padding(.horizontal, 12).padding(.vertical, 7)
    }

    private var list: some View {
        Table(model.entries, selection: Binding(get: { model.selection }, set: { model.select($0) })) {
            TableColumn(L("Date")) { e in
                Text(verbatim: dateText(e.date, Calendar.current.isDateInToday(e.date) ? .omitted : .abbreviated))
                    .monospacedDigit()
                    .help(dateText(e.date, .complete))
            }
            .width(min: 70, ideal: 120)
            TableColumn(L("Connection")) { e in Text(verbatim: e.connection).lineLimit(1) }.width(min: 70, ideal: 110)
            TableColumn(L("Table")) { e in
                Text(verbatim: place(e)).lineLimit(1).truncationMode(.middle)
            }
            .width(min: 90, ideal: 170)
            TableColumn(L("Operation")) { e in
                HStack(spacing: 4) {
                    Label { Text(verbatim: opTitle(e)).lineLimit(1) } icon: {
                        Image(systemName: e.op.icon).foregroundStyle(color(e.op))
                    }
                    Spacer(minLength: 0)
                    if model.isLinked(e) && model.related == nil {
                        Button { model.showRelated(e) } label: { Image(systemName: GridCell.outSymbol) }
                            .buttonStyle(.borderless)
                            .help(L("Show this change and the changes that restore it"))
                    }
                }
            }
            .width(min: 80, ideal: 150)
            TableColumn(L("Rows")) { e in Text(verbatim: rowCount(e)).monospacedDigit() }.width(min: 36, ideal: 50)
        }
        .overlay {
            if model.store.loaded && model.entries.isEmpty {
                Text(model.store.entries.isEmpty ? "No changes recorded yet. Changes saved from the grids and document editors, and SQL that changes data, appear here."
                                                 : "No change matches the filters.")
                    .foregroundStyle(.secondary).multilineTextAlignment(.center).padding(30)
            } else if !model.store.loaded {
                ProgressView().controlSize(.small)
            }
        }
    }

    /// The database and table; for a statement with no table, the statement's start.
    private func place(_ e: ChangeEntry) -> String {
        let what = e.table.isEmpty ? (e.statement ?? "").split(whereSeparator: \.isNewline).joined(separator: " ") : e.tableLabel
        return e.database.isEmpty ? what : "\(e.database) · \(what)"
    }

    /// The rows kept; for a statement kept alone, the count the server gave (– when it gave none).
    private func rowCount(_ e: ChangeEntry) -> String {
        if !e.rows.isEmpty { return "\(e.rows.count)" }
        return e.affected.map { "\($0)" } ?? "–"
    }

    /// "Update", "Update · restored" (a later change restored it), "Update · restore" (it restores another),
    /// "Update · SQL" (run from a query tab), "Update · MCP" (an MCP client ran it).
    private func opTitle(_ e: ChangeEntry) -> String {
        var parts = [e.op.title]
        if e.isMCP { parts.append("MCP") } else if e.source == ChangeEntry.sqlSource { parts.append("SQL") }
        if model.restored.contains(e.id) { parts.append(L("restored")) }
        if e.restores != nil { parts.append(L("restore")) }
        return parts.joined(separator: " · ")
    }

    private func color(_ op: ChangeOp) -> Color {
        switch op { case .insert: return .green; case .update: return .blue; case .delete: return .red; case .statement: return .purple }
    }

    @ViewBuilder private var detail: some View {
        if let e = model.selected {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 3) {
                    Label { Text(verbatim: e.table.isEmpty ? e.op.title : e.tableLabel).font(.headline) } icon: { Image(systemName: e.op.icon).foregroundStyle(color(e.op)) }
                    Text(verbatim: [opTitle(e), e.connection, e.database, dateText(e.date)]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                        .font(.caption).foregroundStyle(.secondary)
                    if model.isLinked(e) && model.related == nil {
                        Button { model.showRelated(e) } label: { Label("Show Related Changes", systemImage: GridCell.outSymbol) }
                            .buttonStyle(.link).font(.caption)
                    }
                }
                .padding(12)
                Divider()
                if let text = e.statement { statementView(text, mcp: e.isMCP, alone: e.rows.isEmpty); Divider() }
                if e.rows.count > 1 { rowList(e); Divider() }
                if !e.rows.isEmpty { fieldList(e); Divider() }
                actions(e)
            }
        } else {
            Text("Choose a change to see what it changed.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func rowTitle(_ e: ChangeEntry, _ r: ChangeRow) -> String {
        if let id = r.docID { return "_id " + id }
        let key = e.op == .update ? r.keyAfter : r.key
        if key.isEmpty { return r.after.prefix(3).map { "\($0.name) = \($0.value ?? "NULL")" }.joined(separator: ", ") }
        return key.map { "\($0.name) = \($0.value ?? "NULL")" }.joined(separator: ", ")
    }

    private func rowList(_ e: ChangeEntry) -> some View {
        List {
            ForEach(Array(e.rows.enumerated()), id: \.offset) { i, r in
                HStack(spacing: 8) {
                    Toggle("", isOn: Binding(get: { model.rows.contains(i) }, set: { if $0 { model.rows.insert(i) } else { model.rows.remove(i) } }))
                        .labelsHidden().toggleStyle(.checkbox)
                    Text(verbatim: rowTitle(e, r)).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    Spacer()
                    let done = model.restoredFields(e, r)
                    if !done.isEmpty { restoredBadge(done.values.max(), partial: e.op == .update && done.count < r.fieldNames.count) }
                }
                .contentShape(Rectangle())
                .onTapGesture { model.row = i }
                .listRowBackground(model.row == i ? Color.accentColor.opacity(0.15) : Color.clear)
            }
        }
        .frame(minHeight: 70, idealHeight: 120, maxHeight: 160)
    }

    private func fieldList(_ e: ChangeEntry) -> some View {
        let r = e.rows.indices.contains(model.row) ? e.rows[model.row] : e.rows.first
        let done = r.map { model.restoredFields(e, $0) } ?? [:]
        return ScrollView {
            if let r {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 8) {
                    GridRow {
                        if e.op == .update { Text(verbatim: "") }
                        Text("Field").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text("Change").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if !done.isEmpty { Text(verbatim: "") }
                    }
                    ForEach(r.fieldNames, id: \.self) { name in
                        let b = r.value(r.before, name), a = r.value(r.after, name)
                        GridRow(alignment: .firstTextBaseline) {
                            if e.op == .update {
                                Toggle("", isOn: Binding(get: { model.fields.contains(name) },
                                                         set: { if $0 { model.fields.insert(name) } else { model.fields.remove(name) } }))
                                    .labelsHidden().toggleStyle(.checkbox)
                            }
                            Text(verbatim: name).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle).frame(maxWidth: 180, alignment: .leading)
                                .help(name)
                            ValueDiffView(before: text(b, missing: e.op == .insert), after: text(a, missing: e.op == .delete), inline: true,
                                          missing: e.op == .update ? L("(no field)") : "", font: .system(size: 11, design: .monospaced), lines: 6)
                                .opacity(done[name] == nil ? 1 : 0.55)
                            if !done.isEmpty {
                                if let d = done[name] { restoredBadge(d, partial: false) } else { Text(verbatim: "") }
                            }
                        }
                    }
                }
                .padding(12)
                .textSelection(.enabled)
            }
        }
    }

    /// The statement that was run, selectable; it takes the room of the fields when nothing else was kept.
    private func statementView(_ text: String, mcp: Bool, alone: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(mcp ? L("Statement run by an MCP client") : L("Statement run from a query tab"))
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
            ScrollView {
                Text(verbatim: text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 40, maxHeight: alone ? .infinity : 110)
        }
        .padding(12)
        .frame(maxHeight: alone ? .infinity : nil, alignment: .top)
    }

    /// "Restored" on a field or row a later change put back (partial: only some of the row's fields).
    private func restoredBadge(_ date: Date?, partial: Bool) -> some View {
        Label(partial ? L("Partly restored") : L("Restored"), systemImage: "arrow.uturn.backward")
            .font(.caption).foregroundStyle(.secondary).labelStyle(.titleAndIcon).lineLimit(1).fixedSize()
            .help(date.map { String(format: L("Restored on %@"), dateText($0)) } ?? "")
    }

    /// A value as the diff compares it: nil when the side has none (an insert's before, a delete's after, a field
    /// that was not there).
    private func text(_ v: ChangeValue?, missing: Bool) -> String? {
        guard !missing, let v else { return nil }
        return v.isDefault == true ? "DEFAULT" : v.value ?? "NULL"
    }

    private func actions(_ e: ChangeEntry) -> some View {
        let block = model.blocker(e)
        let none = model.nothingTicked(e), all = model.allTicked(e)
        let restoreTitle: String = {
            switch e.op {
            case .update, .statement: return L("Restore Selected Fields")
            case .delete: return L("Recover Selected Rows")
            case .insert: return L("Delete Selected Rows")
            }
        }()
        return VStack(alignment: .leading, spacing: 8) {
            if let block { Text(verbatim: block).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            HStack(spacing: 2) {
                if e.rows.isEmpty, let text = e.statement {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(text, forType: .string)
                    } label: { Image(systemName: "doc.on.doc") }
                        .iconControl(L("Copy Statement"))
                } else {
                    Button { model.toggleAll(e) } label: {
                        Image(systemName: all ? "checkmark.square" : none ? "square" : "minus.square")
                    }
                    .iconControl(all ? L("Deselect All") : L("Select All"),
                                 help: all ? L("Untick every row and field") : L("Tick every row and field"))
                    if !none {
                        Button { model.restore(e) } label: { Image(systemName: "arrow.uturn.backward") }
                            .iconControl(restoreTitle)
                            .disabled(block != nil || model.busy)
                        Button { model.copy(e) } label: { Image(systemName: "doc.on.doc") }
                            .iconControl(L("Copy Revert Statement"),
                                         help: L("Copies the statements that put the selected rows back, to run them yourself"))
                    }
                }
                Spacer()
                if model.busy { ProgressView().controlSize(.small) }
            }
            .font(.system(size: 13, weight: .regular))
            if !e.rows.isEmpty {
                Text("A restore goes to Review Changes: nothing runs until you apply it.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(12)
    }
}
