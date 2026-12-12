import SwiftUI
import AppKit

// Back Up… and Restore… of a connection: the sheet that sets them up (engine, file, database), shows the progress with
// a Cancel button, and the final report. The work itself is `BackupJob` (Core/Backup), with sessions of its own.

@Observable @MainActor
final class BackupController: Identifiable {
    enum Mode { case backup, restore }
    enum Step { case setup, running, done(JobResult) }

    let id = UUID()
    let mode: Mode
    /// The connection as its session has it (passwords included: they never leave the app).
    let config: ConnectionConfig
    @ObservationIgnored weak var workspace: DatabaseSpace?
    let databases: [String]
    var database: String
    var engine: BackupEngine = .builtIn
    var gzip = true
    /// The folder set in the sheet, searched before PATH (kept in the settings).
    var toolFolder: String
    @ObservationIgnored var onToolFolderChange: ((String) -> Void)?
    /// A program set for one tool (by its name: `pg_dump`…), kept in the settings. It comes before the folder and the
    /// search.
    var toolPaths: [String: String] = [:]
    @ObservationIgnored var onToolPathsChange: (([String: String]) -> Void)?
    /// Why a program set for a tool can't be used.
    var toolErrors: [DumpTools.Tool: String] = [:]
    /// The tools found for this connection and file, in order of preference, with their versions.
    var tools: [DumpTools.Found] = []
    var toolsSearched = false
    var serverMajor: Int?
    var serverIsMariaDB = false
    var step: Step = .setup
    let counters = BackupCounters()
    var target: URL?

    // Restore
    var file: URL?
    var fileKind: BackupFileKind = .unknown
    var header = BackupHeader()
    var fileSize: Int64 = 0
    var newDatabase = false
    var newName = ""
    var inspection: BackupInspect.Target?
    var inspectionError: String?
    var inspecting = false
    @ObservationIgnored private var inspectGeneration = 0
    var dropExisting = false
    var askConfirmation = false
    /// psql commands found in the file (`PsqlScan`): the restore waits for the person's choice.
    var clientCommands: [PsqlScan.Finding] = []
    /// The database the Production confirmation was ticked for: choosing another target takes the tick away.
    private var productionAcceptedFor: String?
    /// The connection is tagged Production and the person ticked the confirmation that names this target.
    var productionAccepted: Bool {
        get { productionAcceptedFor != nil && productionAcceptedFor == databaseLabel }
        set { productionAcceptedFor = newValue ? databaseLabel : nil }
    }
    /// Screenshot mode: the state is set by hand, nothing is searched or read.
    @ObservationIgnored var screenshot = false

    init(mode: Mode, config: ConnectionConfig, databases: [String], database: String, toolFolder: String, workspace: DatabaseSpace?) {
        self.mode = mode
        self.config = config
        self.databases = databases
        self.database = database
        self.toolFolder = toolFolder
        self.workspace = workspace
    }

    var kind: DBKind { config.kind }
    var hasDatabases: Bool { kind != .sqlite }
    /// What the file name and the report call the database.
    var databaseLabel: String {
        if kind == .sqlite { return URL(fileURLWithPath: config.filePath).deletingPathExtension().lastPathComponent }
        return mode == .restore && newDatabase ? newName.trimmingCharacters(in: .whitespaces) : database
    }
    var toolsWanted: [DumpTools.Tool] {
        mode == .backup ? DumpTools.backupTools(kind) : DumpTools.restoreTools(kind, file: fileKind)
    }
    var tool: DumpTools.Found? { tools.first }
    var canCompress: Bool { BackupSupport.canCompress(kind: kind, engine: engine) }
    var isRunning: Bool { if case .running = step { return true }; return false }

    // MARK: tools

    func appeared() {
        guard !screenshot else { return }
        searchTools()
        readServerVersion()
        if mode == .restore { inspect() }
    }

    func searchTools() {
        guard !screenshot else { return }
        let wanted = toolsWanted, folder = toolFolder, paths = toolPaths
        toolsSearched = false
        Task {
            // Each tool found is run (`--version`, up to 5 s): on a thread of its own, not on the concurrency pool.
            let resolved = await onBlockingThread {
                wanted.map { t in (t, DumpTools.resolve(t, explicit: paths[t.rawValue], userFolder: folder)) }
            }
            guard wanted == toolsWanted, paths == toolPaths else { return }
            tools = resolved.compactMap(\.1.found)
            toolErrors = Dictionary(resolved.compactMap { t, r in r.error.map { (t, $0) } }, uniquingKeysWith: { a, _ in a })
            toolsSearched = true
        }
    }

    /// Sets (or, empty, clears) the program used as `tool`, keeps it in the settings and looks again.
    func setToolPath(_ tool: DumpTools.Tool, _ path: String) {
        let p = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (toolPaths[tool.rawValue] ?? "") != p else { return }
        toolPaths[tool.rawValue] = p.isEmpty ? nil : p
        onToolPathsChange?(toolPaths)
        searchTools()
    }

    func chooseToolPath(_ tool: DumpTools.Tool) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = true
        panel.prompt = L("Use This Program")
        panel.message = String(format: L("The %@ program to use."), tool.rawValue)
        if let p = toolPaths[tool.rawValue] { panel.directoryURL = URL(fileURLWithPath: (p as NSString).deletingLastPathComponent) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        setToolPath(tool, url.path)
    }

    func chooseToolFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = L("Use This Folder")
        panel.message = L("The folder with pg_dump, mysqldump, mongodump and their partners.")
        if !toolFolder.isEmpty { panel.directoryURL = URL(fileURLWithPath: (toolFolder as NSString).expandingTildeInPath) }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        toolFolder = url.path
        onToolFolderChange?(url.path)
        searchTools()
    }

    private func readServerVersion() {
        guard let ws = workspace, case .sql(let d) = ws.session.backend else { return }
        Task {
            if let pg = d as? PostgresDriver {
                if let n = try? await ws.session.perform(origin: .app, { try pg.serverVersionNumber() }) { serverMajor = n / 10000 }
            } else if let my = d as? MySQLDriver {
                let v = (try? await ws.session.perform(origin: .app) { my.serverVersion }) ?? ""
                serverMajor = Int(v.prefix { $0.isNumber })
                serverIsMariaDB = kind == .mariadb || v.contains("MariaDB")
            }
        }
    }

    var versionWarning: String? {
        guard engine == .tool, let t = tool else { return nil }
        return DumpTools.versionWarning(t, kind: kind, serverMajor: serverMajor, serverIsMariaDB: serverIsMariaDB)
    }

    /// Why the official tool can't be used here, or nil.
    var toolUnavailable: String? {
        if mode == .restore {
            if file == nil { return L("Choose a file first.") }
            if let issue = BackupSupport.restoreIssue(kind: kind, file: fileKind, engine: .tool) { return issue }
        } else if kind == .sqlite {
            return L("SQLite needs no tool: the built-in engine copies the file.")
        }
        if !toolsSearched { return L("Looking for it…") }
        if tool == nil, let e = toolsWanted.compactMap({ toolErrors[$0] }).first { return e }
        if tool == nil {
            return String(format: L("%@ is not on this Mac. Searched: the folder below, PATH, Homebrew (also its libpq and mysql-client), /usr/local/bin and Postgres.app."),
                          toolsWanted.map(\.rawValue).joined(separator: L(" or ")))
        }
        return nil
    }

    /// The official tool would do for this connection and file (found or not): then its folder can be chosen.
    var toolCouldRun: Bool {
        if kind == .sqlite { return false }
        if mode == .restore { return file != nil && BackupSupport.restoreIssue(kind: kind, file: fileKind, engine: .tool) == nil }
        return true
    }

    var builtInUnavailable: String? {
        guard mode == .restore, file != nil else { return nil }
        return BackupSupport.restoreIssue(kind: kind, file: fileKind, engine: .builtIn)
    }

    // MARK: backup

    func chooseDestination() {
        let ext = BackupSupport.fileExtension(kind: kind, engine: engine, gzip: gzip && canCompress)
        let panel = NSSavePanel()
        panel.nameFieldStringValue = BackupNaming.defaultName(connection: config.name.isEmpty ? kind.title : config.name, database: databaseLabel, ext: ext)
        panel.canCreateDirectories = true
        panel.isExtensionHidden = false
        panel.message = String(format: L("Back up %@ to:"), databaseLabel)
        guard panel.runModal() == .OK, let url = panel.url else { return }
        runBackup(to: url)
    }

    func runBackup(to url: URL) {
        target = url
        step = .running
        let req = BackupRequest(config: config, database: kind == .sqlite ? "" : database, engine: engine, tool: engine == .tool ? tool : nil,
                                gzip: gzip && canCompress, target: url)
        let counters = counters
        Task {
            let r = await BackupJob.backup(req, counters: counters)
            step = .done(r)
        }
    }

    // MARK: restore

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = L("A backup made by Niu, pg_dump (custom format), mysqldump, mongodump (archive) or a SQLite file.")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        load(url)
    }

    func load(_ url: URL) {
        file = url
        fileKind = BackupFileKind.recognise(BackupSource.peek(url)?.bytes ?? [])
        header = BackupHeader.read(url)
        fileSize = ((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.int64Value ?? 0
        engine = BackupSupport.restoreIssue(kind: kind, file: fileKind, engine: .builtIn) == nil ? .builtIn : .tool
        dropExisting = false
        searchTools()
    }

    /// Reads what the chosen database holds (a session of its own), to say what the restore would collide with.
    func inspect() {
        guard mode == .restore, !screenshot else { return }
        inspectGeneration += 1
        let generation = inspectGeneration
        inspection = nil
        inspectionError = nil
        guard !newDatabase else { inspecting = false; return }
        let c = config, db = kind == .sqlite ? "" : database
        inspecting = true
        Task {
            do {
                let t = try await BackupInspect.read(c, database: db)
                if generation == inspectGeneration { inspection = t }
            } catch {
                if generation == inspectGeneration { inspectionError = error.localizedDescription }
            }
            if generation == inspectGeneration { inspecting = false }
        }
    }

    /// The objects of the file that the database has already (files that list them).
    var collisions: [String]? {
        guard let i = inspection, let objects = header.objects else { return nil }
        return i.collisions(with: objects)
    }

    /// Whether “Drop them first” means something for this file.
    var canDrop: Bool {
        switch fileKind {
        case .niuSQL, .niuMongo, .pgCustom, .mongoArchive: return true
        default: return false
        }
    }

    var productionWarning: String? { mode == .restore ? BackupSupport.productionWarning(config, database: databaseLabel) : nil }

    var restoreBlocker: String? {
        if let r = BackupSupport.restoreRefusal(config) { return r }
        if productionWarning != nil && !productionAccepted { return L("Tick the Production confirmation to restore.") }
        guard file != nil else { return L("Choose a backup file.") }
        if let i = BackupSupport.restoreIssue(kind: kind, file: fileKind, engine: engine) { return i }
        if engine == .tool, tool == nil { return toolUnavailable }
        if newDatabase {
            let n = newName.trimmingCharacters(in: .whitespaces)
            if n.isEmpty { return L("Type a name for the new database.") }
            if databases.contains(n) { return L("A database with that name exists: choose it in the list instead.") }
        }
        return nil
    }

    /// What the restore does to what is there, in plain words (also the confirmation's text).
    var consequence: String? {
        if newDatabase { return nil }
        switch fileKind {
        case .sqliteFile:
            return L("The whole database file is replaced by the backup: everything it holds now is lost.")
        case .niuSQL, .niuMongo:
            guard let c = collisions else {
                return dropExisting ? L("The objects of the file that exist there are dropped and created again, with their data. Nothing else is touched.")
                                    : L("If an object of the file exists there already, the restore stops at it.")
            }
            if c.isEmpty { return L("None of the file's objects is there yet: they are added and nothing is dropped.") }
            let list = Self.shortList(c)
            return dropExisting
                ? String(format: L("%d objects of the file exist there and are dropped and created again, with their data: %@. Nothing else is touched."), c.count, list)
                : String(format: L("%d objects of the file exist there already (%@): the restore stops at the first one. Tick “Drop them first” to replace them."), c.count, list)
        case .pgCustom:
            return dropExisting ? L("pg_restore drops each object of the archive that exists (--clean --if-exists) and creates it again.")
                                : L("pg_restore stops at the first object of the archive that exists already.")
        case .mongoArchive:
            return dropExisting ? L("mongorestore drops each collection of the archive before restoring it (--drop).")
                                : L("mongorestore adds the documents to the collections that exist; a document whose _id is there already is skipped and reported.")
        case .foreignSQL:
            return L("Niu can't tell what this file creates or drops: its statements run as they are written, DROP statements included.")
        case .unknown:
            return nil
        }
    }

    /// A number in the app's language (Settings may differ from the system's).
    nonisolated static func number(_ v: Double, decimals: Int) -> String {
        let f = NumberFormatter()
        f.locale = Localization.locale
        f.numberStyle = .decimal
        f.minimumFractionDigits = decimals
        f.maximumFractionDigits = decimals
        return f.string(from: NSNumber(value: v)) ?? String(v)
    }

    static func shortList(_ names: [String]) -> String {
        let shown = names.prefix(6).joined(separator: ", ")
        return names.count > 6 ? shown + " " + String(format: L("and %d more"), names.count - 6) : shown
    }

    var targetIsEmpty: Bool { inspection?.isEmpty == true }

    func restoreClicked() {
        if newDatabase || targetIsEmpty { runRestore() } else { askConfirmation = true }
    }

    var confirmationMessage: String {
        var parts: [String] = []
        if kind == .sqlite {
            parts.append(String(format: L("%@ is not empty."), databaseLabel))
        } else if let i = inspection {
            parts.append(String(format: L("%@ is not empty: %d tables, %d views and %d other objects."), databaseLabel, i.tables, i.views, i.others))
        } else {
            parts.append(String(format: L("Niu couldn't read what %@ holds."), databaseLabel))
        }
        if let c = consequence { parts.append(c) }
        parts.append(BackupSupport.restoreAtomicity(kind: kind, file: fileKind, engine: engine))
        return parts.joined(separator: "\n\n")
    }

    func runRestore(allowClientCommands: Bool = false) {
        guard let file else { return }
        step = .running
        clientCommands = []
        let db = kind == .sqlite ? "" : (newDatabase ? newName.trimmingCharacters(in: .whitespaces) : database)
        let req = RestoreRequest(config: config, database: db, createDatabase: newDatabase && kind != .mongo, file: file, fileKind: fileKind,
                                 engine: engine, tool: engine == .tool ? tool : nil, dropExisting: dropExisting && canDrop,
                                 allowClientCommands: allowClientCommands)
        let counters = counters
        Task {
            let r = await BackupJob.restore(req, counters: counters)
            // Nothing was done: the file has psql commands, and the person decides.
            if !r.clientCommands.isEmpty {
                clientCommands = r.clientCommands
                step = .setup
                return
            }
            step = .done(r)
            workspace?.refreshObjects()
        }
    }

    // MARK: report

    /// The final report, one line each.
    func reportLines(_ r: JobResult) -> [String] {
        var out: [String] = []
        let seconds = Self.number(r.seconds, decimals: 1)
        switch (mode, r.ending) {
        case (.backup, .finished):
            let rep = r.report
            if kind == .mongo {
                out.append(String(format: L("%d collections, %d views, %d indexes and %@ documents."), rep.collections, rep.views, rep.indexes, rep.documents.grouped))
            } else if engine == .builtIn {
                out.append(String(format: L("%d tables with %@ rows, %d views, %d functions and procedures, %d triggers, %d sequences."),
                                  rep.tables, rep.rows.grouped, rep.views, rep.functions, rep.triggers, rep.sequences))
            }
            out.append(String(format: L("%@ written to %@ in %@ s."), formatBytes(r.fileBytes), target?.lastPathComponent ?? "", seconds))
            for n in rep.notCarried { out.append(String(format: L("Not carried: %@."), n)) }
        case (.restore, .finished):
            if kind == .mongo && engine == .builtIn {
                out.append(String(format: L("%d collections, %d views, %d indexes and %@ documents restored in %@ s."),
                                  r.report.collections, r.report.views, r.report.indexes, r.documents.grouped, seconds))
                if r.failedDocuments > 0 { out.append(String(format: L("%d documents failed. The first: %@"), r.failedDocuments, r.firstFailure ?? "")) }
            } else if engine == .builtIn && fileKind != .sqliteFile {
                out.append(String(format: L("%@ statements run in %@ s."), r.statements.grouped, seconds))
                if r.skippedDrops > 0 { out.append(String(format: L("%d DROP statements of the file were skipped (“Drop them first” was off)."), r.skippedDrops)) }
            } else {
                out.append(String(format: L("Restored in %@ s."), seconds))
            }
        case (_, .cancelled):
            out.append(mode == .backup ? L("Cancelled. No backup file was written.")
                       : r.transactional || fileKind == .sqliteFile ? L("Cancelled. Everything was undone: the database is as it was.")
                       : L("Cancelled. What was restored before stays."))
        case (_, .failed(let m)):
            if let line = r.errorLine { out.append(String(format: L("Stopped at line %d of the file:"), line)) }
            out.append(m)
            if mode == .restore {
                if r.statements > 0 && engine == .builtIn { out.append(String(format: L("%@ statements had run."), r.statements.grouped)) }
                if r.rolledBack { out.append(L("Everything was undone: the database is as it was.")) }
                else if engine == .builtIn && !r.transactional && r.statements > 0 { out.append(L("What ran before the error stays.")) }
            } else {
                out.append(L("No backup file was written."))
            }
        }
        return out
    }
}

/// One tool's own program: a path typed or pasted (Return uses it) or chosen, what is used now and its version, or
/// why the path set can't be used.
private struct ToolPathRow: View {
    let model: BackupController
    let tool: DumpTools.Tool
    @State private var text = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(verbatim: tool.rawValue).font(.caption.monospaced()).frame(width: 90, alignment: .leading)
                TextField("", text: $text, prompt: Text("Found automatically"))
                    .textFieldStyle(.roundedBorder).font(.caption.monospaced()).controlSize(.small)
                    .onSubmit { model.setToolPath(tool, text) }
                Button("Choose…") { model.chooseToolPath(tool) }.controlSize(.small)
                if model.toolPaths[tool.rawValue] != nil {
                    Button("Clear") { text = ""; model.setToolPath(tool, "") }.controlSize(.small)
                }
            }
            if let e = model.toolErrors[tool] {
                Text(verbatim: e).font(.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            } else if let f = model.tools.first(where: { $0.tool == tool }) {
                Text(verbatim: String(format: L("Using %@ · %@"), f.path, f.version)).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .onAppear { text = model.toolPaths[tool.rawValue] ?? "" }
        .onChange(of: model.toolPaths[tool.rawValue]) { _, v in text = v ?? "" }
    }
}

// MARK: - Sheet

struct BackupSheet: View {
    @Bindable var model: BackupController
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(verbatim: title).font(.headline)
            switch model.step {
            case .setup:
                if model.mode == .backup { backupSetup } else { restoreSetup }
            case .running:
                BackupProgressView(model: model)
            case .done(let r):
                report(r)
            }
        }
        .padding(20)
        .frame(width: 620)
        .interactiveDismissDisabled(model.isRunning)
        .task { model.appeared() }
    }

    private var title: String {
        let name = model.config.name.isEmpty ? model.kind.title : model.config.name
        return model.mode == .backup ? String(format: L("Back Up %@"), name) : String(format: L("Restore into %@"), name)
    }

    // MARK: backup

    @ViewBuilder private var backupSetup: some View {
        if model.hasDatabases && !model.databases.isEmpty {
            HStack(spacing: 10) {
                Text("Database").font(.subheadline.weight(.semibold))
                Picker("Database", selection: $model.database) {
                    ForEach(model.databases, id: \.self) { Text(verbatim: $0).tag($0) }
                }.valuePopUp()
                .labelsHidden().frame(maxWidth: 280)
            }
        } else if model.kind == .sqlite {
            Text(verbatim: model.config.filePath).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
        engines
        Text(verbatim: BackupSupport.fidelity(kind: model.kind, engine: model.engine))
            .font(.callout).fixedSize(horizontal: false, vertical: true)
        if model.canCompress {
            Toggle("Compress the file (gzip)", isOn: $model.gzip)
        }
        HStack {
            Text(verbatim: String(format: L("The file is written as %@, owner-only, and gets its name only when it is complete."),
                                  "." + BackupSupport.fileExtension(kind: model.kind, engine: model.engine, gzip: model.gzip && model.canCompress)))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
            Button("Back Up…") { model.chooseDestination() }
                .primaryAction()
                .disabled(model.engine == .tool && model.tool == nil)
        }
    }

    /// The two engines, one line each; the unavailable one says why.
    @ViewBuilder private var engines: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Engine").font(.subheadline.weight(.semibold))
            EngineRow(selected: model.engine == .builtIn, title: L("Built-in"),
                      detail: L("Niu's own, over this connection: SSH tunnels and TLS work, nothing needs installing."),
                      unavailable: model.builtInUnavailable) { model.engine = .builtIn }
            if model.kind != .sqlite {
                EngineRow(selected: model.engine == .tool, title: toolTitle, detail: model.tool?.path ?? "",
                          unavailable: model.toolUnavailable) { model.engine = .tool }
                if let w = model.versionWarning {
                    Label { Text(verbatim: w) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                        .font(.callout).padding(.leading, 26).fixedSize(horizontal: false, vertical: true)
                }
                if model.toolCouldRun {
                    HStack(spacing: 8) {
                        Text(verbatim: model.toolFolder.isEmpty ? L("Tool folder: none chosen") : String(format: L("Tool folder: %@"), model.toolFolder))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        Button("Choose Folder…") { model.chooseToolFolder() }.controlSize(.small)
                    }
                    .padding(.leading, 26)
                    ForEach(model.toolsWanted, id: \.self) { t in ToolPathRow(model: model, tool: t).padding(.leading, 26) }
                }
            }
        }
    }

    private var toolTitle: String {
        let names = model.toolsWanted.map(\.rawValue)
        let base = L("Official tool")
        if let t = model.tool { return base + " · " + t.version }
        return names.isEmpty ? base : base + " · " + names.joined(separator: L(" or "))
    }

    // MARK: restore

    @ViewBuilder private var restoreSetup: some View {
        if let refusal = BackupSupport.restoreRefusal(model.config) {
            Label { Text(verbatim: refusal) } icon: { Image(systemName: "lock.fill").foregroundStyle(.secondary) }
                .fixedSize(horizontal: false, vertical: true)
            HStack { Spacer(); Button("OK") { close() }.primaryAction() }
        } else {
            fileRow
            if model.file != nil {
                // While the confirmation is up, it carries the target's state and the atomicity sentence; the
                // setup above it does not repeat them.
                Group {
                    targetRow
                    engines
                    if !model.askConfirmation { targetState }
                    if model.canDrop {
                        Toggle(isOn: $model.dropExisting) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Drop them first")
                                Text(verbatim: L("Off: nothing is dropped. On: the objects of the file that exist are dropped before they are created again; nothing else is touched."))
                                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    if !model.askConfirmation {
                        Text(verbatim: BackupSupport.restoreAtomicity(kind: model.kind, file: model.fileKind, engine: model.engine))
                            .font(.callout).fixedSize(horizontal: false, vertical: true)
                    }
                }
                // Fixed while a question is up: the answer is for the file and target shown.
                .disabled(model.askConfirmation || !model.clientCommands.isEmpty)
            }
            if let w = model.productionWarning { productionConfirmation(w) }
            if !model.clientCommands.isEmpty {
                clientCommandsWarning
            } else if model.askConfirmation {
                confirmation
            } else {
                restoreButtons
            }
        }
    }

    /// On a connection tagged Production: what it is, and a tick that must be given before Restore… is enabled.
    private func productionConfirmation(_ warning: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label { Text(verbatim: warning).fontWeight(.semibold) } icon: { Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red) }
                .fixedSize(horizontal: false, vertical: true)
            Toggle(isOn: $model.productionAccepted) {
                Text(verbatim: String(format: L("I want to restore into %@ of %@, tagged Production."), model.databaseLabel,
                                      model.config.name.isEmpty ? model.kind.title : model.config.name))
            }
            .disabled(model.askConfirmation)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red.opacity(0.45)))
    }

    /// The question before restoring into a database that is not empty: what is there, what happens to it.
    private var confirmation: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(verbatim: String(format: L("Restore into %@?"), model.databaseLabel)).font(.headline)
            } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            Text(verbatim: model.confirmationMessage).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Back") { model.askConfirmation = false }.keyboardShortcut(.cancelAction)
                Button(model.dropExisting && model.canDrop ? L("Drop and Restore") : L("Restore"), role: .destructive) {
                    model.askConfirmation = false
                    model.runRestore()
                }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.10)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.orange.opacity(0.45)))
        .accessibilityElement(children: .contain)
    }

    /// The file has psql commands that act on this Mac: which, and a choice whose default is not to run them.
    private var clientCommandsWarning: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label {
                Text("This file has psql commands that run on this Mac").font(.headline)
            } icon: { Image(systemName: "exclamationmark.octagon.fill").foregroundStyle(.red) }
            Text(verbatim: L("psql runs them on this Mac, not in the database: they can run programs, read and write files, or connect to another server. Nothing has been restored. Run them only if you trust where the file comes from."))
                .fixedSize(horizontal: false, vertical: true)
            Text(verbatim: PsqlScan.describe(model.clientCommands))
                .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            if model.clientCommands.count >= 5 {
                Text("Only the first ones are listed.").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Run Them and Restore", role: .destructive) { model.runRestore(allowClientCommands: true) }
                // The default answer, drawn as the default button of every other sheet.
                Button("Cancel") { model.clientCommands = [] }
                    .primaryAction()
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.08)))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.red.opacity(0.45)))
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder private var restoreButtons: some View {
        if BackupSupport.restoreRefusal(model.config) == nil {
            HStack {
                if let b = model.restoreBlocker, model.file != nil {
                    Text(verbatim: b).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
                Button("Cancel") { close() }.keyboardShortcut(.cancelAction)
                Button("Restore…") { model.restoreClicked() }
                    .primaryAction()
                    .disabled(model.restoreBlocker != nil || model.inspecting)
            }
        }
    }

    private var fileRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("File").font(.subheadline.weight(.semibold))
                Text(verbatim: model.file?.lastPathComponent ?? L("None chosen")).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(model.file == nil ? .secondary : .primary)
                if model.fileSize > 0 { Text(verbatim: formatBytes(model.fileSize)).foregroundStyle(.secondary) }
                Spacer()
                Button(model.file == nil ? L("Choose File…") : L("Choose Another…")) { model.chooseFile() }
            }
            if model.file != nil {
                Text(verbatim: fileDescription).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if model.fileKind == .foreignSQL {
                    // What happens to its client commands depends on who runs it.
                    let note = model.engine == .builtIn
                        ? L("Not written by Niu: it runs statement by statement, best effort. psql commands (\\connect, COPY … FROM stdin) and other client commands are refused with their line.")
                        : model.kind == .postgres
                        ? L("Not written by Niu: psql runs it as it is. psql commands in it that act on this Mac are listed before anything runs, and run only if you choose to.")
                        : L("Not written by Niu: the client runs it as it is, with its own commands and LOAD DATA LOCAL turned off.")
                    Label { Text(verbatim: note) }
                        icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                        .font(.callout).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var fileDescription: String {
        let h = model.header
        switch model.fileKind {
        case .niuSQL, .niuMongo:
            var s = String(format: L("Niu backup of %@"), h.source["database"].map { "“\($0)”" } ?? "?")
            if let server = h.source["server"], !server.isEmpty { s += " (\(server))" }
            if let c = h.source["connection"], !c.isEmpty { s += ", " + String(format: L("from the connection %@"), "“\(c)”") }
            if let made = h.source["created"].flatMap({ ISO8601DateFormatter().date(from: $0) }) {
                s += ", " + String(format: L("made %@"), made.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened).locale(Localization.locale)))
            }
            s += "."
            if let o = h.objects { s += " " + String(format: L("It creates %d objects."), o.count) }
            return s
        case .pgCustom: return L("pg_dump archive (custom format).")
        case .mongoArchive: return L("mongodump archive.")
        case .sqliteFile: return L("SQLite database file.")
        case .foreignSQL: return L("SQL text.")
        case .unknown: return L("Not a backup Niu recognises.")
        }
    }

    @ViewBuilder private var targetRow: some View {
        if model.kind == .sqlite {
            HStack {
                Text("Target").font(.subheadline.weight(.semibold))
                Text(verbatim: model.config.filePath).lineLimit(1).truncationMode(.middle).foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                Text("Target").font(.subheadline.weight(.semibold))
                HStack(spacing: 10) {
                    Picker("", selection: Binding(get: { model.newDatabase }, set: { model.newDatabase = $0; model.inspect() })) {
                        Text("The database").tag(false)
                        Text("A new database").tag(true)
                    }
                    .pickerStyle(.radioGroup).labelsHidden().horizontalRadioGroupLayout().fixedSize()
                    if model.newDatabase {
                        TextField("Name", text: $model.newName).frame(maxWidth: 220)
                    } else {
                        Picker("", selection: Binding(get: { model.database }, set: { model.database = $0; model.inspect() })) {
                            ForEach(model.databases, id: \.self) { Text(verbatim: $0).tag($0) }
                        }.valuePopUp()
                        .labelsHidden().frame(maxWidth: 220)
                    }
                }
            }
        }
    }

    @ViewBuilder private var targetState: some View {
        if model.inspecting {
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Looking at what the database holds…").foregroundStyle(.secondary) }
        } else if let e = model.inspectionError {
            Label { Text(verbatim: String(format: L("Couldn't read what the database holds: %@"), e)) } icon: { Image(systemName: "exclamationmark.triangle") }
                .font(.callout).fixedSize(horizontal: false, vertical: true)
        } else if model.newDatabase {
            Text(verbatim: model.kind == .mongo ? L("MongoDB creates the database with its first collection.")
                                                : L("The database is created first (CREATE DATABASE), with the server's defaults."))
                .font(.callout).foregroundStyle(.secondary)
        } else if let i = model.inspection {
            if i.isEmpty && model.kind != .sqlite {
                Label { Text(verbatim: String(format: L("%@ is empty."), model.databaseLabel)) } icon: { Image(systemName: "checkmark.circle").foregroundStyle(.green) }
                    .font(.callout)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Label {
                        Text(verbatim: String(format: L("%@ is not empty: %d tables, %d views and %d other objects."), model.databaseLabel, i.tables, i.views, i.others))
                            .fontWeight(.medium)
                    } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                    if let c = model.consequence {
                        Text(verbatim: c).font(.callout).padding(.leading, 26).fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    // MARK: report

    private func report(_ r: JobResult) -> some View {
        let lines = model.reportLines(r)
        let ok: Bool = { if case .finished = r.ending { return true }; return false }()
        return VStack(alignment: .leading, spacing: 10) {
            Label {
                Text(verbatim: ok ? (model.mode == .backup ? L("Backup complete.") : L("Restore complete.")) : failureTitle(r))
                    .font(.title3.weight(.semibold))
            } icon: {
                Image(systemName: ok ? "checkmark.circle.fill" : "xmark.octagon.fill").foregroundStyle(ok ? .green : .red)
            }
            ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                Text(verbatim: l).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if !r.toolLines.isEmpty && !ok {
                ToolOutput(lines: Array(r.toolLines.suffix(12)))
            }
            HStack {
                Button("Copy Report") { copyToPasteboard(([title] + lines + (ok ? [] : r.toolLines.suffix(12))).joined(separator: "\n")) }
                if ok, model.mode == .backup, let t = model.target {
                    Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([t]) }
                }
                Spacer()
                Button("Done") { close() }.primaryAction()
            }
        }
    }

    private func failureTitle(_ r: JobResult) -> String {
        if case .cancelled = r.ending { return model.mode == .backup ? L("Backup cancelled.") : L("Restore cancelled.") }
        return model.mode == .backup ? L("The backup failed.") : L("The restore failed.")
    }
}

/// One engine: a radio button, its name, a line under it; greyed with its reason when it can't be used.
private struct EngineRow: View {
    let selected: Bool
    let title: String
    let detail: String
    let unavailable: String?
    let choose: () -> Void

    var body: some View {
        Button(action: choose) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Image(systemName: selected && unavailable == nil ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected && unavailable == nil ? Color.paletteText : Color.secondary)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: title).foregroundStyle(unavailable == nil ? Color.primary : Color.secondary)
                    if let u = unavailable {
                        Text(verbatim: u).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    } else if !detail.isEmpty {
                        Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).lineLimit(2).truncationMode(.middle)
                    }
                }
                Spacer(minLength: 0)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(unavailable != nil)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

/// The last lines a tool printed (passwords already taken out).
private struct ToolOutput: View {
    let lines: [String]
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, l in
                    Text(verbatim: l).font(.system(size: 11, design: .monospaced)).lineLimit(2).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(8)
        }
        .defaultScrollAnchor(.bottom)
        .frame(height: 130)
        .background(Color(nsColor: .textBackgroundColor))
        .overlay(RoundedRectangle(cornerRadius: 4).stroke(Color(nsColor: .separatorColor)))
    }
}

/// The running backup or restore: what it is doing, how far, the tool's output, Cancel.
struct BackupProgressView: View {
    let model: BackupController

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let s = model.counters.snapshot()
            VStack(alignment: .leading, spacing: 10) {
                Text(verbatim: s.phase.isEmpty ? L("Starting…") : s.phase)
                if let f = fraction(s) { ProgressView(value: f) } else { ProgressView().progressViewStyle(.linear) }
                Text(verbatim: counts(s)).monospacedDigit().foregroundStyle(.secondary)
                if !s.item.isEmpty {
                    Text(verbatim: s.item).font(.callout).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                }
                if model.engine == .tool { ToolOutput(lines: Array(s.toolLines.suffix(40))) }
                HStack {
                    Text(verbatim: model.mode == .backup ? L("Cancel leaves no file behind.") : BackupSupport.restoreAtomicity(kind: model.kind, file: model.fileKind, engine: model.engine))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button(s.cancelled ? L("Cancelling…") : L("Cancel")) { model.counters.cancel() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(s.cancelled)
                }
            }
        }
    }

    private func fraction(_ s: BackupCounters.Snapshot) -> Double? {
        if model.mode == .restore, s.bytesTotal > 0 { return min(1, Double(s.bytes) / Double(s.bytesTotal)) }
        if model.mode == .backup, s.rowsEstimate > 0 { return min(1, Double(s.rows) / Double(s.rowsEstimate)) }
        return nil
    }

    private func counts(_ s: BackupCounters.Snapshot) -> String {
        var parts: [String] = []
        if model.mode == .backup {
            if s.rowsEstimate > 0 {
                parts.append(String(format: L("%@ of about %@ rows"), s.rows.grouped, s.rowsEstimate.grouped))
            } else if s.rows > 0 {
                parts.append(String(format: L("%@ rows"), s.rows.grouped))
            }
            if s.itemsTotal > 0 { parts.append(String(format: L("%d of %d objects"), s.itemsDone, s.itemsTotal)) }
            parts.append(String(format: L("%@ written"), formatBytes(s.bytes)))
        } else {
            if s.statements > 0 { parts.append(String(format: L("%@ statements"), s.statements.grouped)) }
            if s.rows > 0 { parts.append(String(format: L("%@ documents"), s.rows.grouped)) }
            if s.bytesTotal > 0 { parts.append(String(format: L("%@ of %@ read"), formatBytes(s.bytes), formatBytes(s.bytesTotal))) }
        }
        return parts.joined(separator: " · ")
    }
}

extension BinaryInteger {
    /// The number with the app language's grouping (12.345 in Catalan, 12,345 in English).
    var grouped: String { BackupController.number(Double(self), decimals: 0) }
}
