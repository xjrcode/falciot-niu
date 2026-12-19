import SwiftUI
import AppKit

/// A GraphQL connection's console: a document and its variables, sent as they are typed. Mutations run only where the
/// connection allows them (`GraphQLAPI.mutationsAllowed`), each after a confirmation that shows what will be sent.
@Observable @MainActor
final class GraphQLConsoleModel {
    let session: DBSession
    let api: GraphQLAPI
    let editor = EditorHandle()
    @ObservationIgnored let gridActions = GridActions()
    var text: String
    var variables = ""
    var answer: GraphQLAPI.ConsoleAnswer?
    var error: String?
    var running = false
    var elapsed: TimeInterval = 0
    var gridVersion = 0
    var showJSON = false
    /// Asks before a mutation runs (the window's confirmation).
    @ObservationIgnored var ask: (Confirmation) -> Void = { _ in }

    init(session: DBSession, api: GraphQLAPI, text: String) {
        self.session = session
        self.api = api
        self.text = text.isEmpty ? Self.starter : text
    }

    @ObservationIgnored private var readingSchema = false

    /// What the editor offers at `cursor`: the schema's fields, arguments and values (`GraphQLCompletion`). The schema
    /// is read once in the background if no read has loaded it yet.
    func complete(_ text: String, _ cursor: Int) -> SQLCompletion.Result? {
        if api.loadedSchema == nil, !readingSchema {
            readingSchema = true
            let a = api, s = session
            Task { _ = try? await s.perform(origin: .app) { try a.schemaCatalog() } }
        }
        return GraphQLCompletion.suggest(text: text, cursor: cursor, schema: api.loadedSchema, mutations: api.mutationsAllowed)
    }

    static let starter = "# ⌘↩ runs the document. Mutations run only when the connection allows them.\n{\n  \n}\n"

    /// Runs the selection, else the whole document. A mutation asks first.
    func run() {
        guard !running else { return }
        let sel = editor.selectedText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let doc = sel.isEmpty ? text : sel
        let ops = GraphQLAPI.operations(doc)
        if ops.contains("mutation"), api.mutationsAllowed {
            let vars = variables.trimmingCharacters(in: .whitespacesAndNewlines)
            ask(Confirmation(title: L("Run this mutation?"),
                             message: L("It changes data on the server and cannot be undone from here.") + "\n\n" + doc.trimmingCharacters(in: .whitespacesAndNewlines)
                                 + (vars.isEmpty ? "" : "\n\n" + vars),
                             button: L("Run Mutation"), action: { [weak self] in self?.send(doc) }))
            return
        }
        send(doc)
    }

    private func send(_ doc: String) {
        running = true
        error = nil
        let vars = variables, a = api, start = Date()
        Task {
            defer { running = false }
            do {
                let r = try await session.perform(origin: .user) { try a.run(doc, variables: vars) }
                answer = r
                elapsed = Date().timeIntervalSince(start)
                gridVersion += 1
                if r.columns.isEmpty { showJSON = true }
            } catch {
                self.error = error.localizedDescription
            }
        }
    }
}

struct GraphQLConsoleView: View {
    @Bindable var model: GraphQLConsoleModel
    let title: String

    var body: some View {
        VStack(spacing: 0) {
            TabHeader(title: title, subtitle: model.api.mutationsAllowed ? L("Queries and mutations")
                                                                         : L("Queries only: mutations are off for this connection")) {
                if model.running { ProgressView().controlSize(.small) }
                Button { model.run() } label: { Label("Run", systemImage: "play.fill") }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(model.running)
                    .help("Run the selection, or the whole document (⌘↩)")
            }
            Divider()
            VSplitView {
                HSplitView {
                    CodeEditor(text: $model.text, language: .plain, handle: model.editor, onRun: { model.run() },
                               completion: { model.complete($0, $1) })
                        .frame(minWidth: 320)
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Variables").font(.caption).foregroundStyle(.secondary).padding(.horizontal, 8).padding(.vertical, 5)
                        Divider()
                        CodeEditor(text: $model.variables, language: .json)
                    }
                    .frame(minWidth: 180, idealWidth: 260)
                }
                .frame(minHeight: 140, idealHeight: 260)
                results.frame(minHeight: 160)
            }
        }
    }

    @ViewBuilder private var results: some View {
        VStack(spacing: 0) {
            if let e = model.error {
                ErrorBanner(text: e) { model.error = nil }
                Spacer()
            } else if let a = model.answer {
                if let p = a.problem { ErrorBanner(text: p) { model.answer?.problem = nil }; Divider() }
                if model.showJSON || a.columns.isEmpty {
                    CodeEditor(text: .constant(a.json), language: .json, editable: false)
                } else {
                    DataGrid(data: GridData(columns: a.columns, rows: a.rows, version: model.gridVersion,
                                            numberColumns: GridData.numberColumns(a.columns, dialect: .sqlite)),
                             selectableCells: true, actions: model.gridActions)
                        .widths("graphql|\(ObjectIdentifier(model).hashValue)", persist: false)
                }
            } else {
                VStack(spacing: 6) {
                    Text("Results show here").foregroundStyle(.tertiary)
                    Text(verbatim: L("The first list of objects in the answer is shown as rows; the whole answer as JSON"))
                        .font(.caption).foregroundStyle(.tertiary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            Divider()
            BottomBar {
                if let a = model.answer {
                    if !a.columns.isEmpty {
                        Text(verbatim: String(format: L("%d rows"), a.rows.count)).foregroundStyle(.secondary)
                        Picker("", selection: $model.showJSON) {
                            Text("Table").tag(false)
                            Text(verbatim: "JSON").tag(true)
                        }
                        .pickerStyle(.segmented).fixedSize().labelsHidden()
                    }
                    Text(verbatim: GlobalChipText.seconds(model.elapsed)).foregroundStyle(.secondary).monospacedDigit()
                }
                Spacer()
            }
        }
    }
}
