import SwiftUI
import AppKit

/// PostgreSQL replication slots of the server: the WAL each keeps, the inactive ones that keep a lot flagged, and
/// Drop Slot… through Review Changes.
@Observable @MainActor
final class SlotsTabModel {
    let session: DBSession
    let driver: SQLDriver
    @ObservationIgnored weak var workspace: DatabaseSpace?
    var snapshot = ReplicationSlotsSnapshot()
    var error: String?
    var loading = false
    var selection: String?
    var sortOrder = [KeyPathComparator(\ReplicationSlot.retainedSortKey, order: .reverse)]

    init(session: DBSession, driver: SQLDriver, workspace: DatabaseSpace?) {
        self.session = session
        self.driver = driver
        self.workspace = workspace
        reload()
    }

    func reload() {
        let d = driver
        loading = true
        Task {
            defer { loading = false }
            do {
                snapshot = try await session.perform(origin: .user) { try ReplicationSlots.load(d) }
                error = nil
            } catch { self.error = error.localizedDescription }
        }
    }

    var slots: [ReplicationSlot] { snapshot.slots.sorted(using: sortOrder) }
    var selected: ReplicationSlot? { snapshot.slots.first { $0.name == selection } }
    var stale: [ReplicationSlot] { snapshot.slots.filter { $0.isStale() } }

    static func dropKey(_ name: String) -> String { "pg.slot.drop:" + name }
    func dropStaged(_ name: String) -> Bool { workspace?.staged.item(Self.dropKey(name)) != nil }

    /// Refused while the slot is active (a walsender or a client holds it).
    func stageDrop(_ s: ReplicationSlot) {
        guard !s.active, let ws = workspace else { return }
        ws.staged.stage(key: Self.dropKey(s.name), subject: "pg.slot:" + s.name, label: s.name, icon: "point.3.connected.trianglepath.dotted",
                        scope: .server, ReplicationSlots.drop(s.name))
        ws.reviewing = true
    }
}

/// WAL sizes as PostgreSQL writes them (1 GB = 1024 MB).
func walBytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .memory) }

extension ReplicationSlot {
    var retainedSortKey: Int64 { retainedBytes ?? -1 }
    var databaseSortKey: String { database ?? "" }
    var activeSortKey: Int { active ? 1 : 0 }
}

struct SlotsTabView: View {
    @Bindable var model: SlotsTabModel

    private var subtitle: String {
        var parts = [String(format: L("%d slots"), model.snapshot.slots.count)]
        if model.snapshot.standby { parts.append(L("standby: retained WAL counted from the last WAL received")) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 0) {
            TabHeader(title: L("Replication Slots"), subtitle: subtitle) {
                if model.loading { ProgressView().controlSize(.small) }
                Button { model.reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                Button(role: .destructive) { if let s = model.selected { model.stageDrop(s) } } label: {
                    Label("Drop Slot…", systemImage: "trash")
                }
                .disabled(model.selected == nil || model.selected?.active == true || model.selected.map { model.dropStaged($0.name) } == true)
                .help(model.selected?.active == true ? L("An active slot cannot be dropped: stop its consumer first")
                                                     : L("Adds the drop to Review Changes and opens it; nothing runs until Apply"))
            }
            Divider()
            if let e = model.error { ErrorBanner(text: e) { model.error = nil }; Divider() }
            if !model.stale.isEmpty {
                let total = model.stale.reduce(Int64(0)) { $0 + ($1.retainedBytes ?? 0) }
                warning(String(format: L("%d inactive slots keep %@ of WAL that the server cannot remove while they exist (flagged from %@ each)."),
                               model.stale.count, walBytes(total), walBytes(ReplicationSlots.staleThreshold)))
            }
            if let e = model.snapshot.retainedError {
                warning(L("The retained WAL could not be measured on this server:") + " " + e)
            }
            Table(model.slots, selection: $model.selection, sortOrder: $model.sortOrder) {
                TableColumn(L("Slot"), value: \.name) { s in
                    HStack(spacing: 5) {
                        if s.isStale() {
                            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                                .help(String(format: L("Inactive, and keeping %@ of WAL or more"), walBytes(ReplicationSlots.staleThreshold)))
                        }
                        Text(verbatim: s.name).fontWeight(s.isStale() ? .semibold : .regular)
                        if model.dropStaged(s.name) { Text("drop waiting").font(.caption).foregroundStyle(.orange) }
                    }
                    .help(s.name)
                }
                .width(min: 150, ideal: 240)
                TableColumn(L("Type"), value: \.type) { s in
                    Text(verbatim: [s.type, s.plugin ?? "", s.temporary ? L("temporary") : ""].filter { !$0.isEmpty }.joined(separator: " · "))
                }
                .width(min: 70, ideal: 90)
                TableColumn(L("Database"), value: \.databaseSortKey) { s in Text(verbatim: s.database ?? "—").foregroundStyle(s.database == nil ? .secondary : .primary) }
                TableColumn(L("In use"), value: \.activeSortKey) { s in
                    if s.active { Text(verbatim: s.pid.map { String(format: L("yes · pid %@"), $0) } ?? L("yes")).foregroundStyle(.green) }
                    else { Text("no").foregroundStyle(.secondary) }
                }
                TableColumn(L("Retained WAL"), value: \.retainedSortKey) { s in
                    Text(verbatim: s.retainedBytes.map { walBytes($0) } ?? "—").monospacedDigit()
                        .foregroundStyle(s.isStale() ? Color.orange : .primary)
                }
                TableColumn("restart_lsn") { s in Text(verbatim: s.restartLSN ?? "—").font(Theme.tableMono) }.width(min: 90, ideal: 110)
                TableColumn("confirmed_flush_lsn") { s in Text(verbatim: s.confirmedFlushLSN ?? "—").font(Theme.tableMono) }
                TableColumn(L("WAL status")) { s in
                    Text(verbatim: walStatus(s)).foregroundStyle(s.walStatus == "lost" || s.walStatus == "unreserved" ? Color.red : .primary)
                }
                TableColumn(L("Inactive since")) { s in Text(verbatim: s.inactiveSince ?? "—").foregroundStyle(.secondary) }
            }
            .contextMenu(forSelectionType: String.self) { names in
                if let n = names.first, let s = model.snapshot.slots.first(where: { $0.name == n }) {
                    Button("Copy Name") { copyToPasteboard(s.name) }
                    Divider()
                    Button("Drop Slot…", role: .destructive) { model.stageDrop(s) }.disabled(s.active || model.dropStaged(s.name))
                }
            }
            if model.snapshot.slots.isEmpty && !model.loading && model.error == nil {
                Text("This server has no replication slots.").foregroundStyle(.secondary).padding()
            }
            Divider()
            BottomBar {
                Text(verbatim: footer).foregroundStyle(.secondary)
                Spacer()
            }
        }
    }

    private var footer: String {
        var cols: [String] = []
        if !model.snapshot.columns.contains("wal_status") { cols.append("wal_status") }
        if !model.snapshot.columns.contains("inactive_since") { cols.append("inactive_since") }
        let base = L("Dropping a slot is not transactional: it is gone at once, and the changes before it stay done.")
        return cols.isEmpty ? base : base + " " + String(format: L("This server has no %@."), cols.joined(separator: ", "))
    }

    private func walStatus(_ s: ReplicationSlot) -> String {
        var parts: [String] = []
        if let w = s.walStatus { parts.append(w) }
        if let r = s.invalidationReason { parts.append(r) }
        if let safe = s.safeWALSize { parts.append(String(format: L("%@ safe"), walBytes(safe))) }
        return parts.isEmpty ? "—" : parts.joined(separator: " · ")
    }

    private func warning(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(verbatim: text).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(Color.orange.opacity(0.1))
    }
}
