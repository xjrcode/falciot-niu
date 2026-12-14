import AppKit

/// A file opened from outside (`MainModel.openFile`, what Finder's Open With, a drop on the Dock icon and Open a SQLite
/// or CSV File… call), in the run's throwaway profile, with invented files in a temporary folder:
/// - a single CSV file, new: its connection connects and the tab of its one table opens, active, its row selected in
///   the sidebar;
/// - the same file again (connected): still one tab, active;
/// - its tab closed, the file again: the tab opens again (one);
/// - disconnected, the file again: it connects and the tab opens;
/// - a TSV file: the same;
/// - a folder of CSV files and a SQLite file: connected, no tab;
/// - an unreadable CSV file: the connection fails with its error, no tab.
enum SelfTestOpenFile {
    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        let fm = FileManager.default
        let dir = root.appendingPathComponent("open-file", isDirectory: true)
        try? fm.removeItem(at: dir)
        try? fm.createDirectory(at: dir.appendingPathComponent("several"), withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let csv = dir.appendingPathComponent("members.csv"), tsv = dir.appendingPathComponent("visits.tsv")
        let folder = dir.appendingPathComponent("several"), sqlite = dir.appendingPathComponent("shop.sqlite")
        let locked = dir.appendingPathComponent("locked.csv")
        try? "id,name\n1,Laia Vidal\n2,Oriol Mas\n".write(to: csv, atomically: true, encoding: .utf8)
        try? "id\tcity\n1\tGirona\n".write(to: tsv, atomically: true, encoding: .utf8)
        try? "id,name\n1,Nora Pons\n".write(to: folder.appendingPathComponent("a.csv"), atomically: true, encoding: .utf8)
        try? "id,total\n1,12.5\n".write(to: folder.appendingPathComponent("b.csv"), atomically: true, encoding: .utf8)
        try? "id,name\n1,Pau Riera\n".write(to: locked, atomically: true, encoding: .utf8)
        try? fm.setAttributes([.posixPermissions: 0o000], ofItemAtPath: locked.path)
        defer { try? fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: locked.path) }
        _ = SelfTestBackup.sqliteExec(sqlite.path, "CREATE TABLE items (id INTEGER PRIMARY KEY); CREATE TABLE notes (id INTEGER PRIMARY KEY);")

        let store = ConnectionStore()
        let main = MainModel(store: store)
        var made: [UUID] = []
        defer {
            for id in made { main.disconnect(id); if let c = main.config(id) { store.remove(c) } }
            withExtendedLifetime(main) {}
        }
        func open(_ url: URL) -> (id: UUID, ws: WorkspaceModel)? {
            main.openFile(url)
            guard let c = store.connections.first(where: { $0.filePath == url.path }) else { return nil }
            if !made.contains(c.id) { made.append(c.id) }
            guard spin(30, until: { ws(c.id).map { w in w.state != .connecting && !w.opening && (w.space.itemsLoaded || isFailed(w)) } ?? false }),
                  let w = ws(c.id) else { return nil }
            _ = spin(0.3, until: { false })
            return (c.id, w)
        }
        func ws(_ id: UUID) -> WorkspaceModel? { main.workspaces[id] }
        func isFailed(_ w: WorkspaceModel) -> Bool { if case .failed = w.state { return true }; return false }
        func tableTabs(_ w: WorkspaceModel) -> [WorkspaceTab] { w.tabs.filter { $0.key.contains("table:") } }
        func shows(_ w: WorkspaceModel, _ id: UUID, _ table: String) -> Bool {
            let tabs = tableTabs(w)
            guard tabs.count == 1, let t = w.activeTab, t.id == tabs[0].id, t.title == table else { return false }
            return main.sidebarSelection == .item(id, t.key) && main.selectedConnection == id
        }

        guard let first = open(csv) else { check(false, "open file: a CSV file connects"); return }
        check(shows(first.ws, first.id, "members"), "open file: a new CSV file opens its table's tab, active and selected in the sidebar (tabs \(first.ws.tabs.map(\.title)))")
        _ = open(csv)
        check(shows(first.ws, first.id, "members") && main.workspaces[first.id] === first.ws,
              "open file: the same file again keeps one tab of the table, active (tabs \(first.ws.tabs.map(\.title)))")
        first.ws.closeTabs(first.ws.tabs.map(\.id))
        _ = open(csv)
        check(shows(first.ws, first.id, "members"), "open file: with its tab closed, the file again opens it again (connected already)")
        main.disconnect(first.id)
        if let again = open(csv) {
            check(shows(again.ws, again.id, "members"), "open file: disconnected, the file again connects and opens the tab")
        } else { check(false, "open file: disconnected, the file again connects") }
        if let t = open(tsv) {
            check(shows(t.ws, t.id, "visits"), "open file: a TSV file opens its table's tab too")
        } else { check(false, "open file: a TSV file connects") }
        if let f = open(folder) {
            check(f.ws.state == .ready && f.ws.space.items.count == 2 && tableTabs(f.ws).isEmpty,
                  "open file: a folder of CSV files connects (\(f.ws.space.items.count) tables) and opens no tab")
        } else { check(false, "open file: a folder of CSV files connects") }
        if let q = open(sqlite) {
            check(q.ws.state == .ready && tableTabs(q.ws).isEmpty, "open file: a SQLite file connects and opens no tab")
        } else { check(false, "open file: a SQLite file connects") }
        if let l = open(locked) {
            check(isFailed(l.ws) && l.ws.tabs.isEmpty, "open file: an unreadable CSV file fails with its error and opens nothing (\(l.ws.state))")
        } else { check(false, "open file: an unreadable CSV file gets a connection") }
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }
}
