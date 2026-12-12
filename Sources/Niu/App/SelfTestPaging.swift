import Foundation

/// Rows per page and offset (`PageSizeMenu`, Custom…), offline:
/// - the page asked of each engine for 1 row at offset 3: LIMIT 1 OFFSET 3 (PostgreSQL, MySQL, SQLite, BigQuery),
///   OFFSET 3 ROWS FETCH NEXT 1 ROWS ONLY (SQL Server), a MongoDB `find` with skip 3 and limit 1;
/// - what Custom… accepts (whole numbers, digit grouping; 1…`maxRows` rows, an offset of 0…`maxOffset`);
/// - a SQLite table tab: Custom… 1 row at offset 3 sends that SELECT (and the count after it, as every page does:
///   nothing before the page, no other read), shows the 4th row; Next starts at offset 4, Previous at 3 again; the
///   offset chip's clear and a new sort start from the first row.
/// The live suites ask the test servers for it (`SelfTestTableLive`, `SelfTestMongo`).
enum SelfTestPaging {
    @MainActor
    static func run(_ root: URL, _ check: (Bool, String) -> Void) {
        let t = TableRef(schema: nil, name: "orders")
        let order = "\"id\""
        let wanted: [(SQLDialect, String)] = [
            (.postgres, "SELECT * FROM \"orders\" ORDER BY \"id\" LIMIT 1 OFFSET 3"),
            (.sqlite, "SELECT * FROM \"orders\" ORDER BY \"id\" LIMIT 1 OFFSET 3"),
            (.mysql, "SELECT * FROM `orders` ORDER BY \"id\" LIMIT 1 OFFSET 3"),
            (.bigquery, "SELECT * FROM `orders` ORDER BY \"id\" LIMIT 1 OFFSET 3"),
            (.sqlserver, "SELECT * FROM [orders] ORDER BY \"id\" OFFSET 3 ROWS FETCH NEXT 1 ROWS ONLY"),
        ]
        for (d, sql) in wanted {
            let got = d.selectPage(t, where: nil, orderBy: order, limit: 1, offset: 3)
            check(got == sql, "paging: 1 row at offset 3 for \(d) is \(got)")
        }
        let cmd = MongoDriver.findCommand(coll: "orders", filter: BSONDocument(), projection: nil, sort: nil, skip: 3, limit: 1)
        check(cmd["skip"]?.intValue == 3 && cmd["limit"]?.intValue == 1 && cmd["find"] == .string("orders"),
              "paging: MongoDB find of 1 document at offset 3 has skip 3 and limit 1")

        let n = CustomPagePopover.number
        check(n("1", 1...PageSizeMenu.maxRows) == 1 && n(" 12,500 ", 1...PageSizeMenu.maxRows) == 12_500 && n("0", 1...PageSizeMenu.maxRows) == nil
              && n("100001", 1...PageSizeMenu.maxRows) == nil && n("-3", 0...PageSizeMenu.maxOffset) == nil && n("3", 0...PageSizeMenu.maxOffset) == 3
              && n("0", 0...PageSizeMenu.maxOffset) == 0 && n("2.5e3", 0...PageSizeMenu.maxOffset) == nil && n("", 0...PageSizeMenu.maxOffset) == nil,
              "paging: Custom… takes whole numbers (grouping allowed), 1 to \(PageSizeMenu.maxRows) rows, an offset of 0 or more")

        // A table tab on SQLite.
        let path = root.appendingPathComponent("paging.sqlite").path
        _ = SelfTestBackup.sqliteExec(path, "CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT);"
            + "INSERT INTO items VALUES " + (1...10).map { "(\($0), 'item \($0)')" }.joined(separator: ", ") + ";")
        var c = ConnectionConfig()
        c.name = "Selftest paging"; c.kind = .sqlite; c.filePath = path
        let s = DBSession(config: c)
        defer { s.close() }
        func settle(_ m: TableTabModel) async {
            for _ in 0..<500 where m.loading || m.counting { try? await Task.sleep(nanoseconds: 10_000_000) }
        }
        let m: TableTabModel? = SelfTestBackup.wait(15) { () -> TableTabModel? in
            do { try await s.connect() } catch { return nil }
            guard let d = s.sql else { return nil }
            let m = TableTabModel(session: s, driver: d, table: TableRef(name: "items"))
            for _ in 0..<500 where m.loading || m.grid.rows.isEmpty { try? await Task.sleep(nanoseconds: 10_000_000) }
            await settle(m)
            return m
        } ?? nil
        guard let m, m.grid.rows.count == 10 else { check(false, "paging: the SQLite table loads"); return }
        let log = QueryRecorder.shared(for: c.id)
        let mark = log.entries(after: 0).last?.id ?? 0
        func id() -> String? { m.grid.rows.first?.first ?? nil }
        _ = SelfTestBackup.wait(10) { m.setPage(limit: 1, offset: 3); await settle(m) }
        let sent = log.entries(after: mark).map(\.text)
        check(m.lastSQL.hasSuffix("LIMIT 1 OFFSET 3") && m.grid.rows.count == 1 && id() == "4" && m.offset == 3 && m.total == 10,
              "paging: Custom… 1 row at offset 3 asks for exactly that and shows the 4th row of 10 (\(m.lastSQL))")
        check(sent.count == 2 && sent.first?.hasSuffix("LIMIT 1 OFFSET 3") == true && sent.last?.hasPrefix("SELECT COUNT(*)") == true,
              "paging: the page is the first statement sent, the count after it, nothing else (\(sent))")
        _ = SelfTestBackup.wait(10) { m.nextPage(); await settle(m) }
        let next = (m.offset, id())
        _ = SelfTestBackup.wait(10) { m.prevPage(); await settle(m) }
        check(next.0 == 4 && next.1 == "5" && m.offset == 3 && id() == "4",
              "paging: Next goes on from the offset by the page size (offset 4, row 5), Previous comes back (offset \(m.offset))")
        _ = SelfTestBackup.wait(10) { m.clearOffset(); await settle(m) }
        check(m.offset == 0 && m.limit == 1 && id() == "1", "paging: clearing the offset starts from the first row, the page size kept")
        _ = SelfTestBackup.wait(10) { m.setPage(limit: 2, offset: 5); await settle(m) }
        _ = SelfTestBackup.wait(10) { m.sort(column: 1, asc: false); await settle(m) }
        check(m.offset == 0 && m.limit == 2 && m.grid.rows.count == 2, "paging: a new sort starts from the first row (offset \(m.offset))")
    }
}
