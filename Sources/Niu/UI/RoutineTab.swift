import SwiftUI
import AppKit

/// A function or procedure: its definition, read-only, with Copy, Open in Query Tab and Drop… (through Review Changes).
@Observable @MainActor
final class RoutineTabModel {
    let session: DBSession
    let driver: SQLDriver
    let routine: RoutineRef
    @ObservationIgnored weak var workspace: DatabaseSpace?
    var definition: RoutineDefinition?
    var error: String?
    var loading = false

    init(session: DBSession, driver: SQLDriver, routine: RoutineRef, workspace: DatabaseSpace?) {
        self.session = session
        self.driver = driver
        self.routine = routine
        self.workspace = workspace
        reload()
    }

    func reload() {
        let d = driver, r = routine
        loading = true
        Task {
            defer { loading = false }
            do {
                definition = try await session.perform(origin: .user) { try d.routineDefinition(r) }
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }

    var dropKey: String { "routine.drop:" + routine.id }
    var dropStaged: Bool { workspace?.staged.item(dropKey) != nil }
}

struct RoutineTabView: View {
    let model: RoutineTabModel

    private var subtitle: String {
        var parts = [model.routine.kind.title]
        if let s = model.routine.schema, !s.isEmpty { parts.append(s) }
        if !model.routine.result.isEmpty { parts.append(String(format: L("returns %@"), model.routine.result)) }
        if model.routine.fromExtension { parts.append(L("from an extension")) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 0) {
            TabHeader(title: model.routine.signature, subtitle: subtitle) {
                if model.loading { ProgressView().controlSize(.small) }
                if model.dropStaged {
                    Text("Drop waiting in Review Changes").font(.callout).foregroundStyle(.orange)
                    Button("Review…") { model.workspace?.reviewing = true }
                }
                Button { copyToPasteboard(model.definition?.text ?? "") } label: { Label("Copy", systemImage: "doc.on.doc") }
                    .disabled(model.definition == nil)
                Button { model.workspace?.openQueryTab(model.definition?.editable ?? "") } label: {
                    Label("Open in Query Tab", systemImage: "square.and.pencil")
                }
                .disabled(model.definition == nil)
                .help("A query tab with the definition written to replace the routine when run (Run All)")
                Button(role: .destructive) {
                    model.workspace?.stageDropRoutine(model.routine)
                    model.workspace?.reviewing = true
                } label: {
                    Label("Drop…", systemImage: "trash")
                }
                .disabled(model.dropStaged)
                .help("Adds DROP to Review Changes and opens it; nothing runs until Apply")
            }
            Divider()
            if let e = model.error { ErrorBanner(text: e) { model.error = nil }; Divider() }
            CodeEditor(text: .constant(model.definition?.text ?? ""), language: .sql, editable: false)
        }
    }
}
