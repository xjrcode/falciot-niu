import SwiftUI
import AppKit

/// One open database of a connection's window: a database (PostgreSQL, MySQL, MariaDB, SQL Server, MongoDB), a
/// dataset (BigQuery), a numbered database (Redis, "db3"), or the one file (SQLite, CSV). Several can be open at once,
/// each a section of the sidebar with its own tables, schema, completion catalog, staged changes and tabs; a tab stays
/// bound to the space it was opened in (`WorkspaceTab.spaceID`).
///
/// Where the engine keeps a "current database" on the connection, each space has a connection of its own, so nothing
/// depends on which database a shared connection was last switched to:
/// - PostgreSQL, MySQL, MariaDB, SQL Server: one driver connection per open database (`config.database`).
/// - Redis: one per open database index (`SELECT` at connect).
/// - BigQuery: one per open dataset, its queries sent with that `defaultDataset`.
/// - MongoDB: the window's one connection for all of them (every command names its database).
/// - SQLite, CSV: one space.
/// The first space opened on the window's own connection uses it (`isPrimary`); the others share its SSH tunnel.
@Observable @MainActor
final class DatabaseSpace: Identifiable {
    enum State: Equatable { case connecting, ready, failed(String) }

    let id = UUID()
    /// The database, dataset, "dbN", or the file's database. Empty only for the window's own connection before it is
    /// bound to a database (MySQL connected without one, BigQuery's project-level connection).
    private(set) var name: String
    let session: DBSession
    /// This space made `session` and closes it with itself.
    let ownsSession: Bool
    /// The space of the window's own connection (`WorkspaceModel.session`): never removed, only hidden when closed.
    let isPrimary: Bool
    @ObservationIgnored weak var workspace: WorkspaceModel?
    /// Shown as a section; false only for the primary space while no database is open on it.
    var isOpen: Bool
    var state: State
    var schemas: [String] = []
    var currentSchema: String?
    var items: [TableRef] = [] { didSet { sortObjects() } }
    /// Functions and procedures of the current schema (empty for engines whose driver reads none).
    var routines: [RoutineRef] = [] { didSet { sortObjects() } }
    /// `items` and `routines` in one alphabetical list (the sidebar with Group objects by type off), sorted when a
    /// listing arrives rather than in the sidebar's body on every redraw (thousands of tables per database).
    private(set) var sortedObjects: [FlatObject] = []
    /// PostgreSQL: list the functions that extensions own too (off: only the database's own).
    var showExtensionRoutines = false
    /// A listing of the objects is running (any of them, when a reload starts while one runs).
    var loadingItems = false
    /// The objects were read at least once: an empty list then means there are none.
    var itemsLoaded = false
    /// Why the last listing failed (shown in place with Retry), nil once one succeeds.
    var itemsError: String?
    @ObservationIgnored private var itemsInFlight = 0
    @ObservationIgnored private var itemsGeneration = 0
    /// Tables and columns of this database, for completion (read in the background; a failure keeps the previous).
    var catalog = SchemaCatalog.empty
    @ObservationIgnored private var catalogGeneration = 0
    /// Changes prepared for this database's functions, sequences, enum types and table structure (and, on the primary
    /// space, for roles, users and replication slots), waiting in Review Changes.
    let staged = StagedChanges()
    /// Redis: the Bull queues of this database.
    var queues: [BullQueueInfo] = []

    /// A queue's tab read new counts (after a refresh, or a job removed, retried or added) or paused it: the
    /// sidebar's row shows them without the queues being listed again.
    func updateQueue(_ info: BullQueueInfo) {
        guard let i = queues.firstIndex(where: { $0.id == info.id }), queues[i] != info else { return }
        queues[i] = info
    }

    init(name: String, session: DBSession, ownsSession: Bool, isPrimary: Bool, isOpen: Bool, workspace: WorkspaceModel?) {
        self.name = name
        self.session = session
        self.ownsSession = ownsSession
        self.isPrimary = isPrimary
        self.isOpen = isOpen
        self.workspace = workspace
        state = ownsSession && !isPrimary ? .connecting : .ready
        staged.onSaved = { [weak self] in self?.stagedSaved() }
    }

    var kind: DBKind { session.config.kind }

    private func sortObjects() {
        sortedObjects = FlatObject.sorted(items: items, routines: routines)
    }

    /// What tab models read as "the database" (links, grants, history).
    var currentDatabase: String { name }
    /// The connection's databases (or datasets), for pickers in tabs.
    var databases: [String] { workspace?.databases ?? [] }

    /// Review Changes is the window's: one sheet for every open database.
    var reviewing: Bool {
        get { workspace?.reviewing ?? false }
        set { workspace?.reviewing = newValue }
    }

    func openQueryTab(_ text: String = "") { workspace?.openQueryTab(text, in: self) }

    /// The sidebar and catalog of this database read again (after a restore, or a statement that changed objects).
    func refreshObjects(reloadServerTabs: Bool = false) { workspace?.refreshObjects(in: self, reloadServerTabs: reloadServerTabs) }

    /// Binds the primary space to a database (MySQL connected without one: `USE` made it current).
    func rename(_ new: String) { name = new }

    /// Key of a tab or sidebar row of this space: `<space id>|<local key>`.
    func key(_ local: String) -> String { WorkspaceTab.key(local, space: id) }

    /// Connects its own session (not the window's: that one is connected by the workspace).
    func connect() async {
        if ownsSession && !isPrimary {
            state = .connecting
            do { try await session.connect() } catch {
                state = .failed(error.localizedDescription)
                return
            }
        }
        state = .ready
        await load()
    }

    func load() async {
        // Counted from before the schemas are read, so "loaded" is never seen between the two reads.
        beginLoading()
        defer { endLoading() }
        await loadSchemas()
        await loadItems()
        loadCatalog()
    }

    // Driver state is written on the session queue, so it is read inside `session.perform` only.

    func loadSchemas() async {
        if case .api(let d) = session.backend {
            // The companies are the schemas of every API family; the connection's own company first, else the first.
            let list = (try? await session.perform { try d.companies() }) ?? []
            schemas = list.map(\.schema)
            let preferred = session.config.opt(BusinessCentralDriver.companyOption)
            if currentSchema == nil || !schemas.contains(currentSchema!) {
                currentSchema = schemas.contains(preferred) ? preferred : schemas.first
            }
            return
        }
        guard case .sql(let d) = session.backend else { return }
        if kind == .bigquery {
            // The dataset is the space: its tables, nothing else.
            schemas = [name]
            currentSchema = name
            return
        }
        let sch = (try? await session.perform { try d.schemas() }) ?? []
        schemas = sch
        if currentSchema == nil || !sch.contains(currentSchema!) { currentSchema = sch.first }
    }

    private func beginLoading() { itemsInFlight += 1; loadingItems = true }
    private func endLoading() { itemsInFlight -= 1; if itemsInFlight <= 0 { itemsInFlight = 0; loadingItems = false } }

    /// The listing finished: only the latest one started is applied (an older one that ends later is dropped).
    private func applied(_ generation: Int, _ result: Result<[TableRef], Error>) {
        guard generation == itemsGeneration else { return }
        switch result {
        case .success(let list): items = list; itemsLoaded = true; itemsError = nil
        case .failure(let e): itemsError = e.localizedDescription
        }
    }

    /// Reads the objects again unless a listing is running: a database row clicked or opened in the sidebar while its
    /// list is empty, or failed.
    func loadItemsIfNeeded() {
        // Redis lists no objects (its queues are found by a full SCAN): only a listing missing or failed is read again.
        let redis: Bool = { if case .redis = session.backend { return true }; return false }()
        guard state == .ready, !loadingItems, itemsError != nil || !itemsLoaded || (items.isEmpty && !redis) else { return }
        Task { await loadItems() }
    }

    func loadItems() async {
        beginLoading()
        defer { endLoading() }
        itemsGeneration += 1
        let generation = itemsGeneration
        switch session.backend {
        case .sql(let d):
            let schema = currentSchema, ext = showExtensionRoutines
            do { applied(generation, .success(try await session.perform { try d.tables(schema: schema) })) } catch { applied(generation, .failure(error)) }
            // A role that may not read them gets no Functions folder; the reason is in the log.
            routines = (try? await session.perform { try d.routines(schema: schema, includeExtensions: ext) }) ?? []
        case .mongo(let d):
            let db = name
            // Not bound to a database yet: nothing to list (it is listed once it is).
            guard !db.isEmpty else { return }
            do {
                let cols = try await session.perform { try d.listCollections(db: db) }
                applied(generation, .success(cols.map { TableRef(schema: db, name: $0.name, kind: $0.type == "view" ? .view : ($0.name.hasPrefix("system.") ? .system : .collection)) }))
            } catch { applied(generation, .failure(error)) }
        case .api(let d):
            let db = name
            guard !db.isEmpty else { return }
            do { applied(generation, .success(try await session.perform { try d.tables(db) })) } catch { applied(generation, .failure(error)) }
        case .redis(let d):
            let prefixes = workspace?.queuePrefixes ?? ["bull"]
            let service = BullService(redis: d)
            // A failed discovery shows in place with Retry (it used to leave the queues out without a word).
            do {
                let found = try await session.perform { try service.discoverQueues(prefixes: prefixes) }
                if generation == itemsGeneration { queues = found; itemsLoaded = true; itemsError = nil }
            } catch {
                if generation == itemsGeneration { itemsError = error.localizedDescription }
            }
        }
    }

    /// Reads the schema catalog for completion, on this space's session (logged as the app's own query).
    func loadCatalog() {
        if case .api(let d) = session.backend {
            // Business Central: the `$metadata`'s tables, columns and relations (Global SQL's blocks).
            catalogGeneration += 1
            let generation = catalogGeneration, db = name
            Task {
                guard let c = try? await session.perform(origin: .app, { try d.schemaCatalog(db) }) else { return }
                if generation == catalogGeneration { catalog = c; columnsAsked = [] }
            }
            return
        }
        guard case .sql(let d) = session.backend else { return }
        catalogGeneration += 1
        let generation = catalogGeneration, schema = currentSchema
        Task {
            guard let c = try? await session.perform(origin: .app, { try SchemaLoader.load(d, currentSchema: schema) }) else { return }
            if generation == catalogGeneration { catalog = c; columnsAsked = [] }
        }
    }

    @ObservationIgnored private var columnsAsked: Set<String> = []

    /// Engines whose catalog lists tables without their columns (Pawrly, BigQuery: one request per table): the columns
    /// of the tables `text` names, read once each in the background when completion first meets them; the next
    /// keystroke offers them.
    func fillColumns(named text: String) {
        guard case .sql(let d) = session.backend, d is PawrlyDriver || d.dialect == .bigquery else { return }
        let key = { (t: TableRef) in (t.schema ?? "") + "\u{1f}" + t.name }
        let refs = catalog.tablesWithoutColumns(named: text).filter { !columnsAsked.contains(key($0)) }.prefix(8)
        guard !refs.isEmpty else { return }
        for r in refs { columnsAsked.insert(key(r)) }
        let generation = catalogGeneration
        Task {
            guard let found = try? await session.perform(origin: .app, {
                refs.map { r in (r, (try? d.columns(of: r))?.map(\.name) ?? []) }
            }), generation == catalogGeneration else { return }
            for (r, cols) in found { catalog.setColumns(cols, of: r) }
        }
    }

    func switchSchema(_ s: String) {
        currentSchema = s
        Task { await loadItems() }
        for t in workspace?.tabs(of: self) ?? [] {
            switch t.content {
            case .sequences(let m): m.reload()
            case .enumTypes(let m): m.reload()
            case .schemaMap(let m): m.reload()
            // An API's tables are the company's: they read the new company's rows.
            case .table(let m) where m.api != nil: m.switchCompany(s)
            default: break
            }
        }
    }

    func setShowExtensionRoutines(_ on: Bool) {
        showExtensionRoutines = on
        Task { await loadItems() }
    }

    /// Prepares DROP of a function or procedure for Review Changes.
    func stageDropRoutine(_ r: RoutineRef) {
        guard let d = session.sql else { return }
        staged.stage(key: "routine.drop:" + r.id, subject: "routine:" + r.id, label: r.signature, icon: r.icon, scope: .database,
                     RoutineSQL.drop(r, dialect: d.dialect))
    }

    /// After a save that kept staged changes: what shows them reads the server again.
    private func stagedSaved() {
        Task {
            await loadItems()
            loadCatalog()
            guard let ws = workspace else { return }
            let ids = Set(routines.map(\.id))
            // A routine of the schema on screen that is gone (dropped) closes its tab.
            ws.tabs.removeAll { t in
                guard t.spaceID == id, case .routine(let m) = t.content else { return false }
                return m.routine.schema == currentSchema && !ids.contains(m.routine.id)
            }
            if !ws.tabs.contains(where: { $0.id == ws.selectedTab }) { ws.selectedTab = ws.tabs.last?.id }
            for t in ws.tabs(of: self) {
                switch t.content {
                case .roles(let m): m.reload()
                case .slots(let m): m.reload()
                case .sequences(let m): m.reload()
                case .enumTypes(let m): m.reload()
                // A table's structure may have changed (triggers, sequences, enum values): read it again.
                case .table(let m): m.structureChanged(); if m.mode != .structure { m.loadEnumLabels() }
                default: break
                }
            }
            // A Roles tab shows the privileges of every database, and stages a database's grants with it.
            for t in ws.tabs where t.spaceID != id { if case .roles(let m) = t.content { m.reload() } }
        }
    }

    /// The changes of this database: its table tabs', its collection tabs' and its staged ones, each marked with the space.
    var pendingSources: [PendingSource] {
        (workspace?.tabs(of: self) ?? []).compactMap { t -> PendingSource? in
            switch t.content {
            case .table(let m): return m
            case .mongoCollection(let m): return m
            // Edits made in a query result's Row panel.
            case .query(let m): return m
            default: return nil
            }
        } + [staged]
    }
}

/// One object of the alphabetical list (Group objects by type off): a table, view or collection, or a routine.
enum FlatObject: Identifiable {
    case table(TableRef)
    case routine(RoutineRef)

    var id: String {
        switch self {
        case .table(let t): return "t:" + t.id
        case .routine(let r): return "r:" + r.id
        }
    }
    var name: String {
        switch self {
        case .table(let t): return t.name
        case .routine(let r): return r.name
        }
    }

    static func sorted(items: [TableRef], routines: [RoutineRef]) -> [FlatObject] {
        (items.map(FlatObject.table) + routines.map(FlatObject.routine)).sorted(by: order)
    }

    /// By name as Finder sorts (case and digits as a person reads them), then by kind and signature.
    static func order(_ a: FlatObject, _ b: FlatObject) -> Bool {
        switch a.name.localizedStandardCompare(b.name) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return a.id < b.id
        }
    }
}
