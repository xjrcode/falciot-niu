import AppKit

/// Screenshot scenes for the query log, Review Changes and SQL completion, on the demo SQLite database.
///
/// `completion` also checks the editor's completion for real: it sends key and mouse events to the windows (as typing
/// and clicking do) and prints `completion-check: <name> ok|FAILED (...)` lines, then leaves the list open for the
/// picture.
extension ScreenshotRunner {
    static func featureScene(_ view: String, _ ws: WorkspaceModel) {
        switch view {
        case "log": logScene(ws)
        case "pending", "pending-failed": pendingScene(ws, fail: view == "pending-failed")
        case "completion": completionScene(ws)
        default: break
        }
    }

    private static func table(_ ws: WorkspaceModel, _ name: String) -> TableTabModel? {
        guard let t = ws.items.first(where: { $0.name == name }) else { return nil }
        ws.openTable(t)
        if case .table(let m)? = ws.activeTab?.content { return m }
        return nil
    }

    private static func loaded(_ m: TableTabModel?) -> Bool { m.map { !$0.loading && !$0.grid.rows.isEmpty } ?? true }

    private static func col(_ m: TableTabModel, _ name: String) -> Int { m.grid.columns.firstIndex { $0.name == name } ?? 0 }

    // MARK: log

    private static func logScene(_ ws: WorkspaceModel) {
        guard let d = ws.session.sql, let orders = table(ws, "orders") else { return }
        after({ loaded(orders) }) {
            orders.edit(row: 0, col: col(orders, "status"), value: "shipped")
            orders.edit(row: 2, col: col(orders, "total"), value: "54.90")
            ws.applyPending()
            Task {
                for sql in ["SELECT COUNT(*) FROM orders WHERE status = 'paid'",
                            "SELECT name, city FROM customers WHERE city = 'Barcelona' ORDER BY name",
                            "ALTER USER reporting WITH PASSWORD 'correct-horse-battery'",
                            "UPDATE products SET stock = stock - 1 WHERE id = 3"] {
                    _ = try? await ws.session.perform(origin: .user) { try d.execute(sql) }
                }
            }
            ws.logHeight = 330
            ws.showLog = true
        }
    }

    // MARK: pending

    private static func pendingScene(_ ws: WorkspaceModel, fail: Bool) {
        guard let orders = table(ws, "orders") else { return }
        after({ loaded(orders) }) {
            orders.edit(row: 1, col: col(orders, "status"), value: "shipped")
            orders.edit(row: 2, col: col(orders, "total"), value: "99.90")
            orders.deleteRows(IndexSet(integer: 4))
            orders.addRow()
            let new = orders.grid.rows.count - 1
            orders.edit(row: new, col: col(orders, "customer_id"), value: "3")
            orders.edit(row: new, col: col(orders, "status"), value: "pending")
            orders.edit(row: new, col: col(orders, "total"), value: "18.50")
            guard let customers = table(ws, "customers") else { return }
            after({ loaded(customers) }) {
                customers.edit(row: 0, col: col(customers, "city"), value: "Girona")
                if !fail {
                    // A one-letter change inside a longer value: only that letter is marked in the review.
                    let email = customers.grid.rows[0][col(customers, "email")] ?? ""
                    customers.edit(row: 0, col: col(customers, "email"), value: email.replacingOccurrences(of: "example", with: "exemple"))
                }
                if fail {
                    // The demo's emails are unique: this one breaks the constraint, so the whole save rolls back.
                    let email = customers.grid.rows[0][col(customers, "email")] ?? ""
                    customers.edit(row: 1, col: col(customers, "email"), value: email)
                }
                // The customer's change first, then the rest in the order they were made.
                ws.movePending(from: IndexSet(integer: ws.pendingChanges.count - (fail ? 2 : 1)), to: 0)
                ws.reviewing = true
                if fail { ws.applyPending() }
            }
        }
    }

    // MARK: completion

    private static func completionScene(_ ws: WorkspaceModel) {
        let text = "SELECT c.name, o.total\nFROM customers c\nJOIN orders o ON o.customer_id = c"
        // After the demo's own orders tab has opened, or that tab lands in front of the query tab.
        after({ ws.activeTab != nil }) {
        ws.openQueryTab(text)
        guard case .query(let m)? = ws.activeTab?.content else { return }
        after({ !ws.catalog.tables.isEmpty && m.editor.textView?.window != nil }) {
            guard let tv = m.editor.textView as? CompletingTextView, let window = tv.window else {
                print("completion-check: setup FAILED (no completing text view)"); return
            }
            window.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: (tv.string as NSString).length, length: 0))
            runChecks(tv, window, base: text)
        }
        }
    }

    /// A key press, delivered to the window as AppKit does for the key window.
    private static func key(_ window: NSWindow, _ chars: String, _ code: UInt16, _ mods: NSEvent.ModifierFlags = []) {
        for t in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: mods, timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, characters: chars,
                                        charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                window.sendEvent(e)
            }
        }
    }

    /// A click on row `row` of the completion list, sent to its window as AppKit sends a mouse click.
    private static func click(_ tv: CompletingTextView, row: Int) {
        guard let panel = tv.listWindow, let table = findTable(panel.contentView) else { return }
        let r = table.rect(ofRow: row)
        let p = table.convert(NSPoint(x: r.midX, y: r.midY), to: nil)
        for t in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let e = NSEvent.mouseEvent(with: t, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: panel.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1) {
                panel.sendEvent(e)
            }
        }
    }

    private static func findTable(_ v: NSView?) -> NSTableView? {
        guard let v else { return nil }
        if let t = v as? NSTableView { return t }
        for s in v.subviews { if let t = findTable(s) { return t } }
        return nil
    }

    private static func runChecks(_ tv: CompletingTextView, _ window: NSWindow, base: String) {
        var passed = 0, failed = 0
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            if ok { passed += 1 } else { failed += 1 }
            let d = ok ? "" : detail()
            print("completion-check: \(name) \(ok ? "ok" : "FAILED")\(d.isEmpty ? "" : " (\(d))")")
            fflush(stdout)
        }
        func open() -> Bool { tv.listOpen && tv.listWindow?.isVisible == true }
        func tail() -> String { String(tv.string.dropFirst(base.count)) }
        func names() -> [String] { tv.listItems.map(\.text) }
        func state() -> String { "tail \(tail().debugDescription), open \(open()), items \(names().prefix(6))" }
        var mainQueueRan = false
        var plan: [() -> Void] = []
        plan.append { key(window, ".", 47) }
        plan.append {
            check("a dot after an alias opens the list", open() && tv.autoOpened == 1, state())
            check("with the alias's columns, and nothing typed for the person", tail() == "." && names().contains("name") && names().contains("email") && !names().contains("total"), state())
            DispatchQueue.main.async { mainQueueRan = true }
            key(window, "n", 45)
        }
        plan.append {
            check("the main queue keeps running while the list is open", mainQueueRan && open())
            check("typing on narrows the list and inserts only the key", open() && tail() == ".n" && !names().isEmpty && names().allSatisfy { $0.hasPrefix("n") }, state())
            key(window, "\u{F701}", 125)
        }
        plan.append {
            check("arrow down moves in the list, the text stays", tv.listSelection == min(1, names().count - 1) && tail() == ".n", state())
            key(window, "\u{1b}", 53)
        }
        plan.append {
            check("Esc closes the list and leaves the text", !open() && tail() == ".n", state())
            key(window, "\u{F708}", 96)
        }
        plan.append {
            check("F5 opens it by hand (AppKit's complete: binding)", open() && tail() == ".n", state())
            key(window, "\u{1b}", 53)
            key(window, "a", 0)
        }
        plan.append {
            check("typing a letter opens it again", open() && tail() == ".na", state())
            key(window, " ", 49)
        }
        plan.append {
            check("space closes the list without choosing", !open() && tail() == ".na ", state())
            key(window, "\u{7f}", 51)
            key(window, " ", 49, .control)
        }
        plan.append {
            check("⌃Space opens it by hand", open() && tail() == ".na", state())
            key(window, "\r", 36)
        }
        plan.append {
            check("Return chooses the candidate, adds no new line, closes the list", tail() == ".name" && !open(), state())
            key(window, "\r", 36)
        }
        plan.append {
            check("with the list closed Return is a new line", tail() == ".name\n", state())
            tv.insertText("  AND o", replacementRange: tv.selectedRange())
            key(window, ".", 47)
        }
        plan.append {
            check("another alias, its table's columns", open() && names().contains("total") && !names().contains("email"), state())
            key(window, "\t", 48)
        }
        plan.append {
            let t = tail(), head = ".name\n  AND o."
            check("Tab chooses the candidate (and indents nothing)", t.hasPrefix(head) && t.count > head.count && !t.dropFirst(head.count).contains(" ") && !open(), state())
            tv.insertText(" = 1 AND o", replacementRange: tv.selectedRange())
            key(window, ".", 47)
        }
        plan.append {
            let pick = names().count > 2 ? names()[2] : ""
            click(tv, row: 2)
            check("a click chooses that candidate", !pick.isEmpty && tail().hasSuffix("o." + pick) && !open(), state() + " pick \(pick)")
            // For the picture: a new condition, the list open on the customers' columns.
            tv.insertText("\n  AND c", replacementRange: tv.selectedRange())
            key(window, ".", 47)
            key(window, "c", 8)
        }
        plan.append {
            check("open for the picture", open(), state())
            print("completion-check: \(passed) of \(passed + failed) passed")
            fflush(stdout)
        }
        for (i, step) in plan.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4 * Double(i + 1)) { MainActor.assumeIsolated { step() } }
        }
    }
}
