import AppKit
import SwiftUI

/// The Row panel's link marks (`FieldLinkMarks`), the grid's own, on an invented SQLite database: a field whose value
/// points at a row has the grey arrow, a field other tables point at has the teal "referenced by" mark, others none,
/// a NULL none (as the grid); the same marks at the same place whether the field is drawn (`FieldSummary`) or live
/// (`FieldEditor`); a click on a mark with one place to go follows it, as the grid's mark does.
enum SelfTestRowPanelLinks {
    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        let path = root.appendingPathComponent("row-panel-links.sqlite").path
        try? FileManager.default.removeItem(atPath: path)
        guard SelfTestBackup.sqliteExec(path, """
            CREATE TABLE customers (id INTEGER PRIMARY KEY, name TEXT);
            CREATE TABLE orders (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers(id), total REAL);
            CREATE TABLE shipments (id INTEGER PRIMARY KEY, order_id INTEGER REFERENCES orders(id));
            CREATE TABLE invoices (id INTEGER PRIMARY KEY, customer_id INTEGER REFERENCES customers(id));
            INSERT INTO customers VALUES (1, 'Anna'), (2, 'Bru');
            INSERT INTO orders VALUES (10, 2, 5.0), (11, NULL, 7.5);
            INSERT INTO shipments VALUES (100, 10);
            """) == nil else { check(false, "row panel links: the invented tables made"); return }
        defer { try? FileManager.default.removeItem(atPath: path) }
        var c = ConnectionConfig()
        c.name = "selftest row panel links"; c.kind = .sqlite; c.filePath = path
        let s = DBSession(config: c)
        defer { s.close() }
        let connected: Bool? = SelfTestBackup.wait(30) { (try? await s.connect()) != nil }
        guard connected == true, let d = s.sql else { check(false, "row panel links: connected"); return }
        @MainActor func open(_ name: String) -> TableTabModel? {
            let m = TableTabModel(session: s, driver: d, table: TableRef(schema: nil, name: name))
            m.database = "main"
            return spin(30, until: { !m.loading && !m.grid.rows.isEmpty && !m.foreignKeys.isEmpty }) ? m : nil
        }
        guard let m = open("orders"), let idCol = m.columnIndex("id"), let custCol = m.columnIndex("customer_id") else {
            check(false, "row panel links: the orders tab loads with its keys"); return
        }
        var followed: LinkFilter?
        m.follow = { followed = $0 }
        check(m.grid.inLinks == [idCol] && m.grid.outLinks == [custCol], "row panel links: the grid marks id (referenced by) and customer_id (a key)")

        m.selection = IndexSet(integer: 0)
        m.showDetail = true
        let host = NSHostingView(rootView: RowDetail(model: m).frame(width: 300, height: 500))
        let w = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 300, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = host
        w.makeKeyAndOrderFront(nil)
        defer { w.contentView = nil; w.close() }
        func settle(_ t: Double = 0.5) { _ = spin(t, until: { false }); host.layoutSubtreeIfNeeded(); host.displayIfNeeded() }
        func anchors() -> [FieldLinkMarkAnchorView] {
            func walk(_ v: NSView) -> [FieldLinkMarkAnchorView] {
                ((v as? FieldLinkMarkAnchorView).map { $0.isHiddenOrHasHiddenAncestor ? [] : [$0] } ?? []) + v.subviews.flatMap(walk)
            }
            return walk(host).sorted { $0.convert($0.bounds, to: nil).midY > $1.convert($1.bounds, to: nil).midY }
        }
        func frames() -> [NSRect] { anchors().map { $0.convert($0.bounds, to: nil) } }
        func click(_ a: FieldLinkMarkAnchorView) {
            let f = a.convert(a.bounds, to: nil), p = NSPoint(x: f.midX, y: f.midY)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                              windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                              pressure: type == .leftMouseDown ? 1 : 0) { w.sendEvent(e) }
            }
        }
        settle(0.8)
        let summary = anchors().map(\.mark), summaryFrames = frames()
        check(summary == [.incoming, .out],
              "row panel links: drawn fields show the grid's marks: id referenced by (teal), customer_id the key's arrow, total none (\(summary))")

        // The fields live (their editors): the same marks, at the same place.
        guard let live = RowPanelLive.lastMade else { check(false, "row panel links: the panel's fields"); return }
        live.activate(idCol, .look)
        live.activate(custCol, .look)
        settle()
        check(anchors().map(\.mark) == summary && frames() == summaryFrames,
              "row panel links: the live fields (editors) show the same marks at the same place (\(summaryFrames) → \(frames()))")

        // A click on a mark with one place to go follows it, as in the grid.
        if let out = anchors().first(where: { $0.mark == .out }) { click(out) }
        settle(0.3)
        check(followed?.table.name == "customers" && followed?.conditions == [LinkFilter.Condition(column: "id", value: "2")],
              "row panel links: a click on the key's arrow goes to the referenced row (\(followed.map { "\($0.table.name) \($0.conditions)" } ?? "-"))")
        followed = nil
        if let inc = anchors().first(where: { $0.mark == .incoming }) { click(inc) }
        settle(0.3)
        check(followed?.table.name == "shipments" && followed?.conditions == [LinkFilter.Condition(column: "order_id", value: "10")],
              "row panel links: a click on the referenced-by mark shows the rows that reference this one (\(followed.map { "\($0.table.name) \($0.conditions)" } ?? "-"))")

        // A NULL key: no arrow, as the grid draws none.
        m.selection = IndexSet(integer: 1)
        settle()
        check(anchors().map(\.mark) == [.incoming], "row panel links: a NULL key has no arrow (as in the grid); the referenced-by mark stays")

        // Several places: the grid's menu, under "Referenced by".
        if let cu = open("customers"), let cid = cu.columnIndex("id") {
            let items = cu.linkItems(row: 0, col: cid, direction: .incoming)
            check(FieldLinkMarks.shown(outgoing: [], incoming: items) == [.incoming] && items.first?.isHeader == true && FieldLinkMarks.real(items).count == 2,
                  "row panel links: a value two keys point at gets one mark with the grid's menu (Referenced by, two places)")
        } else { check(false, "row panel links: the customers tab loads") }
        check(FieldLinkMarks.shown(outgoing: [], incoming: []).isEmpty, "row panel links: no key either way, no mark")
        m.showDetail = false
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }
}
