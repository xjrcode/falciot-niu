import Foundation

/// Column widths the person set by hand (a drag on a header's edge, or a double-click there to fit the content), by
/// grid and column name. A grid's key says whose columns they are: a table or collection of a connection (kept in
/// `column-widths.json`, so they outlive the app), or a query tab (`persist: false`, kept while the app runs, which is
/// longer than the tab). A grid's view is made again on every tab switch; it reads its widths back here.
@MainActor
enum ColumnWidths {
    static var file: URL { Paths.support.appendingPathComponent("column-widths.json") }
    /// The most grids kept on disk: the least recently changed go first.
    static let maxKeys = 400

    private struct Stored: Codable { var keys: [String] = []; var widths: [String: [String: Double]] = [:] }
    private static var stored: Stored?
    private static var session: [String: [String: Double]] = [:]
    private static var saveScheduled = false

    /// The key of a table's or a collection's grid: the connection, then where the object is.
    static func key(connection: UUID, _ parts: String?...) -> String {
        ([connection.uuidString] + parts.compactMap { $0 }.filter { !$0.isEmpty }).joined(separator: "|")
    }

    private static func load() -> Stored {
        if let s = stored { return s }
        let s = (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(Stored.self, from: $0) } ?? Stored()
        stored = s
        return s
    }

    static func width(_ key: String, _ column: String) -> CGFloat? {
        if let w = session[key]?[column] { return CGFloat(w) }
        return load().widths[key]?[column].map { CGFloat($0) }
    }

    static func set(_ key: String, _ column: String, _ width: CGFloat, persist: Bool) {
        let w = Double(width.rounded())
        guard persist else { session[key, default: [:]][column] = w; return }
        var s = load()
        s.widths[key, default: [:]][column] = w
        s.keys.removeAll { $0 == key }
        s.keys.append(key)
        while s.keys.count > maxKeys { s.widths[s.keys.removeFirst()] = nil }
        stored = s
        scheduleSave()
    }

    private static func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(500))
            saveScheduled = false
            save()
        }
    }

    /// Written at once (the self-test, and when the app quits).
    static func save() {
        if ReadOnlyRun.blocksWrite("column widths") { return }
        guard let s = stored, let data = try? JSONEncoder().encode(s) else { return }
        try? data.write(to: file, options: .atomic)
    }

    /// Forgets what is in memory (the self-test reads the file again).
    static func reloadForTesting() { stored = nil; session = [:] }
}
