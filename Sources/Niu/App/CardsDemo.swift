import SwiftUI
import AppKit

/// Development aid: `--cards-demo <file.png> [compact] [dark]` draws the Cards view with invented documents (those of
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
        let docs = SelfTestMongoTree.shapedDocs(6)
        let actions = DocumentTreeActions()
        let w = NSWindow(contentRect: NSRect(x: -4000, y: -4000, width: 1100, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: DocumentCards(docs: docs, version: 1, pins: args.contains("pins") ? ["status", "payload.count"] : [],
                                                         compact: args.contains("compact"), raw: args.contains("raw"), actions: actions)
            .background(Color(nsColor: .windowBackgroundColor)))
        w.contentView = host
        w.orderBack(nil)
        func spin(_ t: TimeInterval) { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(t)) }
        for _ in 0..<10 { spin(0.03) }
        if let c = actions.controller as? DocumentCardsController, let first = c.roots.first {
            c.outline.expandItem(first, expandChildren: true)
            if c.roots.count > 2 { c.outline.expandItem(c.roots[2]) }
            c.outline.selectRowIndexes(IndexSet(integer: 3), byExtendingSelection: false)
            if args.contains("hover") { c.hover(row: 0) }
        }
        for _ in 0..<20 { spin(0.03) }
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return 1 }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { return 1 }
        do { try png.write(to: URL(fileURLWithPath: path)) } catch { return 1 }
        return 0
    }
}
