import SwiftUI
import AppKit

// Duplicate… and Paste Collection… of a MongoDB collection: one sheet that says what is copied from where to where
// before anything is written, the progress with Cancel, and the report (with Keep or Drop for a partial copy). The
// work itself is `MongoCollectionCopy`, on sessions of its own.

@Observable @MainActor
final class CollectionCopyController: Identifiable {
    enum Mode { case duplicate, paste }
    enum Step {
        case setup
        case running
        case done(MongoCollectionCopy.Result)
        /// The partial copy is being dropped.
        case dropping(MongoCollectionCopy.Result)
        /// What the drop did: nil when the collection is gone, else why it was left.
        case dropped(MongoCollectionCopy.Result, String?)
    }

    let id = UUID()
    let mode: Mode
    let source: CopiedCollection
    /// The source connection as its window session has it (passwords included: they never leave the app).
    let sourceConfig: ConnectionConfig
    /// The window's sessions: the source's is read for the facts shown; both lend their SSH tunnel to the copy.
    @ObservationIgnored let sourceSession: DBSession
    let targetConfig: ConnectionConfig
    @ObservationIgnored let targetSession: DBSession
    @ObservationIgnored weak var targetWorkspace: WorkspaceModel?
    /// The target connection's databases.
    let databases: [String]
    var database: String { didSet { if database != oldValue { loadTargetNames() } } }
    var newDatabase = false { didSet { if newDatabase != oldValue { loadTargetNames() } } }
    var newDatabaseName = ""
    var name: String
    var copyIndexes = true
    var facts: MongoCollectionCopy.Facts?
    var factsError: String?
    /// The collections and views of the target database (nil while they are read).
    var targetNames: Set<String>?
    var targetError: String?
    @ObservationIgnored private var namesGeneration = 0
    /// The target (database and name) the Production confirmation was ticked for: another target takes it away.
    private var productionAcceptedFor: String?
    var step: Step = .setup
    let counters = BackupCounters()
    /// Screenshot mode: the state is set by hand, nothing is read.
    @ObservationIgnored var screenshot = false

    init(mode: Mode, source: CopiedCollection, sourceConfig: ConnectionConfig, sourceSession: DBSession,
         targetConfig: ConnectionConfig, targetSession: DBSession, targetWorkspace: WorkspaceModel?,
         databases: [String], database: String) {
        self.mode = mode
        self.source = source
        self.sourceConfig = sourceConfig
        self.sourceSession = sourceSession
        self.targetConfig = targetConfig
        self.targetSession = targetSession
        self.targetWorkspace = targetWorkspace
        self.databases = databases.filter { MongoCollectionCopy.databaseProblem($0) == nil || $0 == database }
        self.database = database
        name = mode == .duplicate ? MongoCollectionCopy.suggestedName(for: source.collection, existing: []) : source.collection
    }

    var targetDatabase: String { newDatabase ? newDatabaseName.trimmingCharacters(in: .whitespaces) : database }
    var isRunning: Bool { if case .running = step { return true }; if case .dropping = step { return true }; return false }
    var isProduction: Bool { targetConfig.tag == .production }
    private var targetKey: String { targetDatabase + "\u{0}" + name }

    var productionAccepted: Bool {
        get { productionAcceptedFor == targetKey }
        set { productionAcceptedFor = newValue ? targetKey : nil }
    }

    static func connectionName(_ c: ConnectionConfig) -> String { c.name.isEmpty ? c.kind.title : c.name }

    // MARK: reading

    func appeared() {
        guard !screenshot else { return }
        loadFacts()
        loadTargetNames()
    }

    private func loadFacts() {
        guard let d = sourceSession.mongo else { return }
        let db = source.database, coll = source.collection
        Task {
            do { facts = try await sourceSession.perform(origin: .app) { try MongoCollectionCopy.facts(d, db: db, collection: coll) } }
            catch { factsError = error.localizedDescription }
        }
    }

    func loadTargetNames() {
        guard !screenshot else { return }
        namesGeneration += 1
        let generation = namesGeneration
        targetNames = nil
        targetError = nil
        guard !newDatabase else { targetNames = []; return }
        guard let d = targetSession.mongo else { return }
        let db = database
        Task {
            do {
                let list = try await targetSession.perform(origin: .app) { try d.listCollections(db: db).map(\.name) }
                guard generation == namesGeneration else { return }
                targetNames = Set(list)
                // Duplicate starts on a free name: the one suggested before the names were known may be taken.
                if mode == .duplicate, name == MongoCollectionCopy.suggestedName(for: source.collection, existing: []) {
                    name = MongoCollectionCopy.suggestedName(for: source.collection, existing: Set(list))
                }
            } catch {
                if generation == namesGeneration { targetError = error.localizedDescription }
            }
        }
    }

    /// A free name to offer when the one typed is taken.
    var suggestion: String? {
        guard let names = targetNames, names.contains(name) else { return nil }
        return MongoCollectionCopy.suggestedName(for: name, existing: names)
    }

    // MARK: checks

    /// What keeps the copy from starting, or nil. Pure: tested.
    static func blocker(facts: MongoCollectionCopy.Facts?, factsError: String?, database: String, name: String,
                        existing: Set<String>?, targetError: String?, production: Bool, accepted: Bool) -> String? {
        if let e = factsError { return e }
        guard let facts else { return L("Reading the collection…") }
        if let r = facts.refusal { return r }
        if let p = MongoCollectionCopy.databaseProblem(database) { return p }
        if let p = MongoCollectionCopy.nameProblem(name, database: database, existing: existing) { return p }
        if let e = targetError { return e }
        if existing == nil { return L("Reading the target database…") }
        if production && !accepted { return L("Tick the Production confirmation to copy.") }
        return nil
    }

    var blocker: String? {
        Self.blocker(facts: facts, factsError: factsError, database: targetDatabase, name: name, existing: targetNames,
                     targetError: targetError, production: isProduction, accepted: productionAccepted)
    }

    var productionWarning: String {
        String(format: L("%@ is tagged Production. The copy creates a collection in %@ on it."), Self.connectionName(targetConfig), targetDatabase)
    }

    // MARK: running

    func start() {
        guard blocker == nil else { return }
        step = .running
        let req = MongoCollectionCopy.Request(source: sourceConfig, sourceDatabase: source.database, collection: source.collection,
                                              target: targetConfig, targetDatabase: targetDatabase, targetName: name, indexes: copyIndexes)
        let counters = counters, src = sourceSession, dst = targetSession
        Task {
            let r = await MongoCollectionCopy.run(req, counters: counters, sourceSharing: src, targetSharing: dst)
            step = .done(r)
            refreshTarget()
        }
    }

    /// Drops what this copy created (only that collection, checked by its UUID).
    func dropPartial(_ r: MongoCollectionCopy.Result) {
        step = .dropping(r)
        let c = targetConfig, db = targetDatabase, n = name, uuid = r.createdUUID, dst = targetSession
        Task {
            do {
                try await MongoCollectionCopy.dropCreated(c, database: db, name: n, uuid: uuid, sharing: dst)
                step = .dropped(r, nil)
            } catch {
                step = .dropped(r, error.localizedDescription)
            }
            refreshTarget()
        }
    }

    private func refreshTarget() {
        guard let ws = targetWorkspace else { return }
        ws.refreshObjects(in: ws.openSpaces.first { $0.name == targetDatabase })
    }

    // MARK: report

    var title: String {
        mode == .duplicate ? String(format: L("Duplicate %@"), source.collection) : String(format: L("Paste %@"), source.collection)
    }

    /// Where the copy goes, in one phrase ("orders_copy in shop on Local").
    var targetPhrase: String {
        String(format: L("%@ in %@ on %@"), name, targetDatabase, Self.connectionName(targetConfig))
    }

    func reportLines(_ r: MongoCollectionCopy.Result) -> [String] {
        var out: [String] = []
        let seconds = BackupController.number(r.seconds, decimals: 1)
        switch r.ending {
        case .finished:
            out.append(String(format: L("%@ documents (%@) and %d indexes copied into %@ in %@ s."),
                              r.documents.grouped, formatBytes(r.bytes), r.indexes, targetPhrase, seconds))
            if !r.optionsCopied.isEmpty {
                out.append(String(format: L("Collection options copied: %@."), r.optionsCopied.joined(separator: ", ")))
            }
            if !r.optionsLeft.isEmpty {
                out.append(String(format: L("Not copied: %@."), r.optionsLeft.joined(separator: ", ")))
            }
            for f in r.indexFailures { out.append(String(format: L("Index not created: %@"), f)) }
        case .cancelled, .failed:
            if case .failed(let m) = r.ending { out.append(m) }
            if r.created {
                out.append(String(format: L("%@ was created by this copy and holds the %@ documents copied before it stopped."),
                                  targetPhrase, r.documents.grouped))
            } else {
                out.append(String(format: L("Nothing was written to %@."), Self.connectionName(targetConfig)))
            }
        }
        out.append(String(format: L("%@ · %@ · %@ was only read."), Self.connectionName(sourceConfig), source.database, source.collection))
        return out
    }
}

// MARK: - Sheet

struct CollectionCopySheet: View {
    @Bindable var model: CollectionCopyController
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: model.title).font(.headline)
            switch model.step {
            case .setup: setup
            case .running: CollectionCopyProgress(model: model)
            case .done(let r): report(r, dropError: nil, dropped: false)
            case .dropping:
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(verbatim: String(format: L("Dropping %@…"), model.targetPhrase))
                }
            case .dropped(let r, let e): report(r, dropError: e, dropped: e == nil)
            }
        }
        .padding(20)
        .frame(width: 620)
        .interactiveDismissDisabled(model.isRunning)
        .task { model.appeared() }
    }

    // MARK: setup

    @ViewBuilder private var setup: some View {
        sourceBox
        if let refusal = model.facts?.refusal {
            Label { Text(verbatim: refusal) } icon: { Image(systemName: "nosign").foregroundStyle(.red) }
                .fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("OK") { close() }.primaryAction() }
        } else {
            targetBox
            Toggle(isOn: $model.copyIndexes) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Copy the indexes")
                    Text("Created after the documents, with their options (unique, partial, TTL, text…).")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(verbatim: L("Copied: every document as BSON (every type and every _id kept) and the collection's options (validation, collation, capped size, time series). Not copied: users, roles and the source server's storage settings. The source is only read, and it is not a snapshot: a document changed during the copy is copied as it is when read."))
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            if model.isProduction { productionConfirmation }
            HStack {
                if let b = model.blocker {
                    Text(verbatim: b).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
                Button(model.mode == .duplicate ? L("Duplicate") : L("Paste")) { model.start() }
                    .primaryAction()
                    .disabled(model.blocker != nil)
            }
        }
    }

    private func row<V: View>(_ label: String, @ViewBuilder _ value: () -> V) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(verbatim: label).foregroundStyle(.secondary).frame(width: 96, alignment: .leading)
            value()
            Spacer(minLength: 0)
        }
    }

    private func connectionRow(_ c: ConnectionConfig) -> some View {
        row(L("Connection")) {
            Text(verbatim: CollectionCopyController.connectionName(c)).lineLimit(1).truncationMode(.middle)
            TagPill(tag: c.tag)
        }
    }

    private var sourceBox: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("From").font(.subheadline.weight(.semibold))
            connectionRow(model.sourceConfig)
            row(L("Database")) { Text(verbatim: model.source.database) }
            row(L("Collection")) { Text(verbatim: model.source.collection).fontWeight(.medium) }
            if let f = model.facts, f.refusal == nil {
                row(L("Contents")) { Text(verbatim: factsText(f)).fixedSize(horizontal: false, vertical: true) }
            } else if let e = model.factsError {
                Label { Text(verbatim: e) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    .font(.callout).fixedSize(horizontal: false, vertical: true)
            } else if model.facts == nil {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Reading the collection…").foregroundStyle(.secondary) }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
    }

    private func factsText(_ f: MongoCollectionCopy.Facts) -> String {
        var parts: [String] = []
        if f.timeSeries { parts.append(L("Time-series collection")) }
        else if f.capped {
            let size = f.options["size"]?.intValue.map { formatBytes(Int64($0)) } ?? "?"
            parts.append(String(format: L("Capped collection of %@"), size))
        }
        parts.append(f.estimate.map { String(format: L("about %@ documents"), $0.grouped) } ?? L("documents not counted"))
        if let s = f.size { parts.append(formatBytes(s)) }
        if let i = f.indexes { parts.append(String(format: L("%d indexes besides _id"), i)) }
        return parts.joined(separator: " · ")
    }

    private var targetBox: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("To").font(.subheadline.weight(.semibold))
            connectionRow(model.targetConfig)
            if model.mode == .duplicate {
                row(L("Database")) { Text(verbatim: model.database) }
            } else {
                row(L("Database")) {
                    Picker("", selection: $model.newDatabase) {
                        Text("An existing one").tag(false)
                        Text("A new database").tag(true)
                    }
                    .pickerStyle(.radioGroup).labelsHidden().horizontalRadioGroupLayout().fixedSize()
                    if model.newDatabase {
                        TextField("Name", text: $model.newDatabaseName).frame(maxWidth: 200)
                    } else {
                        Picker("", selection: $model.database) {
                            ForEach(model.databases, id: \.self) { Text(verbatim: $0).tag($0) }
                        }.valuePopUp()
                        .labelsHidden().frame(maxWidth: 200)
                    }
                }
            }
            row(L("New name")) {
                TextField("Name", text: $model.name).textFieldStyle(.roundedBorder).frame(maxWidth: 300)
                if let s = model.suggestion {
                    Button(String(format: L("Use “%@”"), s)) { model.name = s }.controlSize(.small)
                }
            }
            if model.targetNames == nil && model.targetError == nil {
                HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Reading the target database…").foregroundStyle(.secondary) }
                    .font(.caption)
            }
            Text("A new collection is always created: nothing that exists there is replaced, merged or dropped.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.08)))
    }

    /// On a target tagged Production: what it is, and a tick that must be given before the copy can start.
    private var productionConfirmation: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label { Text(verbatim: model.productionWarning).fontWeight(.semibold) } icon: { Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red) }
                .fixedSize(horizontal: false, vertical: true)
            Toggle(isOn: $model.productionAccepted) {
                Text(verbatim: String(format: L("I want to create %@ in %@ of %@, tagged Production."), model.name, model.targetDatabase,
                                      CollectionCopyController.connectionName(model.targetConfig)))
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red.opacity(0.45)))
    }

    // MARK: report

    private func report(_ r: MongoCollectionCopy.Result, dropError: String?, dropped: Bool) -> some View {
        let lines = model.reportLines(r)
        let ok: Bool = { if case .finished = r.ending { return true }; return false }()
        let decided: Bool = { if case .dropped = model.step { return true }; return false }()
        return VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(verbatim: ok ? L("Copy complete.") : failureTitle(r)).font(.title3.weight(.semibold))
            } icon: {
                Image(systemName: ok ? "checkmark.circle.fill" : "xmark.octagon.fill").foregroundStyle(ok ? .green : .red)
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                Text(verbatim: l).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if dropped {
                Label { Text(verbatim: String(format: L("Dropped %@."), model.targetPhrase)) } icon: { Image(systemName: "trash").foregroundStyle(.secondary) }
            } else if let e = dropError {
                Label { Text(verbatim: e) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !ok && r.created && !decided {
                partialChoice(r)
            } else {
                HStack {
                    Button("Copy Report") { copyToPasteboard(([model.title] + lines).joined(separator: "\n")) }
                    Spacer()
                    Button("Done") { close() }.primaryAction()
                }
            }
        }
    }

    /// A copy that stopped half way: keep what was created, or drop it (only it).
    private func partialChoice(_ r: MongoCollectionCopy.Result) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(verbatim: String(format: L("Keep the partial copy, or drop it? Dropping removes only %@, which this copy created."), model.targetPhrase))
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Copy Report") { copyToPasteboard(([model.title] + model.reportLines(r)).joined(separator: "\n")) }
                Spacer()
                Button(String(format: L("Drop %@"), model.name), role: .destructive) { model.dropPartial(r) }
                Button("Keep It") { close() }.primaryAction()
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.45)))
    }

    private func failureTitle(_ r: MongoCollectionCopy.Result) -> String {
        if case .cancelled = r.ending { return L("Copy cancelled.") }
        return L("The copy failed.")
    }
}

/// The running copy: the phase, documents copied of the estimate, Cancel.
private struct CollectionCopyProgress: View {
    let model: CollectionCopyController

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let s = model.counters.snapshot()
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: s.phase.isEmpty ? L("Starting…") : s.phase)
                if s.rowsEstimate > 0 {
                    ProgressView(value: min(1, Double(s.rows) / Double(s.rowsEstimate)))
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
                Text(verbatim: counts(s)).monospacedDigit().foregroundStyle(.secondary)
                Text(verbatim: String(format: L("Into %@"), model.targetPhrase)).font(.callout).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
                HStack {
                    Text("Cancel stops between batches; then you choose whether to keep what was copied.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(s.cancelled ? L("Cancelling…") : L("Cancel")) { model.counters.cancel() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(s.cancelled)
                }
            }
        }
    }

    private func counts(_ s: BackupCounters.Snapshot) -> String {
        var parts: [String] = []
        if s.rowsEstimate > 0 {
            parts.append(String(format: L("%@ of about %@ documents"), s.rows.grouped, s.rowsEstimate.grouped))
        } else {
            parts.append(String(format: L("%@ documents"), s.rows.grouped))
        }
        parts.append(String(format: L("%@ copied"), formatBytes(s.bytes)))
        return parts.joined(separator: " · ")
    }
}
