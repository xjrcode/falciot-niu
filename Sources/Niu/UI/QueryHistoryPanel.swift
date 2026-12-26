import SwiftUI
import AppKit

enum QuerySidePane: String { case history, saved }

/// What the Save Query sheet saves.
struct SavedQueryDraft: Identifiable {
    let id = UUID()
    var sql: String
    var connectionID: String
    var connectionName: String
}

/// The pane at the right of a query tab: the SQL run before (newest first, passwords masked) or the saved queries.
struct QuerySidePaneView: View {
    @Bindable var model: QueryTabModel

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                SegmentedPicker(selection: Binding(get: { model.sidePane ?? .history }, set: { model.sidePane = $0 }),
                                options: [(QuerySidePane.history, L("History")), (QuerySidePane.saved, L("Saved"))])
                Button { model.sidePane = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).iconControl(L("Hide this pane"))
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            Divider()
            if model.sidePane == .saved { SavedQueriesList(model: model) } else { HistoryList(model: model) }
        }
        .background(Color(nsColor: .controlBackgroundColor))
    }
}

// MARK: - History

private struct HistoryList: View {
    let model: QueryTabModel
    @State private var search = ""
    /// "" = this connection, "*" = all, otherwise a connection's key.
    @State private var scope = ""
    @State private var confirmClear: ClearScope?
    @State private var selection: HistoryEntry.ID?
    private var store: QueryHistoryStore { QueryHistoryStore.shared }

    enum ClearScope: Identifiable { case all, connection; var id: Int { self == .all ? 0 : 1 } }

    private var myID: String { model.session.config.id.uuidString }

    private var entries: [HistoryEntry] {
        switch scope {
        case "*": return store.list(search: search)
        case "": return store.list(search: search, connectionID: myID)
        default:
            if scope.hasPrefix("name:") { return store.list(search: search, connection: String(scope.dropFirst(5))) }
            return store.list(search: search, connectionID: scope)
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                TextField("", text: $search, prompt: Text("Search the history")).textFieldStyle(.roundedBorder)
                HStack {
                    Picker("", selection: $scope) {
                        Text("This connection").tag("")
                        Text("All connections").tag("*")
                        let others = store.connections.filter { $0.id != myID }
                        if !others.isEmpty { Divider() }
                        ForEach(others, id: \.name) { c in Text(verbatim: c.name).tag(c.id ?? "name:" + c.name) }
                    }.valuePopUp()
                    .labelsHidden()
                    Menu {
                        Button("Clear This Connection's History…") { confirmClear = .connection }
                        Button("Clear All History…", role: .destructive) { confirmClear = .all }
                    } label: { Image(systemName: "trash") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .iconControl(L("Clear history"))
                }
            }
            .controlSize(.small)
            .padding(10)
            if !store.enabled {
                Label("History is off (Settings › General): nothing new is kept.", systemImage: "pause.circle")
                    .font(.caption).foregroundStyle(.orange).padding(.horizontal, 10).padding(.bottom, 6)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let n = store.notice { ErrorBanner(text: n) { store.notice = nil } }
            Divider()
            let list = entries
            if list.isEmpty {
                Text(search.isEmpty ? "Statements you run from a query tab show here." : "Nothing matches.")
                    .font(.callout).foregroundStyle(.tertiary).multilineTextAlignment(.center).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selection) {
                    ForEach(list) { e in
                        HistoryRow(entry: e, showConnection: scope != "")
                            .tag(e.id)
                    }
                }
                // The list's own double-click (and Return): a tap gesture on the rows stopped answering once the
                // row was selected.
                .contextMenu(forSelectionType: HistoryEntry.ID.self) { ids in
                    if let e = list.first(where: { ids.contains($0.id) }) { actions(e) }
                } primaryAction: { ids in
                    if let e = list.first(where: { ids.contains($0.id) }) { model.editor.insertStatement(e.sql) }
                }
                .listStyle(.plain)
            }
            Divider()
            BottomBar {
                if let e = list.first(where: { $0.id == selection }) {
                    Button { model.editor.insertStatement(e.sql) } label: { Image(systemName: "text.insert") }.iconControl(L("Insert into the editor"))
                    Button { model.openInNewTab(e.sql) } label: { Image(systemName: "plus.square.on.square") }.iconControl(L("Open in a new query tab"))
                    Button { copyToPasteboard(e.sql) } label: { Image(systemName: "doc.on.doc") }.iconControl(L("Copy"))
                    Button { model.beginSave(e.sql) } label: { Image(systemName: "bookmark") }.iconControl(L("Save as a saved query…"))
                    Button { store.delete(e.id); selection = nil } label: { Image(systemName: "minus") }.iconControl(L("Delete this entry"))
                } else {
                    Text(verbatim: String(format: L("%d entries"), list.count)).foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
        .confirmationDialog(confirmClear == .all ? L("Clear the whole query history?") : String(format: L("Clear the query history of %@?"), model.session.config.name),
                            isPresented: Binding(get: { confirmClear != nil }, set: { if !$0 { confirmClear = nil } })) {
            Button("Clear History", role: .destructive) {
                if confirmClear == .all { store.clear() } else { store.clear(connectionID: myID) }
                confirmClear = nil
            }
        } message: {
            Text("The entries are deleted from the history file and cannot be brought back. Saved queries stay.")
        }
    }

    @ViewBuilder private func actions(_ e: HistoryEntry) -> some View {
        Button("Insert into Editor") { model.editor.insertStatement(e.sql) }
        Button("Open in New Query Tab") { model.openInNewTab(e.sql) }
        Button("Copy") { copyToPasteboard(e.sql) }
        Button("Save As…") { model.beginSave(e.sql) }
        Divider()
        Button("Delete Entry", role: .destructive) { store.delete(e.id) }
    }
}

private struct HistoryRow: View {
    let entry: HistoryEntry
    let showConnection: Bool
    private static let time: DateFormatter = { let f = DateFormatter(); f.locale = Localization.locale; f.dateStyle = .short; f.timeStyle = .medium; return f }()

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(verbatim: entry.sql).font(.system(size: 11.5, design: .monospaced)).lineLimit(3).truncationMode(.tail)
            HStack(spacing: 6) {
                if entry.error != nil {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption2)
                }
                Text(verbatim: meta).font(.caption2).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
            }
            if let err = entry.error {
                Text(verbatim: err).font(.caption2).foregroundStyle(.red).lineLimit(2)
            }
        }
        .padding(.vertical, 3)
        .help(entry.sql)
    }

    private var meta: String {
        var parts = [Self.time.string(from: entry.date)]
        if showConnection { parts.append(entry.connection) }
        if !entry.database.isEmpty { parts.append(entry.database) }
        parts.append(String(format: L("%d ms"), entry.millis))
        if entry.error == nil, let r = entry.rows { parts.append(r == 1 ? L("1 row") : String(format: L("%d rows"), r)) }
        if entry.runs > 1 { parts.append("×\(entry.runs)") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Saved queries

private struct SavedQueriesList: View {
    let model: QueryTabModel
    @State private var search = ""
    @State private var allConnections = false
    @State private var selection: SavedQuery.ID?
    @State private var editing: SavedQuery?
    @State private var deleting: SavedQuery?
    @State private var overwriting: SavedQuery?
    @State private var error: String?
    private var store: SavedQueryStore { SavedQueryStore.shared }
    private var myID: String { model.session.config.id.uuidString }

    private var list: [SavedQuery] {
        store.list(search: search).filter { allConnections || $0.connectionID == nil || $0.connectionID == myID }
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 6) {
                TextField("", text: $search, prompt: Text("Search saved queries")).textFieldStyle(.roundedBorder)
                HStack {
                    Toggle("Other connections' too", isOn: $allConnections).toggleStyle(.checkbox)
                    Spacer()
                    Button { model.beginSave() } label: { Image(systemName: "plus") }.iconControl(L("Save the editor's text as a new query…"))
                }
            }
            .controlSize(.small)
            .padding(10)
            if let n = store.notice { ErrorBanner(text: n) { store.notice = nil } }
            if let e = error { ErrorBanner(text: e) { error = nil } }
            Divider()
            let items = list
            if items.isEmpty {
                Text(search.isEmpty ? "No saved queries yet. Save Query… keeps the editor's text under a name." : "Nothing matches.")
                    .font(.callout).foregroundStyle(.tertiary).multilineTextAlignment(.center).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selection) {
                    ForEach(groups(items), id: \.0) { group, qs in
                        Section(group.isEmpty ? L("No group") : group) {
                            ForEach(qs) { q in
                                SavedRow(query: q, foreign: q.connectionID != nil && q.connectionID != myID, current: q.id == model.savedQueryID)
                                    .tag(q.id)
                            }
                        }
                    }
                }
                .contextMenu(forSelectionType: SavedQuery.ID.self) { ids in
                    if let q = items.first(where: { ids.contains($0.id) }) { actions(q) }
                } primaryAction: { ids in
                    if let q = items.first(where: { ids.contains($0.id) }) { open(q) }
                }
                .listStyle(.sidebar)
            }
            Divider()
            BottomBar {
                if let q = items.first(where: { $0.id == selection }) {
                    Button { open(q) } label: { Image(systemName: "plus.square.on.square") }.iconControl(L("Open in a new query tab"))
                    Button { model.editor.insertStatement(q.sql) } label: { Image(systemName: "text.insert") }.iconControl(L("Insert into the editor"))
                    Button { editing = q } label: { Image(systemName: "pencil") }.iconControl(L("Rename or edit…"))
                    Button { overwriting = q } label: { Image(systemName: "square.and.arrow.down.on.square") }.iconControl(L("Overwrite with the editor's text…"))
                    Button { deleting = q } label: { Image(systemName: "minus") }.iconControl(L("Delete…"))
                } else {
                    Text(verbatim: String(format: L("%d saved queries"), items.count)).foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
        .appSheet(item: $editing) { q in
            SavedQueryEditSheet(query: q, connectionID: myID, connectionName: model.session.config.name) { editing = nil }
                .environment(\.locale, Localization.locale)
        }
        .confirmationDialog(String(format: L("Delete the saved query “%@”?"), deleting?.name ?? ""),
                            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } })) {
            Button("Delete", role: .destructive) { if let q = deleting { store.delete(q.id); selection = nil }; deleting = nil }
        } message: { Text("It is removed from saved-queries.json and cannot be brought back.") }
        .confirmationDialog(String(format: L("Replace the text of “%@” with the editor's?"), overwriting?.name ?? ""),
                            isPresented: Binding(get: { overwriting != nil }, set: { if !$0 { overwriting = nil } })) {
            Button("Overwrite") {
                if let q = overwriting {
                    do { try store.setSQL(q.id, model.text); model.savedQueryID = q.id } catch { self.error = error.localizedDescription }
                }
                overwriting = nil
            }
        } message: { Text("The saved text is replaced by what the editor holds now.") }
    }

    private func groups(_ items: [SavedQuery]) -> [(String, [SavedQuery])] {
        var order: [String] = [], map: [String: [SavedQuery]] = [:]
        for q in items { if map[q.group] == nil { order.append(q.group) }; map[q.group, default: []].append(q) }
        return order.map { ($0, map[$0] ?? []) }
    }

    private func open(_ q: SavedQuery) {
        model.openInNewTab(q.sql)
    }

    @ViewBuilder private func actions(_ q: SavedQuery) -> some View {
        Button("Open in New Query Tab") { open(q) }
        Button("Insert into Editor") { model.editor.insertStatement(q.sql) }
        Button("Copy") { copyToPasteboard(q.sql) }
        Divider()
        Button("Rename or Edit…") { editing = q }
        Button("Duplicate") { do { try store.duplicate(q.id) } catch { self.error = error.localizedDescription } }
        Button("Overwrite with Editor Text…") { overwriting = q }
        Divider()
        Button("Delete…", role: .destructive) { deleting = q }
    }
}

private struct SavedRow: View {
    let query: SavedQuery
    let foreign: Bool
    let current: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Image(systemName: current ? "bookmark.fill" : "bookmark").font(.caption).foregroundStyle(Color.paletteIcon)
                Text(verbatim: query.name).font(.callout.weight(.medium)).lineLimit(1)
                if let c = query.connectionName {
                    Text(verbatim: c).font(.caption2).foregroundStyle(.secondary)
                        .padding(.horizontal, 5).padding(.vertical, 1)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                }
            }
            Text(verbatim: query.sql.replacingOccurrences(of: "\n", with: " ")).font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
        }
        .opacity(foreign ? 0.6 : 1)
        .help(foreign ? L("Saved for another connection") : query.sql)
    }
}

// MARK: - Sheets

/// Save Query…: a name, an optional group and connection; warns when the text looks like it holds a password.
struct SaveQuerySheet: View {
    let draft: SavedQueryDraft
    let onDone: (SavedQuery?) -> Void
    @State private var name = ""
    @State private var group = ""
    @State private var bind = false
    @State private var error: String?
    private var store: SavedQueryStore { SavedQueryStore.shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Save Query").font(.headline)
            Form {
                TextField("Name", text: $name).textFieldStyle(.roundedBorder)
                LabeledContent("Group") {
                    HStack(spacing: 4) {
                        TextField("", text: $group, prompt: Text("None")).textFieldStyle(.roundedBorder)
                        Menu {
                            ForEach(store.groups, id: \.self) { g in Button(g) { group = g } }
                        } label: { Image(systemName: "chevron.down") }
                        .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize().disabled(store.groups.isEmpty)
                        .iconControl(L("Groups in use"))
                    }
                }
                Toggle(String(format: L("Only for %@"), draft.connectionName), isOn: $bind).toggleStyle(.checkbox)
            }
            .formStyle(.columns)
            Text(verbatim: draft.sql).font(.system(size: 11, design: .monospaced)).lineLimit(6).truncationMode(.tail)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            if SQLHistoryMask.looksSecret(draft.sql) {
                Label("This text looks like it holds a password. Saved queries are kept as written, unmasked, in saved-queries.json.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if let error { Text(verbatim: error).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                Spacer()
                Button("Cancel") { onDone(nil) }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.primaryAction()
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
    }

    private func save() {
        do {
            let q = try store.add(name: name, group: group, sql: draft.sql, connectionID: bind ? draft.connectionID : nil,
                                  connectionName: bind ? draft.connectionName : nil)
            onDone(q)
        } catch { self.error = error.localizedDescription }
    }
}

/// Rename or Edit…: name, group, binding and the text.
struct SavedQueryEditSheet: View {
    let query: SavedQuery
    let connectionID: String
    let connectionName: String
    let onDone: () -> Void
    @State private var name = ""
    @State private var group = ""
    @State private var bind = false
    @State private var sql = ""
    @State private var error: String?
    private var store: SavedQueryStore { SavedQueryStore.shared }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Edit Saved Query").font(.headline)
            Form {
                TextField("Name", text: $name).textFieldStyle(.roundedBorder)
                TextField("Group", text: $group, prompt: Text("None")).textFieldStyle(.roundedBorder)
                Toggle(String(format: L("Only for %@"), query.connectionName ?? connectionName), isOn: $bind).toggleStyle(.checkbox)
            }
            .formStyle(.columns)
            CodeEditor(text: $sql, language: .sql).frame(minHeight: 160)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(0.15)))
            if SQLHistoryMask.looksSecret(sql) {
                Label("This text looks like it holds a password. Saved queries are kept as written, unmasked, in saved-queries.json.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if let error { Text(verbatim: error).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { onDone() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.primaryAction()
            }
        }
        .padding(20)
        .frame(width: 520)
        .onAppear {
            name = query.name; group = query.group; bind = query.connectionID != nil; sql = query.sql
        }
    }

    private func save() {
        do {
            let id = bind ? (query.connectionID ?? connectionID) : nil
            try store.update(query.id, name: name, group: group, connectionID: id, connectionName: bind ? (query.connectionName ?? connectionName) : nil)
            if sql != query.sql { try store.setSQL(query.id, sql) }
            onDone()
        } catch { self.error = error.localizedDescription }
    }
}
