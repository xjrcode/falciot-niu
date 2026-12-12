import AppKit
import SwiftUI

/// Per-tab view memory (`GridMemory`, the Row panel's width and scroll position): a table tab hosted in a window and
/// made again the way the window makes it again (another tab, another mode, a new code font), with no server but a
/// SQLite file. Part of `--selftest`.
enum SelfTestTabMemory {
    @MainActor @Observable final class Host {
        var on = true
        var gen = 0
    }

    /// The tab, or another one in its place (`on` false); `gen` makes it again, as the window's `.id` does.
    struct HostView: View {
        @Bindable var host: Host
        let model: TableTabModel
        var body: some View {
            if host.on { TableTabView(model: model).id(host.gen) } else { Text(verbatim: "another tab") }
        }
    }

    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        let path = root.appendingPathComponent("tab-memory.sqlite").path
        try? FileManager.default.removeItem(atPath: path)
        let cols = (1...30).map { "c\($0) TEXT" }.joined(separator: ", ")
        var sql = "CREATE TABLE t (id INTEGER PRIMARY KEY, \(cols));"
        for r in 1...300 { sql += "INSERT INTO t VALUES (\(r), \((1...30).map { "'value \(r)-\($0) invented'" }.joined(separator: ",")));" }
        guard SelfTestBackup.sqliteExec(path, sql) == nil else { check(false, "tab memory: a 300-row table made"); return }
        defer { try? FileManager.default.removeItem(atPath: path) }
        var c = ConnectionConfig()
        c.name = "selftest tab memory"; c.kind = .sqlite; c.filePath = path
        grid(c, path, check)
        disconnect(c, check)
    }

    // MARK: the grid and the Row panel, made again

    @MainActor
    private static func grid(_ c: ConnectionConfig, _ path: String, _ check: (Bool, String) -> Void) {
        let s = DBSession(config: c)
        defer { s.close() }
        let connected: Bool? = SelfTestBackup.wait(30) { (try? await s.connect()) != nil }
        guard connected == true, let d = s.sql else { check(false, "tab memory: connected"); return }
        let m = TableTabModel(session: s, driver: d, table: TableRef(schema: nil, name: "t"))
        guard SelfTestForeignKeys.spin(30, until: { !m.loading && m.grid.rows.count == 300 }) else {
            check(false, "tab memory: rows read (\(m.error ?? "timed out"))"); return
        }
        let host = Host()
        let view = NSHostingView(rootView: HostView(host: host, model: m))
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 700), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = view
        defer { w.close() }
        func settle(_ t: Double = 0.4) {
            _ = SelfTestForeignKeys.spin(t, until: { false })
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            _ = SelfTestForeignKeys.spin(0.1, until: { false })
        }
        func all() -> [NSView] {
            var out: [NSView] = [view]; var i = 0
            while i < out.count { out.append(contentsOf: out[i].subviews); i += 1 }
            return out
        }
        func gridScroll() -> GridScrollView? { all().compactMap { $0 as? GridScrollView }.first }
        func table() -> NSTableView? { gridScroll()?.documentView as? NSTableView }
        /// The first row in view and the data column at the left edge.
        func place() -> (row: Int, column: String?) {
            guard let g = gridScroll(), let t = table() else { return (-1, nil) }
            let clip = g.contentView, insets = clip.contentInsets
            let y = max(0, clip.bounds.minY + insets.top), x = max(0, clip.bounds.minX + insets.left)
            let col = t.column(at: NSPoint(x: x, y: y))
            let name = col >= 0 ? t.tableColumns[col].title : nil
            return (t.row(at: NSPoint(x: 0, y: y)), name?.isEmpty == true ? nil : name)
        }
        /// Scrolls the grid as the person would: `row` at the top, `column` at the left edge.
        func scroll(row: Int, column: String) {
            guard let g = gridScroll(), let t = table() else { return }
            let clip = g.contentView, insets = clip.contentInsets
            let col = t.tableColumns.firstIndex { $0.title == column } ?? 0
            clip.scroll(to: NSPoint(x: t.rect(ofColumn: col).minX - insets.left, y: t.rect(ofRow: row).minY - insets.top))
            g.reflectScrolledClipView(clip)
            settle(0.2)
        }
        func switchMode() { m.mode = .structure; settle(); m.mode = .data; settle() }
        // After another tab, this off-screen window leaves the Row panel's scroll view at no height until something
        // lays it out again (also before the memory existed): a point more or less of width does, as a window on
        // screen would lay it out anyway.
        var nudge = false
        func switchTab() {
            host.on = false; settle(); host.on = true; settle()
            nudge.toggle()
            w.setContentSize(NSSize(width: nudge ? 1101 : 1100, height: 700)); settle()
        }

        settle(0.8)
        guard gridScroll() != nil else { check(false, "tab memory: the grid is shown"); return }
        scroll(row: 150, column: "c12")
        let start = place()
        check(start.row == 150 && start.column == "c12", "tab memory: the grid scrolled to row 150, column c12 (\(start))")
        switchMode()
        let afterMode = place()
        check(afterMode.row == 150 && afterMode.column == "c12", "tab memory: back from Structure, the grid is where it was, both ways (\(afterMode))")
        switchTab()
        let afterTab = place()
        check(afterTab.row == 150 && afterTab.column == "c12", "tab memory: back from another tab, the grid is where it was, both ways (\(afterTab))")

        // A new code font: other row heights and column widths, the same first row and left column.
        let font = (CodeFont.setting(.table), CodeFont.setting(.code))
        let before = table()?.rowHeight ?? 0
        CodeFont.apply(table: FontSetting(family: font.0.family, face: font.0.face, size: 18), code: font.1)
        host.gen += 1; settle()
        let bigger = place(), taller = table()?.rowHeight ?? 0
        CodeFont.apply(table: font.0, code: font.1)
        host.gen += 1; settle()
        let back = place()
        check(taller > before && bigger.row == 150 && bigger.column == "c12" && back.row == 150 && back.column == "c12",
              "tab memory: a new font size keeps the first row and the left column (rows \(before) → \(taller) pt: \(bigger), back: \(back))")

        // A column dragged elsewhere comes back in its new place.
        if let t = table(), let from = t.tableColumns.firstIndex(where: { $0.title == "c2" }), let to = t.tableColumns.firstIndex(where: { $0.title == "c5" }) {
            t.moveColumn(from, toColumn: to)
            settle(0.2)
        }
        let order = table()?.tableColumns.map(\.title).prefix(7).map { $0 }
        switchMode()
        let orderBack = table()?.tableColumns.map(\.title).prefix(7).map { $0 }
        check(order == ["", "id", "c1", "c3", "c4", "c5", "c2"] && orderBack == order && place().column == "c12",
              "tab memory: a dragged column order comes back (\(orderBack ?? []))")

        // Pending edits survive switching (they live in the model, as before).
        m.edit(row: 5, col: 3, value: "edited in the self-test")
        let pending = m.pendingStatements()
        switchMode(); switchTab()
        check(!pending.isEmpty && m.pendingStatements() == pending && m.hasChanges && m.grid.edited[5]?.contains(3) == true,
              "tab memory: an edit not saved survives a mode switch and a tab switch (\(m.pendingStatements().count) statement)")
        m.discardAll()
        settle()

        // The Row panel: its width and its scroll position for the same row and search.
        func panelScroll() -> NSScrollView? {
            all().compactMap { $0 as? NSScrollView }.filter { !($0 is GridScrollView) && $0.frame.height > 100 }.max { $0.frame.height < $1.frame.height }
        }
        m.showDetail = true
        m.selection = IndexSet(integer: 0)
        m.rowPanelWidth = 360
        switchMode()
        let panelWidth = panelScroll()?.frame.width ?? 0
        check(abs(panelWidth - 360) < 2, "tab memory: the Row panel is made again at its width (\(panelWidth) pt)")
        if let p = panelScroll() {
            let clip = p.contentView
            clip.scroll(to: NSPoint(x: 0, y: 300 - clip.contentInsets.top))
            p.reflectScrolledClipView(clip)
            settle(0.2)
        }
        let kept = m.rowPanelScroll?.y ?? -1
        func panelY() -> CGFloat { panelScroll().map { $0.contentView.bounds.minY + $0.contentView.contentInsets.top } ?? -1 }
        func scrollViews() -> [String] {
            all().compactMap { $0 as? NSScrollView }.filter { !($0 is GridScrollView) }
                .map { "\(Int($0.frame.width))x\(Int($0.frame.height))/doc \(Int($0.documentView?.frame.height ?? -1))" }
        }
        switchMode()
        let panelAfterMode = panelY()
        check(abs(kept - 300) < 1 && abs(panelAfterMode - 300) < 2,
              "tab memory: back from Structure, the Row panel is scrolled where it was, same row and search (kept \(kept), shown \(panelAfterMode))")
        switchTab()
        let panelAfterTab = panelY()
        check(abs(panelAfterTab - 300) < 2, "tab memory: back from another tab, the Row panel is scrolled where it was (shown \(panelAfterTab); \(scrollViews()))")
        host.on = false; settle()
        m.selection = IndexSet(integer: 1)
        host.on = true; settle()
        nudge.toggle()
        w.setContentSize(NSSize(width: nudge ? 1101 : 1100, height: 700)); settle()
        let otherRow = panelScroll().map { $0.contentView.bounds.minY + $0.contentView.contentInsets.top } ?? -1
        check(abs(otherRow) < 1, "tab memory: another row's panel starts at the top (\(otherRow))")
        m.selection = IndexSet()
        m.showDetail = false
        settle()

        // Fewer rows after a reload: the grid comes back at the last rows.
        scroll(row: 250, column: "c3")
        host.on = false; settle()
        _ = SelfTestBackup.sqliteExec(path, "DELETE FROM t WHERE id > 100")
        m.reload()
        _ = SelfTestForeignKeys.spin(15, until: { !m.loading && m.grid.rows.count == 100 })
        host.on = true; settle()
        let clamped = place()
        let atBottom = gridScroll().map { g in abs(g.contentView.bounds.maxY - (g.documentView?.frame.height ?? 0)) < 1 } ?? false
        check(m.grid.rows.count == 100 && clamped.row >= 0 && clamped.row < 100 && atBottom && clamped.column == "c3",
              "tab memory: fewer rows after a reload, the grid comes back at its last rows (\(clamped), at the bottom \(atBottom))")

        // The left column gone (another definition): the grid comes back at the left edge, the rows kept.
        scroll(row: 40, column: "c20")
        host.on = false; settle()
        // Through the tab's own connection, as a structure change is made (another connection's change would leave
        // this one's prepared statements on the old columns).
        let dropped: String? = SelfTestBackup.wait(15) { () -> String? in
            do { _ = try await s.perform { try d.execute("ALTER TABLE t DROP COLUMN c20") }; return nil } catch { return error.localizedDescription }
        } ?? "timed out"
        m.reload()
        _ = SelfTestForeignKeys.spin(15, until: { !m.loading && m.grid.columns.count == 30 })
        host.on = true; settle()
        let noColumn = place(), left = gridScroll()?.contentView.bounds.minX ?? -1
        check(m.grid.columns.count == 30 && noColumn.row == 40 && abs(left) < 1,
              "tab memory: the left column gone, the grid comes back at the left edge with its rows (\(noColumn), x \(left); drop \(dropped ?? "ok"), \(m.grid.columns.count) columns, \(m.error ?? "no error"))")
    }

    // MARK: memory ends with the connection

    /// The memory lives in the tab's model: a disconnect drops the workspace and its tabs, and a new connection opens
    /// tabs with none.
    @MainActor
    private static func disconnect(_ c: ConnectionConfig, _ check: (Bool, String) -> Void) {
        let store = ConnectionStore()
        let main = MainModel(store: store)
        main.save(c, connect: true)
        defer { main.disconnect(c.id); store.remove(c) }
        func tableModel() -> TableTabModel? {
            guard let ws = main.workspaces[c.id], SelfTestForeignKeys.spin(20, until: { ws.state == .ready }) else { return nil }
            ws.openTable(TableRef(schema: nil, name: "t"))
            return ws.tabs.lazy.compactMap { t -> TableTabModel? in if case .table(let m) = t.content { return m }; return nil }.first
        }
        guard let first = tableModel() else { check(false, "tab memory: the table opens in a connected window"); return }
        first.gridActions.memory["data"] = GridMemory(topRow: 42, leftColumn: "c3")
        first.rowPanelWidth = 333
        first.rowPanelScroll = RowPanelScroll(row: UUID(), search: "", y: 200)
        main.disconnect(c.id)
        main.connect(c.id)
        guard let again = tableModel() else { check(false, "tab memory: the table opens again after reconnecting"); return }
        check(again !== first && again.gridActions.memory.isEmpty && again.rowPanelWidth == 280 && again.rowPanelScroll == nil,
              "tab memory: after a disconnect and a new connection, the tab remembers nothing")
    }
}
