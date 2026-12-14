import AppKit

/// Screenshot scene of a column order dragged by hand, on the demo SQLite database (its throwaway copy):
/// - column-order: the orders table with status and total moved to the front the way a drag reports them
///   (`moveColumn`, the table's column-moved notification), the tab closed and opened again (the order comes back from
///   the table's memory), and the status title's menu drawn open on Reset Column Order. Prints
///   `column-order: <what> ok|FAILED` lines.
extension ScreenshotRunner {
    static let columnOrderViews: Set<String> = ["column-order"]

    static func columnOrderScene(_ ws: WorkspaceModel) {
        func check(_ what: String, _ ok: Bool, _ detail: String = "") {
            print("column-order: \(what) \(ok ? "ok" : "FAILED")\(ok ? "" : " (\(detail))")")
        }
        guard let t = ws.items.first(where: { $0.name == "orders" }) else { check("the demo orders table", false); return }
        ws.openTable(t)
        guard let first = ws.activeTab, case .table(let m) = first.content else { check("the orders tab", false); return }
        @MainActor func titles(_ m: TableTabModel) -> [String] { m.gridActions.coordinator?.table?.tableColumns.map(\.title) ?? [] }
        after({ !m.loading && !m.grid.rows.isEmpty && m.gridActions.coordinator?.table != nil }) {
            guard let table = m.gridActions.coordinator?.table else { return }
            for (to, name) in ["status", "total"].enumerated() {
                if let from = table.tableColumns.firstIndex(where: { $0.title == name }) { table.moveColumn(from, toColumn: to + 1) }
            }
            let moved = titles(m)
            check("status and total moved to the front", moved.dropFirst().prefix(2) == ["status", "total"], "\(moved)")
            ws.closeTab(first.id)
            var waited = 0
            after({ waited += 1; return waited > 10 }) {
                ws.openTable(t)
                guard case .table(let r)? = ws.activeTab?.content, r !== m else { check("the tab opened again", false); return }
                after({ !r.loading && !r.grid.rows.isEmpty && !r.foreignKeys.isEmpty && titles(r).count > 1 }) {
                    var drawn = 0
                    after({ drawn += 1; return drawn > 20 }) {
                        check("the order back in the tab opened again", titles(r) == moved, "\(titles(r)) vs \(moved)")
                        let status = r.grid.columns.firstIndex { $0.name == "status" } ?? 0
                        r.gridActions.drawMenu(row: 0, col: status, header: true, highlight: L("Reset Column Order"))
                    }
                }
            }
        }
    }
}
