import AppKit

/// `sidebar-reveal`: a long sidebar (the demo connections and about thirty invented ones, none of them opened but the
/// demo ones), scrolled to the bottom. Checks, with real double-clicks posted to the event queue, printing
/// `reveal: PASS|FAIL <what>` lines:
/// 1. a double-click on the demo database at the bottom connects it, and the sidebar scrolls to its row in Connected,
///    which stays selected (pictures `<path>-before.png` and `<path>-revealed.png`);
/// 2. a connect that does not come from the sidebar (the CSV connection, from code) does not scroll;
/// 3. a double-click on a row already in view (the CSV connection, with the list at the top) does not scroll.
extension ScreenshotRunner {
    static func sidebarRevealScene(app: AppDelegate, path: String) {
        let main = app.main
        setvbuf(stdout, nil, _IOLBF, 0)
        addFakeConnections(app)
        // As outside screenshots: connecting opens no tab (a tab would take the selection to its row).
        main.screenshot = false
        guard var demo = app.store.connections.first(where: { $0.kind == .sqlite }),
              let csv = app.store.connections.first(where: { $0.kind == .csv }) else { print("reveal: FAIL no demo connections"); return }
        // The demo database last in the list: in Production, after every invented connection.
        demo.tag = .production
        demo.name = "Zz demo shop"
        app.store.upsert(demo)
        main.resort()
        let demoRow = SidebarSelection.connection(demo.id), csvRow = SidebarSelection.connection(csv.id)
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("reveal: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }

        func outline() -> NSOutlineView? {
            guard let w = app.window else { return nil }
            var all: [NSOutlineView] = []
            func walk(_ v: NSView) { if let o = v as? NSOutlineView, !o.isHiddenOrHasHiddenAncestor { all.append(o) }; v.subviews.forEach(walk) }
            if let c = w.contentView { walk(c) }
            return all.min { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
        }
        func anchor(_ value: SidebarSelection) -> RowAnchorView? {
            guard let c = app.window?.contentView else { return nil }
            var found: RowAnchorView?
            func walk(_ v: NSView) {
                if found == nil, let a = v as? RowAnchorView, a.value == value, a.window != nil, !a.isHiddenOrHasHiddenAncestor { found = a }
                v.subviews.forEach(walk)
            }
            walk(c)
            return found
        }
        func visible(_ value: SidebarSelection) -> Bool {
            guard let a = anchor(value), let o = outline(), let scroll = o.enclosingScrollView else { return false }
            var shown = scroll.convert(scroll.bounds, to: nil)
            shown.origin.y += scroll.contentInsets.bottom
            shown.size.height -= scroll.contentInsets.top + scroll.contentInsets.bottom
            return shown.insetBy(dx: 0, dy: -1).contains(a.convert(a.bounds, to: nil))
        }
        func offset() -> CGFloat { outline()?.enclosingScrollView?.contentView.bounds.origin.y ?? -1 }
        /// A real double-click on the row: down and up, then down and up again with a click count of 2.
        func doubleClick(_ value: SidebarSelection) -> Bool {
            guard let w = app.window, let a = anchor(value) else { return false }
            let r = a.convert(a.bounds, to: nil)
            let p = NSPoint(x: r.minX + min(60, r.width / 2), y: r.midY)
            // The window stays behind other apps': it is a key-looking window (see AppDelegate), which takes them.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                MainActor.assumeIsolated {
                    post(.leftMouseDown, at: p, in: w, clicks: 1)
                    post(.leftMouseUp, at: p, in: w, clicks: 1)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
                MainActor.assumeIsolated {
                    post(.leftMouseDown, at: p, in: w, clicks: 2)
                    post(.leftMouseUp, at: p, in: w, clicks: 2)
                }
            }
            return true
        }
        func at(_ seconds: Double, _ run: @escaping () -> Void) {
            let t = Date().addingTimeInterval(seconds)
            after({ Date() >= t }, run)
        }
        func ready(_ id: UUID) -> Bool { main.workspaces[id]?.state == .ready }

        // 1. The demo database, at the bottom of the list.
        at(1.5) { if let o = outline() { o.scrollToEndOfDocument(nil); print("reveal: sidebar rows \(o.numberOfRows)") } }
        var scrollsBefore = 0
        at(2.5) {
            check(!main.isLive(demo.id) && visible(demoRow), "the demo row is in view at the bottom before the double-click")
            if let w = app.window { _ = photograph(w, to: path.replacingOccurrences(of: ".png", with: "-before.png")) }
            scrollsBefore = main.revealScrolls
            check(doubleClick(demoRow), "double-click posted on the demo row")
        }
        var readyAt: Date?
        after({ ready(demo.id) && { if readyAt == nil { readyAt = Date() }; return Date().timeIntervalSince(readyAt!) > 1.5 }() }) {
            check(main.revealScrolls > scrollsBefore, "the sidebar scrolled for it (\(main.revealScrolls - scrollsBefore) time(s))")
            check(visible(demoRow), "the demo row is in view in Connected after connecting")
            check(main.sidebarSelection == demoRow, "the demo row is the selected row")
            if let w = app.window { _ = photograph(w, to: path.replacingOccurrences(of: ".png", with: "-revealed.png")) }
            // 2. Connected from code, with the list at the bottom: no scrolling.
            outline()?.scrollToEndOfDocument(nil)
            at(0.6) {
                scrollsBefore = main.revealScrolls
                main.connect(csv.id)
                var csvReadyAt: Date?
                after({ ready(csv.id) && { if csvReadyAt == nil { csvReadyAt = Date() }; return Date().timeIntervalSince(csvReadyAt!) > 1.5 }() }) {
                    check(main.revealScrolls == scrollsBefore, "a connect not started on the sidebar does not scroll")
                    check(!visible(csvRow), "…and its row is left out of view")
                    // 3. A row already in view: the CSV connection again (disconnected), the list at the top.
                    main.disconnect(csv.id)
                    main.collapsed.insert("c:" + demo.id.uuidString)
                    at(0.5) {
                        outline()?.scrollToBeginningOfDocument(nil)
                        at(0.6) {
                            check(visible(csvRow), "the CSV row is in view before the double-click")
                            scrollsBefore = main.revealScrolls
                            let y = offset()
                            check(doubleClick(csvRow), "double-click posted on the CSV row")
                            var againAt: Date?
                            after({ ready(csv.id) && { if againAt == nil { againAt = Date() }; return Date().timeIntervalSince(againAt!) > 1.5 }() }) {
                                check(main.revealScrolls == scrollsBefore, "a row already in view: no scrolling")
                                check(offset() == y, "…the list stayed where it was (\(y) → \(offset()))")
                                check(visible(csvRow) && main.sidebarSelection == csvRow, "…and the row is in view and selected")
                                print("reveal: \(fails == 0 ? "all passed" : "\(fails) failed")")
                            }
                        }
                    }
                }
            }
        }
    }
}
