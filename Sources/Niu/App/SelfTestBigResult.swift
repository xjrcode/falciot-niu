import SwiftUI

/// A query tab given a very large result: how long the main thread is held once the rows are in.
enum SelfTestBigResult {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        let path = NSTemporaryDirectory() + "niu-big-\(UUID().uuidString).sqlite"
        defer { try? FileManager.default.removeItem(atPath: path) }
        var c = ConnectionConfig()
        c.kind = .sqlite; c.name = "Selftest big"; c.filePath = path
        _ = SelfTestBackup.sqliteExec(path, "CREATE TABLE t (id INTEGER PRIMARY KEY);")
        let s = DBSession(config: c)
        defer { s.close() }
        guard SelfTestBackup.wait(30, { (try? await s.connect()) != nil }) == true, let d = s.sql else { check(false, "big result: connect"); return }
        let n = Int(ProcessInfo.processInfo.environment["NIU_BIG_ROWS"] ?? "") ?? 2_000_000
        let cols = (0..<45).map { "'a longer value of column \($0), row ' || i AS c\($0)" }.joined(separator: ", ")
        let sql = "WITH RECURSIVE n(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM n WHERE i < \(n)) SELECT i, \(cols) FROM n"
        let q = QueryTabModel(session: s, driver: d, text: sql)
        // The longest the main run loop went without turning while the query ran and its rows were shown.
        q.showRowPanel = true
        let window = NSWindow(contentRect: NSRect(x: -6000, y: -6000, width: 1400, height: 800), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: QueryTabView(model: q, title: "big"))
        window.orderBack(nil)
        defer { window.close() }
        var longest = 0.0, last = Date()
        let start = Date()
        var settled: Date?
        q.run(all: true)
        while q.running || Date().timeIntervalSince(start) < 1 || Date().timeIntervalSince(settled ?? Date()) < 3 {
            if !q.running, settled == nil, Date().timeIntervalSince(start) >= 1 { settled = Date() }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
            let now = Date()
            longest = max(longest, now.timeIntervalSince(last)); last = now
            if now.timeIntervalSince(start) > 300 { break }
        }
        let rows = q.results.last?.rows.count ?? 0
        print(String(format: "big result: %d rows in %.1f s, main thread held %.2f s at most", rows, Date().timeIntervalSince(start), longest))
        check(rows == n, "big result: every row is there (\(rows))")
        check(longest < 3, "big result: the main thread is never held three seconds (\(String(format: "%.2f", longest)) s)")
    }
}
