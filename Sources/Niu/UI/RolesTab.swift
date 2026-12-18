import SwiftUI
import AppKit

/// Roles (PostgreSQL) or accounts (MySQL, MariaDB) of the server: a list on the left, the selected one on the right.
/// Every change becomes a statement in Review Changes (`StagedChanges`); nothing runs from here.
///
/// A change is staged when the value asked for differs from the server's and unstaged when it is set back, so the
/// controls show the server's value XOR a staged change. Passwords live in the view's SecureField until they are
/// staged; the staged statement is the only copy, in memory, until it is applied or discarded.
@Observable @MainActor
final class RolesTabModel {
    enum Engine { case postgres, mysql }

    let session: DBSession
    let driver: SQLDriver
    let engine: Engine
    let staged: StagedChanges
    @ObservationIgnored weak var workspace: DatabaseSpace?

    var loading = false
    var error: String?
    var filter = ""
    var showPredefined = false
    var selection: String?

    var pg = PGRoleSnapshot()
    var privileges: PGPrivilegeState?
    var dependents: [PGRoleDependents]?
    /// Default privileges that reach the selected role, and rules added here (per role) that have none yet.
    var defaults: [PGDefaultRule]?
    var defaultDrafts: [String: [PGDefaultRule]] = [:]
    /// Tables, views, sequences and routines of the database with the selected role's privileges.
    var objects: PGObjectList?
    var objectFilter = ""
    var objectsGrantedOnly = false
    var selectedObject: String?
    var columns: [PGColumnGrant]?
    @ObservationIgnored private var columnsGeneration = 0
    /// The role and database the detail on screen was read for: another one clears it before reading, so no tick is
    /// drawn, or staged, from a role or database that is no longer the one picked.
    @ObservationIgnored private var detailKey: String?
    /// Why default privileges or the objects could not be read.
    var extraError: String?
    /// PostgreSQL grants on schemas, tables and default privileges only in the database a session is connected to, so
    /// each database is read through a connection to it: the tab's own, an open database's, or one of the tab's (same
    /// server, sign-in and SSH tunnel; `readers`, closed with the tab). A change in a database that isn't open opens
    /// it beside the others (`openDatabase`), and its GRANT or REVOKE waits in that database's Review Changes.
    /// Nil: every database, one block each (the default); else only the one picked.
    var privilegesFilter: String?
    /// Every database's privileges for the selected role while no database is picked, in the picker's order.
    var databasePrivileges: [DatabasePrivileges] = []
    struct DatabasePrivileges: Identifiable {
        let name: String
        var state: PGPrivilegeState?
        var error: String?
        var id: String { name }
    }
    /// Databases being opened for a change made in them.
    var openingDatabases: Set<String> = []
    @ObservationIgnored private let readers = ReaderSessions()

    var my = MySQLAccountsSnapshot()
    var grants: MySQLGrants?
    /// Tables of `grantsDatabase` with the selected account's privileges.
    var tables: MySQLTableList?
    var tableFilter = ""
    var tablesGrantedOnly = false
    var selectedTable: String?
    @ObservationIgnored private var tablesGeneration = 0
    /// The database whose tables the MySQL table privileges show: the one picked, else the tab's own. Database
    /// privileges show for every database (`privilegesFilter` nil) or the one picked; SHOW GRANTS has them all.
    var grantsDatabase: String { detailDatabase }

    var detailError: String?
    var detailLoading = false
    @ObservationIgnored private var detailGeneration = 0
    /// Connection limit and expiry typed but not applied (by key), so the fields show them.
    var edits: [String: String] = [:]

    init(session: DBSession, driver: SQLDriver, workspace: DatabaseSpace) {
        self.session = session
        self.driver = driver
        self.workspace = workspace
        staged = workspace.staged
        engine = driver.dialect == .postgres ? .postgres : .mysql
        reload()
    }

    var title: String { engine == .postgres ? L("Roles") : L("Users") }

    /// What "Every so many days" starts with.
    static let defaultExpiryDays = 90

    /// Screenshots only: the section of the detail to scroll to once it has loaded ("defaults", "roles", "tables").
    static var screenshotSection: String?
    /// Screenshots only: open the New Role / New User form when the tab appears.
    static var screenshotNewForm = false

    static func screenshotScroll(_ proxy: ScrollViewProxy) async {
        guard let id = screenshotSection else { return }
        try? await Task.sleep(for: .milliseconds(400))
        proxy.scrollTo(id, anchor: .top)
    }

    // MARK: loading

    func reload() {
        let d = driver
        loading = true
        Task {
            defer { loading = false }
            do {
                switch engine {
                case .postgres:
                    pg = try await session.perform(origin: .user) { try PGRoles.load(d) }
                case .mysql:
                    my = try await session.perform(origin: .user) { try MySQLAccounts.load(d) }
                }
                error = nil
            } catch { self.error = error.localizedDescription }
            let ids = listIDs
            // A role or account created from Review Changes is selected once it exists (whatever was selected).
            let applied = awaitingCreation.filter { staged.item($0) == nil }
            awaitingCreation.removeAll { staged.item($0) == nil }
            if let id = applied.compactMap(Self.createdID(forKey:)).last(where: ids.contains) { selection = id }
            if selection == nil || !(ids.contains(selection!) || selectedNew != nil) { selection = ids.first }
            loadDetail()
        }
    }

    /// The header's count, as the list shows it: when the filter or the hidden predefined roles leave some out, "3 of
    /// 18 roles".
    nonisolated static func roleCount(shown: Int, total: Int) -> String {
        shown == total ? (shown == 1 ? L("1 role") : String(format: L("%d roles"), shown)) : String(format: L("%d of %d roles"), shown, total)
    }

    /// Accounts and roles counted as listed: system accounts (hidden unless ticked) and the filter leave some out ("2 of
    /// 5 accounts").
    nonisolated static func accountCount(shown: [MySQLAccount], all: [MySQLAccount]) -> String {
        let users = shown.filter { !$0.isRole }.count, allUsers = all.filter { !$0.isRole }.count
        let roles = shown.filter(\.isRole).count, allRoles = all.filter(\.isRole).count
        var s = users == allUsers ? (users == 1 ? L("1 account") : String(format: L("%d accounts"), users))
                                  : String(format: L("%d of %d accounts"), users, allUsers)
        if allRoles > 0 { s += " · " + roleCount(shown: roles, total: allRoles) }
        return s
    }

    /// List tag of a role or account that waits in Review Changes to be created: `new:` and its staged key.
    static let newTag = "new:"

    /// CREATE statements staged here whose role or account should be selected once it exists.
    @ObservationIgnored private var awaitingCreation: [String] = []

    /// The id the list will have for what a staged CREATE makes (`pg.role:<name>:create` → the role's name,
    /// `mysql.account:<grantee>:create` → the account's grantee).
    nonisolated static func createdID(forKey key: String) -> String? {
        guard key.hasSuffix(":create") else { return nil }
        let body = key.dropLast(":create".count)
        for prefix in ["pg.role:", "mysql.account:"] where body.hasPrefix(prefix) { return String(body.dropFirst(prefix.count)) }
        return nil
    }

    /// The selected row, when it is a role or account not created yet.
    var selectedNew: StagedChanges.Item? {
        guard let s = selection, s.hasPrefix(Self.newTag) else { return nil }
        return staged.item(String(s.dropFirst(Self.newTag.count)))
    }

    /// After staging a CREATE: its row is selected now, and the role or account it makes once applied.
    private func created(_ key: String) {
        guard staged.item(key) != nil else { return }
        awaitingCreation.append(key)
        selection = Self.newTag + key
    }

    /// Discards a staged CREATE from its detail pane; the selection goes back to the list's first row.
    func discardNew(_ item: StagedChanges.Item) {
        staged.unstage(item.key)
        awaitingCreation.removeAll { $0 == item.key }
        selection = listIDs.first
    }

    private var listIDs: [String] {
        engine == .postgres ? visibleRoles.map(\.name) : visibleAccounts.map(\.id)
    }

    func loadDetail() {
        detailGeneration += 1
        let gen = detailGeneration, d = driver
        guard let sel = selection else { privileges = nil; dependents = nil; defaults = nil; objects = nil; grants = nil; tables = nil; return }
        let key = sel + "\u{1}" + detailDatabase
        if key != detailKey {
            detailKey = key
            databasePrivileges = []
            if engine == .postgres { privileges = nil; defaults = nil; objects = nil; columns = nil; selectedObject = nil }
            readers.closeAll(except: detailDatabase)
        }
        detailLoading = true
        Task {
            defer { if gen == detailGeneration { detailLoading = false } }
            do {
                switch engine {
                case .postgres:
                    guard pg.roles.contains(where: { $0.name == sel }) else { privileges = nil; dependents = nil; return }
                    // Default privileges, objects and what blocks a drop: in the database picked, else the tab's own.
                    let (ps, d) = try await reader(detailDatabase)
                    let p = try await ps.perform(origin: .user) { try PGRoles.privileges(d, role: sel) }
                    let deps = try await ps.perform(origin: .user) { try PGRoles.dependents(d, role: sel) }
                    // These two are extras: when they fail, the rest of the role still shows, with their error in place.
                    var extra: String?
                    var defs: [PGDefaultRule]?, objs: PGObjectList?
                    do { defs = try await ps.perform(origin: .user) { try PGRoles.defaultPrivileges(d, role: sel) } }
                    catch { extra = error.localizedDescription }
                    do { objs = try await ps.perform(origin: .user) { try PGRoles.objects(d, role: sel) } }
                    catch { extra = extra ?? error.localizedDescription }
                    guard gen == detailGeneration else { return }
                    privileges = p; dependents = deps; defaults = defs; objects = objs; extraError = extra
                    if let o = selectedObject, objs?.objects.contains(where: { $0.id == o }) != true { selectedObject = nil }
                    loadColumns()
                    if privilegesFilter == nil { loadEveryDatabase(role: sel, gen: gen, home: p) } else { databasePrivileges = [] }
                case .mysql:
                    guard let a = my.accounts.first(where: { $0.id == sel }) else { grants = nil; return }
                    let nbe = my.noBackslashEscapes
                    let g = try await session.perform(origin: .user) { try MySQLAccounts.grants(d, a.ref, noBackslashEscapes: nbe) }
                    guard gen == detailGeneration else { return }
                    grants = g
                    loadTables()
                }
                detailError = nil
            } catch {
                // A kept connection that failed (an idle timeout, a server restart) is made again on the next read.
                readers.closeAll(except: nil)
                guard gen == detailGeneration else { return }
                detailError = error.localizedDescription
                privileges = nil; dependents = nil; defaults = nil; objects = nil; grants = nil; tables = nil
            }
        }
    }

    var waitingCount: Int {
        allStaged.reduce(0) { n, st in n + st.items.filter { $0.subject.hasPrefix(engine == .postgres ? "pg.role:" : "mysql.account:") }.count }
    }

    // MARK: PostgreSQL

    var visibleRoles: [PGRole] {
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return pg.roles.filter { (showPredefined || !$0.isPredefined) && (q.isEmpty || $0.name.lowercased().contains(q)) }
    }

    var selectedRole: PGRole? { pg.roles.first { $0.name == selection } }

    static func pgSubject(_ role: String) -> String { "pg.role:" + role }

    /// Statements on the role itself wait with the tab's database; grants inside a database wait with that database.
    private func stage(_ role: String, _ key: String, scope: PendingScope, _ s: PreparedStatement?) {
        if scope == .server { put(staged, role, key, .server, s) } else { stageIn(detailDatabase, role, key, s) }
    }

    private func put(_ store: StagedChanges, _ role: String, _ key: String, _ scope: PendingScope, _ s: PreparedStatement?) {
        guard let s else { return }
        store.stage(key: Self.pgSubject(role) + ":" + key, subject: Self.pgSubject(role), label: role, icon: "person.crop.circle",
                    scope: scope, s)
    }

    /// Stages in `db`'s Review Changes, opening `db` beside the other databases first when it isn't open.
    private func stageIn(_ db: String, _ role: String, _ key: String, _ s: PreparedStatement?) {
        guard let s else { return }
        if let st = store(db) { put(st, role, key, .database, s); return }
        guard let ws = workspace?.workspace, let space = ws.openDatabase(db, focus: false) else { return }
        openingDatabases.insert(db)
        Task {
            let end = Date().addingTimeInterval(30)
            while space.state == .connecting && Date() < end { try? await Task.sleep(for: .milliseconds(50)) }
            openingDatabases.remove(db)
            if case .failed(let message) = space.state {
                detailError = String(format: L("Could not open %@: %@"), db, message)
                return
            }
            // Still connecting after the wait: nothing is staged rather than staged in a database that isn't open.
            guard space.state == .ready else {
                detailError = String(format: L("Could not open %@: %@"), db, L("it took too long to connect"))
                return
            }
            put(space.staged, role, key, .database, s)
        }
    }

    /// The tab's own database.
    var homeDatabase: String { workspace?.name ?? "" }
    /// Where the default privileges, single objects and columns are read and changed: the database picked, else the tab's.
    var detailDatabase: String { privilegesFilter ?? homeDatabase }

    /// The open database `db`, ready: the tab's own or another open one.
    private func space(_ db: String) -> DatabaseSpace? {
        if db == homeDatabase { return workspace }
        return workspace?.workspace?.openSpaces.first { $0.name == db && $0.state == .ready }
    }

    /// Where changes in `db` wait; nil while `db` isn't open (nothing of it can be waiting).
    private func store(_ db: String) -> StagedChanges? { space(db)?.staged }

    private func isStagedIn(_ db: String, _ role: String, _ key: String) -> Bool { store(db)?.item(Self.pgSubject(role) + ":" + key) != nil }
    private func unstageIn(_ db: String, _ role: String, _ key: String) { store(db)?.unstage(Self.pgSubject(role) + ":" + key) }
    private func isStagedDB(_ role: String, _ key: String) -> Bool { isStagedIn(detailDatabase, role, key) }
    private func unstageDB(_ role: String, _ key: String) { unstageIn(detailDatabase, role, key) }
    private var dbStaged: StagedChanges? { store(detailDatabase) }

    /// A connection to read `db` with: the open database's, else one of the tab's own, made once and kept.
    private func reader(_ db: String) async throws -> (DBSession, SQLDriver) {
        if let sp = space(db), let d = sp.session.sql { return (sp.session, d) }
        if let r = readers.get(db), let d = r.sql { return (r, d) }
        let r = DBSession(config: WorkspaceModel.config(session.config, database: db), sharing: session)
        do { try await r.connect() } catch { r.close(); throw error }
        let kept = readers.keep(db, r)
        guard let d = kept.sql else { throw CocoaError(.featureUnsupported) }
        return (kept, d)
    }

    /// Every database's privileges, four at a time (each its own connection), each shown as soon as it is read.
    private func loadEveryDatabase(role: String, gen: Int, home: PGPrivilegeState) {
        let names = privilegesDatabases, own = detailDatabase
        databasePrivileges = names.map { DatabasePrivileges(name: $0, state: $0 == own ? home : nil) }
        Task {
            let rest = names.filter { $0 != own }
            var started = 0
            await withTaskGroup(of: DatabasePrivileges.self) { group in
                while started < rest.count {
                    // At most four read at once; each one that ends lets the next start.
                    if started >= 4, let entry = await group.next() {
                        guard show(entry, gen: gen) else { group.cancelAll(); return }
                    }
                    let db = rest[started]
                    started += 1
                    group.addTask { await self.readPrivileges(db, role: role) }
                }
                for await entry in group {
                    guard show(entry, gen: gen) else { group.cancelAll(); return }
                }
            }
        }
    }

    /// One database's privileges, read on its open space's connection, else on a connection made for this read and
    /// closed after it: the fan-out over every database never keeps more than four connections open.
    private func readPrivileges(_ db: String, role: String) async -> DatabasePrivileges {
        var entry = DatabasePrivileges(name: db)
        do {
            if let sp = space(db), let d = sp.session.sql {
                entry.state = try await sp.session.perform(origin: .user) { try PGRoles.privileges(d, role: role) }
            } else {
                let r = DBSession(config: WorkspaceModel.config(session.config, database: db), sharing: session)
                defer { r.close() }
                try await r.connect()
                guard let d = r.sql else { throw CocoaError(.featureUnsupported) }
                entry.state = try await r.perform(origin: .user) { try PGRoles.privileges(d, role: role) }
            }
        } catch { entry.error = error.localizedDescription }
        return entry
    }

    /// Puts one database's privileges in its block; false once the role or the filter changed (stop reading).
    private func show(_ entry: DatabasePrivileges, gen: Int) -> Bool {
        guard gen == detailGeneration, privilegesFilter == nil else { return false }
        if let i = databasePrivileges.firstIndex(where: { $0.name == entry.name }) { databasePrivileges[i] = entry }
        return true
    }

    /// The databases the picker offers: the connection's, with the tab's own if the list lacks it.
    var privilegesDatabases: [String] {
        var list = workspace?.databases ?? []
        for db in [homeDatabase, privilegesFilter ?? ""] where !db.isEmpty && !list.contains(db) { list.insert(db, at: 0) }
        return list
    }

    /// The database each open space's staged changes run in.
    var stagedNames: [ObjectIdentifier: String] {
        Dictionary((workspace?.workspace?.spaces ?? []).map { (ObjectIdentifier($0.staged), $0.name) }, uniquingKeysWith: { a, _ in a })
    }

    /// The staged changes of the tab's database and every other open one: a role's grants may wait in several.
    var allStaged: [StagedChanges] {
        [staged] + (workspace?.workspace?.spaces ?? []).map(\.staged).filter { $0 !== staged }
    }

    /// The tab closed or its connection did: the connections it made for other databases close now, not when the
    /// model is freed (a read still waiting would keep them, and the shared SSH tunnel, open).
    func close() { readers.closeAll(except: nil) }

    /// nil: every database.
    func choosePrivilegesDatabase(_ name: String?) {
        guard name != privilegesFilter else { return }
        privilegesFilter = name
        if name != nil { databasePrivileges = [] }
        loadDetail()
    }

    private func isStaged(_ role: String, _ key: String) -> Bool { staged.item(Self.pgSubject(role) + ":" + key) != nil }

    func isWaiting(_ r: PGRole, _ key: String) -> Bool { isStaged(r.name, key) }

    private func unstage(_ role: String, _ key: String) { staged.unstage(Self.pgSubject(role) + ":" + key) }

    /// Rename or drop waiting for this role: nothing else of it can change until they are applied or discarded.
    func pgLocked(_ role: String) -> String? {
        if let r = staged.item(Self.pgSubject(role) + ":drop") { return r.statement.shown }
        if let r = staged.item(Self.pgSubject(role) + ":rename") { return r.statement.shown }
        return nil
    }

    /// New roles waiting in Review Changes.
    var pendingNewRoles: [StagedChanges.Item] { staged.items.filter { $0.key.hasPrefix("pg.role:") && $0.key.hasSuffix(":create") } }

    func attribute(_ r: PGRole, _ a: PGRoleAttribute) -> Bool { r.has(a) != isStaged(r.name, "attr:" + a.rawValue) }

    func setAttribute(_ r: PGRole, _ a: PGRoleAttribute, _ on: Bool) {
        if on == r.has(a) { unstage(r.name, "attr:" + a.rawValue) }
        else { stage(r.name, "attr:" + a.rawValue, scope: .server, PGRoleSQL.setAttribute(r.name, a, on)) }
    }

    /// The staged value while its change waits, else the server's.
    func connectionLimitText(_ r: PGRole) -> String {
        (isStaged(r.name, "connlimit") ? edits[r.name + ":connlimit"] : nil) ?? String(r.connectionLimit)
    }

    /// "" or -1: no limit. Not a number: refused.
    func setConnectionLimit(_ r: PGRole, _ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard let n = t.isEmpty ? -1 : Int(t), n >= -1 else { return false }
        if n == r.connectionLimit { unstage(r.name, "connlimit"); edits[r.name + ":connlimit"] = nil }
        else { stage(r.name, "connlimit", scope: .server, PGRoleSQL.setConnectionLimit(r.name, n)); edits[r.name + ":connlimit"] = String(n) }
        return true
    }

    func validUntilText(_ r: PGRole) -> String {
        (isStaged(r.name, "validuntil") ? edits[r.name + ":validuntil"] : nil) ?? (r.validUntil ?? "")
    }

    func setValidUntil(_ r: PGRole, _ text: String) {
        let t = text.trimmingCharacters(in: .whitespaces)
        if t == (r.validUntil ?? "") { unstage(r.name, "validuntil"); edits[r.name + ":validuntil"] = nil }
        else { stage(r.name, "validuntil", scope: .server, PGRoleSQL.setValidUntil(r.name, t)); edits[r.name + ":validuntil"] = t }
    }

    func setPassword(_ r: PGRole, _ password: String?) {
        stage(r.name, "password", scope: .server, PGRoleSQL.setPassword(r.name, password))
    }

    func isMember(_ r: PGRole, of parent: String) -> Bool { r.memberOf.contains(parent) != isStaged(r.name, "member:" + parent) }

    func setMember(_ r: PGRole, of parent: String, _ on: Bool) {
        if on == r.memberOf.contains(parent) { unstage(r.name, "member:" + parent) }
        else { stage(r.name, "member:" + parent, scope: .server, PGRoleSQL.membership(r.name, in: parent, grant: on)) }
    }

    // The database, schema and all-tables privileges of one database: `in` names it (nil: the one in `privileges`).

    func databasePrivilege(_ p: String, in st: PGPrivilegeState? = nil) -> Bool {
        guard let r = selectedRole, let s = st ?? privileges else { return false }
        return s.databaseDirect.contains(p) != isStagedIn(s.database, r.name, "db:\(s.database):\(p)")
    }

    func setDatabasePrivilege(_ p: String, _ on: Bool, in st: PGPrivilegeState? = nil) {
        guard let r = selectedRole, let s = st ?? privileges else { return }
        let key = "db:\(s.database):\(p)"
        if on == s.databaseDirect.contains(p) { unstageIn(s.database, r.name, key) }
        else { stageIn(s.database, r.name, key, PGRoleSQL.database(p, on: s.database, role: r.name, grant: on)) }
    }

    func schemaPrivilege(_ schema: PGPrivilegeState.Schema, _ p: String, in db: String? = nil) -> Bool {
        guard let r = selectedRole else { return false }
        return schema.direct.contains(p) != isStagedIn(db ?? detailDatabase, r.name, "schema:\(schema.name):\(p)")
    }

    func setSchemaPrivilege(_ schema: PGPrivilegeState.Schema, _ p: String, _ on: Bool, in db: String? = nil) {
        guard let r = selectedRole else { return }
        let db = db ?? detailDatabase, key = "schema:\(schema.name):\(p)"
        if on == schema.direct.contains(p) { unstageIn(db, r.name, key) }
        else { stageIn(db, r.name, key, PGRoleSQL.schema(p, on: schema.name, role: r.name, grant: on)) }
    }

    /// The GRANT (true) or REVOKE (false) waiting for every table of the schema, if any.
    func tablesStaged(_ schema: String, _ p: String, in db: String? = nil) -> Bool? {
        guard let r = selectedRole, let it = store(db ?? detailDatabase)?.item(Self.pgSubject(r.name) + ":tables:\(schema):\(p)") else { return nil }
        return it.statement.sql.hasPrefix("GRANT")
    }

    func setAllTables(_ schema: String, _ p: String, grant: Bool?, in db: String? = nil) {
        guard let r = selectedRole else { return }
        let db = db ?? detailDatabase, key = "tables:\(schema):\(p)"
        guard let grant else { unstageIn(db, r.name, key); return }
        stageIn(db, r.name, key, PGRoleSQL.allTables(p, in: schema, role: r.name, grant: grant))
    }

    // Default privileges (ALTER DEFAULT PRIVILEGES): per database, like the grants above.

    /// The server's rules for the selected role, then the ones added here that the server has no entry for yet.
    var defaultRules: [PGDefaultRule] {
        guard let r = selectedRole else { return [] }
        let server = defaults ?? []
        let ids = Set(server.map(\.id))
        return server + (defaultDrafts[r.name] ?? []).filter { !ids.contains($0.id) }
    }

    private func defaultKey(_ rule: PGDefaultRule, _ p: String) -> String { "defacl:\(rule.id):\(p)" }

    func defaultPrivilege(_ rule: PGDefaultRule, _ p: String) -> Bool {
        guard let r = selectedRole else { return false }
        return rule.privileges.contains(p) != isStagedDB(r.name, defaultKey(rule, p))
    }

    func isDefaultWaiting(_ rule: PGDefaultRule, _ p: String) -> Bool { selectedRole.map { isStagedDB($0.name, defaultKey(rule, p)) } ?? false }

    func setDefaultPrivilege(_ rule: PGDefaultRule, _ p: String, _ on: Bool) {
        guard let r = selectedRole else { return }
        let key = defaultKey(rule, p)
        if on == rule.privileges.contains(p) { unstageDB(r.name, key); return }
        stage(r.name, key, scope: .database, PGRoleSQL.defaultPrivilege(p, type: rule.type, grantor: rule.grantor, schema: rule.schema,
                                                                       role: r.name, grant: on))
    }

    /// A rule to tick privileges in: shown until the tab closes, staged only when something is ticked.
    func addDefaultRule(grantor: String, schema: String?, type: PGDefaultObjectType) {
        guard let r = selectedRole else { return }
        let rule = PGDefaultRule(grantor: grantor, schema: type.perSchema ? schema : nil, type: type, privileges: [])
        guard !defaultRules.contains(where: { $0.id == rule.id }) else { return }
        defaultDrafts[r.name, default: []].append(rule)
    }

    // Privileges on single objects (and on their columns).

    var visibleObjects: [PGObjectGrant] {
        guard let list = objects?.objects, let r = selectedRole else { return [] }
        let q = objectFilter.trimmingCharacters(in: .whitespaces).lowercased()
        return list.filter { o in
            (q.isEmpty || o.ref.display.lowercased().contains(q))
                && (!objectsGrantedOnly || !o.direct.isEmpty || o.columnGrants || o.owner == r.name || isObjectWaiting(o))
        }
    }

    var selectedObjectGrant: PGObjectGrant? { objects?.objects.first { $0.id == selectedObject } }

    private func objectKey(_ o: PGObjectRef, _ p: String) -> String { "obj:\(o.id):\(p)" }
    private func columnKey(_ o: PGObjectRef, _ c: String, _ p: String) -> String { "col:\(o.id)\u{1f}\(c):\(p)" }

    func isObjectWaiting(_ o: PGObjectGrant) -> Bool {
        guard let r = selectedRole else { return false }
        let prefix = Self.pgSubject(r.name) + ":"
        return (dbStaged?.items ?? []).contains { $0.key.hasPrefix(prefix + "obj:\(o.id):") || $0.key.hasPrefix(prefix + "col:\(o.id)\u{1f}") }
    }

    func objectPrivilege(_ o: PGObjectGrant, _ p: String) -> Bool {
        guard let r = selectedRole else { return false }
        return o.direct.contains(p) != isStagedDB(r.name, objectKey(o.ref, p))
    }

    func setObjectPrivilege(_ o: PGObjectGrant, _ p: String, _ on: Bool) {
        guard let r = selectedRole else { return }
        let key = objectKey(o.ref, p)
        if on == o.direct.contains(p) { unstageDB(r.name, key); return }
        stage(r.name, key, scope: .database, PGRoleSQL.object(p, on: o.ref, role: r.name, grant: on))
    }

    func columnPrivilege(_ c: PGColumnGrant, _ p: String) -> Bool {
        guard let r = selectedRole, let o = selectedObjectGrant else { return false }
        return c.direct.contains(p) != isStagedDB(r.name, columnKey(o.ref, c.name, p))
    }

    func setColumnPrivilege(_ c: PGColumnGrant, _ p: String, _ on: Bool) {
        guard let r = selectedRole, let o = selectedObjectGrant else { return }
        let key = columnKey(o.ref, c.name, p)
        if on == c.direct.contains(p) { unstageDB(r.name, key); return }
        stage(r.name, key, scope: .database, PGRoleSQL.column(p, c.name, on: o.ref, role: r.name, grant: on))
    }

    /// The columns of the selected table or view, for its column privileges.
    func loadColumns() {
        columnsGeneration += 1
        let gen = columnsGeneration, db = detailDatabase
        guard let r = selectedRole?.name, let o = selectedObjectGrant?.ref, o.isRelation else { columns = nil; return }
        Task {
            guard let (ps, d) = try? await reader(db) else { if gen == columnsGeneration { columns = nil }; return }
            let c = try? await ps.perform(origin: .user) { try PGRoles.columns(d, role: r, of: o) }
            guard gen == columnsGeneration else { return }
            columns = c
        }
    }

    func stageCreate(_ new: PGRoleSQL.NewRole) {
        stage(new.name, "create", scope: .server, PGRoleSQL.create(new))
        created(Self.pgSubject(new.name) + ":create")
    }

    func stageRename(_ r: PGRole, to name: String) {
        guard !name.isEmpty, name != r.name else { return }
        stage(r.name, "rename", scope: .server, PGRoleSQL.rename(r.name, to: name))
    }

    func stageDrop(_ r: PGRole) {
        stage(r.name, "drop", scope: .server, PGRoleSQL.drop(r.name))
        workspace?.reviewing = true
    }

    // MARK: MySQL

    var visibleAccounts: [MySQLAccount] {
        let q = filter.trimmingCharacters(in: .whitespaces).lowercased()
        return my.accounts.filter { a in
            (showPredefined || !Self.isSystemAccount(a.ref)) && (q.isEmpty || "\(a.ref.user)@\(a.ref.host)".lowercased().contains(q))
        }
    }

    /// The servers' own accounts (mysql.sys, mysql.session, mysql.infoschema, mariadb.sys).
    static func isSystemAccount(_ a: MySQLAccountRef) -> Bool {
        ["mysql.sys", "mysql.session", "mysql.infoschema", "mariadb.sys"].contains(a.user) && a.host == "localhost"
    }

    var selectedAccount: MySQLAccount? { my.accounts.first { $0.id == selection } }

    static func mySubject(_ a: MySQLAccountRef) -> String { "mysql.account:" + a.grantee }

    private func stage(_ a: MySQLAccountRef, _ key: String, _ s: PreparedStatement?) {
        guard let s else { return }
        staged.stage(key: Self.mySubject(a) + ":" + key, subject: Self.mySubject(a), label: a.display,
                     icon: "person.crop.circle", scope: .server, s)
    }

    private func isStaged(_ a: MySQLAccountRef, _ key: String) -> Bool { staged.item(Self.mySubject(a) + ":" + key) != nil }

    private func unstage(_ a: MySQLAccountRef, _ key: String) { staged.unstage(Self.mySubject(a) + ":" + key) }

    func myLocked(_ a: MySQLAccountRef) -> String? {
        if let r = staged.item(Self.mySubject(a) + ":drop") { return r.statement.shown }
        if let r = staged.item(Self.mySubject(a) + ":rename") { return r.statement.shown }
        return nil
    }

    var pendingNewAccounts: [StagedChanges.Item] {
        staged.items.filter { $0.key.hasPrefix("mysql.account:") && $0.key.hasSuffix(":create") }
    }

    func isLocked(_ a: MySQLAccount) -> Bool { (a.locked ?? false) != isStaged(a.ref, "lock") }

    func setLocked(_ a: MySQLAccount, _ on: Bool) {
        if on == (a.locked ?? false) { unstage(a.ref, "lock") } else { stage(a.ref, "lock", MySQLAccountSQL.lock(a.ref, on)) }
    }

    func setPassword(_ a: MySQLAccount, _ pw: String) {
        stage(a.ref, "password", MySQLAccountSQL.setPassword(a.ref, pw, flavor: my.flavor, noBackslashEscapes: my.noBackslashEscapes))
    }

    func globalPrivilege(_ p: String) -> Bool {
        guard let a = selectedAccount, let g = grants else { return false }
        return g.global.contains(p) != isStaged(a.ref, "global:" + p)
    }

    func setGlobalPrivilege(_ p: String, _ on: Bool) {
        guard let a = selectedAccount, let g = grants else { return }
        if on == g.global.contains(p) { unstage(a.ref, "global:" + p) }
        else { stage(a.ref, "global:" + p, MySQLAccountSQL.privilege(p, database: nil, account: a.ref, grant: on)) }
    }

    /// The pattern of an existing grant that names exactly `database`.
    private func pattern(for database: String) -> String? {
        grants?.databases.keys.first { MySQLAccountSQL.databaseName(ofPattern: $0) == database }
    }

    /// What the server grants the selected account on exactly `db` (not through a pattern).
    func serverDatabasePrivileges(_ db: String) -> Set<String> {
        guard let g = grants, let pat = pattern(for: db) else { return [] }
        return g.databases[pat] ?? []
    }

    /// The databases whose privileges show: every one (the picker's list) or the one picked.
    var myPrivilegeDatabases: [String] {
        if let f = privilegesFilter { return [f] }
        return privilegesDatabases.filter { !$0.isEmpty }
    }

    func databasePrivilegeMy(_ p: String, in db: String? = nil) -> Bool {
        let db = db ?? grantsDatabase
        guard let a = selectedAccount else { return false }
        return serverDatabasePrivileges(db).contains(p) != isStaged(a.ref, "db:\(db):\(p)")
    }

    func setDatabasePrivilegeMy(_ p: String, _ on: Bool, in db: String? = nil) {
        let db = db ?? grantsDatabase
        guard let a = selectedAccount, !db.isEmpty else { return }
        let key = "db:\(db):\(p)"
        if on == serverDatabasePrivileges(db).contains(p) { unstage(a.ref, key); return }
        stage(a.ref, key, MySQLAccountSQL.privilege(p, database: db, pattern: on ? nil : pattern(for: db), account: a.ref, grant: on))
    }

    // Roles (MySQL 8, MariaDB).

    /// The roles granted to the account, with those waiting to be granted, and without those waiting to be revoked.
    func grantedRoles(_ a: MySQLAccount) -> [MySQLAccountRef] {
        let server = (my.roleGrants[a.ref] ?? []).map(\.role)
        let added = my.roles.map(\.ref).filter { !server.contains($0) && isStaged(a.ref, "role:" + $0.grantee) }
        return server + added
    }

    func hasRole(_ a: MySQLAccount, _ role: MySQLAccountRef) -> Bool {
        let server = my.roleGrants[a.ref]?.contains { $0.role == role } ?? false
        return server != isStaged(a.ref, "role:" + role.grantee)
    }

    func serverHasRole(_ a: MySQLAccount, _ role: MySQLAccountRef) -> Bool { my.roleGrants[a.ref]?.contains { $0.role == role } ?? false }

    func setRole(_ a: MySQLAccount, _ role: MySQLAccountRef, _ on: Bool) {
        if on == serverHasRole(a, role) { unstage(a.ref, "role:" + role.grantee); return }
        stage(a.ref, "role:" + role.grantee, MySQLAccountSQL.role(role, to: a.ref, grant: on))
    }

    /// Default roles typed but not applied, by account.
    private var defaultRoleEdits: [String: [MySQLAccountRef]] = [:]

    func defaultRoles(_ a: MySQLAccount) -> [MySQLAccountRef] {
        (isStaged(a.ref, "defaultroles") ? defaultRoleEdits[a.id] : nil) ?? (my.defaultRoles[a.ref] ?? [])
    }

    func isDefaultRolesWaiting(_ a: MySQLAccount) -> Bool { isStaged(a.ref, "defaultroles") }

    func setDefaultRoles(_ a: MySQLAccount, _ roles: [MySQLAccountRef]) {
        if Set(roles) == Set(my.defaultRoles[a.ref] ?? []) { unstage(a.ref, "defaultroles"); defaultRoleEdits[a.id] = nil; return }
        defaultRoleEdits[a.id] = roles
        stage(a.ref, "defaultroles", MySQLAccountSQL.defaultRoles(roles, for: a.ref, flavor: my.flavor))
    }

    func stageCreateRole(name: String, host: String) {
        let r = MySQLAccountRef(user: name, host: my.flavor == .mariadb ? "" : (host.isEmpty ? "%" : host), hostless: my.flavor == .mariadb)
        stage(r, "create", MySQLAccountSQL.createRole(r))
        created(Self.mySubject(r) + ":create")
    }

    // Limits, password expiry, TLS.

    /// Limits typed but not applied (by account and limit), so the fields show them.
    private var limitEdits: [String: Int] = [:]

    func limitText(_ a: MySQLAccount, _ l: MySQLAccountSQL.Limit) -> String {
        let n = (isStaged(a.ref, "limit:" + l.rawValue) ? limitEdits[a.id + l.rawValue] : nil) ?? a.limits[l] ?? 0
        return n == 0 ? "" : String(n)
    }

    func isLimitWaiting(_ a: MySQLAccount, _ l: MySQLAccountSQL.Limit) -> Bool { isStaged(a.ref, "limit:" + l.rawValue) }

    /// "" or 0: no limit. Not a number: refused.
    func setLimit(_ a: MySQLAccount, _ l: MySQLAccountSQL.Limit, _ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard let n = t.isEmpty ? 0 : Int(t), n >= 0 else { return false }
        if n == (a.limits[l] ?? 0) { unstage(a.ref, "limit:" + l.rawValue); limitEdits[a.id + l.rawValue] = nil; return true }
        limitEdits[a.id + l.rawValue] = n
        stage(a.ref, "limit:" + l.rawValue, MySQLAccountSQL.limit(l, n, for: a.ref))
        return true
    }

    private var expiryEdits: [String: MySQLAccountSQL.Expiry] = [:]

    /// The account's lifetime rule: the server's, or the one waiting.
    func expiry(_ a: MySQLAccount) -> MySQLAccountSQL.Expiry {
        if isStaged(a.ref, "expiry"), let e = expiryEdits[a.id] { return e }
        return Self.serverExpiry(a)
    }

    static func serverExpiry(_ a: MySQLAccount) -> MySQLAccountSQL.Expiry {
        switch a.passwordLifetime { case nil: return .serverDefault; case 0?: return .never; case let n?: return .days(n) }
    }

    func isExpiryWaiting(_ a: MySQLAccount) -> Bool { isStaged(a.ref, "expiry") }

    func setExpiry(_ a: MySQLAccount, _ e: MySQLAccountSQL.Expiry) {
        if e == Self.serverExpiry(a) { unstage(a.ref, "expiry"); expiryEdits[a.id] = nil; return }
        guard let s = MySQLAccountSQL.expiry(e, for: a.ref) else { return }
        expiryEdits[a.id] = e
        stage(a.ref, "expiry", s)
    }

    func isExpireNowWaiting(_ a: MySQLAccount) -> Bool { isStaged(a.ref, "expirenow") }

    func setExpireNow(_ a: MySQLAccount, _ on: Bool) {
        if on { if let s = MySQLAccountSQL.expiry(.now, for: a.ref) { stage(a.ref, "expirenow", s) } } else { unstage(a.ref, "expirenow") }
    }

    func require(_ a: MySQLAccount) -> MySQLAccountSQL.Require? {
        if let it = staged.item(Self.mySubject(a.ref) + ":require") {
            return MySQLAccountSQL.Require.allCases.first { it.statement.sql.hasSuffix("REQUIRE " + $0.rawValue) }
        }
        return a.sslType.flatMap(MySQLAccountSQL.Require.init(sslType:))
    }

    func isRequireWaiting(_ a: MySQLAccount) -> Bool { isStaged(a.ref, "require") }

    func setRequire(_ a: MySQLAccount, _ r: MySQLAccountSQL.Require) {
        if r == a.sslType.flatMap(MySQLAccountSQL.Require.init(sslType:)) { unstage(a.ref, "require"); return }
        stage(a.ref, "require", MySQLAccountSQL.require(r, for: a.ref))
    }

    // Table privileges of the database picked above.

    func loadTables() {
        tablesGeneration += 1
        let gen = tablesGeneration, d = driver, db = grantsDatabase, nbe = my.noBackslashEscapes
        guard let a = selectedAccount?.ref, !db.isEmpty else { tables = nil; return }
        Task {
            let t = try? await session.perform(origin: .user) { try MySQLAccounts.tables(d, a, database: db, noBackslashEscapes: nbe) }
            guard gen == tablesGeneration else { return }
            tables = t
            if let sel = selectedTable, t?.tables.contains(where: { $0.name == sel }) != true { selectedTable = nil }
        }
    }

    private func tableKey(_ db: String, _ t: String, _ p: String) -> String { "table:\(db)\u{1f}\(t):\(p)" }

    func isTableWaiting(_ t: MySQLTableGrant) -> Bool {
        guard let a = selectedAccount, let db = tables?.database else { return false }
        return staged.items.contains { $0.key.hasPrefix(Self.mySubject(a.ref) + ":" + "table:\(db)\u{1f}\(t.name):") }
    }

    var visibleTables: [MySQLTableGrant] {
        let q = tableFilter.trimmingCharacters(in: .whitespaces).lowercased()
        return (tables?.tables ?? []).filter { t in
            (q.isEmpty || t.name.lowercased().contains(q)) && (!tablesGrantedOnly || !t.privileges.isEmpty || isTableWaiting(t))
        }
    }

    var selectedTableGrant: MySQLTableGrant? { tables?.tables.first { $0.name == selectedTable } }

    func tablePrivilege(_ t: MySQLTableGrant, _ p: String) -> Bool {
        guard let a = selectedAccount, let db = tables?.database else { return false }
        return t.privileges.contains(p) != isStaged(a.ref, tableKey(db, t.name, p))
    }

    func setTablePrivilege(_ t: MySQLTableGrant, _ p: String, _ on: Bool) {
        guard let a = selectedAccount, let db = tables?.database else { return }
        let key = tableKey(db, t.name, p)
        if on == t.privileges.contains(p) { unstage(a.ref, key); return }
        stage(a.ref, key, MySQLAccountSQL.tablePrivilege(p, database: db, table: t.name, account: a.ref, grant: on))
    }

    func stageCreate(user: String, host: String, password: String?) {
        let a = MySQLAccountRef(user: user, host: host.isEmpty ? "%" : host)
        stage(a, "create", MySQLAccountSQL.create(a, password: password, noBackslashEscapes: my.noBackslashEscapes))
        created(Self.mySubject(a) + ":create")
    }

    func stageRename(_ a: MySQLAccount, user: String, host: String) {
        let b = MySQLAccountRef(user: user, host: host.isEmpty ? "%" : host)
        guard b != a.ref, !user.isEmpty else { return }
        stage(a.ref, "rename", MySQLAccountSQL.rename(a.ref, to: b))
    }

    func stageDrop(_ a: MySQLAccount) {
        stage(a.ref, "drop", a.isRole ? MySQLAccountSQL.dropRole(a.ref) : MySQLAccountSQL.drop(a.ref))
        workspace?.reviewing = true
    }

    /// The connection's own account may change its password without CREATE USER.
    func isMe(_ a: MySQLAccountRef) -> Bool { a == my.current }
}

// MARK: - Views

enum RolesSheet: Identifiable {
    case newRole, newMySQLRole, rename(String)
    var id: String {
        switch self {
        case .rename(let n): return "rename:" + n
        case .newMySQLRole: return "new-role"
        case .newRole: return "new"
        }
    }
}

struct RolesTabView: View {
    @Bindable var model: RolesTabModel
    @State private var sheet: RolesSheet?

    private var subtitle: String {
        switch model.engine {
        case .postgres:
            var s = RolesTabModel.roleCount(shown: model.visibleRoles.count, total: model.pg.roles.count)
            if !model.pg.me.isEmpty { s += " · " + String(format: L("connected as %@"), model.pg.me) }
            return s
        case .mysql:
            var s = RolesTabModel.accountCount(shown: model.visibleAccounts, all: model.my.accounts)
            if let c = model.my.current { s += " · " + String(format: L("connected as %@"), "\(c.user)@\(c.host)") }
            // "11.8.10-MariaDB-ubu2404": the build suffix only pushed "connected as" into the truncation.
            var v = model.my.version
            if let r = v.range(of: "-MariaDB") { v = String(v[..<r.upperBound]) }
            if !v.isEmpty { s += " · " + v }
            return s
        }
    }

    private var canCreate: Bool { model.engine == .postgres ? model.pg.canManageRoles : model.my.canManageAccounts }

    var body: some View {
        VStack(spacing: 0) {
            TabHeader(title: model.title, subtitle: subtitle) {
                if model.loading { ProgressView().controlSize(.small) }
                if model.waitingCount > 0 {
                    Text(verbatim: model.waitingCount == 1 ? L("1 change waiting") : String(format: L("%d changes waiting"), model.waitingCount))
                        .font(.callout).foregroundStyle(.orange)
                    Button("Review…") { model.workspace?.reviewing = true }.primaryButton()
                }
                Button { model.reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                if model.engine == .mysql && model.my.rolesReadable {
                    Button { sheet = .newMySQLRole } label: { Label("New Role…", systemImage: "person.2.badge.plus") }
                        .disabled(!canCreate)
                        .help(canCreate ? "" : L("Your account does not have the CREATE USER privilege"))
                }
                Button { sheet = .newRole } label: { Label(model.engine == .postgres ? L("New Role…") : L("New User…"), systemImage: "plus") }
                    .disabled(!canCreate)
                    .help(canCreate ? "" : (model.engine == .postgres ? L("Your role has neither SUPERUSER nor CREATEROLE")
                                                                     : L("Your account does not have the CREATE USER privilege")))
            }
            Divider()
            if let e = model.error { ErrorBanner(text: e) { model.error = nil }; Divider() }
            if let limited = model.my.limited, model.engine == .mysql {
                NoteBar(text: L("This account cannot read mysql.user: only its own account is listed.") + "\n" + limited)
                Divider()
            }
            SidePaneSplit(edge: .leading, width: 250, minWidth: 190, maxWidth: 420) {
                list
            } main: {
                detail.frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: model.selection) { _, _ in model.loadDetail() }
        .onAppear { if RolesTabModel.screenshotNewForm { RolesTabModel.screenshotNewForm = false; sheet = .newRole } }
        .appSheet(item: $sheet) { s in
            Group {
                switch s {
                case .newRole:
                    if model.engine == .postgres {
                        NewPGRoleSheet(super: model.pg.meSuperuser) { new in sheet = nil; if let new { model.stageCreate(new) } }
                    } else {
                        MySQLAccountSheet(title: L("New User"), user: "", host: "%", askPassword: true) { r in
                            sheet = nil
                            if let r { model.stageCreate(user: r.user, host: r.host, password: r.password) }
                        }
                    }
                case .newMySQLRole:
                    MySQLAccountSheet(title: L("New Role"), user: "", host: "%", askPassword: false, askHost: model.my.flavor == .mysql,
                                      nameLabel: L("Name")) { r in
                        sheet = nil
                        if let r { model.stageCreateRole(name: r.user, host: r.host) }
                    }
                case .rename(let id):
                    if model.engine == .postgres, let r = model.pg.roles.first(where: { $0.name == id }) {
                        NamePrompt(title: String(format: L("Rename %@"), r.name),
                                   detail: L("A role with an MD5 password loses it when renamed (the name is part of the hash)."),
                                   text: r.name) { name in sheet = nil; if let name { model.stageRename(r, to: name) } }
                    } else if let a = model.my.accounts.first(where: { $0.id == id }) {
                        MySQLAccountSheet(title: String(format: L("Rename %@"), a.ref.display), user: a.ref.user,
                                          host: a.ref.host, askPassword: false) { r in
                            sheet = nil
                            if let r { model.stageRename(a, user: r.user, host: r.host) }
                        }
                    }
                }
            }
            .environment(\.locale, Localization.locale)
        }
    }

    // MARK: list

    private var list: some View {
        VStack(spacing: 0) {
            TextField("", text: $model.filter, prompt: Text("Filter"))
                .textFieldStyle(.roundedBorder).controlSize(.small)
                .padding(8)
            List(selection: $model.selection) {
                switch model.engine {
                case .postgres:
                    ForEach(model.visibleRoles) { r in
                        RoleRow(name: r.name, icon: r.has(.login) ? "person" : "person.2",
                                badge: r.has(.superuser) ? L("superuser") : nil,
                                waiting: !model.staged.items(subject: RolesTabModel.pgSubject(r.name)).isEmpty)
                            .tag(r.name)
                    }
                    ForEach(model.pendingNewRoles) { it in newRow(it.label).tag(RolesTabModel.newTag + it.key) }
                case .mysql:
                    ForEach(model.visibleAccounts) { a in
                        RoleRow(name: a.ref.display, icon: a.isRole ? "person.2" : a.locked == true ? "person.badge.key" : "person",
                                badge: a.isRole ? L("role") : a.locked == true ? L("locked") : nil,
                                waiting: !model.staged.items(subject: RolesTabModel.mySubject(a.ref)).isEmpty)
                            .tag(a.id)
                    }
                    ForEach(model.pendingNewAccounts) { it in newRow(it.label).tag(RolesTabModel.newTag + it.key) }
                }
            }
            .listStyle(.inset)
            Divider()
            BottomBar {
                Toggle(model.engine == .postgres ? L("Predefined roles") : L("System accounts"), isOn: $model.showPredefined)
                    .toggleStyle(.checkbox)
                Spacer()
            }
        }
    }

    private func newRow(_ name: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "person.badge.plus").foregroundStyle(.orange)
            Text(verbatim: name).italic().lineLimit(1)
            Spacer()
            Text("new").font(.caption).foregroundStyle(.orange)
        }
        .help("Created when the changes are applied")
    }

    // MARK: detail

    @ViewBuilder private var detail: some View {
        if model.engine == .postgres, let r = model.selectedRole {
            PGRoleDetail(model: model, role: r, rename: { sheet = .rename(r.name) })
        } else if model.engine == .mysql, let a = model.selectedAccount {
            MySQLAccountDetail(model: model, account: a, rename: { sheet = .rename(a.id) })
        } else if let it = model.selectedNew {
            NewStagedDetail(model: model, item: it)
        } else {
            Text(model.loading ? L("Loading…") : L("Select a role or account")).foregroundStyle(.secondary)
        }
    }
}

/// A role or account that waits in Review Changes to be created: what will run, and that it exists only after Apply.
private struct NewStagedDetail: View {
    let model: RolesTabModel
    let item: StagedChanges.Item

    private var isRole: Bool { item.key.hasPrefix("pg.role:") || item.statement.sql.uppercased().hasPrefix("CREATE ROLE") }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Image(systemName: "person.badge.plus").foregroundStyle(.orange)
                Text(verbatim: item.label).font(.title3.weight(.semibold))
                Text("new").font(.caption).foregroundStyle(.orange)
            }
            Text(verbatim: isRole ? L("This role does not exist yet: it is created when you apply the changes in Review Changes.")
                                  : L("This account does not exist yet: it is created when you apply the changes in Review Changes."))
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            // `shown` hides the password.
            Text(verbatim: item.statement.shown)
                .font(.system(size: 12, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.secondary.opacity(0.08)))
            HStack {
                Button("Review…") { model.workspace?.reviewing = true }
                Button("Discard", role: .destructive) { model.discardNew(item) }
                Spacer()
            }
            Spacer()
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct RoleRow: View {
    let name: String
    let icon: String
    let badge: String?
    let waiting: Bool

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).foregroundStyle(.secondary).frame(width: 18)
            Text(verbatim: name).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            if let badge { Text(verbatim: badge).font(.caption).foregroundStyle(.secondary) }
            if waiting { Circle().fill(Color.orange).frame(width: 7, height: 7).help("Changes waiting in Review Changes") }
        }
    }
}

/// A line of context above content (a permission the connection lacks, a rename waiting).
struct NoteBar: View {
    let text: String
    var color: Color = .orange

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "info.circle.fill").foregroundStyle(color)
            Text(verbatim: text).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(color.opacity(0.1))
    }
}

/// The statements waiting for one role or account, each with a button that takes it back.
private struct WaitingSection: View {
    /// The tab's database first, then the other open ones (named beside their statements: a GRANT on a schema says
    /// nothing of the database it runs in).
    let staged: [StagedChanges]
    var names: [ObjectIdentifier: String] = [:]
    let subject: String

    var body: some View {
        let items = staged.flatMap { st in st.items(subject: subject).map { (st, $0) } }
        if !items.isEmpty {
            Section {
                ForEach(items, id: \.1.id) { st, it in
                    HStack(alignment: .firstTextBaseline) {
                        Text(verbatim: it.statement.shown).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if st !== staged.first, let db = names[ObjectIdentifier(st)] {
                            Text(verbatim: String(format: L("in %@"), db)).font(.caption).foregroundStyle(.secondary)
                        }
                        Button { st.unstage(id: it.id) } label: { Image(systemName: "arrow.uturn.backward") }
                            .buttonStyle(.borderless).iconControl(L("Discard this change"))
                    }
                }
            } header: {
                Text("Waiting to run (Review Changes)")
            }
        }
    }
}

/// The Roles tab's own connections to databases that aren't open, closed when the tab goes.
final class ReaderSessions: @unchecked Sendable {
    private let lock = NSLock()
    private var sessions: [String: DBSession] = [:]

    func get(_ db: String) -> DBSession? { lock.withLock { sessions[db] } }

    /// Closes every connection but `db`'s (nil: all of them): only the database the detail reads keeps one.
    func closeAll(except db: String?) {
        let gone: [DBSession] = lock.withLock {
            let g = sessions.filter { $0.key != db }.map(\.value)
            sessions = sessions.filter { $0.key == db }
            return g
        }
        for s in gone { s.close() }
    }

    /// Keeps `s` unless one for `db` came first: then `s` closes and that one is returned.
    func keep(_ db: String, _ s: DBSession) -> DBSession {
        let kept: DBSession = lock.withLock {
            if let first = sessions[db] { return first }
            sessions[db] = s
            return s
        }
        if kept !== s { s.close() }
        return kept
    }

    deinit { for s in sessions.values { s.close() } }
}

/// A toggle whose label turns orange while its change waits.
@MainActor
func pendingToggle(_ title: String, on: Bool, server: Bool, disabled: Bool = false, help: String = "",
                           set: @escaping @MainActor @Sendable (Bool) -> Void) -> some View {
    // A closure, not `set` itself: handing the function over made Swift 6.3's compiler crash (a thunk it could not emit).
    Toggle(isOn: Binding(get: { on }, set: { set($0) })) {
        Text(verbatim: title).foregroundStyle(on != server ? Color.orange : .primary)
    }
    .disabled(disabled)
    .help(help)
}

// MARK: PostgreSQL detail

private struct PGRoleDetail: View {
    let model: RolesTabModel
    let role: PGRole
    let rename: () -> Void
    @State private var password = ""
    @State private var connLimit = ""
    @State private var validUntil = ""

    private static let attributeTitles: [(PGRoleAttribute, String)] = [
        (.login, "Can log in (LOGIN)"), (.superuser, "Superuser (SUPERUSER)"), (.createdb, "Can create databases (CREATEDB)"),
        (.createrole, "Can create roles (CREATEROLE)"), (.replication, "Can start replication (REPLICATION)"),
        (.bypassrls, "Bypasses row-level security (BYPASSRLS)"), (.inherit, "Inherits the privileges of its roles (INHERIT)"),
    ]

    var body: some View {
        let manage = model.pg.canManageRoles
        let locked = model.pgLocked(role.name)
        let editable = manage && locked == nil
        VStack(spacing: 0) {
            header(manage: manage, locked: locked != nil)
            if !manage {
                NoteBar(text: String(format: L("%@ has neither SUPERUSER nor CREATEROLE: the roles can be read, not changed. Grants on objects it owns still work."), model.pg.me))
            }
            if let locked {
                NoteBar(text: String(format: L("Waiting: %@. Apply or discard it before changing anything else of this role."), locked))
            }
            if let e = model.detailError { ErrorBanner(text: e) }
            ScrollViewReader { proxy in
            Form {
                Section("Attributes") {
                    ForEach(Self.attributeTitles, id: \.0) { a, title in
                        pendingToggle(L(title), on: model.attribute(role, a), server: role.has(a),
                                      disabled: !editable || (a.needsSuperuser && !model.pg.meSuperuser),
                                      help: a.needsSuperuser && !model.pg.meSuperuser ? L("Only a superuser can change this") : "") {
                            model.setAttribute(role, a, $0)
                        }
                    }
                    LabeledContent {
                        TextField("", text: $connLimit, prompt: Text("No limit"))
                            .frame(width: 90).multilineTextAlignment(.trailing)
                            .onSubmit { if !model.setConnectionLimit(role, connLimit) { sync() } }
                            .disabled(!editable)
                    } label: {
                        Text("Connection limit").foregroundStyle(model.isWaiting(role, "connlimit") ? Color.orange : .primary)
                    }
                    LabeledContent {
                        TextField("", text: $validUntil, prompt: Text(verbatim: L("Never") + "  (2030-12-31)"))
                            .frame(width: 210)
                            .onSubmit { model.setValidUntil(role, validUntil) }
                            .disabled(!editable)
                    } label: {
                        Text("Password valid until").foregroundStyle(model.isWaiting(role, "validuntil") ? Color.orange : .primary)
                    }
                }
                Section {
                    HStack {
                        SecureField("", text: $password, prompt: Text("New password"))
                        Button("Set Password") { model.setPassword(role, password); password = "" }
                            .disabled(password.isEmpty || !editable)
                        Button("Remove") { model.setPassword(role, nil); password = "" }
                            .disabled(!editable)
                            .help("PASSWORD NULL: the role can no longer sign in with a password")
                    }
                } header: { Text("Password") } footer: {
                    // verbatim: a literal would be read as Markdown, and asterisks are emphasis there.
                    Text(verbatim: L("Sent as a SCRAM-SHA-256 verifier made on this Mac, so the password itself never reaches the server or its logs (a password with characters outside ASCII is sent as it is). Never stored, shown as ******** in Review Changes and the log."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                membership(editable: editable)
                privilegesSection
                PGDefaultPrivilegesSection(model: model, role: role, disabled: locked != nil).id("defaults")
                PGObjectPrivilegesSection(model: model, role: role, disabled: locked != nil).id("objects")
                dropSection
                WaitingSection(staged: model.allStaged, names: model.stagedNames, subject: RolesTabModel.pgSubject(role.name))
            }
            .formStyle(.grouped)
            .task(id: model.defaults != nil && model.objects != nil) { await RolesTabModel.screenshotScroll(proxy) }
            }
        }
        .onAppear { sync(); password = "" }
        .onChange(of: role) { _, _ in sync(); password = "" }
        // A change staged or discarded elsewhere (Review Changes, the list below) shows in the fields.
        .onChange(of: model.connectionLimitText(role) + "\u{1f}" + model.validUntilText(role)) { _, _ in sync() }
    }

    private func sync() {
        connLimit = model.connectionLimitText(role) == "-1" ? "" : model.connectionLimitText(role)
        validUntil = model.validUntilText(role)
    }

    private func header(manage: Bool, locked: Bool) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: role.has(.login) ? "person.crop.circle" : "person.2.circle").font(.system(size: 30)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: role.name).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Text(verbatim: summary).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            if model.detailLoading { ProgressView().controlSize(.small) }
            Button("Rename…", action: rename).disabled(!manage || locked || role.isPredefined)
            Button("Drop…", role: .destructive) { model.stageDrop(role) }
                .disabled(!manage || locked || role.isPredefined)
                .help("Adds DROP ROLE to Review Changes and opens it; nothing runs until Apply")
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    private var summary: String {
        var parts = [role.has(.login) ? L("can log in") : L("group role (no login)")]
        if role.has(.superuser) { parts.append(L("superuser")) }
        if role.connectionLimit >= 0 {
            parts.append(role.connectionLimit == 1 ? L("at most 1 connection") : String(format: L("at most %d connections"), role.connectionLimit))
        }
        if let v = role.validUntil { parts.append(String(format: L("password valid until %@"), v)) }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder private func membership(editable: Bool) -> some View {
        let parents = Set(role.memberOf).union(model.pg.roles.map(\.name).filter { model.isMember(role, of: $0) })
        Section {
            if parents.isEmpty { Text("Not a member of any role").foregroundStyle(.secondary) }
            ForEach(parents.sorted(), id: \.self) { p in
                let on = model.isMember(role, of: p)
                HStack {
                    Text(verbatim: p).foregroundStyle(on != role.memberOf.contains(p) ? Color.orange : .primary)
                        .strikethrough(!on)
                    Spacer()
                    if on {
                        Button("Remove") { model.setMember(role, of: p, false) }.disabled(!editable)
                    } else {
                        Button("Keep") { model.setMember(role, of: p, true) }
                    }
                }
            }
            Menu("Add to Role") {
                ForEach(model.pg.roles.filter { $0.name != role.name && !parents.contains($0.name) }) { r in
                    Button(r.name) { model.setMember(role, of: r.name, true) }
                }
            }
            .fixedSize()
            .disabled(!editable)
            if !role.members.isEmpty {
                LabeledContent("Members") { Text(verbatim: role.members.joined(separator: ", ")).textSelection(.enabled).multilineTextAlignment(.trailing) }
            }
        } header: { Text("Member of") }
    }

    /// The privileges in every database, a block each (the default), or in the one database picked.
    @ViewBuilder private var privilegesSection: some View {
        Section {
            Picker("Database", selection: Binding(get: { model.privilegesFilter ?? "" },
                                                  set: { model.choosePrivilegesDatabase($0.isEmpty ? nil : $0) })) {
                Text("All databases").tag("")
                Divider()
                ForEach(model.privilegesDatabases, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            .valuePopUp()
            .help("Grants on a schema, its tables and default privileges belong to one database: a change in one that isn't open opens it beside the others, and waits in Review Changes")
            if model.privilegesFilter != nil, let p = model.privileges { PGDatabasePrivilegesBlock(model: model, p: p).equatable() }
        } header: {
            Text(verbatim: model.privilegesFilter.map { String(format: L("Privileges in database %@"), $0) } ?? L("Privileges in every database"))
        } footer: {
            if model.privilegesFilter != nil { privilegesFooter }
        }
        if model.privilegesFilter == nil {
            ForEach(model.databasePrivileges) { e in
                Section {
                    if let p = e.state {
                        PGDatabasePrivilegesBlock(model: model, p: p).equatable()
                    } else {
                        HStack {
                            Text(verbatim: e.name).font(.body.weight(.medium))
                            Spacer()
                            if let err = e.error {
                                Text(verbatim: err).font(.caption).foregroundStyle(.secondary).lineLimit(2).multilineTextAlignment(.trailing)
                            } else {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                } footer: {
                    if e.id == model.databasePrivileges.last?.id { privilegesFooter }
                }
            }
        }
    }

    private var privilegesFooter: some View {
        Text("Ticks show what is granted to the role itself (or held as owner), which GRANT and REVOKE change. Table privileges count the tables, views and foreign tables of each schema; a menu grants or revokes on all of them.")
            .font(.caption).foregroundStyle(.secondary)
    }

    @ViewBuilder private var dropSection: some View {
        if let deps = model.dependents {
            Section {
                if deps.isEmpty {
                    Text("Owns nothing and holds no privileges on objects: DROP ROLE will work.").foregroundStyle(.secondary)
                } else {
                    ForEach(deps, id: \.database) { d in
                        Text(verbatim: describe(d))
                    }
                    Text("DROP ROLE fails while any of these remain. In each database named, run as a superuser or as a member of both roles (Niu never runs them by itself):")
                        .font(.callout).foregroundStyle(.secondary)
                    let hint = PGRoleSQL.reassignHint(role.name, to: model.pg.me.isEmpty ? "postgres" : model.pg.me)
                    HStack(alignment: .top) {
                        Text(verbatim: hint).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Button("Copy") { copyToPasteboard(hint) }
                    }
                }
            } header: { Text("Before dropping") }
        }
    }

    private func describe(_ d: PGRoleDependents) -> String {
        let place = d.database.isEmpty ? L("server-wide (databases, tablespaces)") : String(format: L("in %@"), d.database)
        var parts: [String] = []
        if d.owns > 0 { parts.append(d.owns == 1 ? L("owns 1 object") : String(format: L("owns %d objects"), d.owns)) }
        if d.privileges > 0 {
            parts.append(d.privileges == 1 ? L("holds privileges on 1 object") : String(format: L("holds privileges on %d objects"), d.privileges))
        }
        return parts.joined(separator: ", ") + " " + place
    }
}

// MARK: MySQL detail

/// One database's block of the privileges: its own privileges, each schema's, and its tables' per schema. Equal
/// while its state is: a database read later redraws only its own block, not every block before it (dozens of menus
/// and checkboxes each); a change staged here still redraws it, through what its body reads of the model.
private struct PGDatabasePrivilegesBlock: View, Equatable {
    let model: RolesTabModel
    let p: PGPrivilegeState

    static func == (a: Self, b: Self) -> Bool { a.model === b.model && a.p == b.p }

    var body: some View {
        HStack(spacing: 16) {
            Text(verbatim: p.database).font(.body.weight(.medium))
            if model.openingDatabases.contains(p.database) { ProgressView().controlSize(.small).help("Opening the database…") }
            Spacer()
            ForEach(PGPrivilege.database, id: \.self) { priv in
                pendingToggle(priv, on: model.databasePrivilege(priv, in: p), server: p.databaseDirect.contains(priv),
                              help: !p.databaseDirect.contains(priv) && p.databaseEffective.contains(priv)
                                  ? L("Already allowed through PUBLIC or a role it belongs to") : "") {
                    model.setDatabasePrivilege(priv, $0, in: p)
                }
                .toggleStyle(.checkbox)
            }
        }
        if !p.schemas.isEmpty {
            Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 6) {
                GridRow {
                    Text("Schema").font(.caption).foregroundStyle(.secondary)
                    Text("").font(.caption).gridCellColumns(PGPrivilege.schema.count + 1)
                }
                ForEach(p.schemas) { s in
                    GridRow {
                        Text(verbatim: s.name).lineLimit(1)
                        // Each box says what it grants: bare boxes under small column titles were easy to miss.
                        ForEach(PGPrivilege.schema, id: \.self) { priv in
                            pendingToggle(priv, on: model.schemaPrivilege(s, priv, in: p.database), server: s.direct.contains(priv),
                                          help: !s.direct.contains(priv) && s.effective.contains(priv)
                                              ? L("Already allowed through PUBLIC or a role it belongs to")
                                              : String(format: L("GRANT %@ ON SCHEMA %@"), priv, s.name)) {
                                model.setSchemaPrivilege(s, priv, $0, in: p.database)
                            }
                            .toggleStyle(.checkbox)
                        }
                        Text(verbatim: s.owner ? L("owner") : (s.effective.subtracting(s.direct).isEmpty ? "" : L("also through PUBLIC or its roles")))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        if !p.tables.isEmpty { tablesGrid }
    }

    private var tablesGrid: some View {
        Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 6) {
            GridRow {
                Text("Tables").font(.caption).foregroundStyle(.secondary)
                ForEach(PGPrivilege.table, id: \.self) { Text(verbatim: $0).font(.caption2).foregroundStyle(.secondary) }
            }
            ForEach(p.tables) { t in
                GridRow {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: t.schema).lineLimit(1)
                        Text(verbatim: (t.count == 1 ? L("1 table") : String(format: L("%d tables"), t.count)) + (t.owned > 0 ? " · " + String(format: L("owns %d"), t.owned) : ""))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    ForEach(PGPrivilege.table, id: \.self) { priv in tableCell(t, priv, db: p.database) }
                }
            }
        }
    }

    private func tableCell(_ t: PGPrivilegeState.Tables, _ priv: String, db: String) -> some View {
        let n = t.direct[priv] ?? 0
        let waiting = model.tablesStaged(t.schema, priv, in: db)
        let icon = waiting.map { $0 ? "checkmark.circle.fill" : "circle" } ?? (n == 0 ? "circle" : n >= t.count ? "checkmark.circle.fill" : "circle.lefthalf.filled")
        return Menu {
            Button(String(format: L("Grant %@ on all tables in %@"), priv, t.schema)) { model.setAllTables(t.schema, priv, grant: true, in: db) }
            Button(String(format: L("Revoke %@ on all tables in %@"), priv, t.schema)) { model.setAllTables(t.schema, priv, grant: false, in: db) }
            if waiting != nil {
                Divider()
                Button("Discard This Change") { model.setAllTables(t.schema, priv, grant: nil, in: db) }
            }
        } label: {
            HStack(spacing: 3) {
                Image(systemName: icon)
                Text(verbatim: waiting.map { $0 ? L("all") : L("none") } ?? "\(n)/\(t.count)").font(.caption.monospacedDigit())
            }
            .foregroundStyle(waiting != nil ? Color.orange : (n == 0 ? Color.secondary : Color.primary))
        }
        .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize().valuePopUp()
    }
}

private struct MySQLAccountDetail: View {
    @Bindable var model: RolesTabModel
    let account: MySQLAccount
    let rename: () -> Void
    @State private var password = ""

    private let columns = [GridItem(.adaptive(minimum: 170), alignment: .leading)]

    var body: some View {
        let manage = model.my.canManageAccounts
        let locked = model.myLocked(account.ref)
        let editable = locked == nil
        VStack(spacing: 0) {
            header(manage: manage, locked: locked != nil)
            if let locked {
                NoteBar(text: String(format: L("Waiting: %@. Apply or discard it before changing anything else of this account."), locked))
            }
            if let e = model.detailError { ErrorBanner(text: e) }
            ScrollViewReader { proxy in
            Form {
                if account.isRole {
                    MySQLRoleMembersSection(model: model, role: account)
                } else {
                Section("Account") {
                    pendingToggle(L("Locked (ACCOUNT LOCK)"), on: model.isLocked(account), server: account.locked ?? false,
                                  disabled: !manage || !editable || account.locked == nil) { model.setLocked(account, $0) }
                    LabeledContent("Authentication plugin") { Text(verbatim: account.plugin.isEmpty ? "—" : account.plugin).textSelection(.enabled) }
                }
                Section {
                    HStack {
                        SecureField("", text: $password, prompt: Text("New password"))
                        Button("Set Password") { model.setPassword(account, password); password = "" }
                            .disabled(password.isEmpty || !editable || !(manage || model.isMe(account.ref)))
                    }
                } header: { Text("Password") } footer: {
                    Text(verbatim: model.my.flavor == .mariadb
                         ? L("SET PASSWORD … = PASSWORD(…): the account keeps its authentication plugin. Never stored, shown as ******** in Review Changes and the log.")
                         : L("ALTER USER … IDENTIFIED BY: the account keeps its authentication plugin. Never stored, shown as ******** in Review Changes and the log."))
                        .font(.caption).foregroundStyle(.secondary)
                }
                if model.my.rolesReadable { MySQLRolesSection(model: model, account: account, disabled: !manage || !editable).id("roles") }
                MySQLLimitsSection(model: model, account: account, disabled: !manage || !editable)
                }
                if model.grants != nil {
                    Section {
                        LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                            ForEach(MySQLAccountSQL.globalPrivileges, id: \.self) { p in
                                pendingToggle(p, on: model.globalPrivilege(p), server: model.grants?.global.contains(p) ?? false,
                                              disabled: !editable) { model.setGlobalPrivilege(p, $0) }
                                    .toggleStyle(.checkbox)
                            }
                        }
                    } header: {
                        Text(verbatim: L("Global privileges (ON *.*)"))
                    }
                    databasePrivilegesSection(editable: editable)
                    MySQLTablePrivilegesSection(model: model, disabled: !editable).id("tables")
                    Section("Grants (SHOW GRANTS)") {
                        Text(verbatim: model.grants?.lines.joined(separator: "\n") ?? "")
                            .font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                WaitingSection(staged: [model.staged], subject: RolesTabModel.mySubject(account.ref))
            }
            .formStyle(.grouped)
            .task(id: model.grants != nil && model.tables != nil) { await RolesTabModel.screenshotScroll(proxy) }
            }
        }
        .onChange(of: account) { _, _ in password = "" }
    }

    /// Every database's privileges, a block each (the default), or the one database picked, as for PostgreSQL. SHOW
    /// GRANTS already has them all: nothing more is read, and no database is opened.
    @ViewBuilder private func databasePrivilegesSection(editable: Bool) -> some View {
        let dbs = model.myPrivilegeDatabases
        Section {
            Picker("Database", selection: Binding(get: { model.privilegesFilter ?? "" },
                                                  set: { model.choosePrivilegesDatabase($0.isEmpty ? nil : $0) })) {
                Text("All databases").tag("")
                Divider()
                ForEach(model.privilegesDatabases.filter { !$0.isEmpty }, id: \.self) { Text(verbatim: $0).tag($0) }
            }
            .valuePopUp()
        } header: {
            Text(verbatim: model.privilegesFilter.map { String(format: L("Privileges in database %@"), $0) } ?? L("Privileges in every database"))
        }
        ForEach(dbs, id: \.self) { db in
            Section {
                MySQLDatabasePrivilegesBlock(model: model, database: db, server: model.serverDatabasePrivileges(db), editable: editable)
                    .equatable()
            } footer: {
                if db == dbs.last {
                    Text("A grant is written for that database only (_ and % escaped). Grants on patterns are listed under Grants.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func header(manage: Bool, locked: Bool) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: account.isRole ? "person.2.circle" : account.locked == true ? "person.crop.circle.badge.xmark" : "person.crop.circle")
                .font(.system(size: 30)).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: account.ref.display).font(.title3.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                    .textSelection(.enabled)
                Text(verbatim: (account.isRole ? [L("role")] : [account.plugin, account.locked == true ? L("locked") : "", model.isMe(account.ref) ? L("this connection") : ""])
                    .filter { !$0.isEmpty }.joined(separator: " · ")).font(.callout).foregroundStyle(.secondary)
            }
            Spacer()
            if model.detailLoading { ProgressView().controlSize(.small) }
            // MariaDB can't rename a role.
            Button("Rename…", action: rename).disabled(!manage || locked || account.ref.hostless)
            Button("Drop…", role: .destructive) { model.stageDrop(account) }
                .disabled(!manage || locked)
                .help(account.isRole ? L("Adds DROP ROLE to Review Changes and opens it; nothing runs until Apply")
                                     : L("Adds DROP USER to Review Changes and opens it; nothing runs until Apply"))
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }
}

/// One database's privileges for the selected MySQL or MariaDB account. Equal while what the server grants there is:
/// a staged change still redraws it, through what its body reads of the model.
private struct MySQLDatabasePrivilegesBlock: View, Equatable {
    let model: RolesTabModel
    let database: String
    let server: Set<String>
    let editable: Bool

    private let columns = [GridItem(.adaptive(minimum: 170), alignment: .leading)]

    static func == (a: Self, b: Self) -> Bool {
        a.model === b.model && a.database == b.database && a.server == b.server && a.editable == b.editable
    }

    var body: some View {
        // One row, the name on its left as in PostgreSQL's blocks: alone, a Form row would centre it.
        VStack(alignment: .leading, spacing: 8) {
            Text(verbatim: database).font(.body.weight(.medium))
            LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
                ForEach(MySQLAccountSQL.databasePrivileges, id: \.self) { p in
                    pendingToggle(p, on: model.databasePrivilegeMy(p, in: database), server: server.contains(p), disabled: !editable) {
                        model.setDatabasePrivilegeMy(p, $0, in: database)
                    }
                    .toggleStyle(.checkbox)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Sheets

private struct NewPGRoleSheet: View {
    let `super`: Bool
    let onDone: (PGRoleSQL.NewRole?) -> Void
    @State private var role = PGRoleSQL.NewRole()
    @State private var password = ""
    @State private var limit = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("New Role").font(.headline)
            // Columns: every field has its label on the left, also when a placeholder ("None", "No limit") fills it.
            Form {
                TextField("Name", text: $role.name).textFieldStyle(.roundedBorder)
                LabeledContent("Attributes") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(PGRoleAttribute.allCases, id: \.self) { a in
                            Toggle(a.rawValue, isOn: Binding(get: { role.attributes[a] ?? (a == .inherit) }, set: { role.attributes[a] = $0 }))
                                .toggleStyle(.checkbox)
                                .disabled(a.needsSuperuser && !`super`)
                        }
                    }
                }
                SecureField("Password", text: $password, prompt: Text("None")).textFieldStyle(.roundedBorder)
                TextField("Connection limit", text: $limit, prompt: Text("No limit")).textFieldStyle(.roundedBorder)
            }
            .formStyle(.columns)
            Text("Nothing runs yet: CREATE ROLE goes to Review Changes.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { onDone(nil) }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    var r = role
                    r.name = r.name.trimmingCharacters(in: .whitespaces)
                    r.password = password.isEmpty ? nil : password
                    r.connectionLimit = Int(limit.trimmingCharacters(in: .whitespaces))
                    password = ""
                    onDone(r)
                }
                .primaryAction()
                .disabled(role.name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

private struct MySQLAccountSheet: View {
    struct Result { var user: String; var host: String; var password: String? }
    let title: String
    @State var user: String
    @State var host: String
    let askPassword: Bool
    var askHost = true
    var nameLabel = L("User")
    let onDone: (Result?) -> Void
    @State private var password = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title).font(.headline)
            Form {
                TextField(nameLabel, text: $user).textFieldStyle(.roundedBorder)
                if askHost { TextField("Host", text: $host, prompt: Text(verbatim: "%")).textFieldStyle(.roundedBorder) }
                if askPassword { SecureField("Password", text: $password, prompt: Text("None")).textFieldStyle(.roundedBorder) }
            }
            .formStyle(.columns)
            Text("Nothing runs yet: the statement goes to Review Changes.").font(.caption).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { onDone(nil) }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    let r = Result(user: user, host: host.trimmingCharacters(in: .whitespaces), password: password.isEmpty ? nil : password)
                    password = ""
                    onDone(r)
                }
                .primaryAction()
                .disabled(user.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
    }
}
