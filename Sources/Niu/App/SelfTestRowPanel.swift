import AppKit
import SwiftUI

/// The Row panel's fields as summaries with an editor only where needed (`RowPanelLive`, `FieldSummary`):
/// - a summary is exactly as tall as its editor, for every kind of value and at three code-font sizes (the panel does
///   not jump when the pointer makes a field live);
/// - the panel open on a row of 50 columns, in a window: no field has AppKit views (text fields, menus, buttons)
///   until one is made live, and then only that one;
/// - a click on a summary (as `activate` is called by it) gives the field its editor with the focus in its text; Tab
///   and Shift-Tab move the focus to the next and previous field with a text; another row leaves no field live;
/// - VoiceOver reads each summary by the field's name and value; several rows with different values say so.
enum SelfTestRowPanel {
    static let table = "niu_test_rowpanel"

    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        heights(check)
        panel(root, check)
        // Last: measuring selectable text off screen changes how later text fields measure there.
        readOnly(check)
    }

    /// The checks that need no window: heights, looks, read-only fields.
    @MainActor
    static func offScreen(_ check: (Bool, String) -> Void) {
        heights(check)
        looks(check)
        readOnly(check)
    }

    /// A field looks the same drawn (`FieldSummary`) and live (`FieldEditor`): the pointer passing over the panel makes
    /// each field live in turn, and nothing may change colour or move. Compared pixel by pixel, off screen, in light and
    /// dark: the name line with its marks, and the value's box (its edge and fill), not the text inside it, which off
    /// screen is drawn by SwiftUI in one case and by the text field in the other (on screen the two agree).
    /// `NIU_ROWPANEL_LOOKS=<folder>` keeps the pictures.
    @MainActor
    private static func looks(_ check: (Bool, String) -> Void) {
        let keep = ProcessInfo.processInfo.environment["NIU_ROWPANEL_LOOKS"]
        func bitmap<V: View>(_ v: V, _ dark: Bool) -> NSBitmapImageRep? {
            let h = NSHostingView(rootView: v.frame(width: 252).fixedSize(horizontal: false, vertical: true).padding(4)
                .background(Color(nsColor: .windowBackgroundColor)))
            h.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            h.frame.size = h.fittingSize
            h.layoutSubtreeIfNeeded()
            guard let rep = h.bitmapImageRepForCachingDisplay(in: h.bounds) else { return nil }
            h.cacheDisplay(in: h.bounds, to: rep)
            return rep
        }
        func differing(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep) -> Int {
            guard a.pixelsWide == b.pixelsWide, a.pixelsHigh == b.pixelsHigh else { return -1 }
            // The picture is the field in 4 pt of margin; its box starts under the name line (20 pt and 4 pt apart).
            let scale = CGFloat(a.pixelsWide) / (252 + 8)
            let text = CGRect(x: (4 + 4) * scale, y: (4 + FieldEditor.headerHeight + 4 + 4) * scale,
                              width: (252 - 8) * scale, height: CGFloat(a.pixelsHigh) - (4 + FieldEditor.headerHeight + 4 + 4 + 4 + 4) * scale)
            var n = 0
            for y in 0..<a.pixelsHigh { for x in 0..<a.pixelsWide where !text.contains(CGPoint(x: x, y: y)) {
                guard let p = a.colorAt(x: x, y: y), let q = b.colorAt(x: x, y: y) else { continue }
                let d = abs(p.redComponent - q.redComponent) + abs(p.greenComponent - q.greenComponent) + abs(p.blueComponent - q.blueComponent)
                if d > 0.06 { n += 1 }
            } }
            return n
        }
        var off: [String] = []
        for dark in [false, true] {
            for (what, value) in [("one line", "invented value" as Cell), ("empty string", ""), ("NULL", nil)] {
                guard let s = bitmap(FieldSummary(name: "field", type: "text", value: value, editable: true, hasMenu: true, heightKey: nil) { _ in }, dark),
                      let e = bitmap(FieldEditor(name: "field", type: "text", value: value, isDefault: false, mixed: false, row: 0, editable: true,
                                                 choices: nil, heightKey: nil, menu: { [GridMenuItem(title: "x", action: {})] }, onChange: { _ in }), dark)
                else { off.append("\(what): no picture"); continue }
                if let keep {
                    let name = "\(dark ? "dark" : "light")-\(what.replacingOccurrences(of: " ", with: "-"))"
                    try? s.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: keep).appendingPathComponent(name + "-summary.png"))
                    try? e.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: keep).appendingPathComponent(name + "-editor.png"))
                }
                let n = differing(s, e)
                if n != 0 { off.append("\(dark ? "dark" : "light") \(what): \(n < 0 ? "other size" : "\(n) pixels")") }
            }
        }
        check(off.isEmpty, "row panel: a field looks the same live as drawn (\(off.isEmpty ? "light and dark" : off.joined(separator: "; ")))")
    }

    /// The Row panel of a read-only result (a query's, Global SQL's): a field's editor shows its value as selectable
    /// text, as tall as the field drawn before it is live.
    @MainActor
    private static func readOnly(_ check: (Bool, String) -> Void) {
        // The Row panel of a read-only result: a field's editor shows its value as selectable text (a disabled text
        // field would let nothing be selected), as tall as the field drawn before it is live.
        func height<V: View>(_ v: V) -> CGFloat {
            NSHostingView(rootView: v.frame(width: 252).fixedSize(horizontal: false, vertical: true)).fittingSize.height
        }
        var off: [String] = []
        // Short values only: a line break or a long text goes to the tall field (`TallValueField`), the same editor
        // as an editable field's, whose heights `heights` checks; its content height is measured asynchronously, so
        // off screen it depends on what was measured before.
        for value: Cell in ["invented value", String(repeating: "invented ", count: 12), "", nil] {
            let summary = height(FieldSummary(name: "field", type: "text", value: value, editable: false) { _ in })
            let editor = height(FieldEditor(name: "field", type: "text", value: value, isDefault: false, mixed: false, row: 0, editable: false,
                                            choices: nil, heightKey: nil, menu: { [] }, onChange: { _ in }))
            if abs(summary - editor) > 0.5 { off.append(String(format: "%@ %.1f vs %.1f", (value ?? "NULL").prefix(12).description, summary, editor)) }
        }
        check(off.isEmpty, "row panel: a read-only field's selectable text is as tall as its summary (\(off))")
    }

    // MARK: Heights

    @MainActor
    private static func heights(_ check: (Bool, String) -> Void) {
        let width: CGFloat = 252
        func height<V: View>(_ v: V) -> CGFloat {
            let h = NSHostingView(rootView: v.frame(width: width).fixedSize(horizontal: false, vertical: true))
            return h.fittingSize.height
        }
        let json = "{\n  \"a\": 1,\n  \"b\": [true, null, \"x\"],\n  \"c\": {\"d\": 2.5}\n}"
        let cases: [(String, String, Cell, Bool, Bool, [ValueChoice]?)] = [
            ("empty string", "text", "", false, false, nil),
            ("one line", "text", "invented value", false, false, nil),
            ("three lines", "text", "first\nsecond\nthird", false, false, nil),
            ("a long line that wraps", "text", String(repeating: "invented words ", count: 30), false, false, nil),
            ("twelve lines (over the 8-line cap)", "text", (1...12).map { "line \($0)" }.joined(separator: "\n"), false, false, nil),
            ("NULL", "text", nil, false, false, nil),
            ("DEFAULT", "integer", "7", true, false, nil),
            ("Multiple values", "text", nil, false, true, nil),
            ("a value list", "status", "open", false, false, [ValueChoice(title: "open", value: "open", kind: .value), ValueChoice(title: "shut", value: "shut", kind: .value)]),
            ("JSON", "jsonb", json, false, false, nil),
        ]
        let saved = (CodeFont.setting(.table), CodeFont.setting(.code))
        defer { CodeFont.apply(table: saved.0, code: saved.1) }
        // SF Mono at three sizes, and the proportional system font (SF Pro) in a light face.
        let fonts = [11.0, 13.0, 16.0].map { FontSetting(family: "", face: "", size: $0) }
            + [FontSetting(family: CodeFont.systemFamily, face: "light", size: 14)]
        for font in fonts {
            let size = font.size
            // The Code font set far from the tables' one: the editor of a field must follow the tables' font.
            CodeFont.apply(table: font, code: FontSetting(family: "", face: "", size: 22))
            var off: [String] = []
            for (what, type, value, isDefault, mixed, choices) in cases {
                let summary = height(FieldSummary(name: "field", type: type, value: value, isDefault: isDefault, mixed: mixed, editable: true,
                                                  choices: choices, hasMenu: true, heightKey: nil) { _ in })
                let editor = height(FieldEditor(name: "field", type: type, value: value, isDefault: isDefault, mixed: mixed, row: 0, editable: true,
                                                choices: choices, heightKey: nil, menu: { [GridMenuItem(title: "x", action: {})] }, onChange: { _ in }))
                if abs(summary - editor) > 0.5 { off.append(String(format: "%@ %.1f vs %.1f", what, summary, editor)) }
            }
            check(off.isEmpty, "row panel: a field's summary is as tall as its editor, tables' font \(font.family.isEmpty ? "SF Mono" : "SF Pro \(font.face)") \(Int(size)) pt (\(off.isEmpty ? "\(cases.count) kinds of value" : off.joined(separator: "; ")))")
        }
    }

    // MARK: The panel in a window

    @MainActor
    private static func panel(_ root: URL, _ check: (Bool, String) -> Void) {
        let path = root.appendingPathComponent("rowpanel.sqlite").path
        try? FileManager.default.removeItem(atPath: path)
        let columns = (1...49).map { "c\($0) TEXT" }.joined(separator: ", ")
        let values = { (row: Int) in (1...49).map { $0 % 7 == 0 ? "NULL" : "'invented \(row)-\($0)'" }.joined(separator: ", ") }
        guard SelfTestBackup.sqliteExec(path, "CREATE TABLE \(table) (id INTEGER PRIMARY KEY, \(columns)); "
                                        + (1...3).map { "INSERT INTO \(table) VALUES (\($0), \(values($0)));" }.joined()) == nil else {
            check(false, "row panel: a 50-column table made"); return
        }
        defer { try? FileManager.default.removeItem(atPath: path) }
        var c = ConnectionConfig()
        c.name = "selftest row panel"; c.kind = .sqlite; c.filePath = path
        let s = DBSession(config: c)
        defer { s.close() }
        let connected: Bool? = SelfTestBackup.wait(30) { (try? await s.connect()) != nil }
        guard connected == true, let d = s.sql else { check(false, "row panel: connected"); return }
        let m = TableTabModel(session: s, driver: d, table: TableRef(schema: nil, name: table))
        guard spin(30, until: { !m.loading && m.grid.rows.count == 3 }) else { check(false, "row panel: rows read (\(m.error ?? "timed out"))"); return }
        m.selection = IndexSet(integer: 0)
        m.showDetail = true

        let host = NSHostingView(rootView: RowDetail(model: m).frame(width: 280, height: 900))
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 280, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = host
        defer { w.close() }
        func settle(_ seconds: Double = 0.3) {
            _ = spin(seconds, until: { false })
            host.layoutSubtreeIfNeeded()
            host.displayIfNeeded()
        }
        settle(0.6)
        /// The fields' list as it is now (another selection can make another one).
        func fieldsDoc() -> NSView? {
            descendants(host).compactMap { $0 as? NSScrollView }.max { $0.frame.height < $1.frame.height }?.documentView
        }
        guard let doc = fieldsDoc() else { check(false, "row panel: the panel's scroll view"); return }
        /// AppKit controls in the fields (the panel's own search field is above them, outside the scroll view).
        func controls() -> [NSView] {
            fieldsDoc().map { descendants($0).filter { $0 is NSTextField || $0 is NSTextView || $0 is NSButton || $0 is NSPopUpButton } } ?? []
        }
        let fieldsShown = doc.frame.height > 2000
        check(fieldsShown && controls().isEmpty,
              "row panel: 50 fields drawn without any AppKit control in them (\(controls().count) controls; content \(Int(doc.frame.height)) pt)")

        // A click on a summary: that field gets its editor, focused in its text; only that field has controls.
        guard let live = liveState(host) else { check(false, "row panel: its live-field state"); return }
        let c3 = m.grid.columns.firstIndex { $0.name == "c3" } ?? 3
        live.activate(c3, .typeText)
        settle(0.5)
        let editing = (w.firstResponder as? NSTextView)?.string
        check(live.isLive(c3) && editing == "invented 1-3" && !controls().isEmpty && controls().count <= 4,
              "row panel: a clicked field gets its editor with the focus in its text (\(editing ?? "no text has the focus"); \(controls().count) controls)")

        // Tab and Shift-Tab: the next and previous fields with a text (c7 is NULL: no text, skipped from c6).
        func key(_ shift: Bool) {
            guard let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: shift ? .shift : [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: w.windowNumber, context: nil, characters: "\t", charactersIgnoringModifiers: "\t",
                                           isARepeat: false, keyCode: 48) else { return }
            w.sendEvent(e)
            settle(0.4)
        }
        key(false)
        let afterTab = (w.firstResponder as? NSTextView)?.string
        key(true)
        let afterBack = (w.firstResponder as? NSTextView)?.string
        live.activate(m.grid.columns.firstIndex { $0.name == "c6" } ?? 6, .typeText)
        settle(0.5)
        key(false)
        let overNull = (w.firstResponder as? NSTextView)?.string
        check(afterTab == "invented 1-4" && afterBack == "invented 1-3" && overNull == "invented 1-8",
              "row panel: Tab and Shift-Tab move between the fields' texts, a NULL field skipped (\(afterTab ?? "-"), \(afterBack ?? "-"), from c6: \(overNull ?? "-"))")

        // Another row: no field stays live.
        m.selection = IndexSet(integer: 1)
        settle(0.5)
        check(!(0..<m.grid.columns.count).contains(where: { live.isLive($0) }) && controls().isEmpty,
              "row panel: another row leaves no field live (\(controls().count) controls)")

        // VoiceOver: what each summary gives as its value (the element's label is the field's name), and, when SwiftUI
        // makes accessibility elements in this process, the elements themselves.
        let r1 = 1
        let c2i = m.grid.columns.firstIndex { $0.name == "c2" } ?? 2, c7i = m.grid.columns.firstIndex { $0.name == "c7" } ?? 7
        let spoken = [FieldSummary.spoken(value: m.grid.rows[r1][c2i], isDefault: false, mixed: false, isBoolean: false),
                      FieldSummary.spoken(value: m.grid.rows[r1][c7i], isDefault: false, mixed: false, isBoolean: false),
                      FieldSummary.spoken(value: "", isDefault: false, mixed: false, isBoolean: false),
                      FieldSummary.spoken(value: "5", isDefault: true, mixed: false, isBoolean: false),
                      FieldSummary.spoken(value: nil, isDefault: false, mixed: true, isBoolean: false)]
        check(spoken == ["invented 2-2", "NULL", L("empty string"), "DEFAULT", L("Multiple values")],
              "row panel: a summary's spoken value is the value, NULL, empty string, DEFAULT or Multiple values (\(spoken))")
        // SwiftUI makes its elements for a window that is ordered in: this one is, away from every screen.
        w.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        w.orderFrontRegardless()
        settle(0.5)
        let elements = accessibilityElements(w)
        if elements.isEmpty {
            print("NOTE row panel: SwiftUI made no accessibility elements in this process; what VoiceOver reads in the panel is not checked here")
        } else {
            let c2 = elements.first { $0.label == "c2" }, c7 = elements.first { $0.label == "c7" }
            check(c2?.value == "invented 2-2" && c7?.value == "NULL",
                  "row panel: VoiceOver reads a field by its name and value (c2: \(c2?.value ?? "not found"), c7: \(c7?.value ?? "not found"))")
        }

        // Several rows with different values in a column: the bulk list, still without controls.
        m.selection = IndexSet([0, 1])
        settle(0.6)
        let bulk = RowDetail.bulkRows(m)
        let bv = RowDetail.bulkValue(m, rows: bulk.shown, col: c2i)
        check(bv == .mixed && controls().isEmpty && (fieldsDoc()?.frame.height ?? 0) > 2000 && fieldsDoc() !== doc,
              "row panel: two rows with different values: Multiple values, 50 fields drawn without controls (\(controls().count) controls)")
        w.orderOut(nil)
    }

    // MARK: Helpers

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }

    @MainActor
    private static func descendants(_ v: NSView) -> [NSView] { v.subviews + v.subviews.flatMap { descendants($0) } }

    /// The panel's `RowPanelLive`, found through the summaries' state (the test drives it as clicks and the pointer do).
    @MainActor
    private static func liveState(_ host: NSView) -> RowPanelLive? { RowPanelLive.lastMade }

    /// The labelled accessibility elements under `root`, read through their NSAccessibility getters (KVC, so it works
    /// whatever class SwiftUI uses for them).
    @MainActor
    private static func accessibilityElements(_ root: NSObject) -> [(label: String, value: String)] {
        func get(_ o: NSObject, _ key: String) -> Any? { o.responds(to: NSSelectorFromString(key)) ? o.value(forKey: key) : nil }
        var out: [(String, String)] = []
        func walk(_ o: NSObject, _ depth: Int) {
            guard depth < 40, out.count < 2000 else { return }
            let label = (get(o, "accessibilityLabel") as? String) ?? ""
            if !label.isEmpty { out.append((label, get(o, "accessibilityValue").map { "\($0)" } ?? "")) }
            for c in (get(o, "accessibilityChildren") as? [Any]) ?? [] { if let c = c as? NSObject { walk(c, depth + 1) } }
        }
        walk(root, 0)
        return out
    }
}
