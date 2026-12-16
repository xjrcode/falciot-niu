import SwiftUI
import AppKit

/// What the board of a database's Bull queues shows, as data (pure, checked by `SelfTestQueueBoard`): the parent's name,
/// the states it filters by, one card per queue with its counts, the queues a filter keeps, the totals and the bar.
enum QueueBoard {
    /// The name of the sidebar row the queues are under, and the board's title: "BullMQ" when every queue found is
    /// BullMQ, "Bull" otherwise (Bull only, or both).
    static func title(_ queues: [BullQueueInfo]) -> String {
        let mq = !queues.isEmpty && queues.allSatisfy { $0.flavor == .bullmq }
        return mq ? BullFlavor.bullmq.rawValue : BullFlavor.bull.rawValue
    }

    /// The board's filters after All, in this order.
    static let order: [BullState] = [.active, .waiting, .waitingChildren, .prioritized, .completed, .failed, .delayed, .paused]

    /// The states the board filters by: those the driver counts for at least one of the queues (Bull keeps no
    /// prioritized or waiting-children set, so a board of Bull queues only has no such filter).
    static func states(_ queues: [BullQueueInfo]) -> [BullState] {
        let counted = Set(queues.flatMap { BullState.states(for: $0.flavor) })
        return order.filter { counted.contains($0) }
    }

    /// One card per queue, in the queues' order: the counts last read for it (`counts`), else the ones found with the
    /// queue; none when its last read failed (`errors`).
    static func cards(_ queues: [BullQueueInfo], counts: [String: [BullState: Int]], errors: [String: String]) -> [QueueBoardCard] {
        queues.map { q in
            if let e = errors[q.id] { return QueueBoardCard(queue: q, counts: nil, error: e) }
            return QueueBoardCard(queue: q, counts: counts[q.id] ?? q.counts, error: nil)
        }
    }

    /// The cards a filter keeps: every one for All (nil), else those with jobs in that state.
    static func shown(_ cards: [QueueBoardCard], filter: BullState?) -> [QueueBoardCard] {
        guard let s = filter else { return cards }
        return cards.filter { ($0.counts?[s] ?? 0) > 0 }
    }

    /// The jobs in each state across the cards whose counts are known.
    static func totals(_ cards: [QueueBoardCard]) -> [BullState: Int] {
        var out: [BullState: Int] = [:]
        for c in cards { for (s, n) in c.counts ?? [:] { out[s, default: 0] += n } }
        return out
    }

    /// The bar's parts in points, left to right, out of `width`, in proportion to the jobs: completed (green), active
    /// (orange), pending (blue: waiting, prioritized, waiting children, delayed and paused) and failed (red). So a job
    /// that comes in shows as blue, turns orange while it runs and ends in green or red. Parts without jobs are left
    /// out; none at all when the queue has no jobs (or its counts are unknown), which leaves the grey track. A part
    /// with jobs is at least `minPart` wide, so one job among thousands still shows: what the small parts gain is
    /// taken from the widest one.
    static func bar(_ counts: [BullState: Int]?, width: CGFloat, minPart: CGFloat = 3) -> [QueueBarSegment] {
        guard let counts, width > 0 else { return [] }
        let jobs = QueueBarPart.allCases.map { part in (part, part.states.reduce(0) { $0 + (counts[$1] ?? 0) }) }.filter { $0.1 > 0 }
        let total = jobs.reduce(0) { $0 + $1.1 }
        guard total > 0 else { return [] }
        var widths = jobs.map { max(width * CGFloat($0.1) / CGFloat(total), minPart) }
        let over = widths.reduce(0, +) - width
        if over > 0, let widest = widths.indices.max(by: { widths[$0] < widths[$1] }) { widths[widest] = max(widths[widest] - over, minPart) }
        return zip(jobs, widths).map { QueueBarSegment(part: $0.0.0, width: $0.1) }
    }

    /// A count in the app's language, thousands separated.
    static func number(_ n: Int) -> String { n.formatted(.number.locale(Localization.locale)) }

    /// "1 Job", "1,234 Jobs".
    static func jobs(_ n: Int) -> String { n == 1 ? L("1 Job") : String(format: L("%@ Jobs"), number(n)) }
}

/// What the bar of a queue tells apart, in the order drawn.
enum QueueBarPart: CaseIterable {
    case completed, active, pending, failed
    var states: [BullState] {
        switch self {
        case .completed: return [.completed]
        case .active: return [.active]
        case .pending: return [.waiting, .prioritized, .waitingChildren, .delayed, .paused]
        case .failed: return [.failed]
        }
    }
    var color: Color {
        switch self {
        case .completed: return Theme.bullHealthy
        case .active: return Theme.bullActive
        case .pending: return Theme.bullPending
        case .failed: return Theme.bullFailed
        }
    }
}

struct QueueBarSegment: Equatable {
    let part: QueueBarPart
    let width: CGFloat
}

/// One queue on the board.
struct QueueBoardCard: Identifiable, Equatable {
    let queue: BullQueueInfo
    /// The counts last read; nil when the last read failed (`error` says why).
    let counts: [BullState: Int]?
    let error: String?
    var id: String { queue.id }
    /// Every job of the queue; nil when its counts are unknown.
    var total: Int? { counts.map { $0.values.reduce(0, +) } }
    var failed: Int { counts?[.failed] ?? 0 }
}

/// The board of one Redis database's queues: a card per queue with its counts, and filters by state. Counts are read
/// off the main thread (each queue on its own, with `BullService.counts`, on the database's session queue), when the
/// board appears, with Reload (⌘R) and the Refresh button, and every 3 s while Auto refresh is on (as a queue's tab).
/// A queue whose read fails shows "–" with the error in its tooltip; the others are shown as their reads come back.
@Observable @MainActor
final class QueueBoardModel {
    let space: DatabaseSpace
    /// nil: All.
    var filter: BullState?
    private(set) var counts: [String: [BullState: Int]] = [:]
    private(set) var errors: [String: String] = [:]
    /// The queues whose counts are being read.
    private(set) var reading: Set<String> = []
    /// The person's choice, on by default: the board is there to watch the queues move. The timer itself only runs
    /// while the board is on screen (`resumeAutoRefresh`, `pauseAutoRefresh`).
    var autoRefresh = true
    @ObservationIgnored private var timer: Timer?
    @ObservationIgnored private var generation = 0
    /// Reads one queue's counts. By default `BullService.counts` on the database's session (its queue, never the main
    /// thread); the self-test and the screenshot scenes give their own.
    @ObservationIgnored let read: @MainActor (BullQueueInfo) async throws -> [BullState: Int]
    /// Opens a queue's tab, as its sidebar row does (set by the workspace).
    @ObservationIgnored var open: (@MainActor (BullQueueInfo) -> Void)?

    init(space: DatabaseSpace, read: (@MainActor (BullQueueInfo) async throws -> [BullState: Int])? = nil) {
        self.space = space
        self.read = read ?? Self.reader(space.session)
    }

    /// `BullService.counts` on `session`'s queue.
    static func reader(_ session: DBSession) -> @MainActor (BullQueueInfo) async throws -> [BullState: Int] {
        guard let d = session.redis else { return { _ in throw DBError("Not a Redis connection") } }
        let service = BullService(redis: d)
        return { q in try await session.perform { try service.counts(q) } }
    }

    var queues: [BullQueueInfo] { space.queues }
    var title: String { QueueBoard.title(queues) }
    var cards: [QueueBoardCard] { QueueBoard.cards(queues, counts: counts, errors: errors) }
    var loading: Bool { !reading.isEmpty }

    /// Reads every queue's counts again, each on its own: a card changes as soon as its own read comes back, and one
    /// that fails or takes long leaves the others alone (until then a card keeps the counts it had). A refresh started
    /// while one runs replaces it: the older reads that come back later are dropped.
    func refresh() {
        generation += 1
        let g = generation, read = self.read
        let list = queues
        reading = Set(list.map(\.id))
        for q in list {
            Task {
                do {
                    let c = try await read(q)
                    guard g == generation else { return }
                    counts[q.id] = c
                    errors[q.id] = nil
                    // The sidebar's row of the queue shows the same numbers (as a queue's own tab does).
                    var info = q
                    info.counts = c
                    space.updateQueue(info)
                } catch {
                    guard g == generation else { return }
                    errors[q.id] = error.localizedDescription
                }
                reading.remove(q.id)
            }
        }
    }

    /// Every 3 s while on, as a queue's tab; a tick while a refresh still runs is skipped. Stopped when the tab is
    /// closed or removed, when the view goes away and when the connection is closed.
    func setAutoRefresh(_ on: Bool) {
        autoRefresh = on
        timer?.invalidate()
        timer = nil
        if on {
            timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] t in
                guard let self else { t.invalidate(); return }
                MainActor.assumeIsolated { self.autoRefreshTick() }
            }
        }
    }

    private func autoRefreshTick() {
        guard autoRefresh, !loading else { return }
        refresh()
    }

    func stopAutoRefresh() { setAutoRefresh(false) }

    /// The board goes off screen (another tab): the timer stops, the choice stays.
    func pauseAutoRefresh() { timer?.invalidate(); timer = nil }
    /// The board comes on screen: the timer runs again if Auto refresh is on.
    func resumeAutoRefresh() { if autoRefresh && timer == nil { setAutoRefresh(true) } }
    var isPolling: Bool { timer != nil }

    isolated deinit { timer?.invalidate() }
}

struct QueueBoardView: View {
    let model: QueueBoardModel

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider().bandDivider()
            filters.glassBand()
            Divider().bandDivider()
            grid
        }
        .onAppear { model.refresh(); model.resumeAutoRefresh() }
        .onDisappear { model.pauseAutoRefresh() }
    }

    private var header: some View {
        let queues = model.queues
        let prefixes = Array(Set(queues.map(\.prefix))).sorted().joined(separator: ", ")
        let subtitle = String(format: L("%d queues"), queues.count) + (prefixes.isEmpty ? "" : " · " + prefixes)
        return TabHeader(title: model.title, subtitle: subtitle) {
            if model.loading { ProgressView().controlSize(.small) }
            Toggle("Auto refresh", isOn: Binding(get: { model.autoRefresh }, set: { model.setAutoRefresh($0) }))
                .toggleStyle(.checkbox)
            Button { model.refresh() } label: { Image(systemName: "arrow.clockwise") }.iconControl(L("Refresh"))
        }
    }

    private var filters: some View {
        let cards = model.cards
        let totals = QueueBoard.totals(cards)
        let all = cards.compactMap(\.total).reduce(0, +)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 4) {
                QueueBoardFilterChip(title: L("All"), color: Color.paletteIcon, count: all, active: model.filter == nil) {
                    model.filter = nil
                }
                ForEach(QueueBoard.states(model.queues)) { s in
                    QueueBoardFilterChip(title: L(s.title), color: Theme.bullColor(s), count: totals[s] ?? 0, active: model.filter == s) {
                        model.filter = s
                    }
                }
            }
            .padding(.horizontal, 14).padding(.vertical, 8)
        }
    }

    @ViewBuilder private var grid: some View {
        let shown = QueueBoard.shown(model.cards, filter: model.filter)
        if shown.isEmpty {
            Text(verbatim: model.queues.isEmpty ? L("No queues") : L("No queue has jobs in this state"))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: QueueBoardCardView.minWidth, maximum: QueueBoardCardView.maxWidth),
                                             spacing: 12, alignment: .top)],
                          alignment: .leading, spacing: 12) {
                    ForEach(shown) { card in
                        QueueBoardCardView(card: card, open: { model.open?(card.queue) },
                                          reload: { Task { await model.space.loadItems() } })
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

/// A filter of the board: the state's dot, its name and, when not zero, how many jobs the queues have in it.
private struct QueueBoardFilterChip: View {
    let title: String
    let color: Color
    let count: Int
    let active: Bool
    let choose: @MainActor () -> Void

    var body: some View {
        Button { choose() } label: {
            HStack(spacing: 5) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(verbatim: title).font(.callout)
                if count > 0 {
                    Text(verbatim: QueueBoard.number(count)).font(.system(size: 11, weight: .semibold)).monospacedDigit()
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .tabChip(active: active)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

/// One queue: its name (and Paused), the bar of its jobs (green not failed, red failed, the grey track alone when
/// there are none), the failed count and the total. A click opens the queue; the menu has its sidebar row's actions.
struct QueueBoardCardView: View {
    /// The cards' width: as many columns as fit, each between these.
    static let minWidth: CGFloat = 300
    static let maxWidth: CGFloat = 330
    let card: QueueBoardCard
    let open: @MainActor () -> Void
    let reload: @MainActor () -> Void
    @State private var hovering = false
    @Environment(\.liquidGlass) private var glass

    /// The card's shape: rounder as a glass panel.
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: glass ? 14 : 10, style: .continuous) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(verbatim: card.queue.name).font(.system(size: 13, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                if card.queue.isPaused {
                    Text("Paused").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
                        .padding(.horizontal, 6).padding(.vertical, 1)
                        .background(Color.gray.opacity(0.2), in: Capsule())
                        .fixedSize()
                }
                Spacer(minLength: 0)
            }
            QueueBoardBar(counts: card.counts)
            HStack(spacing: 5) {
                if card.failed > 0 {
                    Circle().fill(Theme.bullFailed).frame(width: 6, height: 6)
                    Text(verbatim: L(BullState.failed.title)).textCase(.uppercase).font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.bullFailed)
                    Text(verbatim: QueueBoard.number(card.failed)).font(.caption.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(Theme.bullFailed)
                }
                Spacer(minLength: 4)
                Text(verbatim: card.total.map(QueueBoard.jobs) ?? "–").font(.caption).monospacedDigit().foregroundStyle(.secondary)
            }
        }
        .padding(12)
        .background {
            // With Liquid Glass the card is a glass panel, drawn behind its text like the bands' (`chromeSurface()`);
            // a glass container around the grid would draw the glass over the text. Otherwise the flat card.
            if glass { Color.clear.glassEffect(.regular, in: shape) } else { shape.fill(Theme.bullCard) }
        }
        .overlay(shape.strokeBorder(Color.primary.opacity(glass ? (hovering ? 0.16 : 0) : (hovering ? 0.22 : 0.1)), lineWidth: 1))
        .contentShape(shape)
        .onHover { hovering = $0 }
        .onTapGesture { open() }
        .help(card.error.map { String(format: L("Could not read the counts of %@: %@"), card.queue.name, $0) } ?? card.queue.name)
        .contextMenu {
            Button("Open") { open() }
            Button("Reload Queues") { reload() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { open() }
    }
}

/// The thin bar under a queue's name (`QueueBoard.bar`): a 1 pt gap of the card's colour between parts, so they
/// stay apart whatever colours one sees. Widths animate, so jobs moving between states are seen moving.
private struct QueueBoardBar: View {
    let counts: [BullState: Int]?
    @Environment(\.liquidGlass) private var glass

    var body: some View {
        GeometryReader { geo in
            let parts = QueueBoard.bar(counts, width: geo.size.width)
            ZStack(alignment: .leading) {
                Rectangle().fill(glass ? AnyShapeStyle(Color.primary.opacity(0.1)) : AnyShapeStyle(Theme.bullTrack))
                HStack(spacing: 0) {
                    ForEach(Array(parts.enumerated()), id: \.element.part) { i, seg in
                        seg.part.color.frame(width: seg.width)
                            .overlay(alignment: .leading) {
                                if i > 0 { (glass ? Color.white.opacity(0.7) : Theme.bullCard).frame(width: 1) }
                            }
                    }
                }
                // As glass the bar is a thicker, lit tube: a highlight along the top and a soft edge.
                if glass {
                    LinearGradient(colors: [.white.opacity(0.45), .white.opacity(0.05), .black.opacity(0.08)], startPoint: .top, endPoint: .bottom)
                        .allowsHitTesting(false)
                }
            }
            .animation(.easeInOut(duration: 0.35), value: parts)
        }
        .frame(height: glass ? 8 : 5)
        .clipShape(Capsule())
        .overlay { if glass { Capsule().strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5) } }
        .accessibilityHidden(true)
    }
}
