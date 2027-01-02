import SwiftUI
import AppKit

enum TabContent {
    case table(TableTabModel)
    case query(QueryTabModel)
    case mongoCollection(MongoCollectionModel)
    case mongoShell(MongoShellModel)
    case redisKeys(RedisKeysModel)
    case redisConsole(RedisConsoleModel)
    case queue(BullQueueModel)
    case queueBoard(QueueBoardModel)
    case routine(RoutineTabModel)
    case roles(RolesTabModel)
    case slots(SlotsTabModel)
    case sequences(SequencesTabModel)
    case enumTypes(EnumTypesTabModel)
    /// Global SQL: one query over several open databases (`GlobalSQLTab.swift`).
    case globalSQL(GlobalSQLModel)
    case changes(ChangeHistoryTabModel)
    /// A GraphQL connection's console (`GraphQLConsoleTab.swift`).
    case graphQL(GraphQLConsoleModel)
    /// A database's tables and the relations between them (`SchemaMapTab.swift`).
    case schemaMap(SchemaMapModel)
}

/// Server-level entries of the sidebar, known after connecting.
struct ServerFeatures: Equatable {
    /// Roles (PostgreSQL) or users (MySQL, MariaDB).
    var roles = false
    /// PostgreSQL, when the role can read pg_replication_slots.
    var replicationSlots = false
    /// PostgreSQL: the Sequences and Enum Types rows of the schema on screen.
    var schemaObjects = false
}

struct WorkspaceTab: Identifiable {
    let id = UUID()
    var title: String
    var icon: String
    var content: TabContent
    /// The open database (`DatabaseSpace`) the tab is bound to; nil: the server's (Roles or Users, Replication Slots).
    var spaceID: UUID?
    /// Identity within its database, used to reuse a tab instead of opening the same thing twice ("table:public.orders").
    var localKey: String
    /// Its place among the tabs of every connection, in the order they were opened (or dragged to).
    var place: Int

    @MainActor private static var places = 0

    @MainActor init(title: String, icon: String, content: TabContent, key: String, spaceID: UUID? = nil) {
        self.title = title
        self.icon = icon
        self.content = content
        self.localKey = key
        self.spaceID = spaceID
        Self.places += 1
        place = Self.places
    }

    /// Identity across the window: `<space id>|<local key>` (the sidebar row of the same thing has the same key).
    var key: String { Self.key(localKey, space: spaceID) }

    static func key(_ local: String, space: UUID?) -> String { space.map { $0.uuidString + "|" + local } ?? local }

    /// The space and local key of a key built by `key(_:space:)`.
    static func split(_ key: String) -> (space: UUID?, local: String) {
        guard let bar = key.firstIndex(of: "|"), let id = UUID(uuidString: String(key[..<bar])) else { return (nil, key) }
        return (id, String(key[key.index(after: bar)...]))
    }

    /// A Global SQL tab: it belongs to no connection (`MainModel.gatherGlobalTabs`).
    var isGlobalSQL: Bool { if case .globalSQL = content { return true }; return false }

    /// A queue tab's or the queue board's auto refresh stops (the tab is leaving the window).
    @MainActor func stopAutoRefresh() {
        switch content {
        case .queue(let m): m.stopAutoRefresh()
        case .queueBoard(let m): m.stopAutoRefresh()
        default: break
        }
    }

    /// Unsaved changes of a table tab (for the mark in the tab).
    @MainActor var unsaved: Int {
        switch content {
        case .table(let m): return m.pendingChanges.count
        case .mongoCollection(let m): return m.staging.count
        case .query(let m): return m.pendingChanges.count
        default: return 0
        }
    }
}

/// One connected connection's window state: the connection itself (`session`, used for what is the server's: its
/// list of databases, roles, users, replication slots), the databases open on it (`spaces`, each with its own
/// connection where the engine needs one, see `DatabaseSpace`), the tabs of all of them, the query log and Review
/// Changes.
@Observable @MainActor
final class WorkspaceModel {
    enum State: Equatable { case connecting, ready, failed(String) }

    let session: DBSession
    var state: State = .connecting
    /// The databases of the server (BigQuery: the project's datasets; Redis: "db0"…), each openable as a space.
    var databases: [String] = []
    var features = ServerFeatures()
    var redisDBs: [(index: Int, keys: Int)] = []
    /// The space of `session`: always there, shown while a database is open on it.
    let primary: DatabaseSpace
    /// Every space: the primary first, then the databases opened since, in the order they were opened.
    private(set) var spaces: [DatabaseSpace] = []
    /// The space new query tabs, the footer picker and the menu commands act on: the one of the tab on screen, or the
    /// section last chosen in the sidebar.
    var focusedSpaceID: UUID?
    /// However a tab leaves the list (closed, or removed with its database or table), a queue tab's (or the Bull
    /// board's) auto refresh stops with it.
    var tabs: [WorkspaceTab] = [] {
        didSet {
            let kept = Set(tabs.map(\.id))
            for t in oldValue where !kept.contains(t.id) { t.stopAutoRefresh() }
        }
    }
    var selectedTab: UUID? {
        didSet {
            if let s = activeTab?.spaceID, s != focusedSpaceID { focusedSpaceID = s }
            if let t = selectedTab { onTabShown?(t) }
        }
    }
    /// A tab was selected (the window's ⌃Tab order, see `MainModel.tabMRU`).
    @ObservationIgnored var onTabShown: ((UUID) -> Void)?
    /// The selected tab closes: the tab to show instead, from the window, which may show other connections' tabs too;
    /// nil: this connection's own neighbour.
    @ObservationIgnored var tabAfter: ((UUID) -> UUID?)?
    /// Shows a tab of another connection (`MainModel.showTab`).
    @ObservationIgnored var showOtherTab: ((UUID) -> Void)?
    var sidebarFilter = ""
    var message: String?
    /// An OpenAPI connection's operations that left its document, waiting for Remove or Keep.
    var openAPIRemoval: OpenAPICatalog.Snapshot?
    var reviewingOpenAPI = false

    private func reportOpenAPI(_ snapshot: OpenAPICatalog.Snapshot) {
        if let warning = snapshot.warning { message = warning }
        if !snapshot.modified.isEmpty {
            message = L("OpenAPI definitions changed") + " · " + snapshot.modified.prefix(8).map(\.path).joined(separator: ", ")
        }
        openAPIRemoval = snapshot.removed.isEmpty ? nil : snapshot
        reviewingOpenAPI = openAPIRemoval != nil
    }

    /// Reads an OpenAPI connection's document again (or drops the operations it no longer has) and reloads its tabs.
    func updateOpenAPI(removing revision: UUID? = nil) async {
        guard kind == .openapi, let driver = session.api else { return }
        do {
            let config = session.config
            let snapshot: OpenAPICatalog.Snapshot
            if let revision {
                snapshot = try await OpenAPICatalog.shared.removeMissing(config, revision: revision)
            } else {
                snapshot = try await OpenAPICatalog.shared.load(config, refresh: true)
            }
            try await session.perform { driver.openAPI = OpenAPIService(config: config, snapshot: snapshot) }
            reportOpenAPI(snapshot)
            await primary.load()
            for tab in tabs(of: primary) {
                if case .table(let model) = tab.content { model.userReload(keepPage: false) }
            }
        } catch { message = error.localizedDescription }
    }
    @ObservationIgnored var screenshotScript = false

    /// The query log panel at the bottom (⇧⌘C) and its height; the entries live in `log`.
    var showLog = false
    var logHeight: CGFloat = 220
    let log: QueryLogModel

    /// The order the person gave the pending changes in Review Changes (ids; newer changes go after them).
    var pendingOrder: [String] = []
    var reviewing = false
    /// Review Changes opened by the very first save: it says how saving works.
    var reviewTour = false
    /// The first save was kept: the window points at Change History in the sidebar.
    var historyTip = false
    var applying = false
    /// Why the last save failed, and which change.
    var applyFailure: (changeID: String?, message: String)?

    /// Shows a question with a destructive answer (the main window's alert). Without it, nothing that would drop
    /// unsaved changes goes ahead.
    @ObservationIgnored var ask: ((Confirmation) -> Void)?
    /// ssh refused the login for want of the SSH password or a key's passphrase (the window asks and connects again).
    @ObservationIgnored var onSSHLogin: ((SSHCredentialNeeded) -> Void)?
    /// Called once the session is connected (the sidebar's "last connection" order).
    @ObservationIgnored var onConnected: (() -> Void)?

    init(session: DBSession) {
        self.session = session
        log = QueryLogModel(recorder: session.recorder)
        primary = DatabaseSpace(name: "", session: session, ownsSession: false, isPrimary: true, isOpen: false, workspace: nil)
        primary.workspace = self
        spaces = [primary]
    }

    var kind: DBKind { session.config.kind }

    /// Connected, the databases and the first one's objects still being read.
    var opening = false

    var queuePrefixes: [String] {
        let raw = session.config.opt("redis.queuePrefixes", "bull")
        let list = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        return list.isEmpty ? ["bull"] : list
    }

    // MARK: spaces

    var openSpaces: [DatabaseSpace] { spaces.filter(\.isOpen) }

    /// The focused open space; else the first open one; else the primary (hidden: no database open yet).
    var space: DatabaseSpace {
        let open = openSpaces
        return open.first { $0.id == focusedSpaceID } ?? open.first ?? primary
    }

    func space(_ id: UUID?) -> DatabaseSpace? { id.flatMap { i in spaces.first { $0.id == i } } }

    func space(of tab: WorkspaceTab) -> DatabaseSpace { space(tab.spaceID) ?? primary }

    /// The tabs bound to `s` (the primary's include the server's).
    func tabs(of s: DatabaseSpace) -> [WorkspaceTab] { tabs.filter { $0.spaceID == s.id || (s.isPrimary && $0.spaceID == nil) } }

    /// Whether several databases are open: tab titles then say which one each tab is in.
    var showsDatabaseNames: Bool { openSpaces.count > 1 }

    /// The database a tab belongs to, when several are open: after its title in the strip, before it in the title bar
    /// ("shop · orders").
    func databaseLabel(of tab: WorkspaceTab) -> String? {
        guard showsDatabaseNames, let s = space(tab.spaceID), !s.name.isEmpty else { return nil }
        return s.name
    }

    /// Whether the engine has more than one database to open (the sidebar then shows one section per open database).
    var hasSeveralDatabases: Bool { !kind.isFileBased && (databases.count > 1 || spaces.count > 1) }

    func focus(_ s: DatabaseSpace) { focusedSpaceID = s.id }

    // Compatibility: what used to be "the current database" is the focused space's.
    var currentDatabase: String { space.name }
    var schemas: [String] { space.schemas }
    var currentSchema: String? { space.currentSchema }
    var items: [TableRef] {
        get { space.items }
        set { space.items = newValue }
    }
    var routines: [RoutineRef] { space.routines }
    var queues: [BullQueueInfo] { space.queues }
    var catalog: SchemaCatalog { space.catalog }
    var loadingItems: Bool { spaces.contains(where: \.loadingItems) }
    /// The window's connection's staging: the server's changes (roles, users, memberships, slots) and its own
    /// database's. Every other open database stages its changes on its own space.
    var staged: StagedChanges { primary.staged }
    var showExtensionRoutines: Bool { space.showExtensionRoutines }
    func switchSchema(_ s: String) { space.switchSchema(s) }
    func setShowExtensionRoutines(_ on: Bool) { space.setShowExtensionRoutines(on) }
    func loadItems() async { await space.loadItems() }
    func loadCatalog() { space.loadCatalog() }
    func stageDropRoutine(_ r: RoutineRef) { space.stageDropRoutine(r) }
    /// Opens `name` (or brings its section forward): the footer picker and the older "switch database" entry points.
    func switchDatabase(_ name: String) { openDatabase(name) }

    // MARK: connecting

    func start() {
        Task { await connect() }
    }

    func connect() async {
        state = .connecting
        do {
            try await session.connect()
            if kind == .openapi, let driver = session.api,
               let snapshot = try await session.perform({ driver.openAPI?.snapshot }) {
                reportOpenAPI(snapshot)
            }
            // Until the first database is open and listed, the sidebar says so (rows under it would do nothing yet).
            opening = true
            defer { opening = false }
            state = .ready
            onConnected?()
            await loadDatabases()
            await loadFeatures()
            if kind == .bigquery {
                // The project's connection lists datasets; the connection's Default dataset opens (the first one when
                // it has none, or it is not listed), with a connection of its own.
                if let first = Self.firstDataset(databases, preferred: session.config.opt(BigQueryDriver.defaultDatasetOption)),
                   let s = openDatabase(first, connectNow: false) { await s.connect() }
            } else {
                // Also with no name: SQLite and CSV have no databases, a MySQL connection may have none chosen yet.
                primary.isOpen = true
                await primary.load()
            }
            focusedSpaceID = openSpaces.first?.id
            openDefaultTab()
            openFileTableIfAsked()
        } catch {
            state = .failed(error.localizedDescription)
            if let n = error as? SSHCredentialNeeded { onSSHLogin?(n) }
        }
    }

    /// The dataset a BigQuery connection opens on connect: its Default dataset when listed, else the first. Pure: tested.
    nonisolated static func firstDataset(_ datasets: [String], preferred: String) -> String? {
        let p = preferred.trimmingCharacters(in: .whitespaces)
        if !p.isEmpty, let match = datasets.first(where: { $0 == p }) ?? datasets.first(where: { $0.caseInsensitiveCompare(p) == .orderedSame }) { return match }
        return datasets.first
    }

    /// Set by `MainModel.openFile` for a single CSV or TSV file (not a folder): once the connection is up and its
    /// objects are listed, the tab of its one table opens (or the open one comes forward: never a second copy), then
    /// `onOpenedFileTable` runs (the sidebar selects its row). Kept until it is done; a connection that fails opens
    /// nothing (its error shows as it does).
    var opensFileTable = false
    var onOpenedFileTable: (() -> Void)?

    /// Called when the flag is set (a connection already up and listed opens it at once) and at the end of `connect()`,
    /// where the objects have just been listed. No timer: a connection still connecting is handled by the latter.
    func openFileTableIfAsked() {
        guard opensFileTable, state == .ready, kind == .csv, space.itemsLoaded else { return }
        opensFileTable = false
        let tables = space.items.filter { $0.kind == .table }
        guard tables.count == 1 else { return }
        openTable(tables[0], in: space)
        onOpenedFileTable?()
    }

    private func openDefaultTab() {
        let s = space
        switch session.backend {
        case .redis:
            openRedisKeys(in: s)
            if screenshotScript, session.config.opt("screenshot.keys").isEmpty, let q = s.queues.first { openQueue(q, in: s) }
        case .sql:
            if screenshotScript {
                if let t = s.items.first(where: { $0.name == "orders" }) ?? s.items.first { openTable(t, in: s) }
            }
        case .mongo:
            if screenshotScript, let c = s.items.first(where: { $0.kind == .collection }) { openCollection(c.name, in: s) }
        case .api:
            if screenshotScript, let t = s.items.first(where: { $0.name == "customers" }) ?? s.items.first { openTable(t, in: s) }
        }
    }

    /// Opens a database (dataset, Redis database) as a section of its own beside the others, or brings an open one
    /// forward. Its sidebar and catalog load once it is connected. Nil when the connection isn't ready, or `name` is
    /// empty.
    @discardableResult
    func openDatabase(_ name: String, focus: Bool = true, connectNow: Bool = true) -> DatabaseSpace? {
        guard state == .ready, !name.isEmpty else { return nil }
        if let s = openSpaces.first(where: { $0.name == name }) {
            if focus { self.focus(s) }
            return s
        }
        let s: DatabaseSpace
        if kind.isFileBased || primary.name == name {
            s = primary
            s.isOpen = true
            if s.name.isEmpty { s.rename(name) }
            Task { await s.load() }
        } else if primary.name.isEmpty && (kind == .mysql || kind == .mariadb) {
            // Connected without a database: the window's own connection takes this one.
            s = primary
            s.rename(name)
            s.isOpen = true
            s.state = .connecting
            Task {
                guard let d = session.sql else { return }
                do {
                    _ = try await session.perform(origin: .user) { try d.useDatabase(name) }
                    s.state = .ready
                    await s.load()
                } catch { s.state = .failed(error.localizedDescription) }
            }
        } else if kind == .mongo || kind.isAPI {
            // Every MongoDB command names its database, every API request its family: the one connection serves them all.
            s = DatabaseSpace(name: name, session: session, ownsSession: false, isPrimary: false, isOpen: true, workspace: self)
            spaces.append(s)
            Task { await s.connect() }
        } else {
            s = DatabaseSpace(name: name, session: DBSession(config: Self.config(session.config, database: name), sharing: session),
                              ownsSession: true, isPrimary: false, isOpen: true, workspace: self)
            spaces.append(s)
            // `connectNow` false: the caller connects it and waits (BigQuery's first dataset, in `connect`).
            if connectNow { Task { await s.connect() } }
        }
        if focus { self.focus(s) }
        return s
    }

    /// The connection of a space opened on `database`: the same server, sign-in and SSH tunnel, bound to that
    /// database (index for Redis, dataset for BigQuery). Pure: tested.
    nonisolated static func config(_ base: ConnectionConfig, database: String) -> ConnectionConfig {
        var c = base
        switch c.kind {
        case .redis: c.database = String(Int(database.dropFirst(2)) ?? 0)
        case .bigquery: c.options[BigQueryDriver.datasetOption] = database
        default: c.database = database
        }
        return c
    }

    /// Closes an open database: its tabs close (asking first when they or its staged changes hold unsaved changes)
    /// and its connection ends. The primary space is only hidden: the window's connection stays for the others and
    /// for the server's tabs.
    func closeDatabase(_ s: DatabaseSpace) {
        let closing = tabs.filter { $0.spaceID == s.id }
        let unsaved = closing.reduce(0) { $0 + $1.unsaved } + s.staged.items.filter { $0.scope == .database }.count
        guard unsaved > 0 else { forceCloseDatabase(s); return }
        confirm(Confirmation(title: String(format: L("Close %@ and discard %d unsaved changes?"), s.name, unsaved),
                             message: L("Closing a database closes its tabs, and its changes that are not saved yet are lost. The other open databases stay as they are."),
                             button: L("Close and Discard"),
                             secondary: (L("Review Changes…"), { [weak self] in self?.reviewing = true })) { [weak self] in
            self?.forceCloseDatabase(s)
        })
    }

    private func forceCloseDatabase(_ s: DatabaseSpace) {
        tabs.removeAll { $0.spaceID == s.id }
        s.staged.discard(scope: .database)
        if s.isPrimary {
            s.isOpen = false
            s.items = []; s.routines = []; s.queues = []; s.catalog = .empty
        } else {
            spaces.removeAll { $0 === s }
            if s.ownsSession { s.session.close() }
        }
        let kept = Set(pendingChanges.map(\.id))
        pendingOrder = pendingOrder.filter { kept.contains($0) }
        applyFailure = nil
        if !tabs.contains(where: { $0.id == selectedTab }) { selectedTab = tabs.last?.id }
        if focusedSpaceID == s.id { focusedSpaceID = activeTab?.spaceID ?? openSpaces.first?.id }
    }

    /// Every session of the window (for quitting, which waits for them to close).
    var allSessions: [DBSession] { [session] + spaces.filter { $0.ownsSession && !$0.isPrimary }.map(\.session) }

    /// Disconnect: every database's connection closes, then the window's.
    func closeAll() {
        for t in tabs { t.stopAutoRefresh() }
        for t in tabs { if case .roles(let m) = t.content { m.close() } }
        for s in allSessions { s.close() }
    }

    // MARK: loading

    // Driver state (`currentDatabase`, Redis `currentDB`) is written on the session queue, so it is only read inside
    // `session.perform` and handed back here; the main actor never reads a driver's mutable properties directly.

    func loadDatabases() async {
        switch session.backend {
        case .sql(let d):
            if kind == .bigquery {
                databases = (try? await session.perform { try d.schemas() }) ?? []
                return
            }
            databases = (try? await session.perform { try d.databases() }) ?? []
            // A separate read so a failed `databases()` still shows the database in use.
            if primary.name.isEmpty, let current = try? await session.perform({ d.currentDatabase }), !current.isEmpty {
                primary.rename(current)
            }
        case .mongo(let d):
            let dbs = (try? await session.perform { try d.listDatabases() }) ?? []
            databases = dbs.map(\.name)
            if primary.name.isEmpty {
                var name = d.defaultDatabase   // a `let`, fixed when the driver is made
                let explicit = !session.config.database.isEmpty || !session.config.opt("mongo.uri").isEmpty
                if !explicit && !databases.contains(name),
                   let firstUser = databases.first(where: { !["admin", "config", "local"].contains($0) }) {
                    name = firstUser
                }
                primary.rename(name)
            }
        case .api(let d):
            // The API families are the databases; the primary space is the standard API.
            databases = ((try? await session.perform { try d.families() }) ?? [.standard("v2.0"), .webServices]).map(\.path)
            // The connection's API (its Database field) when the environment has it, else the first: the standard API.
            if primary.name.isEmpty {
                let want = session.config.database.trimmingCharacters(in: .whitespaces)
                primary.rename(!want.isEmpty && databases.contains(want) ? want : (databases.first ?? "api/v2.0"))
            }
        case .redis(let d):
            redisDBs = (try? await session.perform { try d.databases() }) ?? []
            databases = redisDBs.map { "db\($0.index)" }
            if primary.name.isEmpty, let current = try? await session.perform({ d.currentDB }) { primary.rename("db\(current)") }
        }
    }

    func refreshAll() {
        Task {
            await loadDatabases()
            for s in openSpaces { await s.load() }
            if let t = activeTab { refresh(t) }
        }
    }

    /// The databases, the sidebar's objects and the completion catalog read again, leaving the tabs as they are
    /// (after a restore, or a statement that changed the structure). `in`: only that database's objects (nil: every
    /// open one). `reloadServerTabs`: also the Roles/Users and replication slot tabs (a statement typed in a query tab
    /// may have created a role). Open tabs stay open and the selection stays where it is.
    func refreshObjects(in s: DatabaseSpace? = nil, reloadServerTabs: Bool = false) {
        if kind == .openapi { Task { await updateOpenAPI() }; return }
        // A table may have been altered: its tab's Structure mode reads again (now if on screen, else when shown).
        for sp in s.map({ [$0] }) ?? openSpaces {
            for t in tabs(of: sp) { if case .table(let m) = t.content { m.structureChanged() } }
        }
        Task {
            await loadDatabases()
            // A space named by the caller reloads even when hidden (the primary before anything is open).
            for sp in s.map({ [$0] }) ?? openSpaces { await sp.load() }
            guard reloadServerTabs else { return }
            reloadListTabs()
        }
    }

    private func refresh(_ t: WorkspaceTab) {
        switch t.content {
        case .table(let m): m.userReload(refreshKeys: true)
        case .mongoCollection(let m): m.userRun()
        case .redisKeys(let m): m.scan(reset: true)
        case .queue(let m): m.refresh()
        case .queueBoard(let m): m.refresh()
        case .routine(let m): m.reload()
        case .roles(let m): m.reload()
        case .slots(let m): m.reload()
        case .sequences(let m): m.reload()
        case .enumTypes(let m): m.reload()
        case .schemaMap(let m): m.reload()
        default: break
        }
    }

    /// The tabs that list server or schema objects (roles, slots, sequences, enum types) read them again.
    func reloadListTabs() {
        for t in tabs {
            switch t.content {
            case .roles(let m): m.reload()
            case .slots(let m): m.reload()
            case .sequences(let m): m.reload()
            case .enumTypes(let m): m.reload()
            default: break
            }
        }
    }

    /// Which server-level entries the sidebar shows (read once after connecting).
    func loadFeatures() async {
        guard case .sql(let d) = session.backend else { features = ServerFeatures(); return }
        switch kind {
        case .postgres:
            let slots = (try? await session.perform { ReplicationSlots.canRead(d) }) ?? false
            features = ServerFeatures(roles: true, replicationSlots: slots, schemaObjects: true)
        case .mysql, .mariadb:
            features = ServerFeatures(roles: true, replicationSlots: false)
        default:
            features = ServerFeatures()
        }
    }

    /// The changes that belong to a database (rows, grants on its schemas, its functions): lost when it is closed.
    var databasePendingChanges: [PendingChange] { pendingChanges.filter { $0.scope == .database } }

    // MARK: sidebar rows

    /// Opens what a sidebar row stands for (its key is the key of the tab it opens). False: no such row.
    @discardableResult
    func openItem(_ key: String) -> Bool {
        if let t = tabs.first(where: { $0.key == key }) { selectedTab = t.id; return true }
        let (sid, local) = WorkspaceTab.split(key)
        switch local {
        case "server:roles": openRoles(); return true
        case "server:slots": openSlots(); return true
        case "action:saved": showQueryPane(.saved); return true
        default: break
        }
        if local.hasPrefix("opendb:") { return openDatabase(String(local.dropFirst(7))) != nil }
        guard let s = space(sid), s.isOpen else { return false }
        if local == "space" { focus(s); s.loadItemsIfNeeded(); return true }
        if local == Self.changesKey { openChangeHistory(in: s); return true }
        switch local {
        case "redis:keys": openRedisKeys(in: s)
        case "redis:console": openRedisConsole(in: s)
        case "action:shell": openMongoShell(in: s)
        case "action:graphql": openGraphQLConsole(in: s)
        case "schema:sequences": openSequences(in: s)
        case "schema:enums": openEnumTypes(in: s)
        case Self.schemaMapKey: openSchemaMap(in: s)
        default:
            if local.hasPrefix("table:"), let t = s.items.first(where: { "table:\($0.id)" == local }) { openTable(t, in: s) }
            else if local.hasPrefix("routine:"), let r = s.routines.first(where: { "routine:\($0.id)" == local }) { openRoutine(r, in: s) }
            else if local.hasPrefix("coll:"), let t = s.items.first(where: { "coll:\($0.name)" == local }) { openCollection(t.name, in: s) }
            else if local.hasPrefix("queue:"), let q = s.queues.first(where: { "queue:\($0.id)" == local }) { openQueue(q, in: s) }
            else if local == Self.queueBoardKey, !s.queues.isEmpty { openQueueBoard(in: s) }
            else { return false }
        }
        return true
    }

    /// Whether the sidebar has a row with this key (a tab's row is selected when the tab is).
    func rowExists(_ key: String) -> Bool {
        let (sid, local) = WorkspaceTab.split(key)
        if local == "server:roles" { return features.roles }
        if local == "server:slots" { return features.replicationSlots }
        guard let s = space(sid), s.isOpen else { return false }
        if local == Self.changesKey { return s.session.sql != nil || s.session.mongo != nil || s.session.api != nil }
        if local == "redis:keys" || local == "redis:console" || local == "space" || local == "action:shell" || local == "action:graphql" { return true }
        if local == "schema:sequences" || local == "schema:enums" { return features.schemaObjects }
        if local == Self.schemaMapKey { return SchemaMapSource.available(s.kind, sql: s.session.sql != nil, api: s.session.api != nil) }
        if local.hasPrefix("table:") { return s.items.contains { "table:\($0.id)" == local } }
        if local.hasPrefix("routine:") { return s.routines.contains { "routine:\($0.id)" == local } }
        if local.hasPrefix("coll:") { return s.items.contains { "coll:\($0.name)" == local } }
        if local.hasPrefix("queue:") { return s.queues.contains { "queue:\($0.id)" == local } }
        if local == Self.queueBoardKey { return !s.queues.isEmpty }
        return false
    }

    // MARK: tabs

    /// The space a command acts on: the one given, else the focused one.
    private func target(_ s: DatabaseSpace?) -> DatabaseSpace { s ?? space }

    private func open(_ local: String, in s: DatabaseSpace?, title: String, icon: String, make: () -> TabContent) {
        let key = WorkspaceTab.key(local, space: s?.id)
        if let t = tabs.first(where: { $0.key == key }) { selectedTab = t.id; return }
        let t = WorkspaceTab(title: title, icon: icon, content: make(), key: local, spaceID: s?.id)
        tabs.append(t)
        selectedTab = t.id
    }

    /// Opens a table's tab, or brings it to the front (one tab per table and database, as from the sidebar). `link`: a
    /// tab opened by following a foreign key starts with that filter applied.
    func openTable(_ t: TableRef, link: [LinkFilter.Condition]? = nil, in space: DatabaseSpace? = nil) {
        let s = target(space)
        let api = s.session.api
        guard api != nil || s.session.sql != nil else { return }
        open("table:\(t.id)", in: s, title: t.name, icon: SidebarObjectKind.of(t).symbol) {
            // A Business Central table: the same tab, read in the company picked in the sidebar
            // (`DatabaseSpace.switchSchema`). Its database must be known before the first page.
            let m = api.map { TableTabModel(session: s.session, api: $0, company: s.currentSchema, table: t, link: link, database: s.name) }
                ?? TableTabModel(session: s.session, driver: s.session.sql ?? APINoSQLDriver.shared, table: t, link: link)
            m.ask = { [weak self] c in self?.confirm(c) }
            m.saveAll = { [weak self] in self?.save() }
            m.review = { [weak self] in self?.reviewing = true }
            m.follow = { [weak self, weak s] f in self?.follow(f, in: s) }
            m.manageEnum = { [weak self, weak s] type in self?.openEnumTypes(in: s, select: type) }
            m.database = s.name
            m.workspace = s
            return .table(m)
        }
    }

    /// Follows a foreign key (either way) within the tab's database: the target table's tab (the one already open, or
    /// a new one) shows only the rows the link finds. An open tab keeps its filter rows: the link's rows are added (or
    /// reused) and applied alone, the others unticked (see `TableTabModel.applyLink`). A link into another database
    /// opens it (or uses it, when open) and follows there.
    func follow(_ f: LinkFilter, in origin: DatabaseSpace? = nil) {
        var s = target(origin)
        if !f.database.isEmpty && f.database != s.name {
            guard let other = openSpaces.first(where: { $0.name == f.database }) ?? openDatabase(f.database, focus: false) else {
                message = String(format: L("%@ is in the database %@: switch to it to open the row."), f.table.id, f.database)
                return
            }
            if other.state != .ready || other.items.isEmpty {
                Task {
                    for _ in 0..<150 where other.state == .connecting || other.loadingItems || other.items.isEmpty {
                        try? await Task.sleep(for: .milliseconds(100))
                        if case .failed = other.state { break }
                    }
                    if other.state == .ready { self.follow(f, in: other) }
                }
                return
            }
            s = other
        }
        let target = s.items.first { $0.schema == f.table.schema && $0.name == f.table.name } ?? f.table
        if let t = tabs.first(where: { $0.key == s.key("table:\(target.id)") }), case .table(let m) = t.content {
            selectedTab = t.id
            m.mode = .data
            m.applyLink(f.conditions)
        } else {
            openTable(target, link: f.conditions, in: s)
        }
    }

    func openRoutine(_ r: RoutineRef, in space: DatabaseSpace? = nil) {
        let s = target(space)
        guard let d = s.session.sql else { return }
        open("routine:\(r.id)", in: s, title: r.name, icon: r.icon) {
            .routine(RoutineTabModel(session: s.session, driver: d, routine: r, workspace: s))
        }
    }

    /// Roles (PostgreSQL) or users (MySQL, MariaDB): one tab per connection, on the window's connection.
    func openRoles() {
        guard let d = session.sql, features.roles else { return }
        open("server:roles", in: nil, title: kind == .postgres ? L("Roles") : L("Users"), icon: "person.2") {
            .roles(RolesTabModel(session: session, driver: d, workspace: primary))
        }
    }

    /// The query tab on screen, or a new one, with its history or saved-queries pane shown.
    func showQueryPane(_ pane: QuerySidePane) {
        if case .query(let m)? = activeTab?.content { m.sidePane = pane; return }
        if let t = tabs.last(where: { if case .query = $0.content { return true }; return false }), case .query(let m) = t.content {
            selectedTab = t.id; m.sidePane = pane; return
        }
        guard session.sql != nil else { return }
        openQueryTab()
        if case .query(let m)? = activeTab?.content { m.sidePane = pane }
    }

    /// PostgreSQL: the sequences of the schema on screen.
    func openSequences(in space: DatabaseSpace? = nil) {
        let s = target(space)
        guard let d = s.session.sql, features.schemaObjects else { return }
        open("schema:sequences", in: s, title: L("Sequences"), icon: "number") {
            .sequences(SequencesTabModel(session: s.session, driver: d, workspace: s))
        }
    }

    /// PostgreSQL: the enum types of the schema on screen.
    func openEnumTypes(in space: DatabaseSpace? = nil, select type: String? = nil) {
        let s = target(space)
        guard let d = s.session.sql, features.schemaObjects else { return }
        open("schema:enums", in: s, title: L("Enum Types"), icon: "list.bullet") {
            let m = EnumTypesTabModel(session: s.session, driver: d, workspace: s)
            m.wanted = type   // before its first read (an async task) comes back
            return .enumTypes(m)
        }
        // Already open: select the type (read again, it may have new values).
        if let type, case .enumTypes(let m)? = activeTab?.content, m.wanted == nil {
            if let t = m.types.first(where: { $0.name == type || $0.id == type }) { m.selection = t.id; m.filter = t.name }
            else { m.wanted = type; m.reload() }
        }
    }

    static let schemaMapKey = "schema:map"

    /// The Schema Map of one database (`space`, else the focused one): a tab per database. `focus`: the table to put
    /// in the middle (a table's "Show in Schema Map"); an open map moves to it.
    func openSchemaMap(focus: TableRef? = nil, in space: DatabaseSpace? = nil) {
        let s = target(space)
        guard SchemaMapSource.available(s.kind, sql: s.session.sql != nil, api: s.session.api != nil) else { return }
        let source: SchemaMapSource
        if let d = s.session.sql { source = .sql(d, kind: s.kind) }
        else if let d = s.session.api { source = .api(d, database: s.name) }
        else { return }
        let key = WorkspaceTab.key(Self.schemaMapKey, space: s.id)
        if let t = tabs.first(where: { $0.key == key }), case .schemaMap(let m) = t.content {
            if let focus { m.setFocus(focus.id) }
            selectedTab = t.id
            return
        }
        let title = hasSeveralDatabases ? L("Schema Map") + " · " + s.name : L("Schema Map")
        open(Self.schemaMapKey, in: s, title: title, icon: SidebarSymbol.slots.rawValue) {
            let m = SchemaMapModel(session: s.session, source: source, space: s, focus: focus?.id)
            m.openTable = { [weak self, weak s] t in self?.openTable(t, in: s) }
            m.openQuery = { [weak self, weak s] sql in self?.openQueryTab(sql, in: s) }
            return .schemaMap(m)
        }
    }

    static let changesKey = "changes"

    /// Change History: the changes saved from this connection's grids and document editors (`table`: only that
    /// table's, as from its context menu).
    /// The Change History of one database (`space`, else the focused one): a tab per database, filtered on it (and
    /// on `table` when given).
    func openChangeHistory(table: String? = nil, in space: DatabaseSpace? = nil) {
        let s = target(space)
        let key = WorkspaceTab.key(Self.changesKey, space: s.id)
        if let t = tabs.first(where: { $0.key == key }), case .changes(let m) = t.content {
            if let table { m.tableFilter = table; m.connection = m.connectionID; m.database = s.name; m.related = nil }
            selectedTab = t.id
            return
        }
        let title = hasSeveralDatabases ? L("Change History") + " · " + s.name : L("Change History")
        open(Self.changesKey, in: s, title: title, icon: "clock.arrow.circlepath") {
            .changes(ChangeHistoryTabModel(workspace: self, database: s.name, table: table))
        }
    }

    func openSlots() {
        guard let d = session.sql, features.replicationSlots else { return }
        open("server:slots", in: nil, title: L("Replication Slots"), icon: "point.3.connected.trianglepath.dotted") {
            .slots(SlotsTabModel(session: session, driver: d, workspace: primary))
        }
    }

    /// A new query tab (SQL), shell (MongoDB) or console (Redis), on `space` (else the focused database).
    func openQueryTab(_ initial: String = "", in space: DatabaseSpace? = nil) {
        let s = target(space)
        switch s.session.backend {
        case .sql:
            let n = tabs.filter { if case .query = $0.content { return true }; return false }.count + 1
            let m = QueryTabModel(session: s.session, driver: s.session.sql!, text: initial)
            m.ask = { [weak self] c in self?.confirm(c) }
            m.saveAll = { [weak self] in self?.applyPending() }
            m.review = { [weak self] in self?.reviewing = true }
            let t = WorkspaceTab(title: String(format: L("SQL Query %d"), n), icon: "terminal", content: .query(m), key: UUID().uuidString,
                                 spaceID: s.id)
            bind(m, tab: t.id, to: s)
            tabs.append(t); selectedTab = t.id
        case .mongo: openMongoShell(initial, in: s)
        case .redis: openRedisConsole(in: s)
        // A GraphQL API has a console; the others' tables are read with their own options.
        case .api: openGraphQLConsole(initial, in: s)
        }
    }

    /// Points a query tab at a database: its connection, catalog, the database it shows, and what its picker offers.
    private func bind(_ m: QueryTabModel, tab: UUID, to s: DatabaseSpace) {
        m.rebind(session: s.session, driver: s.session.sql!, database: s.name,
                 restoring: (kind == .mysql || kind == .mariadb || kind == .sqlserver) && !s.name.isEmpty ? s.name : nil)
        m.catalog = { [weak s] in s?.catalog ?? .empty }
        m.needColumns = { [weak s] text in s?.fillColumns(named: text) }
        m.objectsChanged = { [weak self, weak s] in self?.refreshObjects(in: s, reloadServerTabs: true) }
        m.openInNewTab = { [weak self, weak s] sql in self?.openQueryTab(sql, in: s) }
        m.databaseChoices = { [weak self] in self?.kind.isFileBased == false ? self?.databases ?? [] : [] }
        m.chooseDatabase = { [weak self] name in self?.moveQueryTab(tab, to: name) }
    }

    /// The query tab's database picker: the tab moves to `name` (opened if it isn't), keeping its text and results.
    func moveQueryTab(_ id: UUID, to name: String) {
        guard let i = tabs.firstIndex(where: { $0.id == id }), case .query(let m) = tabs[i].content else { return }
        guard let s = openDatabase(name, focus: true) else { return }
        // Found again: opening the database may have changed the tab list.
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        tabs[i].spaceID = s.id
        bind(m, tab: id, to: s)
    }

    func openCollection(_ name: String, in space: DatabaseSpace? = nil) {
        let s = target(space)
        guard let d = s.session.mongo else { return }
        let db = s.name
        let connection = session.config.id
        open("coll:\(name)", in: s, title: name, icon: "doc.text") {
            let m = MongoCollectionModel(session: s.session, driver: d, db: db, collection: name)
            m.ask = { [weak self] c in self?.confirm(c) }
            m.saveAll = { [weak self] in self?.save() }
            m.review = { [weak self] in self?.reviewing = true }
            m.pinKey = MongoPrefs.collectionKey(connection: connection, db: db, collection: name)
            return .mongoCollection(m)
        }
    }

    /// Opens the collection's tab and starts an export or an import in it.
    func transferCollection(_ name: String, export: Bool, in space: DatabaseSpace? = nil) {
        let s = target(space)
        openCollection(name, in: s)
        guard let t = tabs.first(where: { $0.key == s.key("coll:\(name)") }), case .mongoCollection(let m) = t.content else { return }
        if export { m.beginExport() } else { m.beginImport() }
    }

    func openGraphQLConsole(_ initial: String = "", in space: DatabaseSpace? = nil) {
        let s = target(space)
        guard let g = s.session.api?.graph else { return }
        let n = tabs.filter { if case .graphQL = $0.content { return true }; return false }.count + 1
        let m = GraphQLConsoleModel(session: s.session, api: g, text: initial)
        m.ask = { [weak self] c in self?.confirm(c) }
        let t = WorkspaceTab(title: String(format: L("GraphQL %d"), n), icon: "chevron.left.forwardslash.chevron.right",
                             content: .graphQL(m), key: UUID().uuidString, spaceID: s.id)
        tabs.append(t); selectedTab = t.id
    }

    func openMongoShell(_ initial: String = "", in space: DatabaseSpace? = nil) {
        let s = target(space)
        guard let d = s.session.mongo else { return }
        let n = tabs.filter { if case .mongoShell = $0.content { return true }; return false }.count + 1
        let t = WorkspaceTab(title: String(format: L("Shell %d"), n), icon: "chevron.left.forwardslash.chevron.right",
                             content: .mongoShell(MongoShellModel(session: s.session, driver: d, db: s.name, text: initial)),
                             key: UUID().uuidString, spaceID: s.id)
        tabs.append(t); selectedTab = t.id
    }

    func openRedisKeys(in space: DatabaseSpace? = nil) {
        let s = target(space)
        guard let d = s.session.redis else { return }
        open("redis:keys", in: s, title: L("Keys"), icon: "key") { .redisKeys(RedisKeysModel(session: s.session, driver: d)) }
    }

    func openRedisConsole(in space: DatabaseSpace? = nil) {
        let s = target(space)
        guard let d = s.session.redis else { return }
        let home = Int(s.name.dropFirst(2))
        open("redis:console", in: s, title: L("Console"), icon: "terminal") {
            let m = RedisConsoleModel(session: s.session, driver: d)
            m.homeDB = home
            return .redisConsole(m)
        }
    }

    func openQueue(_ q: BullQueueInfo, in space: DatabaseSpace? = nil) {
        let s = target(space)
        guard let d = s.session.redis else { return }
        open("queue:\(q.id)", in: s, title: q.name, icon: "tray.full") {
            let m = BullQueueModel(session: s.session, driver: d, queue: q)
            m.onQueueChange = { [weak s] info in s?.updateQueue(info) }
            return .queue(m)
        }
    }

    /// The local key of a database's queue board: its tab, and the sidebar row its queues are under.
    nonisolated static let queueBoardKey = "queues:board"

    /// The board of a database's queues (one tab per database); a card opens its queue as the queue's row does.
    /// `read`: how a queue's counts are read (the self-test and the screenshot scenes give their own; by default
    /// `BullService.counts` on the database's session).
    func openQueueBoard(in space: DatabaseSpace? = nil, read: (@MainActor (BullQueueInfo) async throws -> [BullState: Int])? = nil) {
        let s = target(space)
        guard s.session.redis != nil else { return }
        open(Self.queueBoardKey, in: s, title: QueueBoard.title(s.queues), icon: SidebarSymbol.queues.rawValue) {
            let m = QueueBoardModel(space: s, read: read)
            m.open = { [weak self, weak s] q in
                guard let self, let s else { return }
                self.openItem(s.key("queue:\(q.id)"))
            }
            return .queueBoard(m)
        }
    }

    /// Closes a tab; a table tab with unsaved changes asks first.
    func closeTab(_ id: UUID) { closeTabs([id]) }

    /// Closes tabs, asking once when any of them has unsaved changes.
    func closeTabs(_ ids: [UUID]) {
        let closing = tabs.filter { ids.contains($0.id) }
        let unsaved = closing.reduce(0) { $0 + $1.unsaved }
        guard unsaved > 0 else { for id in ids { forceCloseTab(id) }; return }
        let title = closing.count == 1 ? String(format: L("Close %@ and discard %d unsaved changes?"), closing[0].title, unsaved)
                                       : String(format: L("Close %d tabs and discard %d unsaved changes?"), closing.count, unsaved)
        confirm(Confirmation(title: title, message: L("The changes that are not saved yet are lost when the tab closes."),
                             button: L("Close and Discard"),
                             secondary: (L("Review Changes…"), { [weak self] in self?.reviewing = true })) { [weak self] in
            for id in ids { self?.forceCloseTab(id) }
        })
    }

    func forceCloseTab(_ id: UUID) {
        guard let i = tabs.firstIndex(where: { $0.id == id }) else { return }
        let next = selectedTab == id ? tabAfter?(id) : nil
        if case .globalSQL(let m) = tabs[i].content { m.close() }
        if case .roles(let m) = tabs[i].content { m.close() }
        tabs.remove(at: i)   // a queue tab's auto refresh stops in `tabs`' didSet
        if selectedTab == id {
            if let next, tabs.contains(where: { $0.id == next }) { selectedTab = next; return }
            selectedTab = tabs.isEmpty ? nil : tabs[min(i, tabs.count - 1)].id
            if let next { showOtherTab?(next) }
        }
    }

    /// Removes the Global SQL tabs, without closing them, to put them in another connection's tabs
    /// (`MainModel.gatherGlobalTabs`). The tab selected instead of one of them is its neighbour, as when it closes.
    func takeGlobalTabs() -> [WorkspaceTab] {
        let out = tabs.filter(\.isGlobalSQL)
        guard !out.isEmpty else { return [] }
        let was = selectedTab.flatMap { id in tabs.firstIndex { $0.id == id } }
        let selectedGoes = out.contains { $0.id == selectedTab }
        tabs.removeAll(where: \.isGlobalSQL)
        if selectedGoes { selectedTab = tabs.isEmpty ? nil : tabs[min(was ?? 0, tabs.count - 1)].id }
        return out
    }

    /// Takes Global SQL tabs of another connection, after its own; `select`: the first becomes the selected tab.
    func adoptGlobalTabs(_ moved: [WorkspaceTab], select: Bool) {
        guard !moved.isEmpty else { return }
        tabs.append(contentsOf: moved)
        if select { selectedTab = moved[0].id }
    }

    /// Drag in the tab bar: `id` goes to `index` of the list (before the tab there).
    func moveTab(_ id: UUID, to index: Int) {
        guard let from = tabs.firstIndex(where: { $0.id == id }) else { return }
        let t = tabs.remove(at: from)
        tabs.insert(t, at: max(0, min(index > from ? index - 1 : index, tabs.count)))
        for (i, place) in tabs.map(\.place).sorted().enumerated() where tabs[i].place != place { tabs[i].place = place }
    }

    /// ⇧⌘] / ⇧⌘[: the next (previous) tab in `order` (the order they are shown in; default the row's), round the end.
    /// ⌃Tab goes by use instead (`MainModel.walkTabs`).
    func selectTab(offset: Int, order: [WorkspaceTab]? = nil) {
        let list = order ?? tabs
        guard !list.isEmpty else { return }
        let i = list.firstIndex { $0.id == selectedTab } ?? 0
        selectedTab = list[(i + offset + list.count) % list.count].id
    }

    /// ⌘1…⌘9: that tab in `order` (⌘9: the last).
    func selectTab(number n: Int, order: [WorkspaceTab]? = nil) {
        let list = order ?? tabs
        guard !list.isEmpty else { return }
        selectedTab = (n >= 9 ? list.last : list.indices.contains(n - 1) ? list[n - 1] : nil)?.id ?? selectedTab
    }

    var activeTab: WorkspaceTab? { tabs.first { $0.id == selectedTab } }

    /// ⌘S: saves every pending change of the connection, in the order shown in Review Changes.
    func commitActive() { save() }

    /// ⌘S and Save Changes: Review Changes first when the settings ask for it, or the first time ever (it then says
    /// how saving works: `reviewTour`); otherwise every pending change is saved at once.
    func save() {
        guard !pendingChanges.isEmpty, !applying else { return }
        if SaveFlow.reviewsFirst {
            reviewTour = !SaveFlow.reviewed
            reviewing = true
        } else {
            applyPending()
        }
    }

    /// After the first save the server kept: the window says where Change History is (once, when it is recording).
    private func afterSave() {
        // Saved from Review Changes (the first-time sheet, or ⇧⌘S): the person has seen it, so ⌘S stops opening it.
        if reviewTour || reviewing { reviewTour = false; SaveFlow.markReviewed() }
        guard !SaveFlow.historyShown, ChangeHistoryStore.shared.records(session.config) else { return }
        SaveFlow.markHistoryShown()
        // After Review Changes has gone, so the two do not show at once.
        Task { try? await Task.sleep(for: .milliseconds(450)); historyTip = true }
    }

    private func confirm(_ c: Confirmation) { ask?(c) }

    // MARK: pending changes

    var pendingSources: [PendingSource] { spaces.flatMap(\.pendingSources) }

    /// Every unsaved change of the window's databases, in the order they will run, each marked with its database.
    var pendingChanges: [PendingChange] {
        var all: [PendingChange] = []
        for s in spaces {
            for src in s.pendingSources {
                for var c in src.pendingChanges { c.space = s.id; c.database = s.name; all.append(c) }
            }
        }
        return PendingOrder.arrange(all, custom: pendingOrder)
    }

    /// Whether the pending changes belong to more than one database (each is then saved on its own connection).
    var pendingSpansDatabases: Bool { Set(pendingChanges.compactMap(\.space)).count > 1 }

    /// Drag in Review Changes: the whole list's order becomes the custom order.
    func movePending(from: IndexSet, to: Int) {
        var ids = pendingChanges.map(\.id)
        ids.move(fromOffsets: from, toOffset: to)
        pendingOrder = ids
    }

    /// Move Up / Move Down in Review Changes (buttons, context menu, ⌥↑ ⌥↓): one place towards the start (-1) or the
    /// end (+1). The whole list's order becomes the custom order, as with a drag. False when it can't move.
    @discardableResult func movePending(_ id: String, by delta: Int) -> Bool {
        guard let ids = PendingOrder.moving(pendingChanges.map(\.id), id: id, by: delta) else { return false }
        pendingOrder = ids
        return true
    }

    func canMovePending(_ id: String?, by delta: Int) -> Bool {
        guard let id else { return false }
        return PendingOrder.moving(pendingChanges.map(\.id), id: id, by: delta) != nil
    }

    func revertPending(_ id: String) {
        pendingChanges.first { $0.id == id }?.revert()
        if applyFailure?.changeID == id { applyFailure = nil }
    }

    func discardAllPending() {
        for c in pendingChanges.reversed() { c.revert() }
        pendingOrder = []
        applyFailure = nil
    }

    /// Whether a save runs inside one transaction: the database has transactions, no pending statement commits by
    /// itself (MySQL account statements, dropping a replication slot), and every change is in one database.
    var applyIsAtomic: Bool {
        PendingApply.transaction(for: kind) != nil && !pendingChanges.contains { !$0.transactional } && !pendingSpansDatabases
    }

    /// Runs the pending statements in the order shown. Each database's changes run on its own connection, in one
    /// transaction where the database has one, the databases one after the other in the order their first change is
    /// listed. On an error that database's transaction is rolled back and its changes stay in their grids; the
    /// databases saved before it stay saved, and the ones after it are not run. Without a transaction (BigQuery, or a
    /// list with a statement that commits by itself) what ran before the error is kept and leaves the list.
    func applyPending(then done: ((Bool) -> Void)? = nil) {
        guard !applying else { return }
        let changes = pendingChanges
        guard !changes.isEmpty else { done?(true); return }
        var order: [UUID] = []
        var groups: [UUID: [PendingChange]] = [:]
        for c in changes {
            let k = c.space ?? primary.id
            if groups[k] == nil { order.append(k) }
            groups[k, default: []].append(c)
        }
        let owners = pendingSources.filter { !$0.pendingChanges.isEmpty }
        let kind = self.kind, several = order.count > 1
        applying = true
        applyFailure = nil
        Task {
            var anySaved = false
            var savedDatabases: [String] = []
            var failure: (changeID: String?, message: String)?
            var csvConflict: (table: String, space: DatabaseSpace, driver: CSVDriver)?
            var restored: [RestoredTable] = []
            for key in order {
                let group = groups[key] ?? []
                // Business Central: one request, or one transactional $batch (all kept or none).
                if group.contains(where: { $0.odata != nil }) {
                    guard let s = space(key), let d = s.session.api else {
                        failure = (group.first?.id, L("The changes could not be saved: the database was closed."))
                        break
                    }
                    let writes = group.compactMap(\.odata), db = s.name
                    let out = (try? await s.session.perform(origin: .user) { d.save(writes, database: db) })
                        ?? BusinessCentralDriver.SaveOutcome(saved: 0, error: L("The connection was closed."))
                    if out.error == nil {
                        for c in group { c.saved(1) }
                        ChangeHistoryStore.shared.record(Self.createdKeys(group, out.created), config: s.session.config, database: s.name)
                        restored += Self.restoredTables(group[...], space: key)
                        anySaved = true
                        savedDatabases.append(s.name)
                        continue
                    }
                    // GraphQL: one mutation at a time, no transaction; those before the failure stay saved.
                    if out.saved > 0 {
                        let kept = Array(group.prefix(out.saved))
                        for c in kept { c.saved(1) }
                        ChangeHistoryStore.shared.record(Self.createdKeys(kept, out.created), config: s.session.config, database: s.name)
                        restored += Self.restoredTables(group.prefix(out.saved), space: key)
                        anySaved = true
                    }
                    var text = out.error ?? ""
                    if let i = out.failedIndex, i < group.count { text = group[i].display + "\n" + text }
                    if out.saved > 0 { text += "\n" + String(format: L("The %d changes before it were saved: a GraphQL API saves each change on its own."), out.saved) }
                    if several {
                        text = String(format: L("In the database %@:"), s.name) + " " + text
                    }
                    failure = (out.failedIndex.flatMap { $0 < group.count ? group[$0].id : nil }, text)
                    break
                }
                // MongoDB: one write per document, no transaction; what was written before a failure stays saved.
                if group.contains(where: { $0.mongo != nil }) {
                    guard let s = space(key), let d = s.session.mongo else {
                        failure = (group.first?.id, L("The changes could not be saved: the database was closed."))
                        break
                    }
                    let out = await MongoSave.run(group, session: s.session, driver: d)
                    ChangeHistoryStore.shared.record(Array(group.prefix(out.affected.count)), config: s.session.config, database: s.name)
                    restored += Self.restoredTables(group.prefix(out.affected.count), space: key)
                    if !out.affected.isEmpty { anySaved = true }
                    if out.ok { savedDatabases.append(s.name); continue }
                    var text = MongoApply.failureText(out, labels: group.map(\.label))
                    if several {
                        text = String(format: L("In the database %@:"), s.name) + " " + text
                        if !savedDatabases.isEmpty {
                            text += "\n" + String(format: L("The changes of %@ were saved before it (each database is saved on its own connection); the databases after it were not saved."),
                                                  savedDatabases.joined(separator: ", "))
                        }
                    }
                    failure = (out.failedIndex.flatMap { $0 < group.count ? group[$0].id : nil }, text)
                    break
                }
                guard let s = space(key), let d = s.session.sql else {
                    failure = (group.first?.id, L("The changes could not be saved: the database was closed."))
                    break
                }
                let stmts = group.map(\.statement)
                let inTransaction = !group.contains { !$0.transactional }
                let first = group.prefix { $0.runsFirst }.count
                let secrets = group.flatMap(\.secrets)
                var out: PendingApply.Outcome
                do { out = try await s.session.perform(origin: .user) { PendingApply.run(d, kind: kind, statements: stmts, inTransaction: inTransaction, first: first) } }
                catch { out = PendingApply.Outcome(error: error.localizedDescription, transactionError: true) }
                // A server message may quote the statement, password included.
                out.error = out.error.map { SecretMask.scrub($0, secrets: secrets) }
                for (c, n) in zip(group, out.affected) { c.saved(n) }
                ChangeHistoryStore.shared.record(Array(group.prefix(out.affected.count)), config: s.session.config, database: s.name)
                restored += Self.restoredTables(group.prefix(out.affected.count), space: key)
                if !out.affected.isEmpty { anySaved = true }
                if out.ok { savedDatabases.append(s.name); continue }
                var text = Self.failureText(out, group: group, first: first, kind: kind)
                if several {
                    text = String(format: L("In the database %@:"), s.name) + " " + text
                    if !savedDatabases.isEmpty {
                        text += "\n" + String(format: L("The changes of %@ were saved before it (each database is saved on its own connection); the databases after it were not saved."),
                                              savedDatabases.joined(separator: ", "))
                    }
                }
                failure = (out.failedIndex.flatMap { $0 < group.count ? group[$0].id : nil }, text)
                if let csv = d as? CSVDriver, let t = try? await s.session.perform(origin: .user, { csv.takeConflict() }) {
                    csvConflict = (t, s, csv)
                }
                break
            }
            if anySaved { for o in owners { o.pendingSaveFinished() } }
            refresh(restored)
            applying = false
            if let failure {
                applyFailure = failure
                if let c = csvConflict { askCSVConflict(c.table, in: c.space, driver: c.driver) }
                else if !reviewing { message = failure.message }
                done?(false)
                return
            }
            pendingOrder = []
            if anySaved { afterSave() }
            done?(true)
        }
    }

    /// A table or collection a saved restore from Change History wrote to.
    struct RestoredTable: Hashable {
        var space: UUID
        var schema: String
        var table: String
    }

    /// Business Central: the inserted rows' keys, which the server made, put into what the change history keeps, from
    /// the rows it answered with (a key it did not give leaves the row without one: it cannot be found again). Pure.
    nonisolated static func createdKeys(_ group: [PendingChange], _ created: [Int: [String: Cell]]) -> [PendingChange] {
        group.enumerated().map { i, c in
            guard c.odata?.method == .post, var h = c.history, h.op == .insert, var row = h.rows.first else { return c }
            let made = created[i] ?? [:]
            let key = row.key.map { ChangeValue(name: $0.name, value: made[$0.name] ?? nil) }
            row.key = key.contains { $0.value == nil } ? [] : key
            h.rows = [row]
            var out = c
            out.history = h
            return out
        }
    }

    static func restoredTables(_ saved: ArraySlice<PendingChange>, space: UUID) -> [RestoredTable] {
        saved.compactMap { c in
            guard let h = c.history, h.restores != nil else { return nil }
            return RestoredTable(space: space, schema: h.schema ?? "", table: h.table)
        }
    }

    /// The open tabs of the tables a restore wrote to load their rows again, so they show what the server holds now
    /// (a restore is staged apart from the tab, which still shows the rows as they were). A tab with changes of its
    /// own waiting is left alone.
    private func refresh(_ restored: [RestoredTable]) {
        for r in Set(restored) {
            guard let s = space(r.space) else { continue }
            for tab in tabs(of: s) {
                switch tab.content {
                case .table(let m) where m.api != nil && m.table.name == r.table && (m.apiCompany ?? "") == r.schema && m.pendingChanges.isEmpty:
                    m.reload()
                case .table(let m) where m.api == nil && m.table.name == r.table && (m.table.schema ?? "") == r.schema && m.pendingChanges.isEmpty:
                    m.reload()
                case .mongoCollection(let m) where m.collection == r.table && m.pendingChanges.isEmpty:
                    m.run()
                default: break
                }
            }
        }
    }

    /// What a failed save of one database's changes says.
    private static func failureText(_ out: PendingApply.Outcome, group: [PendingChange], first: Int, kind: DBKind) -> String {
        if let i = out.failedIndex, i < group.count {
            let head = String(format: L("Statement %d of %d failed (%@): %@"), i + 1, group.count, group[i].label, out.error ?? "")
            let tail: String
            if out.atomic && out.firstDone > 0 {
                tail = String(format: L("The transaction was rolled back: nothing else was saved. The %d statements marked “runs first” had already run on their own and stay done."), out.firstDone)
            } else if out.atomic { tail = L("Nothing was saved: the transaction was rolled back, and every change is still in its table.") }
            else if i < first {
                tail = String(format: L("The %d statements before it ran on their own and stay done; the rest did not run."), i)
            }
            else if PendingApply.transaction(for: kind) != nil {
                tail = String(format: L("The %d statements before it ran one by one and stay done: some of these statements commit by themselves, so they were not run in a transaction."), i)
            } else { tail = String(format: L("The %d statements before it were saved: this database has no transaction to undo them."), i) }
            return head + "\n" + tail
        }
        return String(format: L("The changes could not be saved: %@"), out.error ?? "") + "\n"
            + (out.firstDone > 0 ? String(format: L("Only the %d statements marked “runs first” were saved."), out.firstDone) : L("Nothing was saved."))
    }

    func runActive() {
        guard let t = activeTab else { return }
        switch t.content {
        case .query(let m): m.run(all: false)
        case .mongoCollection(let m): m.userRun()
        case .mongoShell(let m): m.run()
        case .redisConsole(let m): m.run()
        case .table(let m): if m.showFilters && m.mode == .data { m.applyAll() } else { m.userReload() }
        default: break
        }
    }

    // MARK: sidebar actions that change the database

    func dropItem(_ t: TableRef, in space: DatabaseSpace? = nil) {
        let s = target(space)
        Task {
            do {
                switch s.session.backend {
                case .sql(let d):
                    let sql = "DROP \(t.kind == .view ? (t.materialized ? "MATERIALIZED VIEW" : "VIEW") : "TABLE") \(d.dialect.qualified(t))"
                    _ = try await s.session.perform(origin: .user) { try d.execute(sql) }
                case .mongo(let d):
                    let db = s.name
                    try await s.session.perform(origin: .user) { try d.dropCollection(db: db, name: t.name) }
                case .redis, .api: break
                }
                tabs.removeAll { $0.key == s.key("table:\(t.id)") || $0.key == s.key("coll:\(t.name)") }
                selectedTab = tabs.last?.id
                await s.loadItems()
            } catch { message = error.localizedDescription }
        }
    }

    func truncate(_ t: TableRef, in space: DatabaseSpace? = nil) {
        let s = target(space)
        guard let d = s.session.sql else { return }
        let sql: String
        switch d.dialect {
        case .sqlite: sql = "DELETE FROM \(d.dialect.qualified(t))"
        case .bigquery: sql = "DELETE FROM \(d.dialect.qualified(t)) WHERE true"
        default: sql = "TRUNCATE TABLE \(d.dialect.qualified(t))"
        }
        Task {
            do {
                _ = try await s.session.perform(origin: .user) { try d.execute(sql) }
                for tab in tabs(of: s) { if case .table(let m) = tab.content, m.table == t { m.reload() } }
            } catch { message = error.localizedDescription }
        }
    }

    func createCollection(_ name: String, in space: DatabaseSpace? = nil) {
        let s = target(space)
        guard let d = s.session.mongo, !name.isEmpty else { return }
        let db = s.name
        Task {
            do {
                try await s.session.perform(origin: .user) { try d.createCollection(db: db, name: name) }
                if !databases.contains(db) { databases.append(db) }
                await s.loadItems()
                openCollection(name, in: s)
            } catch { message = error.localizedDescription }
        }
    }

    /// A CSV table's file changed on disk after it was read (or last written), so nothing was saved. Overwrite: the
    /// file is replaced by the table with the unsaved changes (saved again). Reload: the table is read from the file
    /// again and its unsaved changes are discarded.
    private func askCSVConflict(_ table: String, in s: DatabaseSpace, driver d: CSVDriver) {
        let file = d.files[table]?.lastPathComponent ?? table
        confirm(Confirmation(
            title: String(format: L("%@ was changed on disk"), file),
            message: L("Another program changed the file after Niu read it, so nothing was saved: the table and the file are as they were. Overwrite the file with the table and your changes, or reload the table from the file and discard your changes to it."),
            button: L("Overwrite"),
            secondary: (L("Reload from File"), { [weak self] in self?.reloadCSV(table, in: s, driver: d) }),
            action: { [weak self] in
                Task { @MainActor in
                    _ = try? await s.session.perform(origin: .user) { d.allowOverwrite(table) }
                    self?.applyPending()
                }
            }))
    }

    /// Reads a CSV table's file again; its open tab drops its unsaved changes and shows the file's rows.
    func reloadCSV(_ table: String, in s: DatabaseSpace, driver d: CSVDriver) {
        Task {
            do { try await s.session.perform(origin: .user) { try d.reload(table: table) } } catch {
                message = error.localizedDescription
                return
            }
            for tab in tabs(of: s) {
                if case .table(let m) = tab.content, m.table.name == table {
                    m.discardAll()
                    m.reload()
                }
            }
        }
    }
}
