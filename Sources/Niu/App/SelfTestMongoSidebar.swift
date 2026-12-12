import Foundation

/// The sidebar's view of a database's objects while they are read (`SidebarSpaceStatus`, `DatabaseSpace.loadItems`):
/// never empty and silent. Offline on SQLite: the states after a connect. Live (with `NIU_MONGO_TEST=1` or
/// `NIU_TLS_TEST=1` and a MongoDB URL), through `MongoDriver.testHook`: slow listings show "Loading…", a failed
/// listing shows its error (Retry), the database row reads it again, and a reload started while one runs keeps the
/// spinner until both end.
enum SelfTestMongoSidebar {
    /// `SidebarHealth.findings`: which drawn rows are a database drawn without its rows.
    private static func health(_ check: (Bool, String) -> Void) {
        let a = UUID(), b = UUID()
        let dbA = SidebarSelection.item(a, "S1|space"), dbB = SidebarSelection.item(b, "S2|space")
        typealias R = SidebarHealth.DrawnRow
        let good = [R(value: .connection(a), expandable: true, expanded: true, children: 2),
                    R(value: dbA, expandable: true, expanded: true, children: 3),
                    R(value: .item(a, "S1|redis:keys"), expandable: false, expanded: false, children: 0)]
        check(SidebarHealth.findings(good, wanted: [dbA]).isEmpty, "sidebar health: an open database drawn with its rows is fine")
        let bare = R(value: dbB, expandable: false, expanded: false, children: 0)
        let openEmpty = R(value: dbB, expandable: true, expanded: true, children: 0)
        let closed = R(value: dbB, expandable: true, expanded: false, children: 0)
        check(SidebarHealth.findings(good + [bare], wanted: [dbA, dbB]).map(\.connection) == [b]
              && SidebarHealth.findings([openEmpty], wanted: [dbB]).count == 1,
              "sidebar health: a database drawn without a triangle, or open with no rows, is found, for its own connection")
        check(SidebarHealth.findings([closed], wanted: [dbB]).isEmpty && SidebarHealth.findings([bare], wanted: [dbA]).isEmpty,
              "sidebar health: a closed database, or one the model does not expect rows under (a search, not connected), is not")
    }

    @MainActor
    static func run(_ dir: URL, _ check: (Bool, String) -> Void) {
        sqlite(dir, check)
        locator(check)
        health(check)
        let env = ProcessInfo.processInfo.environment
        if env["NIU_MONGO_TEST"] == "1" || env["NIU_TLS_TEST"] == "1",
           let url = env["NIU_MONGO_URL"] ?? env["NIU_TLS_MONGO_URL"] {
            live(url, check)
        }
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }

    /// An action made for a page's document finds it again by `_id` (MongoDB staged edits are by `_id`, never by place).
    @MainActor
    private static func locator(_ check: (Bool, String) -> Void) {
        func doc(_ id: Int32?, _ v: String) -> BSONDocument {
            BSONDocument((id.map { [("_id", BSON.int32($0))] } ?? []) + [("v", .string(v))])
        }
        final class Page { var docs: [BSONDocument] = [] }
        let page = Page()
        page.docs = [doc(1, "a"), doc(2, "b"), doc(nil, "c")]
        let b = MongoCollectionModel.locator(page.docs[1], at: 1) { page.docs }
        let c = MongoCollectionModel.locator(page.docs[2], at: 2) { page.docs }
        check(b() == 1 && c() == 2, "mongo documents: an action finds its document while the page is unchanged")
        page.docs = [doc(3, "x"), doc(4, "y"), doc(2, "b"), doc(nil, "c")]
        check(b() == 2 && c() == nil, "mongo documents: after a reload the action follows its _id (\(String(describing: b()))), and one without _id at another place is dropped")
        page.docs = [doc(5, "p"), doc(6, "q")]
        check(b() == nil, "mongo documents: another page without the document: the action does nothing (never the document now at its place)")
    }

    @MainActor
    private static func sqlite(_ root: URL, _ check: (Bool, String) -> Void) {
        let path = root.appendingPathComponent("sidebar-status.sqlite").path
        _ = SelfTestBackup.sqliteExec(path, "CREATE TABLE a (id INTEGER PRIMARY KEY);")
        var c = ConnectionConfig()
        c.name = "Selftest sidebar"; c.kind = .sqlite; c.filePath = path
        let ws = WorkspaceModel(session: DBSession(config: c))
        defer { ws.closeAll() }
        check(SidebarSpaceStatus.of(ws.primary, in: ws) == .connecting, "sidebar status: connecting before the connect")
        ws.start()
        guard spin(10, until: { ws.state == .ready && !ws.opening }) else { check(false, "sidebar status: the SQLite file opens"); return }
        let p = ws.primary
        check(p.itemsLoaded && p.itemsError == nil && SidebarSpaceStatus.of(p, in: ws) == .items(1),
              "sidebar status: after the connect the tables are read and shown (\(SidebarSpaceStatus.of(p, in: ws)))")
        let fresh = DatabaseSpace(name: "other", session: ws.session, ownsSession: false, isPrimary: false, isOpen: true, workspace: ws)
        check(SidebarSpaceStatus.of(fresh, in: ws) == .loading, "sidebar status: a database not listed yet reads as loading, never as empty")
    }

    @MainActor
    private static func live(_ url: String, _ check: (Bool, String) -> Void) {
        var c = ConnectionConfig()
        c.name = "selftest mongo sidebar"
        c.kind = .mongo
        c.options["mongo.uri"] = url
        c.database = "niu_test_sidebar"
        let mode = LockedValue("slow"), failed = LockedValue(0)
        MongoDriver.testHook.set { command, _ in
            switch mode.get() {
            case "slow": Thread.sleep(forTimeInterval: 0.8)
            case "fail-once":
                if command == "listCollections", failed.get() == 0 { failed.set(1); throw DBError("injected listing failure") }
            case "slow-collections": if command == "listCollections" { Thread.sleep(forTimeInterval: 0.6) }
            default: break
            }
        }
        defer { MongoDriver.testHook.set(nil) }

        // Slow: from connected to listed, the sidebar never reads as empty.
        let ws = WorkspaceModel(session: DBSession(config: c))
        ws.start()
        var seen: [SidebarSpaceStatus] = []
        _ = spin(20) {
            // Until the listing has come back (an empty database then rightly says so).
            if ws.state == .ready && !ws.primary.itemsLoaded { seen.append(SidebarSpaceStatus.of(ws.space, in: ws)) }
            return ws.state != .connecting && !ws.opening
        }
        guard ws.state == .ready else { check(false, "mongo sidebar: connect (\(ws.state))"); ws.closeAll(); return }
        let early = seen.filter { $0 == .empty || $0 == .hidden }
        check(early.isEmpty && seen.contains(.loading), "mongo sidebar: slow listings read as loading until listed, never empty (\(Set(seen.map(\.description)).sorted()))")
        let p = ws.primary
        check(p.itemsLoaded && SidebarSpaceStatus.of(p, in: ws) == .empty, "mongo sidebar: a database without collections, once listed, says so (\(SidebarSpaceStatus.of(p, in: ws)))")

        // A reload started while one runs: loading until both are done.
        mode.set("slow-collections")
        Task { await p.loadItems() }
        _ = spin(0.2) { false }
        Task { await p.loadItems() }
        var gaps = 0
        _ = spin(0.9) { if !p.loadingItems { gaps += 1 }; return false }
        _ = spin(5) { !p.loadingItems }
        check(gaps == 0 && p.itemsError == nil, "mongo sidebar: two overlapping reloads keep the spinner until the last ends (\(gaps) gaps)")

        // A failed listing: shown in place; the database row (or Retry) reads it again.
        mode.set("fail-once")
        Task { await p.loadItems() }
        _ = spin(5) { failed.get() == 1 && !p.loadingItems }
        check(SidebarSpaceStatus.of(p, in: ws) == .failed("injected listing failure"), "mongo sidebar: a failed listing shows its error in place (\(SidebarSpaceStatus.of(p, in: ws)))")
        _ = ws.openItem(p.key("space"))
        _ = spin(5) { !p.loadingItems && p.itemsError == nil }
        check(p.itemsError == nil && p.itemsLoaded, "mongo sidebar: selecting the database row after a failure lists it again (\(SidebarSpaceStatus.of(p, in: ws)))")
        ws.closeAll()
    }
}
