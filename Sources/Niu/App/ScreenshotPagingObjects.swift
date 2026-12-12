import AppKit

/// `sidebar-objects`: the invented warehouse of `sidebar-density` (40 tables, 6 views), connected and open, `pick_lists`
/// selected. Photographs it grouped by type (Comfortable), then with Group objects by type off at each density, and
/// prints `sidebar-objects:` lines, PASS/FAIL:
/// - flat: no Tables or Views folder, one alphabetical list mixing tables and views, the total (46) on the
///   connection's row; the selection kept through the switch, both ways;
/// - a search in the flat list shows only the matching objects, and its end brings the list back.
/// Writes `<file>-grouped.png`, `-flat-comfortable.png`, `-flat-cosy.png`, `-flat-compact.png` and `-side.png`.
///
/// `page-offset`: the demo database's `orders` (10 rows) in a table tab; Custom… 3 rows from offset 4 (rows 1005–1007,
/// "Rows 5–7 of 10" and the offset chip), photographed as `<file>`; then Custom… opened over it, `<file>-popover.png`.
extension ScreenshotRunner {
    static func sidebarObjectsScene(app: AppDelegate, path: String) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let main = app.main
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("sidebar-objects: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        func later(_ s: Double, _ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { run() } }
        }
        func finish() {
            print("sidebar-objects: done, \(fails) failure(s)")
            app.store.connections.forEach { main.disconnect($0.id) }
            app.store.settings.sidebarGroupObjects = true
            runCleanups()
            removeThrowawayFolder()
            exit(fails == 0 ? 0 : 1)
        }
        app.store.settings.sidebarDensity = SidebarDensity.comfortable.rawValue
        app.store.settings.sidebarGroupObjects = true
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("niu-shot-\(getpid())")
        let file = dir.appendingPathComponent("warehouse.sqlite").path
        guard makeWarehouse(file) else { check(false, "the invented database"); finish(); return }
        var c = ConnectionConfig()
        c.name = "Warehouse"
        c.kind = .sqlite
        c.tag = .staging
        c.filePath = file
        app.store.upsert(c)
        main.resort()
        main.connect(c.id)
        main.sidebarSelection = .connection(c.id)
        let base = (path as NSString).deletingPathExtension

        /// Every row of the sidebar made, then the rows in order (their selection values).
        func ordered() -> [SidebarSelection] {
            if let o = main.sidebarOutline?() { for r in 0..<o.numberOfRows { _ = o.rowView(atRow: r, makeIfNecessary: true) } }
            return main.sidebarRowsInOrder?() ?? []
        }
        func rowCount() -> Int { main.sidebarOutline?()?.numberOfRows ?? 0 }
        /// The objects' names in the order the sidebar shows them.
        func objects() -> [String] {
            guard let ws = main.workspaces[c.id] else { return [] }
            var byKey: [String: String] = [:]
            for t in ws.items { byKey[ws.space.key("table:\(t.id)")] = t.name }
            // Only rows wholly inside the visible part: a reused row view out of sight may still say its old place.
            return ordered().compactMap { v in
                guard case .item(_, let k) = v, main.sidebarRowVisible?(v) == true else { return nil }
                return byKey[k]
            }
        }
        /// All the objects of the list in order: read from the top, scrolling down a screen at a time (rows far out of
        /// sight are not made), then back to the top.
        func gather(_ then: @escaping ([String]) -> Void) {
            var all: [String] = [], seen = Set<String>()
            main.sidebarScroll?.set(CGPoint(x: 0, y: -10_000))
            func step(_ y: CGFloat, _ last: CGFloat?) {
                later(0.7) {
                    for n in objects() where seen.insert(n).inserted { all.append(n) }
                    let now = main.sidebarScroll?.get()?.y ?? 0
                    if let last, abs(now - last) < 1 {
                        main.sidebarScroll?.set(CGPoint(x: 0, y: -10_000))
                        later(0.4) { then(all) }
                        return
                    }
                    main.sidebarScroll?.set(CGPoint(x: 0, y: y + 250))
                    step(y + 250, now)
                }
            }
            step(main.sidebarScroll?.get()?.y ?? 0, nil)
        }
        func pick() -> SidebarSelection? {
            guard let ws = main.workspaces[c.id], let t = ws.items.first(where: { $0.name == "pick_lists" }) else { return nil }
            return .item(c.id, ws.space.key("table:\(t.id)"))
        }
        func shot(_ name: String, _ then: @escaping () -> Void) {
            later(1.5) {
                guard let w = app.window else { check(false, "the window"); finish(); return }
                _ = photograph(w, to: base + "-\(name).png")
                then()
            }
        }
        func waitReady(_ tries: Int, _ then: @escaping () -> Void) {
            if let ws = main.workspaces[c.id], ws.state == .ready, ws.items.count == 46 { then(); return }
            guard tries > 0 else { check(false, "the warehouse connects"); finish(); return }
            later(0.2) { waitReady(tries - 1, then) }
        }
        waitReady(100) {
            main.sidebarSelection = pick()
            later(1.0) {
            // Connecting opens the first table, and the selection follows the tab: select pick_lists once that is done.
            let selected = pick()
            main.sidebarSelection = selected
            later(1.0) {
                let groupedRows = rowCount()
                print("sidebar-objects: grouped: \(groupedRows) rows, selection \(String(describing: main.sidebarSelection))")
                gather { groupedObjects in
                shot("grouped") {
                    app.store.settings.sidebarGroupObjects = false
                    later(1.0) {
                        print("sidebar-objects: flat: selection \(String(describing: main.sidebarSelection))")
                        check(main.sidebarSelection == selected && selected != nil, "flat: the selection is kept (pick_lists)")
                        gather { objs in
                        check(rowCount() == groupedRows - 2, "flat: two rows fewer, the Tables and Views folders gone (\(groupedRows) → \(rowCount()))")
                        check(objs.count == 46 && objs == objs.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
                              && objs.firstIndex(of: "late_shipments").map { i in objs[i - 1] == "labels" && objs[i + 1] == "locations" } == true
                              && groupedObjects != objs,
                              "flat: one alphabetical list of the 46 tables and views, views among the tables (\(objs.count) objects: \(objs.joined(separator: " ")))")
                        shots([.comfortable, .cosy, .compact]) {
                            app.store.settings.sidebarDensity = SidebarDensity.comfortable.rawValue
                            main.search = "ship"
                            later(1.2) {
                                let found = objects()
                                check(Set(found) == ["late_shipments", "shipments"] && found.count == 2,
                                      "flat: a search shows only the matching objects (\(found))")
                                main.search = ""
                                later(1.2) {
                                    gather { back in
                                    check(back == objs, "flat: the search's end brings the 46 objects back, in the same order (\(back.count)\(back == objs ? "" : ": " + back.joined(separator: " ")))")
                                    app.store.settings.sidebarGroupObjects = true
                                    later(1.0) {
                                        check(main.sidebarSelection == selected && rowCount() == groupedRows,
                                              "grouped again: the folders are back and the selection kept (\(String(describing: main.sidebarSelection)))")
                                        gather { again in
                                        check(again == groupedObjects, "grouped again: the same objects in the same order as before\(again == groupedObjects ? "" : " (before: " + groupedObjects.joined(separator: " ") + "; now: " + again.joined(separator: " ") + ")")")
                                        sideBySide([base + "-grouped.png", base + "-flat-comfortable.png", base + "-flat-cosy.png", base + "-flat-compact.png"],
                                                   width: 300, to: base + "-side.png")
                                        finish()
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
        func shots(_ list: [SidebarDensity], _ then: @escaping () -> Void) {
            guard let d = list.first else { then(); return }
            app.store.settings.sidebarDensity = d.rawValue
            shot("flat-\(d.rawValue)") { shots(Array(list.dropFirst()), then) }
        }
    }

    static func pageOffsetScene(app: AppDelegate, path: String) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let main = app.main
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("page-offset: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        func later(_ s: Double, _ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { run() } }
        }
        func finish() {
            print("page-offset: done, \(fails) failure(s)")
            app.store.connections.forEach { main.disconnect($0.id) }
            runCleanups()
            removeThrowawayFolder()
            exit(fails == 0 ? 0 : 1)
        }
        guard let demo = app.store.connections.first(where: { $0.kind == .sqlite }) else { check(false, "the demo database"); finish(); return }
        main.connect(demo.id)
        main.sidebarSelection = .connection(demo.id)
        func model() -> TableTabModel? {
            if case .table(let m)? = main.workspaces[demo.id]?.activeTab?.content { return m }
            return nil
        }
        func wait(_ tries: Int, _ ok: @escaping () -> Bool, _ then: @escaping () -> Void) {
            if ok() { then(); return }
            guard tries > 0 else { check(false, "waited too long"); finish(); return }
            later(0.2) { wait(tries - 1, ok, then) }
        }
        wait(100, { main.workspaces[demo.id]?.state == .ready && main.workspaces[demo.id]?.items.isEmpty == false }) {
            guard let ws = main.workspaces[demo.id], let t = ws.items.first(where: { $0.name == "orders" }) else { check(false, "orders"); finish(); return }
            ws.openTable(t)
            wait(100, { model().map { !$0.loading && !$0.counting && $0.grid.rows.count == 10 } ?? false }) {
                guard let m = model() else { finish(); return }
                m.setPage(limit: 3, offset: 4)
                wait(100, { !m.loading && !m.counting && m.offset == 4 }) {
                    check(m.lastSQL.hasSuffix("LIMIT 3 OFFSET 4") && m.grid.rows.map { $0.first ?? nil } == ["1005", "1006", "1007"] && m.total == 10,
                          "3 rows from offset 4 are orders 1005–1007 of 10 (\(m.lastSQL))")
                    later(1.0) {
                        guard let w = app.window else { finish(); return }
                        _ = photograph(w, to: path)
                        NotificationCenter.default.post(name: PageSizeMenu.openCustom, object: nil)
                        later(1.2) {
                            _ = photograph(w, to: (path as NSString).deletingPathExtension + "-popover.png")
                            finish()
                        }
                    }
                }
            }
        }
    }
}
