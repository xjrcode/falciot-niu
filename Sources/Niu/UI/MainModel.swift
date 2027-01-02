import SwiftUI
import AppKit
import UniformTypeIdentifiers

/// What the sidebar can select: a connection, or one item (table, collection, queue…) of a connected one.
/// The item key is the key of the tab it opens (`WorkspaceTab.key`), so a tab and its row find each other.
enum SidebarSelection: Hashable {
    case connection(UUID)
    case item(UUID, String)

    var connectionID: UUID {
        switch self { case .connection(let id), .item(let id, _): return id }
    }
}

enum MainSheet: Identifiable {
    case editor(ConnectionConfig, isNew: Bool)
    case password(ConnectionConfig)
    /// ssh refused the login without the SSH password or a key's passphrase: ask, then connect again.
    case sshLogin(ConnectionConfig, SSHCredentialNeeded.Need, account: String)
    case importer
    case newGroup(UUID)
    case renameGroup(String)
    /// New Collection… in a MongoDB database (the connection and its open database).
    case newCollection(UUID, space: UUID)
    /// Back Up… or Restore… of a connected connection.
    case backup(BackupController)
    /// Duplicate… or Paste Collection… of a MongoDB collection.
    case collectionCopy(CollectionCopyController)

    var id: String {
        switch self {
        case .editor(let c, _): return "editor-\(c.id)"
        case .password(let c): return "password-\(c.id)"
        case .sshLogin(let c, _, _): return "ssh-login-\(c.id)"
        case .importer: return "import"
        case .newGroup(let id): return "group-\(id)"
        case .renameGroup(let g): return "rename-\(g)"
        case .newCollection(let c, let s): return "new-collection-\(c)-\(s)"
        case .backup(let b): return "backup-\(b.id)"
        case .collectionCopy(let c): return "collection-copy-\(c.id)"
        }
    }
}

/// A question with one destructive answer (delete, drop, truncate).
struct Confirmation: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let button: String
    /// A second, non-destructive way out (Review Changes…).
    var secondary: (title: String, action: () -> Void)? = nil
    let action: () -> Void
}

/// The sidebar search's scope (the switch under the search field).
enum SidebarSearchScope: String { case connection, all }

/// How the sidebar was before a search: restored exactly when the search is cleared. Tested (SelfTestTabs).
struct SidebarPlace: Equatable {
    var collapsed: Set<String>
    var selection: SidebarSelection?
    var scroll: CGPoint?
}

/// The one window's state: which connections are open (one `WorkspaceModel` each, kept alive while connected),
/// which one is shown, and the sheets, questions and notices on top.
///
/// Observed per property (Observation): a view redraws only for the properties it read, the store's included.
@Observable @MainActor
final class MainModel {
    let store: ConnectionStore
    var workspaces: [UUID: WorkspaceModel] = [:]
    var selectedConnection: UUID? {
        didSet {
            if selectedConnection != oldValue { gatherGlobalTabs() }
            if let t = selectedWorkspace?.selectedTab { tabMRU.touch(t) }
        }
    }
    /// ⌃Tab / ⌃⇧Tab: the open tabs of every connection by use, most recent first (see TabMRU).
    @ObservationIgnored var tabMRU = TabMRU<UUID>()
    var sidebarSelection: SidebarSelection?
    /// A connect started on the sidebar (double-click or Return on its row): once connected (the row moves to Connected
    /// only then) the sidebar scrolls the row into view if it is out of view; a failed attempt scrolls nothing (see
    /// `SidebarView.reveal`).
    var revealConnection: UUID?
    /// How many times the sidebar scrolled for it (read by the `sidebar-reveal` check).
    @ObservationIgnored var revealScrolls = 0
    var sheet: MainSheet?
    var confirmation: Confirmation?
    /// The MongoDB collection Copy Collection remembered last (in memory only), for Paste Collection.
    var copiedCollection: CopiedCollection?
    var banner: String?
    /// The window's split view: `.all` with the sidebar shown, `.detailOnly` hidden (the title bar's toggle and Show or
    /// Hide Sidebar, ⌃⌘S, both set it).
    var columnVisibility: NavigationSplitViewVisibility = .all
    /// Groups, connections and item folders that are closed in the sidebar ("g:", "c:", "f:" + id). Everything else
    /// is open: a new group shows its connections, a new connection its tables.
    var collapsed: Set<String> = []
    /// Which connections the sidebar lists (its header's filter menu), for this session.
    var connectionFilter = ConnectionFilter()
    /// The sidebar's search. Starting one remembers how the sidebar was (sections open, selection, scroll); clearing it
    /// puts all of that back (`SidebarPlace`).
    var search = "" {
        didSet { searchChanged(was: oldValue) }
    }
    /// Which connections the search goes through: the one on screen (the default when there is one) or all.
    var searchScope = SidebarSearchScope.all
    @ObservationIgnored private(set) var beforeSearch: SidebarPlace?
    /// The result opened during the search (a click or Return on an item row): kept selected and revealed when the
    /// search is cleared, instead of the selection from before.
    @ObservationIgnored private(set) var openedDuringSearch: SidebarSelection?
    /// The open/closed keys around each row the sidebar has drawn (outermost first), to reveal a row.
    @ObservationIgnored private var sidebarPaths: [SidebarSelection: [String]] = [:]
    /// A row to scroll into view once the list has laid it out (read by the sidebar, then cleared).
    var revealRow: SidebarSelection?
    /// Whether a row is wholly in view in the sidebar (nil: not drawn), set by the sidebar.
    @ObservationIgnored var sidebarRowVisible: ((SidebarSelection) -> Bool?)?
    /// The sidebar's list view (nil while it is not on screen), for `SidebarHealth`.
    @ObservationIgnored var sidebarOutline: (() -> NSOutlineView?)?
    /// The sidebar's shown rows from top to bottom (`SidebarRowRegistry.ordered`), for checks.
    @ObservationIgnored var sidebarRowsInOrder: (() -> [SidebarSelection])?
    /// Gives the sidebar list the focus, as a click on one of its rows does (the sidebar-click screenshot check).
    @ObservationIgnored var sidebarTakeFocus: (() -> Void)?
    /// The middle of a drawn sidebar row in window coordinates (nil: not drawn), set by the sidebar.
    @ObservationIgnored var sidebarRowY: ((SidebarSelection) -> CGFloat?)?
    /// The height of everything the sidebar list holds (nil while it is not on screen), set by the sidebar.
    @ObservationIgnored var sidebarDocumentHeight: (() -> CGFloat?)?
    /// The sidebar list's scroll offset, read and set by the sidebar (nil while it is not on screen).
    @ObservationIgnored var sidebarScroll: (get: () -> CGPoint?, set: (CGPoint) -> Void)?
    /// Passwords typed at connect time without "Save", and key passphrases (never saved): they live as long as the
    /// app runs. Never shown. An entry left empty is not asked again.
    @ObservationIgnored private var typedPasswords: [UUID: (db: String?, ssh: String?, passphrase: String?)] = [:]
    @ObservationIgnored var screenshot = false

    init(store: ConnectionStore) {
        self.store = store
        // The store's errors become the banner (now and after each change; on the next turn, as before).
        observeChanges({ [weak store] in store?.errors }) { [weak self] errs in
            guard !errs.isEmpty else { return }
            Task { @MainActor in self?.banner = errs.joined(separator: "\n") }
        }
        // Table tabs read their settings here; a change from the filter bar is saved with the rest.
        TablePrefs.value = store.settings.table
        TablePrefs.save = { [weak store] t in
            guard let store, !(store.settings.table == t) else { return }
            store.settings.table = t
            _ = store.settings.save()
        }
        FormatPrefs.indent = { [weak store] in store?.settings.formatIndent ?? "  " }
        // MongoDB collection tabs: pinned tree columns and the review panel's state, the same way.
        MongoPrefs.value = store.settings.mongo
        MongoPrefs.save = { [weak store] m in
            guard let store, !(store.settings.mongo == m) else { return }
            store.settings.mongo = m
            _ = store.settings.save()
        }
    }

    var selectedWorkspace: WorkspaceModel? { selectedConnection.flatMap { workspaces[$0] } }

    // MARK: sidebar search

    private func searchChanged(was old: String) {
        let before = old.trimmingCharacters(in: .whitespaces).isEmpty, now = search.trimmingCharacters(in: .whitespaces).isEmpty
        if before && !now {
            openedDuringSearch = nil
            beforeSearch = SidebarPlace(collapsed: collapsed, selection: sidebarSelection, scroll: sidebarScroll?.get())
            searchScope = selectedConnection != nil ? .connection : .all
        } else if !before && now, let place = beforeSearch {
            beforeSearch = nil
            collapsed = place.collapsed
            let opened = openedDuringSearch
            openedDuringSearch = nil
            if let opened {
                // The result opened stays selected: the sections around it open, the rest as before.
                for key in sidebarPaths[opened] ?? [] {
                    if key.hasPrefix("fo:") { collapsed.insert(key) } else { collapsed.remove(key) }
                }
                sidebarSelection = opened
            } else {
                sidebarSelection = place.selection
            }
            // Once the list has laid out the restored sections (twice: a late layout can move it again).
            if let p = place.scroll {
                for delay in [0.05, 0.3] {
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                        MainActor.assumeIsolated { self?.sidebarScroll?.set(p) }
                    }
                }
            }
            // Then the opened result, if the restored scroll left it out of view.
            if let opened {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in
                    MainActor.assumeIsolated { self?.revealRow = opened }
                }
            }
        }
    }

    /// A row was drawn inside these sections / folders (outermost first).
    func notePath(_ row: SidebarSelection, _ path: [String]) {
        if sidebarPaths[row] != path { sidebarPaths[row] = path }
    }

    /// The sections and folders a drawn row is inside (empty: none known).
    func sidebarPath(of row: SidebarSelection) -> [String] { sidebarPaths[row] ?? [] }

    /// Whether the search shows a connection's rows: in This Connection scope only the one on screen.
    func searchIncludes(_ id: UUID) -> Bool {
        searchScope == .all || selectedConnection == nil || selectedConnection == id
    }

    // MARK: tab order

    /// A connected connection's workspace joins the window: its tab selections feed the ⌃Tab order while it is the
    /// one on screen.
    func adopt(_ ws: WorkspaceModel, _ id: UUID) {
        ws.onTabShown = { [weak self, weak ws] tab in
            guard let self, let ws, self.selectedWorkspace === ws else { return }
            self.tabMRU.touch(tab)
        }
        // As in the row: the next tab, or the one before the last, whichever connection it is from.
        ws.tabAfter = { [weak self] id in
            guard let self, self.store.settings.tabsOfAllConnections else { return nil }
            let list = self.shownTabs().map(\.tab.id)
            guard let i = list.firstIndex(of: id) else { return nil }
            return list.indices.contains(i + 1) ? list[i + 1] : i > 0 ? list[i - 1] : nil
        }
        ws.showOtherTab = { [weak self, weak ws] id in
            guard let self, let ws, self.selectedWorkspace === ws else { return }
            self.showTab(id)
        }
        workspaces[id] = ws
    }

    /// Global SQL tabs belong to no connection: they are kept in the tabs of the connection on screen, so they stay
    /// in the tab strip whichever connection or database is chosen. A tab of another connection's moves here, after
    /// this one's own tabs; the one each connection had selected stays selected. Called when the connection on
    /// screen changes, and from `disconnect` for the tabs of the one that goes.
    func gatherGlobalTabs() {
        guard let host = selectedWorkspace else { return }
        for (_, ws) in connectedInOrder where ws !== host {
            let moved = ws.takeGlobalTabs()
            if !moved.isEmpty { host.adoptGlobalTabs(moved, select: host.selectedTab == nil) }
        }
    }

    /// The connected connections in the sidebar's order.
    var connectedInOrder: [(id: UUID, ws: WorkspaceModel)] {
        store.connections.compactMap { c in workspaces[c.id].map { (c.id, $0) } }
    }

    /// The tabs shown, in the order they are shown; ⌃Tab, ⇧⌘] / ⇧⌘[ and ⌘1…⌘9 go through them. Every connection's
    /// (the default): in the row, in the order they were opened; in the column, the Global SQL tabs, then connection by
    /// connection, each with its databases' groups. Or only the connection's on screen.
    func shownTabs() -> [(connection: UUID, tab: WorkspaceTab)] {
        let s = store.settings
        if s.tabsOfAllConnections {
            let all = connectedInOrder
            guard s.verticalTabs else {
                return all.flatMap { c in c.ws.tabs.map { (connection: c.id, tab: $0) } }.sorted { $0.tab.place < $1.tab.place }
            }
            return all.flatMap { c in c.ws.tabs.filter(\.isGlobalSQL).map { (c.id, $0) } }
                + all.flatMap { c in VerticalTabList.groups(c.ws, global: false).flatMap(\.tabs).map { (c.id, $0) } }
        }
        guard let id = selectedConnection, let ws = workspaces[id] else { return [] }
        return (s.verticalTabs ? VerticalTabList.groups(ws).flatMap(\.tabs) : ws.tabs).map { (id, $0) }
    }

    /// Whether there are tabs to show with no connected connection on screen (one chosen in the sidebar that is not
    /// connected, or none): those of the others stay.
    var keepsOtherTabs: Bool { store.settings.tabsOfAllConnections && workspaces.values.contains { !$0.tabs.isEmpty } }

    /// Whether each tab says which connection it is from.
    var namesConnections: Bool { store.settings.tabsOfAllConnections && workspaces.count > 1 }

    /// Where a tab comes from, after its title in the row: its connection when several are connected, its database
    /// when its connection has several open. Nil for Global SQL, which belongs to none.
    func origin(of tab: WorkspaceTab, in ws: WorkspaceModel) -> String? {
        guard !tab.isGlobalSQL else { return nil }
        let parts = [namesConnections ? connectionLabel(ws) : nil, ws.databaseLabel(of: tab)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// A connected connection's name, with its group (or its environment) when another connected one has the same.
    func connectionLabel(_ ws: WorkspaceModel) -> String {
        let c = ws.session.config, name = c.name.isEmpty ? c.kind.title : c.name
        guard workspaces.values.contains(where: { $0 !== ws && $0.session.config.name == c.name }) else { return name }
        return name + " (" + (c.group.isEmpty ? c.tag.title : c.group) + ")"
    }

    /// Shows a tab of any connection: its connection comes to the front.
    func showTab(_ id: UUID) {
        guard let (cid, ws) = workspaces.first(where: { $0.value.tabs.contains { $0.id == id } }).map({ ($0.key, $0.value) }) else { return }
        let other = selectedConnection != cid
        if other { selectedConnection = cid }
        ws.selectedTab = id
        guard other else { return }
        if let t = ws.activeTab, ws.rowExists(t.key) { sidebarSelection = .item(cid, t.key) } else { sidebarSelection = .connection(cid) }
    }

    /// Drag among the shown tabs: `id` goes before `target`. Between connections only where they share the row.
    func moveTab(_ id: UUID, before target: UUID) {
        guard id != target, let ws = workspaces.values.first(where: { $0.tabs.contains { $0.id == target } }) else { return }
        guard store.settings.tabsOfAllConnections, !store.settings.verticalTabs else {
            if let to = ws.tabs.firstIndex(where: { $0.id == target }) { ws.moveTab(id, to: to) }
            return
        }
        var order = shownTabs().map(\.tab)
        guard let from = order.firstIndex(where: { $0.id == id }), let to = order.firstIndex(where: { $0.id == target }) else { return }
        let places = order.map(\.place)
        let t = order.remove(at: from)
        order.insert(t, at: to > from ? to - 1 : to)
        let new = Dictionary(uniqueKeysWithValues: zip(order.map(\.id), places))
        for w in workspaces.values {
            w.tabs = w.tabs.map { t in var t = t; t.place = new[t.id] ?? t.place; return t }.sorted { $0.place < $1.place }
        }
    }

    /// Close Other Tabs: every other tab shown.
    func closeOtherTabs(_ id: UUID) {
        let others = shownTabs().filter { $0.tab.id != id }
        showTab(id)
        closeTabs(others.map { ($0.connection, $0.tab) })
    }

    /// Closes tabs of any connections, asking once when any of them has unsaved changes.
    private func closeTabs(_ closing: [(connection: UUID, tab: WorkspaceTab)]) {
        let close = { [weak self] in
            for c in closing { self?.workspaces[c.connection]?.forceCloseTab(c.tab.id) }
        }
        let unsaved = closing.reduce(0) { $0 + $1.tab.unsaved }
        guard unsaved > 0, let first = closing.first(where: { $0.tab.unsaved > 0 }) else { close(); return }
        confirmation = Confirmation(title: closing.count == 1 ? String(format: L("Close %@ and discard %d unsaved changes?"), closing[0].tab.title, unsaved)
                                                              : String(format: L("Close %d tabs and discard %d unsaved changes?"), closing.count, unsaved),
                                    message: L("The changes that are not saved yet are lost when the tab closes."),
                                    button: L("Close and Discard"),
                                    secondary: (L("Review Changes…"), { [weak self] in
            self?.showTab(first.tab.id)
            self?.workspaces[first.connection]?.reviewing = true
        }), action: close)
    }

    /// ⌃Tab (+1) / ⌃⇧Tab (-1): one step of a walk by use through the shown tabs. False when there is nowhere to go.
    @discardableResult func walkTabs(_ delta: Int) -> Bool {
        tabMRU.keep(Set(workspaces.values.flatMap { $0.tabs.map(\.id) }))
        guard let id = tabMRU.step(delta, visible: shownTabs().map(\.tab.id), current: selectedWorkspace?.selectedTab) else { return false }
        showTab(id)
        return true
    }

    /// ⌃ released: the tab the walk reached becomes the most recent.
    func endTabWalk() { tabMRU.commit() }

    /// ⇧⌘] / ⇧⌘[: the next (previous) shown tab, round the end.
    func selectTab(offset: Int) {
        let list = shownTabs().map(\.tab.id)
        guard !list.isEmpty else { return }
        let i = list.firstIndex { $0 == selectedWorkspace?.selectedTab } ?? 0
        showTab(list[((i + offset) % list.count + list.count) % list.count])
    }

    /// ⌘1…⌘9: that shown tab (⌘9: the last).
    func selectTab(number n: Int) {
        let list = shownTabs().map(\.tab.id)
        guard let id = n >= 9 ? list.last : (list.indices.contains(n - 1) ? list[n - 1] : nil) else { return }
        showTab(id)
    }

    func config(_ id: UUID) -> ConnectionConfig? { store.connections.first { $0.id == id } }

    // MARK: backup and restore

    /// Why the connection can't be backed up (or restored into) from here, or nil.
    func backupBlocker(_ id: UUID, restore: Bool) -> String? {
        guard let ws = workspaces[id] else { return L("Connect first.") }
        if let r = BackupSupport.reason(ws.kind) { return r }
        if restore, let r = BackupSupport.restoreRefusal(ws.session.config) { return r }
        guard ws.state == .ready else { return L("Connect first.") }
        return nil
    }

    /// Opens Back Up… (or Restore…) for a connected connection, on `database` or the one on screen.
    func openBackup(_ id: UUID, restore: Bool, database: String? = nil) {
        guard let ws = workspaces[id], BackupSupport.supported(ws.kind) else { return }
        selectedConnection = id
        let current = database ?? ws.currentDatabase
        var dbs = ws.databases
        if !current.isEmpty && !dbs.contains(current) { dbs.insert(current, at: 0) }
        // The open database's own connection (its sidebar is read again after a restore); else the window's.
        let space = ws.openSpaces.first { $0.name == current } ?? ws.space
        let b = BackupController(mode: restore ? .restore : .backup, config: ws.session.config, databases: dbs, database: current,
                                 toolFolder: store.settings.dumpToolFolder, workspace: space)
        b.onToolFolderChange = { [weak self] folder in
            guard let self else { return }
            self.store.settings.dumpToolFolder = folder
            _ = self.store.settings.save()
        }
        b.toolPaths = store.settings.dumpToolPaths
        b.onToolPathsChange = { [weak self] paths in
            guard let self else { return }
            self.store.settings.dumpToolPaths = paths
            _ = self.store.settings.save()
        }
        sheet = .backup(b)
    }

    // MARK: copying MongoDB collections

    /// Copy Collection: remembers the collection for Paste Collection, and puts its name on the clipboard as text.
    func copyCollection(_ id: UUID, database: String, collection: String) {
        guard let ws = workspaces[id], ws.kind == .mongo else { return }
        let c = ws.session.config
        copiedCollection = CopiedCollection(connectionID: id, connectionName: c.name.isEmpty ? c.kind.title : c.name,
                                            database: database, collection: collection)
        copyToPasteboard(collection)
    }

    /// How Paste Collection shows on a connection's menus.
    func pasteState(target id: UUID) -> CopiedCollection.PasteState {
        let source = copiedCollection.flatMap { workspaces[$0.connectionID] }
        guard let ws = workspaces[id], ws.state == .ready else {
            // A MongoDB connection that is not connected: shown greyed, so the item is where it is expected.
            guard let c = config(id) else { return .hidden }
            let state = CopiedCollection.pasteState(copiedCollection, targetKind: c.kind, sourceConnected: source?.state == .ready)
            return state == .enabled ? .disabled(String(format: L("connect to %@ first"), c.name.isEmpty ? c.kind.title : c.name)) : state
        }
        return CopiedCollection.pasteState(copiedCollection, targetKind: ws.kind, sourceConnected: source?.state == .ready)
    }

    /// Duplicate… of a collection: the copy goes into the same database.
    /// New Collection…: creates the empty collection `name` in open database `space` of connection `id` and opens it.
    func createCollection(_ id: UUID, space: UUID, name: String) {
        let name = name.trimmingCharacters(in: .whitespaces)
        guard let ws = workspaces[id], ws.kind == .mongo, let s = ws.space(space), !name.isEmpty else { return }
        ws.createCollection(name, in: s)
    }

    func openDuplicate(_ id: UUID, database: String, collection: String) {
        guard let ws = workspaces[id], ws.kind == .mongo, ws.state == .ready else { return }
        let c = ws.session.config
        let source = CopiedCollection(connectionID: id, connectionName: c.name.isEmpty ? c.kind.title : c.name, database: database, collection: collection)
        sheet = .collectionCopy(CollectionCopyController(mode: .duplicate, source: source, sourceConfig: c, sourceSession: ws.session,
                                                         targetConfig: c, targetSession: ws.session, targetWorkspace: ws,
                                                         databases: [database], database: database))
    }

    /// Paste Collection… into `database` of connection `id` (the focused database when nil).
    func openPaste(_ id: UUID, database: String? = nil) {
        guard pasteState(target: id) == .enabled, let copied = copiedCollection, let ws = workspaces[id],
              let src = workspaces[copied.connectionID] else { return }
        let db = database ?? ws.currentDatabase
        var dbs = ws.databases
        if !db.isEmpty && !dbs.contains(db) { dbs.insert(db, at: 0) }
        sheet = .collectionCopy(CollectionCopyController(mode: .paste, source: copied, sourceConfig: src.session.config,
                                                         sourceSession: src.session, targetConfig: ws.session.config,
                                                         targetSession: ws.session, targetWorkspace: ws, databases: dbs, database: db))
    }

    // MARK: groups

    /// Group names in use, sorted.
    var groups: [String] {
        Array(Set(store.connections.map(\.group).filter { !$0.isEmpty })).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    func move(_ id: UUID, toGroup group: String) {
        guard var c = config(id) else { return }
        c.group = group.trimmingCharacters(in: .whitespaces)
        store.upsert(c)
        resort()
    }

    func renameGroup(_ old: String, to new: String) {
        let name = new.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, name != old else { return }
        for var c in store.connections where c.group == old { c.group = name; store.upsert(c) }
        if collapsed.remove("g:" + old) != nil { collapsed.insert("g:" + name) }
        resort()
    }

    /// The store keeps the order of loading; a new or moved connection goes to its place by group and name.
    func resort() {
        store.sortConnections()
    }

    // MARK: connections

    func newConnection() {
        var c = ConnectionConfig()
        c.kind = .postgres
        c.port = DBKind.postgres.defaultPort
        if let id = selectedConnection, let g = config(id)?.group { c.group = g }
        sheet = .editor(c, isNew: true)
    }

    func edit(_ id: UUID) {
        guard let c = config(id) else { return }
        sheet = .editor(store.withSecret(c), isNew: false)
    }

    func save(_ c: ConnectionConfig, connect: Bool) {
        let before = config(c.id)
        store.upsert(c)
        // A session that failed (or is still trying) holds the connection as it was: it makes way, so the next
        // Connect uses what was just saved. A connected one stays as it is (Reconnect applies the edit).
        if let ws = workspaces[c.id], ws.state != .ready { disconnect(c.id) }
        resort()
        selectedConnection = c.id
        sidebarSelection = .connection(c.id)
        // Connect after changing how an open CSV file is read reads it again (unsaved changes are asked about first).
        if connect, c.kind == .csv, workspaces[c.id] != nil, let before, before.options != c.options || before.filePath != c.filePath {
            reconnect(c.id)
        } else if connect {
            self.connect(c.id)
        }
    }

    func duplicate(_ id: UUID) {
        guard var copy = config(id).map({ store.withSecret($0) }) else { return }
        copy.id = UUID()
        copy.name = String(format: L("%@ copy"), copy.name)
        store.upsert(copy)
        resort()
        selectedConnection = copy.id
        sidebarSelection = .connection(copy.id)
    }

    func askDelete(_ id: UUID) {
        guard let c = config(id) else { return }
        let unsaved = workspaces[id]?.pendingChanges.count ?? 0
        confirmation = Confirmation(
            title: String(format: L("Delete “%@”?"), c.name),
            message: L("Its file goes to the Trash and its saved password is removed from this Mac. The database itself is not touched.")
                + (unsaved > 0 ? "\n" + String(format: L("Its %d unsaved changes are lost."), unsaved) : ""),
            button: L("Delete")) { [weak self] in
                guard let self else { return }
                self.disconnect(id)
                self.store.remove(c)
                if self.selectedConnection == id { self.selectedConnection = nil; self.sidebarSelection = nil }
            }
    }

    /// Whether connecting needs a password first: the connection names a user but carries no password (imported
    /// connections arrive like that), or its SSH server is reached with a password that is not saved.
    func missingPasswords(_ c: ConnectionConfig) -> (db: Bool, ssh: Bool) {
        let typed = typedPasswords[c.id]
        let login = Self.asksForLogin(c)
        let db = login && c.password.isEmpty && !c.user.isEmpty && typed?.db == nil
        let ssh = c.ssh.enabled && !c.ssh.useKey && c.ssh.password.isEmpty && !c.ssh.user.isEmpty && typed?.ssh == nil
        return (db, ssh)
    }

    /// Whether the connection signs in with the user and password fields: not a file, not BigQuery, and not a
    /// MongoDB connection string that names its own user (a string without one, as imports keep them, takes the
    /// user field and the password asked for). Pure: tested.
    static func asksForLogin(_ c: ConnectionConfig) -> Bool {
        if c.kind.isFileBased || c.kind == .bigquery { return false }
        let uri = c.opt("mongo.uri")
        if c.kind == .mongo, !uri.isEmpty {
            // A string that does not parse is left as before: no sheet, the connection's error says what is wrong.
            guard let parsed = try? MongoURI.parse(uri) else { return false }
            return parsed.user == nil
        }
        return true
    }

    func connect(_ id: UUID) {
        selectedConnection = id
        if let ws = workspaces[id] {
            // A failed session is never reused: connecting again starts from the connection as saved now.
            guard case .failed = ws.state else { return }
            disconnect(id)
        }
        guard let saved = config(id) else { return }
        // A password the key did not open reads as missing: it is asked for, never sent as it is.
        var c = Secrets.unopenedAsMissing(store.withSecret(saved))
        if let t = typedPasswords[id] {
            if let p = t.db, c.password.isEmpty { c.password = p }
            if let p = t.ssh, c.ssh.password.isEmpty { c.ssh.password = p }
            if let p = t.passphrase { c.ssh.passphrase = p }
        }
        let missing = missingPasswords(c)
        if missing.db || missing.ssh { sheet = .password(c); return }
        open(c)
    }

    /// From the password sheet. `save`: the passwords go into the connection's saved secrets.
    func connect(_ c: ConnectionConfig, password: String?, sshPassword: String?, passphrase: String? = nil, save: Bool) {
        var c = c
        if let p = password { c.password = p }
        if let p = sshPassword { c.ssh.password = p }
        if let p = passphrase { c.ssh.passphrase = p }
        if save {
            var stored = config(c.id) ?? c
            if let p = password, !p.isEmpty { stored.password = p }
            if let p = sshPassword, !p.isEmpty { stored.ssh.password = p }
            store.upsert(stored)
        }
        // Asked once per run, even when left empty (a server that needs no password).
        let before = typedPasswords[c.id]
        typedPasswords[c.id] = (password ?? before?.db, sshPassword ?? before?.ssh, passphrase ?? before?.passphrase)
        // Asked again after ssh refused the login: the failed connection makes way for the new one.
        if workspaces[c.id] != nil { disconnect(c.id) }
        open(c)
    }

    /// ssh refused the login for want of a secret: ask for what was not asked yet in this run (an answer left
    /// empty counts as asked); otherwise the error stays as it is.
    func askSSHLogin(_ c: ConnectionConfig, _ n: SSHCredentialNeeded) {
        let typed = typedPasswords[c.id]
        var need = n.need
        if typed?.ssh != nil { need.password = false }
        if typed?.passphrase != nil { need.passphraseKey = nil }
        guard need.password || need.passphraseKey != nil, workspaces[c.id] != nil, sheet == nil else { return }
        sheet = .sshLogin(c, need, account: n.account)
    }

    private func open(_ c: ConnectionConfig) {
        // A search left in the sidebar would hide part of what the connection loads (its databases, the rows above
        // them) as if they weren't there: connecting clears it first, which also puts the sidebar back as it was.
        if !search.isEmpty { search = "" }
        // Connected from somewhere else (a menu, a file, the password sheet of another connection): no scrolling.
        if revealConnection != c.id { revealConnection = nil }
        let ws = WorkspaceModel(session: DBSession(config: c))
        ws.screenshotScript = screenshot
        ws.ask = { [weak self] q in self?.confirmation = q }
        ws.onSSHLogin = { [weak self] n in self?.askSSHLogin(c, n) }
        ws.onConnected = { [weak self] in self?.noteConnected(c.id) }
        adopt(ws, c.id)
        selectedConnection = c.id
        collapsed.remove("c:" + c.id.uuidString)
        ws.start()
    }

    /// A connection connected: the time is kept for the sidebar's "last connection" order (settings, this Mac).
    func noteConnected(_ id: UUID, at time: Date = Date()) {
        let known = Set(store.connections.map(\.id.uuidString))
        var used = store.settings.connectionLastUsed.filter { known.contains($0.key) }
        used[id.uuidString] = time.timeIntervalSince1970
        store.settings.connectionLastUsed = used
        store.settings.save()
    }

    func disconnect(_ id: UUID) {
        guard let ws = workspaces[id] else { return }
        // Its Global SQL tabs go on in another connected connection's tabs; with none left, they close.
        let global = ws.takeGlobalTabs()
        if let host = (selectedConnection != id ? selectedWorkspace : nil) ?? connectedInOrder.first(where: { $0.id != id })?.ws {
            host.adoptGlobalTabs(global, select: false)
        } else {
            for t in global { if case .globalSQL(let m) = t.content { m.close() } }
        }
        ws.closeAll()
        workspaces[id] = nil
        if case .item(let cid, _)? = sidebarSelection, cid == id { sidebarSelection = .connection(id) }
    }

    /// Try Again on the failed screen: a new session from the connection as saved now (an edit made since applies),
    /// with the passwords typed in this run.
    func retry(_ id: UUID) {
        disconnect(id)
        connect(id)
    }

    /// Whether the connection is connected: the sidebar lists it under Connected only then. While it connects its row
    /// stays where it is (in its environment, with a spinner), so nothing in the list moves for an attempt that fails.
    func isConnected(_ id: UUID) -> Bool { workspaces[id]?.state == .ready }

    /// Whether the connection has a session that is connected or connecting (a double-click on it does not connect it
    /// again); a failed one is not.
    func isLive(_ id: UUID) -> Bool {
        guard let ws = workspaces[id] else { return false }
        if case .failed = ws.state { return false }
        return true
    }

    func reconnect(_ id: UUID) {
        requestDisconnect(id) { [weak self] in self?.connect(id) }
    }

    /// Disconnect from the window: asks first when the connection has unsaved changes.
    func requestDisconnect(_ id: UUID, then next: (() -> Void)? = nil) {
        guard let ws = workspaces[id] else { next?(); return }
        let n = ws.pendingChanges.count
        guard n > 0 else { disconnect(id); next?(); return }
        selectedConnection = id
        confirmation = Confirmation(title: String(format: L("Discard %d unsaved changes?"), n),
                                    message: L("Disconnecting closes the tabs, and their changes that are not saved yet are lost."),
                                    button: L("Discard and Disconnect"),
                                    secondary: (L("Review Changes…"), { ws.reviewing = true })) { [weak self] in
            self?.disconnect(id)
            next?()
        }
    }

    /// Unsaved changes in every open connection.
    var pendingCount: Int { workspaces.values.reduce(0) { $0 + $1.pendingChanges.count } }

    /// Before something that closes every connection (quitting, another data folder): with unsaved changes anywhere,
    /// asks in a modal alert. True: go ahead (nothing pending, or the person chose to discard).
    func confirmDiscardEverywhere(_ message: String, button: String) -> Bool {
        let n = pendingCount
        guard n > 0 else { return true }
        let a = NSAlert()
        a.messageText = String(format: L("Discard %d unsaved changes?"), n)
        a.informativeText = message
        a.alertStyle = .warning
        a.addButton(withTitle: L("Cancel"))
        let discard = a.addButton(withTitle: button)
        discard.hasDestructiveAction = true
        return a.runModal() == .alertSecondButtonReturn
    }

    // MARK: sidebar

    func select(_ s: SidebarSelection) {
        selectedConnection = s.connectionID
        if case .item(let id, let key) = s { openItem(id, key) }
    }

    // MARK: sidebar clicks

    /// The row the last single click was on (`rowTapped`).
    @ObservationIgnored private var lastClickedRow: SidebarSelection?

    /// A click on a sidebar row, with the click count its event carries: the first click of a double-click selects the
    /// row (`rowClicked`) at once; the second, on the same row, runs its primary action (connect, open). Nothing waits
    /// for the double-click interval, and no gesture of the list decides which it was.
    func rowTapped(_ value: SidebarSelection, clickCount: Int) {
        if clickCount == 2, lastClickedRow == value {
            lastClickedRow = nil
            primaryAction(value)
            return
        }
        rowClicked(value)
        lastClickedRow = value
    }

    /// A click on a sidebar row: it selects the row, and only that. Nothing opens or closes, nothing in the list moves
    /// and nothing scrolls it (the `sidebar-jump` scene checks the list's rows, height, offset and the row's place).
    func rowClicked(_ value: SidebarSelection) {
        let before = (y: sidebarRowY?(value), scroll: sidebarScroll?.get()?.y, height: sidebarDocumentHeight?(), open: collapsed)
        if sidebarSelection != value { sidebarSelection = value }
        select(value)
        // Should the list still move after a click, one line in the system log says how (numbers only, never a name):
        // the evidence for the next fix.
        for delay in [0.1, 0.7] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    let y = self.sidebarRowY?(value), scroll = self.sidebarScroll?.get()?.y, height = self.sidebarDocumentHeight?()
                    func moved(_ a: CGFloat?, _ b: CGFloat?) -> Bool { a.map { a in b.map { abs(a - $0) >= 0.5 } ?? true } ?? (b != nil) }
                    guard moved(before.y, y) || moved(before.scroll, scroll) || moved(before.height, height) || before.open != self.collapsed else { return }
                    self.sidebarMovesAfterClick += 1
                    let f = { (v: CGFloat?) in v.map { String(format: "%.1f", $0) } ?? "none" }
                    let line = "list moved \(Int(delay * 1000)) ms after a click: row y \(f(before.y)) → \(f(y)), offset \(f(before.scroll)) → \(f(scroll)), "
                        + "height \(f(before.height)) → \(f(height)), closed keys \(before.open.count) → \(self.collapsed.count), connected \(self.workspaces.count)"
                    SidebarHealth.log.error("\(line, privacy: .public)")
                    MainStallWatch.count("sidebar: list moved after a click")
                }
            }
        }
    }
    /// How often the list moved after a click on a row (see `rowClicked`; reported by Copy Performance Report).
    @ObservationIgnored private(set) var sidebarMovesAfterClick = 0


    /// Double-click or Return on a row.
    func primaryAction(_ s: SidebarSelection) {
        switch s {
        case .connection(let id):
            if !isLive(id) { revealConnection = id; connect(id) } else { toggle("c:" + id.uuidString) }
        case .item(let id, let key):
            openItem(id, key)
        }
    }

    /// "fo:" keys are folders that start closed (a connection's databases that aren't open): for them the set holds the
    /// open ones.
    func toggle(_ key: String) {
        toggleCount += 1
        if collapsed.contains(key) { collapsed.remove(key) } else { collapsed.insert(key) }
    }
    /// How many times something was opened or closed (the sidebar-click screenshot check).
    @ObservationIgnored private(set) var toggleCount = 0

    func isOpen(_ key: String) -> Bool { key.hasPrefix("fo:") ? collapsed.contains(key) : !collapsed.contains(key) }

    /// Opens what a sidebar row stands for (see `WorkspaceModel.openItem`). A database row that isn't open opens it;
    /// the selection then moves to its section.
    func openItem(_ id: UUID, _ key: String) {
        if beforeSearch != nil && !key.contains("opendb:") { openedDuringSearch = .item(id, key) }
        guard let ws = workspaces[id] else { return }
        let (_, local) = WorkspaceTab.split(key)
        if local.hasPrefix("opendb:") {
            if let s = ws.openDatabase(String(local.dropFirst(7))) {
                collapsed.remove("s:" + s.id.uuidString)
                DispatchQueue.main.async { self.sidebarSelection = .item(id, s.key("space")) }
            }
            return
        }
        ws.openItem(key)
    }

    /// A tab became active: its row (if it has one) is selected in the sidebar.
    func mirror(_ ws: WorkspaceModel) {
        guard let id = workspaces.first(where: { $0.value === ws })?.key, selectedConnection == id else { return }
        guard let tab = ws.activeTab else { return }
        let row = SidebarSelection.item(id, tab.key)
        if sidebarSelection != row && ws.rowExists(tab.key) { sidebarSelection = row }
    }

    // MARK: files and import

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.message = L("Open a SQLite database, a CSV file or a folder of CSV files")
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        openFile(url)
    }

    /// A file or folder opened from outside (Finder's Open With, a drop on the Dock icon) or with Open a SQLite or CSV
    /// File…: its connection (the one already saved for that path, or a new one) connects. A single CSV or TSV file
    /// also opens the tab of its one table once it is listed (`WorkspaceModel.opensFileTable`), selected in the
    /// sidebar; a folder of files and a SQLite file open no tab.
    func openFile(_ url: URL) {
        var isDir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        let id: UUID
        if let existing = store.connections.first(where: { $0.filePath == url.path }) {
            id = existing.id
        } else {
            var c = ConnectionConfig()
            let ext = url.pathExtension.lowercased()
            c.kind = (isDir.boolValue || ["csv", "tsv", "txt"].contains(ext)) ? .csv : .sqlite
            c.name = url.lastPathComponent
            c.filePath = url.path
            c.host = ""
            store.upsert(c)
            resort()
            id = c.id
        }
        connect(id)
        guard !isDir.boolValue, config(id)?.kind == .csv, let ws = workspaces[id] else { return }
        ws.onOpenedFileTable = { [weak self, weak ws] in if let self, let ws { self.mirror(ws) } }
        ws.opensFileTable = true
        ws.openFileTableIfAsked()
    }

    /// Reads TablePlus's own files; nothing of it is changed, and no password comes along.
    func importTablePlus() {
        do {
            finishImport(.tablePlus, try TablePlusImport.read())
        } catch {
            banner = String(format: L("Could not read the TablePlus connections: %@"), error.localizedDescription)
        }
    }

    /// DBeaver (its `data-sources.json`) or Studio 3T (a URI file exported from its Connection Manager): the person
    /// picks the file (the panel opens where the system puts it); that file alone is read, and nothing in it is
    /// changed.
    func importFile(_ source: ImportSource) {
        guard source != .tablePlus else { importTablePlus(); return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.treatsFilePackagesAsDirectories = true
        if source == .dbeaver {
            panel.message = L("Choose DBeaver's data-sources.json (in the .dbeaver folder of a DBeaver project)")
            panel.allowedContentTypes = [.json]
        } else {
            panel.message = L("Choose the file of connection strings exported from Studio 3T's Connection Manager")
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        importFile(source, url: url)
    }

    /// Reads `url` as `source`'s file and adds what it holds (also used by the checks, without the panel).
    func importFile(_ source: ImportSource, url: URL) {
        do {
            let data = try ConnectionImport.readPicked(url)
            finishImport(source, source == .dbeaver ? try DBeaverImport.read(data) : try Studio3TImport.read(data))
        } catch {
            banner = String(format: L("Could not import from %@: %@"), source.title, error.localizedDescription)
        }
    }

    /// Merges what an import read (same ids are updated; a password typed here is kept unless the file brings one)
    /// and says what happened.
    func finishImport(_ source: ImportSource, _ r: ConnectionImport.Result) {
        let m = store.merge(r.connections)
        resort()
        banner = Self.importReport(source, r, added: m.added, updated: m.updated)
    }

    /// The banner after an import. Pure: tested.
    static func importReport(_ source: ImportSource, _ r: ConnectionImport.Result, added: Int, updated: Int) -> String {
        var text = source == .tablePlus ? String(format: L("Import from TablePlus: %d added, %d updated."), added, updated)
            : String(format: L("Import from %@: %d added, %d updated."), source.title, added, updated)
        if source == .studio3T {
            text += " " + (r.passwordsImported > 0
                ? String(format: L("%d passwords came in the file and are kept encrypted; a connection without one asks for it the first time."), r.passwordsImported)
                : L("The file had no passwords: each connection asks for its password the first time."))
        } else {
            text += " " + L("Passwords are not imported: each connection asks for its password the first time.")
        }
        if r.passwordsLeftOut > 0 {
            text += " " + String(format: L("%d connection strings had a certificate or SSH password among their options: it was left out."), r.passwordsLeftOut)
        }
        if r.withoutUser > 0 {
            text += " " + String(format: L("%d came without a user name (DBeaver keeps it with the password): add it in the connection."), r.withoutUser)
        }
        if r.overSSH > 0 { text += " " + String(format: L("%d go through SSH; their SSH settings came along, without passwords."), r.overSSH) }
        if !r.unsupported.isEmpty {
            text += " " + String(format: L("Skipped (no driver for them): %@."),
                                 r.unsupported.map { "\($0.value) × \($0.key)" }.sorted().joined(separator: ", "))
        }
        if !r.unreadable.isEmpty {
            text += " " + String(format: L("Not read: %@."), r.unreadable.prefix(20).joined(separator: ", ") + (r.unreadable.count > 20 ? ", …" : ""))
        }
        return text
    }

    func openDataFolder() { NSWorkspace.shared.open(store.folder) }
}
