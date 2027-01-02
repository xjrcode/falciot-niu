import AppKit
import SwiftUI

/// The document tree of a MongoDB collection tab (the default view). The checks run on what the person sees: the tree's
/// outline view hosted in a window, alone and inside the real collection tab (`MongoCollectionView`), with documents
/// of an awkward shape (a long multi-line string with runs of punctuation, objects four levels deep with nulls, empty
/// arrays, arrays of objects, a key repeated inside one document). Live: a collection of 1,200 such documents read the
/// way a tab reads it (first page of 50, estimated count), on a server reached directly and, in SelfTestMongoSRV, through
/// SSH to a replica set.
@MainActor
enum SelfTestMongoTree {
    nonisolated static let testDB = "niu_test_tree_check"

    /// Documents shaped like the ones the tree once showed as empty rows.
    nonisolated static func shapedDocs(_ n: Int, from start: Int = 0) -> [BSONDocument] {
        let note = "First line of the note\nSecond line\n" + String(repeating: "-", count: 180) + "\n" + String(repeating: "=", count: 60)
            + "\r\nend\n" + String(repeating: "*", count: 90)
        return (start..<(start + n)).map { i in
            let owner = BSONDocument([("name", .string("owner \(i % 7)")), ("id", .int32(Int32(i))), ("flags", .array([])), ("left", .null)])
            let meta = BSONDocument([("source", .string("import")), ("version", .int32(3)), ("extra", .null), ("tags", .array([])),
                                     ("owner", .document(owner))])
            let line1 = BSONDocument([("sku", .string("A\(i)")), ("qty", .int32(1)), ("price", .double(9.5)),
                                      ("attrs", .document(BSONDocument([("size", .null), ("colour", .string("red"))])))])
            let line2 = BSONDocument([("sku", .string("B")), ("qty", .int64(2)), ("price", .null), ("attrs", .document(BSONDocument()))])
            let payload = BSONDocument([("meta", .document(meta)), ("lines", .array([.document(line1), .document(line2)])),
                                        ("empty", .array([])), ("nothing", .null), ("count", .int64(Int64(i)))])
            return BSONDocument([("_id", .objectId(ObjectId())), ("createdAt", .datetime(1_700_000_000_000 + Int64(i) * 1000)),
                                 ("code", .string("C\(i)")), ("status", .string(["new", "paid", "sent"][i % 3])), ("country", .string("ES")),
                                 ("note", .string(note)), ("payload", .document(payload))])
        }
    }

    static func run(_ check: (Bool, String) -> Void) {
        controller(check)
        hosted(check)
        let env = ProcessInfo.processInfo.environment
        if env["NIU_MONGO_TEST"] == "1" || env["NIU_TLS_TEST"] == "1",
           let url = env["NIU_MONGO_URL"] ?? env["NIU_TLS_MONGO_URL"] {
            live(url, check)
        }
    }

    /// 1,200 documents on a server reached directly: the tab opens on the tree with the first 50.
    private static func live(_ url: String, _ check: (Bool, String) -> Void) {
        var c = ConnectionConfig()
        c.name = "selftest mongo tree"; c.kind = .mongo; c.options["mongo.uri"] = url
        let s = DBSession(config: c)
        final class Box: @unchecked Sendable { var done = false; var problem: String?; var dropped = false; var loading: String? = "not run" }
        let box = Box()
        Task { @MainActor in
            do {
                try await s.connect()
                guard let d = s.mongo else { throw DBError("no MongoDB driver") }
                _ = try? await s.perform { try d.dropDatabase(testDB) }
                box.problem = await collectionTab(s, d, db: testDB, coll: "events", count: 1200)
                box.loading = await loadingStates(s, d, db: testDB, coll: "events", count: 1200)
            } catch { box.problem = error.localizedDescription }
            if let d = s.mongo {
                let name = testDB
                let left = try? await s.perform { () -> [String] in try d.dropDatabase(name); return try d.listDatabases().map(\.name) }
                box.dropped = left.map { !$0.contains(name) } ?? false
            }
            box.done = true
        }
        let end = Date().addingTimeInterval(180)
        while !box.done && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        s.close()
        check(box.done && box.problem == nil, "mongo tree live: a 1,200-document collection opens on the tree with its first 50 documents" + (box.problem.map { ": " + $0 } ?? ""))
        check(box.done && box.loading == nil, "mongo tree live: a slow count does not hold the page back; Cancel stops waiting and drops the late answer; no match is an empty state, not an error" + (box.loading.map { ": " + $0 } ?? ""))
        check(box.dropped, "mongo tree live: the test database \(testDB) is dropped at the end")
    }

    /// The outline on its own: rows, cells, expanding, ids, a new result keeping what is expanded.
    private static func controller(_ check: (Bool, String) -> Void) {
        let docs = shapedDocs(50)
        let c = DocumentOutlineController()
        c.show([], version: 0)
        check(c.outline.numberOfRows == 0, "mongo tree: no documents yet -> no rows")
        c.show(docs, version: 1)
        check(c.outline.numberOfRows == 50, "mongo tree: the page's 50 documents are 50 rows as soon as they arrive (\(c.outline.numberOfRows))")
        let first = c.node(atRow: 0)
        check(first?.key.hasPrefix("(1) ") == true && first?.summary.contains("createdAt: ISODate(") == true && first?.typeLabel.isEmpty == false,
              "mongo tree: a document row has its label, a preview of its fields and its type")
        let cell = c.outlineView(c.outline, viewFor: c.outline.tableColumns[1], item: c.outline.item(atRow: 0)!) as? NSTableCellView
        check(cell?.textField?.stringValue.isEmpty == false, "mongo tree: the value cell of a document row shows text")

        c.outline.expandItem(c.outline.item(atRow: 0))
        check(c.outline.numberOfRows == 50 + 7, "mongo tree: expanding a document shows its 7 fields (\(c.outline.numberOfRows - 50))")
        let note = (0..<c.outline.numberOfRows).compactMap { c.node(atRow: $0) }.first { $0.path == ["note"] }
        check(note.map { !$0.summary.contains("\n") && $0.summary.hasSuffix("…") } ?? false,
              "mongo tree: a long multi-line string is one line, cut with an ellipsis")
        // Every container of the first document, all the way down.
        var expanded = 0
        var r = 0
        while r < c.outline.numberOfRows {
            if let item = c.outline.item(atRow: r), c.outline.isExpandable(item), !c.outline.isItemExpanded(item), c.node(atRow: r)?.docIndex == 0 {
                c.outline.expandItem(item); expanded += 1
            }
            r += 1
        }
        let all = (0..<c.outline.numberOfRows).compactMap { c.node(atRow: $0) }
        check(expanded >= 10 && all.contains { $0.path == ["payload", "lines", "0", "attrs", "size"] && $0.summary == "null" }
              && all.contains { $0.path == ["payload", "meta", "tags"] && $0.typeLabel.contains("0") },
              "mongo tree: nested objects, arrays of objects, nulls and empty arrays open to their leaves")
        check(Set(all.map(\.id)).count == all.count, "mongo tree: every row id is unique")

        let rowsBefore = c.outline.numberOfRows
        c.show(docs, version: 2)
        check(c.outline.numberOfRows == rowsBefore, "mongo tree: the same documents again (a reload) keep what is expanded")
        c.show(Array(docs.dropFirst()), version: 3)
        check(c.outline.numberOfRows == 49, "mongo tree: a new result without the expanded document closes it (\(c.outline.numberOfRows))")

        // Expand All / Collapse All (the bar's buttons and the context menu).
        let e = DocumentOutlineController()
        let fold = FoldState()
        e.foldState = fold
        e.show(Array(docs.prefix(5)), version: 1)
        let foldClosed = !fold.on
        e.expandAll()
        let foldOpen = fold.on
        let opened = e.outline.numberOfRows
        let allOpen = (0..<opened).allSatisfy { r in e.outline.item(atRow: r).map { !e.outline.isExpandable($0) || e.outline.isItemExpanded($0) } ?? false }
        e.collapseAll()
        check(opened > 5 * 7 && allOpen && e.outline.numberOfRows == 5,
              "mongo tree: Expand All opens every object and array of every document (\(opened) rows), Collapse All leaves the 5 documents (\(e.outline.numberOfRows))")
        let foldBack = !fold.on
        e.outline.expandItem(e.outline.item(atRow: 1))
        check(foldClosed && foldOpen && foldBack && fold.on,
              "mongo tree: the bar's one fold button offers Expand All while no document is open and Collapse All once one is (\(foldClosed) \(foldOpen) \(foldBack) \(fold.on))")
        e.expandAll(); e.collapseAll(); e.expandAll()
        check(e.outline.numberOfRows == opened, "mongo tree: Expand All after Collapse All reaches the same rows")

        var twice = BSONDocument([("_id", .int32(1)), ("a", .int32(1))])
        twice.elements.append((key: "a", value: .int32(2)))
        let d = DocumentOutlineController()
        d.show([twice, twice], version: 1)
        d.outline.expandItem(d.outline.item(atRow: 0)); d.outline.expandItem(d.outline.item(atRow: 4))
        let ids = (0..<d.outline.numberOfRows).compactMap { d.node(atRow: $0)?.id }
        check(d.outline.numberOfRows == 8 && Set(ids).count == ids.count,
              "mongo tree: a key repeated in a document and an _id repeated in the result still give unique rows")
    }

    /// The SwiftUI view in a window, the way a tab shows it: rows appear without any build in the background.
    private static func hosted(_ check: (Bool, String) -> Void) {
        let docs = shapedDocs(50)
        let (rows, text) = rowsShown { DocumentTree(docs: docs, version: 1) }
        check(rows == 50 && !text.isEmpty, "mongo tree: in a window, the tree view shows the 50 documents (\(rows) rows)")
    }

    /// Hosts `content` in an off-screen window for a moment; the rows of the first document outline in it and the
    /// value text of its first row.
    static func rowsShown<V: View>(_ content: () -> V) -> (rows: Int, firstValue: String) {
        let w = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 1100, height: 700), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: content().environment(\.locale, Localization.locale))
        w.orderBack(nil)
        defer { w.orderOut(nil); w.contentView = nil }
        var outline: DocumentOutlineView?
        let end = Date().addingTimeInterval(5)
        while Date() < end {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
            outline = find(in: w.contentView)
            if let o = outline, o.numberOfRows > 0 { break }
        }
        guard let o = outline else { return (-1, "") }
        let value = o.numberOfRows > 0 ? ((o.view(atColumn: 1, row: 0, makeIfNecessary: true) as? NSTableCellView)?.textField?.stringValue ?? "") : ""
        return (o.numberOfRows, value)
    }

    private static func find(in v: NSView?) -> DocumentOutlineView? {
        guard let v else { return nil }
        if let o = v as? DocumentOutlineView { return o }
        for s in v.subviews { if let o = find(in: s) { return o } }
        return nil
    }

    /// A collection tab as it opens (tree view, first page, the count): nil when it shows the documents, otherwise why
    /// not. Fills `coll` with `count` shaped documents first (in batches); the caller drops the database.
    static func collectionTab(_ s: DBSession, _ d: MongoDriver, db: String, coll: String, count: Int) async -> String? {
        do {
            try await s.perform {
                var at = 0
                while at < count {
                    let n = min(500, count - at)
                    _ = try d.insert(db: db, coll: coll, docs: shapedDocs(n, from: at))
                    at += n
                }
            }
        } catch { return "insert: \(error.localizedDescription)" }
        // These checks are about the tree: the tab opens on it whatever the default view is.
        let original = MongoPrefs.value
        MongoPrefs.value.defaultView = "Tree"
        defer { MongoPrefs.value = original }
        let m = MongoCollectionModel(session: s, driver: d, db: db, collection: coll)
        let end = Date().addingTimeInterval(60)
        while (m.running || m.counting || m.version == 0) && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
        guard m.version > 0, !m.running else { return "the first page did not arrive (\(m.error ?? "no error"))" }
        guard m.viewMode == .tree else { return "the tab did not open on the tree" }
        // The Settings default applies to tabs opened after it changes; a tab's own choice stays its own.
        let saved = MongoPrefs.value
        MongoPrefs.value.defaultView = "JSON"
        let m2 = MongoCollectionModel(session: s, driver: d, db: db, collection: coll)
        let opensOnJSON = m2.viewMode == .json
        m2.viewMode = .table
        let kept = MongoPrefs.value.defaultView == "JSON" && m.viewMode == .tree
        MongoPrefs.value = saved
        guard await wait(30, { m2.version > 0 && !m2.running && !m2.counting }) else { return "the second tab's page did not arrive" }
        guard opensOnJSON else { return "a tab opened with the JSON default did not open on JSON" }
        guard kept else { return "a tab's own view choice changed the default or another tab" }
        guard m.docs.count == min(50, count) else { return "\(m.docs.count) documents on the first page" }
        guard m.total == count else { return "the count is \(m.total.map(String.init) ?? "missing")" }
        let (rows, text) = rowsShown { MongoCollectionView(model: m) }
        guard rows == m.docs.count, !text.isEmpty else { return "the tab's tree shows \(rows) rows for \(m.docs.count) documents" }
        if let p = await editorCloses(m) { return p }
        return await SelfTestMongoDrill.live(m)
    }

    /// The running and empty states. A server-side function that sleeps makes the server spend a known time per
    /// document: 5 ms makes the page of 50 take about 0.25 s and the count of every document about 6 s. (`$function`
    /// inside `$expr`, not `$where`: the count runs as an aggregation, where `$where` is refused.)
    static func loadingStates(_ s: DBSession, _ d: MongoDriver, db: String, coll: String, count: Int) async -> String? {
        let m = MongoCollectionModel(session: s, driver: d, db: db, collection: coll)
        guard await wait(60, { m.version > 0 && !m.running && !m.counting }) else { return "the first page did not arrive" }
        // The checks before this one may have removed documents: the plain count of now is what the filter must match.
        guard let all = m.total, all > 100 else { return "no count for the whole collection" }
        // Slow count: the page shows while the count is still on its way.
        m.filterText = Self.sleepy(5)
        let started = Date()
        m.find(resetPage: true)
        guard m.running, m.runStarted != nil else { return "a find is not shown as running" }
        guard await wait(20, { !m.running }) else { return "the slow page did not arrive" }
        let pageAt = Date().timeIntervalSince(started)
        guard m.error == nil, m.docs.count == 50 else { return "slow filter: \(m.docs.count) documents, \(m.error ?? "no error")" }
        guard m.counting, m.total == nil else { return "the count had already arrived when the page showed (page after \(Int(pageAt * 1000)) ms)" }
        guard await wait(60, { !m.counting }) else { return "the count never arrived" }
        let countAt = Date().timeIntervalSince(started)
        guard m.total == all else { return "the count is \(m.total.map(String.init) ?? "missing"), expected \(all)" }
        guard countAt - pageAt > 1 else { return "the page (\(Int(pageAt * 1000)) ms) did not come well before the count (\(Int(countAt * 1000)) ms)" }
        print("     page after \(Int(pageAt * 1000)) ms, count after \(Int(countAt * 1000)) ms")
        // Cancel: stops waiting at once; the answer that comes later is dropped.
        m.filterText = Self.sleepy(40)
        let before = m.version
        m.find(resetPage: true)
        try? await Task.sleep(nanoseconds: 300_000_000)
        guard m.running else { return "the long find was not running" }
        m.cancelRun()
        guard !m.running, !m.counting, m.notice != nil else { return "Cancel did not stop waiting" }
        try? await Task.sleep(nanoseconds: 3_000_000_000)   // 50 × 40 ms: the server has answered by now
        guard m.version == before, !m.running else { return "the cancelled find's answer was shown" }
        m.notice = nil
        // No match: an empty result without an error.
        m.filterText = #"{ "niu_no_such_field": 1 }"#
        m.find(resetPage: true)
        guard await wait(30, { !m.running && !m.counting }) else { return "the empty find did not finish" }
        guard m.docs.isEmpty, m.error == nil, m.hasFilter, m.total == 0 else {
            return "no match: \(m.docs.count) documents, total \(m.total.map(String.init) ?? "nil"), error \(m.error ?? "none")"
        }
        // Show All: the filter goes and every document is back.
        guard m.canShowAll else { return "Show All is off with a filter applied" }
        m.showAll()
        guard await wait(60, { !m.running && !m.counting }), m.filterText == "{}", !m.hasFilter, !m.canShowAll, m.total == all, m.docs.count == 50 else {
            return "Show All: \(m.docs.count) documents, total \(m.total.map(String.init) ?? "nil"), filter \(m.filterText)"
        }
        // A broken filter: an error, not an empty result.
        m.notice = nil
        m.filterText = #"{ "$where": "this.(" }"#
        m.find(resetPage: true)
        guard await wait(30, { !m.running && !m.counting }) else { return "the failing find did not finish" }
        guard m.error != nil else { return "a failing find shows no error" }
        return nil
    }

    private static func sleepy(_ ms: Int) -> String {
        #"{ "$expr": { "$function": { "body": "function() { sleep("# + String(ms) + #"); return true }", "args": [], "lang": "js" } } }"#
    }

    /// Double-click in the table on each kind of cell (and the tree's and JSON view's Edit Document): the editor opens
    /// as a sheet no taller than the window, and Escape closes it. nil when all do.
    /// Waits by sleeping (not by running the run loop): the checks run in a main-actor task, and the table is built by
    /// another one that must get its turn.
    static func editorCloses(_ m: MongoCollectionModel) async -> String? {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 520), styleMask: [.titled, .closable, .resizable],
                         backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: MongoCollectionView(model: m).environment(\.locale, Localization.locale))
        w.setFrameOrigin(NSPoint(x: 40, y: 40))
        w.alphaValue = 0.01
        w.orderFront(nil)
        defer { m.editing = nil; w.orderOut(nil); w.contentView = nil }
        m.viewMode = .table
        guard await wait(10, { !m.table.paths.isEmpty }) else { return "the table view was not built" }
        let columns: [(String, [String])] = [("a string", ["code"]), ("a long multi-line string", ["note"]), ("a date", ["createdAt"]),
                                             ("a nested document", ["payload"]), ("the _id", ["_id"])]
        for (what, path) in columns {
            guard let c = m.table.paths.firstIndex(of: path) else { return "no \(path.joined(separator: ".")) column" }
            // A nested document opens as a table of its own on double-click; its editor is Edit Value… in the menu.
            let open: () -> Void = path == ["payload"] ? { m.editField(0, path: path) } : { m.editCell(row: 0, column: c) }
            if let p = await openAndClose(w, way: "Escape", open: open, isOpen: { m.editing != nil }) {
                return "table, \(what): \(p)"
            }
        }
        // Double-click on the nested document drills into it; Escape (the grid, not a text field, has the focus) goes back.
        if let c = m.table.paths.firstIndex(of: ["payload"]) {
            m.editCell(row: 0, column: c)
            guard m.drilled, m.drillCrumbs.last == "payload" else { return "table: double-click on a nested document did not open it" }
            _ = await wait(0.5, { false })
            w.makeKey()
            if let t = m.tableGrid.coordinator?.table { w.makeFirstResponder(t) }
            if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: w.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                        isARepeat: false, keyCode: 53) { NSApp.sendEvent(e) }
            guard await wait(3, { !m.drilled }) else { m.goToLevel(0); return "table: Escape did not go back from a drilled level" }
        }
        for mode in [DocViewMode.tree, .json] {
            m.viewMode = mode
            if let p = await openAndClose(w, way: "Escape", open: { m.editDocument(0) }, isOpen: { m.editing != nil }) {
                return "\(mode.rawValue), Edit Document: \(p)"
            }
        }
        return nil
    }

    private static func wait(_ seconds: Double, _ done: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
        return done()
    }

    private static func openAndClose(_ w: NSWindow, way: String, open: () -> Void, isOpen: @escaping () -> Bool) async -> String? {
        open()
        guard await wait(5, { w.attachedSheet != nil }), let sheet = w.attachedSheet else { return "no sheet appeared" }
        _ = await wait(0.3, { false })
        if sheet.frame.height > w.frame.height + 1 { return "the sheet (\(Int(sheet.frame.height)) pt) is taller than its window (\(Int(w.frame.height)) pt)" }
        // Escape presses Cancel (its shortcut is the cancel action); `.onExitCommand` takes it when the editor has the
        // focus. SwiftUI's buttons are not NSButtons and its accessibility tree is not built for a process that no
        // assistive app reads, so the close button is not pressed here.
        sheet.makeKey()
        if let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                    windowNumber: sheet.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}",
                                    isARepeat: false, keyCode: 53) { NSApp.sendEvent(e) }
        guard await wait(5, { !isOpen() && w.attachedSheet == nil }) else { return "\(way) did not close the editor" }
        return nil
    }

}
