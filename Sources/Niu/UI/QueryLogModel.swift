import Foundation
import Observation

/// What the log panel shows of a connection's `QueryRecorder`: its entries (pulled when the recorder says there are
/// new ones), the filter and whether the app's own queries are shown.
@Observable @MainActor
final class QueryLogModel {
    let recorder: QueryRecorder
    private let token = UUID()
    private(set) var entries: [QueryLogEntry] = []
    var filter = ""
    /// The app's own queries (catalog, counts, keep-alive pings) are hidden unless this is on.
    var showApp = false
    @ObservationIgnored private var lastID = 0

    init(recorder: QueryRecorder) {
        self.recorder = recorder
        pull()
        recorder.observe(token) { [weak self] in self?.pull() }
    }

    deinit { recorder.stopObserving(token) }

    func pull() {
        let new = recorder.entries(after: lastID)
        guard let last = new.last else { return }
        lastID = last.id
        var all = entries
        all.append(contentsOf: new)
        if all.count > QueryRecorder.capacity { all.removeFirst(all.count - QueryRecorder.capacity) }
        entries = all
    }

    func clear() {
        recorder.clear()
        entries = []
    }

    /// The entries the panel lists: app queries only when asked, and those whose text, database or error contain the
    /// filter text.
    var visible: [QueryLogEntry] {
        let f = filter.trimmingCharacters(in: .whitespaces)
        return entries.filter { e in
            (showApp || e.origin != .app)
                && (f.isEmpty || e.text.range(of: f, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                    || e.database.range(of: f, options: .caseInsensitive) != nil
                    || (e.error?.range(of: f, options: .caseInsensitive) != nil))
        }
    }
}
