import SwiftUI
import AppKit

@Observable @MainActor
final class BullQueueModel {
    let session: DBSession
    let service: BullService
    var queue: BullQueueInfo
    var state: BullState = .failed
    var jobs: [BullJob] = []
    var page = 0
    let pageSize = 50
    var selectedIDs = Set<String>()
    var detail: BullJob?
    var error: String?
    var notice: String?
    var loading = false
    /// The person's choice, on by default; the timer only runs while the view is on screen.
    var autoRefresh = true
    @ObservationIgnored private var timer: Timer?
    /// Told the queue's counts and paused state each time this view reads or changes them, so the sidebar's row of
    /// the queue (its own copy, read when the queues are listed) shows the same numbers.
    @ObservationIgnored var onQueueChange: (@MainActor (BullQueueInfo) -> Void)?

    /// `load` false: nothing is read until asked (the screenshot scenes fill `jobs` themselves).
    init(session: DBSession, driver: RedisDriver, queue: BullQueueInfo, load: Bool = true) {
        self.session = session
        self.service = BullService(redis: driver)
        self.queue = queue
        // Open on the most interesting state that has jobs.
        let order: [BullState] = [.failed, .active, .waiting, .delayed, .prioritized, .paused, .completed]
        state = order.first { (queue.counts[$0] ?? 0) > 0 } ?? .waiting
        if load { refresh() }
    }

    var states: [BullState] { BullState.states(for: queue.flavor) }

    /// The queue's Info: its own keys (lists, sets, hashes of state), their lengths and memory; read-only commands
    /// on keys named after the queue (no SCAN, no KEYS).
    @ObservationIgnored private(set) lazy var info: TableInfoModel = {
        let d = service.redis, base = queue.base, session = session
        let read: @MainActor () async throws -> TableInfo = {
            try await session.perform {
                var facts: [RedisKeyFacts] = []
                for suffix in BullQueueModel.ownKeys {
                    let f = try d.keyFacts(base + suffix)
                    if f.type != "none" { facts.append(f) }
                }
                return TableInfoReader.redisQueue(facts)
            }
        }
        return TableInfoModel(read: read, count: nil)
    }()

    /// The keys a queue keeps besides one hash per job (Bull and BullMQ).
    nonisolated static let ownKeys = ["wait", "active", "paused", "delayed", "prioritized", "waiting-children", "completed", "failed",
                                      "stalled", "stalled-check", "limiter", "priority", "marker", "pc", "meta", "id", "events", "repeat"]

    func refresh() {
        let s = service, q = queue, st = state, start = page * pageSize, n = pageSize
        loading = true
        Task {
            defer { loading = false }
            do {
                let (counts, list) = try await session.perform { (try s.counts(q), try s.jobs(q, state: st, start: start, count: n)) }
                queue.counts = counts
                onQueueChange?(queue)
                jobs = list
                selectedIDs = selectedIDs.filter { id in list.contains { $0.id == id } }
                if let d = detail { loadDetail(d.id) }
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }

    func select(state: BullState) {
        self.state = state
        page = 0
        selectedIDs = []
        detail = nil
        refresh()
    }

    func loadDetail(_ id: String?) {
        guard let id else { detail = nil; return }
        let s = service, q = queue
        Task {
            do { detail = try await session.perform { try s.job(q, id: id) } } catch { self.error = error.localizedDescription }
        }
    }

    private func act(_ label: String, _ work: @escaping @Sendable (BullService, BullQueueInfo) throws -> String?) {
        let s = service, q = queue
        Task {
            do {
                let msg = try await session.perform(origin: .user) { try work(s, q) }
                notice = msg
                refresh()
            } catch { self.error = error.localizedDescription }
        }
    }

    var targetIDs: [String] { selectedIDs.isEmpty ? (detail.map { [$0.id] } ?? []) : Array(selectedIDs) }

    func retry() { let ids = targetIDs; act("Retry") { try $0.retry($1, ids: ids); return String(format: L("Jobs sent back to waiting: %d"), ids.count) } }
    func retryAll() { act("Retry all failed") { String(format: L("Failed jobs sent back to waiting: %d"), try $0.retryAllFailed($1)) } }
    func promote() { let ids = targetIDs; act("Promote") { try $0.promote($1, ids: ids); return String(format: L("Delayed jobs moved to waiting: %d"), ids.count) } }
    func remove() {
        let ids = targetIDs
        act("Remove") { try $0.remove($1, ids: ids); return String(format: L("Jobs removed: %d"), ids.count) }
        detail = nil
        selectedIDs = []
    }
    func clean(olderThanMs: Int64?) { let st = state; act("Clean \(st.title)") { String(format: L("Jobs removed from %@: %d"), L(st.title).lowercased(), try $0.clean($1, state: st, olderThanMs: olderThanMs)) } }
    func togglePause() {
        let paused = queue.isPaused
        act(paused ? "Resume" : "Pause") { s, q in
            if paused { try s.resume(q) } else { try s.pause(q) }
            return paused ? L("Queue resumed") : L("Queue paused")
        }
        queue.isPaused.toggle()
        onQueueChange?(queue)
    }
    func add(name: String, data: String, delayMs: Int64, priority: Int, attempts: Int) {
        act("Add job") { String(format: L("Added job %@"), try $0.add($1, name: name, dataJSON: data, delayMs: delayMs, priority: priority, attempts: attempts)) }
    }
    func updateData(_ id: String, _ json: String) {
        act("Update data") { try $0.updateData($1, id: id, dataJSON: json); return String(format: L("Data of job %@ saved"), id) }
    }

    /// Every 3 s while on. The timer is stopped by `stopAutoRefresh` (the tab is closed or removed, the view goes
    /// away, the connection is closed); one whose model is gone stops itself at its next tick.
    func setAutoRefresh(_ on: Bool) {
        autoRefresh = on
        timer?.invalidate()
        timer = nil
        if on {
            // Scheduled on the main run loop, so it fires on the main thread.
            timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] t in
                guard let self else { t.invalidate(); return }
                MainActor.assumeIsolated { self.autoRefreshTick() }
            }
        }
    }

    /// A tick while a refresh is still running is skipped: refreshes would otherwise pile up on the session's
    /// serial queue behind a slow server.
    private func autoRefreshTick() {
        guard autoRefresh, !loading else { return }
        refresh()
    }

    func stopAutoRefresh() { setAutoRefresh(false) }

    /// The view goes off screen (another tab): the timer stops, the choice stays.
    func pauseAutoRefresh() { timer?.invalidate(); timer = nil }
    /// The view comes on screen: the timer runs again if Auto refresh is on.
    func resumeAutoRefresh() { if autoRefresh && timer == nil { setAutoRefresh(true) } }
    var isPolling: Bool { timer != nil }

    isolated deinit { timer?.invalidate() }
}

struct BullQueueView: View {
    /// Opens the queue information popover of the queue shown (screenshot scenes; the button does the same).
    static let openInfo = Notification.Name("NiuOpenQueueInfo")
    let model: BullQueueModel
    @State private var showAdd = false
    @State private var confirmClean = false
    @State private var showInfo = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().bandDivider()
            stateBar.glassBand()
            Divider().bandDivider()
            if let e = model.error { ErrorBanner(text: e) { model.error = nil } }
            if let n = model.notice { NoticeBanner(text: n) { model.notice = nil } }
            SidePaneSplit(edge: .trailing, width: 400, minWidth: 280, maxWidth: 800) {
                JobDetailView(model: model)
            } main: {
                jobList.frame(minWidth: 380)
            }
        }
        .appSheet(isPresented: $showAdd) {
            AddJobSheet { name, data, delay, prio, attempts in model.add(name: name, data: data, delayMs: delay, priority: prio, attempts: attempts) }
                .environment(\.locale, Localization.locale)
        }
        .alert(String(format: L("Remove every job in %@?"), L(model.state.title).lowercased()), isPresented: $confirmClean) {
            Button("Remove All", role: .destructive) { model.clean(olderThanMs: nil) }
            Button("Older Than 1 Hour") { model.clean(olderThanMs: 3_600_000) }
            Button("Cancel", role: .cancel) {}
        }
        .onAppear { model.resumeAutoRefresh() }
        .onDisappear { model.pauseAutoRefresh() }
        .onReceive(NotificationCenter.default.publisher(for: Self.openInfo)) { _ in showInfo = true; model.info.load() }
    }

    private var header: some View {
        TabHeader(title: model.queue.name, subtitle: "\(model.queue.flavor.rawValue) · \(model.queue.prefix):\(model.queue.name)") {
            if model.queue.isPaused {
                Text("Paused").font(.caption.weight(.semibold)).padding(.horizontal, 7).padding(.vertical, 2)
                    .background(Color.gray.opacity(0.25), in: Capsule())
            }
            if model.loading { ProgressView().controlSize(.small) }
            Toggle("Auto refresh", isOn: Binding(get: { model.autoRefresh }, set: { model.setAutoRefresh($0) }))
                .toggleStyle(.checkbox)
            Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }.iconControl(L("Refresh"))
            Button { showInfo.toggle(); if showInfo { model.info.load() } } label: { Image(systemName: "info.circle") }
                .iconControl(L("Queue information"), help: L("The queue's keys: type, length, memory and expiry"))
                .appPopover(isPresented: $showInfo, arrowEdge: .bottom) {
                    TableInfoPanel(model: model.info).frame(width: 460, height: 520)
                }
            Button { model.togglePause() } label: {
                Label(model.queue.isPaused ? L("Resume") : L("Pause"), systemImage: model.queue.isPaused ? "play.fill" : "pause.fill")
            }
            Button { showAdd = true } label: { Label("Add Job", systemImage: "plus") }
        }
    }

    private var stateBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                ForEach(model.states) { s in
                    let n = model.queue.counts[s] ?? 0
                    Button { model.select(state: s) } label: {
                        HStack(spacing: 5) {
                            Circle().fill(Theme.bullColor(s)).frame(width: 7, height: 7)
                            Text(verbatim: L(s.title)).font(.callout)
                            Text(verbatim: "\(n)").font(.system(size: 11, weight: .semibold, design: .monospaced)).foregroundStyle(n > 0 ? Theme.bullColor(s) : .secondary)
                        }
                        .padding(.horizontal, 10).padding(.vertical, 5)
                        .tabChip(active: model.state == s)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
        }
    }

    private var jobList: some View {
        let w = BullJobColumns.current
        return VStack(spacing: 0) {
            Table(model.jobs, selection: Binding(get: { model.selectedIDs }, set: { ids in
                model.selectedIDs = ids
                if ids.count == 1 { model.loadDetail(ids.first) }
            })) {
                TableColumn(L("ID")) { j in Text(verbatim: j.id).font(BullJobColumns.idFont).help(j.id) }
                    .width(min: w.id.min, ideal: w.id.ideal, max: w.id.max)
                TableColumn(L("Name")) { j in Text(verbatim: j.name).font(BullJobColumns.nameFont).lineLimit(1).truncationMode(.middle).help(j.name) }
                    .width(min: w.name.min, ideal: w.name.ideal, max: w.name.max)
                TableColumn(L("Created")) { j in Text(verbatim: formatMillis(j.timestamp)).font(BullJobColumns.smallFont).foregroundStyle(.secondary) }
                    .width(min: w.created.min, ideal: w.created.ideal, max: w.created.max)
                TableColumn(L("Attempts")) { j in Text(verbatim: "\(j.attemptsMade)").font(BullJobColumns.smallFont) }
                    .width(min: w.attempts.min, ideal: w.attempts.ideal, max: w.attempts.max)
                TableColumn(model.state == .failed ? L("Reason") : (model.state == .delayed ? L("Runs at") : L("Progress"))) { j in
                    Group {
                        if model.state == .failed { Text(verbatim: j.failedReason ?? "").foregroundStyle(.red).help(j.failedReason ?? "") }
                        else if model.state == .delayed { Text(verbatim: formatMillis(j.timestamp + j.delay)) }
                        else { Text(verbatim: j.progress) }
                    }.font(BullJobColumns.smallFont).lineLimit(1)
                }
                .width(min: w.restMin, ideal: w.restMin * 2)
            }
            .contextMenu(forSelectionType: String.self) { ids in
                Button("Retry") { model.selectedIDs = ids; model.retry() }.disabled(!(model.state == .failed || model.state == .completed))
                Button("Promote") { model.selectedIDs = ids; model.promote() }.disabled(model.state != .delayed)
                Divider()
                Button("Remove", role: .destructive) { model.selectedIDs = ids; model.remove() }
            }
            Divider()
            BottomBar {
                if model.state == .failed || model.state == .completed {
                    Button("Retry") { model.retry() }.disabled(model.targetIDs.isEmpty)
                }
                if model.state == .failed {
                    Button("Retry All Failed") { model.retryAll() }.disabled((model.queue.counts[.failed] ?? 0) == 0)
                }
                if model.state == .delayed { Button("Promote") { model.promote() }.disabled(model.targetIDs.isEmpty) }
                Button("Remove") { model.remove() }.disabled(model.targetIDs.isEmpty)
                if [.completed, .failed, .waiting, .delayed, .paused, .prioritized].contains(model.state) {
                    Button("Clean…") { confirmClean = true }.disabled((model.queue.counts[model.state] ?? 0) == 0)
                }
                Spacer()
                let total = model.queue.counts[model.state] ?? 0
                Text(verbatim: total == 0 ? L("No jobs") : String(format: L("%d–%d of %d"), model.page * model.pageSize + 1, min(total, (model.page + 1) * model.pageSize), total))
                    .monospacedDigit().foregroundStyle(.secondary)
                Button { model.page -= 1; model.refresh() } label: { Image(systemName: "chevron.left") }.disabled(model.page == 0)
                    .iconControl(L("Previous page"))
                Button { model.page += 1; model.refresh() } label: { Image(systemName: "chevron.right") }
                    .disabled((model.page + 1) * model.pageSize >= total)
                    .iconControl(L("Next page"))
            }
        }
    }
}

struct JobDetailView: View {
    let model: BullQueueModel
    @State private var dataText = ""
    @State private var section = "Data"
    /// Pretty-printed copies of the job's JSON, made when the job changes rather than on every redraw
    /// (each keystroke in the data editor and each auto refresh redraws this view).
    @State private var prettyData = ""
    @State private var prettyOpts = ""
    @State private var prettyResult = ""

    var body: some View {
        VStack(spacing: 0) {
            if let j = model.detail {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text(verbatim: String(format: L("Job %@"), j.id)).font(.headline)
                        Text(verbatim: j.name).foregroundStyle(.secondary)
                        Spacer()
                        if let s = j.state {
                            Text(verbatim: L(s.title)).font(.caption.weight(.semibold)).foregroundStyle(Theme.bullColor(s))
                                .padding(.horizontal, 6).padding(.vertical, 2).background(Theme.bullColor(s).opacity(0.12), in: Capsule())
                        }
                    }
                    Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 2) {
                        row(L("Created"), formatMillis(j.timestamp))
                        row(L("Processed"), formatMillis(j.processedOn))
                        row(L("Finished"), formatMillis(j.finishedOn))
                        row(L("Attempts"), "\(j.attemptsMade)" + (j.priority > 0 ? " · " + String(format: L("priority %d"), j.priority) : "")
                            + (j.delay > 0 ? " · " + String(format: L("delay %d ms"), Int(j.delay)) : ""))
                        if !j.progress.isEmpty && j.progress != "0" { row(L("Progress"), j.progress) }
                        if let p = j.parent { row(L("Parent"), p) }
                    }
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .glassBand()
                Divider().bandDivider()
                SegmentedPicker(selection: $section, options: [("Data", L("Data")), ("Options", L("Options"))]
                                + (j.failedReason != nil || !j.stacktrace.isEmpty ? [("Error", L("Error"))] : [])
                                + (j.returnValue != nil ? [("Result", L("Result"))] : [])
                                + [("Logs", String(format: L("Logs (%d)"), j.logs.count))])
                    .padding(8)
                switch section {
                case "Options": CodeEditor(text: .constant(prettyOpts), language: .json, editable: false)
                case "Error":
                    CodeEditor(text: .constant(([j.failedReason ?? ""] + j.stacktrace).joined(separator: "\n\n")), language: .plain, editable: false)
                case "Result": CodeEditor(text: .constant(prettyResult), language: .json, editable: false)
                case "Logs": CodeEditor(text: .constant(j.logs.joined(separator: "\n")), language: .plain, editable: false)
                default:
                    VStack(spacing: 0) {
                        CodeEditor(text: $dataText, language: .json)
                        Divider()
                        BottomBar {
                            Spacer()
                            Button("Save Data") {
                                if let d = dataText.data(using: .utf8), (try? JSONSerialization.jsonObject(with: d, options: .fragmentsAllowed)) != nil {
                                    model.updateData(j.id, dataText)
                                } else { model.error = L("The job data is not valid JSON.") }
                            }
                            .disabled(prettyData == dataText)
                        }
                    }
                }
            } else {
                Text("Select a job to see its data, options, error and logs").font(.system(size: 12))
                    .foregroundStyle(.tertiary).multilineTextAlignment(.center).padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: model.detail?.id) { _, _ in syncData() }
        .onChange(of: model.detail?.data) { _, _ in syncData() }
        .onChange(of: model.detail?.opts) { _, o in prettyOpts = prettyJSONIfPossible(o ?? "") }
        .onChange(of: model.detail?.returnValue) { _, r in prettyResult = prettyJSONIfPossible(r ?? "") }
        .onAppear { syncData() }
    }

    private func syncData() {
        prettyData = prettyJSONIfPossible(model.detail?.data ?? "")
        prettyOpts = prettyJSONIfPossible(model.detail?.opts ?? "")
        prettyResult = prettyJSONIfPossible(model.detail?.returnValue ?? "")
        dataText = prettyData
        if let j = model.detail, section == "Data", j.state == .failed, j.failedReason != nil { section = "Error" }
    }

    @ViewBuilder private func row(_ k: String, _ v: String) -> some View {
        GridRow {
            Text(verbatim: k).font(.callout).foregroundStyle(.secondary)
            Text(verbatim: v).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
        }
    }
}

struct AddJobSheet: View {
    var onAdd: (String, String, Int64, Int, Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = "manual"
    @State private var data = "{\n  \n}"
    @State private var delay = ""
    @State private var priority = ""
    @State private var attempts = "1"
    @State private var invalid = false

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add a job").font(.headline)
            Form {
                TextField("Name", text: $name)
                TextField("Delay (ms)", text: $delay, prompt: Text(verbatim: "0"))
                TextField("Priority", text: $priority, prompt: Text("none (1 is highest)"))
                TextField("Attempts", text: $attempts)
            }
            Text("Data (JSON)").font(.system(size: 11)).foregroundStyle(.secondary)
            CodeEditor(text: $data, language: .json).frame(height: 160)
                .overlay(RoundedRectangle(cornerRadius: 4).stroke(invalid ? Color.red : Color(nsColor: .separatorColor)))
            HStack {
                if invalid { Text("Not valid JSON").foregroundStyle(.red).font(.caption) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add") {
                    guard let d = data.data(using: .utf8), (try? JSONSerialization.jsonObject(with: d, options: .fragmentsAllowed)) != nil else { invalid = true; return }
                    onAdd(name, data, Int64(delay) ?? 0, Int(priority) ?? 0, max(1, Int(attempts) ?? 1))
                    dismiss()
                }
                .primaryAction()
            }
        }
        .padding(18)
        .frame(width: 460)
    }
}

/// The job table's first four columns, just as wide as what they show (in the app's language): ID for a 7-digit id
/// and its title, Name for a typical job name (about 24 characters; a longer one is cut in the middle, whole in its
/// tooltip), Created for a whole timestamp, Attempts for its title. Each one's widest is its ideal, so however wide
/// the window, every point past them goes to the last column (Reason, Runs at or Progress: SwiftUI's table spreads
/// the room it has over the columns that can still grow, and only that one can). A drag still makes one narrower, as
/// before; narrowing the window shrinks them all down to their minimums, as before.
struct BullJobColumns: Equatable {
    struct Width: Equatable {
        let min: CGFloat
        let ideal: CGFloat
        let max: CGFloat
    }
    let id: Width
    let name: Width
    let created: Width
    let attempts: Width
    /// The last column's minimum (it has no maximum).
    let restMin: CGFloat

    static let idFont = Font.system(size: 11, design: .monospaced)
    static let nameFont = Font.system(size: 12)
    static let smallFont = Font.system(size: 11)
    /// What the widths are measured on: the cells' fonts, the header's (measured: the table's header cells are
    /// 11 pt system), the room a header's title needs around it, a typical job name and the timestamp's longest form.
    static let headerPadding: CGFloat = 12
    static let typicalName = "send-welcome-email-retry"
    static let widestTimestamp = "2026-12-28 23:58:58"

    /// The widths for the column titles of the app's language (made once per language).
    @MainActor static var current: BullJobColumns {
        let titles = [L("ID"), L("Name"), L("Created"), L("Attempts")]
        if let c = cache, c.titles == titles { return c.columns }
        let columns = make(titles: titles)
        cache = (titles, columns)
        return columns
    }
    @MainActor private static var cache: (titles: [String], columns: BullJobColumns)?

    /// Pure but for the fonts' metrics: tested.
    static func make(titles: [String]) -> BullJobColumns {
        func text(_ s: String, _ f: NSFont) -> CGFloat { ceil((s as NSString).size(withAttributes: [.font: f]).width) + 2 }
        let header = NSFont.systemFont(ofSize: 11)
        func title(_ i: Int) -> CGFloat { i < titles.count ? text(titles[i], header) + headerPadding : 0 }
        let mono = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let small = NSFont.systemFont(ofSize: 11)
        let id = max(title(0), text("8888888", mono))
        let name = max(title(1), text(typicalName, NSFont.systemFont(ofSize: 12)))
        let created = max(title(2), text(widestTimestamp, small))
        let attempts = max(title(3), text("888", small))
        return BullJobColumns(id: Width(min: min(40, id), ideal: id, max: id),
                              name: Width(min: min(60, name), ideal: name, max: name),
                              created: Width(min: min(90, created), ideal: created, max: created),
                              attempts: Width(min: min(40, attempts), ideal: attempts, max: attempts),
                              restMin: 160)
    }
}
