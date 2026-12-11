import SwiftUI

/// The Info panel's state: read once when first shown (and on Reload), off the main thread; the exact count only when
/// the person asks for it.
@Observable @MainActor
final class TableInfoModel {
    private(set) var info: TableInfo?
    private(set) var loading = false
    private(set) var error: String?
    /// The exact count, when asked for and done.
    private(set) var exact: Int64?
    private(set) var exactTook: TimeInterval = 0
    private(set) var countStarted: Date?
    private(set) var countError: String?
    /// The count was left running (Stop Waiting): the server may still be on it.
    private(set) var countLeft = false

    @ObservationIgnored private let read: @MainActor () async throws -> TableInfo
    @ObservationIgnored private let count: (@MainActor () async throws -> Int64)?
    @ObservationIgnored private var token = 0
    @ObservationIgnored private var countToken = 0

    /// `count`: nil where the number is exact already or counting would cost (BigQuery: a billed query job).
    init(read: @escaping @MainActor () async throws -> TableInfo, count: (@MainActor () async throws -> Int64)?) {
        self.read = read
        self.count = count
    }

    var canCount: Bool { count != nil && info?.rowsExact != true }

    /// Reads it the first time the panel is shown.
    func loadIfNeeded() { if info == nil, !loading, error == nil { load() } }

    /// Reads it again (Reload, Retry). The exact count read before is kept apart: it is dropped, as it may be old.
    func load() {
        token &+= 1
        let t = token
        loading = true
        error = nil
        Task {
            do {
                let i = try await read()
                guard t == token else { return }
                info = i
                exact = nil
                countError = nil
            } catch {
                guard t == token else { return }
                self.error = error.localizedDescription
            }
            loading = false
        }
    }

    func countExactly() {
        guard let count, countStarted == nil else { return }
        countToken &+= 1
        let t = countToken, started = Date()
        countStarted = started
        countError = nil
        countLeft = false
        Task {
            do {
                let n = try await count()
                guard t == countToken else { return }
                exact = n
                exactTook = Date().timeIntervalSince(started)
            } catch {
                guard t == countToken else { return }
                countError = error.localizedDescription
            }
            countStarted = nil
        }
    }

    /// Stops waiting for the count (the server may go on with it; the connection's next request waits for it).
    func stopCounting() {
        guard countStarted != nil else { return }
        countToken &+= 1
        countStarted = nil
        countLeft = true
    }
}

/// The Info panel: the rows (from the catalog, exact on demand), then sizes, structure, storage and activity, each a
/// group of label / value lines. A fact that could not be read says "Not available" with the reason in its help.
struct TableInfoPanel: View {
    let model: TableInfoModel

    var body: some View {
        Group {
            if let info = model.info {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        rows(info)
                        ForEach(info.groups) { g in group(g) }
                    }
                    .padding(20)
                    .frame(maxWidth: 720, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .overlay(alignment: .topTrailing) {
                    if model.loading { ProgressView().controlSize(.small).padding(12) }
                }
            } else if let e = model.error {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle").font(.title2).foregroundStyle(.secondary)
                    Text("The information could not be read.").font(.headline)
                    Text(verbatim: e).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled)
                    Button("Retry") { model.load() }
                }
                .padding(24).frame(maxWidth: 480).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Reading the information…").font(.callout).foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityElement(children: .combine)
            }
        }
        .onAppear { model.loadIfNeeded() }
    }

    private func rows(_ info: TableInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: info.rowsLabel).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                if let n = model.exact {
                    Text(verbatim: n.formatted()).font(.system(size: 28, weight: .semibold)).monospacedDigit().textSelection(.enabled)
                } else {
                    switch info.rows {
                    case .count(let n)?:
                        Text(verbatim: (info.rowsExact ? "" : "≈ ") + n.formatted())
                            .font(.system(size: 28, weight: .semibold)).monospacedDigit().textSelection(.enabled)
                    case .unavailable(let why)?:
                        Text("Not available").font(.title3).foregroundStyle(.tertiary).help(why)
                    default:
                        Text("Not kept by the catalog").font(.title3).foregroundStyle(.tertiary)
                    }
                }
                if model.canCount {
                    if model.countStarted != nil {
                        ProgressView().controlSize(.small)
                        CountSeconds(started: model.countStarted)
                        Button("Stop Waiting") { model.stopCounting() }
                    } else {
                        Button(model.exact == nil ? L("Count Exactly") : L("Count Again")) { model.countExactly() }
                            .help(L("Counts every row with SELECT COUNT(*): on a large table this can take a while and load the server."))
                    }
                }
            }
            Group {
                if model.exact != nil {
                    Text(verbatim: String(format: L("Counted exactly in %@."), String(format: "%.2f s", model.exactTook)))
                } else if !info.rowsSource.isEmpty {
                    Text(verbatim: info.rowsSource)
                }
            }
            .font(.caption).foregroundStyle(.secondary)
            if let e = model.countError {
                Text(verbatim: String(format: L("The count failed: %@"), e)).font(.caption).foregroundStyle(.red).textSelection(.enabled)
            } else if model.countLeft {
                Text("Stopped waiting. The server may still be counting; the next request starts after it.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func group(_ g: TableInfo.Group) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: g.title).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 5) {
                ForEach(g.facts) { f in
                    GridRow {
                        Text(verbatim: f.label).foregroundStyle(.secondary).gridColumnAlignment(.trailing)
                            .lineLimit(1).truncationMode(.middle).frame(maxWidth: 260, alignment: .trailing)
                        value(f.value)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(Color(nsColor: .separatorColor), lineWidth: 0.5))
        }
    }

    @ViewBuilder private func value(_ v: TableInfo.Value) -> some View {
        switch v {
        case .count(let n): Text(verbatim: n.formatted()).monospacedDigit().textSelection(.enabled)
        case .bytes(let n):
            Text(verbatim: formatBytes(n)).monospacedDigit().textSelection(.enabled)
                .help(String(format: L("%@ bytes"), n.formatted()))
        case .text(let s): Text(verbatim: s).textSelection(.enabled).lineLimit(4)
        case .date(let d): Text(d, format: .dateTime.year().month().day().hour().minute().second()).textSelection(.enabled)
        case .duration(let ms): Text(verbatim: TableInfoReader.durationText(ms)).monospacedDigit()
        case .unavailable(let why):
            Text("Not available").foregroundStyle(.tertiary)
                .help(why.isEmpty ? L("The server did not give this.") : why)
                .accessibilityValue(why)
        }
    }
}

/// "12 s" since `started`, ticking once a second.
private struct CountSeconds: View {
    let started: Date?
    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            Text(verbatim: "\(Int(ctx.date.timeIntervalSince(started ?? ctx.date))) s").monospacedDigit().foregroundStyle(.secondary)
        }
    }
}
