import AppKit

/// Screenshot scenes of a MongoDB collection: the table, JSON and tree views, and the paste, export, import and result
/// sheets. They need a real server: the URL comes from `NIU_MONGO_URL` or `NIU_TLS_MONGO_URL`, the password
/// stays in memory (the saved connection has none). The scene fills the invented database `niu_test_shop` and drops
/// it before the process exits. Nothing is put on the clipboard.
///
/// Views: mongo-tree, mongo-tree-open (two documents opened down to nested fields and an array), mongo-cards (the Cards view, the first order open), mongo-cards-date (the same with the card of a date shown), mongo-table, mongo-drill (the Table view drilled into an order's items), mongo-json, mongo-paste, mongo-export, mongo-import, mongo-report.
extension ScreenshotRunner {
    static let mongoViews: Set<String> = ["mongo-tree", "mongo-tree-open", "mongo-cards", "mongo-cards-date", "mongo-tree-optclick", "mongo-tree-large", "mongo-edit-cell", "mongo-table", "mongo-drill", "mongo-drill-deep", "mongo-drill-clicks", "mongo-tree-pending", "mongo-table-pending", "mongo-review-columns", "mongo-review-inline", "mongo-json", "mongo-json-open", "mongo-paste", "mongo-export", "mongo-import", "mongo-report", "mongo-shell", "mongo-shell-error", "mongo-info", "mongo-no-match", "mongo-show-all"]
    static let mongoShopDB = "niu_test_shop"
    /// mongo-drill-deep: one order gets a nested `meta` to drill through.
    static var seedMeta = false

    /// The accessibility element of the main window labelled `label` (a button), depth first.
    /// A real click (down and up through the application's event queue) at `p`, in window coordinates; prints the
    /// chain of views under it.
    static func clickAt(_ p: NSPoint, in w: NSWindow) {
        var chain: [String] = []
        var v = w.contentView?.superview?.hitTest(p)
        while let x = v { chain.append(String(describing: type(of: x))); v = x.superview }
        print("screenshot: click at \(p): \(chain.prefix(8).joined(separator: " < "))")
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let ev = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) {
                NSApp.sendEvent(ev)
            }
        }
    }

    /// The document tree shown (the widest visible outline that is not the sidebar's).
    static func outline(in w: NSWindow) -> NSOutlineView? {
        var all: [NSOutlineView] = []
        func walk(_ v: NSView) { if let o = v as? DocumentOutlineView, !o.isHiddenOrHasHiddenAncestor { all.append(o) }; v.subviews.forEach(walk) }
        if let c = w.contentView { walk(c) }
        return all.max { $0.visibleRect.width < $1.visibleRect.width }
    }

    /// The table of the data grid shown (the widest visible table that is not an outline).
    static func gridTable(in w: NSWindow) -> NSTableView? {
        var best: NSTableView?
        func walk(_ v: NSView) {
            if let t = v as? NSTableView, !(t is NSOutlineView), !t.isHiddenOrHasHiddenAncestor,
               t.visibleRect.width > (best?.visibleRect.width ?? 0) { best = t }
            v.subviews.forEach(walk)
        }
        if let c = w.contentView { walk(c) }
        return best
    }

    /// A real double-click (two clicks, the second with a click count of 2) on a cell of the grid shown.
    @discardableResult
    static func doubleClick(row: Int, column title: String, in w: NSWindow) -> Bool {
        guard let t = gridTable(in: w), let c = t.tableColumns.firstIndex(where: { $0.title == title }), row < t.numberOfRows else {
            print("drill-clicks: no cell \(row) / \(title) (columns \(gridTable(in: w)?.tableColumns.map(\.title) ?? []))")
            return false
        }
        t.scrollRowToVisible(row)
        t.scrollColumnToVisible(c)
        let r = t.frameOfCell(atColumn: c, row: row)
        let p = t.convert(NSPoint(x: r.midX, y: r.midY), to: nil)
        var chain: [String] = []
        var v = w.contentView?.superview?.hitTest(p)
        while let x = v, chain.count < 4 { chain.append(String(describing: type(of: x))); v = x.superview }
        print("drill-clicks: double-click on \(row) / \(title) at \(p): \(chain.joined(separator: " < "))")
        // Queued, not sent: the table's mouse-down runs its own tracking loop, which takes the mouse-up from the queue.
        for n in 1...2 {
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let ev = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                               windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: n,
                                               pressure: type == .leftMouseDown ? 1 : 0) { NSApp.postEvent(ev, atStart: false) }
            }
        }
        return true
    }

    /// The five levels of the deep-drill scene opened by real double-clicks on the grid's cells, then `done`.
    static func drillDeepByClicks(_ m: MongoCollectionModel, _ done: @escaping () -> Void) {
        guard let app = NSApp.delegate as? AppDelegate, let w = app.window,
              let row = m.docs.firstIndex(where: { $0["meta"] != nil }) else { print("drill-clicks: no document with meta"); return }
        doubleClick(row: row, column: "meta", in: w)
        func step(_ keys: ArraySlice<String>, depth: Int) {
            let give = Date().addingTimeInterval(4)
            after({ m.drillCrumbs.count == depth || Date() >= give }) {
                guard m.drillCrumbs.count == depth else {
                    print("drill-clicks: FAIL the double-click did not open level \(depth - 1): crumbs \(m.drillCrumbs), editor open \(NSApp.windows.contains { $0.isSheet && $0.isVisible })")
                    return
                }
                guard let key = keys.first else { done(); return }
                let laid = Date().addingTimeInterval(0.3)
                after({ Date() >= laid }) {
                    guard let r = m.drillGrid.rows.firstIndex(where: { $0.first == key }) else { print("drill-clicks: no row \(key)"); return }
                    doubleClick(row: r, column: "value", in: w)
                    step(keys.dropFirst(), depth: depth + 1)
                }
            }
        }
        step(["@warehouse-sales-order", "lines", "first"], depth: 3)
    }

    /// The buttons of the drill bar as AppKit draws them, in window coordinates: the back chevron and the crumbs that
    /// are links (every crumb but the last), left to right. Found in the view tree (not through accessibility, which
    /// is not populated in this mode): SwiftUI buttons on the drill bar's row, the crumbs being those inside its
    /// horizontal scroll view.
    static func drillBarButtons(in w: NSWindow) -> (back: NSRect?, crumbs: [NSRect]) {
        var found: [(frame: NSRect, scrolled: Bool)] = []
        func walk(_ v: NSView, scrolled: Bool) {
            let name = String(describing: type(of: v))
            let inside = scrolled || name.hasPrefix("HostingScrollView")
            if name == "SwiftUIAppKitButton", !v.isHiddenOrHasHiddenAncestor {
                found.append((v.convert(v.bounds, to: nil), scrolled))
            }
            for s in v.subviews { walk(s, scrolled: inside) }
        }
        if let c = w.contentView { walk(c, scrolled: false) }
        // The crumbs: buttons in a scroll view no taller than a row, sharing one line.
        let rows = Dictionary(grouping: found.filter { $0.scrolled && $0.frame.height < 40 }, by: { Int($0.frame.midY.rounded()) })
        guard let row = rows.max(by: { $0.value.count < $1.value.count }) else { return (nil, []) }
        let crumbs = row.value.map(\.frame).sorted { $0.minX < $1.minX }
        let back = found.filter { !$0.scrolled && abs($0.frame.midY - CGFloat(row.key)) < 6 && $0.frame.maxX <= (crumbs.first?.minX ?? 0) }
            .map(\.frame).max { $0.minX < $1.minX }
        return (back, crumbs)
    }

    static func drillClicks(_ m: MongoCollectionModel) {
        var passed = 0, failed = 0
        func check(_ ok: Bool, _ what: String) {
            if ok { passed += 1 } else { failed += 1 }
            print("drill-clicks: \(ok ? "PASS" : "FAIL") \(what)")
        }
        // Each target: what it is, and the crumbs expected after it (from the six crumbs of the fifth level).
        enum Target { case crumb(Int), back, key }
        let targets: [Target] = [.crumb(4), .crumb(3), .crumb(2), .crumb(1), .crumb(0), .back, .key]
        func run(_ k: Int) {
            guard k < targets.count else {
                after({ true }) { print("drill-clicks: \(passed) passed, \(failed) failed") }
                return
            }
            after({ !m.running && !m.table.paths.isEmpty && !m.drilled }) {
              drillDeepByClicks(m) {
                after({ m.drillCrumbs.count == 6 }) {
                    // A moment, so the bar is laid out for the new level.
                    let laid = Date().addingTimeInterval(0.4)
                    after({ Date() >= laid }) {
                        guard let app = NSApp.delegate as? AppDelegate, let w = app.window else { return }
                        let before = m.drillCrumbs
                        let bar = drillBarButtons(in: w)
                        let expected: [String]
                        let what: String
                        switch targets[k] {
                        case .crumb(let i):
                            expected = i == 0 ? [] : Array(before.prefix(i + 1))
                            what = "click on crumb \(i) '\(before[i])'"
                            guard bar.crumbs.count == before.count - 1 else {
                                check(false, "\(what): \(bar.crumbs.count) crumb buttons found, \(before.count - 1) expected"); run(k + 1); return
                            }
                            clickAt(NSPoint(x: bar.crumbs[i].midX, y: bar.crumbs[i].midY), in: w)
                        case .back:
                            expected = Array(before.prefix(5))
                            what = "click on the back chevron"
                            guard let b = bar.back else { check(false, "\(what): not found"); run(k + 1); return }
                            clickAt(NSPoint(x: b.midX, y: b.midY), in: w)
                        case .key:
                            expected = Array(before.prefix(5))
                            what = "⌘["
                            for type in [NSEvent.EventType.keyDown, .keyUp] {
                                if let ev = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: .command, timestamp: ProcessInfo.processInfo.systemUptime,
                                                             windowNumber: w.windowNumber, context: nil, characters: "[", charactersIgnoringModifiers: "[",
                                                             isARepeat: false, keyCode: 33) { NSApp.sendEvent(ev) }
                            }
                        }
                        let settled = Date().addingTimeInterval(0.6)
                        after({ Date() >= settled }) {
                            check(m.drillCrumbs == expected, "\(what): \(m.drillCrumbs) (expected \(expected))")
                            // Back to the documents for the next target (a crumb of 0 already is).
                            if m.drilled { m.goToCrumb(0) }
                            run(k + 1)
                        }
                    }
                }
              }
            }
        }
        after({ !m.table.paths.isEmpty }) { run(0) }
    }

    /// The breadcrumb of the active collection tab, nil when the active tab is not one.
    static func mongoCrumbs() -> [String]? {
        guard let app = NSApp.delegate as? AppDelegate, let ws = app.main.selectedWorkspace,
              case .mongoCollection(let m)? = ws.activeTab?.content else { return nil }
        return m.drillCrumbs
    }

    static func mongoScene(app: AppDelegate, view: String) {
        let env = ProcessInfo.processInfo.environment
        guard let text = env["NIU_MONGO_URL"] ?? env["NIU_TLS_MONGO_URL"], let u = URLComponents(string: text), let host = u.host else {
            print("screenshot: \(view) needs NIU_MONGO_URL or NIU_TLS_MONGO_URL"); return
        }
        var c = ConnectionConfig()
        c.kind = .mongo
        c.name = "Shop (Mongo)"
        c.tag = .staging
        c.host = host; c.port = u.port ?? 27017
        c.user = u.user?.removingPercentEncoding ?? ""
        // mongo-tree-large: a collection seeded beforehand (NIU_SCREENSHOT_MONGO_DB / _COLLECTION), left as it is.
        let large = view == "mongo-tree-large"
        seedMeta = view == "mongo-drill-deep" || view == "mongo-drill-clicks"
        let collection = large ? (env["NIU_SCREENSHOT_MONGO_COLLECTION"] ?? "events") : "orders"
        c.database = large ? (env["NIU_SCREENSHOT_MONGO_DB"] ?? "niu_test_tree") : mongoShopDB
        let password = u.password?.removingPercentEncoding ?? ""
        if !large { seedShop(c, password: password) }
        app.store.upsert(c)
        app.main.resort()
        app.main.connect(c, password: password, sshPassword: nil, save: false)
        app.main.sidebarSelection = .connection(c.id)
        let main = app.main
        after({ main.workspaces[c.id].map { $0.state == .ready && !$0.loadingItems && $0.items.contains { $0.name == collection } } ?? false }) {
            guard let ws = main.workspaces[c.id] else { return }
            if view.hasPrefix("mongo-shell") {
                // The starter text as a new tab has it, run as it is; or a script whose third line has a typo.
                ws.openMongoShell(view == "mongo-shell-error" ? "// " + "orders, then a typo" + "\nshow dbs\nshow colections\ndb.orders.find()\n" : "")
                guard case .mongoShell(let sh)? = ws.activeTab?.content else { return }
                sh.run(all: true)
                return
            }
            ws.openCollection(collection)
            guard case .mongoCollection(let m)? = ws.activeTab?.content else { return }
            after({ !m.running && !m.docs.isEmpty }) { mongoView(m, view) }
        }
    }

    private static func mongoView(_ m: MongoCollectionModel, _ view: String) {
        switch view {
        case "mongo-tree-optclick":
            // A real ⌥-click on the third document's disclosure triangle: everything under it opens, the others stay
            // closed. Prints `optclick: PASS|FAIL`.
            let t = Date().addingTimeInterval(1.0)
            after({ Date() >= t }) {
                guard let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }), let o = outline(in: w) else {
                    print("optclick: FAIL no tree"); return
                }
                let before = o.numberOfRows
                guard let rv = o.rowView(atRow: 2, makeIfNecessary: false),
                      let b = rv.subviews.first(where: { $0.identifier == NSOutlineView.disclosureButtonIdentifier }) as? NSButton else {
                    print("optclick: FAIL no disclosure button on row 3"); return
                }
                print("optclick: triangle tint \(b.contentTintColor == DocumentOutlineView.disclosureTint ? "primary label colour" : String(describing: b.contentTintColor))")
                let p = b.convert(NSPoint(x: b.bounds.midX, y: b.bounds.midY), to: nil)
                // Posted to the queue, down then up, as the window server delivers them: the triangle's tracking reads
                // the up (with its option flag) from the queue.
                @MainActor func post(_ type: NSEvent.EventType) {
                    if let ev = NSEvent.mouseEvent(with: type, location: p, modifierFlags: .option, timestamp: ProcessInfo.processInfo.systemUptime,
                                                   windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseDown ? 1 : 0) {
                        NSApp.postEvent(ev, atStart: false)
                    }
                }
                post(.leftMouseDown)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { MainActor.assumeIsolated { post(.leftMouseUp) } }
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
                    MainActor.assumeIsolated {
                        var closed = 0, under = 0, others = 0
                        for r in 0..<o.numberOfRows {
                            guard let item = o.item(atRow: r), o.isExpandable(item) else { continue }
                            let doc = o.parent(forItem: item) == nil ? o.childIndex(forItem: item) : -1
                            var top: Any? = item
                            while let p = o.parent(forItem: top) { top = p }
                            let inThird = o.childIndex(forItem: top as Any) == 2
                            if inThird { under += 1; if !o.isItemExpanded(item) { closed += 1 } } else if doc >= 0, o.isItemExpanded(item) { others += 1 }
                        }
                        let ok = o.numberOfRows > before + 7 && closed == 0 && others == 0
                        print("optclick: \(ok ? "PASS" : "FAIL") ⌥-click opened \(o.numberOfRows - before) rows, \(under) containers under the document, \(closed) left closed, \(others) other documents opened")
                    }
                }
            }
        case "mongo-info":
            m.section = .stats
            m.info.load()
        case "mongo-table":
            m.sortText = "{ total: -1 }"
            m.find(resetPage: true)
            m.viewMode = .table
            after({ !m.running }) { m.flattened = [["customer"]] }
        case "mongo-drill":
            // The Table view drilled into the items of an order with three lines, the second line selected.
            m.viewMode = .table
            after({ !m.table.paths.isEmpty }) {
                if let c = m.table.paths.firstIndex(of: ["items"]) { m.editCell(row: 2, column: c) }
                m.drillFilter = ""
            }
        case "mongo-drill-deep":
            // Five levels through single documents, one key with "@" and "-": the breadcrumb at that depth.
            m.viewMode = .table
            after({ !m.table.paths.isEmpty }) {
                guard let row = m.docs.firstIndex(where: { $0["meta"] != nil }), let c = m.table.paths.firstIndex(of: ["meta"]) else {
                    print("screenshot: no document with meta"); return
                }
                m.editCell(row: row, column: c)
                for key in ["@warehouse-sales-order", "lines", "first"] {
                    if let r = m.drillGrid.rows.firstIndex(where: { $0.first == key }) { m.drillCell(row: r, column: 1) }
                }
            }
        case "mongo-drill-clicks":
            // The breadcrumb driven the way a person drives it: five levels deep by double-clicks on the grid's cells
            // (through a key with "@" and "-"), then a real mouse click on each crumb and on the back chevron, and ⌘[
            // as a real key event, each time from the fifth level. Prints "drill-clicks: PASS/FAIL …" and a total.
            m.viewMode = .table
            drillClicks(m)
        case "mongo-edit-cell":
            // NIU_SCREENSHOT_EDIT_FIELD: the column double-clicked (default "status").
            let field = ProcessInfo.processInfo.environment["NIU_SCREENSHOT_EDIT_FIELD"] ?? "status"
            m.viewMode = .table
            after({ !m.table.paths.isEmpty }) {
                let t0 = Date()
                if let c = m.table.paths.firstIndex(of: field.split(separator: ".").map(String.init)) { m.editCell(row: 0, column: c) }
                print("screenshot: editCell took \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
                // NIU_SCREENSHOT_EDIT_ESC=1: press Escape in the editor, as a person would to leave it.
                if ProcessInfo.processInfo.environment["NIU_SCREENSHOT_EDIT_ESC"] == "1" {
                    after({ NSApp.windows.contains { $0.isSheet && $0.isVisible } }) {
                        guard let w = NSApp.windows.first(where: { $0.isSheet && $0.isVisible }) else { return }
                        print("screenshot: sheet shown after \(Int(Date().timeIntervalSince(t0) * 1000)) ms")
                        let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: w.windowNumber,
                                                 context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)
                        if let e { NSApp.sendEvent(e) }
                        after({ true }) { print("screenshot: \(Int(Date().timeIntervalSince(t0) * 1000)) ms, after Escape, editing open: \(m.editing != nil), windows: \(NSApp.windows.filter(\.isVisible).map { String(describing: type(of: $0)) })") }
                    }
                }
            }
        case "mongo-json":
            m.viewMode = .json
            after({ m.json.layout != nil && !m.json.building }) {
                m.json.collapseAll()
                // The first document open (its objects and arrays still folded); the rest one line each.
                if let l = m.json.layout, let first = l.documentLines.first { m.json.toggle(line: first) }
            }
        case "mongo-json-open":
            // Every document open: the colours of keys, strings, numbers, booleans, null, ObjectIds and dates.
            m.viewMode = .json
        case "mongo-paste":
            m.paste(pasteSample)
        case "mongo-no-match", "mongo-show-all":
            // A filter that matches nothing, with its two Show All buttons; mongo-show-all then uses them.
            m.filterText = "{ status: 'lost' }"
            m.find(resetPage: true)
            after({ !m.running && !m.counting }) {
                print("screenshot: no match, \(m.docs.count) documents, \(m.error ?? "no error")")
                guard view == "mongo-show-all" else { return }
                m.showAll()
                after({ !m.running && !m.counting }) {
                    print("screenshot: show all, \(m.docs.count) documents, total \(m.total ?? -1), filter \(m.filterText), \(m.canShowAll ? "on" : "off")")
                }
            }
        case "mongo-export":
            m.filterText = "{ status: 'paid' }"
            m.find(resetPage: true)
            after({ !m.running }) {
                m.beginExport()
                if var d = m.exportDraft { d.options.format = .csv; m.exportDraft = d }
            }
        case "mongo-import":
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("niu-screenshot-customers.csv")
            try? Data(importSample.utf8).write(to: url)
            cleanups.append { try? FileManager.default.removeItem(at: url) }
            m.openImport(url)
        case "mongo-report":
            if let parsed = try? MongoPaste.parse(pasteSample) {
                m.insertPasted(PasteDraft(parsed: parsed))
            }
        case "mongo-cards", "mongo-cards-date":
            // The Cards view with the first order open; -date: the card of its date shown under it.
            m.viewMode = .cards
            after({ (m.cardActions.controller as? DocumentCardsController)?.roots.isEmpty == false }) {
                guard let c = m.cardActions.controller as? DocumentCardsController, let first = c.roots.first else { return }
                c.setOpen(first, true)
                // The scroller flashes over the cards' edge when a card opens: not part of the picture.
                c.scroll.hasVerticalScroller = false
                guard view == "mongo-cards-date" else { return }
                // A row has real cells (and so a place for the card) while the pointer is on it: the row of the
                // first date is taken as that one, whatever the real pointer does.
                DocumentCardsController.followsPointer = false
                let t = Date().addingTimeInterval(0.8)
                after({ Date() >= t }) {
                    func isDate(_ item: DocumentCardsController.Item?) -> Bool { if case .datetime? = item?.node.value { return true }; return false }
                    if let r = c.rows.firstIndex(where: { isDate($0.left?.item) || isDate($0.right?.item) }) { c.hover(row: r) }
                    var cell: CardCell?
                    func walk(_ v: NSView) {
                        if cell == nil, let x = v as? CardCell, x.date != nil, !x.isHiddenOrHasHiddenAncestor { cell = x }
                        v.subviews.forEach(walk)
                    }
                    walk(c.table)
                    guard let cell, let moment = cell.date, let w = c.table.window else { print("screenshot: no date in the cards"); return }
                    DateHintPanel.shared.showForPicture(moment, at: w.convertToScreen(cell.label.convert(cell.label.bounds, to: nil)), in: w)
                }
            }
        case "mongo-tree-open":
            // The first order opened down to its customer's address and geo point, the third down to the second of
            // its three items: nested documents and an array, the other orders one line each.
            m.viewMode = .tree
            after({ !m.running && !m.docs.isEmpty }) {
                after({ m.treeActions.controller != nil }) {
                    m.treeActions.reveal(doc: 0, steps: [.key("customer"), .key("address"), .key("geo"), .key("lat")])
                    m.treeActions.reveal(doc: 2, steps: [.key("items"), .index(1), .key("sku")])
                }
            }
        case "mongo-tree-pending":
            // Pinned columns, staged edits in the second document (expanded to the changed city), a deletion.
            m.viewMode = .tree
            after({ !m.running && !m.docs.isEmpty }) {
                if m.pins.isEmpty { m.togglePin("status"); m.togglePin("customer.name") }
                stageDemo(m)
                after({ m.treeActions.controller != nil }) {
                    m.treeActions.reveal(doc: 1, steps: [.key("customer"), .key("address"), .key("city")])
                }
            }
        case "mongo-table-pending":
            m.viewMode = .table
            after({ !m.running && !m.table.paths.isEmpty }) {
                m.flattened = [["customer"]]
                stageDemo(m)
            }
        case "mongo-review-columns", "mongo-review-inline":
            m.viewMode = .table
            after({ !m.running && !m.table.paths.isEmpty }) {
                stageDemo(m)
                m.reviewCollapsed = false
                m.reviewInline = view == "mongo-review-inline"
                if let first = m.reviewLines.first { m.reviewSelection = first.id }
            }
        default:
            m.viewMode = .tree
        }
    }

    /// Staged edits for the pending-state pictures: the second document's status, city and total, the fourth
    /// document's note removed (when it has one) and the fifth document marked for deletion. Nothing is written.
    static func stageDemo(_ m: MongoCollectionModel) {
        guard m.docs.count >= 5 else { return }
        let status = m.docs[1]["status"]?.stringValue == "paid" ? "shipped" : "paid"
        m.stageField(1, [.key("status")], .string(status))
        m.stageField(1, [.key("customer"), .key("address"), .key("city")], .string("Sant Cugat del Vallès"))
        if case .double(let t)? = m.docs[1]["total"] { m.stageField(1, [.key("total")], .double(((t + 12.5) * 100).rounded() / 100)) }
        m.stageField(3, [.key("paid")], nil)
        m.setDeleted(4, true)
    }

    /// Two new orders and one whose `_id` is already in the collection.
    static let pasteSample = """
    [
      {"_id": {"$oid": "65a1b2c3d4e5f60718293a01"}, "status": "paid", "total": 18.5},
      {"_id": {"$oid": "65f0000000000000000000a1"}, "status": "new", "customer": {"name": "Pau Serra", "address": {"city": "Lleida"}}, "total": {"$numberDecimal": "42.10"}, "createdAt": {"$date": "2024-03-02T09:15:00.000Z"}},
      {"_id": {"$oid": "65f0000000000000000000a2"}, "status": "new", "customer": {"name": "Laia Puig"}, "items": [{"sku": "MUG-01", "qty": 2}], "total": 21.0}
    ]
    """

    static let importSample = """
    _id,name,email,address.city,address.zip,vip,since,orders
    65f1000000000000000000b1,Marta Vidal,marta@example.com,Girona,17001,true,2023-05-14T10:00:00Z,12
    65f1000000000000000000b2,Joan Soler,joan@example.com,Vic,08500,false,2022-11-02T08:30:00Z,3
    65f1000000000000000000b3,"Roca, Anna",anna@example.com,Reus,,true,2024-01-20T17:45:00Z,27
    65f1000000000000000000b4,Pere Mas,,Olot,17800,false,,0
    65f1000000000000000000b5,Núria Font,nuria@example.com,Manresa,08240,true,2021-07-09T12:00:00Z,41

    """

    /// The invented shop: orders with nested customers and arrays of items. Dropped at exit.
    static func seedShop(_ c: ConnectionConfig, password: String) {
        var cc = c
        cc.password = password
        let d = MongoDriver(config: cc)
        guard (try? d.connect()) != nil else { print("screenshot: cannot reach the MongoDB server"); return }
        try? d.dropDatabase(mongoShopDB)
        let people: [(String, String, String)] = [
            ("Marta Vidal", "Girona", "17001"), ("Joan Soler", "Vic", "08500"), ("Anna Roca", "Reus", "43201"),
            ("Pere Mas", "Olot", "17800"), ("Núria Font", "Manresa", "08240"), ("Jordi Camps", "Tarragona", "43001"),
        ]
        let skus: [(String, Double)] = [("MUG-01", 9.5), ("TEE-M", 19.0), ("CAP-02", 14.0), ("BAG-L", 32.0), ("PIN-05", 3.5)]
        let statuses = ["paid", "shipped", "paid", "new", "cancelled", "paid"]
        var docs: [BSONDocument] = []
        for i in 0..<18 {
            let p = people[i % people.count]
            var items: [BSON] = []
            var total = 0.0
            for k in 0..<(1 + i % 3) {
                let s = skus[(i + k * 2) % skus.count], qty = 1 + (i + k) % 3
                total += s.1 * Double(qty)
                items.append(.document(BSONDocument([("sku", .string(s.0)), ("qty", .int32(Int32(qty))), ("price", .double(s.1))])))
            }
            var address: [(String, BSON)] = [("city", .string(p.1)), ("zip", .string(p.2))]
            if i % 4 == 0 { address.append(("geo", .document(BSONDocument([("lat", .double(41.98 + Double(i) / 100)), ("lng", .double(2.82))])))) }
            var fields: [(String, BSON)] = [
                ("_id", .objectId(ObjectId(hex: String(format: "65a1b2c3d4e5f60718293a%02x", i + 1))!)),
                ("number", .int64(240_000 + Int64(i))),
                ("status", .string(statuses[i % statuses.count])),
                ("customer", .document(BSONDocument([("name", .string(p.0)), ("address", .document(BSONDocument(address)))]))),
                ("items", .array(items)),
                ("total", .double((total * 100).rounded() / 100)),
                ("paid", .bool(statuses[i % statuses.count] != "new")),
                ("createdAt", .datetime(1_706_695_200_000 + Int64(i) * 86_400_000 * 3 + Int64(i * 7_919_000))),
            ]
            if i % 5 == 2 { fields.append(("coupon", .null)) }
            if i % 6 == 1 { fields.append(("note", .string("Leave at the door, \"blue\" building"))) }
            if seedMeta && i == 2 {
                let first = BSONDocument([("sku", .string("MUG-01")), ("qty", .int32(2)), ("bin", .string("A-03"))])
                let order = BSONDocument([("lines", .document(BSONDocument([("first", .document(first)), ("count", .int32(1))]))), ("dock", .string("north"))])
                fields.append(("meta", .document(BSONDocument([("@warehouse-sales-order", .document(order)), ("source", .string("web"))]))))
            }
            docs.append(BSONDocument(fields))
        }
        _ = try? d.insert(db: mongoShopDB, coll: "orders", docs: docs)
        _ = try? d.insert(db: mongoShopDB, coll: "customers", docs: people.enumerated().map { i, p in
            BSONDocument([("_id", .int32(Int32(i + 1))), ("name", .string(p.0)), ("city", .string(p.1))])
        })
        d.close()
        cleanups.append {
            guard (try? d.connect()) != nil else { return }
            try? d.dropDatabase(mongoShopDB)
            d.close()
        }
    }
}
