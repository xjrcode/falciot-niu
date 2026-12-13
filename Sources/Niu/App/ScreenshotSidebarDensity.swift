import AppKit

/// `sidebar-density`: an invented SQLite warehouse (40 tables, 6 views) in the throwaway folder, connected, its
/// Tables and Views folders open and `pick_lists` selected. At each density (Comfortable, Cosy, Compact, switched
/// through the setting, live, as Settings and the View menu do) the sidebar is measured and photographed from its top;
/// then the switches are made again while it is scrolled. Prints `sidebar-density:` lines:
/// - per density: the outline's row size style, the rows' heights, the indentation per level, and how many rows fit in
///   a 1400 pt-high list (rows drawn, summed from the top; past the last row, at the table row's height);
/// - PASS/FAIL: Compact table rows are 20–22 pt, Cosy shorter than Comfortable; each row's content fits in its row; the
///   SidebarHealth check reads the drawn rows (each with the row it stands for) at every density; a switch keeps the
///   open folders, the selection and the row at the top of the list; in Compact a section header folds and unfolds
///   its connections, and a search and its end put the list back where it was;
/// - the text of one table row at each density, darkest (light) or lightest (dark) unsaturated pixel: compared only
///   when the three shots saw the window in the same state (active or not), within 14 of lightness;
/// - with `NIU_SIDEBAR_DENSITY_FRONT=1` the window is brought to the front, and while the app really is active
///   and its window key, real clicks (posted mouse events) on the Connected header, a connection's chevron and the
///   Tables folder's chevron must fold and unfold them. Posted clicks are not acted on in a window that is not
///   really key, so otherwise they are reported as not judged (INFO), not as a failure.
/// Writes `<file>-comfortable.png`, `-cosy.png`, `-compact.png` and `-side.png` (the three sidebars side by side),
/// and quits.
extension ScreenshotRunner {
    static func sidebarDensityScene(app: AppDelegate, path: String) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let main = app.main
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("sidebar-density: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        func later(_ s: Double, _ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { run() } }
        }
        func finish() {
            print("sidebar-density: done, \(fails) failure(s)")
            app.store.connections.forEach { main.disconnect($0.id) }
            runCleanups()
            removeThrowawayFolder()
            exit(fails == 0 ? 0 : 1)
        }
        func set(_ d: SidebarDensity) { app.store.settings.sidebarDensity = d.rawValue }
        // NIU_SIDEBAR_DENSITY_FRONT=1 (a run launched in front through LaunchServices, `open`): the app
        // activates itself; the pictures, the text of the active window, and real clicks while it has the focus.
        let activate = ProcessInfo.processInfo.environment["NIU_SIDEBAR_DENSITY_FRONT"] == "1"
        let front = activate
        set(.comfortable)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("niu-shot-\(getpid())")
        let file = dir.appendingPathComponent("warehouse.sqlite").path
        guard makeWarehouse(file) else { check(false, "the invented database"); finish(); return }
        var c = ConnectionConfig()
        c.name = "Warehouse"
        c.kind = .sqlite
        c.tag = .staging
        c.filePath = file
        app.store.upsert(c)
        main.resort()
        main.connect(c.id)
        main.sidebarSelection = .connection(c.id)
        let base = (path as NSString).deletingPathExtension
        var found: [SidebarDensity: DensityMeasure] = [:]
        func top() -> SidebarSelection? {
            (main.sidebarRowsInOrder?() ?? []).first { main.sidebarRowVisible?($0) == true }
        }
        func rowCount() -> Int { main.sidebarOutline?()?.numberOfRows ?? 0 }

        // Scrolled: each switch keeps the row at the top; then, in Compact, a section folds and a search ends.
        func scrolledSwitches() {
            main.sidebarScroll?.set(CGPoint(x: 0, y: 300))
            later(0.8) {
                let first = top(), selected = main.sidebarSelection, open = main.collapsed
                set(.compact)
                later(1.2) {
                    let t1 = top()
                    set(.cosy)
                    later(1.2) {
                        let t2 = top()
                        check(first != nil && t1 == first && t2 == first,
                              "a switch keeps the row at the top of the scrolled list (\(name(first)) → compact \(name(t1)) → cosy \(name(t2)))")
                        check(main.sidebarSelection == selected && main.collapsed == open, "a switch keeps the selection and what is open")
                        set(.compact)
                        later(1.2) { compactSections() }
                    }
                }
            }
        }
        // Real clicks need a key window: a run launched in front (NIU_SIDEBAR_DENSITY_FRONT=1) makes them
        // (`frontClicks`); this one, behind other windows, folds through the model.
        func compactSections() { compactSectionsModel() }
        func compactSectionsModel() {
            let key = "env:local"
            let before = rowCount()
            main.toggle(key)
            later(0.8) {
                let folded = rowCount()
                main.toggle(key)
                later(0.8) {
                    check(folded < before && rowCount() == before, "Compact: a section header folds its connections and unfolds them (\(before) → \(folded) → \(rowCount()) rows)")
                    let place = top()
                    var outlines = 0
                    @MainActor func walk(_ v: NSView) { if v is NSOutlineView { outlines += 1 }; v.subviews.forEach(walk) }
                    if let cv = app.window?.contentView { walk(cv) }
                    print("sidebar-density: before the search: scroll \(main.sidebarScroll?.get().map { "\($0.y)" } ?? "nil"), outline views in the window \(outlines), same outline \(main.sidebarOutline?() === main.sidebarOutline?())")
                    main.search = "pick"
                    later(1.0) {
                        let searching = rowCount()
                        main.search = ""
                        later(1.2) {
                            check(searching < before && rowCount() == before && top() == place,
                                  "Compact: a search shows fewer rows and its end puts the list back (\(before) → \(searching) → \(rowCount()) rows, top \(name(place)) → \(name(top())))")
                            // At the very top: the search's end leaves it there (the list's top is above its header
                            // bar, at minus the top inset, not at 0).
                            main.sidebarScroll?.set(CGPoint(x: 0, y: -10_000))
                            later(0.8) {
                                let atTop = top()
                                main.search = "pick"
                                later(1.0) {
                                    main.search = ""
                                    later(1.2) {
                                        check(atTop != nil && top() == atTop, "a search started at the top of the list ends at the top (\(name(atTop)) → \(name(top())))")
                                        report()
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        func report() {
                            let comfortable = found[.comfortable]?.fit ?? 0
                            for d in SidebarDensity.allCases {
                                let f = found[d]?.fit ?? 0
                                print("sidebar-density: rows in a 1400 pt list: \(d.rawValue) \(f) (\(d == .comfortable ? "" : String(format: "%+.0f%%", (Double(f) / Double(max(1, comfortable)) - 1) * 100)))")
                            }
                            sideBySide(SidebarDensity.allCases.map { base + "-\($0.rawValue).png" }, width: 300, to: base + "-side.png")
                            finish()
        }
        func name(_ s: SidebarSelection?) -> String {
            guard let s else { return "none" }
            if case .item(_, let k) = s { return String(k.split(separator: "|").last ?? "") }
            return "\(s)"
        }
        // How many sidebar bodies a store change re-evaluates: one the sidebar does not read (a notice added to the
        // store's errors: the banner) should redraw none of it; a setting it reads (the density) must redraw it.
        func redrawCounts(_ then: @escaping @MainActor () -> Void) {
            let watch = MainStallWatch.shared
            let ours = !watch.running
            if ours { watch.start() }
            func bodies() -> Int { watch.sections.filter { $0.key.hasPrefix("sidebar:") }.map(\.value.count).reduce(0, +) }
            watch.clearSections()
            app.store.errors.append("An invented notice, to count redraws.")
            later(0.8) {
                let unread = bodies()
                main.banner = nil
                app.store.errors = []
                later(0.8) {
                    watch.clearSections()
                    set(.cosy)
                    later(1.2) {
                        let read = bodies()
                        print("sidebar-density: sidebar bodies evaluated: after a store change it does not read \(unread), after a density switch \(read)")
                        check(unread == 0, "a store change the sidebar does not read (errors) redraws none of it (\(unread) bodies)")
                        check(read > 0, "a setting the sidebar reads (density) still redraws it (\(read) bodies)")
                        if ours { watch.stop() }
                        set(.comfortable)
                        later(1.2) { then() }
                    }
                }
            }
        }
        // From the top: measure and photograph each density.
        func shoot(_ list: [SidebarDensity]) {
            guard let d = list.first else { compareText(); front ? frontClicks() : scrolledSwitches(); return }
            set(d)
            later(1.5) {
                guard let w = app.window else { check(false, "the window"); finish(); return }
                found[d] = measure(main, d, check: check)
                let file = base + "-\(d.rawValue).png"
                print("sidebar-density: \(d.rawValue): app active \(NSApp.isActive), key \(w.isKeyWindow), main \(w.isMainWindow)")
                found[d]?.active = NSApp.isActive && w.isKeyWindow
                _ = photograph(w, to: file)
                found[d]?.ink = ink(main, row: batches(), in: w, png: file)
                shoot(Array(list.dropFirst()))
            }
        }
        // The text of a table row ("batches", not selected) drawn alike at every density, in this window's state
        // (a run behind other windows: not active; NIU_SIDEBAR_DENSITY_FRONT=1, launched in front: active).
        func compareText() {
            let states = Set(SidebarDensity.allCases.compactMap { found[$0]?.active })
            guard states.count == 1, let active = states.first else {
                print("sidebar-density: INFO text colours not compared: the window's state changed between the pictures")
                return
            }
            let state = active ? "active" : "not active"
            let inks = SidebarDensity.allCases.map { d in (d, found[d]?.ink) }
            print("sidebar-density: text of a table row, window \(state): " + inks.map { "\($0.0.rawValue) \($0.1.map { String(format: "#%06X (L %.0f)", $0.rgb, $0.l) } ?? "none")" }.joined(separator: ", "))
            let ls = inks.compactMap { $0.1?.l }
            check(ls.count == 3 && (ls.max()! - ls.min()!) <= 14,
                  "the text of a row has the same colour at every density, window \(state) (lightness \(ls.map { String(format: "%.0f", $0) }.joined(separator: " / ")))")
        }
        // The id alone: Swift 6.3 refuses the whole configuration (a `var`) captured here.
        let connectionID = c.id
        func batches() -> SidebarSelection? {
            guard let ws = main.workspaces[connectionID], let t = ws.items.first(where: { $0.name == "batches" }) else { return nil }
            return .item(connectionID, ws.space.key("table:\(t.id)"))
        }
        // Launched in front (NIU_SIDEBAR_DENSITY_FRONT=1, through LaunchServices, so the window is key): real
        // clicks, through the application's event queue, on Compact's chevrons and section header.
        func frontClicks() {
            guard let w = app.window, let o = main.sidebarOutline?() else { check(false, "the outline"); report(); return }
            print("sidebar-density: front run: key window \(w.isKeyWindow), app active \(NSApp.isActive)")
            let connKey = "c:" + c.id.uuidString, tables = "f:" + c.id.uuidString + ":tables"
            // The chevron of the row that stands for `value` (nil: the first section header).
            func chevron(_ value: SidebarSelection?) -> NSPoint? {
                for r in 0..<o.numberOfRows {
                    guard let rv = o.rowView(atRow: r, makeIfNecessary: false), let lv = levelView(rv), lv.disclosure != nil else { continue }
                    if value == nil ? anchorValue(rv) == nil : anchorValue(rv) == value {
                        return lv.convert(NSPoint(x: CGFloat(lv.level) * SidebarDensity.compact.indentStep + SidebarDensity.compact.chevronSlot / 2,
                                                  y: lv.bounds.midY), to: nil)
                    }
                }
                return nil
            }
            func header() -> NSPoint? {
                for r in 0..<o.numberOfRows {
                    guard let rv = o.rowView(atRow: r, makeIfNecessary: false), let lv = levelView(rv), lv.level == 0 else { continue }
                    return rv.convert(NSPoint(x: rv.bounds.midX, y: rv.bounds.midY), to: nil)
                }
                return nil
            }
            func clickTwice(_ what: String, _ at: @escaping () -> NSPoint?, _ isOpen: @escaping () -> Bool, then: @escaping () -> Void) {
                main.sidebarScroll?.set(CGPoint(x: 0, y: -10_000))
                later(0.6) {
                    let n0 = rowCount(), o0 = isOpen()
                    guard let p = at() else { check(false, "Compact, real clicks: \(what) found"); then(); return }
                    var chain: [String] = []
                    var v = w.contentView?.superview?.hitTest(p)
                    while let x = v, chain.count < 6 { chain.append(String(describing: type(of: x))); v = x.superview }
                    print("sidebar-density: click on \(what) at \(p), key \(w.isKeyWindow), active \(NSApp.isActive), under it: \(chain.joined(separator: " < "))")
                    post(p, in: w)
                    later(0.8) {
                        let n1 = rowCount(), o1 = isOpen()
                        if let p2 = at() { post(p2, in: w) }
                        later(0.8) {
                            check(o0 && !o1 && n1 < n0 && isOpen() && rowCount() == n0,
                                  "Compact, a real click on \(what) folds it, another unfolds it (key window \(w.isKeyWindow), rows \(n0) → \(n1) → \(rowCount()))")
                            then()
                        }
                    }
                }
            }
            // Posted single clicks are not taken by the window of an app that is not active (a key-looking window
            // behind other apps neither, at any density): judged only while this run really has the focus.
            guard NSApp.isActive && w.isKeyWindow else {
                print("sidebar-density: INFO real clicks not judged: the system gave the focus back to another app (active \(NSApp.isActive), key \(w.isKeyWindow))")
                report(); return
            }
            main.sidebarSelection = nil
            var primed = false
            if let b = batches() {
                for r in 0..<o.numberOfRows {
                    if let rv = o.rowView(atRow: r, makeIfNecessary: false), anchorValue(rv) == b {
                        post(rv.convert(NSPoint(x: rv.bounds.minX + 60, y: rv.bounds.midY), to: nil), in: w); primed = true
                    }
                }
            }
            later(0.8) {
            check(!primed || main.sidebarSelection == batches(), "Compact, a real click on a table row selects it (\(primed ? "clicked" : "row not drawn"))")
            clickTwice("the Connected section header", header, { !main.collapsed.contains("env:connected") }) {
                clickTwice("a connection's chevron", { chevron(.connection(c.id)) }, { main.isOpen(connKey) }) {
                    clickTwice("the Tables folder's chevron", {
                        // The folder's row has no selection of its own: the row just above "aisles".
                        guard let ws = main.workspaces[c.id], let a = ws.items.first(where: { $0.name == "aisles" }) else { return nil }
                        let aisles = SidebarSelection.item(c.id, ws.space.key("table:\(a.id)"))
                        for r in 1..<max(1, o.numberOfRows) {
                            guard let rv = o.rowView(atRow: r, makeIfNecessary: false), anchorValue(rv) == aisles,
                                  let up = o.rowView(atRow: r - 1, makeIfNecessary: false), let lv = levelView(up), lv.disclosure != nil else { continue }
                            return lv.convert(NSPoint(x: CGFloat(lv.level) * SidebarDensity.compact.indentStep + SidebarDensity.compact.chevronSlot / 2,
                                                      y: lv.bounds.midY), to: nil)
                        }
                        return nil
                    }, { main.isOpen(tables) }) { report() }
                }
            }
            }
        }
        // Launched in front: the app and its window take the focus, as when someone clicks it.
        if activate {
            later(0.5) { NSApp.activate(ignoringOtherApps: true); app.window?.makeKeyAndOrderFront(nil) }
        }
        after({ (main.workspaces[c.id]?.items.count ?? 0) >= 46 }) {
            guard let ws = main.workspaces[c.id] else { return }
            ws.closeTabs(ws.tabs.map(\.id))
            if let pick = ws.items.first(where: { $0.name == "pick_lists" }) {
                main.sidebarSelection = .item(c.id, ws.space.key("table:\(pick.id)"))
            }
            later(1.0) {
                redrawCounts { shoot(SidebarDensity.allCases) }
            }
        }
        _ = found
    }

    /// The colour of a row's text in a picture of the window: the grey pixel farthest from the background (darkest in
    /// light mode, lightest in dark), among the row's unsaturated pixels (its coloured icon left out).
    struct Ink { var rgb: UInt32; var l: Double }

    private static func ink(_ main: MainModel, row: SidebarSelection?, in w: NSWindow, png: String) -> Ink? {
        guard let row, let o = main.sidebarOutline?(),
              let rep = NSBitmapImageRep(data: (try? Data(contentsOf: URL(fileURLWithPath: png))) ?? Data()) else { return nil }
        var rect: NSRect?
        for r in 0..<o.numberOfRows {
            if let rv = o.rowView(atRow: r, makeIfNecessary: false), anchorValue(rv) == row { rect = rv.convert(rv.bounds, to: nil) }
        }
        guard let rect else { return nil }
        let scale = CGFloat(rep.pixelsWide) / w.frame.width
        let dark = w.effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        var best: Ink?
        // Window coordinates grow upwards, the picture's rows downwards.
        let y0 = Int((w.frame.height - rect.maxY) * scale), y1 = Int((w.frame.height - rect.minY) * scale)
        for y in max(0, y0)..<min(rep.pixelsHigh, y1) {
            for x in max(0, Int(rect.minX * scale))..<min(rep.pixelsWide, Int(rect.maxX * scale)) {
                // In the picture's own colour space (Display P3): `colorAt` would tag the samples as generic RGB, and
                // converting those to sRGB lightens them.
                var p = [Int](repeating: 0, count: 4)
                rep.getPixel(&p, atX: x, y: y)
                var comps = [CGFloat(p[0]) / 255, CGFloat(p[1]) / 255, CGFloat(p[2]) / 255, 1]
                guard let c = NSColor(colorSpace: rep.colorSpace, components: &comps, count: 4).usingColorSpace(.sRGB) else { continue }
                let r = c.redComponent, g = c.greenComponent, b = c.blueComponent
                let mx = max(r, g, b), mn = min(r, g, b)
                guard mx - mn < 0.08 else { continue }
                let l = (0.299 * r + 0.587 * g + 0.114 * b) * 255
                if best == nil || (dark ? l > best!.l : l < best!.l) {
                    best = Ink(rgb: UInt32(r * 255) << 16 | UInt32(g * 255) << 8 | UInt32(b * 255), l: l)
                }
            }
        }
        return best
    }

    static func anchorValue(_ v: NSView) -> SidebarSelection? {
        if let a = v as? RowAnchorView, let value = a.value { return value }
        for s in v.subviews { if let f = anchorValue(s) { return f } }
        return nil
    }

    static func levelView(_ v: NSView) -> RowLevelView? {
        if let l = v as? RowLevelView { return l }
        for s in v.subviews { if let f = levelView(s) { return f } }
        return nil
    }

    /// A real click: down and up through the application's event queue, at `p` in window coordinates.
    /// A real click: down and up through the application's event queue, at `p` in window coordinates.
    static func post(_ p: NSPoint, in w: NSWindow) {
        post(.leftMouseDown, at: p, in: w)
        post(.leftMouseUp, at: p, in: w)
    }

    /// The text a drawn row shows (its accessibility labels), to name odd rows.
    static func text(in v: NSView) -> String {
        var out: [String] = []
        @MainActor func walk(_ v: NSView) {
            if let l = v.accessibilityLabel(), !l.isEmpty { out.append(l) }
            v.subviews.forEach(walk)
        }
        walk(v)
        return out.joined(separator: " ")
    }

    /// What `measure` found at one density.
    struct DensityMeasure {
        var table: CGFloat = 0
        var fit = 0
        var ink: Ink?
        /// The app active and the window key when the picture was taken.
        var active: Bool?
        /// The topmost row wholly shown.
        var top: SidebarSelection?
    }

    private static func measure(_ main: MainModel, _ d: SidebarDensity, check: (Bool, String) -> Void) -> DensityMeasure {
        var m = DensityMeasure()
        guard let o = main.sidebarOutline?() else { check(false, "\(d.rawValue): the sidebar's outline"); return m }
        o.layoutSubtreeIfNeeded()
        let rows = (0..<o.numberOfRows).map { o.rect(ofRow: $0) }
        var heights: [CGFloat: Int] = [:]
        rows.forEach { heights[$0.height, default: 0] += 1 }
        m.table = heights.max { $0.value < $1.value }?.key ?? 0
        var sum: CGFloat = 0
        for r in rows where sum + r.height <= 1400 { sum += r.height; m.fit += 1 }
        if sum + m.table <= 1400, m.table > 0 { m.fit += Int((1400 - sum) / m.table) }
        // Each row's content inside its row: nothing cut at the top or bottom.
        var cut: [String] = []
        for i in 0..<o.numberOfRows {
            guard let v = o.view(atColumn: 0, row: i, makeIfNecessary: false) else { continue }
            let rect = o.rect(ofRow: i)
            let inner = v.convert(v.bounds, to: o)
            if inner.minY < rect.minY - 0.5 || inner.maxY > rect.maxY + 0.5 { cut.append("\(i)") }
            for s in v.subviews where !s.isHidden {
                let f = s.convert(s.bounds, to: o)
                if f.height > 1 && (f.minY < rect.minY - 0.5 || f.maxY > rect.maxY + 0.5) { cut.append("\(i)/\(type(of: s))") }
            }
        }
        check(cut.isEmpty, "\(d.rawValue): every row's content fits in its row (\(cut.prefix(6).joined(separator: ", ")))")
        switch d {
        case .compact: check(m.table >= 20 && m.table <= 22, "compact: table rows are 20–22 pt (\(m.table) pt)")
        case .cosy: check(m.table < (o.rowSizeStyle == .small ? 25 : 0) && m.table >= 20, "cosy: table rows are the sidebar list's small ones (\(m.table) pt)")
        case .comfortable: break
        }
        let top = main.sidebarScroll?.get()?.y ?? 0
        m.top = main.sidebarRowVisible.flatMap { visible in
            (main.sidebarRowsInOrder?() ?? []).first { visible($0) == true }
        }
        let drawn = SidebarHealth.drawnRows(o)
        let health = SidebarHealth.findings(drawn, wanted: SidebarHealth.wanted(main))
        check(health.isEmpty && drawn.count > 0 && drawn.contains { $0.value != nil },
              "\(d.rawValue): the SidebarHealth check reads the drawn rows (\(drawn.count) of \(o.numberOfRows), \(drawn.filter { $0.value != nil }.count) with their row) and finds nothing")
        let odd = rows.indices.filter { rows[$0].height != m.table }.map { i -> String in
            let v = o.view(atColumn: 0, row: i, makeIfNecessary: false)
            return "\(i):\(rows[i].height):\(v.map { "\(type(of: $0)) \(Self.text(in: $0).prefix(30))" } ?? "-")"
        }
        print("sidebar-density: \(d.rawValue): automatic \(o.usesAutomaticRowHeights), rowHeight \(o.rowHeight), spacing \(o.intercellSpacing.height), odd rows \(odd.prefix(8))")
        print("sidebar-density: \(d.rawValue): selected \(main.sidebarSelection.map { "\($0)".suffix(24) } ?? "none")")
        print("sidebar-density: \(d.rawValue): style \(o.rowSizeStyle.rawValue), row heights \(heights.sorted { $0.key < $1.key }.map { "\($0.key) pt ×\($0.value)" }.joined(separator: ", ")), indentation \(o.indentationPerLevel) pt, scrolled \(top) pt, rows in 1400 pt \(m.fit)")
        return m
    }

    /// Pictures of the window's left `width` points, side by side, 12 pt apart (in points: the pictures may be at
    /// any scale).
    static func sideBySide(_ files: [String], width: CGFloat, to path: String) {
        let reps = files.compactMap { NSBitmapImageRep(data: (try? Data(contentsOf: URL(fileURLWithPath: $0))) ?? Data()) }
        guard let first = reps.first, reps.count == files.count, let window = NSApp.windows.first(where: { $0.isVisible && $0.frame.width > 400 }) else { return }
        // The window's size in points gives the pictures' scale.
        let scale = CGFloat(first.pixelsWide) / window.frame.width
        let height = CGFloat(first.pixelsHigh) / scale, gap: CGFloat = 12
        let total = width * CGFloat(reps.count) + gap * CGFloat(reps.count - 1)
        guard let out = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(total * scale), pixelsHigh: first.pixelsHigh,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return }
        out.size = NSSize(width: total, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: out)
        for (i, r) in reps.enumerated() {
            r.size = NSSize(width: CGFloat(r.pixelsWide) / scale, height: CGFloat(r.pixelsHigh) / scale)
            let crop = NSRect(x: 0, y: 0, width: width, height: r.size.height)
            r.draw(in: crop.offsetBy(dx: CGFloat(i) * (width + gap), dy: height - r.size.height), from: crop, operation: .copy,
                   fraction: 1, respectFlipped: false, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()
        if let png = out.representation(using: .png, properties: [:]) { try? png.write(to: URL(fileURLWithPath: path)) }
    }

    /// 40 tables and 6 views with invented warehouse names.
    static func makeWarehouse(_ file: String) -> Bool {
        let tables = ["aisles", "batches", "bins", "carriers", "cartons", "counts", "customers", "cycle_counts", "damages",
                      "docks", "drivers", "forklifts", "inbound_lines", "inbound_orders", "inventory", "invoices", "labels",
                      "locations", "lots", "manifests", "outbound_lines", "outbound_orders", "pallets", "pick_lists", "picks",
                      "products", "purchase_orders", "putaways", "receipts", "replenishments", "returns", "routes", "serials",
                      "shifts", "shipments", "stock_moves", "suppliers", "transfers", "waves", "zones"]
        var sql = tables.map { "CREATE TABLE \($0) (id INTEGER PRIMARY KEY, code TEXT, updated_at TEXT);" }
        sql += ["open_orders", "late_shipments", "stock_by_zone", "picks_per_shift", "supplier_scores", "returns_by_reason"]
            .map { "CREATE VIEW \($0) AS SELECT id, code FROM products;" }
        _ = FileManager.default.createFile(atPath: file, contents: nil)
        let d = SQLiteDriver(path: file)
        guard (try? d.connect()) != nil else { return false }
        defer { d.close() }
        return (try? d.execute(sql.joined(separator: "\n"))) != nil
    }
}
