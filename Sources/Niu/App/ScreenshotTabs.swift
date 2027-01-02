import AppKit

/// `tabs-mru`: five query tabs in the demo, visited 1, 3, 5; real ⌃Tab key presses and ⌃ releases (flagsChanged)
/// posted to the event queue walk them by use. `tabs-all`: vertical tabs listing All Connections (the demo and the
/// CSV demo). `sidebar-search`: invented connections, the sidebar scrolled and a section closed; a search in This
/// Connection and All (pictures `-results.png`, `-results-all.png`), cleared: the place comes back. Prints
/// `tabs: PASS|FAIL <what>` lines and `tabs: done, <n> failure(s)`.
extension ScreenshotRunner {
    static let tabViews: Set<String> = ["tabs-mru", "tabs-all", "tabs-all-row", "tabs-all-other", "sidebar-search"]

    static func tabsScene(app: AppDelegate, view: String, path: String) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let main = app.main
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("tabs: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        func later(_ s: Double, _ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { run() } }
        }
        guard let demo = app.store.connections.first(where: { $0.kind == .sqlite }),
              let csv = app.store.connections.first(where: { $0.kind == .csv }) else { check(false, "the demo connections"); return }
        func ready(_ id: UUID) -> Bool { main.workspaces[id].map { $0.state == .ready && !$0.items.isEmpty } ?? false }

        switch view {
        case "tabs-mru":
            main.connect(demo.id)
            main.sidebarSelection = .connection(demo.id)
            // Once the connection has settled (it may open a tab of its own a moment after it is ready): only ours.
            var settled = false
            after({ ready(demo.id) }) { later(1.2) { settled = true } }
            after({ settled }) {
                guard let ws = main.workspaces[demo.id], let w = app.window else { return }
                ws.closeTabs(ws.tabs.map(\.id))
                for n in 1...5 { ws.openQueryTab("SELECT \(n) AS tab") }
                let t = ws.tabs.map(\.id)
                guard t.count == 5 else { check(false, "five query tabs"); return }
                for i in [0, 2, 4] { ws.selectedTab = t[i] }
                let name = { (id: UUID?) in ws.tabs.firstIndex { $0.id == id }.map { "\($0 + 1)" } ?? "-" }
                let tab = 48 as UInt16, ch = 9
                // ⌃ down, Tab, Tab (⌃ held), ⌃ up; then ⌃Tab and release; then ⌃⇧Tab and release.
                let script: [(String, @MainActor () -> Void, @MainActor () -> Bool)] = [
                    ("⌃Tab from 5 (visited 1, 3, 5) shows 3, the walk going on while ⌃ is held",
                     { postFlags(.control, in: w); postKey(tab, ch, in: w, flags: .control) },
                     { ws.selectedTab == t[2] && main.tabMRU.walking }),
                    ("Tab again with ⌃ held shows 1; the use order has not moved",
                     { postKey(tab, ch, in: w, flags: .control) },
                     { ws.selectedTab == t[0] && main.tabMRU.walking && main.tabMRU.order.prefix(3) == [t[4], t[2], t[0]] }),
                    ("releasing ⌃ (flagsChanged) commits: 1 is the most recent",
                     { postFlags([], in: w) },
                     { !main.tabMRU.walking && main.tabMRU.order.first == t[0] }),
                    ("then ⌃Tab and release shows 5",
                     { postFlags(.control, in: w); postKey(tab, ch, in: w, flags: .control); postFlags([], in: w) },
                     { ws.selectedTab == t[4] && !main.tabMRU.walking }),
                    ("⌃⇧Tab walks the other way: the least recently used tab (2)",
                     { postFlags(.control, in: w); postFlags([.control, .shift], code: 56, in: w); postKey(tab, ch, in: w, flags: [.control, .shift]); postFlags([], in: w) },
                     { ws.selectedTab == t[1] && !main.tabMRU.walking }),
                    ("Tab without ⌃ is not taken for a walk",
                     { postKey(tab, ch, in: w) },
                     { ws.selectedTab == t[1] && !main.tabMRU.walking }),
                ]
                @MainActor func step(_ i: Int) {
                    guard i < script.count else {
                        // Positional: Show Next Tab (⇧⌘]) goes to the next in the row.
                        app.nextTab()
                        check(ws.selectedTab == t[2], "Show Next Tab (⇧⌘]) stays positional: 2 → 3 (\(name(ws.selectedTab)))")
                        print("tabs: done, \(fails) failure(s)")
                        return
                    }
                    let (what, act, ok) = script[i]
                    act()
                    later(0.5) {
                        check(ok(), "a real key event: \(what) (on \(name(ws.selectedTab)), order \(main.tabMRU.order.prefix(5).map(name)))")
                        step(i + 1)
                    }
                }
                w.makeFirstResponder(nil)
                later(0.8) { step(0) }
            }

        case "tabs-all", "tabs-all-row", "tabs-all-other":
            app.store.settings.tabLayout = view == "tabs-all" ? "vertical" : "horizontal"
            main.connect(csv.id)
            main.connect(demo.id)
            main.sidebarSelection = .connection(demo.id)
            after({ ready(demo.id) && ready(csv.id) }) {
                guard let d = main.workspaces[demo.id], let c = main.workspaces[csv.id] else { return }
                if let o = c.items.first { c.openTable(o) }
                if let o = d.items.first(where: { $0.name == "orders" }) { d.openTable(o) }
                d.openQueryTab("SELECT status, count(*) FROM orders GROUP BY status")
                if let o = d.items.first(where: { $0.name == "customers" }) { d.openTable(o) }
                d.openGlobalSQL(main: main, store: app.store)
                main.selectedConnection = demo.id
                if let t = d.tabs.first(where: { $0.title == "orders" }) { main.showTab(t.id) }
                if view == "tabs-all-other" {
                    // A connection that is not connected: the others' tabs stay.
                    var c = ConnectionConfig()
                    c.kind = .postgres; c.name = "Warehouse"; c.host = "db.example.test"
                    app.store.upsert(c)
                    main.sidebarSelection = .connection(c.id)
                    main.selectedConnection = c.id
                }
                later(1.0) {
                    let shown = main.shownTabs()
                    check(Set(shown.map(\.connection)) == [demo.id, csv.id] && shown.count == d.tabs.count + c.tabs.count,
                          "All Connections lists the tabs of both connections (\(shown.count))")
                    print("tabs: done, \(fails) failure(s)")
                }
            }

        default: // sidebar-search
            let names = ["Billing", "Catalog", "Checkout", "Fulfilment", "Inventory", "Invoices", "Loyalty", "Marketing", "Payments",
                         "Pricing", "Reports", "Returns", "Reviews", "Search", "Shipping", "Support", "Tax", "Vendors"].flatMap { [$0 + " EU", $0 + " US"] }
            var others: [ConnectionConfig] = []
            for (i, n) in names.enumerated() {
                var c = ConnectionConfig()
                c.kind = i % 3 == 0 ? .mysql : .postgres
                c.name = n
                c.tag = [.testing, .staging, .production][i % 3]
                c.host = "\(n.lowercased())-db.example.test"
                c.port = c.kind.defaultPort
                app.store.upsert(c)
                others.append(c)
            }
            main.resort()
            main.connect(demo.id)
            main.sidebarSelection = .connection(demo.id)
            after({ ready(demo.id) }) {
                guard let ws = main.workspaces[demo.id], let w = app.window else { return }
                if let o = ws.items.first(where: { $0.name == "orders" }) { ws.openTable(o) }
                main.collapsed.insert("env:testing")
                later(0.8) {
                    guard let scroll = main.sidebarScroll else { check(false, "the sidebar's scroll view"); return }
                    scroll.set(CGPoint(x: 0, y: 160))
                    main.sidebarSelection = .connection(others[4].id)
                    later(0.5) {
                        let place = SidebarPlace(collapsed: main.collapsed, selection: main.sidebarSelection, scroll: scroll.get())
                        check((place.scroll?.y ?? 0) > 100, "the sidebar is scrolled before the search (\(place.scroll.map { "\($0.y)" } ?? "none"))")
                        main.search = "ord"
                        later(1.0) {
                            check(main.searchScope == .connection, "the search starts in This Connection (the demo is on screen)")
                            print("tabs: scroll offset during the search \(scroll.get().map { "\($0.y)" } ?? "-")")
                            _ = photograph(w, to: path.replacingOccurrences(of: ".png", with: "-results.png"))
                            main.searchScope = .all
                            later(0.8) {
                                _ = photograph(w, to: path.replacingOccurrences(of: ".png", with: "-results-all.png"))
                                main.collapsed.insert("c:" + demo.id.uuidString)   // a toggle during the search
                                main.search = ""
                                later(1.0) {
                                    let now = SidebarPlace(collapsed: main.collapsed, selection: main.sidebarSelection, scroll: scroll.get())
                                    check(now.collapsed == place.collapsed && now.selection == place.selection,
                                          "clearing the search puts back the sections and the selection")
                                    check(now.scroll == place.scroll, "and the scroll offset, exactly (\(place.scroll.map { "\($0.y)" } ?? "-") → \(now.scroll.map { "\($0.y)" } ?? "-"))")
                                    // Round two: the demo and its Tables folder closed, a result opened during the search.
                                    guard let cust = ws.items.first(where: { $0.name == "customers" }) else { check(false, "the customers table"); return }
                                    let row = SidebarSelection.item(demo.id, ws.primary.key("table:\(cust.id)"))
                                    let tables = "f:\(demo.id.uuidString):tables", branch = "c:" + demo.id.uuidString
                                    main.collapsed.formUnion([tables, branch])
                                    later(0.5) {
                                        let closed = main.collapsed
                                        main.search = "cust"
                                        later(1.0) {
                                            check(main.sidebarPath(of: row).contains(tables), "the result's row knows its folders (\(main.sidebarPath(of: row).count))")
                                            main.sidebarSelection = row
                                            main.select(row)   // as a click on the result does
                                            later(0.8) {
                                                main.search = ""
                                                later(1.2) {
                                                    check(main.sidebarSelection == row && !main.collapsed.contains(tables) && !main.collapsed.contains(branch)
                                                          && main.collapsed == closed.subtracting([tables, branch]),
                                                          "a result opened during the search stays selected, its connection and folder open, the rest as before")
                                                    check(main.sidebarRowVisible?(row) == true, "and its row is in view")
                                                    if case .table(let m)? = ws.activeTab?.content { check(m.table.name == "customers", "and its tab is open") }
                                                    print("tabs: done, \(fails) failure(s)")
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
    }
}
