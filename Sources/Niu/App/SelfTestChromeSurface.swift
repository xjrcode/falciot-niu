import AppKit
import SwiftUI

/// The chrome surface (`Theme.chromeSurface`, `chromeSurface()`), light and dark:
/// - as colours: the surface apart from the content (the grid and text fields' white, dark their near black); text,
///   the push buttons and filter pop-ups drawn as keys: their text at least 4.5:1 in every state, the fill a step apart
///   from the surface and the hairline edge clearly apart from both, rest, pointer and pressed apart, disabled a slot of
///   the surface's colour with fainter text, keys only on the surface; the bare glyphs at least 3:1; the segmented track and the focused filter row's band apart from it; the secondary captions measured on it and on white;
/// - as drawn: `TabHeader`, `BottomBar`, the table's filter bar and the Row panel's header block hosted off screen,
///   each painted with the surface (a pixel of its padding), the Row panel's fields below the header not, a push button
///   in the bottom bar drawn as a key and the same button on the content with the grey fill, and the views
///   under `chromeSurface()` told they are on it (the keys depend on that).
enum SelfTestChromeSurface {
    private static let table = "chrome_items"

    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        colours(check)
        drawn(root, check)
    }

    // MARK: colours

    /// The colour in `name`, laid over `under` when it is translucent, as sRGB 0xRRGGBB.
    private static func rgb(_ c: NSColor, _ name: NSAppearance.Name, over under: UInt32 = 0xFFFFFF) -> UInt32 {
        var out: UInt32 = 0
        NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
            guard let s = c.usingColorSpace(.sRGB) else { return }
            let a = s.alphaComponent
            func mix(_ v: CGFloat, _ shift: UInt32) -> UInt32 {
                let u = CGFloat(under >> shift & 255) / 255
                return UInt32(((v * a + u * (1 - a)) * 255).rounded()) << shift
            }
            out = mix(s.redComponent, 16) | mix(s.greenComponent, 8) | mix(s.blueComponent, 0)
        }
        return out
    }

    @MainActor
    private static func colours(_ check: (Bool, String) -> Void) {
        typealias S = SecondaryButtonStyle
        let ratio = SelfTestJSONColors.contrast
        for (name, label, content) in [(NSAppearance.Name.aqua, "light", [UInt32(0xFFFFFF)]),
                                       (.darkAqua, "dark", [UInt32(0x1C1C1C), 0x1E1E1E])] {
            let surface = rgb(Theme.nsChromeSurface, name)
            let hex = label == "light" ? Theme.chromeSurfaceHex.light : Theme.chromeSurfaceHex.dark
            check(surface == hex, "chrome surface \(label): \(String(format: "%06X", surface))")
            let field = rgb(.textBackgroundColor, name)
            for c in content + [field] {
                check(ratio(surface, c) >= 1.08, "chrome surface \(label): apart from the content \(String(format: "%06X", c)) (\(String(format: "%.3f", ratio(surface, c))):1, at least 1.08)")
            }
            let text = rgb(.labelColor, name, over: surface)
            check(ratio(text, surface) >= 4.5, "chrome surface \(label): text \(String(format: "%.1f", ratio(text, surface))):1")
            // Keys: push buttons and filter pop-ups on the surface. White on #F5F5F7 is only 1.09:1, so the hairline edge
            // carries the shape (at least 1.3:1 from the surface and from the key); the fill only has to be a step apart.
            let key = rgb(S.keyFill, name), hover = rgb(S.keyHoverFill, name), pressed = rgb(S.keyPressedFill, name)
            let edge = rgb(S.keyEdge, name), btext = rgb(S.text, name), red = rgb(S.destructiveText, name)
            func f(_ v: Double) -> String { String(format: "%.3f", v) }
            for (what, c) in [("at rest", key), ("under the pointer", hover), ("pressed", pressed)] {
                check(ratio(btext, c) >= 4.5 && ratio(red, c) >= 4.5,
                      "chrome surface \(label): key text \(what) \(String(format: "%.1f", ratio(btext, c))):1, destructive \(String(format: "%.1f", ratio(red, c))):1")
                check(ratio(edge, c) >= 1.15, "chrome surface \(label): the key's hairline apart from its fill \(what) (\(f(ratio(edge, c))):1)")
            }
            // At rest the key's fill is a step apart from the surface; under the pointer or pressed (light: greyer) the fill
            // may come near the surface: the hairline keeps the key's shape and the state is told apart from rest.
            check(ratio(key, surface) >= 1.08, "chrome surface \(label): the key at rest apart from the surface (\(f(ratio(key, surface))):1, at least 1.08)")
            check(ratio(edge, surface) >= 1.3, "chrome surface \(label): the key's hairline apart from the surface (\(f(ratio(edge, surface))):1, at least 1.3)")
            check(ratio(hover, key) >= 1.08 && ratio(pressed, key) >= 1.1 && ratio(pressed, hover) >= 1.1,
                  "chrome surface \(label): rest, pointer and pressed apart (\(f(ratio(hover, key))), \(f(ratio(pressed, key))), \(f(ratio(pressed, hover))))")
            check(rgb(S.fill(onChrome: true, enabled: true, pressed: false, hover: false), name) == key
                  && rgb(S.fill(onChrome: false, enabled: true, pressed: false, hover: false), name) == rgb(S.fill, name),
                  "chrome surface \(label): keys only on the surface, the grey fill elsewhere")
            // Disabled on the surface: a slot of the surface's own colour inside the hairline, with the disabled text.
            let slot = rgb(S.fill(onChrome: true, enabled: false, pressed: false, hover: false), name), dim = rgb(S.disabledText, name)
            check(slot == surface, "chrome surface \(label): a disabled key is a slot of the surface's colour")
            check(ratio(key, slot) >= 1.08, "chrome surface \(label): enabled and disabled keys apart (\(f(ratio(key, slot))):1)")
            check(ratio(dim, slot) < 3 && ratio(btext, key) - ratio(dim, slot) >= 4,
                  "chrome surface \(label): disabled text \(f(ratio(dim, slot))):1, clearly fainter than enabled")
            let glyph = rgb(S.glyph, name)
            check(ratio(glyph, surface) >= 3, "chrome surface \(label): bare glyph \(String(format: "%.1f", ratio(glyph, surface))):1")
            let track = rgb(Palette.segmentTrack, name)
            check(ratio(track, surface) >= 1.05, "chrome surface \(label): segmented track apart from it (\(String(format: "%.3f", ratio(track, surface)))))")
            // `Color.primary` is the label colour (its own alpha resolved over the surface), at the band's opacity.
            let focused = blend(rgb(.labelColor, name, over: surface), surface, TableFilterBar.focusedRowOpacity)
            check(ratio(focused, surface) >= 1.1, "chrome surface \(label): the focused filter row's band \(String(format: "%.3f", ratio(focused, surface))):1")
            let secondary = rgb(.secondaryLabelColor, name, over: surface), onWhite = rgb(.secondaryLabelColor, name, over: content[0])
            print("INFO chrome surface \(label): secondary captions \(String(format: "%.2f", ratio(secondary, surface))):1 on it, \(String(format: "%.2f", ratio(onWhite, content[0]))):1 on the content")
            check(ratio(secondary, surface) >= 0.9 * ratio(onWhite, content[0]), "chrome surface \(label): secondary captions keep at least 90% of their contrast on the content")
        }
    }

    /// `top` at `opacity` over `under`.
    private static func blend(_ top: UInt32, _ under: UInt32, _ opacity: Double) -> UInt32 {
        func ch(_ shift: UInt32) -> UInt32 {
            let t = Double(top >> shift & 255), u = Double(under >> shift & 255)
            return UInt32((t * opacity + u * (1 - opacity)).rounded()) << shift
        }
        return ch(16) | ch(8) | ch(0)
    }

    // MARK: drawn

    private struct Probe: View {
        let seen: (Bool) -> Void
        @Environment(\.onChromeSurface) private var on
        var body: some View { Color.clear.frame(width: 4, height: 4).onAppear { seen(on) } }
    }

    @MainActor
    private static func drawn(_ root: URL, _ check: (Bool, String) -> Void) {
        let path = root.appendingPathComponent("chrome-surface.sqlite").path
        try? FileManager.default.removeItem(atPath: path)
        guard SelfTestBackup.sqliteExec(path, "CREATE TABLE \(table) (id INTEGER PRIMARY KEY, label TEXT); INSERT INTO \(table) VALUES (1, 'Invented item');") == nil else {
            check(false, "chrome surface: the invented table made"); return
        }
        defer { try? FileManager.default.removeItem(atPath: path) }
        var c = ConnectionConfig()
        c.name = "selftest chrome surface"; c.kind = .sqlite; c.filePath = path
        let s = DBSession(config: c)
        defer { s.close() }
        let connected: Bool? = SelfTestBackup.wait(30) { (try? await s.connect()) != nil }
        guard connected == true, let d = s.sql else { check(false, "chrome surface: connected"); return }
        let m = TableTabModel(session: s, driver: d, table: TableRef(schema: nil, name: table))
        guard spin(30, until: { !m.loading && m.grid.rows.count == 1 }) else { check(false, "chrome surface: the table read"); return }
        m.addFilter(); m.addFilter()
        m.selection = IndexSet(integer: 0)

        var flag: Bool?
        _ = host(AnyView(Probe { flag = $0 }.chromeSurface()), .aqua, NSSize(width: 20, height: 20))
        check(flag == true, "chrome surface: a view under chromeSurface() is told it is on the surface")
        flag = nil
        _ = host(AnyView(Probe { flag = $0 }), .aqua, NSSize(width: 20, height: 20))
        check(flag == false, "chrome surface: a view elsewhere is not")

        for (name, label) in [(NSAppearance.Name.aqua, "light"), (.darkAqua, "dark")] {
            // The surface as this bitmap draws it (the cached display is not exactly sRGB): a plain block of it.
            let swatch = NSSize(width: 20, height: 20)
            guard let ref = host(AnyView(Theme.chromeSurface), name, swatch), let want = pixel(ref, 10, 10, swatch) else {
                check(false, "chrome surface \(label): the reference drawn"); continue
            }
            let areas: [(String, AnyView, NSSize, [(CGFloat, CGFloat, Bool)])] = [
                ("tab header", AnyView(TabHeader(title: "items", subtitle: "Table") { EmptyView() }), NSSize(width: 500, height: 60), [(3, 3, true)]),
                ("bottom bar", AnyView(BottomBar { Text(verbatim: "1 row") }), NSSize(width: 500, height: 34), [(3, 3, true)]),
                ("filter bar", AnyView(TableFilterBar(model: m)), NSSize(width: 900, height: 140), [(3, 3, true)]),
                ("Row panel", AnyView(RowDetail(model: m, shown: true)), NSSize(width: 300, height: 400), [(3, 3, true), (150, 395, false)]),
            ]
            for (what, view, size, points) in areas {
                guard let rep = host(view, name, size) else { check(false, "chrome surface \(label): \(what) drawn"); continue }
                for (x, y, on) in points {
                    let got = pixel(rep, x, y, size)
                    let close = got.map { near($0, want) } ?? false
                    check(close == on, "chrome surface \(label): \(what) at (\(Int(x)), \(Int(y))) \(on ? "on" : "off") the surface (\(got.map { String(format: "%06X", $0) } ?? "none"))")
                }
            }
            keys(name, label, check)
        }
    }

    /// One push button (an empty label, so its middle is fill) in a bottom bar, and the same button on the content: a
    /// key on the surface, the grey fill elsewhere, each compared with a block of that colour drawn the same way.
    @MainActor
    private static func keys(_ name: NSAppearance.Name, _ label: String, _ check: (Bool, String) -> Void) {
        typealias S = SecondaryButtonStyle
        let swatch = NSSize(width: 20, height: 20), size = NSSize(width: 200, height: 34)
        func block(_ c: NSColor) -> UInt32? { host(AnyView(Color(nsColor: c)), name, swatch).flatMap { pixel($0, 10, 10, swatch) } }
        func button() -> some View {
            Button {} label: { Color.clear.frame(width: 120, height: 14) }.buttonStyle(SecondaryButtonStyle())
        }
        let onSurface = AnyView(BottomBar { button(); Spacer() })
        let onContent = AnyView(HStack { button(); Spacer() }.padding(.horizontal, 12).padding(.vertical, 7).frame(maxWidth: .infinity))
        for (what, view, want) in [("on the surface", onSurface, block(S.keyFill)), ("on the content", onContent, block(S.fill))] {
            let got = host(view, name, size).flatMap { pixel($0, 70, 17, size) }
            let ok = got != nil && want != nil && near(got!, want!)
            check(ok, "chrome surface \(label): a push button \(what) drawn with \(what == "on the content" ? "the grey fill" : "the key fill") (\(got.map { String(format: "%06X", $0) } ?? "none"))")
        }
    }

    /// The view drawn in an off-screen window in `appearance`, as a bitmap of the window's content.
    @MainActor
    private static func host(_ view: AnyView, _ appearance: NSAppearance.Name, _ size: NSSize) -> NSBitmapImageRep? {
        let w = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.appearance = NSAppearance(named: appearance)
        w.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        let h = NSHostingView(rootView: view.frame(width: size.width, height: size.height, alignment: .topLeading))
        w.contentView = h
        w.orderFront(nil)
        defer { w.orderOut(nil); w.close() }
        _ = spin(0.4, until: { false })
        h.layoutSubtreeIfNeeded()
        h.displayIfNeeded()
        guard let rep = h.bitmapImageRepForCachingDisplay(in: h.bounds) else { return nil }
        h.cacheDisplay(in: h.bounds, to: rep)
        return rep
    }

    /// The pixel at (x, y) in points from the top left, as sRGB.
    private static func pixel(_ rep: NSBitmapImageRep, _ x: CGFloat, _ y: CGFloat, _ size: NSSize) -> UInt32? {
        let sx = CGFloat(rep.pixelsWide) / size.width, sy = CGFloat(rep.pixelsHigh) / size.height
        guard let c = rep.colorAt(x: Int(x * sx), y: Int(y * sy))?.usingColorSpace(.sRGB) else { return nil }
        func b(_ v: CGFloat) -> UInt32 { UInt32((v * 255).rounded()) }
        return b(c.redComponent) << 16 | b(c.greenComponent) << 8 | b(c.blueComponent)
    }

    private static func near(_ a: UInt32, _ b: UInt32) -> Bool {
        [16, 8, 0].allSatisfy { s in abs(Int(a >> UInt32(s) & 255) - Int(b >> UInt32(s) & 255)) <= 3 }
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }
}
