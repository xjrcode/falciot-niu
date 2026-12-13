import AppKit

/// The title bar's double-click on the empty top band (TitleBarDoubleClick.swift), without a screen: the setting's
/// values, read from a private defaults suite (the setting itself is never written), then a window that is never
/// shown with a band marker, a button in front of it and a marker that counts only inside the title bar area. The
/// clicks are events handed to the handler directly, with the action "None" so the window never moves; the
/// `title-zoom` screenshot view checks the real layout with posted events.
enum SelfTestTitleBar {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        let values: [(String?, TitleBarAction)] = [("Maximize", .zoom), ("Fill", .zoom), ("Minimize", .minimize), ("None", .none),
                                                   (nil, .zoom), ("Something else", .zoom)]
        let wrong = values.filter { TitleBarAction.from(preference: $0.0) != $0.1 }.map { $0.0 ?? "nil" }
        check(wrong.isEmpty, "title bar: Maximize and Fill zoom, Minimize minimises, None does nothing, no value or an unknown one zooms (\(wrong))")
        let suite = "local.selftest.titlebar.\(getpid())"
        if let d = UserDefaults(suiteName: suite) {
            d.set("Minimize", forKey: TitleBarAction.preferenceKey)
            let a = TitleBarAction.current(d)
            d.set("None", forKey: TitleBarAction.preferenceKey)
            let b = TitleBarAction.current(d)
            d.removePersistentDomain(forName: suite)
            check(a == .minimize && b == .none, "title bar: the setting is read at each double-click (\(a), then \(b))")
        } else {
            check(false, "title bar: a private defaults suite")
        }

        let w = NSWindow(contentRect: NSRect(x: -5000, y: -5000, width: 600, height: 400),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        w.contentView = content
        let top = w.contentLayoutRect.maxY   // where the title bar area starts (window coordinates, from the bottom)
        // The band: the top 100 pt right of x 200, with a button in it; on the left a column marked as band only
        // inside the title bar area (a sidebar's background).
        let band = TitleBarAreaView(frame: NSRect(x: 200, y: 300, width: 400, height: 100))
        content.addSubview(band)
        let button = NSButton(frame: NSRect(x: 450, y: 316, width: 90, height: 24))
        content.addSubview(button)
        let column = TitleBarAreaView(frame: NSRect(x: 0, y: 0, width: 200, height: 400))
        column.titleBarOnly = true
        content.addSubview(column)
        defer { w.close() }

        let empty = NSPoint(x: 300, y: min(340, top - 6))
        let onButton = NSPoint(x: button.frame.midX, y: button.frame.midY)
        let columnBelow = NSPoint(x: 100, y: min(340, top - 6))
        let below = NSPoint(x: 300, y: 200)
        let titleBar = NSPoint(x: 300, y: 396)
        let close = w.standardWindowButton(.closeButton).map { $0.convert(NSPoint(x: $0.bounds.midX, y: $0.bounds.midY), to: nil) }
        func isEmpty(_ p: NSPoint) -> Bool { TitleBarDoubleClick.isEmptyBand(at: p, in: w) }
        check(top < 400 && top > 300 && empty.y < top, "title bar: the test window has a title bar area at the top (from \(top))")
        check(isEmpty(empty), "title bar: the band's empty part is empty band")
        check(!isEmpty(onButton), "title bar: a button in the band is not")
        check(!isEmpty(columnBelow), "title bar: a title-bar-only marker does not count below the title bar area")
        check(!isEmpty(below), "title bar: the content below the band is not")
        check(isEmpty(titleBar), "title bar: the window's own title bar area is")
        check(close.map { !isEmpty($0) } ?? false, "title bar: the close button is not")
        let frameView = content.superview
        let reached = [empty, onButton, columnBelow, titleBar, NSPoint(x: 100, y: 396)].filter {
            frameView?.hitTest(frameView?.convert($0, from: nil) ?? $0) is TitleBarAreaView
        }
        check(frameView != nil && reached.isEmpty, "title bar: an ordinary hit test never finds a marker (\(reached.count) points did)")

        // The double-click itself, with the action None (nothing moves; a taken double-click is still counted).
        let handler = TitleBarDoubleClick.shared
        handler.actionOverride = TitleBarAction.none
        defer { handler.actionOverride = nil }
        var time = ProcessInfo.processInfo.systemUptime
        func down(_ p: NSPoint, _ clicks: Int, sameTime: Bool = false) -> Bool {
            if !sameTime { time += 0.2 }
            guard let e = NSEvent.mouseEvent(with: .leftMouseDown, location: p, modifierFlags: [], timestamp: time, windowNumber: w.windowNumber,
                                             context: nil, eventNumber: 0, clickCount: clicks, pressure: 1) else { return true }
            return handler.mouseDown(e, in: w)
        }
        var n = handler.handled
        let used1 = down(empty, 1), used2 = down(empty, 2)
        check(!used1 && !used2 && handler.handled == n + 1 && handler.lastAction == TitleBarAction.none,
              "title bar: a double-click on empty band is taken, with None let through (\(handler.handled - n))")
        n = handler.handled
        _ = down(empty, 2, sameTime: true)
        _ = down(empty, 1, sameTime: true)
        _ = down(empty, 2, sameTime: true)
        check(handler.handled == n, "title bar: the same mouse-down coming back is not taken again")
        n = handler.handled
        _ = down(onButton, 1); _ = down(empty, 2)
        check(handler.handled == n, "title bar: a first click on a button, then a second on empty band, is not a title bar double-click")
        _ = down(empty, 1); _ = down(onButton, 2)
        check(handler.handled == n, "title bar: a first click on empty band, then a second on a button, is not either")
        _ = down(below, 1); _ = down(below, 2)
        check(handler.handled == n, "title bar: a double-click below the band is not")
    }
}
