import SwiftUI
import AppKit

/// Development aid: `--cards-demo <file.png> [compact] [dark] [pins] [raw] [hover] [closed] [narrow] [marks] [scrolled]` draws the Cards view with invented documents (those of
/// the tree's self-test) in an off-screen window, the first document open, and writes the picture. No server.
@MainActor
enum CardsDemo {
    static func run(_ args: [String]) -> Int32 {
        guard let i = args.firstIndex(of: "--cards-demo"), i + 1 < args.count else { return 2 }
        let path = args[i + 1]
        DocumentCardsController.followsPointer = false
        if args.contains("bench") { return bench(args) }
        TablePrefs.value.mongoTreeCompact = args.contains("compact")
        TablePrefs.value.mongoCardsRaw = args.contains("raw")
        _ = NSApplication.shared
        NSApp.appearance = NSAppearance(named: args.contains("dark") ? .darkAqua : .aqua)
        var docs = SelfTestMongoTree.shapedDocs(6)
        if args.contains("json"), !docs.isEmpty {
            docs[0]["config"] = .string(#"{"name":"Caf\u00e9 \"A\"","lines":["one\ntwo",3],"on":false,"deep":{"k":1.5}}"#)
            docs[0]["notes"] = .string("title: Demo\nitems:\n  - a\n  - b\nlimit: 3\n")
        }
        let actions = DocumentTreeActions()
        let w = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: args.contains("narrow") ? 760 : 1100, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        var marks = MongoMarks()
        if args.contains("marks") { marks.changed[0] = [[.key("status")]]; marks.deleted = [1] }
        let host = NSHostingView(rootView: DocumentCards(docs: docs, version: 1, marks: marks, pins: args.contains("pins") ? ["status", "payload.count"] : [],
                                                         compact: args.contains("compact"), raw: args.contains("raw"), actions: actions)
            .background(Color(nsColor: .windowBackgroundColor)))
        w.contentView = host
        w.orderBack(nil)
        func spin(_ t: TimeInterval) { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(t)) }
        for _ in 0..<10 { spin(0.03) }
        if let c = actions.controller as? DocumentCardsController, let first = c.roots.first {
            if !args.contains("closed") { c.setOpen(first, true) }
            if c.rows.count > 3 { c.select(c.rows[3].left?.item) }
            if args.contains("hover") { c.hover(row: 0) }
        }
        for _ in 0..<20 { spin(0.03) }
        // The scroller flashes over the cards' edge when a card opens: not part of the picture.
        (actions.controller as? DocumentCardsController)?.scroll.hasVerticalScroller = false
        if args.contains("scrolled"), let c = actions.controller as? DocumentCardsController {
            c.table.scroll(NSPoint(x: 0, y: 260))
            c.scroll.reflectScrolledClipView(c.scroll.contentView)
            c.updateBar()
        }
        for _ in 0..<5 { spin(0.03) }
        if args.contains("debug"), let c = actions.controller as? DocumentCardsController {
            let o = c.table
            print("clip", c.scroll.contentView.bounds.width, "col", o.tableColumns[0].width, "table", o.frame.width, "rows", c.rows.count,
                  "bar", c.bar?.glass.superview != nil, c.bar?.glass.frame ?? .zero)
        }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return 1 }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return 1 }
        do { try png.write(to: URL(fileURLWithPath: path)) } catch { return 1 }
        return 0
    }

    /// `--cards-demo - bench [docs N] [compact] [raw] [narrow]`: times what the Cards view does with N invented
    /// documents (default 50, a page) in an off-screen window, each step with its layout and drawing, and prints a
    /// `cards-bench:` line for each: showing a result, another page, a staged change, scrolling, opening and closing
    /// cards, moving the selection, the pointer over the rows and resizing.
    private static func bench(_ args: [String]) -> Int32 {
        setvbuf(stdout, nil, _IOLBF, 0)
        TablePrefs.value.mongoTreeCompact = args.contains("compact")
        TablePrefs.value.mongoCardsRaw = args.contains("raw")
        _ = NSApplication.shared
        let n = args.firstIndex(of: "docs").flatMap { $0 + 1 < args.count ? Int(args[$0 + 1]) : nil } ?? 50
        let docs = SelfTestMongoTree.shapedDocs(n)
        let w = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: args.contains("narrow") ? 760 : 1200, height: 900), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let c = DocumentCardsController()
        w.contentView = c.scroll
        w.orderBack(nil)
        func settle() {
            w.contentView?.layoutSubtreeIfNeeded()
            w.displayIfNeeded()
            CATransaction.flush()
        }
        func time(_ work: () -> Void) -> Double {
            let t = CFAbsoluteTimeGetCurrent()
            work()
            settle()
            return (CFAbsoluteTimeGetCurrent() - t) * 1000
        }
        func report(_ name: String, _ ms: [Double]) {
            let s = ms.sorted()
            guard !s.isEmpty else { return }
            if s.count == 1 { print(String(format: "cards-bench: %@: %.1f ms", name, s[0])); return }
            let median = s[s.count / 2], p95 = s[min(s.count - 1, Int(Double(s.count) * 0.95))]
            print(String(format: "cards-bench: %@: %d steps, median %.1f ms, p95 %.1f ms, max %.1f ms, over 16.7 ms: %d, total %.0f ms",
                         name, s.count, median, p95, s.last ?? 0, s.filter { $0 > 16.7 }.count, s.reduce(0, +)))
        }
        func scrollThrough(_ name: String) {
            let clip = c.scroll.contentView
            let maxY = max(0, c.table.frame.height - clip.bounds.height)
            var ms: [Double] = [], y: CGFloat = 0
            let stepBy = 3 * (c.lineHeight + c.rowPadding)
            while y < maxY, ms.count < 400 {
                y = min(maxY, y + stepBy)
                ms.append(time { clip.scroll(to: NSPoint(x: 0, y: y)); c.scroll.reflectScrolledClipView(clip) })
            }
            report(name + " (\(Int(maxY)) pt)", ms)
            _ = time { clip.scroll(to: .zero); c.scroll.reflectScrolledClipView(clip) }
        }
        settle()
        report("show \(n) documents", [time { c.show(docs, version: 1) }])
        print("cards-bench: \(c.rows.count) rows, table \(Int(c.table.frame.width))×\(Int(c.table.frame.height)) pt")
        report("another page", [time { c.show(SelfTestMongoTree.shapedDocs(n, from: n), version: 2) }])
        report("back", [time { c.show(docs, version: 3) }])
        var marks = MongoMarks()
        marks.changed[0] = [[.key("status")]]
        report("a staged change", [time { c.show(docs, version: 3, marks: marks) }])
        report("a pin", [time { c.show(docs, version: 3, marks: marks, pins: ["status"]) }])
        _ = time { c.show(docs, version: 3) }
        scrollThrough("scroll, cards closed")
        let some = Array(c.roots.prefix(10))
        report("open a card", some.map { r in time { c.setOpen(r, true) } })
        scrollThrough("scroll, 10 cards open")
        report("select the next row", (0..<60).map { _ in time { c.move(1) } })
        let first = c.table.rows(in: c.table.visibleRect).location
        report("pointer over the rows", (first..<min(first + 30, c.rows.count)).map { r in time { c.hover(row: r) } })
        func cells() -> Int {
            var n = 0
            c.table.enumerateAvailableRowViews { _, row in if c.cell(row) != nil { n += 1 } }
            return n
        }
        c.hover(row: first + 3); settle()
        let over = cells()
        c.hover(row: -1); settle()
        print("cards-bench: rows with a cell of their own: \(over) with the pointer over one, \(cells()) with it away (10 cards open)")
        var widths: [CGFloat] = []
        var x: CGFloat = w.frame.width
        while x > 700 { x -= 20; widths.append(x) }
        widths += widths.reversed()
        report("resize, 10 cards open", widths.map { x in time { w.setContentSize(NSSize(width: x, height: 900)); RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001)) } })
        w.setContentSize(NSSize(width: args.contains("narrow") ? 760 : 1200, height: 900))
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)); settle()
        report("close a card", some.map { r in time { c.setOpen(r, false) } })
        report("open all", [time { c.expandAll() }])
        print("cards-bench: \(c.rows.count) rows, table \(Int(c.table.frame.height)) pt")
        scrollThrough("scroll, all open")
        report("a staged change, all open", [time { c.show(docs, version: 3, marks: marks) }])
        report("resize, all open", widths.map { x in time { w.setContentSize(NSSize(width: x, height: 900)); RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.001)) } })
        w.setContentSize(NSSize(width: args.contains("narrow") ? 760 : 1200, height: 900))
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)); settle()
        report("close all", [time { c.collapseAll() }])
        return 0
    }
}
