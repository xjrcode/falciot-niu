import AppKit
import SwiftUI

/// Drill-down in the MongoDB Table view: the tables built for nested values, the paths edits write to, the breadcrumb,
/// local sort and filter (offline); and, on a live collection (SelfTestMongoTree), opening levels, editing a scalar
/// inside an array of documents, seeing the edit on the server and on the way back up.
@MainActor
enum SelfTestMongoDrill {
    static func run(_ check: (Bool, String) -> Void) {
        let line1 = BSONDocument([("sku", .string("A1")), ("qty", .int32(1)), ("attrs", .document(BSONDocument([("colour", .string("red"))])))])
        let line2 = BSONDocument([("sku", .string("B")), ("price", .double(2.5))])
        let lines = BSON.array([.document(line1), .document(line2), .document(BSONDocument([("qty", .int32(10)), ("note", .string("x"))]))])
        let t = MongoDrill.build(lines)
        check(t.shape == .documents && t.columns == ["#", "sku", "qty", "attrs", "price", "note"] && t.rows.count == 3
              && t.rows[1] == ["1", "B", "", "", "2.5", ""] && t.kinds[1][2] == .missing,
              "mongo drill: an array of documents is a row per element, columns the union of their keys in order (\(t.columns))")
        check(t.paths[2][2] == [.index(2), .key("qty")] && t.paths[0][0] == nil && t.values[0][3] == line1["attrs"],
              "mongo drill: each cell knows its path inside the array (element index, then key)")
        let mixed = MongoDrill.build(.array([.document(BSONDocument([("a", .int32(1))])), .string("loose")]))
        check(mixed.columns == ["#", "a", L("(value)")] && mixed.rows[1] == ["1", "", "loose"] && mixed.paths[1][2] == [.index(1)],
              "mongo drill: an element that is not a document shows in a (value) column")
        let scalars = MongoDrill.build(.array([.string("red"), .int32(4), .null]))
        check(scalars.shape == .values && scalars.columns == ["#", "value"] && scalars.rows.map { $0[1] } == ["red", "4", "null"]
              && scalars.paths[1][1] == [.index(1)],
              "mongo drill: an array of scalars is index/value rows")
        let doc = MongoDrill.build(.document(line1))
        check(doc.shape == .fields && doc.columns == ["key", "value", "type"] && doc.rows.map { $0[0] } == ["sku", "qty", "attrs"]
              && doc.rows[2][2] == String(format: L("Object (%d)"), 1) && doc.paths[1][1] == [.key("qty")],
              "mongo drill: a single document is key/value rows with each value's type")

        let path: [MongoStep] = [.key("payload"), .key("lines"), .index(1), .key("qty")]
        check(MongoDrill.dotted(path) == "payload.lines.1.qty" && MongoDrill.dotted(MongoDrill.steps(["a", "b"])) == "a.b",
              "mongo drill: an edit writes $set to the full dotted path, arrays by index (payload.lines.1.qty)")
        let root = BSONDocument([("_id", .int32(7)), ("payload", .document(BSONDocument([("lines", lines)])))])
        check(MongoDrill.value(in: root, [.key("payload"), .key("lines"), .index(0), .key("attrs"), .key("colour")]) == .string("red")
              && MongoDrill.value(in: root, [.key("payload"), .key("lines"), .index(9)]) == nil
              && MongoDrill.value(in: root, [.key("payload"), .index(0)]) == nil,
              "mongo drill: values are found at any depth; a missing index or a step through the wrong kind finds nothing")
        check(MongoDrill.crumbs(collection: "orders", id: .int32(7), path: [.key("payload"), .key("lines"), .index(3), .key("attrs")])
                == ["orders", "_id=7", "payload", "lines", "[3]", "attrs"],
              "mongo drill: the breadcrumb is collection › _id › field › [index] › subfield")
        check(MongoDrill.shortID(.objectId(ObjectId(hex: "65a1b2c3d4e5f60718293a01")!)) == "…18293a01"
              && MongoDrill.shortID(.string("order-0001")) == "order-0001" && MongoDrill.shortID(.string(String(repeating: "x", count: 30))).count == 20,
              "mongo drill: the _id crumb is short (an ObjectId's last 8 hex digits)")
        check(MongoDrill.canDrill(lines) && MongoDrill.canDrill(.document(line1)) && !MongoDrill.canDrill(.array([]))
              && !MongoDrill.canDrill(.document(BSONDocument())) && !MongoDrill.canDrill(.string("x")) && !MongoDrill.canDrill(nil),
              "mongo drill: only a non-empty document or array opens")
        let sorted = MongoDrill.order(t, filter: "", sort: (2, false))
        let filtered = MongoDrill.order(t, filter: "b", sort: nil)
        let numbers = MongoDrill.order(MongoDrill.build(.array([.int32(10), .int32(9), .int32(100)])), filter: "", sort: (1, true))
        check(sorted == [2, 0, 1] && filtered == [1] && numbers == [1, 0, 2],
              "mongo drill: a level sorts (numbers as numbers) and filters its own rows locally")
        hostedBack(check)
    }

    /// Going back restores the scroll position and selection the level was left with.
    private static func hostedBack(_ check: (Bool, String) -> Void) {
        let w = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 700, height: 300), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let actions = GridActions()
        var data = GridData(columns: [ColumnInfo(name: "n", typeName: "")], rows: (0..<500).map { [String($0)] }, version: 1)
        let host = NSHostingView(rootView: DataGrid(data: data, actions: actions))
        w.contentView = host
        w.orderBack(nil)
        defer { w.orderOut(nil); w.contentView = nil }
        func settle() { for _ in 0..<10 { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) } }
        settle()
        guard let table = actions.coordinator?.table, let clip = table.enclosingScrollView?.contentView else {
            check(false, "mongo drill: hosted grid"); return
        }
        table.selectRowIndexes([300], byExtendingSelection: false)
        clip.scroll(to: NSPoint(x: 0, y: 4000)); table.enclosingScrollView?.reflectScrolledClipView(clip)
        let left = actions.viewState
        data = GridData(columns: [ColumnInfo(name: "x", typeName: "")], rows: [["a"]], version: 2)
        host.rootView = DataGrid(data: data, actions: actions)
        settle()
        data = GridData(columns: [ColumnInfo(name: "n", typeName: "")], rows: (0..<500).map { [String($0)] }, version: 3)
        data.restore = left
        host.rootView = DataGrid(data: data, actions: actions)
        settle()
        let back = actions.viewState
        check(left?.selection == [300] && left.map { $0.top > 3000 } == true && back?.selection == [300] && abs((back?.top ?? 0) - (left?.top ?? -1)) < 1,
              "mongo drill: going back up restores the level's scroll position and selection (top \(Int(left?.top ?? -1)) → \(Int(back?.top ?? -1)))")
    }

    /// On the tab of SelfTestMongoTree (documents of `shapedDocs`): payload › lines › [1] › qty edited through the
    /// drilled table. nil when everything holds.
    static func live(_ m: MongoCollectionModel) async -> String? {
        func wait(_ seconds: Double, _ done: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !done() && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
            return done()
        }
        m.viewMode = .table
        guard await wait(10, { !m.table.paths.isEmpty }), let pc = m.table.paths.firstIndex(of: ["payload"]) else { return "drill: no payload column" }
        guard let id = m.docs.first?["_id"] else { return "drill: no _id" }
        m.editCell(row: 0, column: pc)
        guard m.drilled, m.drillTable.shape == .fields, let linesRow = m.drillGrid.rows.firstIndex(where: { $0.first == "lines" }) else {
            return "drill: double-click on payload did not show its fields"
        }
        m.drillCell(row: linesRow, column: 1)
        guard m.drillCrumbs == [m.collection, "_id=" + MongoDrill.shortID(id), "payload", "lines"], m.drillTable.shape == .documents,
              m.drillGrid.columns.map(\.name) == ["#", "sku", "qty", "price", "attrs"], m.drillGrid.rows.count == 2
        else { return "drill: payload › lines is not a table of its lines (\(m.drillCrumbs), \(m.drillGrid.columns.map(\.name)))" }
        // Sorted and filtered locally: the server is not asked (the page stays as it is).
        let v = m.version
        m.sortDrilled(column: 1, ascending: false)
        let sortedFirst = m.drillGrid.rows.first?[1]
        m.drillFilter = "B"
        let filtered = m.drillGrid.rows.count
        m.drillFilter = ""
        m.sortDrilled(column: 0, ascending: true)
        guard sortedFirst == "B", filtered == 1, m.version == v, !m.running else { return "drill: local sort/filter (\(sortedFirst ?? "nil"), \(filtered))" }
        // attrs of line 0 opens deeper; ⌘[ (drillBack) comes back to lines.
        m.drillCell(row: 0, column: 4)
        guard m.drillCrumbs.suffix(3) == ["lines", "[0]", "attrs"], m.drillTable.shape == .fields else { return "drill: lines › [0] › attrs (\(m.drillCrumbs))" }
        m.drillBack()
        guard m.drillCrumbs.last == "lines" else { return "drill: back from attrs" }
        // qty of line 1 (an int64 2): edited on payload.lines.1.qty, staged (nothing is written before Save Changes).
        m.drillCell(row: 1, column: 2)
        guard let e = m.editing, case .setField(let eid, let p) = e.mode, eid == id, p.dotted == "payload.lines.1.qty" else {
            return "drill: editing qty of [1] does not $set payload.lines.1.qty (\(m.editing?.title ?? "no editor"))"
        }
        func serverDoc() async -> BSONDocument? {
            let r = try? await m.session.perform { try m.driver.find(db: m.db, coll: m.collection, filter: BSONDocument([("_id", id)]),
                                                                    projection: nil, sort: nil, skip: 0, limit: 1) }
            return r?.first
        }
        guard let before = await serverDoc() else { return "drill: the document is not on the server" }
        if let problem = m.save(MongoCollectionModel.DocEdit(title: e.title, text: "7", mode: e.mode)) { return "drill: stage: \(problem)" }
        m.editing = nil
        let qty: [MongoStep] = [.key("payload"), .key("lines"), .index(1), .key("qty")]
        guard m.hasChanges, m.version > v, !m.running else { return "drill: the edit was not staged" }
        guard await serverDoc() == before else { return "drill: the staged edit reached the server before Save Changes" }
        guard m.drilled, m.drillCrumbs.last == "lines", m.drillGrid.rows[1][2] == "7", m.drillGrid.edited[1] == [2] else {
            return "drill: the staged value is not shown and marked in its level (\(m.drillGrid.rows.count > 1 ? m.drillGrid.rows[1][2] ?? "nil" : "no row"), \(m.drillGrid.edited))"
        }
        let lines = m.reviewLines
        guard lines.count == 1, lines[0].dotted == "payload.lines.1.qty", lines[0].before == "Long('2')", lines[0].after == "7",
              lines[0].shortID == MongoDrill.shortID(id) else {
            return "drill: the review line is \(lines.map { "\($0.dotted) \($0.before ?? "nil") → \($0.after ?? "nil")" })"
        }
        let changes = m.pendingChanges
        guard changes.count == 1, let w = changes[0].mongo?.update,
              w == BSONDocument([("$set", .document(BSONDocument([("payload.lines.1.qty", .int32(7))])))]) else {
            return "drill: the pending write is not one $set of payload.lines.1.qty (\(changes.first?.statement ?? "none"))"
        }
        let v2 = m.version
        if let f = await m.saveOwn() { return "drill: save: \(f)" }
        guard await wait(10, { m.version > v2 && !m.running && !m.hasChanges }) else { return "drill: the page was not read again after the save" }
        // Exactly the touched field changed on the server: the document read before, with that one value set.
        guard let after = await serverDoc(), case .document(let expected)? = MongoStaging.setting(.document(before), qty[...], to: .int32(7)),
              after == expected else {
            return "drill: the server has \((await serverDoc()).map { MongoJSON.format($0, pretty: false) } ?? "nothing")"
        }
        guard m.drilled, m.drillCrumbs.last == "lines", m.drillGrid.rows[1][2] == "7", m.drillGrid.edited.isEmpty else {
            return "drill: after the save the level shows \(m.drillGrid.rows.count > 1 ? m.drillGrid.rows[1][2] ?? "nil" : "no row") (\(m.drillCrumbs))"
        }
        // Back up: payload's fields show the new value inside lines; the crumb of the collection returns to the documents.
        m.drillBack()
        guard m.drillCrumbs.last == "payload", let lr = m.drillGrid.rows.first(where: { $0.first == "lines" }), lr[1]?.contains("7") == true else {
            return "drill: payload's lines do not show the edit on the way back"
        }
        m.goToCrumb(1)
        guard m.drillCrumbs.count == 2, m.drillTable.shape == .fields, m.drillGrid.rows.contains(where: { $0.first == "payload" }) else {
            return "drill: the _id crumb does not show the document's fields"
        }
        m.goToCrumb(0)
        guard !m.drilled, m.shownGrid.rows.count == m.docs.count else { return "drill: the collection crumb does not return to the documents" }
        // Leaving the page returns to the top.
        m.editCell(row: 0, column: pc)
        m.skip += m.limit; m.find()
        guard await wait(10, { !m.running }), !m.drilled else { return "drill: another page kept the drilled level" }
        m.skip = 0; m.find()
        _ = await wait(10, { !m.running })
        return await saving(m)
    }

    /// Staged edits saved one document at a time, with no transaction across documents: document A gets a `$set` and
    /// an `$unset`, B a `$set` (and is deleted on the server behind the app's back before the save), C a staged
    /// deletion. The save writes A, fails on B naming it, and leaves B and C pending; with B discarded, a second save
    /// deletes C. nil when everything holds.
    static func saving(_ m: MongoCollectionModel) async -> String? {
        func wait(_ seconds: Double, _ done: () -> Bool) async -> Bool {
            let end = Date().addingTimeInterval(seconds)
            while !done() && Date() < end { try? await Task.sleep(nanoseconds: 20_000_000) }
            return done()
        }
        func serverDoc(_ id: BSON) async -> BSONDocument? {
            let r = try? await m.session.perform { try m.driver.find(db: m.db, coll: m.collection, filter: BSONDocument([("_id", id)]),
                                                                    projection: nil, sort: nil, skip: 0, limit: 1) }
            return r?.first
        }
        m.viewMode = .tree
        guard await wait(10, { !m.running }), m.docs.count >= 3, !m.hasChanges else { return "save: no page of three documents to stage on" }
        let a = m.docs[0], b = m.docs[1], c = m.docs[2]
        guard let ida = a["_id"], let idb = b["_id"], let idc = c["_id"],
              let gone = a.keys.last(where: { $0 != "_id" }) else { return "save: documents without _id" }
        guard let serverA = await serverDoc(ida) else { return "save: A is not on the server" }
        m.stageField(0, [.key("niu_flag")], .string("a"))
        m.stageField(0, [.key(gone)], nil)
        m.stageField(1, [.key("niu_flag")], .string("b"))
        m.setDeleted(2, true)
        guard m.staging.count == 3, m.reviewLines.count == 4 else {
            return "save: staged \(m.staging.count) documents, \(m.reviewLines.count) review lines (3 and 4 expected)"
        }
        guard let wa = m.pendingChanges.first(where: { $0.mongo?.id == ida })?.mongo?.update,
              wa == BSONDocument([("$set", .document(BSONDocument([("niu_flag", .string("a"))]))),
                                  ("$unset", .document(BSONDocument([(gone, .string(""))])))]) else {
            return "save: A's write is not one $set and one $unset (\(m.pendingChanges.first?.statement ?? "none"))"
        }
        guard await serverDoc(ida) == serverA, await serverDoc(idc) != nil else { return "save: something was written before Save Changes" }
        // B disappears behind the app's back.
        let deleted = try? await m.session.perform { try m.driver.delete(db: m.db, coll: m.collection, filter: BSONDocument([("_id", idb)]), multi: false) }
        guard deleted == 1 else { return "save: could not delete B on the server" }
        let failure = await m.saveOwn()
        let labelB = m.pendingChanges.first { $0.mongo?.id == idb }?.label ?? "?"
        guard let f = failure, f.hasPrefix(String(format: L("Document %d of %d failed (%@): %@"), 2, 3, labelB, "")),
              labelB.contains(MongoDrill.shortID(idb)) else {
            return "save: the failure does not name document 2 of 3 and B's _id (\(failure ?? "no failure"); B is \(labelB))"
        }
        // A saved (exactly its two fields), B and C still pending, C still on the server.
        guard let nowA = await serverDoc(ida) else { return "save: A is gone" }
        var expectedA = serverA
        expectedA["niu_flag"] = .string("a")
        expectedA[gone] = nil
        guard nowA == expectedA else { return "save: A on the server is \(MongoJSON.format(nowA, pretty: false))" }
        let keys = Set(m.pendingChanges.compactMap { $0.mongo.map { MongoStaging.key($0.id) } })
        guard keys == [MongoStaging.key(idb), MongoStaging.key(idc)], !m.staging.has(ida) else {
            return "save: pending after the failure: \(keys.sorted())"
        }
        guard await serverDoc(idc) != nil else { return "save: C was deleted although B, before it, failed" }
        // B discarded, the rest saved: C deleted (a staged deletion is one deleteOne).
        m.discardDocument(MongoStaging.key(idb))
        if let f2 = await m.saveOwn() { return "save: the second save failed: \(f2)" }
        guard await wait(10, { !m.running && !m.hasChanges }) else { return "save: something is still pending after the second save" }
        guard await serverDoc(idc) == nil else { return "save: the staged deletion of C did not delete it" }
        return nil
    }
}
