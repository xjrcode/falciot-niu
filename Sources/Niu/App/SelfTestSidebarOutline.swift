import AppKit
import SwiftUI
import SQLite3

/// The sidebar's outline is Niu's own at every density: the list under it (an `NSOutlineView` that SwiftUI
/// fills) holds only rows of its top level, so it has nothing it could open or close by itself. Offline: the real
/// sidebar (`SidebarView`) in a window kept off screen, with three invented connections, one of them an invented SQLite
/// file (12 tables, 2 views) connected with its tree open. At each density, read through the health check's accessor
/// (`MainModel.sidebarOutline`): every row of the list is one of the sidebar's own rows (each carries its level), none
/// can be expanded by the list, and folding a section or a connection through the model takes exactly its rows away.
@MainActor
enum SelfTestSidebarOutline {
    static func run(_ check: (Bool, String) -> Void) {
        outline(check)
        connectFromTheEnd(check)
    }

    /// A double-click that connects a connection at the end of a long list (scrolled to the end), as the person did:
    /// one that fails (PostgreSQL on 127.0.0.1 port 1: refused at once, nothing leaves the machine) must not move the
    /// list before, during or after the attempt (the row stays in its section while it connects); one that succeeds
    /// (an invented SQLite file) ends with its row, now in Connected, in view, after one scroll at most.
    static func connectFromTheEnd(_ check: (Bool, String) -> Void) {
        let store = ConnectionStore()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("niu-reveal-\(getpid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("reveal.sqlite").path
        var db: OpaquePointer?
        if sqlite3_open(file, &db) == SQLITE_OK {
            sqlite3_exec(db, (1...8).map { String(format: "CREATE TABLE invented_%02d (id INTEGER PRIMARY KEY);", $0) }.joined(), nil, nil, nil)
            sqlite3_close(db)
        }
        var mine: [ConnectionConfig] = []
        let tags: [EnvTag] = [.local, .development, .testing, .staging]
        for i in 0..<40 {
            var c = ConnectionConfig()
            c.name = String(format: "reveal invented %02d", i); c.kind = .postgres; c.tag = tags[i % tags.count]
            c.host = "db\(i).example.test"; c.port = 5432
            mine.append(c)
        }
        var bad = ConnectionConfig()
        bad.name = "zz reveal refused"; bad.kind = .postgres; bad.tag = .production; bad.host = "127.0.0.1"; bad.port = 1
        bad.user = "nobody"; bad.database = "none"; bad.password = "invented-pw"
        var good = ConnectionConfig()
        good.name = "zz reveal shop"; good.kind = .sqlite; good.tag = .production; good.filePath = file
        mine += [bad, good]
        for x in mine { store.upsert(x) }
        let main = MainModel(store: store)
        main.screenshot = false
        main.resort()
        defer {
            for x in mine { main.disconnect(x.id); store.remove(x) }
            try? FileManager.default.removeItem(at: dir)
        }
        let w = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 320, height: 500), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: SidebarView().environment(store).environment(main).frame(width: 320, height: 500))
        w.contentView = host
        w.orderBack(nil)
        defer { w.orderOut(nil); w.close() }
        var origins: [CGFloat] = []
        var log: [String] = []
        let t0 = Date()
        // `done` is called in the loop's body, not in its condition: there, `&&` wraps it in a closure of its own,
        // which Swift 6.3 refuses ("sending 'done' risks causing data races").
        func pump(_ seconds: Double, until done: @MainActor () -> Bool = { false }) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if done() { break }
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                host.layoutSubtreeIfNeeded()
                if let y = main.sidebarScroll?.get()?.y, origins.last != y {
                    origins.append(y)
                    log.append(String(format: "%.0f@%dms", y, Int(Date().timeIntervalSince(t0) * 1000)))
                }
            }
        }
        func toEnd() {
            pump(0.5)
            // The last row in full view (above the list's bottom inset, as the person scrolls it).
            guard let o = main.sidebarOutline?(), o.numberOfRows > 0 else { return }
            o.scrollRowToVisible(o.numberOfRows - 1)
            pump(0.5)
        }
        pump(1)
        toEnd()
        let start = main.sidebarScroll?.get()?.y
        let badRow = SidebarSelection.connection(bad.id)
        let visibleBefore = main.sidebarRowVisible?(badRow) == true
        origins = start.map { [$0] } ?? []
        main.rowTapped(badRow, clickCount: 1)
        main.rowTapped(badRow, clickCount: 2)
        var sawConnecting = false
        pump(10) {
            if main.workspaces[bad.id]?.state == .connecting { sawConnecting = true }
            if case .failed? = main.workspaces[bad.id]?.state { return true }
            return false
        }
        let failed = { if case .failed? = main.workspaces[bad.id]?.state { return true }; return false }()
        pump(1.5)
        let moves = Set(origins.map { Int(($0 * 2).rounded()) })
        check(visibleBefore && failed && start != nil && moves.count == 1 && main.sidebarScroll?.get()?.y == start
              && main.sidebarRowVisible?(badRow) == true,
              "sidebar connect: a double-click on a connection at the end of the list that fails moves nothing (offset \(start.map { Int($0) } ?? -1) → \(origins.map { Int($0) }), seen connecting \(sawConnecting), failed \(failed)); its row is still in view")

        // A connect that succeeds, from the end of the list.
        toEnd()
        let start2 = main.sidebarScroll?.get()?.y
        let goodRow = SidebarSelection.connection(good.id)
        let goodBefore = main.sidebarRowVisible?(goodRow) == true
        origins = start2.map { [$0] } ?? []
        let reveals = main.revealScrolls
        main.rowTapped(goodRow, clickCount: 1)
        main.rowTapped(goodRow, clickCount: 2)
        log = []
        pump(10) { main.workspaces[good.id]?.state == .ready }
        log.append(String(format: "ready@%dms", Int(Date().timeIntervalSince(t0) * 1000)))
        let movesBeforeReady = Set(origins.map { Int(($0 * 2).rounded()) }).count - 1
        let atReady = origins.count
        pump(1.5)
        let after = Array(origins.dropFirst(max(0, atReady - 1)))
        check(goodBefore && main.workspaces[good.id]?.state == .ready && main.sidebarRowVisible?(goodRow) == true
              && main.sidebarSelection == goodRow && movesBeforeReady == 0 && after.count <= 3,
              "sidebar connect: a double-click that connects (its row in view at the end of the list before: \(goodBefore)) ends with the row, now in Connected, in view (\(main.sidebarRowVisible?(goodRow).map { "\($0)" } ?? "-")) and selected (\(main.sidebarSelection == goodRow)), one scroll at most (offsets \(log.joined(separator: " ")); while connecting \(movesBeforeReady + 1) distinct, after ready \(after.count), reveal scrolls \(main.revealScrolls - reveals))")
    }

    static func outline(_ check: (Bool, String) -> Void) {
        let store = ConnectionStore()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("niu-outline-\(getpid())")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent("outline.sqlite").path
        var db: OpaquePointer?
        if sqlite3_open(file, &db) == SQLITE_OK {
            let sql = (1...12).map { String(format: "CREATE TABLE invented_%02d (id INTEGER PRIMARY KEY);", $0) }.joined()
                + "CREATE VIEW invented_view_a AS SELECT id FROM invented_01; CREATE VIEW invented_view_b AS SELECT id FROM invented_02;"
            sqlite3_exec(db, sql, nil, nil, nil)
            sqlite3_close(db)
        }
        var a = ConnectionConfig()
        a.name = "outline invented file"; a.kind = .sqlite; a.tag = .local; a.filePath = file
        var b = ConnectionConfig()
        b.name = "outline invented b"; b.kind = .postgres; b.tag = .staging; b.host = "db.example.test"; b.port = 5432
        var c = ConnectionConfig()
        c.name = "outline invented c"; c.kind = .mysql; c.tag = .production; c.host = "db2.example.test"; c.port = 3306
        let mine = [a, b, c]
        let others = store.connections
        for x in mine { store.upsert(x) }
        let density = store.settings.sidebarDensity
        let main = MainModel(store: store)
        main.resort()
        defer {
            main.disconnect(a.id)
            for x in mine { store.remove(x) }
            store.settings.sidebarDensity = density
            try? FileManager.default.removeItem(at: dir)
        }
        let w = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 320, height: 1400), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: SidebarView().environment(store).environment(main).frame(width: 320, height: 1400))
        w.contentView = host
        w.orderBack(nil)
        defer { w.orderOut(nil); w.close() }
        // `done` is called in the loop's body, not in its condition: there, `&&` wraps it in a closure of its own,
        // which Swift 6.3 refuses ("sending 'done' risks causing data races").
        func pump(_ seconds: Double, until done: @MainActor () -> Bool = { false }) {
            let end = Date().addingTimeInterval(seconds)
            while Date() < end {
                if done() { break }
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
                host.layoutSubtreeIfNeeded()
            }
        }
        main.connect(a.id)
        pump(10) { main.workspaces[a.id]?.state == .ready && (main.workspaces[a.id]?.space.items.count ?? 0) >= 14 }
        pump(0.5)
        check(main.workspaces[a.id]?.state == .ready, "sidebar outline: the invented file connects (\(main.workspaces[a.id]?.space.items.count ?? -1) objects)")

        // A row's tap (`MainModel.rowTapped`, with the event's click count): the first click selects at once, a second
        // click (count 2) on the same row runs its primary action, a click counted 2 on another row only selects it.
        let aRow = SidebarSelection.connection(a.id), bRow = SidebarSelection.connection(b.id)
        let toggles = main.toggleCount
        main.rowTapped(aRow, clickCount: 1)
        let selectedAtOnce = main.sidebarSelection == aRow
        main.rowTapped(bRow, clickCount: 2)
        let otherOnlySelects = main.sidebarSelection == bRow && main.toggleCount == toggles && main.workspaces[b.id] == nil
        main.rowTapped(aRow, clickCount: 1)
        main.rowTapped(aRow, clickCount: 2)
        let doubleRuns = main.toggleCount == toggles + 1 && !main.isOpen("c:" + a.id.uuidString)
        main.toggle("c:" + a.id.uuidString)
        var tableOpens = false
        if let ws = main.workspaces[a.id], let t = ws.space.items.first {
            let row = SidebarSelection.item(a.id, ws.space.key("table:\(t.id)"))
            let tabs = ws.tabs.count
            main.rowTapped(row, clickCount: 1)
            let afterOne = ws.tabs.count
            main.rowTapped(row, clickCount: 2)
            tableOpens = ws.tabs.count == afterOne + 1 || (afterOne == tabs + 1 && ws.tabs.count == afterOne)
        }
        check(selectedAtOnce && otherOnlySelects && doubleRuns && tableOpens,
              "sidebar row tap: one click selects at once (\(selectedAtOnce)); counted 2 on another row only selects it (\(otherOnlySelects)); a double-click folds a connected connection (\(doubleRuns)) and opens a table (\(tableOpens))")

        /// The list's rows, the sidebar's own rows among them (each with its level), the rows the list could expand.
        func read() -> (rows: Int, ours: Int, expandable: Int)? {
            guard let o = main.sidebarOutline?() else { return nil }
            o.layoutSubtreeIfNeeded()
            var ours = 0
            for r in 0..<o.numberOfRows {
                if let v = o.rowView(atRow: r, makeIfNecessary: true), ScreenshotRunner.levelView(v) != nil { ours += 1 }
            }
            return (o.numberOfRows, ours, SidebarHealth.expandableRows(o))
        }
        for d in SidebarDensity.allCases {
            store.settings.sidebarDensity = d.rawValue
            pump(1.5)
            guard let full = read() else { check(false, "sidebar outline, \(d.rawValue): the list is found"); continue }
            // The connections of the other profiles' store are listed too: only the counts are compared.
            check(full.rows > 0 && full.rows == full.ours && full.expandable == 0,
                  "sidebar outline, \(d.rawValue): every row of the list is one of the sidebar's own (\(full.ours) of \(full.rows)) and none can be expanded by the list (\(full.expandable))")
            // Folding A (its 1 + 12 tables, 1 + 2 views and the server's rows under it) takes exactly those rows away.
            let key = "c:" + a.id.uuidString
            main.toggle(key)
            pump(1.0)
            let folded = read()
            main.toggle(key)
            pump(1.0)
            let back = read()
            let under = (main.workspaces[a.id]?.space.items.count ?? 0) + 3
            check(folded.map { full.rows - $0.rows >= under && $0.rows == $0.ours && $0.expandable == 0 } == true && back?.rows == full.rows,
                  "sidebar outline, \(d.rawValue): folding the connected connection takes its rows away (\(full.rows) → \(folded?.rows ?? -1) → \(back?.rows ?? -1), at least \(under) under it)")
            // A section header folds its connections.
            main.toggle("env:staging")
            pump(1.0)
            let section = read()
            main.toggle("env:staging")
            pump(1.0)
            let stagingCount = (others + mine).filter { $0.tag == .staging && main.workspaces[$0.id] == nil }.count
            check(section.map { full.rows - $0.rows == stagingCount && $0.expandable == 0 } == true,
                  "sidebar outline, \(d.rawValue): folding a section header takes its \(stagingCount) connection row(s) away (\(full.rows) → \(section?.rows ?? -1))")
        }
    }
}
