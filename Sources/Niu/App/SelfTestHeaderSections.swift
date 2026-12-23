import AppKit
import SwiftUI

/// A table tab's sections (Data / Structure / Definition for a view / Info) in its header, on an invented SQLite table
/// and view, the tab hosted off screen:
/// - the segmented control sits in the header band (the top of the tab), not in the bar under it, with three segments
///   for a table and four for a view;
/// - a click on a segment (a mouse event sent to the window) switches the tab's section, each in turn and back to Data;
/// - the bar under the content per section, read through accessibility: Data has Add Row, the page arrows and the Row
///   panel's button; Info its Read again; Structure none of them (an empty bar as tall as the others); no section
///   control in it;
/// - narrow (the tab as wide as at the window's minimum width with the sidebar open) with a very long table name: the
///   three segments are whole, inside the tab, right of the title's text, which is cut instead; with Discard, Review…
///   and Save Changes there too, the sections are still whole (segments) or a pop-up, never cut.
enum SelfTestHeaderSections {
    private static let table = "orders_header_check"
    private static let view = "orders_header_view"

    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        let path = root.appendingPathComponent("header-sections.sqlite").path
        try? FileManager.default.removeItem(atPath: path)
        let long = ScreenshotRunner.longTableName
        let sql = "CREATE TABLE \(table) (id INTEGER PRIMARY KEY, label TEXT); INSERT INTO \(table) VALUES (1, 'Invented'), (2, 'Other');"
            + "CREATE VIEW \(view) AS SELECT id, label FROM \(table);"
            + "CREATE TABLE \(long) (id INTEGER PRIMARY KEY, member TEXT); INSERT INTO \(long) VALUES (1, 'Laia Vidal'), (2, 'Oriol Mas');"
        guard SelfTestBackup.sqliteExec(path, sql) == nil else { check(false, "header sections: the invented tables made"); return }
        defer { try? FileManager.default.removeItem(atPath: path) }
        var c = ConnectionConfig()
        c.name = "selftest header sections"; c.kind = .sqlite; c.filePath = path
        let s = DBSession(config: c)
        defer { s.close() }
        let connected: Bool? = SelfTestBackup.wait(30) { (try? await s.connect()) != nil }
        guard connected == true, let d = s.sql else { check(false, "header sections: connected"); return }

        for (name, isView) in [(table, false), (view, true)] {
            let m = TableTabModel(session: s, driver: d, table: TableRef(schema: nil, name: name, kind: isView ? .view : .table))
            guard spin(30, until: { !m.loading && !m.grid.rows.isEmpty }) else { check(false, "header sections: \(name) read"); continue }
            check(m.isView == isView && m.modes.count == (isView ? 4 : 3), "header sections: \(name) has \(m.modes.map(\.rawValue).joined(separator: ", "))")
            let w = window(m, NSSize(width: 900, height: 600))
            defer { w.orderOut(nil); w.close() }
            guard let content = w.contentView else { continue }
            let segs = header(content)
            check(segs.count == m.modes.count, "header sections: \(name): the sections in the header, \(segs.count) segments")
            check(segs.allSatisfy { content.bounds.maxY - $0.maxY < 90 }, "header sections: \(name): the segments in the header band (the top 90 pt)")
            // The bar under the content has one segmented control alone: Grid / Pivot / Chart, never the sections.
            let low = anchors(content).filter { $0.minY <= 60 }
            check(low.count == ResultView.allCases.count, "header sections: \(name): the bar under the content has the view's segments alone (\(low.count))")
            var dataHeight: CGFloat?
            // Each section by a click on its segment, then Data again.
            var steps: [(Int, TableTabModel.Mode)] = []
            for (i, mode) in m.modes.enumerated() { steps.append((i, mode)) }
            steps.append((0, TableTabModel.Mode.data))
            for (i, mode) in steps {
                click(header(content)[i], w)
                settle(w, 0.3)
                check(m.mode == mode, "header sections: \(name): a click on «\(L(mode.rawValue))» shows it (now \(m.mode.rawValue))")
                if mode == .definition { continue }
                // Data: the filter button at the left, the Row panel's button at the right; Info: only Read again at
                // the right; Structure: nothing.
                let ink = barInk(content)
                let want = mode == .data ? (true, true) : mode == .info ? (false, true) : (false, false)
                check(ink != nil && ink!.left == want.0 && ink!.right == want.1,
                      "header sections: \(name) on \(mode.rawValue): the bar drawn with controls at the left \(want.0), at the right \(want.1) (\(ink.map { "\($0.left), \($0.right)" } ?? "not drawn"))")
                let h = barHeight(content)
                if mode == .data { dataHeight = h } else {
                    check(h > 20 && abs(h - (dataHeight ?? 0)) < 1,
                          "header sections: \(name) on \(mode.rawValue): the bar as tall as on Data (\(h) pt, Data \(dataHeight ?? -1))")
                }
            }
        }

        // Narrow, with a very long name.
        let m = TableTabModel(session: s, driver: d, table: TableRef(schema: nil, name: long))
        guard spin(30, until: { !m.loading && !m.grid.rows.isEmpty }) else { check(false, "header sections: the long-named table read"); return }
        m.showDetail = true
        // The window's minimum width (900) less the sidebar at its widest default (280) and its divider.
        let narrow = NSSize(width: 610, height: 560)
        var w = window(m, narrow)
        if let content = w.contentView {
            let segs = header(content)
            check(segs.count == 3 && segs.allSatisfy { content.bounds.contains($0) },
                  "header sections: narrow, long name: the three segments whole and inside the tab (\(segs.map { Int($0.minX) }))")
            // The title's line, drawn: its text from the left padding on, then only background for the last 8 pt before
            // the segmented control's track (which starts 2 pt before the first segment) — no overlap.
            let start = (segs.map(\.minX).min() ?? 0) - 2
            let title = titleInk(content, before: start)
            check(title.text && title.gap, "header sections: narrow, long name: the title drawn and clear of the sections (text \(title.text), gap \(title.gap))")
            let full = (long as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: NSFont.preferredFont(forTextStyle: .title2).pointSize, weight: .semibold)]).width
            check(full > start - 16, "header sections: narrow, long name: the name (\(Int(full)) pt) is longer than the room left of the sections (\(Int(start - 16)) pt), so the title is the one cut")
        }
        w.orderOut(nil); w.close()
        m.edit(row: 1, col: 1, value: "Nora Pons")
        w = window(m, narrow)
        if let content = w.contentView {
            let segs = header(content)
            let popUp = hasSectionsPopUp(content)
            check((segs.count == 3 && segs.allSatisfy { content.bounds.contains($0) }) || (segs.isEmpty && popUp),
                  "header sections: narrow with unsaved changes: the sections whole (\(segs.count) segments) or a pop-up (\(popUp))")
        }
        w.orderOut(nil); w.close()
        m.discardAll()
    }

    /// The tab in an off-screen key window of `size`, laid out.
    @MainActor
    private static func window(_ m: TableTabModel, _ size: NSSize) -> NSWindow {
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        w.contentView = NSHostingView(rootView: TableTabView(model: m).buttonStyle(SecondaryButtonStyle()).frame(width: size.width, height: size.height))
        w.makeKeyAndOrderFront(nil)
        settle(w, 0.6)
        return w
    }

    /// Every segment anchor on screen, in window coordinates.
    @MainActor
    private static func anchors(_ v: NSView) -> [NSRect] {
        var out: [NSRect] = []
        func walk(_ v: NSView) {
            if let a = v as? SegmentAnchorView, !a.isHiddenOrHasHiddenAncestor { out.append(a.convert(a.bounds, to: nil)) }
            v.subviews.forEach(walk)
        }
        walk(v)
        return out
    }

    /// The header's segments, left to right: the anchors in the top 90 pt (the Row panel's Table / A–Z is lower).
    @MainActor
    private static func header(_ v: NSView) -> [NSRect] {
        anchors(v).filter { v.bounds.maxY - $0.maxY < 90 }.sorted { $0.minX < $1.minX }
    }

    @MainActor
    private static func click(_ f: NSRect, _ w: NSWindow) {
        let p = NSPoint(x: f.midX, y: f.midY)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let e = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1,
                                          pressure: type == .leftMouseDown ? 1 : 0) { w.sendEvent(e) }
        }
    }

    /// The accessibility elements under `v`, with their labels and frames (screen coordinates).
    @MainActor
    private static func elements(_ v: NSView) -> [(label: String, identifier: String, frame: NSRect)] {
        var out: [(String, String, NSRect)] = []
        func walk(_ o: Any, _ depth: Int) {
            // Read through the NSAccessibility getters by KVC, whatever class SwiftUI uses for the element.
            guard depth < 40, let e = o as? NSObject else { return }
            func get(_ key: String) -> Any? { e.responds(to: NSSelectorFromString(key)) ? e.value(forKey: key) : nil }
            let label = (get("accessibilityTitle") as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (get("accessibilityLabel") as? String) ?? ""
            out.append((label, get("accessibilityIdentifier") as? String ?? "", (get("accessibilityFrame") as? NSValue)?.rectValue ?? .zero))
            for c in (get("accessibilityChildren") as? [Any]) ?? [] { walk(c, depth + 1) }
        }
        walk(v, 0)
        return out
    }

    /// The tab drawn into a bitmap (top-left origin, in points scaled by the bitmap's scale).
    @MainActor
    private static func bitmap(_ v: NSView) -> NSBitmapImageRep? {
        guard let rep = v.bitmapImageRepForCachingDisplay(in: v.bounds) else { return nil }
        v.cacheDisplay(in: v.bounds, to: rep)
        return rep
    }

    private static func rgb(_ rep: NSBitmapImageRep, _ x: CGFloat, _ yTop: CGFloat, _ size: NSSize) -> (Int, Int, Int)? {
        let sx = CGFloat(rep.pixelsWide) / size.width, sy = CGFloat(rep.pixelsHigh) / size.height
        guard let c = rep.colorAt(x: Int(x * sx), y: Int(yTop * sy))?.usingColorSpace(.sRGB) else { return nil }
        return (Int(c.redComponent * 255), Int(c.greenComponent * 255), Int(c.blueComponent * 255))
    }

    /// Whether any pixel on the row `yTop`, from `x0` to `x1`, differs from `bg` by more than 24 in a channel.
    private static func ink(_ rep: NSBitmapImageRep, _ size: NSSize, _ yTop: CGFloat, _ x0: CGFloat, _ x1: CGFloat, _ bg: (Int, Int, Int)) -> Bool {
        stride(from: x0, to: x1, by: 0.5).contains { x in
            guard let p = rgb(rep, x, yTop, size) else { return false }
            return abs(p.0 - bg.0) > 24 || abs(p.1 - bg.1) > 24 || abs(p.2 - bg.2) > 24
        }
    }

    /// The height of the bar under the content, up to its hairline, in points.
    @MainActor
    private static func barHeight(_ v: NSView) -> CGFloat {
        guard let rep = bitmap(v) else { return 0 }
        let size = v.bounds.size, bg = rgb(rep, 2, size.height - 3, size) ?? (0, 0, 0)
        // Up from the bottom along x = 2 (bar padding, nothing drawn) to the first pixel that is not the bar's colour.
        var y = size.height - 3
        while y > size.height - 80, let p = rgb(rep, 2, y, size), abs(p.0 - bg.0) <= 6, abs(p.1 - bg.1) <= 6 { y -= 0.5 }
        return size.height - y
    }

    /// Controls drawn in the bar: anything on its middle row from 12 to 220 pt (left) and in its last 70 pt (right).
    @MainActor
    private static func barInk(_ v: NSView) -> (left: Bool, right: Bool)? {
        guard let rep = bitmap(v) else { return nil }
        let size = v.bounds.size, y = size.height - 15
        guard let bg = rgb(rep, 2, y, size) else { return nil }
        return (ink(rep, size, y, 12, 220, bg), ink(rep, size, y, size.width - 70, size.width - 4, bg))
    }

    /// The title's line in the header: text somewhere from the left padding, and nothing in the 8 pt before `start`.
    @MainActor
    private static func titleInk(_ v: NSView, before start: CGFloat) -> (text: Bool, gap: Bool) {
        guard let rep = bitmap(v) else { return (false, false) }
        let size = v.bounds.size
        guard let bg = rgb(rep, 4, 6, size) else { return (false, false) }
        let rows = stride(from: CGFloat(16), through: 34, by: 2)
        let text = rows.contains { ink(rep, size, $0, 16, start - 8, bg) }
        let gap = !rows.contains { ink(rep, size, $0, start - 8, start, bg) }
        return (text, gap)
    }

    @MainActor
    private static func hasSectionsPopUp(_ v: NSView) -> Bool {
        elements(v).contains { $0.identifier == TableTabView.sectionsID }
    }

    @MainActor
    private static func settle(_ w: NSWindow, _ seconds: Double) {
        _ = spin(seconds, until: { false })
        w.contentView?.layoutSubtreeIfNeeded()
        w.contentView?.displayIfNeeded()
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }
}
