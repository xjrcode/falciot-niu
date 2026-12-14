import AppKit

/// Screenshot scenes of the column order and choice, on an invented SQLite `customers` table of 45 columns
/// (`SelfTestFilterColumns.columns`) in the run's throwaway folder:
/// - filter-columns: a filter row's Column list open (table order, the row's column ticked and highlighted); before the
///   picture, key presses sent to the list's window check it (`filter-columns: <what> ok|FAILED` lines): typing
///   filters, ↓ and Return choose and close, Escape closes without changing the column;
/// - filter-columns-search: the list in alphabetical order with "at" typed;
/// - row-panel-order: a row selected, the Row panel in alphabetical order;
/// - grid-columns: 12 of the 45 columns chosen, and the bottom bar's Columns popover open on that choice;
/// - grid-columns-subset: the grid with those 12 columns, in alphabetical order.
/// The list is a popover, a window of its own: it is photographed to `<file>-list.png`, beside the window's picture.
extension ScreenshotRunner {
    static let filterColumnViews: Set<String> = ["filter-columns", "filter-columns-search", "row-panel-order", "grid-columns", "grid-columns-subset"]

    /// The columns the grid scenes leave out (the key, `id`, is asked for too: it stays).
    static let demoHidden = ["id", "phone", "region", "postal_code", "address_line1", "address_line2", "address_line10", "updated_at", "deleted_at",
                             "Segment", "language", "currency", "invoice_email", "invoice_address", "tax_id", "company_name", "website", "newsletter",
                             "marketing_opt_in", "loyalty_tier", "first_order_at", "last_order_at", "average_basket", "credit_limit", "payment_terms",
                             "preferred_carrier", "referral_code", "referred_by", "notes", "birth_date", "gender", "préférence_contact", "timezone",
                             "source_campaign"]

    /// Makes the invented table; false when it could not be written.
    static func makeCustomers45(_ path: String) -> Bool {
        try? FileManager.default.removeItem(atPath: path)
        let cols = SelfTestFilterColumns.columns
        let defs = cols.map { "\"\($0.name)\" \($0.type)" }.joined(separator: ", ")
        let people = [("Laia Vidal", "ES", "Lleida"), ("Oriol Mas", "ES", "Tarragona"), ("Martina Serra", "AD", "Andorra la Vella"),
                      ("Biel Torrent", "ES", "Olot"), ("Nora Pons", "FR", "Perpignan"), ("Pau Riera", "ES", "Girona"),
                      ("Júlia Ferrer", "ES", "Reus"), ("Arnau Soler", "IT", "Alghero"), ("Clara Font", "ES", "Vic"),
                      ("Marc Roca", "PT", "Porto")]
        let rows = people.enumerated().map { i, p in
            let n = i + 1
            return "(\(n), '\(p.0)', 'client\(n)@example.com', '+34 600 000 0\(String(format: "%02d", n))', '\(p.1)', '\(p.2)', "
                + "'2026-0\(1 + i % 9)-1\(i % 10) 09:30:00', \(String(format: "%.2f", 21.0 + Double(i % 3)))," + " \(i % 4), \(120 + 37 * n))"
        }.joined(separator: ", ")
        let sql = "CREATE TABLE customers (\(defs)); INSERT INTO customers (id, name, email, phone, country_code, city, created_at, invoice_vat, "
            + "order_count, loyalty_points) VALUES \(rows);"
        return SelfTestBackup.sqliteExec(path, sql) == nil
    }

    static func filterColumnsScene(app: AppDelegate, view: String, path: String) {
        setvbuf(stdout, nil, _IOLBF, 0)
        let main = app.main
        var passed = 0, failed = 0
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            if ok { passed += 1 } else { failed += 1 }
            print("filter-columns: \(name) \(ok ? "ok" : "FAILED")\(ok ? "" : " (\(detail()))")")
        }
        func later(_ s: Double, _ run: @escaping @MainActor () -> Void) {
            DispatchQueue.main.asyncAfter(deadline: .now() + s) { MainActor.assumeIsolated { run() } }
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("niu-shot-\(getpid())/customers45.sqlite").path
        guard makeCustomers45(file) else { check("the invented table", false); return }
        var c = ConnectionConfig()
        c.name = "Shop CRM"; c.kind = .sqlite; c.tag = .staging; c.filePath = file
        app.store.upsert(c)
        main.resort()
        main.connect(c.id)
        main.sidebarSelection = .connection(c.id)
        TablePrefs.value.filterColumnOrder = view == "filter-columns-search" ? .alphabetical : .table
        // The Row panel reads its order when it is made (the tab's opening).
        TablePrefs.value.rowPanelColumnOrder = view == "row-panel-order" ? .alphabetical : .table

        after({ main.workspaces[c.id].map { $0.state == .ready && $0.items.contains { $0.name == "customers" } } ?? false }) {
            guard let ws = main.workspaces[c.id], let t = ws.items.first(where: { $0.name == "customers" }) else { return }
            ws.openTable(t)
            guard case .table(let m)? = ws.activeTab?.content else { check("the table tab", false); return }
            after({ !m.loading && !m.grid.rows.isEmpty && m.columns.count == 45 }) {
                switch view {
                case "row-panel-order":
                    m.selection = IndexSet(integer: 2)
                    m.showDetail = true
                    return
                case "grid-columns", "grid-columns-subset":
                    m.setGridChoice(GridColumnChoice(hidden: demoHidden, order: view == "grid-columns" ? .table : .alphabetical))
                    after({ !m.loading && m.grid.columns.count == 12 }) {
                        print("filter-columns: grid reads \(m.lastSQL)")
                        guard view == "grid-columns" else { return }
                        later(0.6) { m.showColumnChooser = true }
                        later(1.6) {
                            if let pw = NSApp.windows.first(where: { $0.isVisible && $0 !== app.window && $0.className.contains("Popover") }) {
                                _ = photograph(pw, to: path.replacingOccurrences(of: ".png", with: "-list.png"))
                            } else { print("filter-columns: the Columns popover FAILED to open") }
                        }
                    }
                    return
                default: break
                }
                var r = FilterRule()
                r.target = .column("email"); r.op = .contains; r.value = "example"
                m.filters = [r]
                m.showFilters = true
                let id = r.id
                @MainActor func target() -> String { if case .column(let n)? = m.filters.first?.target { return n }; return "\(String(describing: m.filters.first?.target))" }
                @MainActor func listWindow() -> NSWindow? { NSApp.windows.first { $0.isVisible && $0 !== app.window && $0.className.contains("Popover") } }
                @MainActor func picture() {
                    later(0.8) {
                        if let pw = listWindow() { _ = photograph(pw, to: path.replacingOccurrences(of: ".png", with: "-list.png")) }
                        else { check("the list's window for the picture", false) }
                        print("filter-columns: \(passed) ok, \(failed) failed")
                    }
                }
                later(0.6) { m.columnListRow = id }
                if view == "filter-columns-search" {
                    later(1.4) {
                        guard let pw = listWindow() else { check("the list opens", false); return }
                        for ch in "at" { key(pw, String(ch), 0) }
                        picture()
                    }
                    return
                }
                later(1.4) {
                    guard let pw = listWindow() else { check("the list opens in its own window", false); return }
                    check("the list opens in its own window, its search field focused", (pw.firstResponder as? NSTextView)?.isFieldEditor == true,
                          "\(String(describing: pw.firstResponder))")
                    for ch in "invoice_" { key(pw, String(ch), 0) }
                    later(0.4) { key(pw, "\u{F701}", 125) }
                    later(0.8) {
                        key(pw, "\r", 36)
                        later(0.6) {
                            check("typing, ↓ and Return choose the second match and close the list", target() == "invoice_email" && m.columnListRow == nil
                                  && listWindow() == nil, "\(target()), open \(m.columnListRow != nil), window \(listWindow() != nil)")
                            m.columnListRow = id
                            later(0.8) {
                                guard let pw = listWindow() else { check("the list opens again", false); return }
                                for ch in "name" { key(pw, String(ch), 0) }
                                key(pw, "\u{1B}", 53)
                                later(0.6) {
                                    check("Escape closes the list and leaves the column as it was", target() == "invoice_email" && m.columnListRow == nil
                                          && listWindow() == nil, "\(target()), open \(m.columnListRow != nil)")
                                    check("Escape in the list leaves the filter bar shown", m.showFilters)
                                    // For the picture: the row on email again, the list open on it.
                                    m.filters[0].target = .column("email")
                                    m.columnListRow = id
                                    picture()
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    /// A key press delivered to `window` as AppKit delivers one to the key window (arrow keys with their flags).
    private static func key(_ window: NSWindow, _ chars: String, _ code: UInt16) {
        let flags: NSEvent.ModifierFlags = chars.unicodeScalars.first.map { (0xF700...0xF8FF).contains($0.value) } == true ? [.function, .numericPad] : []
        for t in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, characters: chars,
                                        charactersIgnoringModifiers: chars, isARepeat: false, keyCode: code) {
                window.sendEvent(e)
            }
        }
    }
}
