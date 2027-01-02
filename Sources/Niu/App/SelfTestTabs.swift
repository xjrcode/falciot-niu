import Foundation
import AppKit

/// The new-query button's label, ⌃Tab by use (TabMRU and the window's walk across connections), the vertical
/// column's All Connections, and the sidebar search's scope and restore. Offline (SQLite files in a temporary folder).
enum SelfTestTabs {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        // Item 10: the console's name per engine.
        check(TabStripButtons.consoleTitle(.postgres) == L("SQL") && TabStripButtons.consoleTitle(.sqlite) == L("SQL")
              && TabStripButtons.consoleTitle(.mongo) == L("Shell") && TabStripButtons.consoleTitle(.redis) == L("Console"),
              "tabs: the new-query button says SQL, Shell on MongoDB, Console on Redis")
        // Tab icons in colour: the sidebar kind of the symbol; a tool's symbol has none (grey). On by default.
        check(TabChipView.iconKind(SidebarObjectKind.table.symbol) == .table
              && TabChipView.iconKind(SidebarObjectKind.view.symbol) == .view
              && TabChipView.iconKind(SidebarObjectKind.queue.symbol) == .queue
              && TabChipView.iconKind("terminal") == nil && TabChipView.iconKind("person.2") == nil
              && AppSettings().tabIconsInColor,
              "tabs: icons take their sidebar kind's colour (table, view, queue), tools stay grey; in colour by default")

        mru(check)
        window(check)
        search(check)
    }

    /// The pure order, with the example of the request.
    static func mru(_ check: (Bool, String) -> Void) {
        var m = TabMRU<Int>()
        let shown = [1, 2, 3, 4, 5]
        for t in [1, 3, 5] { m.touch(t) }
        let a = m.step(1, visible: shown, current: 5)
        let b = m.step(1, visible: shown, current: a)
        let orderDuring = m.order
        m.touch(b ?? 0)   // the selection moving during the walk does not count
        check(a == 3 && b == 1 && m.walking && m.order == orderDuring && orderDuring == [5, 3, 1],
              "tabs: ⌃Tab from 5 (visited 1, 3, 5) goes to 3, Tab again to 1; the order does not move during the walk")
        m.commit()
        check(!m.walking && m.order == [1, 5, 3], "tabs: releasing ⌃ puts the tab reached first (\(m.order))")
        let c = m.step(1, visible: shown, current: 1)
        m.commit()
        check(c == 5 && m.order == [5, 1, 3], "tabs: then ⌃Tab goes back to 5")
        let d = m.step(-1, visible: shown, current: 5)
        m.commit()
        check(d == 4, "tabs: ⌃⇧Tab walks the other way: the least recently used (never shown tabs last, in shown order) (\(d ?? -1))")
        let e1 = m.step(1, visible: shown, current: 4), e2 = m.step(1, visible: shown, current: e1), e3 = m.step(-1, visible: shown, current: e2)
        m.commit()
        check(e1 == 5 && e2 == 1 && e3 == 5 && m.order.first == 5, "tabs: ⇧ while ⌃ is held steps back towards the start of the walk")
        check(m.step(1, visible: [5, 9], current: 5) == 9, "tabs: the walk goes only through the tabs shown (\(m.order))")
        m.commit()
        var one = TabMRU<Int>()
        one.touch(1)
        check(one.step(1, visible: [1], current: 1) == nil && !one.walking, "tabs: with one tab, ⌃Tab does nothing")
        var k = TabMRU<Int>()
        for t in [1, 2, 3] { k.touch(t) }
        _ = k.step(1, visible: [1, 2, 3], current: 3)
        k.keep([1, 3])
        check(k.order == [3, 1] && k.walking, "tabs: a closed tab leaves the order")
        k.keep([3])
        check(!k.walking, "tabs: a walk with one tab left ends")
    }

    /// The window: two SQLite connections, three query tabs in the first, two in the second.
    @MainActor
    static func window(_ check: (Bool, String) -> Void) {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("niu-tabs-\(getpid())")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = ConnectionStore()
        let saved = store.settings
        var made: [ConnectionConfig] = []
        defer {
            store.settings = saved
            for c in made { store.remove(c) }
            try? FileManager.default.removeItem(at: folder)
        }
        let main = MainModel(store: store)
        var spaces: [(UUID, WorkspaceModel)] = []
        for name in ["tabs A", "tabs B"] {
            var c = ConnectionConfig()
            c.kind = .sqlite; c.name = name
            c.filePath = folder.appendingPathComponent(name.replacingOccurrences(of: " ", with: "-") + ".sqlite").path
            FileManager.default.createFile(atPath: c.filePath, contents: nil)
            store.upsert(c)
            made.append(c)
            let ws = WorkspaceModel(session: DBSession(config: c))
            main.adopt(ws, c.id)
            spaces.append((c.id, ws))
        }
        let (aID, a) = spaces[0], (bID, b) = spaces[1]
        store.settings.tabsShown = "connection"
        main.selectedConnection = bID
        b.openQueryTab(); b.openQueryTab()
        main.selectedConnection = aID
        a.openQueryTab(); a.openQueryTab(); a.openQueryTab()
        guard a.tabs.count == 3, b.tabs.count == 2 else { check(false, "tabs: query tabs open (\(a.tabs.count), \(b.tabs.count))"); return }
        let t = a.tabs.map(\.id)
        a.selectedTab = t[0]; a.selectedTab = t[2]
        check(main.walkTabs(1) && a.selectedTab == t[0] && main.walkTabs(1) && a.selectedTab == t[1], "tabs: in the window, ⌃Tab walks the connection's tabs by use")
        main.endTabWalk()
        check(main.walkTabs(1) && a.selectedTab == t[2], "tabs: and after the release, ⌃Tab goes back to the tab the walk started from")
        main.endTabWalk()
        check(main.shownTabs().allSatisfy { $0.connection == aID }, "tabs: This Connection: only the connection's tabs take part")
        main.selectTab(offset: 1)
        check(a.selectedTab == t[0], "tabs: ⇧⌘] stays positional (the next tab in the row, round the end)")

        store.settings.tabLayout = "vertical"
        store.settings.tabsShown = "all"
        let shown = main.shownTabs()
        check(shown.map(\.connection) == [aID, aID, aID, bID, bID], "tabs: All Connections lists every connection's tabs, in the sidebar's order")
        // b's tab was shown before a's: walking by use reaches it and brings its connection to the front.
        b.selectedTab = b.tabs[1].id   // b is not on screen: not a use
        var steps = 0
        while main.selectedConnection == aID && steps < 5 { _ = main.walkTabs(1); steps += 1 }
        main.endTabWalk()
        check(main.selectedConnection == bID && main.tabMRU.order.first == b.selectedTab, "tabs: a walk reaches another connection's tab and switches to it (\(steps) steps)")
        main.showTab(t[2])
        check(main.selectedConnection == aID && a.selectedTab == t[2], "tabs: a click on another connection's tab (All Connections) shows it in its connection")
        store.settings.tabsShown = "connection"
        check(main.shownTabs().count == 3, "tabs: back to This Connection, the walk keeps to the connection on screen")
        var decoded = try? JSONDecoder().decode(AppSettings.self, from: JSONEncoder().encode(store.settings))
        check(decoded?.tabsShown == "connection" && decoded?.tabsOfAllConnections == false, "tabs: the column's choice is a saved setting")
        // The key of before, saved by every version whether chosen or not, is not read: every connection's by default.
        decoded = try? JSONDecoder().decode(AppSettings.self, from: Data(#"{"tabScope":"connection"}"#.utf8))
        check(decoded?.tabsOfAllConnections == true, "tabs: every connection's tabs are shown by default")
        row(check, main, store, a: (aID, a), b: (bID, b))
    }

    /// The row with every connection's tabs: the order they were opened in, whichever connection is on screen.
    @MainActor
    private static func row(_ check: (Bool, String) -> Void, _ main: MainModel, _ store: ConnectionStore,
                            a: (id: UUID, ws: WorkspaceModel), b: (id: UUID, ws: WorkspaceModel)) {
        store.settings.tabLayout = "horizontal"
        store.settings.tabsShown = "all"
        func ids() -> [UUID] { main.shownTabs().map(\.tab.id) }
        let opened = b.ws.tabs.map(\.id) + a.ws.tabs.map(\.id)
        main.selectedConnection = a.id
        let first = ids()
        main.selectedConnection = b.id
        check(first == opened && ids() == opened, "tabs: the row has every connection's tabs, in the order they were opened, the same with another connection on screen")
        main.selectedConnection = nil
        check(ids() == opened && main.keepsOtherTabs, "tabs: and with no connected connection on screen")
        check(main.origin(of: a.ws.tabs[0], in: a.ws) == "tabs A" && main.origin(of: b.ws.tabs[0], in: b.ws) == "tabs B", "tabs: each says which connection it is from")
        main.moveTab(opened[4], before: opened[1])
        let moved = [opened[0], opened[4], opened[1], opened[2], opened[3]]
        check(ids() == moved && a.ws.tabs.map(\.id) == [opened[4], opened[2], opened[3]], "tabs: a tab is dragged among those of another connection")
        main.showTab(opened[0])
        b.ws.openQueryTab()
        check(ids() == moved + [b.ws.tabs.last!.id], "tabs: a new tab goes at the end")
        b.ws.closeTab(b.ws.tabs.last!.id)
        check(main.selectedConnection == a.id && a.ws.selectedTab == opened[3], "tabs: closing the last tab shows the one before it, of another connection")
        main.showTab(opened[1])
        b.ws.closeTab(opened[1])
        check(main.selectedConnection == a.id && a.ws.selectedTab == opened[2], "tabs: closing a tab shows the next one in the row")
        b.ws.closeTab(opened[0])
        check(main.selectedConnection == a.id && a.ws.selectedTab == opened[2] && b.ws.tabs.isEmpty, "tabs: closing a tab that is not on screen changes nothing else")
        main.selectedConnection = b.id
        b.ws.openGlobalSQL(main: main, store: store)
        let g = b.ws.selectedTab, before = ids()
        main.selectedConnection = a.id
        check(ids() == before && before.last == g && a.ws.tabs.contains { $0.id == g }, "tabs: a Global SQL tab keeps its place when another connection is shown")
        store.settings.tabLayout = "vertical"
        check(main.shownTabs().first?.tab.id == g, "tabs: in the column the Global SQL tabs are a group of their own, first")
        store.settings.tabLayout = "horizontal"
        main.closeOtherTabs(opened[3])
        check(ids() == [opened[3]] && main.selectedConnection == a.id && a.ws.selectedTab == opened[3], "tabs: Close Other Tabs closes every other tab shown")
    }

    /// The sidebar search: scope, and the place before it, put back when it is cleared.
    @MainActor
    static func search(_ check: (Bool, String) -> Void) {
        let store = ConnectionStore()
        let main = MainModel(store: store)
        let a = UUID(), b = UUID()
        var scroll = CGPoint(x: 0, y: 240)
        main.sidebarScroll = (get: { scroll }, set: { scroll = $0 })
        main.collapsed = ["c:" + b.uuidString, "env:production"]
        main.selectedConnection = a
        main.sidebarSelection = .item(a, "table:main.orders")
        main.search = "ord"
        check(main.searchScope == .connection && main.searchIncludes(a) && !main.searchIncludes(b),
              "tabs: a search starts in This Connection when one is on screen")
        main.searchScope = .all
        check(main.searchIncludes(b), "tabs: All searches every connection")
        // What the search does to the sidebar meanwhile.
        main.collapsed.insert("c:" + a.uuidString)
        main.sidebarSelection = .connection(b)
        scroll = .zero
        main.search = "orde"
        check(main.beforeSearch?.scroll == CGPoint(x: 0, y: 240), "tabs: typing on keeps the place from before the search")
        main.search = ""
        _ = SelfTestForeignKeys.spin(1) { scroll.y == 240 }
        check(main.collapsed == ["c:" + b.uuidString, "env:production"] && main.sidebarSelection == .item(a, "table:main.orders")
              && scroll == CGPoint(x: 0, y: 240) && main.beforeSearch == nil,
              "tabs: clearing the search puts back the sections, the selection and the scroll offset exactly")
        // A result opened during the search stays selected, the sections around it open; the rest as before.
        let result = SidebarSelection.item(a, "table:main.customers")
        main.notePath(result, ["env:connected", "c:" + a.uuidString, "f:" + a.uuidString + ":tables"])
        main.collapsed = ["c:" + a.uuidString, "f:" + a.uuidString + ":tables", "env:production"]
        main.sidebarSelection = .connection(b)
        scroll = CGPoint(x: 0, y: 300)
        main.search = "cust"
        scroll = .zero
        main.sidebarSelection = result
        main.openItem(a, "table:main.customers")   // a click on the result (no workspace here: only noted)
        main.search = ""
        _ = SelfTestForeignKeys.spin(1) { scroll.y == 300 && main.revealRow != nil }
        check(main.sidebarSelection == result && main.collapsed == ["env:production"] && scroll.y == 300 && main.revealRow == result,
              "tabs: a result opened during the search stays selected and revealed (its sections open, the others and the scroll as before) (\(main.collapsed))")
        main.revealRow = nil
        main.search = "o"
        main.search = ""
        check(main.sidebarSelection == result, "tabs: a search with nothing opened puts the selection from before back")
        main.selectedConnection = nil
        main.search = "x"
        check(main.searchScope == .all, "tabs: with no connection on screen a search covers all")
        main.search = " "
        check(main.beforeSearch == nil, "tabs: a search of spaces only counts as cleared")
    }
}
