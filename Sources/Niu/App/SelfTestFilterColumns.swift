import AppKit
import SwiftUI

/// The filter row's Column list (`ColumnChoices`, `ColumnChoiceList`). Offline:
/// - as data: table order and alphabetical (as Finder sorts: case ignored, digits as numbers, equal names in table
///   order); the search (anywhere in the name, case and accents ignored, names starting with the text first, then the
///   chosen order); "Any column" and "Raw SQL" first and kept only while they match; the no-match line; where the
///   highlight starts and how ↑ ↓ stop at the ends;
/// - the setting: Table order by default (also in an older or wrong settings file), saved in the profile's
///   settings.json when the list's control changes it, read back by a new store and by the table tabs (`TablePrefs`);
/// - the list itself, in an off-screen window, on an invented 45-column SQLite table: the search field has the focus
///   when it opens; typed text, ↑ ↓ and Return (as key events) choose a column, which becomes the filter row's column
///   and closes the list (`TableTabModel.chooseTarget`); the highlight starts on the row's column; the order follows
///   the setting.
enum SelfTestFilterColumns {
    static let table = "customers"

    /// An invented customers table, 45 columns, in table order (shared with the `filter-columns` screenshot scenes).
    static let columns: [(name: String, type: String)] = [
        ("id", "INTEGER PRIMARY KEY"), ("name", "TEXT NOT NULL"), ("email", "TEXT"), ("phone", "TEXT"), ("country_code", "CHAR(2)"),
        ("region", "TEXT"), ("city", "TEXT"), ("postal_code", "TEXT"), ("address_line1", "TEXT"), ("address_line2", "TEXT"),
        ("address_line10", "TEXT"), ("created_at", "TIMESTAMP"), ("updated_at", "TIMESTAMP"), ("deleted_at", "TIMESTAMP"),
        ("status", "TEXT"), ("Segment", "TEXT"), ("language", "TEXT"), ("currency", "CHAR(3)"), ("invoice_vat", "NUMERIC(5,2)"),
        ("invoice_email", "TEXT"), ("invoice_address", "TEXT"), ("tax_id", "TEXT"), ("company_name", "TEXT"), ("website", "TEXT"),
        ("newsletter", "BOOLEAN"), ("marketing_opt_in", "BOOLEAN"), ("loyalty_points", "INTEGER"), ("loyalty_tier", "TEXT"),
        ("first_order_at", "TIMESTAMP"), ("last_order_at", "TIMESTAMP"), ("order_count", "INTEGER"), ("total_spent", "NUMERIC(12,2)"),
        ("average_basket", "NUMERIC(12,2)"), ("credit_limit", "NUMERIC(12,2)"), ("payment_terms", "TEXT"), ("preferred_carrier", "TEXT"),
        ("referral_code", "TEXT"), ("referred_by", "INTEGER"), ("notes", "TEXT"), ("birth_date", "DATE"), ("gender", "TEXT"),
        ("préférence_contact", "TEXT"), ("timezone", "TEXT"), ("source_campaign", "TEXT"),
        ("shipping_preference_for_international_orders_outside_the_customs_union", "TEXT"),
    ]

    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        data(check)
        setting(check)
        list(root, check)
    }

    // MARK: As data

    static func data(_ check: (Bool, String) -> Void) {
        let names = columns.map(\.name)
        check(names.count == 45 && Set(names).count == 45, "column list: the invented customers table has 45 distinct columns")
        check(ColumnChoices.ordered(names, .table) == names, "column list: table order is the table's own")
        let abc = ColumnChoices.ordered(names, .alphabetical)
        let sortedCheck = zip(abc, abc.dropFirst()).allSatisfy { $0.localizedStandardCompare($1) != .orderedDescending }
        check(Set(abc) == Set(names) && sortedCheck && abc.first == "address_line1"
              && abc.firstIndex(of: "address_line2")! < abc.firstIndex(of: "address_line10")!
              && abc.firstIndex(of: "region")! < abc.firstIndex(of: "Segment")! && abc.firstIndex(of: "Segment")! < abc.firstIndex(of: "shipping_preference_for_international_orders_outside_the_customs_union")!,
              "column list: alphabetical as Finder sorts (case ignored, line2 before line10): \(abc.prefix(5))")
        check(ColumnChoices.ordered(["file10", "b", "File2", "a", "file1"], .alphabetical) == ["a", "b", "file1", "File2", "file10"],
              "column list: alphabetical takes digits as numbers and ignores case (file1, File2, file10)")

        // The search: anywhere in the name, case and accents ignored; the names starting with it first.
        let small = ["id", "postal_code", "code_name", "Country_Code", "codé_extra", "name"]
        func cols(_ t: [FilterTarget]) -> [String] { t.compactMap { if case .column(let n) = $0 { return n }; return nil } }
        check(cols(ColumnChoices.list(small, order: .table, query: "CODE")) == ["code_name", "codé_extra", "postal_code", "Country_Code"],
              "column list: search, names starting with the text first, then the others, each in table order")
        check(cols(ColumnChoices.list(small, order: .alphabetical, query: " code ")) == ["codé_extra", "code_name", "Country_Code", "postal_code"],
              "column list: search, names starting with the text first, then the others, each in alphabetical order")
        check(cols(ColumnChoices.list(names, order: .table, query: "PREFERENCE")) == ["préférence_contact", "shipping_preference_for_international_orders_outside_the_customs_union"],
              "column list: search ignores case and accents (PREFERENCE finds préférence_contact)")
        check(cols(ColumnChoices.list(names, order: .table, query: "invoice")) == ["invoice_vat", "invoice_email", "invoice_address"],
              "column list: search keeps the table order inside a group")

        // Any column and Raw SQL: first, in that order, unsorted; kept while nothing is typed or when they match.
        let all = ColumnChoices.list(names, order: .alphabetical, query: "")
        check(Array(all.prefix(2)) == [.any, .raw] && all.count == 47 && cols(all) == abc,
              "column list: nothing typed lists Any column, Raw SQL, then every column")
        let anyTitle = ColumnChoices.list(names, order: .table, query: L("Any column"))
        let rawTitle = ColumnChoices.list(names, order: .table, query: L("Raw SQL"))
        check(anyTitle.first == .any && !anyTitle.contains(.raw) && rawTitle.first == .raw && !rawTitle.contains(.any),
              "column list: Any column and Raw SQL are kept when their title matches the text")
        let none = ColumnChoices.list(names, order: .table, query: "zzz")
        check(none.isEmpty && ColumnChoices.noMatch("zzz ", none) == String(format: L("No column matches “%@”."), "zzz"),
              "column list: no match lists nothing and says No column matches “zzz”.")
        check(ColumnChoices.noMatch("", all) == nil && ColumnChoices.noMatch("inv", ColumnChoices.list(names, order: .table, query: "inv")) == nil
              && ColumnChoices.noMatch("x", [.raw]) != nil,
              "column list: the no-match line only when text is typed and no column matches it")
        check(ColumnChoices.title(.any) == L("Any column") && ColumnChoices.title(.raw) == L("Raw SQL") && ColumnChoices.title(.column("email")) == "email",
              "column list: titles (the pop-up shows the same)")

        // The highlight.
        check(ListHighlight.start(all, isCurrent: { $0 == .column("email") }) == all.firstIndex(of: .column("email"))
              && ListHighlight.start(all, isCurrent: { $0 == .column("gone") }) == 0 && ListHighlight.start([FilterTarget](), isCurrent: { _ in true }) == 0,
              "column list: the highlight starts on the current entry, else on the first")
        check(ListHighlight.moved(0, by: -1, count: 5) == 0 && ListHighlight.moved(4, by: 1, count: 5) == 4 && ListHighlight.moved(2, by: 1, count: 5) == 3
              && ListHighlight.moved(2, by: -1, count: 5) == 1 && ListHighlight.moved(0, by: 1, count: 0) == 0 && ListHighlight.moved(0, by: 1, count: 1) == 0,
              "column list: ↑ ↓ move one entry and stop at the first and the last (no wrap)")
    }

    // MARK: The setting

    @MainActor
    static func setting(_ check: (Bool, String) -> Void) {
        let dec = JSONDecoder()
        let old = try? dec.decode(AppSettings.self, from: Data(#"{"theme":"dark"}"#.utf8))
        let wrong = try? dec.decode(AppSettings.self, from: Data(#"{"table":{"filterColumnOrder":"zigzag","filterNewRowTicked":false}}"#.utf8))
        check(AppSettings().table.filterColumnOrder == .table && old?.table.filterColumnOrder == .table
              && wrong?.table.filterColumnOrder == .table && wrong?.table.filterNewRowTicked == false,
              "column order setting: Table order by default, in an older settings file and for an unknown value (the other table settings kept)")

        let savedValue = TablePrefs.value, savedSave = TablePrefs.save
        let store = ConnectionStore()
        let before = store.settings.table.filterColumnOrder
        let main = MainModel(store: store)
        defer {
            TablePrefs.update { $0.filterColumnOrder = before }
            withExtendedLifetime(main) {}
            TablePrefs.value = savedValue
            TablePrefs.save = savedSave
        }
        let inProfile = Paths.profile.map { AppSettings.file.path.hasPrefix($0.path) } ?? false
        // What the list's order control does when it is set to A–Z.
        TablePrefs.update { $0.filterColumnOrder = .alphabetical }
        let file = (try? Data(contentsOf: AppSettings.file)).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        let again = ConnectionStore()
        let mainAgain = MainModel(store: again)
        check(inProfile && file?.table.filterColumnOrder == .alphabetical && again.settings.table.filterColumnOrder == .alphabetical
              && TablePrefs.value.filterColumnOrder == .alphabetical,
              "column order setting: A–Z is saved in the profile's settings.json and read back by a new launch's store and table tabs")
        withExtendedLifetime(mainAgain) {}
        TablePrefs.update { $0.filterColumnOrder = .table }
        let back = (try? Data(contentsOf: AppSettings.file)).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        check(back?.table.filterColumnOrder == .table, "column order setting: Table order saved back")
    }

    // MARK: The list in a window

    @MainActor
    static func list(_ root: URL, _ check: (Bool, String) -> Void) {
        let path = root.appendingPathComponent("filter-columns.sqlite").path
        try? FileManager.default.removeItem(atPath: path)
        let defs = columns.map { "\"\($0.name)\" \($0.type)" }.joined(separator: ", ")
        guard SelfTestBackup.sqliteExec(path, "CREATE TABLE \(table) (\(defs)); INSERT INTO \(table) (id, name, email) VALUES (1, 'Invented One', 'one@example.com');") == nil else {
            check(false, "column list: the invented 45-column table made"); return
        }
        defer { try? FileManager.default.removeItem(atPath: path) }
        var c = ConnectionConfig()
        c.name = "selftest filter columns"; c.kind = .sqlite; c.filePath = path
        let s = DBSession(config: c)
        defer { s.close() }
        let connected: Bool? = SelfTestBackup.wait(30) { (try? await s.connect()) != nil }
        guard connected == true, let d = s.sql else { check(false, "column list: connected"); return }
        let m = TableTabModel(session: s, driver: d, table: TableRef(schema: nil, name: table))
        guard spin(30, until: { !m.loading && m.grid.rows.count == 1 && m.filterColumns.count == 45 }) else {
            check(false, "column list: the table read (\(m.error ?? "timed out"))"); return
        }
        let savedOrder = TablePrefs.value.filterColumnOrder
        defer { TablePrefs.value.filterColumnOrder = savedOrder }
        TablePrefs.value.filterColumnOrder = .table
        m.addFilter()
        guard let id = m.filters.first?.id else { check(false, "column list: a filter row"); return }

        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 420), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        // Ordered in away from every screen and made key: SwiftUI hands key presses (↑ ↓) to a view's handlers only in
        // the key window.
        w.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        w.makeKeyAndOrderFront(nil)
        defer { w.orderOut(nil); w.close() }
        /// Opens the row's list as the pop-up does (a new list each time, as each popover is).
        func open() {
            m.columnListRow = id
            let current = m.filters.first?.target ?? .any
            w.contentView = NSHostingView(rootView: ColumnChoiceList(columns: m.filterColumns, primaryKey: m.primaryKey, current: current) { t in
                m.chooseTarget(t, for: id)
            }.frame(width: 300, height: 420))
            settle(w, 0.5)
        }
        func typeText(_ text: String) {
            for ch in text { key(w, String(ch), 0) }
            settle(w, 0.3)
        }
        func target() -> String {
            switch m.filters.first?.target {
            case .column(let n)?: return n
            case .any?: return "any"
            case .raw?: return "raw"
            case nil: return "none"
            }
        }

        open()
        let focused = (w.firstResponder as? NSTextView).map { $0.isFieldEditor } ?? false
        check(focused, "column list: the search field has the focus when the list opens (\(w.firstResponder.map { String(describing: type(of: $0)) } ?? "nothing"))")
        typeText("INVOICE_")
        key(w, "\r", 36); settle(w, 0.3)
        check(target() == "invoice_vat" && m.columnListRow == nil,
              "column list: typing and Return choose the first match; the row's column is set and the list closes (\(target()), open \(m.columnListRow != nil))")

        open()
        key(w, "\u{F701}", 125); settle(w, 0.3)
        key(w, "\r", 36); settle(w, 0.3)
        check(target() == "invoice_email", "column list: the highlight starts on the row's column; ↓ moves to the next (\(target()))")

        open()
        typeText("invoice")
        for _ in 0..<3 { key(w, "\u{F701}", 125) }
        settle(w, 0.3)
        key(w, "\r", 36); settle(w, 0.3)
        check(target() == "invoice_address", "column list: new text puts the highlight on the first match; ↓ stops at the last (\(target()))")

        m.filters[0].target = .any
        open()
        key(w, "\u{F700}", 126); key(w, "\u{F701}", 125); settle(w, 0.3)
        key(w, "\r", 36); settle(w, 0.3)
        check(target() == "raw", "column list: ↑ stops at the first entry; Any column, then Raw SQL (\(target()))")

        TablePrefs.value.filterColumnOrder = .alphabetical
        m.filters[0].target = .column("id")
        open()
        key(w, "\u{F701}", 125); settle(w, 0.3)
        key(w, "\r", 36); settle(w, 0.3)
        let next = ColumnChoices.ordered(m.filterColumns.map(\.name), .alphabetical).drop { $0 != "id" }.dropFirst().first ?? "?"
        check(target() == next && next == "invoice_address", "column list: A–Z in the setting lists the columns alphabetically (after id: \(target()))")

        open()
        typeText("zzz")
        key(w, "\r", 36); settle(w, 0.3)
        check(target() == next && m.columnListRow == id, "column list: Return with nothing matching chooses nothing and leaves the list open")
        w.contentView = nil
    }

    // MARK: Helpers

    @MainActor
    private static func key(_ w: NSWindow, _ chars: String, _ code: UInt16) {
        for t in [NSEvent.EventType.keyDown, .keyUp] {
            // The arrow keys come with the function and numeric-pad flags, as the keyboard sends them.
            let flags: NSEvent.ModifierFlags = chars.unicodeScalars.first.map { (0xF700...0xF8FF).contains($0.value) } == true ? [.function, .numericPad] : []
            guard let e = NSEvent.keyEvent(with: t, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: w.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                                           isARepeat: false, keyCode: code) else { continue }
            w.sendEvent(e)
        }
    }

    @MainActor
    private static func settle(_ w: NSWindow, _ seconds: Double) {
        _ = spin(seconds, until: { false })
        w.contentView?.layoutSubtreeIfNeeded()
        w.contentView?.displayIfNeeded()
    }

    @MainActor
    private static func spin(_ seconds: TimeInterval, until done: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        while !done() && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        return done()
    }
}
