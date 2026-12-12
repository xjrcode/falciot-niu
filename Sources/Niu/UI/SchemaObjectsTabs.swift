import SwiftUI
import AppKit

// PostgreSQL schema objects with a tab of their own: Sequences and Enum Types (sidebar rows of the schema on screen).
// Changes are staged; Review Changes shows the SQL.

// MARK: - Sequences

@Observable @MainActor
final class SequencesTabModel {
    let session: DBSession
    let driver: SQLDriver
    @ObservationIgnored weak var workspace: DatabaseSpace?
    var sequences: [SequenceInfo] = []
    var schema = "public"
    var error: String?
    var loading = false
    var selection: String?

    init(session: DBSession, driver: SQLDriver, workspace: DatabaseSpace?) {
        self.session = session
        self.driver = driver
        self.workspace = workspace
        reload()
    }

    func reload() {
        let d = driver
        let s = workspace?.currentSchema ?? "public"
        schema = s
        loading = true
        Task {
            defer { loading = false }
            do { sequences = try await session.perform(origin: .user) { try StructureCatalog.pgSequences(d, schema: s) }; error = nil }
            catch { self.error = error.localizedDescription }
        }
    }

    var selected: SequenceInfo? { sequences.first { $0.id == selection } }
    var subject: String { "pg.sequences:" + schema }

    func stage(_ key: String, label: String, _ sql: String?) {
        guard let sql, let ws = workspace else { return }
        ws.staged.stage(key: subject + ":" + key, subject: subject, label: label, icon: "number", scope: .database, PreparedStatement(sql))
        ws.reviewing = true
    }
}

struct SequencesTabView: View {
    @Bindable var model: SequencesTabModel
    @State private var editing: SequenceEditTarget?

    var body: some View {
        VStack(spacing: 0) {
            TabHeader(title: L("Sequences"), subtitle: String(format: L("Schema %@ · %d sequences"), model.schema, model.sequences.count)) {
                if model.loading { ProgressView().controlSize(.small) }
                Button { model.reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                Button { editing = SequenceEditTarget(sequence: nil, standalone: true) } label: { Label("New Sequence…", systemImage: "plus") }
                Button { if let s = model.selected { editing = SequenceEditTarget(sequence: s) } } label: { Label("Edit…", systemImage: "pencil") }
                    .disabled(model.selected == nil || model.selected?.identity == true)
                    .help(model.selected?.identity == true ? L("An identity column's sequence is changed from its table's Structure tab") : L("Change the sequence"))
                Button(role: .destructive) {
                    if let s = model.selected {
                        model.stage("\(s.name):drop", label: String(format: L("drop sequence %@"), s.name), SequenceSQL.drop(schema: s.schema, name: s.name, dialect: model.driver.dialect))
                    }
                } label: { Label("Drop…", systemImage: "trash") }
                .disabled(model.selected == nil)
                .help("Adds DROP SEQUENCE to Review Changes. A sequence a column still uses is refused by the server.")
            }
            if let e = model.error { ErrorBanner(text: e) { model.error = nil } }
            Divider()
            Table(model.sequences, selection: $model.selection) {
                TableColumn("Name") { s in Text(verbatim: s.name).font(Theme.tableMono).help(s.name) }.width(min: 140, ideal: 300)
                TableColumn("Type") { s in Text(verbatim: s.options.dataType) }.width(min: 60, ideal: 70)
                TableColumn("Next value") { s in Text(verbatim: String(s.options.next)).font(Theme.tableMono) }.width(min: 70, ideal: 90)
                TableColumn("Increment") { s in Text(verbatim: String(s.options.increment)).font(Theme.tableMono) }.width(min: 60, ideal: 70)
                TableColumn("Minimum") { s in Text(verbatim: String(s.options.minValue)).font(Theme.tableMono) }.width(min: 60, ideal: 80)
                TableColumn("Maximum") { s in Text(verbatim: String(s.options.maxValue)).font(Theme.tableMono) }.width(min: 80, ideal: 150)
                TableColumn("Cycle") { s in Text(verbatim: s.options.cycle ? L("YES") : L("NO")) }.width(min: 40, ideal: 50)
                TableColumn("Owned by") { s in
                    let owner = s.ownedBy.map { $0 + (s.identity ? " (" + L("identity") + ")" : "") }
                    Text(verbatim: owner ?? "—").foregroundStyle(s.ownedBy == nil ? .secondary : .primary).help(owner ?? "")
                }
                .width(min: 120, ideal: 260)
            }
            Divider()
            BottomBar {
                Text("A new next value is set with RESTART WITH, inside the save's transaction (setval would not be rolled back).")
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                Spacer()
            }
        }
        .appSheet(item: $editing) { t in
            SequenceEditorSheet(target: t) { r in
                editing = nil
                guard let r else { return }
                let dl = model.driver.dialect
                if let s = t.sequence {
                    model.stage("\(s.name):alter", label: String(format: L("sequence %@"), s.name),
                                SequenceSQL.alter(schema: s.schema, name: s.name, from: s.options, to: r.options, newName: r.name, dialect: dl))
                } else {
                    model.stage("new:\(r.name)", label: String(format: L("create sequence %@"), r.name),
                                SequenceSQL.create(schema: model.schema, name: r.name, r.options, dialect: dl) + ";")
                }
            }
            .environment(\.locale, Localization.locale)
        }
    }
}

// MARK: - Enum types

@Observable @MainActor
final class EnumTypesTabModel {
    let session: DBSession
    let driver: SQLDriver
    @ObservationIgnored weak var workspace: DatabaseSpace?
    var types: [EnumTypeInfo] = []
    var schema = "public"
    var error: String?
    var loading = false
    var selection: String?
    /// A type to select once the types are read ("Manage values…" of an enum cell): its name or schema.name. The
    /// list is then filtered to it.
    var wanted: String?
    /// Types whose name contains this (case ignored); empty: all.
    var filter = ""
    var shown: [EnumTypeInfo] {
        let q = filter.trimmingCharacters(in: .whitespaces)
        return q.isEmpty ? types : types.filter { $0.name.range(of: q, options: [.caseInsensitive, .diacriticInsensitive]) != nil }
    }

    init(session: DBSession, driver: SQLDriver, workspace: DatabaseSpace?) {
        self.session = session
        self.driver = driver
        self.workspace = workspace
        reload()
    }

    func reload() {
        let d = driver
        let s = workspace?.currentSchema ?? "public"
        schema = s
        loading = true
        Task {
            defer { loading = false }
            do {
                types = try await session.perform(origin: .user) { try StructureCatalog.pgEnumTypes(d, schema: s) }
                error = nil
                if let w = wanted, let t = types.first(where: { $0.id == w || $0.name == w }) { selection = t.id; filter = t.name; wanted = nil }
                if selection == nil || !types.contains(where: { $0.id == selection }) { selection = types.first?.id }
            } catch { self.error = error.localizedDescription }
        }
    }

    var selected: EnumTypeInfo? { types.first { $0.id == selection } }
    var subject: String { "pg.enums:" + schema }
    var dialect: SQLDialect { driver.dialect }

    func stage(_ key: String, label: String, _ s: PreparedStatement) {
        guard let ws = workspace else { return }
        ws.staged.stage(key: subject + ":" + key, subject: subject, label: label, icon: "list.bullet", scope: .database, s)
        ws.reviewing = true
    }

    /// The types staged for creation (not on the server yet).
    var pendingNew: [StagedChanges.Item] { workspace?.staged.items(subject: subject).filter { $0.key.contains(":new:") } ?? [] }
}

enum EnumSheet: Identifiable {
    case newType, addValue(EnumTypeInfo), renameValue(EnumTypeInfo, String), renameType(EnumTypeInfo)
    var id: String {
        switch self {
        case .newType: return "new"
        case .addValue(let t): return "add:" + t.id
        case .renameValue(let t, let l): return "rv:" + t.id + ":" + l
        case .renameType(let t): return "rt:" + t.id
        }
    }
}

struct EnumTypesTabView: View {
    @Bindable var model: EnumTypesTabModel
    @State private var sheet: EnumSheet?
    @State private var label: String?
    /// Screenshots: opens Add Value… on the selected type once the types are read.
    static var screenshotAddValue = false

    var body: some View {
        VStack(spacing: 0) {
            TabHeader(title: L("Enum Types"), subtitle: String(format: L("Schema %@ · %d types"), model.schema, model.types.count)) {
                if model.loading { ProgressView().controlSize(.small) }
                Button { model.reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                Button { sheet = .newType } label: { Label("New Type…", systemImage: "plus") }
            }
            if let e = model.error { ErrorBanner(text: e) { model.error = nil } }
            Divider()
            HSplitView {
                VStack(spacing: 0) {
                HStack(spacing: 4) {
                    Image(systemName: "line.3.horizontal.decrease").foregroundStyle(.secondary).font(.caption)
                    TextField("", text: $model.filter, prompt: Text("Filter types"))
                        .textFieldStyle(.plain)
                    if !model.filter.isEmpty {
                        Button { model.filter = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.borderless).iconControl(L("Clear the filter"))
                    }
                }
                .controlSize(.small)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                .padding(8)
                ScrollViewReader { proxy in
                List(selection: $model.selection) {
                    ForEach(model.shown) { t in
                        HStack {
                            Image(systemName: "list.bullet").foregroundStyle(Color.paletteIcon)
                            Text(verbatim: t.name)
                            Spacer()
                            Text(verbatim: "\(t.labels.count)").font(.caption).foregroundStyle(.secondary)
                        }
                        .tag(t.id)
                    }
                    ForEach(model.pendingNew) { it in
                        Label { Text(verbatim: it.label).foregroundStyle(.secondary) } icon: { Image(systemName: "plus.circle").foregroundStyle(.green) }
                            .selectionDisabled()
                    }
                }
                .onChange(of: model.selection, initial: true) { _, s in if let s { proxy.scrollTo(s) } }
                }
                }
                .frame(minWidth: 180, idealWidth: 220, maxWidth: 320)
                detail.frame(minWidth: 360)
            }
            Divider()
            BottomBar {
                Image(systemName: "info.circle").foregroundStyle(.secondary)
                Text("PostgreSQL cannot remove or reorder the values of an enum type: values can be added and renamed.")
                    .foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                Spacer()
            }
        }
        .appSheet(item: $sheet) { s in sheetView(s).environment(\.locale, Localization.locale) }
        .onChange(of: model.types.map(\.id), initial: true) { _, _ in
            if Self.screenshotAddValue, let t = model.selected { Self.screenshotAddValue = false; sheet = .addValue(t) }
        }
    }

    @ViewBuilder private var detail: some View {
        if let t = model.selected {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(verbatim: t.name).font(.title3.weight(.semibold))
                    Spacer()
                    Button("Add Value…") { sheet = .addValue(t) }
                    Button("Rename Value…") { if let l = label ?? t.labels.first { sheet = .renameValue(t, l) } }.disabled(t.labels.isEmpty)
                    Button("Rename Type…") { sheet = .renameType(t) }
                    Button(role: .destructive) {
                        model.stage("\(t.name):drop", label: String(format: L("drop type %@"), t.name), PreparedStatement(EnumSQL.drop(schema: t.schema, name: t.name, dialect: model.dialect)))
                    } label: { Text("Drop…") }
                    .help("Adds DROP TYPE (without CASCADE) to Review Changes: a type in use is refused by the server, and its message says which objects use it")
                }
                .controlSize(.small)
                Text("Values, in order").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                List(selection: $label) {
                    ForEach(Array(t.labels.enumerated()), id: \.offset) { i, l in
                        HStack {
                            Text(verbatim: "\(i + 1)").font(.caption.monospacedDigit()).foregroundStyle(.tertiary).frame(width: 22, alignment: .trailing)
                            Text(verbatim: l).font(Theme.tableMono)
                        }
                        .tag(l)
                    }
                }
                .frame(minHeight: 120)
                Text("Used by").font(.callout.weight(.medium)).foregroundStyle(.secondary)
                if t.usedBy.isEmpty {
                    Text("No column uses this type.").font(.callout).foregroundStyle(.tertiary)
                } else {
                    Text(verbatim: t.usedBy.joined(separator: ", ")).font(Theme.tableMono).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                Text("A value added is saved first, on its own: PostgreSQL does not let a value added in a transaction be used before it commits.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        } else {
            Text("No enum types in this schema.").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder private func sheetView(_ s: EnumSheet) -> some View {
        let dl = model.dialect
        switch s {
        case .newType:
            NewEnumTypeSheet { name, labels in
                sheet = nil
                guard let name else { return }
                model.stage("new:\(name)", label: String(format: L("create type %@"), name),
                            PreparedStatement(EnumSQL.create(schema: model.schema, name: name, labels: labels, dialect: dl)))
            }
        case .addValue(let t):
            AddEnumValueSheet(type: t) { label, pos in
                sheet = nil
                guard let label else { return }
                model.stage("\(t.name):add:\(label)", label: String(format: L("add value %@ to %@"), label, t.name),
                            EnumSQL.addValue(schema: t.schema, name: t.name, label: label, at: pos, dialect: dl))
            }
        case .renameValue(let t, let l):
            TextPromptSheet(title: String(format: L("Rename Value %@"), l), field: L("New name"), initial: l,
                            problem: { v in v == l ? "" : EnumSQL.labelProblem(v, existing: t.labels) }) { v in
                sheet = nil
                guard let v else { return }
                model.stage("\(t.name):rename-value:\(l)", label: String(format: L("rename value %@ of %@"), l, t.name),
                            PreparedStatement(EnumSQL.renameValue(schema: t.schema, name: t.name, from: l, to: v, dialect: dl)))
            }
        case .renameType(let t):
            TextPromptSheet(title: String(format: L("Rename Type %@"), t.name), field: L("New name"), initial: t.name,
                            problem: { v in v.isEmpty || v == t.name ? "" : (model.types.contains { $0.name == v } ? L("A type with that name exists.") : nil) }) { v in
                sheet = nil
                guard let v else { return }
                model.stage("\(t.name):rename", label: String(format: L("rename type %@"), t.name),
                            PreparedStatement(EnumSQL.rename(schema: t.schema, name: t.name, to: v, dialect: dl)))
            }
        }
    }
}

/// One text value asked in a sheet. `problem` returns "" to disable the button silently, a message to show it.
struct TextPromptSheet: View {
    let title: String
    let field: String
    var initial = ""
    var problem: (String) -> String? = { _ in nil }
    let onDone: (String?) -> Void
    @State private var text = ""

    var body: some View {
        let p = problem(text)
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title).font(.headline)
            Form { TextField(field, text: $text).textFieldStyle(.roundedBorder) }.formStyle(.columns)
            if let p, !p.isEmpty { Text(verbatim: p).font(.caption).foregroundStyle(.red) }
            Text("Nothing runs yet: the statement goes to Review Changes.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { onDone(nil) }.keyboardShortcut(.cancelAction)
                Button("Stage Change") { onDone(text) }.primaryAction().disabled(p != nil)
            }
        }
        .padding(20)
        .frame(width: 400)
        .onAppear { text = initial }
    }
}

private struct NewEnumTypeSheet: View {
    let onDone: (String?, [String]) -> Void
    @State private var name = ""
    @State private var labels = ""

    private var list: [String] { labels.components(separatedBy: "\n").filter { !$0.isEmpty } }
    private var problem: String? {
        if name.trimmingCharacters(in: .whitespaces).isEmpty { return "" }
        var seen: [String] = []
        for l in list { if let p = EnumSQL.labelProblem(l, existing: seen) { return p }; seen.append(l) }
        return nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Enum Type").font(.headline)
            Form { TextField("Name", text: $name).textFieldStyle(.roundedBorder) }.formStyle(.columns)
            Text("Values, one per line, in order").font(.callout.weight(.medium))
            TextEditor(text: $labels).font(Theme.tableMono).frame(height: 140)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color.primary.opacity(0.15)))
            if let p = problem, !p.isEmpty { Text(verbatim: p).font(.caption).foregroundStyle(.red) }
            Text("Nothing runs yet: CREATE TYPE goes to Review Changes. Until it is applied, its values are changed by opening this again from the type's change in Review Changes (discard it and add it anew).")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { onDone(nil, []) }.keyboardShortcut(.cancelAction)
                Button("Add") { onDone(name.trimmingCharacters(in: .whitespaces), list) }.primaryAction().disabled(problem != nil)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

private struct AddEnumValueSheet: View {
    let type: EnumTypeInfo
    let onDone: (String?, EnumSQL.Position) -> Void
    @State private var label = ""
    @State private var where_ = 0   // 0 end, 1 before, 2 after
    @State private var anchor = ""

    var body: some View {
        let p = EnumSQL.labelProblem(label, existing: type.labels)
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: String(format: L("Add a Value to %@"), type.name)).font(.headline)
            Form {
                TextField("Value", text: $label).textFieldStyle(.roundedBorder)
                SegmentedPicker(L("Position"), selection: $where_, options: [(0, L("At the end")), (1, L("Before")), (2, L("After"))])
                if where_ != 0 {
                    Picker("Value", selection: $anchor) { ForEach(type.labels, id: \.self) { Text(verbatim: $0).tag($0) } }.valuePopUp().fixedSize()
                }
            }
            .formStyle(.columns)
            if let p, !label.isEmpty { Text(verbatim: p).font(.caption).foregroundStyle(.red) }
            Text("ALTER TYPE … ADD VALUE runs first when the changes are applied, on its own and committed at once, so the other changes of the same save can use the new value. It stays even if a later change fails.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Cancel") { onDone(nil, .end) }.keyboardShortcut(.cancelAction)
                Button("Add") { onDone(label, where_ == 0 ? .end : (where_ == 1 ? .before(anchor) : .after(anchor))) }
                    .primaryAction().disabled(p != nil || (where_ != 0 && anchor.isEmpty))
            }
        }
        .padding(20)
        .frame(width: 440)
        .onAppear { anchor = type.labels.last ?? "" }
    }
}
