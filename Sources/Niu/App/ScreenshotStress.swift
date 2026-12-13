import AppKit

/// Development checks that drive the real event path, on the demo data:
///
/// - `sidebar-stress`: thousands of sidebar updates while its selection changes (real clicks on rows, selection set
///   by the model, search, collapsing sections, connecting and disconnecting, opening, switching and closing tabs),
///   one per run-loop turn. Prints `stress: <n>` every 100 steps and `stress: done <n>`, then quits. A crash ends the
///   process with a signal, which the calling script reports. `NIU_STRESS_STEPS` (default 3000).
/// - `click-probe-sheet`, `click-probe-settings`: in the Connect sheet or the Settings window, made key for real,
///   every control is hit-tested at its centre and the text fields, checkboxes and switches get real clicks (posted
///   mouse events). Prints `click-probe: PASS|FAIL <what>` lines and a total.
extension ScreenshotRunner {
    static let stressViews: Set<String> = ["sidebar-stress", "click-probe-sheet", "click-probe-editor", "click-probe-settings"]

    /// Runs `run` once `seconds` have passed (from when this is called).
    private static func later(_ seconds: Double, _ run: @escaping () -> Void) {
        let t = Date().addingTimeInterval(seconds)
        after({ Date() >= t }, run)
    }

    static func post(_ type: NSEvent.EventType, at p: NSPoint, in w: NSWindow, clicks: Int = 1) {
        if let ev = NSEvent.mouseEvent(with: type, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                       windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: clicks,
                                       pressure: type == .leftMouseDown ? 1 : 0) {
            NSApp.postEvent(ev, atStart: false)
        }
    }

    /// A modifier key going down or up as the window server reports it (flagsChanged): `flags` are those held after
    /// it (empty: all released). `code`: the key (59 Control, 56 Shift).
    static func postFlags(_ flags: NSEvent.ModifierFlags, code: UInt16 = 59, in w: NSWindow) {
        if let ev = NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: w.windowNumber, context: nil, characters: "", charactersIgnoringModifiers: "",
                                     isARepeat: false, keyCode: code) {
            NSApp.postEvent(ev, atStart: false)
        }
    }

    /// A real key press (down and up) posted to the event queue: the arrows and Return; with `flags`, the modifiers
    /// held (⌃Tab).
    static func postKey(_ code: UInt16, _ char: Int, in w: NSWindow, flags: NSEvent.ModifierFlags = []) {
        let c = String(UnicodeScalar(UInt32(char)).map(Character.init) ?? " ")
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let ev = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: char >= 0xF700 ? flags.union([.function, .numericPad]) : flags,
                                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber, context: nil,
                                         characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: code) {
                NSApp.postEvent(ev, atStart: false)
            }
        }
    }

    /// A real click: mouse down and up posted to the event queue, as the window server delivers them.
    /// The mouse-up goes a moment after the mouse-down, through the main queue (which also runs while a control
    /// tracks the mouse): posted together, the up can be handled before a down the gesture recognizers held back, and
    /// the control under it then waits for an up that never comes. If a control is still tracking half a second later,
    /// one more up ends it.
    static func postClick(at p: NSPoint, in w: NSWindow) {
        post(.leftMouseDown, at: p, in: w)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            MainActor.assumeIsolated { post(.leftMouseUp, at: p, in: w) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            MainActor.assumeIsolated {
                if RunLoop.current.currentMode == .eventTracking { post(.leftMouseUp, at: p, in: w) }
            }
        }
    }

    // MARK: Sidebar stress

    static func sidebarStress(app: AppDelegate) {
        let main = app.main
        setvbuf(stdout, nil, _IOLBF, 0)   // lines reach a log file even if the process dies
        let steps = ProcessInfo.processInfo.environment["NIU_STRESS_STEPS"].flatMap(Int.init) ?? 3000
        guard let demo = app.store.connections.first(where: { $0.kind == .sqlite }) else { print("stress: no demo connection"); exit(2) }
        main.connect(demo.id)
        main.sidebarSelection = .connection(demo.id)
        var rng = SystemRandomNumberGenerator()
        var done = 0
        var disconnectedAt: Int?

        func sidebarOutline(_ w: NSWindow) -> NSOutlineView? {
            var all: [NSOutlineView] = []
            @MainActor func walk(_ v: NSView) { if let o = v as? NSOutlineView, !o.isHiddenOrHasHiddenAncestor { all.append(o) }; v.subviews.forEach(walk) }
            if let c = w.contentView { walk(c) }
            return all.min { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }
        }

        func step() {
            guard let w = app.window else { return }
            let ws = main.workspaces[demo.id]
            let items = ws?.items ?? []
            switch Int.random(in: 0..<11, using: &rng) {
            case 0, 1:
                // A real click on a random visible row of the sidebar.
                if let o = sidebarOutline(w), o.numberOfRows > 0 {
                    let r = Int.random(in: 0..<o.numberOfRows, using: &rng)
                    let rect = o.rect(ofRow: r)
                    if o.visibleRect.intersects(rect) {
                        postClick(at: o.convert(NSPoint(x: min(rect.midX, 150), y: rect.midY), to: nil), in: w)
                    }
                }
            case 2:
                // The model moves the selection (as opening a tab or a link does).
                var choices: [SidebarSelection] = [.connection(demo.id)]
                if let s = ws?.spaces.first { choices += items.prefix(6).map { .item(demo.id, s.key("table:\($0.id)")) } }
                main.sidebarSelection = choices.randomElement(using: &rng)
            case 3:
                main.search = ["", "", "", "ord", "cust", "o", "zz"].randomElement(using: &rng)!
            case 4:
                main.toggle(["env:connected", "env:local", "env:development"].randomElement(using: &rng)!)
            case 5:
                if let ws, let t = items.randomElement(using: &rng) { ws.openTable(t) }
            case 6:
                if let ws, !ws.tabs.isEmpty { ws.selectTab(offset: Bool.random(using: &rng) ? 1 : -1) }
            case 7:
                if let ws, ws.tabs.count > 3, let t = ws.tabs.randomElement(using: &rng) { ws.closeTab(t.id) }
            case 8:
                if disconnectedAt == nil, done % 7 == 0, done > 0 {
                    main.disconnect(demo.id)
                    disconnectedAt = done
                }
            case 9:
                // ↑ or ↓ (the sidebar has the focus after a click on one of its rows).
                if Bool.random(using: &rng) { postKey(125, NSDownArrowFunctionKey, in: w) } else { postKey(126, NSUpArrowFunctionKey, in: w) }
            default:
                if let ws, let s = ws.spaces.randomElement(using: &rng) { main.toggle(s.key("space")) }
            }
            if let d = disconnectedAt, done - d > 25 {
                main.connect(demo.id)
                disconnectedAt = nil
            }
        }

        // One step per run-loop turn, a little apart so SwiftUI's updates and the posted clicks interleave.
        func loop() {
            later(0.004) {
                step()
                done += 1
                if done % 100 == 0 { print("stress: \(done)") }
                if done >= steps {
                    print("stress: done \(done)")
                    keys()
                    return
                }
                loop()
            }
        }
        // After the stress: a real click on a row, then ↓ and ↑ by real key presses, each checked by the selection.
        // The window becomes key only now, for these three events (the stress itself runs behind other windows when
        // NIU_SCREENSHOT_BACK=1).
        func keys() {
            main.search = ""
            main.collapsed = []
            guard let w = app.window else { print("stress: keys FAIL no window"); exit(1) }
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
            later(0.8) {
            guard let o = sidebarOutline(w), o.numberOfRows > 3 else { print("stress: keys FAIL no rows"); exit(1) }
            let rect = o.rect(ofRow: 2)
            postClick(at: o.convert(NSPoint(x: min(rect.midX, 150), y: rect.midY), to: nil), in: w)
            // Five ↓ then five ↑: each ↓ reaches a new row (or stays on the last), and the ↑ come back through the same rows.
            var seen: [SidebarSelection?] = []
            @MainActor func press(_ n: Int) {
                later(0.5) {
                    seen.append(main.sidebarSelection)
                    guard n < 10 else {
                        // ↓ at the last row stays there; ↑ then walks back through the same rows, and on above row 2
                        // when there is room.
                        func steps(_ l: ArraySlice<SidebarSelection?>) -> [SidebarSelection?] {
                            l.reduce(into: []) { out, x in if out.last != x { out.append(x) } }
                        }
                        let down = steps(seen[0...5]), up = steps(seen[5...10])
                        // A ↓ that did not move must be on the lowest row the window shows.
                        var anchors: [RowAnchorView] = []
                        @MainActor func walk(_ v: NSView) { if let a = v as? RowAnchorView, a.window != nil, !a.isHiddenOrHasHiddenAncestor { anchors.append(a) }; v.subviews.forEach(walk) }
                        if let c = w.contentView { walk(c) }
                        let lowest = anchors.min { $0.convert($0.bounds, to: nil).midY < $1.convert($1.bounds, to: nil).midY }?.value
                        let stalled = down.count < 6
                        let ok = !seen.contains(where: { $0 == nil }) && down.count >= 3 && Set(down.compactMap { $0 }).count == down.count
                            && Array(up.prefix(down.count)) == down.reversed() && (!stalled || down.last! == lowest)
                        if stalled { print("stress: keys stopped at \(down.last!.map(Self.short) ?? "nil"); lowest row shown \(lowest.map(Self.short) ?? "nil")") }
                        print("stress: keys \(ok ? "PASS" : "FAIL") ↓↓↓↓↓ then ↑↑↑↑↑ from row 2: \(seen.map { $0.map(Self.short) ?? "nil" }.joined(separator: " → "))")
                        fflush(stdout)
                        exit(ok ? 0 : 1)
                    }
                    if n < 5 { postKey(125, NSDownArrowFunctionKey, in: w) } else { postKey(126, NSUpArrowFunctionKey, in: w) }
                    press(n + 1)
                }
            }
            press(0)
            }
        }

        // Wait for the demo connection to be ready, then go.
        after({ main.workspaces[demo.id]?.state == .ready }) { loop() }
    }

    private static func short(_ s: SidebarSelection) -> String {
        switch s {
        case .connection(let id): return "connection " + id.uuidString.prefix(4)
        case .item(_, let key): return String(key.split(separator: "|").last ?? Substring(key))
        }
    }

    // MARK: Click probe

    static func clickProbe(app: AppDelegate, view: String) {
        let main = app.main
        if view == "click-probe-sheet" || view == "click-probe-editor" {
            var c = ConnectionConfig()
            c.name = "Warehouse"
            c.kind = .mysql
            c.port = DBKind.mysql.defaultPort
            c.host = "db.example.com"
            c.user = "reader"
            app.store.upsert(c)
            main.resort()
            main.sidebarSelection = .connection(c.id)
            if view == "click-probe-editor" {
                c.ssh.enabled = true
                c.ssh.host = "bastion.example.com"
                main.sheet = .editor(c, isNew: false)
            } else {
                main.sheet = .password(c)
            }
        } else {
            SettingsWindow.show(tab: 0)
        }
        later(2.5) {
            let target = view == "click-probe-settings" ? SettingsWindow.current : app.window?.attachedSheet
            guard let w = target else { print("click-probe: FAIL no window to probe"); print("click-probe: 0 passed, 1 failed"); exit(1) }
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
            later(0.6) { probe(w) }
        }
    }

    private static func probe(_ w: NSWindow) {
        var passed = 0, failed = 0
        func check(_ ok: Bool, _ what: String) {
            if ok { passed += 1 } else { failed += 1 }
            print("click-probe: \(ok ? "PASS" : "FAIL") \(what)")
        }
        print("click-probe: window key \(w.isKeyWindow), app active \(NSApp.isActive), \(String(describing: type(of: w)))")
        var controls: [NSView] = []
        @MainActor func walk(_ v: NSView) {
            if v.isHiddenOrHasHiddenAncestor { return }
            let name = String(describing: type(of: v))
            // (Overlay scrollers take clicks only while shown: not a control to probe.)
            if (v is NSControl || name.contains("Button")) && !(v is NSScroller) { controls.append(v) }
            v.subviews.forEach(walk)
        }
        if let c = w.contentView { walk(c) }
        let root = w.contentView?.superview
        var clickable: [NSView] = []
        for v in controls {
            let f = v.convert(v.bounds, to: nil)
            guard f.width > 2, f.height > 2, w.contentView?.convert(w.contentView!.bounds, to: nil).contains(NSPoint(x: f.midX, y: f.midY)) == true else { continue }
            let p = NSPoint(x: f.midX, y: f.midY)
            let hit = root?.hitTest(p)
            let ok = hit.map { $0 === v || $0.isDescendant(of: v) || v.isDescendant(of: $0) && !(v is NSTextField) } ?? false
            var chain: [String] = []
            var h = hit
            while let x = h, chain.count < 5 { chain.append(String(describing: type(of: x))); h = x.superview }
            check(ok, "hit test \(String(describing: type(of: v))) \(label(v)) at \(Int(p.x)),\(Int(p.y)) → \(chain.joined(separator: " < "))")
            if let t = v as? NSTextField, t.isEditable { clickable.append(t) }
            if let b = v as? NSButton, isCheckbox(b) { clickable.append(b) }
            if v is NSSwitch { clickable.append(v) }
        }
        // Real clicks, one at a time.
        func click(_ i: Int) {
            guard i < clickable.count else {
                later(0.3) {
                    axPhase(w, check) {
                        print("click-probe: \(passed) passed, \(failed) failed")
                        fflush(stdout)
                        exit(failed == 0 ? 0 : 1)
                    }
                }
                return
            }
            let v = clickable[i]
            let f = v.convert(v.bounds, to: nil)
            let p = NSPoint(x: v is NSTextField ? f.minX + min(20, f.width / 2) : f.midX, y: f.midY)
            let before = state(v)
            postClick(at: p, in: w)
            later(0.4) {
                let after = state(v)
                if let t = v as? NSTextField {
                    let editing = (w.firstResponder as? NSTextView).map { $0.delegate === t } ?? false
                    check(editing, "click puts the caret in text field \(label(t))")
                } else {
                    check(before != after, "click toggles \(String(describing: type(of: v))) \(label(v)) (\(before) → \(after))")
                    if before != after { postClick(at: p, in: w) }   // put it back
                }
                later(0.3) { click(i + 1) }
            }
        }
        click(0)
    }

    // MARK: Controls that are not AppKit views (SwiftUI buttons, our segmented control, toolbar tabs)

    /// One accessibility element, read through its NSAccessibility getters (KVC, so it works whatever class SwiftUI
    /// uses for it).
    private struct AXItem {
        let role: String
        let identifier: String
        let title: String
        let value: String
        let frame: NSRect   // screen coordinates
    }

    private static func axGet(_ o: NSObject, _ key: String) -> Any? {
        o.responds(to: NSSelectorFromString(key)) ? o.value(forKey: key) : nil
    }

    private static func axItems(_ w: NSWindow) -> [AXItem] {
        var out: [AXItem] = []
        func walk(_ o: NSObject, _ depth: Int) {
            guard depth < 40 else { return }
            let role = axGet(o, "accessibilityRole") as? String ?? ""
            let title = (axGet(o, "accessibilityTitle") as? String).flatMap { $0.isEmpty ? nil : $0 }
                ?? (axGet(o, "accessibilityLabel") as? String) ?? ""
            let value = axGet(o, "accessibilityValue").map { "\($0)" } ?? ""
            let frame = (axGet(o, "accessibilityFrame") as? NSValue)?.rectValue ?? .zero
            let id = axGet(o, "accessibilityIdentifier") as? String ?? ""
            if !role.isEmpty { out.append(AXItem(role: role, identifier: id, title: title, value: value, frame: frame)) }
            for c in (axGet(o, "accessibilityChildren") as? [Any]) ?? [] { if let c = c as? NSObject { walk(c, depth + 1) } }
        }
        walk(w, 0)
        return out
    }

    /// Our segmented controls (shown to accessibility as one pop-up, and not an NSPopUpButton under the pointer),
    /// the Settings toolbar tabs, and Cancel in a sheet: real clicks, each checked by its effect.
    private static func axPhase(_ w: NSWindow, _ check: @escaping (Bool, String) -> Void, done: @escaping () -> Void) {
        func windowPoint(_ r: NSRect, dx: CGFloat? = nil) -> NSPoint {
            let s = NSRect(x: r.minX, y: r.minY, width: r.width, height: r.height)
            let wr = w.convertFromScreen(s)
            return NSPoint(x: dx.map { $0 >= 0 ? wr.minX + $0 : wr.maxX + $0 } ?? wr.midX, y: wr.midY)
        }
        var steps: [(@escaping () -> Void) -> Void] = []
        let items = axItems(w)
        print("click-probe: \(items.count) accessibility elements")
        // Our segmented controls, found by their AppKit anchors (whatever accessibility shows): a real click on a segment
        // that is not chosen chooses it, and a click on the one chosen before puts it back.
        var anchors: [SegmentAnchorView] = []
        func walkAnchors(_ v: NSView) {
            if let a = v as? SegmentAnchorView, !a.isHiddenOrHasHiddenAncestor { anchors.append(a) }
            v.subviews.forEach(walkAnchors)
        }
        if let c = w.contentView { walkAnchors(c) }
        // One control = the anchors on one line, side by side.
        // Spelled out with its types: as one chain, an older compiler (Swift 6.3) gave up type-checking it.
        func frame(_ a: SegmentAnchorView) -> NSRect { a.convert(a.bounds, to: nil) }
        let byLine: [Int: [SegmentAnchorView]] = Dictionary(grouping: anchors) { (a: SegmentAnchorView) -> Int in Int(frame(a).midY.rounded()) }
        var groups: [[SegmentAnchorView]] = []
        for line in byLine.values where line.count > 1 {
            groups.append(line.sorted { (a: SegmentAnchorView, b: SegmentAnchorView) -> Bool in frame(a).minX < frame(b).minX })
        }
        print("click-probe: \(groups.count) segmented controls (by anchor)")
        for (n, g) in groups.enumerated() {
            guard let was = g.first(where: { $0.selected }), let other = g.first(where: { !$0.selected }) else { continue }
            func centre(_ a: NSView) -> NSPoint { let f = a.convert(a.bounds, to: nil); return NSPoint(x: f.midX, y: f.midY) }
            steps.append { next in
                postClick(at: centre(other), in: w)
                later(0.5) {
                    check(other.selected && !was.selected, "segmented #\(n) (\(g.count) segments): a click chooses another segment")
                    postClick(at: centre(was), in: w)
                    later(0.5) {
                        check(was.selected, "segmented #\(n): a click chooses the first one again")
                        next()
                    }
                }
            }
        }
        // Settings: every toolbar tab, by a real click, shows its pane (the window title follows the tab).
        if w.attachedSheet == nil, w.sheetParent == nil, let content = w.contentView {
            let top = content.convert(content.bounds, to: nil).maxY
            let tabs = items.filter {
                ($0.role == NSAccessibility.Role.button.rawValue || $0.role == NSAccessibility.Role.radioButton.rawValue)
                    && !$0.title.isEmpty && w.convertFromScreen($0.frame).midY > top
            }
            for t in tabs.reversed() {
                steps.append { next in
                    postClick(at: windowPoint(t.frame), in: w)
                    later(0.5) {
                        check(w.title == t.title, "toolbar tab «\(t.title)» opens its pane (window title «\(w.title)»)")
                        next()
                    }
                }
            }
        }
        // A sheet: Cancel, by a real click, closes it (found as an AppKit button, or else through accessibility).
        var cancelButton: NSButton?
        func walkButtons(_ v: NSView) {
            if let b = v as? NSButton, b.title == L("Cancel"), !b.isHiddenOrHasHiddenAncestor { cancelButton = b }
            v.subviews.forEach(walkButtons)
        }
        if let c = w.contentView { walkButtons(c) }
        let cancelPoint: NSPoint? = cancelButton.map { let f = $0.convert($0.bounds, to: nil); return NSPoint(x: f.midX, y: f.midY) }
            ?? items.first(where: { $0.role == NSAccessibility.Role.button.rawValue && $0.title == L("Cancel") }).map { windowPoint($0.frame) }
        if let parent = w.sheetParent, let cancelPoint {
            steps.append { next in
                postClick(at: cancelPoint, in: w)
                later(0.8) {
                    check(parent.attachedSheet == nil, "Cancel closes the sheet")
                    next()
                }
            }
        }
        func run(_ i: Int) {
            guard i < steps.count else { done(); return }
            let step = steps[i]
            step { later(0.2) { run(i + 1) } }
        }
        run(0)
    }

    private static func isCheckbox(_ b: NSButton) -> Bool {
        // Checkboxes and radio buttons (SwiftUI's Toggle included) show their state by their contents.
        (b.cell as? NSButtonCell)?.showsStateBy.contains(.contentsCellMask) == true
    }

    private static func state(_ v: NSView) -> Int {
        if let b = v as? NSButton { return b.state.rawValue }
        if let s = v as? NSSwitch { return s.state.rawValue }
        return 0
    }

    private static func label(_ v: NSView) -> String {
        if let b = v as? NSButton, !b.title.isEmpty { return "«\(b.title)»" }
        if let t = v as? NSTextField { return "«\(t.placeholderString ?? t.stringValue)»" }
        if let a = v.accessibilityLabel(), !a.isEmpty { return "«\(a)»" }
        return ""
    }
}
