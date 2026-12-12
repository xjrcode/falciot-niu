import SwiftUI

/// A view's Definition mode: the statement that saves it (its head, read-only, above), the query in the SQL editor,
/// and what Save will do on this engine. The edited query is a pending change of the tab (Save Changes, ⌘S, Review
/// Changes, and the questions on closing the tab or quitting); a failed save shows the server's error here.
struct ViewDefinitionPane: View {
    @Bindable var model: TableTabModel

    /// The window's save failed on this view's definition.
    private var failure: String? {
        if let e = model.viewSaveError { return e }
        guard let f = model.workspace?.workspace?.applyFailure, f.changeID == model.viewChangeID else { return nil }
        return f.message
    }

    var body: some View {
        VStack(spacing: 0) {
            if let e = model.viewLoadError { ErrorBanner(text: e) { model.viewLoadError = nil }; Divider() }
            if let f = failure {
                ErrorBanner(text: f) {
                    model.viewSaveError = nil
                    if let w = model.workspace?.workspace, w.applyFailure?.changeID == model.viewChangeID { w.applyFailure = nil }
                }
                Divider()
            }
            if let n = model.viewNote {
                HStack(spacing: 8) {
                    Image(systemName: "info.circle").foregroundStyle(.secondary)
                    Text(verbatim: n).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                    Spacer(minLength: 0)
                    Button { model.viewNote = nil } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).iconControl(L("Dismiss"))
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                Divider()
            }
            if let def = model.viewDefinition {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(alignment: .top, spacing: 6) {
                        Image(systemName: def.editable ? "info.circle" : "lock").foregroundStyle(.secondary)
                        Text(verbatim: Self.explanation(def, kind: model.session.config.kind))
                            .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if !def.head.isEmpty {
                        Text(verbatim: (def.drop.map { $0 + ";\n" } ?? "") + def.head)
                            .font(CodeFont.ui(.code, -1)).foregroundStyle(.secondary).textSelection(.enabled)
                            .lineLimit(4).truncationMode(.middle)
                            .accessibilityLabel(L("Statement before the query"))
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 7)
                Divider()
                // Read-only: always the server's text.
                CodeEditor(text: def.editable ? $model.viewDraft : .constant(def.body), language: .sql, handle: model.viewEditor, editable: def.editable,
                           completion: def.editable ? { text, cursor in
                               SQLCompletion.suggest(text: text, cursor: cursor, catalog: model.workspace?.catalog ?? .empty, dialect: model.dialect)
                           } : nil,
                           onFormat: def.editable ? { model.formatView(compact: $0, indent: FormatPrefs.indent()) } : nil)
                if !def.triggers.isEmpty {
                    Divider()
                    Text(verbatim: String(format: L("Then its %d triggers are created again as they are."), def.triggers.count))
                        .font(.callout).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12).padding(.vertical, 5)
                }
            } else if model.viewLoading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Spacer()
            }
        }
    }

    /// What Save does with the definition on this engine, or why it can't.
    static func explanation(_ def: ViewDefinition, kind: DBKind) -> String {
        if let r = def.readOnly { return r }
        switch def.method {
        case .createOrReplace where kind == .postgres:
            return L("Save runs CREATE OR REPLACE VIEW with the view's options: its owner, grants and comments stay. PostgreSQL refuses a query that drops, renames or retypes a column: its error is shown here, and the view is never dropped instead.")
        case .createOrReplace:
            return L("Save runs CREATE OR REPLACE VIEW with the view's algorithm, definer and SQL security as they are now.")
        case .alter:
            return L("Save runs ALTER VIEW with the view's options: its permissions stay.")
        case .dropAndCreate:
            return L("SQLite has no CREATE OR REPLACE VIEW: Save drops the view and creates it again, in one transaction (nothing changes if a statement fails).")
        case .none:
            return ""
        }
    }

    /// The bottom bar's buttons in Definition mode.
    @ViewBuilder static func barButtons(_ model: TableTabModel) -> some View {
        let def = model.viewDefinition
        // ⌘I / ⇧⌘I are the editor's own keys (CompletingTextView.onFormat).
        Button { model.formatView(compact: false, indent: FormatPrefs.indent()) } label: { Label("Format", systemImage: "text.alignleft") }
            .disabled(!(def?.editable ?? false))
            .help("Format the selection or the query (⌘I; ⇧⌘I: on one line)")
        Button { model.revertView() } label: { Label("Revert", systemImage: "arrow.uturn.backward") }
            .disabled(!model.viewChanged)
            .help("Put back the definition the server has")
        Button {
            guard let def else { return }
            let sql = def.editable ? def.statement(model.viewDraft) : (def.head.isEmpty ? def.body : def.head + "\n" + def.body)
            model.workspace?.openQueryTab(def.method == .dropAndCreate ? sql + "\n" : ViewDefinition.terminated(sql) + "\n")
        } label: { Label("Open in Query Tab", systemImage: "square.and.pencil") }
            .disabled(def == nil)
            .help("A query tab with the statement that saves this definition")
        Button { model.loadViewDefinition(force: true) } label: { Image(systemName: "arrow.clockwise") }
            .disabled(model.viewLoading)
            .iconControl(L("Reload Definition"), help: L("Read the definition from the server again (an unsaved edit stays)"))
    }
}
