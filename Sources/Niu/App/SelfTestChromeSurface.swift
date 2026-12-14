import AppKit
import SwiftUI

/// The chrome surface (`Theme.chromeSurface`, `chromeSurface()`), light and dark:
/// - as colours: the surface apart from the content (the grid and text fields' white, dark their near black); text,
///   the push buttons' and filter pop-ups' text at least 4.5:1 on their fills and the fills apart from the surface; the
///   bare glyphs at least 3:1; the disabled fill on the surface apart from the surface and from the enabled fill; the
///   segmented track and the focused filter row's band apart from it; the secondary captions measured on it and on white;
/// - as drawn: `TabHeader`, `BottomBar`, the table's filter bar and the Row panel's header block hosted off screen,
///   each painted with the surface (a pixel of its padding), the Row panel's fields below the header not, and the views
///   under `chromeSurface()` told they are on it (the disabled buttons' fill depends on that).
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
            let fill = rgb(S.fill, name), hover = rgb(S.hoverFill, name), btext = rgb(S.text, name)
            for (what, f) in [("fill", fill), ("fill under the pointer", hover)] {
                check(ratio(btext, f) >= 4.5, "chrome surface \(label): button and filter pop-up text on the \(what) \(String(format: "%.1f", ratio(btext, f))):1")
                check(ratio(f, surface) >= 1.1, "chrome surface \(label): the \(what) apart from the surface (\(String(format: "%.3f", ratio(f, surface))):1, at least 1.1)")
            }
            let glyph = rgb(S.glyph, name)
            check(ratio(glyph, surface) >= 3, "chrome surface \(label): bare glyph \(String(format: "%.1f", ratio(glyph, surface))):1")
            let off = rgb(S.disabledFillOnChrome, name), plain = rgb(S.disabledFill, name)
            check(ratio(off, surface) >= 1.05 && ratio(off, fill) >= 1.05,
                  "chrome surface \(label): the disabled fill apart from the surface (\(String(format: "%.3f", ratio(off, surface)))) and the enabled fill (\(String(format: "%.3f", ratio(off, fill))))")
            check(ratio(off, surface) > ratio(plain, surface),
                  "chrome surface \(label): the disabled fill on it stands out more than the plain one (\(String(format: "%.3f", ratio(plain, surface))))")
            check(ratio(rgb(S.disabledText, name), off) < 4.5, "chrome surface \(label): disabled text stays fainter than enabled text")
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
