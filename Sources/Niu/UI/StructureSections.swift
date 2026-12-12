import SwiftUI
import AppKit

// The Structure tab of a table: columns, then one of Indexes, Triggers, Auto-increment and Definition. Every change
// is staged (Review Changes shows the exact SQL) and nothing runs until Apply.

enum StructureSection: String, CaseIterable, Identifiable {
    case indexes = "Indexes", triggers = "Triggers", autoIncrement = "Auto-increment", definition = "Definition"
    var id: String { rawValue }
}

struct StructureView: View {
    let model: TableTabModel
    @State private var section: StructureSection = StructureView.screenshotSection ?? .indexes
    @State private var selectedColumn: String?
    @State private var enumSheet: String?
    /// Screenshot mode: the section shown first.
    static var screenshotSection: StructureSection?
    /// Screenshots: "trigger" opens the editor of the first trigger, "sequence" the first sequence's, once loaded.
    static var screenshotSheet: String?

    private var kind: DBKind { model.session.config.kind }

    var body: some View {
        VStack(spacing: 0) {
            DataGrid(data: columnsGrid, showRowNumbers: true, callbacks: GridCallbacks(
                onSelect: { rows in selectedColumn = rows.first.flatMap { $0 < model.columns.count ? model.columns[$0].name : nil } },
                rowMenu: { rows, _ in columnMenu(rows.first) }))
                .widths("structure|columns")
                .frame(minHeight: 140)
            Divider()
            HStack(spacing: 8) {
                SegmentedPicker(selection: $section, options: sections.map { ($0, L($0.rawValue)) })
                Spacer()
                if let c = enumColumn {
                    Button { enumSheet = c.name } label: { Label("Edit ENUM Values…", systemImage: "list.bullet") }
                        .help("Change the value list of the selected ENUM column")
                }
                StagedNote(model: model)
            }
            .controlSize(.small)
            .padding(.horizontal, 14).padding(.vertical, 7)
            if let e = model.structureError { Divider(); ErrorBanner(text: e) { model.structureError = nil } }
            Divider()
            switch section {
            case .indexes: DataGrid(data: indexGrid, showRowNumbers: false).widths("structure|indexes").frame(minHeight: 120)
            case .triggers: TriggersSection(model: model).frame(minHeight: 180)
            case .autoIncrement: AutoIncrementSection(model: model).frame(minHeight: 180)
            case .definition:
                CodeEditor(text: .constant(model.ddl.isEmpty ? L("-- The database did not return a definition") : model.ddl), language: .sql, editable: false)
                    .frame(minHeight: 140)
            }
        }
        // "Manage values…" of a MySQL / MariaDB enum cell: this column's sheet.
        .onChange(of: model.structureEnumColumn, initial: true) { _, c in
            guard let c else { return }
            model.structureEnumColumn = nil
            selectedColumn = c
            enumSheet = c
        }
        .appSheet(item: Binding(get: { enumSheet.map { IdentifiedString(id: $0) } }, set: { enumSheet = $0?.id })) { c in
            MySQLEnumSheet(model: model, column: c.id) { enumSheet = nil }.environment(\.locale, Localization.locale)
        }
    }

    private var sections: [StructureSection] {
        StructureSection.allCases.filter { s in
            switch s {
            case .triggers: return [.postgres, .mysql, .mariadb, .sqlite, .sqlserver].contains(kind)
            case .autoIncrement: return !model.isView && [.postgres, .mysql, .mariadb, .sqlite].contains(kind)
            default: return true
            }
        }
    }

    /// The selected column, when it is a MySQL/MariaDB ENUM.
    private var enumColumn: ColumnDef? {
        guard kind == .mysql || kind == .mariadb, !model.isView, let n = selectedColumn,
              let c = model.columns.first(where: { $0.name == n }), EnumSQL.mysqlLabels(c.type) != nil else { return nil }
        return c
    }

    private func columnMenu(_ row: Int?) -> [GridMenuItem] {
        guard let row, row < model.columns.count else { return [] }
        let c = model.columns[row]
        var out = [GridMenuItem(title: L("Copy Name")) { copyToPasteboard(c.name) }]
        if (kind == .mysql || kind == .mariadb) && !model.isView && EnumSQL.mysqlLabels(c.type) != nil {
            out.append(GridMenuItem(title: L("Edit ENUM Values…")) { enumSheet = c.name })
        }
        return out
    }

    private var columnsGrid: GridData { Self.columnsGrid(model.columns) }
    private var indexGrid: GridData { Self.indexGrid(model.indexes) }

    /// The Columns section: metadata, so an empty Extra / Comment / Primary key is a blank cell; a NULL default reads NULL.
    static func columnsGrid(_ columns: [ColumnDef]) -> GridData {
        var g = GridData(columns: ["Column", "Type", "Nullable", "Default", "Primary key", "Extra", "Comment"].map { ColumnInfo(name: L($0)) },
                         rows: columns.map { c in [c.name, c.type, c.nullable ? L("YES") : L("NO"), c.defaultValue, c.isPrimaryKey ? "PRI" : "", c.extra, c.comment] })
        g.metadata = true
        g.version = contentVersion(g.rows)
        return g
    }

    /// The Indexes section: metadata too (an index with no method shows a blank cell).
    static func indexGrid(_ indexes: [IndexDef]) -> GridData {
        var g = GridData(columns: ["Name", "Columns", "Unique", "Primary", "Method"].map { ColumnInfo(name: L($0)) },
                         rows: indexes.map { i in [i.name, i.columns.joined(separator: ", "), i.unique ? L("YES") : L("NO"), i.primary ? L("YES") : L("NO"), i.method] })
        g.metadata = true
        g.version = contentVersion(g.rows)
        return g
    }

    /// Changes whenever any cell changes (types, defaults…, not only the names), so the grid reloads.
    static func contentVersion(_ rows: [[Cell]]) -> Int {
        var h = Hasher()
        h.combine(rows)
        return h.finalize()
    }
}

struct IdentifiedString: Identifiable { let id: String }

/// "3 structure changes staged · Review…" for the table on screen.
private struct StagedNote: View {
    let model: TableTabModel
    var body: some View {
        let n = model.workspace?.staged.items(subject: model.structureSubject).count ?? 0
        if n > 0 {
            Text(verbatim: n == 1 ? L("1 change staged") : String(format: L("%d changes staged"), n))
                .font(.callout).foregroundStyle(.orange)
            Button("Review…") { model.workspace?.reviewing = true }
        }
    }
}

extension TableTabModel {
    /// What the staged structure changes of this table belong to.
    var structureSubject: String { "structure:" + table.id }

    /// Stages one change of this table's structure and opens Review Changes.
    func stageStructure(_ key: String, label: String, icon: String, _ s: PreparedStatement?, review: Bool = true) {
        guard let s, let ws = workspace else { return }
        ws.staged.stage(key: structureSubject + ":" + key, subject: structureSubject, label: "\(table.name) · \(label)", icon: icon,
                        scope: .database, s)
        if review { ws.reviewing = true }
    }

    var pgVersion: Int { session.config.kind == .postgres ? cachedPGVersion : 0 }
}

// MARK: - Triggers

private struct TriggersSection: View {
    let model: TableTabModel
    @State private var selection: String?
    @State private var editing: TriggerEditTarget?

    private var kind: DBKind { model.session.config.kind }
    private var abilities: TriggerSQL.Abilities { TriggerSQL.abilities(kind) }
    private var selected: TriggerInfo? { model.triggers.first { $0.name == selection } }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if abilities.create && !model.isView || kind == .postgres || kind == .sqlite {
                    Button { editing = TriggerEditTarget(original: nil) } label: { Label("New Trigger…", systemImage: "plus") }
                        .disabled(!abilities.create)
                }
                Button { if let t = selected { editing = TriggerEditTarget(original: t) } } label: { Label("Edit…", systemImage: "pencil") }
                    .disabled(selected == nil || selected?.notEditable != nil || !abilities.create)
                    .help(selected?.notEditable ?? L("Change the trigger; its name too where the database allows it"))
                if abilities.enable, let t = selected, let on = t.enabled {
                    Button(on ? L("Disable") : L("Enable")) {
                        model.stageStructure("trigger:\(t.name):enabled", label: String(format: on ? L("disable trigger %@") : L("enable trigger %@"), t.name),
                                             icon: "bolt.slash",
                                             TriggerSQL.setEnabled(t.name, !on, table: model.table, kind: kind, dialect: model.dialect).map { PreparedStatement($0 + ";") })
                    }
                }
                Button(role: .destructive) {
                    if let t = selected {
                        model.stageStructure("trigger:\(t.name):drop", label: String(format: L("drop trigger %@"), t.name), icon: "trash",
                                             PreparedStatement(TriggerSQL.drop(t.name, table: model.table, kind: kind, dialect: model.dialect) + ";",
                                                               transactional: !(kind == .mysql || kind == .mariadb)))
                    }
                } label: { Label("Drop…", systemImage: "trash") }
                .disabled(selected == nil)
                .help("Adds DROP TRIGGER to Review Changes; nothing runs until Apply")
                Button { if let t = selected { model.workspace?.openQueryTab(t.definition) } } label: {
                    Label("Open in Query Tab", systemImage: "terminal")
                }
                .disabled(selected == nil)
                Spacer()
                if kind == .sqlserver {
                    Text("SQL Server: list, enable, disable and drop here; create and change triggers with SQL in a query tab.")
                        .font(.caption).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                }
            }
            .controlSize(.small)
            .padding(.horizontal, 14).padding(.vertical, 6)
            Divider()
            if model.triggers.isEmpty {
                Text("No triggers on this table.").font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                HSplitView {
                    Table(model.triggers, selection: $selection) {
                        TableColumn("Name") { t in Text(verbatim: t.name).help(t.name) }.width(min: 120, ideal: 220)
                        TableColumn("Timing") { t in Text(verbatim: t.timing) }.width(min: 60, ideal: 80)
                        TableColumn("Events") { t in Text(verbatim: t.eventsText).help(t.eventsText) }.width(min: 90, ideal: 170)
                        TableColumn("Level") { t in Text(verbatim: t.forEachRow ? L("Row") : L("Statement")) }.width(min: 50, ideal: 70)
                        TableColumn("Enabled") { t in
                            Text(verbatim: t.enabled.map { $0 ? L("YES") : L("NO") } ?? "—").foregroundStyle(t.enabled == false ? Color.orange : Color.primary)
                        }
                        .width(min: 50, ideal: 60)
                    }
                    .frame(minWidth: 380, idealWidth: 640)
                    CodeEditor(text: .constant(selected?.definition ?? ""), language: .sql, editable: false)
                        .frame(minWidth: 220)
                }
            }
        }
        .onAppear { if selection == nil { selection = model.triggers.first?.name } }
        .onChange(of: model.triggers.map(\.name), initial: true) { _, names in
            if selection == nil { selection = names.first }
            if StructureView.screenshotSheet == "trigger", let t = model.triggers.first(where: { !$0.whenClause.isEmpty }) ?? model.triggers.first {
                StructureView.screenshotSheet = nil
                selection = t.name
                editing = TriggerEditTarget(original: t)
            }
        }
        .appSheet(item: $editing) { target in
            TriggerEditorSheet(model: model, original: target.original) { editing = nil }.environment(\.locale, Localization.locale)
        }
    }
}

struct TriggerEditTarget: Identifiable {
    let id = UUID()
    let original: TriggerInfo?
}

/// New or changed trigger: timing, events, level, condition, and the function (PostgreSQL, existing or written here)
/// or the body (MySQL, MariaDB, SQLite).
struct TriggerEditorSheet: View {
    let model: TableTabModel
    let original: TriggerInfo?
    let onDone: () -> Void
    @State private var draft = TriggerDraft()
    @State private var newFunction = false
    @State private var function = TriggerFunctionDraft()
    @State private var loaded = false

    private var kind: DBKind { model.session.config.kind }
    private var a: TriggerSQL.Abilities { TriggerSQL.abilities(kind) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: original == nil ? L("New Trigger") : String(format: L("Edit Trigger %@"), original?.name ?? "")).font(.headline)
            Form {
                TextField("Name", text: $draft.name).textFieldStyle(.roundedBorder)
                SegmentedPicker(L("Timing"), selection: $draft.timing,
                                options: [("BEFORE", "BEFORE"), ("AFTER", "AFTER")] + (a.instead ? [("INSTEAD OF", "INSTEAD OF")] : []))
                LabeledContent("Events") {
                    HStack(spacing: 10) {
                        ForEach(TriggerDraft.eventOrder.filter { $0 != "TRUNCATE" || a.truncate }, id: \.self) { e in
                            Toggle(isOn: Binding(get: { draft.events.contains(e) }, set: { on in
                                if !a.multipleEvents { draft.events = on ? [e] : [] } else if on { draft.events.insert(e) } else { draft.events.remove(e) }
                            })) { Text(verbatim: e) }
                            .toggleStyle(.checkbox)
                        }
                    }
                }
                if a.updateOf && draft.events.contains("UPDATE") {
                    LabeledContent("Update of") {
                        Menu {
                            ForEach(model.columns) { c in
                                Toggle(isOn: Binding(get: { draft.updateColumns.contains(c.name) }, set: { on in
                                    if on { draft.updateColumns.append(c.name) } else { draft.updateColumns.removeAll { $0 == c.name } }
                                })) { Text(verbatim: c.name) }
                            }
                        } label: {
                            Text(verbatim: draft.updateColumns.isEmpty ? L("Any column") : draft.updateColumns.joined(separator: ", "))
                        }
                        .fixedSize()
                    }
                }
                if a.statementLevel {
                    SegmentedPicker(L("For each"), selection: $draft.forEachRow, options: [(true, L("Row")), (false, L("Statement"))])
                } else {
                    LabeledContent("For each") { Text("Row").foregroundStyle(.secondary) }
                }
                if a.when {
                    TextField("When", text: $draft.whenClause, prompt: Text(verbatim: kind == .postgres ? "OLD.status IS DISTINCT FROM NEW.status" : "NEW.qty > 0"))
                        .textFieldStyle(.roundedBorder).font(Theme.tableMono)
                }
                if kind == .postgres {
                    LabeledContent("Function") {
                        VStack(alignment: .leading, spacing: 6) {
                            SegmentedPicker(selection: $newFunction, options: [(false, L("Existing")), (true, L("Write a new one"))])
                            if newFunction {
                                HStack {
                                    TextField("", text: $function.schema, prompt: Text(verbatim: "public")).frame(width: 110)
                                    Text(verbatim: ".")
                                    TextField("", text: $function.name, prompt: Text("function name"))
                                }
                                .textFieldStyle(.roundedBorder)
                            } else {
                                HStack {
                                    TextField("", text: $draft.function, prompt: Text(verbatim: "public.my_trigger_fn")).textFieldStyle(.roundedBorder).font(Theme.tableMono)
                                    Menu {
                                        ForEach(model.triggerFunctions, id: \.self) { f in Button(f) { draft.function = f } }
                                    } label: { Image(systemName: "chevron.down") }
                                    .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize().disabled(model.triggerFunctions.isEmpty)
                                    .iconControl(L("Trigger functions of this database"))
                                }
                                TextField("", text: $draft.functionArgs, prompt: Text("arguments (optional)")).textFieldStyle(.roundedBorder).font(Theme.tableMono)
                            }
                        }
                    }
                }
            }
            .formStyle(.columns)
            if kind == .postgres && newFunction {
                Text("Function body (PL/pgSQL)").font(.callout.weight(.medium))
                CodeEditor(text: $function.body, language: .sql).frame(minHeight: 140)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(0.15)))
            } else if kind != .postgres {
                Text(kind == .sqlite ? "Body (the statements between BEGIN and END)" : "Body (one statement, or BEGIN … END)").font(.callout.weight(.medium))
                CodeEditor(text: $draft.body, language: .sql).frame(minHeight: 140)
                    .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(0.15)))
            }
            Text(verbatim: note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let p = problem { Text(verbatim: p).font(.caption).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { onDone() }.keyboardShortcut(.cancelAction)
                Button(original == nil ? L("Add") : L("Stage Change")) { stage() }
                    .primaryAction().disabled(problem != nil || statement == nil)
            }
        }
        .padding(20)
        .frame(width: 600)
        .onAppear {
            guard !loaded else { return }
            loaded = true
            if let o = original { draft = o.draft } else {
                draft.name = model.table.name + "_trg"
                if kind == .postgres { draft.function = model.triggerFunctions.first ?? ""; newFunction = model.triggerFunctions.isEmpty }
                if kind == .sqlite { draft.body = "BEGIN\n  -- NEW is the row being written\nEND" }
                if kind == .mysql || kind == .mariadb { draft.body = "BEGIN\n  -- NEW is the row being written\nEND" }
            }
            function.schema = model.table.schema ?? "public"
            function.name = model.table.name + "_trg_fn"
        }
    }

    private var note: String {
        switch kind {
        case .postgres:
            return original == nil ? L("Nothing runs yet: the statements go to Review Changes.")
                : (model.pgVersion >= 140000 ? L("Saved with CREATE OR REPLACE TRIGGER; a new name is set with ALTER TRIGGER … RENAME TO.")
                                             : L("Saved by dropping and creating the trigger again, in the same transaction."))
        case .mariadb: return L("MariaDB commits trigger statements at once. A change is saved with CREATE OR REPLACE TRIGGER; a new name drops the old trigger. The DEFINER becomes the connected user.")
        case .mysql: return L("MySQL commits trigger statements at once and has no CREATE OR REPLACE TRIGGER: a change drops the trigger and creates it again. If the new one fails, the old one is already gone (its definition is in the review list's statement). The DEFINER becomes the connected user.")
        default: return L("Saved by dropping and creating the trigger again, in the same transaction.")
        }
    }

    private var effective: TriggerDraft {
        var d = draft
        if kind == .postgres && newFunction {
            let s = function.schema.trimmingCharacters(in: .whitespaces), n = function.name.trimmingCharacters(in: .whitespaces)
            d.function = (s.isEmpty ? "" : model.dialect.quoteIdent(s) + ".") + model.dialect.quoteIdent(n)
            d.functionArgs = ""
        }
        return d
    }

    private var problem: String? {
        if kind == .postgres && newFunction && function.name.trimmingCharacters(in: .whitespaces).isEmpty { return L("The new function needs a name.") }
        return TriggerSQL.problem(effective, kind: kind)
    }

    private var statement: PreparedStatement? {
        TriggerSQL.save(original: original, draft: effective, table: model.table, kind: kind, dialect: model.dialect,
                        pgVersion: model.pgVersion, newFunction: kind == .postgres && newFunction ? function : nil)
    }

    private func stage() {
        guard problem == nil, let s = statement else { return }
        let name = effective.name.trimmingCharacters(in: .whitespaces)
        let key = original.map { "trigger:\($0.name):save" } ?? "trigger:new:\(name)"
        let label = original == nil ? String(format: L("create trigger %@"), name) : String(format: L("change trigger %@"), original?.name ?? name)
        onDone()
        model.stageStructure(key, label: label, icon: "bolt", s)
    }
}

// MARK: - Auto-increment, sequences, identity

private struct AutoIncrementSection: View {
    let model: TableTabModel
    @State private var nextText = ""
    @State private var editing: SequenceEditTarget?

    private var kind: DBKind { model.session.config.kind }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                if let st = model.autoIncrement {
                    switch kind {
                    case .mysql, .mariadb: mysql(st)
                    case .sqlite: sqlite(st)
                    case .postgres: postgres(st)
                    default: EmptyView()
                    }
                } else {
                    Text("Reading…").foregroundStyle(.secondary)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onAppear { nextText = model.autoIncrement?.next.map(String.init) ?? "" }
        .onChange(of: model.autoIncrement, initial: true) { _, s in
            nextText = s?.next.map(String.init) ?? ""
            if StructureView.screenshotSheet == "sequence", let c = s?.pgColumns.first(where: { $0.sequence != nil }), let seq = c.sequence {
                StructureView.screenshotSheet = nil
                editing = SequenceEditTarget(sequence: seq, column: c.name, identity: c.identity)
            }
        }
        .appSheet(item: $editing) { t in
            SequenceEditorSheet(target: t, maxValue: t.column.flatMap { model.autoIncrement?.maxByColumn[$0] }) { result in
                editing = nil
                if let result { stagePG(t, result) }
            }
            .environment(\.locale, Localization.locale)
        }
    }

    // MySQL, MariaDB

    @ViewBuilder private func mysql(_ st: AutoIncrementState) -> some View {
        let ints = model.columns.filter { isInteger($0.type) }
        LabeledContent("AUTO_INCREMENT column") {
            Text(verbatim: st.mysqlColumn ?? L("None")).font(Theme.tableMono)
        }
        if let col = st.mysqlColumn {
            nextValueRow(current: st.next, max: st.maxByColumn[col]) { n in
                model.stageStructure("autoinc:next", label: String(format: L("next AUTO_INCREMENT %@"), String(n)), icon: "number",
                                     PreparedStatement(AutoIncrementSQL.mysqlSetNext(table: model.table, n, dialect: model.dialect), transactional: false))
            }
            Button(String(format: L("Remove AUTO_INCREMENT from %@"), col)) { toggleMySQL(col, on: false, st) }
        } else {
            HStack {
                Menu("Add AUTO_INCREMENT to…") {
                    ForEach(ints) { c in Button(c.name) { toggleMySQL(c.name, on: true, st) } }
                }
                .fixedSize().disabled(ints.isEmpty)
            }
        }
        Text("The column keeps its type, NOT NULL and comment; MySQL and MariaDB want it to be a key, and say so if it is not. These statements commit at once.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func toggleMySQL(_ col: String, on: Bool, _ st: AutoIncrementState) {
        guard let line = AutoIncrementSQL.mysqlColumnLine(fromCreate: st.createSQL, column: col) else {
            model.structureError = String(format: L("The definition of %@ was not found in SHOW CREATE TABLE."), col); return
        }
        let sql = AutoIncrementSQL.mysqlModify(table: model.table, line: AutoIncrementSQL.mysqlColumnLine(line, autoIncrement: on), dialect: model.dialect)
        model.stageStructure("autoinc:column:\(col)", label: String(format: on ? L("AUTO_INCREMENT on %@") : L("no AUTO_INCREMENT on %@"), col),
                             icon: "number", PreparedStatement(sql, transactional: false))
    }

    // SQLite

    @ViewBuilder private func sqlite(_ st: AutoIncrementState) -> some View {
        LabeledContent("AUTOINCREMENT") {
            Text(verbatim: st.sqliteAutoincrement ? L("Yes") + (st.sqliteKey.map { " (\($0))" } ?? "") : L("No")).font(Theme.tableMono)
        }
        if st.sqliteAutoincrement {
            nextValueRow(current: st.next, max: st.sqliteKey.flatMap { st.maxByColumn[$0] }) { n in
                model.stageStructure("autoinc:next", label: String(format: L("next AUTOINCREMENT value %@"), String(n)), icon: "number",
                                     PreparedStatement(AutoIncrementSQL.sqliteSetNext(table: model.table.name, n, rowExists: st.sqliteRowExists, dialect: model.dialect)))
            }
            Text("Kept in sqlite_sequence. SQLite takes the larger of that value and the largest rowid, plus one.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        Text("SQLite cannot add or remove the AUTOINCREMENT keyword without building the table again; Niu does not rebuild tables.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    // Shared: the next-value field with its warning.

    @ViewBuilder private func nextValueRow(current: Int64?, max: Int64?, stage: @escaping (Int64) -> Void) -> some View {
        let n = Int64(nextText.trimmingCharacters(in: .whitespaces))
        LabeledContent("Next value") {
            HStack {
                TextField("", text: $nextText).textFieldStyle(.roundedBorder).frame(width: 140).font(Theme.tableMono)
                    .onSubmit { if let n, n != current, n > 0 { stage(n) } }
                Button("Stage") { if let n { stage(n) } }.disabled(n == nil || n == current || (n ?? 0) < 1)
                if let m = max { Text(verbatim: String(format: L("largest now: %@"), String(m))).font(.caption).foregroundStyle(.secondary) }
            }
        }
        if let n, let w = AutoIncrementSQL.lowWarning(next: n, max: max) {
            Label(w, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        }
    }

    // PostgreSQL

    @ViewBuilder private func postgres(_ st: AutoIncrementState) -> some View {
        if st.pgColumns.isEmpty {
            Text("No integer columns.").foregroundStyle(.secondary)
        }
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 8) {
            GridRow {
                Text("Column").fontWeight(.medium)
                Text("Kind").fontWeight(.medium)
                Text("Sequence").fontWeight(.medium)
                Text("Next value").fontWeight(.medium)
                Text("Increment").fontWeight(.medium)
                Text(verbatim: "")
            }
            .font(.callout).foregroundStyle(.secondary)
            ForEach(st.pgColumns) { c in
                GridRow {
                    Text(verbatim: c.name).font(Theme.tableMono)
                    Text(verbatim: kindText(c))
                    Text(verbatim: c.sequence.map { $0.schema + "." + $0.name } ?? "—").font(Theme.tableMono).lineLimit(1).truncationMode(.middle)
                    Text(verbatim: c.sequence.map { String($0.options.next) } ?? "—").font(Theme.tableMono)
                    Text(verbatim: c.sequence.map { String($0.options.increment) } ?? "—").font(Theme.tableMono)
                    HStack(spacing: 6) {
                        if let s = c.sequence {
                            Button("Edit…") { editing = SequenceEditTarget(sequence: s, column: c.name, identity: c.identity) }
                            if c.identity != nil {
                                Button("Drop Identity") {
                                    model.stageStructure("identity:\(c.name)", label: String(format: L("drop identity of %@"), c.name), icon: "number",
                                                         PreparedStatement(IdentitySQL.drop(table: model.table, column: c.name, dialect: model.dialect)))
                                }
                            }
                        } else if c.defaultValue == nil {
                            Button("Add Identity…") {
                                editing = SequenceEditTarget(sequence: nil, column: c.name, identity: .byDefault, nullable: c.nullable,
                                                             suggestedNext: (st.maxByColumn[c.name] ?? 0) + 1, needsMax: true)
                            }
                        } else {
                            Text("has a default").font(.caption).foregroundStyle(.secondary)
                                .help("Drop the column's default before making it an identity column")
                        }
                    }
                    .controlSize(.small)
                }
            }
        }
        Text("Identity columns are changed through the column (ALTER TABLE … ALTER COLUMN); serial columns through their sequence (ALTER SEQUENCE). A new next value is set with RESTART WITH, which a failed save rolls back.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }

    private func kindText(_ c: PGSequenceColumn) -> String {
        switch c.identity {
        case .always?: return L("identity (ALWAYS)")
        case .byDefault?: return L("identity (BY DEFAULT)")
        case nil: return c.sequence != nil ? L("serial") : "—"
        }
    }

    private func stagePG(_ t: SequenceEditTarget, _ r: SequenceEditResult) {
        let dl = model.dialect
        if let col = t.column, t.sequence == nil {
            model.stageStructure("identity:\(col)", label: String(format: L("add identity to %@"), col), icon: "number",
                                 PreparedStatement(IdentitySQL.add(table: model.table, column: col, kind: r.identity ?? .byDefault, start: r.options.next,
                                                                   nullable: t.nullable, dialect: dl)))
            return
        }
        guard let s = t.sequence else { return }
        if let col = t.column, let from = t.identity {
            model.stageStructure("identity:\(col)", label: String(format: L("identity of %@"), col), icon: "number",
                                 IdentitySQL.alter(table: model.table, column: col, kindFrom: from, kindTo: r.identity ?? from, from: s.options, to: r.options, dialect: dl)
                                    .map { PreparedStatement($0) })
        } else {
            model.stageStructure("sequence:\(s.name)", label: String(format: L("sequence %@"), s.name), icon: "number",
                                 SequenceSQL.alter(schema: s.schema, name: s.name, from: s.options, to: r.options, dialect: dl).map { PreparedStatement($0) })
        }
    }

    private func isInteger(_ t: String) -> Bool {
        let l = t.lowercased()
        return ["int", "integer", "bigint", "smallint", "mediumint", "tinyint"].contains { l.hasPrefix($0) }
    }
}

// MARK: - Sequence editor (identity, serial, standalone)

struct SequenceEditTarget: Identifiable {
    let id = UUID()
    /// nil: a new sequence, or a new identity on `column`.
    var sequence: SequenceInfo?
    var column: String?
    var identity: IdentitySQL.Kind?
    var nullable = false
    var suggestedNext: Int64 = 1
    var needsMax = false
    /// The Sequences tab: a new standalone sequence (name and type asked).
    var standalone = false
}

struct SequenceEditResult {
    var name: String
    var options: SequenceOptions
    var identity: IdentitySQL.Kind?
}

struct SequenceEditorSheet: View {
    let target: SequenceEditTarget
    var maxValue: Int64?
    let onDone: (SequenceEditResult?) -> Void
    @State private var name = ""
    @State private var type = "bigint"
    @State private var identity: IdentitySQL.Kind = .byDefault
    @State private var increment = "1"
    @State private var minV = "1"
    @State private var maxV = ""
    @State private var next = "1"
    @State private var cache = "1"
    @State private var cycle = false
    @State private var loaded = false

    private var isNewIdentity: Bool { target.sequence == nil && target.column != nil }
    private var isNew: Bool { target.sequence == nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title).font(.headline)
            Form {
                if target.standalone || (target.sequence != nil && target.column == nil) {
                    TextField("Name", text: $name).textFieldStyle(.roundedBorder)
                }
                if target.standalone {
                    SegmentedPicker(L("Type"), selection: $type, options: ["smallint", "integer", "bigint"].map { ($0, $0) })
                }
                if target.identity != nil || isNewIdentity {
                    SegmentedPicker(L("Generated"), selection: $identity,
                                    options: [(IdentitySQL.Kind.byDefault, "BY DEFAULT"), (IdentitySQL.Kind.always, "ALWAYS")])
                }
                LabeledContent(isNew ? L("Start with") : L("Next value")) { TextField("", text: $next).textFieldStyle(.roundedBorder).font(Theme.tableMono) }
                if !isNewIdentity {
                    LabeledContent("Increment") { TextField("", text: $increment).textFieldStyle(.roundedBorder).font(Theme.tableMono) }
                    LabeledContent("Minimum") { TextField("", text: $minV).textFieldStyle(.roundedBorder).font(Theme.tableMono) }
                    LabeledContent("Maximum") { TextField("", text: $maxV).textFieldStyle(.roundedBorder).font(Theme.tableMono) }
                    LabeledContent("Cache") { TextField("", text: $cache).textFieldStyle(.roundedBorder).font(Theme.tableMono) }
                    Toggle("Cycle (start again after the maximum)", isOn: $cycle).toggleStyle(.checkbox)
                }
            }
            .formStyle(.columns)
            if let n = Int64(next), let w = AutoIncrementSQL.lowWarning(next: n, max: maxValue) {
                Label(w, systemImage: "exclamationmark.triangle").font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            if isNewIdentity && target.nullable {
                Text("The column is made NOT NULL first: an identity column holds no nulls.").font(.caption).foregroundStyle(.secondary)
            }
            if let p = problem { Text(verbatim: p).font(.caption).foregroundStyle(.red) }
            Text("Nothing runs yet: the statement goes to Review Changes.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { onDone(nil) }.keyboardShortcut(.cancelAction)
                Button(isNew ? L("Add") : L("Stage Change")) { if let r = result, problem == nil { onDone(r) } }
                    .primaryAction().disabled(result == nil || problem != nil)
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear(perform: load)
    }

    private var title: String {
        if target.standalone { return L("New Sequence") }
        if isNewIdentity { return String(format: L("Add Identity to %@"), target.column ?? "") }
        if let c = target.column { return String(format: L("Sequence of %@"), c) }
        return String(format: L("Sequence %@"), target.sequence?.name ?? "")
    }

    private func load() {
        guard !loaded else { return }
        loaded = true
        identity = target.identity ?? .byDefault
        let o = target.sequence?.options ?? SequenceOptions(dataType: "bigint", maxValue: Int64.max, next: target.suggestedNext)
        name = target.sequence?.name ?? ""
        type = o.dataType
        increment = String(o.increment); minV = String(o.minValue); maxV = String(o.maxValue)
        next = String(o.next); cache = String(o.cache); cycle = o.cycle
    }

    private var options: SequenceOptions? {
        guard let inc = Int64(increment), let mn = Int64(minV), let nx = Int64(next), let ca = Int64(cache) else { return nil }
        let mx = maxV.trimmingCharacters(in: .whitespaces).isEmpty ? SequenceSQL.typeMax(type) : Int64(maxV)
        guard let mx else { return nil }
        var o = target.sequence?.options ?? SequenceOptions()
        o.dataType = target.standalone ? type : o.dataType
        o.increment = inc; o.minValue = mn; o.maxValue = mx; o.next = nx; o.cache = ca; o.cycle = cycle
        // A new sequence or identity starts at the next value (CREATE … START WITH, ADD … IDENTITY (START WITH)).
        if target.sequence == nil { o.start = nx }
        return o
    }

    private var result: SequenceEditResult? {
        guard let o = options else { return nil }
        return SequenceEditResult(name: name.trimmingCharacters(in: .whitespaces), options: o,
                                  identity: (target.identity != nil || isNewIdentity) ? identity : nil)
    }

    private var problem: String? {
        guard let o = options else { return L("Every number must be a whole number.") }
        if (target.standalone || (target.sequence != nil && target.column == nil)) && name.trimmingCharacters(in: .whitespaces).isEmpty {
            return L("The sequence needs a name.")
        }
        if isNewIdentity { return o.next < 1 ? L("The start must be 1 or more.") : nil }
        return SequenceSQL.problem(o)
    }
}

// MARK: - MySQL / MariaDB ENUM values

private struct MySQLEnumSheet: View {
    let model: TableTabModel
    let column: String
    let onDone: () -> Void
    @State private var labels: [String] = []
    @State private var original: [String] = []
    @State private var newLabel = ""
    /// The selected value, by its label (the labels of an ENUM are distinct): it stays on that value when the list is
    /// reordered, by dragging or with the arrows.
    @State private var selection: String?
    @State private var usage: [String: Int] = [:]

    private var selectedIndex: Int? { selection.flatMap { labels.firstIndex(of: $0) } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: String(format: L("ENUM Values of %@"), column)).font(.headline)
            List(selection: $selection) {
                // Identified by the label, not the position: a row dragged elsewhere keeps its identity and selection.
                ForEach(labels, id: \.self) { l in
                    HStack {
                        Text(verbatim: l).font(Theme.tableMono)
                        Spacer()
                        if !original.contains(l) { Text("new").font(.caption).foregroundStyle(.green) }
                    }
                    .tag(l)
                }
                .onMove { from, to in labels.move(fromOffsets: from, toOffset: to) }
            }
            .frame(minHeight: 160)
            HStack {
                TextField("", text: $newLabel, prompt: Text("New value")).textFieldStyle(.roundedBorder).onSubmit(add)
                Button("Add", action: add).disabled(newLabel.isEmpty || labels.contains(newLabel))
                Button { if let s = selection { labels.removeAll { $0 == s }; selection = nil } } label: { Image(systemName: "minus") }
                    .disabled(selectedIndex == nil).iconControl(L("Remove the selected value"))
                Button { move(-1) } label: { Image(systemName: "arrow.up") }.disabled((selectedIndex ?? 0) == 0).iconControl(L("Move up"))
                Button { move(1) } label: { Image(systemName: "arrow.down") }
                    .disabled(selectedIndex.map { $0 == labels.count - 1 } ?? true).iconControl(L("Move down"))
            }
            let removed = original.filter { !labels.contains($0) }
            let used = removed.filter { (usage[$0] ?? 0) > 0 }
            if !used.isEmpty {
                Label(String(format: L("Rows use the values taken out (%@): in strict mode the server refuses the change; otherwise those cells become empty."),
                             used.map { "\($0): \(usage[$0] ?? 0)" }.joined(separator: ", ")), systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            Text("The column is changed with ALTER TABLE … MODIFY COLUMN, the rest of its definition as it is. Reordering changes how the values sort. MySQL and MariaDB commit it at once.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { onDone() }.keyboardShortcut(.cancelAction)
                Button("Stage Change") { stage() }.primaryAction().disabled(labels == original || labels.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 460)
        .onAppear(perform: load)
    }

    private func add() {
        guard !newLabel.isEmpty, !labels.contains(newLabel) else { return }
        labels.append(newLabel); newLabel = ""
    }

    /// The labels in their order, each once.
    static func distinct(_ labels: [String]) -> [String] {
        var seen = Set<String>()
        return labels.filter { seen.insert($0).inserted }
    }

    /// Moves the selected value up (-1) or down (+1); the selection follows it (it is the label).
    private func move(_ d: Int) {
        guard let i = selectedIndex, labels.indices.contains(i + d) else { return }
        labels.swapAt(i, i + d)
    }

    private func load() {
        let c = model.columns.first { $0.name == column }
        original = c.flatMap { EnumSQL.mysqlLabels($0.type) } ?? []
        // Distinct, as the list identifies rows by label (MySQL refuses or warns about a repeated ENUM value).
        labels = Self.distinct(original)
        let d = model.driver, t = model.table, col = column, dl = model.dialect
        Task {
            let rs = try? await model.session.perform { try d.query("SELECT \(dl.quoteIdent(col)), COUNT(*) FROM \(dl.qualified(t)) GROUP BY \(dl.quoteIdent(col))") }
            var u: [String: Int] = [:]
            for r in rs?.rows ?? [] { if let v = r[0] ?? nil { u[v] = Int(r[1] ?? "") ?? 0 } }
            usage = u
        }
    }

    private func stage() {
        guard let create = model.autoIncrement?.createSQL.isEmpty == false ? model.autoIncrement?.createSQL : model.ddl,
              let line = AutoIncrementSQL.mysqlColumnLine(fromCreate: create, column: column),
              let newLine = EnumSQL.mysqlColumnLine(line, labels: labels) else {
            model.structureError = String(format: L("The definition of %@ was not found in SHOW CREATE TABLE."), column); onDone(); return
        }
        onDone()
        model.stageStructure("enum:\(column)", label: String(format: L("ENUM values of %@"), column), icon: "list.bullet",
                             PreparedStatement(AutoIncrementSQL.mysqlModify(table: model.table, line: newLine, dialect: model.dialect), transactional: false))
    }
}
