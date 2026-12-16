import SwiftUI
import AppKit

/// Development aid: `--cards-demo <file.png> [compact] [dark] [pins] [raw] [hover] [closed] [narrow] [marks] [scrolled]` draws the Cards view with invented documents (those of
/// the tree's self-test) in an off-screen window, the first document open, and writes the picture. No server.
@MainActor
enum CardsDemo {
    static func run(_ args: [String]) -> Int32 {
        guard let i = args.firstIndex(of: "--cards-demo"), i + 1 < args.count else { return 2 }
        let path = args[i + 1]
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
}
