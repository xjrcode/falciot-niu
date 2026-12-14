import AppKit
import SwiftUI

/// Column widths and the cell marks (`GridCellContent.markRoom`): a column's starting width, and its double-click fit,
/// leave its widest value uncut after the room its marks take ("referenced by" at the left, the foreign-key arrow and
/// the value list's chevron at the right), at several font sizes, for text and right-aligned numbers, a long name or
/// not; marks that come after the first page (a table's keys) widen a column the person did not size, never one they
/// did.
enum SelfTestGridMarkWidths {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        pure(check)
        grid(check)
    }

    /// The text's width as drawn, against the room the cell leaves it.
    @MainActor
    static func fits(_ text: String, width: CGFloat, font: NSFont, hasIn: Bool, hasOut: Bool, hasChoice: Bool, alignment: NSTextAlignment) -> Bool {
        var c = GridCellContent()
        c.font = font; c.alignment = alignment
        c.hasIn = hasIn; c.hasOut = hasOut; c.hasChoice = hasChoice
        c.showIn = hasIn; c.showOut = hasOut; c.showChoice = hasChoice
        let room = c.textFrame(NSSize(width: width, height: GridMetrics.rowHeight(font))).insetBy(dx: 2, dy: 0).width
        return ceil((text as NSString).size(withAttributes: [.font: font]).width) <= room
    }

    @MainActor
    static func pure(_ check: (Bool, String) -> Void) {
        check(GridCellContent.markRoom(hasIn: false, hasOut: false, hasChoice: false) == 0
              && GridCellContent.markRoom(hasIn: true, hasOut: false, hasChoice: false) == GridCellContent.leadingInset(hasIn: true) - GridCellContent.leadingInset(hasIn: false)
              && GridCellContent.markRoom(hasIn: true, hasOut: true, hasChoice: true)
                == GridCellContent.markRoom(hasIn: true, hasOut: false, hasChoice: false) + GridCellContent.markRoom(hasIn: false, hasOut: true, hasChoice: false)
                 + GridCellContent.markRoom(hasIn: false, hasOut: false, hasChoice: true),
              "mark widths: the room each mark takes is the cell's own insets, and they add up")
        // The owner's case: short integer ids, the "referenced by" mark, a right-aligned number, the default font.
        let ids = (4001...4040).map(String.init)
        let def = CodeFont.grid
        let roomIn = GridCellContent.markRoom(hasIn: true, hasOut: false, hasChoice: false)
        let before = GridMetrics.columnWidth(name: "id", samples: ids, font: def)
        let after = GridMetrics.columnWidth(name: "id", samples: ids, font: def, marks: roomIn)
        let widest = ids.max { ($0 as NSString).size(withAttributes: [.font: def]).width < ($1 as NSString).size(withAttributes: [.font: def]).width } ?? ""
        check(!fits(widest, width: before, font: def, hasIn: true, hasOut: false, hasChoice: false, alignment: .right)
              && fits(widest, width: after, font: def, hasIn: true, hasOut: false, hasChoice: false, alignment: .right),
              "mark widths: short ids with the referenced-by mark were cut at the old width (\(Int(before)) pt) and fit at the new one (\(Int(after)) pt)")

        var bad: [String] = []
        let fonts: [NSFont] = [9, 11.5, 12, 14, 18, 24].flatMap { s -> [NSFont] in
            [NSFont.monospacedSystemFont(ofSize: s, weight: .regular), NSFont.systemFont(ofSize: s, weight: .medium),
             NSFont.monospacedDigitSystemFont(ofSize: s, weight: .regular)]
        }
        let cases: [(name: String, values: [String])] = [
            ("id", ids), ("customer_id", ["7", "12", "8051"]), ("reference_code_of_the_customer_account", ["A1", "B22"]),
            ("status", ["shipped", "cancelled", "pending payment"]), ("note", ["", "x"]),
        ]
        for f in fonts {
            for c in cases {
                for (i, o, ch) in [(false, false, false), (true, false, false), (false, true, false), (true, true, false), (true, true, true)] {
                    let w = GridMetrics.columnWidth(name: c.name, samples: c.values, font: f, marks: GridCellContent.markRoom(hasIn: i, hasOut: o, hasChoice: ch))
                    let fit = GridMetrics.fitWidth(name: c.name, samples: c.values, font: f, marks: GridCellContent.markRoom(hasIn: i, hasOut: o, hasChoice: ch))
                    for v in c.values {
                        for a in [NSTextAlignment.left, .right] where !fits(v, width: w, font: f, hasIn: i, hasOut: o, hasChoice: ch, alignment: a)
                            || !fits(v, width: fit, font: f, hasIn: i, hasOut: o, hasChoice: ch, alignment: a) {
                            bad.append("\(f.fontName) \(f.pointSize) \(c.name)=\(v) in:\(i) out:\(o) choice:\(ch)")
                        }
                    }
                }
            }
        }
        check(bad.isEmpty, "mark widths: every value fits beside its marks (none, referenced by, arrow, both, and the chevron), sizes 9–24, mono, proportional and fixed digits, left and right, long names too (\(bad.prefix(3)))")
    }

    /// A real grid: the first page without marks, then the keys (marks) arrive.
    @MainActor
    static func grid(_ check: (Bool, String) -> Void) {
        let rows: [[Cell]] = (0..<30).map { i in ["\(4001 + i)", "\(i % 7 + 1)", "\(i % 5 + 100)", "note \(i)"] }
        var data = GridData(columns: [ColumnInfo(name: "id", typeName: "integer"), ColumnInfo(name: "customer_id", typeName: "integer"),
                                      ColumnInfo(name: "warehouse_id", typeName: "integer"), ColumnInfo(name: "note", typeName: "text")],
                            rows: rows, version: 1)
        data.numberColumns = [0, 1, 2]
        let key = "selftest|mark-widths|\(UUID().uuidString)"
        // The person set warehouse_id's width before (a drag): kept as it is.
        ColumnWidths.set(key, "warehouse_id", 44, persist: false)
        @MainActor func view(_ d: GridData) -> some View { DataGrid(data: d).widths(key, persist: false).frame(width: 900, height: 500) }
        let host = NSHostingView(rootView: view(data))
        let w = NSWindow(contentRect: NSRect(x: -20000, y: -20000, width: 900, height: 500), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = host
        defer { w.contentView = nil; w.close() }
        var table: GridTableView?
        func find() {
            host.layoutSubtreeIfNeeded()
            func walk(_ v: NSView) { if table == nil, let t = v as? GridTableView { table = t }; v.subviews.forEach(walk) }
            walk(host)
        }
        let end = Date().addingTimeInterval(5)
        while (table?.numberOfRows ?? 0) == 0, Date() < end { find(); RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
        guard let table, let coord = table.delegate as? DataGrid.Coordinator else { check(false, "mark widths: the grid is made"); return }
        func width(_ name: String) -> CGFloat { table.tableColumns.first { $0.title == name }?.width ?? 0 }
        func allFit(_ col: Int, _ name: String) -> Bool {
            (0..<table.numberOfRows).allSatisfy { r in
                let c = coord.content(row: r, id: "c\(col)")
                let room = c.textFrame(NSSize(width: width(name), height: table.rowHeight)).insetBy(dx: 2, dy: 0).width
                return ceil((c.text as NSString).size(withAttributes: [.font: c.font]).width) <= room
            }
        }
        let plain = width("id")
        // The keys: id is referenced, customer_id and warehouse_id are keys, id is a key too (both marks).
        data.inLinks = [0]
        data.outLinks = [0, 1, 2]
        data.version = 2
        host.rootView = view(data)
        _ = spin(0.5)
        host.layoutSubtreeIfNeeded()
        check(width("id") > plain && allFit(0, "id") && allFit(1, "customer_id") && coord.content(row: 0, id: "c0").alignment == coord.numberAlignment,
              "mark widths: when the keys arrive after the first page, id (both marks) and customer_id (arrow) widen so every value fits (\(Int(plain)) → \(Int(width("id"))) pt)")
        check(width("warehouse_id") == 44, "mark widths: a width the person set is kept as it is (\(width("warehouse_id")))")
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return true
    }
}
