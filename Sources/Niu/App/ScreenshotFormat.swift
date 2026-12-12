import AppKit

/// `format-keys`: a query tab of the demo with two statements, the cursor in the first; ⌘I, Undo, ⇧⌘I, Undo and ⌘I.
/// The keys are real key events handed to the window's key-equivalent handling (as ScreenshotTable does: a background
/// app does not dispatch ⌘ keys itself); Undo is the editor's undo manager (Edit › Undo needs the app in front). Prints `format: PASS|FAIL <what>` and `format: done, <n> failure(s)`;
/// the picture is the formatted statement.
extension ScreenshotRunner {
    static func formatScene(app: AppDelegate) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let main = app.main
        var fails = 0
        func check(_ ok: Bool, _ what: String) { print("format: \(ok ? "PASS" : "FAIL") \(what)"); if !ok { fails += 1 } }
        func later(_ s: Double, _ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { run() } }
        }
        guard let demo = app.store.connections.first(where: { $0.kind == .sqlite }) else { check(false, "the demo"); return }
        main.connect(demo.id)
        main.sidebarSelection = .connection(demo.id)
        var settled = false
        after({ main.workspaces[demo.id].map { $0.state == .ready && !$0.items.isEmpty } ?? false }) { later(1.2) { settled = true } }
        after({ settled }) {
            guard let ws = main.workspaces[demo.id], let w = app.window else { return }
            ws.closeTabs(ws.tabs.map(\.id))
            let first = "select o.id, c.name, o.total, case when o.total > 50 then 'large' else 'small' end as size from orders o join customers c on c.id = o.customer_id where o.status = 'paid' and o.total between 20 and 200 order by o.total desc;"
            let second = "\n\nselect count(*) from products"
            ws.openQueryTab(first + second)
            guard case .query(let m)? = ws.activeTab?.content else { check(false, "the query tab"); return }
            @MainActor func key(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags) {
                for type in [NSEvent.EventType.keyDown, .keyUp] {
                    if let ev = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: w.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars.lowercased(),
                                                 isARepeat: false, keyCode: code) {
                        // As ScreenshotTable's keys: with the app in the background AppKit does not offer ⌘ keys to the
                        // window, so the key equivalent goes the way it would (window, then the main menu).
                        if type == .keyDown, flags.contains(.command) {
                            if !w.performKeyEquivalent(with: ev) { _ = NSApp.mainMenu?.performKeyEquivalent(with: ev) }
                        } else { NSApp.postEvent(ev, atStart: false) }
                    }
                }
            }
            later(0.8) {
                guard let tv = m.editor.textView else { check(false, "the editor"); return }
                w.makeFirstResponder(tv)
                tv.setSelectedRange(NSRange(location: 10, length: 0))
                let original = tv.string
                let steps: [(String, @MainActor () -> Void, @MainActor () -> Bool)] = [
                    ("⌘I formats the statement under the cursor; the other is left alone",
                     { key(34, "i", .command) },
                     { tv.string.hasPrefix("SELECT\n  o.id,\n  c.name,") && tv.string.contains("\n  LEFT JOIN") == false && tv.string.contains("\n  JOIN customers c ON")
                         && tv.string.hasSuffix(second) && m.text == tv.string }),
                    ("Undo (Edit › Undo, ⌘Z) puts the original back in one step",
                     { tv.undoManager?.undo() },
                     { tv.string == original }),
                    ("⇧⌘I puts the statement on one line",
                     { tv.setSelectedRange(NSRange(location: 10, length: 0)); key(34, "I", [.command, .shift]) },
                     { tv.string.hasPrefix("SELECT o.id, c.name, o.total, CASE WHEN o.total > 50 THEN 'large' ELSE 'small' END AS size FROM orders o JOIN customers c")
                         && !tv.string.components(separatedBy: "\n")[0].isEmpty && tv.string.components(separatedBy: "\n").count == 3 }),
                    ("Undo again: the original",
                     { tv.undoManager?.undo() },
                     { tv.string == original }),
                    ("⌘I with a selection formats the selection only",
                     { let r = (tv.string as NSString).range(of: "select count(*) from products"); tv.setSelectedRange(r); key(34, "i", .command) },
                     { tv.string.hasPrefix(String(first.prefix(40))) && tv.string.hasSuffix("SELECT\n  count(*)\nFROM products") }),
                    ("⌘I on the first statement too",
                     { tv.setSelectedRange(NSRange(location: 10, length: 0)); key(34, "i", .command) },
                     { tv.string.hasPrefix("SELECT\n  o.id,") }),
                ]
                @MainActor func step(_ i: Int) {
                    guard i < steps.count else { print("format: done, \(fails) failure(s)"); return }
                    let (what, act, ok) = steps[i]
                    act()
                    later(0.6) {
                        check(ok(), "a real key: \(what) (\(tv.string.prefix(60).replacingOccurrences(of: "\n", with: "⏎")); note \(m.note ?? "-"); can undo \(tv.undoManager?.canUndo.description ?? "no manager"); responder \(w.firstResponder.map { String(describing: type(of: $0)) } ?? "-"))")
                        if i == 0 && !ok() {
                            m.format(compact: false, indent: "  ")
                            print("format: direct call \(tv.string.hasPrefix("SELECT") ? "formats" : "does nothing"), note \(m.note ?? "-"), range \(m.editor.currentStatementRange.map { "\($0)" } ?? "nil")")
                            tv.undoManager?.undo()
                        }
                        step(i + 1)
                    }
                }
                step(0)
            }
        }
    }
}
