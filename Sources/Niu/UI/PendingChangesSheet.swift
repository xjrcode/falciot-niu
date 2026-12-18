import SwiftUI
import AppKit

/// Review Changes (⇧⌘S, or the count in the tab strip): every unsaved change of the connection, in the order it will
/// run. Drag to reorder, or select one and Move Up / Move Down (⌥↑ ⌥↓, also in its context menu); the order stays as
/// further edits come in. Discard one, apply all, or discard all.
struct PendingChangesSheet: View {
    @Bindable var model: WorkspaceModel
    @State private var confirmDiscard = false
    @State private var selected: String?

    private var tour: some View { ReviewTourNote() }

    var body: some View {
        let changes = model.pendingChanges
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Review Changes").font(.title2.weight(.semibold))
                Text(verbatim: explanation(changes))
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 12)
            if model.reviewTour { tour }
            if let f = model.applyFailure {
                ErrorBanner(text: f.message) { model.applyFailure = nil }
            }
            Divider()
            if changes.isEmpty {
                Text("No changes waiting to be saved.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(selection: $selected) {
                    ForEach(Array(changes.enumerated()), id: \.element.id) { i, c in
                        PendingChangeRow(index: i + 1, change: c, database: model.pendingSpansDatabases ? c.database : "",
                                         failed: model.applyFailure?.changeID == c.id,
                                         moveUp: model.canMovePending(c.id, by: -1) ? { move(c.id, by: -1) } : nil,
                                         moveDown: model.canMovePending(c.id, by: 1) ? { move(c.id, by: 1) } : nil) {
                            model.revertPending(c.id)
                        }
                    }
                    .onMove { from, to in model.movePending(from: from, to: to) }
                }
                .listStyle(.inset)
                .disabled(model.applying)
            }
            Divider()
            HStack(spacing: 10) {
                Button("Discard All…", role: .destructive) { confirmDiscard = true }
                    .disabled(changes.isEmpty || model.applying)
                if changes.count > 1 {
                    ControlGroup {
                        Button { if let s = selected { move(s, by: -1) } } label: { Image(systemName: "arrow.up") }
                            .keyboardShortcut(.upArrow, modifiers: .option)
                            .disabled(model.applying || !model.canMovePending(selected, by: -1))
                            .iconControl(L("Move Up"), help: L("Move Up (⌥↑): the selected statement runs one place earlier"))
                        Button { if let s = selected { move(s, by: 1) } } label: { Image(systemName: "arrow.down") }
                            .keyboardShortcut(.downArrow, modifiers: .option)
                            .disabled(model.applying || !model.canMovePending(selected, by: 1))
                            .iconControl(L("Move Down"), help: L("Move Down (⌥↓): the selected statement runs one place later"))
                    }
                    .fixedSize()
                }
                if model.applying { ProgressView().controlSize(.small) }
                Spacer()
                Text(verbatim: Self.statementCount(changes.count)).foregroundStyle(.secondary).monospacedDigit()
                Button("Close") { model.reviewing = false }.keyboardShortcut(.cancelAction)
                Button("Apply") { model.applyPending { ok in if ok { model.reviewing = false } } }
                    .primaryAction()
                    .disabled(changes.isEmpty || model.applying)
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(minWidth: 640, idealWidth: 760, minHeight: 380, idealHeight: 480)
        .onDisappear { model.reviewTour = false }
        .confirmationDialog(String(format: L("Discard %d unsaved changes?"), changes.count), isPresented: $confirmDiscard) {
            Button("Discard Changes", role: .destructive) { model.discardAllPending() }
        } message: {
            Text(verbatim: model.kind == .mongo ? L("Every collection shows its documents as they were before.")
                 : L("Every table shows its rows as they were before, and nothing staged for roles, users, functions or slots runs."))
        }
    }

    private func move(_ id: String, by delta: Int) {
        guard !model.applying else { return }
        model.movePending(id, by: delta)
        selected = id
    }

    /// "1 statement", "2 statements" in every language.
    nonisolated static func statementCount(_ n: Int) -> String {
        n == 1 ? L("1 statement") : String(format: L("%d statements"), n)
    }

    private func explanation(_ changes: [PendingChange]) -> String {
        let first = changes.contains(where: \.runsFirst)
            ? " " + L("Those marked “runs first” run before the others, each on its own, and stay done even if a later one fails (a new enum value must be committed before it can be used).")
            : ""
        return base + first
    }

    private var base: String {
        if model.kind == .mongo {
            return L("They run in this order, one document at a time (one updateOne or deleteOne each, by _id), with no transaction across documents: if one fails, the documents before it stay saved, and it and the ones after it stay pending. Drag to change the order.")
        }
        if model.pendingSpansDatabases {
            return L("They run in this order, database by database (in the order each first appears), each database on its own connection and in its own transaction where it has them: if one fails, the databases before it stay saved and those after it are not run. Drag to change the order.")
        }
        if model.applyIsAtomic {
            return L("They run in this order, in one transaction: if one fails, nothing is saved. Drag to change the order.")
        }
        if PendingApply.transaction(for: model.kind) == nil {
            return L("They run in this order, one by one: this database has no transactions, so those before a failure stay saved. Drag to change the order.")
        }
        // A database with transactions, and a statement that cannot be in one (MySQL account and routine statements
        // commit by themselves; a replication slot is dropped at once).
        return L("They run in this order, one by one, without a transaction: the ones marked “commits at once” cannot be rolled back (MySQL and MariaDB commit account and routine statements by themselves; a replication slot is dropped at once). Those before a failure stay applied. Drag to change the order.")
    }
}

/// The first save ever opens Review Changes with this note: what the window is, and how to keep it or not.
private struct ReviewTourNote: View {
    @State private var always = SaveFlow.reviewBeforeSave

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "lightbulb").foregroundStyle(.yellow).font(.title3)
            VStack(alignment: .leading, spacing: 6) {
                Text("Before anything reaches the server, this window shows every statement that will run, in order. Apply runs them; Close keeps your changes unsaved.")
                    .fixedSize(horizontal: false, vertical: true)
                Toggle(L("Review changes every time I save"), isOn: Binding(get: { always }, set: { always = $0; SaveFlow.setReviewBeforeSave($0) }))
                    .toggleStyle(.checkbox)
                Text("Off, ⌘S saves at once from now on. Review Changes stays in ⇧⌘S, and in Settings › General.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
        }
        .font(.callout)
        .padding(12)
        .background(Color.yellow.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
        .padding(.horizontal, 20).padding(.bottom, 10)
    }
}

struct PendingChangeRow: View {
    let index: Int
    let change: PendingChange
    /// The database it runs in, shown when the changes span several ("" otherwise).
    var database = ""
    var failed = false
    /// Nil when it is already first (last).
    var moveUp: (() -> Void)? = nil
    var moveDown: (() -> Void)? = nil
    let discard: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(verbatim: "\(index)").font(.callout.monospacedDigit()).foregroundStyle(.secondary).frame(minWidth: 22, alignment: .trailing)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if failed { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red) }
                    Image(systemName: change.icon).font(.caption).foregroundStyle(.secondary)
                    Text(verbatim: database.isEmpty ? change.label : database + " · " + change.label)
                        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                    if change.runsFirst {
                        Text("runs first, outside the transaction").font(.caption2).foregroundStyle(.orange)
                            .help("Runs before the other changes and is committed at once: it stays done even if a later change fails")
                    } else if change.mongo != nil {
                        Text("saved on its own").font(.caption2).foregroundStyle(.orange)
                            .help("Each document is written on its own: there is no transaction across documents")
                    } else if !change.transactional {
                        Text("commits at once").font(.caption2).foregroundStyle(.orange)
                            .help("This statement cannot be rolled back: it is applied as soon as it runs")
                    }
                    if !change.secrets.isEmpty {
                        Image(systemName: "key.fill").font(.caption2).foregroundStyle(.secondary)
                            .help(L("Holds a password, shown as ********. It is kept only in memory until applied or discarded."))
                    }
                }
                // `display` hides passwords: the statement that runs is never on screen.
                Text(verbatim: change.display)
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(4).truncationMode(.tail)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                // The values it changes, old and new, the changed characters emphasised.
                if !change.fields.isEmpty { PendingFieldsView(fields: change.fields) }
            }
            Button { discard() } label: { Image(systemName: "arrow.uturn.backward") }
                .buttonStyle(.borderless)
                .iconControl(L("Discard this change"), help: change.icon == "tablecells" ? L("Discard this change: the table shows the row as it was")
                                                                                         : L("Discard this change: it will not run"))
        }
        .padding(.vertical, 3)
        .listRowBackground(failed ? Color.red.opacity(0.1) : nil)
        .contextMenu {
            Button("Copy Statement") { copyToPasteboard(Self.terminated(change.display)) }
            if !change.secrets.isEmpty {
                // Only on explicit request: the clipboard is readable by every app.
                Button("Copy Statement with Password") { copyToPasteboard(Self.terminated(change.statement)) }
            }
            Divider()
            Button("Move Up") { moveUp?() }.disabled(moveUp == nil)
            Button("Move Down") { moveDown?() }.disabled(moveDown == nil)
            Divider()
            Button("Discard This Change") { discard() }
        }
    }

    private static func terminated(_ s: String) -> String { s.hasSuffix(";") ? s : s + ";" }
}
