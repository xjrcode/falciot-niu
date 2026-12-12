import SwiftUI
import AppKit

/// `grid-widths`: a grid of invented rows in a window of its own, driven with real mouse events posted to the event
/// queue, printing `widths: PASS|FAIL <what>` lines:
/// 1. a double-click on the right edge of the "note" header fits the column to its longest value (wider than the
///    starting width, which reads only the first 48 characters);
/// 2. the column made 40 points narrower (as a drag ends; a posted drag does not move AppKit's header tracking, which
///    reads the real mouse button), and the width is kept under the grid's key;
/// 3. the grid made again (as a tab switch does) comes back with that width, and so does the file read again (as after
///    a restart).
extension ScreenshotRunner {
    static let gridWidthsKey = "selftest|grid-widths"

    static func gridWidthsScene() -> NSWindow {
        setvbuf(stdout, nil, _IOLBF, 0)
        try? FileManager.default.removeItem(at: ColumnWidths.file)
        ColumnWidths.reloadForTesting()
        let w = KeyLookingWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 320), styleMask: [.titled], backing: .buffered, defer: false)
        w.title = "Grid widths"
        func grid() -> NSView {
            let long = "Deliver to the side door; the customer works nights, so ring twice and leave it with the concierge if nobody answers"
            let rows: [[Cell]] = (1...12).map { i in ["\(1000 + i)", i == 7 ? long : "Note \(i)", "paid"] }
            let data = GridData(columns: [ColumnInfo(name: "id", typeName: "int"), ColumnInfo(name: "note", typeName: "text"),
                                          ColumnInfo(name: "status", typeName: "text")], rows: rows, version: 1)
            return NSHostingView(rootView: DataGrid(data: data, showRowNumbers: false).widths(gridWidthsKey).frame(width: 900, height: 320))
        }
        w.contentView = grid()
        w.center()
        if AppDelegate.screenshotBehind { w.orderBack(nil) } else { w.orderFront(nil) }

        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("widths: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        func header() -> GridHeaderView? {
            var found: GridHeaderView?
            func walk(_ v: NSView) { if found == nil, let h = v as? GridHeaderView { found = h }; v.subviews.forEach(walk) }
            if let c = w.contentView { walk(c) }
            return found
        }
        func noteColumn() -> NSTableColumn? { header()?.tableView?.tableColumns.first { $0.title == "note" } }
        /// The right edge of "note" in window coordinates, in the middle of the header's height.
        func edge() -> NSPoint? {
            guard let h = header(), let t = h.tableView, let i = t.tableColumns.firstIndex(where: { $0.title == "note" }) else { return nil }
            let r = h.headerRect(ofColumn: i)
            return h.convert(NSPoint(x: r.maxX - 1, y: r.midY), to: nil)
        }
        func later(_ s: Double, _ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { run() } }
        }

        later(1.0) {
            guard let start = noteColumn()?.width, let p = edge() else { check(false, "the grid is on screen"); return }
            post(.leftMouseDown, at: p, in: w, clicks: 1)
            post(.leftMouseUp, at: p, in: w, clicks: 1)
            post(.leftMouseDown, at: p, in: w, clicks: 2)
            post(.leftMouseUp, at: p, in: w, clicks: 2)
            later(0.6) {
                let fitted = noteColumn()?.width ?? 0
                let long = "Deliver to the side door; the customer works nights, so ring twice and leave it with the concierge if nobody answers"
                let expected = GridMetrics.fitWidth(name: "note", samples: (1...12).map { $0 == 7 ? long : "Note \($0)" }, font: CodeFont.grid)
                check(fitted > start + 40 && abs(fitted - expected) <= 1,
                      "a double-click on the header's right edge fits the column to its longest value (\(Int(start)) → \(Int(fitted)), expected \(Int(expected)))")
                check(ColumnWidths.width(gridWidthsKey, "note").map { abs($0 - fitted) <= 1 } == true, "the fitted width is kept under the grid's key")
                guard let q = edge() else { check(false, "the edge after fitting"); return }
                // A drag on the edge: AppKit's header tracking reads the real mouse button state, which posted events
                // do not change (tried: the column does not move), so the width is set the way the drag ends, through the
                // column, which posts the same NSTableView.columnDidResizeNotification the drag does.
                _ = q
                noteColumn()?.width = fitted - 40
                later(0.3) {
                    let dragged = noteColumn()?.width ?? 0
                    let kept = ColumnWidths.width(gridWidthsKey, "note") ?? 0
                    check(abs(dragged - (fitted - 40)) <= 2 && abs(kept - dragged) <= 1,
                          "a column resized by hand (the resize notification a drag sends) keeps that width (\(Int(fitted)) → \(Int(dragged)), kept \(Int(kept)))")
                    // Made again, as a tab switch makes a tab's grid again.
                    w.contentView = grid()
                    later(0.6) {
                        let again = noteColumn()?.width ?? 0
                        check(abs(again - dragged) <= 1, "the grid made again (a tab switch) keeps the width set by hand (\(Int(again)))")
                        ColumnWidths.save()
                        ColumnWidths.reloadForTesting()
                        let reread = ColumnWidths.width(gridWidthsKey, "note") ?? 0
                        check(abs(reread - dragged) <= 1, "the width is in column-widths.json, read again as after a restart (\(Int(reread)))")
                        check(ColumnWidths.width(gridWidthsKey, "status") == nil, "a column never resized has no kept width (it is computed as before)")
                        try? FileManager.default.removeItem(at: ColumnWidths.file)
                        print("widths: done, \(fails) failure(s)")
                    }
                }
            }
        }
        return w
    }
}
