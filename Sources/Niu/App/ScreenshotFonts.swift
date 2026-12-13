import AppKit

/// Screenshot views of the font settings and the default table font:
/// - `settings-font-family`: Settings › Appearance with the Tables and fields family list open (the family in use
///   ticked, highlighted and scrolled to).
/// - `settings-font-face`: the same page with the Tables and fields face pop-up open on the face in use. A menu is a
///   window of its own that the window capture leaves out, so the scene photographs it while the menu tracks: the
///   Settings window and the menu's windows, each with `screencapture -l`, drawn where they sit on screen.
/// - `grid-numbers`: a query whose amounts mix narrow and wide digits, in the default Tables and fields font, for
///   numbers right-aligned digit under digit.
/// - `grid-number-alignment`: the demo's `orders` table (integer and real columns, text beside them) opened with the
///   numbers left-aligned, then NIU_NUMBER_ALIGNMENT (right, center or left) set as Settings sets it, while the tab is
///   open: the picture shows the tab drawn again with it, without reopening it.
/// The Settings page is scrolled as `settings-fonts` does (NIU_SETTINGS_SCROLL points, else to its end).
extension ScreenshotRunner {
    static let fontViews: Set<String> = ["settings-font-family", "settings-font-face", "grid-numbers", "grid-number-alignment"]

    /// NIU_FONT_FAMILY=<family> (and NIU_FONT_FACE) set the Tables and fields font; NIU_FONT_TABULAR=1 turns its
    /// fixed-width digits on; NIU_NUMBER_ALIGNMENT=right|center|left its number alignment (not in
    /// `grid-number-alignment`, which sets it later). For these scenes and `settings-fonts`.
    static func applyFontEnvironment(app: AppDelegate) {
        let env = ProcessInfo.processInfo.environment
        if let family = env["NIU_FONT_FAMILY"] {
            app.store.settings.tableFontFamily = family
            app.store.settings.tableFontFace = env["NIU_FONT_FACE"] ?? ""
        }
        if env["NIU_FONT_TABULAR"] == "1" { app.store.settings.tableFontTabularDigits = true }
        if let a = env["NIU_NUMBER_ALIGNMENT"], ScreenshotRunner.currentView != "grid-number-alignment" { app.store.settings.tableNumberAlignment = a }
        CodeFont.apply(table: app.store.settings.tableFont, code: app.store.settings.codeFont)
    }

    /// The scene being set up (`applyFontEnvironment` leaves the alignment to `grid-number-alignment`).
    static var currentView = ""

    static func fontScene(app: AppDelegate, view: String, path: String) -> (target: @MainActor () -> NSWindow?, frames: Int) {
        currentView = view
        applyFontEnvironment(app: app)
        if view == "grid-number-alignment" {
            let main = app.main
            if let d = app.store.connections.first(where: { $0.kind == .sqlite }) { main.connect(d.id); main.sidebarSelection = .connection(d.id) }
            var opened: Date?
            after({ main.selectedWorkspace.map { $0.state == .ready && !$0.items.isEmpty } ?? false }) {
                guard let ws = main.selectedWorkspace, let t = ws.items.first(where: { $0.name == "orders" }) else { print("screenshot: no orders table"); return }
                ws.openTable(t)
                opened = Date()
            }
            // As Settings does it: the settings change, the app applies them, the open tab is drawn again.
            after({ opened.map { Date().timeIntervalSince($0) > 2 } ?? false }) {
                let a = ProcessInfo.processInfo.environment["NIU_NUMBER_ALIGNMENT"] ?? "right"
                app.store.settings.tableNumberAlignment = a
                print("screenshot: number alignment set to \(a) with the tab open (applied: \(CodeFont.numberAlignment.rawValue) after the change is observed)")
            }
            return ({ app.window }, 480)
        }
        if view == "grid-numbers" {
            let main = app.main
            if let d = app.store.connections.first(where: { $0.kind == .sqlite }) { main.connect(d.id); main.sidebarSelection = .connection(d.id) }
            after({ main.selectedWorkspace?.state == .ready && main.selectedWorkspace?.activeTab != nil }) {
                guard let ws = main.selectedWorkspace else { return }
                // Amounts of the same length made of narrow and wide digits (1 and 8 differ most in a proportional
                // font): with fixed-width digits they end in one column, without them they do not.
                ws.openQueryTab("""
                -- Takings per shop
                SELECT 'Girona' AS shop, 1111.11 AS takings, 111 AS orders
                UNION ALL SELECT 'Lleida', 8888.88, 888
                UNION ALL SELECT 'Reus', 1017.25, 101
                UNION ALL SELECT 'Vic', 4096.25, 409
                UNION ALL SELECT 'Manresa', 7171.71, 717;
                """)
                if case .query(let m)? = ws.activeTab?.content { m.run(all: false) }
            }
            return ({ app.window }, 480)
        }
        if view == "settings-font-family" { CodeFontPicker.screenshotOpens = .table }
        SettingsWindow.show(tab: 1, orderFrontOnly: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { scrollSettings() }
        if view == "settings-font-face" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) { openFacePopUp(path: path) }
            return ({ SettingsWindow.current }, 10_000_000)   // ends from inside the menu's tracking
        }
        return ({ SettingsWindow.current }, 330)
    }

    /// The Tables and fields face pop-up (the topmost pop-up whose items are the system font's weights), opened; a
    /// timer that runs while the menu tracks photographs it, then quits.
    private static func openFacePopUp(path: String) {
        guard let window = SettingsWindow.current, let content = window.contentView else { print("screenshot: no Settings window"); exit(1) }
        let medium = L("Medium (font weight)")
        var popUps: [NSPopUpButton] = []
        @MainActor func walk(_ v: NSView) { if let p = v as? NSPopUpButton { popUps.append(p) }; v.subviews.forEach(walk) }
        walk(content)
        let faces = popUps.filter { $0.itemTitles.contains(medium) || $0.itemTitles.contains(L("Regular (font weight)")) }
        guard let face = faces.max(by: { $0.convert($0.bounds, to: nil).midY < $1.convert($1.bounds, to: nil).midY }) else {
            print("screenshot: no face pop-up among \(popUps.count) pop-ups"); exit(1)
        }
        print("screenshot: face pop-up shows \"\(face.titleOfSelectedItem ?? "")\", \(Int(face.frame.width)) pt wide")
        let timer = Timer(timeInterval: 1.2, repeats: false) { _ in
            MainActor.assumeIsolated {
                let ok = photographWithMenus(window, to: path)
                print("screenshot: ticked \(face.menu?.items.filter { $0.state == .on }.map(\.title) ?? [])")
                face.menu?.cancelTracking()
                runCleanups()
                removeThrowawayFolder()
                exit(ok ? 0 : 1)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        face.performClick(nil)
    }

    /// `window` and this app's menu windows on screen, each captured on its own and drawn where it sits, on a canvas
    /// that holds them all (a menu can reach past the window's edges).
    private static func photographWithMenus(_ window: NSWindow, to path: String) -> Bool {
        let list = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
        let mine = list.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == getpid() }
        func bounds(_ w: [String: Any]) -> CGRect? {
            (w[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0 as CFDictionary) }
        }
        guard let base = mine.first(where: { ($0[kCGWindowNumber as String] as? Int) == window.windowNumber }), let baseRect = bounds(base) else { return false }
        let menus = mine.filter { ($0[kCGWindowLayer as String] as? Int ?? 0) > 0 && ($0[kCGWindowNumber as String] as? Int) != window.windowNumber }
        print("screenshot: \(menus.count) menu window(s)")
        var parts: [(number: Int, rect: CGRect)] = [(window.windowNumber, baseRect)]
        for m in menus { if let n = m[kCGWindowNumber as String] as? Int, let r = bounds(m) { parts.append((n, r)) } }
        let canvas = parts.reduce(baseRect) { $0.union($1.rect) }
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        var images: [(NSBitmapImageRep, CGRect)] = []
        for (i, p) in parts.enumerated() {
            let tmp = dir.appendingPathComponent("capture-menu-\(getpid())-\(i).png").path
            defer { try? FileManager.default.removeItem(atPath: tmp) }
            guard screencapture(p.number, to: tmp), let img = NSBitmapImageRep(data: (try? Data(contentsOf: URL(fileURLWithPath: tmp))) ?? Data()) else { continue }
            // While a pop-up's menu is open, screencapture -l returns the window and its menu together (the union of
            // their bounds, nothing of other apps): that is the photograph.
            if i > 0, abs(CGFloat(img.pixelsWide) / CGFloat(img.pixelsHigh) - canvas.width / canvas.height) < 0.01,
               abs(CGFloat(img.pixelsWide) / canvas.width - CGFloat(images.first?.0.pixelsWide ?? img.pixelsWide) / canvas.width) < 0.01,
               let png = img.representation(using: .png, properties: [:]) {
                print("screenshot: the menu's capture holds the window and the menu")
                do { try png.write(to: URL(fileURLWithPath: path)); return true } catch { return false }
            }
            images.append((img, p.rect))
        }
        guard let first = images.first else { return false }
        let scale = CGFloat(first.0.pixelsWide) / baseRect.width
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(canvas.width * scale), pixelsHigh: Int(canvas.height * scale),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return false }
        rep.size = canvas.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        for (img, r) in images {
            // Window bounds are top-left based; the canvas draws bottom-up.
            let rect = NSRect(x: r.minX - canvas.minX, y: canvas.maxY - r.maxY, width: r.width, height: r.height)
            img.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return false }
        do { try png.write(to: URL(fileURLWithPath: path)); return true } catch { return false }
    }
}
