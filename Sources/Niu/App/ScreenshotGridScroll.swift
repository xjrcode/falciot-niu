import SwiftUI
import AppKit

/// `grid-scroll`: a wide grid of invented rows (60 columns × 500 rows: numbers, short and long text, dates, JSON,
/// booleans, NULLs) in a window of its own, scrolled from code, printing `grid-scroll:` lines with the time each step
/// takes (the scroll, the table's layout of the cells it brings in, and the drawing):
/// - horizontal: from the left edge to the right one and back, 60 points a step;
/// - vertical: from the top to the bottom and back, three rows a step.
/// NIU_GRID_SCROLL_PASSES repeats each run (default 1), for sampling. A trackpad's scroll is not driven here: the
/// steps are the same work (scroll, tile, draw), without the system's responsive scrolling. The still afterwards shows
/// the top-left of the grid, its column titles and the sort indicator on "customer".
extension ScreenshotRunner {
    static func gridScrollScene() -> NSWindow {
        setvbuf(stdout, nil, _IOLBF, 0)
        let w = KeyLookingWindow(contentRect: NSRect(x: 0, y: 0, width: 1200, height: 720), styleMask: [.titled], backing: .buffered, defer: false)
        w.title = "Grid scroll"
        var data = GridData(columns: gridScrollColumns(), rows: gridScrollRows(), version: 1)
        data.sorted = GridSort(column: 1, ascending: true)
        w.contentView = NSHostingView(rootView: DataGrid(data: data, editable: true).frame(width: 1200, height: 720))
        w.center()
        if AppDelegate.screenshotBehind { w.orderBack(nil) } else { w.orderFront(nil) }
        let passes = Int(ProcessInfo.processInfo.environment["NIU_GRID_SCROLL_PASSES"] ?? "") ?? 1
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            MainActor.assumeIsolated { measureGridScroll(w, passes: passes) }
        }
        return w
    }

    private static let gridScrollWidth = min(500, max(10, Int(ProcessInfo.processInfo.environment["NIU_GRID_COLUMNS"] ?? "") ?? 60))
    private static let gridScrollTypes = ["bigint", "text", "numeric", "timestamptz", "text", "jsonb", "boolean", "varchar(255)", "integer", "text"]

    private static func gridScrollColumns() -> [ColumnInfo] {
        let names = ["id", "customer", "total", "created_at", "notes", "payload", "paid", "customer_shipping_address_line_2", "quantity", "comment"]
        return (0..<gridScrollWidth).map { i in
            let base = names[i % names.count]
            return ColumnInfo(name: i < names.count ? base : "\(base)_\(i / names.count)", typeName: gridScrollTypes[i % gridScrollTypes.count])
        }
    }

    private static func gridScrollRows() -> [[Cell]] {
        let words = ["north", "harbour", "delivery", "pending", "invoice", "orange", "quiet", "window", "ledger", "river"]
        return (0..<500).map { r in
            (0..<gridScrollWidth).map { c -> Cell in
                if (r + c) % 7 == 0 { return nil }
                switch c % 10 {
                case 0, 8: return "\(r * 37 + c)"
                case 1: return "Customer \(r % 97) \(words[(r + c) % words.count].capitalized)"
                case 2: return String(format: "%.2f", Double(r * 13 % 1000) / 7)
                case 3: return String(format: "2026-%02d-%02d %02d:%02d:00+01", r % 12 + 1, r % 28 + 1, r % 24, c % 60)
                case 4: return (0..<(20 + r % 40)).map { words[($0 + r) % words.count] }.joined(separator: " ")
                case 5: return "{\"id\": \(r), \"tags\": [\"\(words[r % 10])\", \"\(words[c % 10])\"], \"nested\": {\"a\": \(c), \"b\": null}}"
                case 6: return r % 2 == 0 ? "true" : "false"
                case 7: return "\(r % 300) \(words[c % 10].capitalized) Street, floor \(r % 9)"
                default: return String(repeating: "\(words[(r * c) % 10]) ", count: 1 + r % 6)
                }
            }
        }
    }

    nonisolated static let gridScrollMedianLimit = 4.0

    private static func measureGridScroll(_ w: NSWindow, passes: Int) {
        var found: GridTableView?
        func walk(_ v: NSView) { if found == nil, let t = v as? GridTableView { found = t }; v.subviews.forEach(walk) }
        if let c = w.contentView { walk(c) }
        guard let table = found, let scroll = table.enclosingScrollView else { print("grid-scroll: no grid"); return }
        let clip = scroll.contentView
        let docSize = table.frame.size
        let visible = clip.bounds.size
        print("grid-scroll: \(table.numberOfColumns) columns, \(table.numberOfRows) rows, document \(Int(docSize.width))×\(Int(docSize.height)) pt, view \(Int(visible.width))×\(Int(visible.height)) pt, header font \(table.headerView.map { _ in table.tableColumns.last?.headerCell.font?.description ?? "?" } ?? "none")")
        var missing = 0, checked = 0
        func step(to p: NSPoint) -> Double {
            let t = CFAbsoluteTimeGetCurrent()
            clip.scroll(to: p)
            scroll.reflectScrolledClipView(clip)
            w.contentView?.layoutSubtreeIfNeeded()
            w.displayIfNeeded()
            let ms = (CFAbsoluteTimeGetCurrent() - t) * 1000
            // Pop-in: every cell in view must exist once the step is drawn.
            let vis = table.visibleRect
            let rows = table.rows(in: vis)
            for c in table.columnIndexes(in: vis) {
                for r in rows.location..<(rows.location + rows.length) {
                    checked += 1
                    let id = table.tableColumns[c].identifier.rawValue
                    let row = table.rowView(atRow: r, makeIfNecessary: false) as? GridRowView
                    if row?.cellState(id)?.drawn == nil && table.view(atColumn: c, row: r, makeIfNecessary: false) == nil { missing += 1 }
                }
            }
            return ms
        }
        func report(_ name: String, _ ms: [Double]) {
            let s = ms.sorted()
            guard !s.isEmpty else { return }
            let median = s[s.count / 2], p95 = s[min(s.count - 1, Int(Double(s.count) * 0.95))]
            let over = s.filter { $0 > 16.7 }.count
            print(String(format: "grid-scroll: %@: %d steps, median %.1f ms, p95 %.1f ms, max %.1f ms, over 16.7 ms: %d, total %.0f ms",
                         name, s.count, median, p95, s.last ?? 0, over, s.reduce(0, +)))
            let worst = ms.enumerated().sorted { $0.element > $1.element }.prefix(4).map { String(format: "step %d %.1f ms", $0.offset, $0.element) }
            print("grid-scroll: \(name): worst \(worst.joined(separator: ", ")); cells in view missing after a step: \(missing) of \(checked)")
            // The targets (MECHANICS.md › Grid scrolling): a median step within 4 ms, no step but the first over a frame
            // (the first one makes the reusable rows and cells), and every cell in view there when a step is drawn.
            let late = ms.dropFirst().filter { $0 > 16.7 }.count
            let ok = median <= gridScrollMedianLimit && late == 0 && missing == 0
            print(String(format: "grid-scroll: %@ %@: median %.1f ms (limit %.0f), steps after the first over 16.7 ms: %d, missing cells: %d",
                         ok ? "PASS" : "FAIL", name, median, gridScrollMedianLimit, late, missing))
            missing = 0; checked = 0
        }
        let maxX = max(0, docSize.width - visible.width), maxY = max(0, docSize.height - visible.height)
        var h: [Double] = [], v: [Double] = []
        for _ in 0..<passes {
            var x: CGFloat = 0
            while x < maxX { x = min(maxX, x + 60); h.append(step(to: NSPoint(x: x, y: 0))) }
            while x > 0 { x = max(0, x - 60); h.append(step(to: NSPoint(x: x, y: 0))) }
        }
        report("horizontal", h)
        for _ in 0..<passes {
            var y: CGFloat = 0
            while y < maxY { y = min(maxY, y + table.rowHeight * 3); v.append(step(to: NSPoint(x: 0, y: y))) }
            while y > 0 { y = max(0, y - table.rowHeight * 3); v.append(step(to: NSPoint(x: 0, y: y))) }
        }
        report("vertical", v)
        let cells = (0..<table.numberOfColumns).filter { table.view(atColumn: $0, row: 0, makeIfNecessary: false) != nil }.count
        print("grid-scroll: cell views alive in row 0 at the end: \(cells) of \(table.numberOfColumns) columns")
        table.scrollRowToVisible(0)
        table.scrollColumnToVisible(0)
    }
}
