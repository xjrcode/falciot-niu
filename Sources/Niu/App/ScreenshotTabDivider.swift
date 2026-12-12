import AppKit

/// `tab-divider`: vertical tabs, the demo table open. Hit-tests points within 4 points of the divider line (see
/// the scene for why not real drags). Prints
/// `divider: PASS|FAIL <what>` lines.
extension ScreenshotRunner {
    static func tabDividerScene(app: AppDelegate, ws: WorkspaceModel) {
        setvbuf(stdout, nil, _IOLBF, 0)
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("divider: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        func later(_ s: Double, _ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { run() } }
        }
        guard let t = ws.items.first(where: { $0.name == "orders" }) else { check(false, "the demo table"); return }
        ws.openTable(t)
        // AppKit hit-testing at points around the line: before, the grip was an overlay over the tab list's and the
        // grid's scroll views, and every point but the line's own pixel went to them. Posted drags do not reach the
        // SwiftUI drag gesture in this harness (not even on the line), so the drag itself is not driven here.
        later(1.5) {
            guard let w = app.window, let c = w.contentView, let left = contentLeft(in: w) else { check(false, "the table's grid is on screen"); return }
            let lineX = left - TabColumnDivider.grip / 2
            let y = c.bounds.height / 2
            for offset: CGFloat in [-4, -2, 0, 2, 4] {
                let p = c.convert(NSPoint(x: lineX + offset, y: y), from: nil)
                let hit = c.hitTest(p)
                var v: NSView? = hit, inScroll = false
                while let x = v { if x is NSScrollView { inScroll = true; break }; v = x.superview }
                check(hit != nil && !inScroll, "a point \(Int(offset)) pt from the divider's line is the grip's, not the tab list's or the grid's (\(hit.map { String(describing: type(of: $0)) } ?? "nothing"))")
            }
            let outside = c.convert(NSPoint(x: lineX + TabColumnDivider.grip, y: y), from: nil)
            var v: NSView? = c.hitTest(outside), inScroll = false
            while let x = v { if x is NSScrollView { inScroll = true; break }; v = x.superview }
            check(inScroll, "a point past the grip is the grid's again")
            print("divider: done, \(fails) failure(s)")
        }
    }

    /// The left edge of the table's grid (an AppKit scroll view right after the divider's grip), in window coordinates.
    private static func contentLeft(in w: NSWindow) -> CGFloat? {
        var found: NSView?
        func walk(_ v: NSView) {
            if found == nil, type(of: v) == NSScrollView.self, v.frame.width > 300, !v.isHiddenOrHasHiddenAncestor { found = v }
            v.subviews.forEach(walk)
        }
        if let c = w.contentView { walk(c) }
        return found.map { $0.convert($0.bounds, to: nil).minX }
    }
}
