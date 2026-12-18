import AppKit

/// Window chrome scenes.
///
/// `corner`, `corner-hidden`, `corner-vertical`, `corner-vertical-hidden`: the demo connected with a table tab open,
/// tabs in a row or (`-vertical`) in a column, for the picture of the window's top-left corner (traffic lights, the
/// system sidebar toggle, the first tabs). Checks, printing `chrome: PASS|FAIL <what>`:
/// - the sidebar toggle in the title bar is no wider than tall and fits inside the title bar (it was drawn with our
///   push-button style and clipped there);
/// - a real click on it hides the sidebar (`-hidden`: the picture is taken so), and in `corner` Show or Hide Sidebar
///   (⌃⌘S, through the main menu's key equivalent) shows it again.
///
/// `settings-scroll`: Settings › General with `NIU_SETTINGS_MAX_HEIGHT=420`: the page is capped and scrolls, and
/// it scrolls to its last setting.
extension ScreenshotRunner {
    static let chromeViews: Set<String> = ["corner", "corner-hidden", "corner-vertical", "corner-vertical-hidden", "settings-scroll", "settings-heights"]

    static func chromeScene(app: AppDelegate, view: String, path: String = "") {
        setvbuf(stdout, nil, _IOLBF, 0)
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("chrome: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        func later(_ s: Double, _ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { run() } }
        }
        if view == "settings-scroll" { settingsScroll(check: check, later: later) { print("chrome: done, \(fails) failure(s)") }; return }
        if view == "settings-heights" { settingsHeights(path: path, check: check, later: later) { print("chrome: done, \(fails) failure(s)") }; return }
        let main = app.main
        if view.contains("vertical") { app.store.settings.tabLayout = "vertical" }
        guard let demo = app.store.connections.first(where: { $0.kind == .sqlite }) else { check(false, "the demo"); return }
        main.connect(demo.id)
        main.sidebarSelection = .connection(demo.id)
        var settled = false
        after({ main.workspaces[demo.id].map { $0.state == .ready && !$0.items.isEmpty } ?? false }) {
            guard let ws = main.workspaces[demo.id] else { return }
            ws.closeTabs(ws.tabs.map(\.id))
            if let o = ws.items.first(where: { $0.name == "orders" }) { ws.openTable(o) }
            later(1.2) { settled = true }
        }
        after({ settled }) {
            guard let w = app.window else { return }
            print("chrome: report \(chromeReport(w))")
            guard let toggle = sidebarToggle(in: w) else {
                check(false, "the sidebar toggle is in the title bar (buttons there: \(titlebarControls(w).map { "\(type(of: $0)) \($0.convert($0.bounds, to: nil))" }))")
                print("chrome: done, \(fails) failure(s)")
                return
            }
            let f = toggle.convert(toggle.bounds, to: nil)
            let bar = titlebarHeight(w)
            // With Glass panels on it is a bare glyph in a 39 × 36 pt item (43 in the sidebar): no circle to come out wider than tall.
            let wider: CGFloat = app.store.settings.liquidGlass ? 8 : 1
            check(f.width <= f.height + wider && f.minY >= w.contentLayoutRect.maxY - 1 && f.maxY <= w.frame.height + 0.5 && f.height <= bar + 0.5,
                  "the sidebar toggle fits in the title bar, no wider than tall (\(f.integral), title bar \(Int(bar)) pt)")
            check(f.maxX >= 230 && f.maxX <= 440, "the toggle is at the right edge of a sidebar of its standard width (ends at \(Int(f.maxX)) pt)")
            let shownBefore = !sidebarCollapsed(w)
            guard view.hasSuffix("hidden") || view == "corner" else { print("chrome: done, \(fails) failure(s)"); return }
            click(toggle, in: w)
            later(1.0) {
                check(shownBefore && sidebarCollapsed(w) && main.columnVisibility == .detailOnly, "a real click on the toggle hides the sidebar (and the model knows: \(main.columnVisibility))")
                if view.hasSuffix("hidden") {
                    // The toggle with the sidebar hidden: still in the title bar, still fitting.
                    if let t = sidebarToggle(in: w) {
                        let g = t.convert(t.bounds, to: nil)
                        check(g.width <= g.height + wider && g.height <= titlebarHeight(w) + 0.5, "hidden sidebar: the toggle still fits (\(g.integral))")
                        // The content starts past it: the tab strip (or the vertical tabs' header) is not under it.
                        check(g.maxX + 4 <= MainView.hiddenSidebarClearance, "hidden sidebar: the content starts past the toggle (toggle ends at \(Int(g.maxX)) pt, content at \(Int(MainView.hiddenSidebarClearance)) pt)")
                    } else { check(false, "hidden sidebar: the toggle is still there") }
                    print("chrome: done, \(fails) failure(s)")
                    return
                }
                if let ev = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command, .control], timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: w.windowNumber, context: nil, characters: "\u{13}", charactersIgnoringModifiers: "s",
                                             isARepeat: false, keyCode: 1) {
                    // As ScreenshotTable's keys: a background app does not offer ⌘ keys to the window itself.
                    if !w.performKeyEquivalent(with: ev) { _ = NSApp.mainMenu?.performKeyEquivalent(with: ev) }
                }
                later(1.0) {
                    check(!sidebarCollapsed(w) && main.columnVisibility == .all, "Show or Hide Sidebar (⌃⌘S) shows it again")
                    print("chrome: done, \(fails) failure(s)")
                }
            }
        }
    }

    /// The window's title bar and toolbar configuration, and the views in the title bar band (class and frame).
    @MainActor static func chromeReport(_ w: NSWindow) -> String {
        var views: [String] = []
        let top = w.contentLayoutRect.maxY
        func walk(_ v: NSView, _ depth: Int) {
            let f = v.convert(v.bounds, to: nil)
            if !v.isHiddenOrHasHiddenAncestor, f.minY >= top - 60, f.width >= 16, f.width <= 140, f.height >= 16, f.height <= 80, f.minX < 700 {
                views.append("\(depth):\(type(of: v)) \(f.integral)")
            }
            v.subviews.forEach { walk($0, depth + 1) }
        }
        if let frame = w.contentView?.superview { walk(frame, 0) }
        let items = w.toolbar?.items.map { "\($0.itemIdentifier.rawValue)\($0.view.map { " view \(type(of: $0)) \($0.convert($0.bounds, to: nil).integral)" } ?? "")" } ?? []
        return "style \(w.styleMask.rawValue) toolbarStyle \(w.toolbarStyle.rawValue) separator \(w.titlebarSeparatorStyle.rawValue) "
            + "titleVisibility \(w.titleVisibility.rawValue) transparent \(w.titlebarAppearsTransparent) "
            + "toolbar \(w.toolbar.map { "yes display \($0.displayMode.rawValue) visible \($0.isVisible)" } ?? "none") items \(items) "
            + "frame h \(Int(w.frame.height)) layout maxY \(Int(w.contentLayoutRect.maxY)) titlebar \(Int(w.frame.height - w.contentLayoutRect.maxY)) "
            + "safe top \(Int(w.contentView?.safeAreaInsets.top ?? -1)) | views \(views)"
    }

    /// The controls of the window's title bar area (outside the content view's own SwiftUI columns' bodies).
    @MainActor static func titlebarControls(_ w: NSWindow) -> [NSView] {
        guard let frame = w.contentView?.superview else { return [] }
        let top = w.contentLayoutRect.maxY
        var out: [NSView] = []
        @MainActor func walk(_ v: NSView) {
            if v is NSControl, !v.isHiddenOrHasHiddenAncestor, v.convert(v.bounds, to: nil).minY >= top - 1 { out.append(v) }
            v.subviews.forEach(walk)
        }
        walk(frame)
        return out
    }

    /// The sidebar toggle: the toolbar item SwiftUI's split view adds, else a title bar control whose action is
    /// toggleSidebar(_:) or that VoiceOver names so.
    @MainActor static func sidebarToggle(in w: NSWindow) -> NSView? {
        // SwiftUI's split view puts it in the window's toolbar as an item named "…toggleSidebar" with a hosted view.
        if let v = w.toolbar?.items.first(where: { $0.itemIdentifier.rawValue.hasSuffix("toggleSidebar") })?.view, !v.isHiddenOrHasHiddenAncestor { return v }
        // With Glass panels on it is the app's own item (`SidebarToggleItem`), the only one with a hosted view.
        if AppDelegate.shared?.store.settings.liquidGlass == true,
           let v = w.toolbar?.items.compactMap(\.view).first(where: { !$0.isHiddenOrHasHiddenAncestor }) { return v }
        let sel = #selector(NSSplitViewController.toggleSidebar(_:))
        let standard = w.standardWindowButton(.zoomButton)
        return titlebarControls(w).first { v in
            if v === standard || v === w.standardWindowButton(.closeButton) || v === w.standardWindowButton(.miniaturizeButton) { return false }
            if let c = v as? NSControl, c.action == sel { return true }
            let label = (v.accessibilityLabel() ?? "") + " " + (v.accessibilityIdentifier())
            return label.localizedCaseInsensitiveContains("sidebar")
        }
    }

    @MainActor static func titlebarHeight(_ w: NSWindow) -> CGFloat { w.frame.height - w.contentLayoutRect.maxY }

    /// Whether the split view's first pane (the sidebar) is collapsed or has no width.
    @MainActor static func sidebarCollapsed(_ w: NSWindow) -> Bool {
        var split: NSSplitView?
        @MainActor func walk(_ v: NSView) { if split == nil, let s = v as? NSSplitView, s.isVertical { split = s }; v.subviews.forEach(walk) }
        if let c = w.contentView { walk(c) }
        guard let s = split, let first = s.arrangedSubviews.first else { return false }
        return s.isSubviewCollapsed(first) || first.isHidden || first.frame.width < 1
    }

    /// A real click (down and up posted to the event queue) at the middle of `v`; the window is key-looking.
    @MainActor static func click(_ v: NSView, in w: NSWindow) {
        let p = v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let ev = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                NSApp.postEvent(ev, atStart: false)
            }
        }
    }

    /// `settings-scroll`: the General page capped at 420 pt.
    /// `settings-heights`: General, Appearance and MCP in turn. The window is never taller than on General: a longer
    /// page scrolls inside it (Appearance made the window taller before).
    @MainActor static func settingsHeights(path shot: String, check: @escaping (Bool, String) -> Void, later: @escaping (Double, @escaping @MainActor () -> Void) -> Void,
                                           done: @escaping @MainActor () -> Void) {
        var heights: [Int: CGFloat] = [:]
        func page(_ tab: Int, then: @escaping @MainActor () -> Void) {
            SettingsWindow.show(tab: tab, orderFrontOnly: true)
            later(1.2) {
                heights[tab] = SettingsWindow.current?.frame.height ?? 0
                if let w = SettingsWindow.current {
                    let name = ["general", "appearance", "mcp"][tab]
                    if !shot.isEmpty { _ = photograph(w, to: (shot as NSString).deletingPathExtension + "-\(name).png") }
                }
                then()
            }
        }
        page(0) { page(1) { page(2) { page(1) {
            let g = heights[0] ?? 0
            print("chrome: Settings window heights: General \(Int(g)), Appearance \(Int(heights[1] ?? 0)), MCP \(Int(heights[2] ?? 0)) pt (page cap \(Int(SettingsPageHeight.preferred)) pt)")
            check(g > 0 && abs((heights[1] ?? 0) - g) <= 0.5 && (heights[2] ?? .infinity) <= g + 0.5,
                  "General and Appearance keep one window height, scrolling, and MCP is no taller (\(Int(g)) pt)")
            done()
        } } } }
    }

    @MainActor static func settingsScroll(check: @escaping (Bool, String) -> Void, later: @escaping (Double, @escaping @MainActor () -> Void) -> Void,
                                          done: @escaping @MainActor () -> Void) {
        setenv("NIU_SETTINGS_MAX_HEIGHT", "420", 1)
        SettingsWindow.show(tab: 0, orderFrontOnly: true)
        later(1.5) {
            guard let w = SettingsWindow.current, let content = w.contentView else { check(false, "the Settings window"); done(); return }
            var scrolls: [NSScrollView] = []
            @MainActor func walk(_ v: NSView) { if let s = v as? NSScrollView, !s.isHiddenOrHasHiddenAncestor { scrolls.append(s) }; v.subviews.forEach(walk) }
            walk(content)
            let page = scrolls.max { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }
            let visible = page?.contentView.bounds.height ?? 0, total = page?.documentView?.frame.height ?? 0
            check(content.frame.height <= 420 + 80 && page != nil && total > visible + 40 && visible <= 421,
                  "capped at 420 pt the page scrolls (visible \(Int(visible)) of \(Int(total)) pt, window content \(Int(content.frame.height)) pt)")
            if let s = page, let doc = s.documentView {
                doc.scroll(NSPoint(x: 0, y: doc.isFlipped ? max(0, total - visible) : 0))
                later(0.5) {
                    let y = s.contentView.bounds.origin.y
                    check(abs((doc.isFlipped ? y : total - visible - y) - (total - visible)) < 2, "the last setting is reachable: scrolled to the end (\(Int(y)))")
                    done()
                }
            } else { done() }
        }
    }
}
