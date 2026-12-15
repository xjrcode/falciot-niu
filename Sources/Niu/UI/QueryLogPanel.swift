import SwiftUI
import AppKit

/// The query log at the bottom of the workspace (⇧⌘C): every statement this connection sent, oldest at the top.
/// Its height is dragged from the line above it; the entries come from `QueryLogModel`.
struct QueryLogPanel: View {
    let workspace: WorkspaceModel
    @State private var selection = Set<Int>()
    @State private var dragStart: CGFloat?

    private var model: QueryLogModel { workspace.log }

    var body: some View {
        @Bindable var model = model
        let visible = model.visible
        VStack(spacing: 0) {
            handle
            HStack(spacing: 8) {
                Text("Query Log").font(.callout.weight(.semibold))
                Text(verbatim: countText(visible.count)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                Spacer(minLength: 8)
                TextField("Filter", text: $model.filter, prompt: Text("Filter"))
                    .textFieldStyle(.roundedBorder).frame(width: 200)
                Toggle("App Queries", isOn: $model.showApp)
                    .toggleStyle(.checkbox)
                    .help("Also show the queries Niu runs by itself: the schema for completion, counts, keep-alive pings")
                BarDivider()
                Button { copy(visible) } label: { Image(systemName: "doc.on.doc") }
                    .iconControl(L("Copy Statements"), help: L("Copy the selected statements, or all the listed ones"))
                    .disabled(visible.isEmpty)
                Button { model.clear(); selection = [] } label: { Image(systemName: "trash") }
                    .iconControl(L("Clear the log"))
                    .disabled(model.entries.isEmpty)
                Button { workspace.showLog = false } label: { Image(systemName: "xmark") }
                    .iconControl(L("Hide Query Log"), help: L("Hide the query log (⇧⌘C)"))
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.vertical, 6)
            Divider()
            if visible.isEmpty {
                Text(verbatim: model.entries.isEmpty ? L("No statements yet.") : L("No statement matches."))
                    .font(.callout).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    List(selection: $selection) {
                        ForEach(visible) { e in QueryLogRow(entry: e).id(e.id) }
                    }
                    .listStyle(.plain)
                    .environment(\.defaultMinListRowHeight, 18)
                    .onCopyCommand { [NSItemProvider(object: copyText(visible) as NSString)] }
                    .contextMenu(forSelectionType: Int.self) { ids in
                        if !ids.isEmpty {
                            Button(ids.count == 1 ? L("Copy Statement") : L("Copy Statements")) { copyToPasteboard(text(of: ids, in: visible)) }
                            if case .sql = workspace.session.backend {
                                Button("Open in a New Query Tab") { workspace.openQueryTab(text(of: ids, in: visible)) }
                            }
                        }
                    }
                    // Newest at the bottom: follow new statements unless one is selected (being looked at).
                    .onChange(of: visible.last?.id) { _, last in
                        if let last, selection.isEmpty { proxy.scrollTo(last, anchor: .bottom) }
                    }
                    .onAppear { if let last = visible.last?.id { proxy.scrollTo(last, anchor: .bottom) } }
                }
            }
        }
        .frame(height: workspace.logHeight)
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var handle: some View {
        Rectangle().fill(Color(nsColor: .separatorColor)).frame(height: 1)
            .overlay(Color.clear.frame(height: 7).contentShape(Rectangle())
                .onHover { inside in if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() } }
                .gesture(DragGesture(minimumDistance: 1, coordinateSpace: .global).onChanged { g in
                    let start = dragStart ?? workspace.logHeight
                    dragStart = start
                    workspace.logHeight = min(900, max(90, start - g.translation.height))
                }.onEnded { _ in dragStart = nil }))
    }

    private func countText(_ shown: Int) -> String {
        let all = model.entries.count
        return shown == all ? String(format: L("%d statements"), all) : String(format: L("%d of %d statements"), shown, all)
    }

    /// The selected statements, or all the listed ones when nothing is selected; separated by blank lines and ended
    /// with `;` so the result runs as a script.
    private func copyText(_ visible: [QueryLogEntry]) -> String {
        selection.isEmpty ? Self.script(visible) : text(of: selection, in: visible)
    }

    private func copy(_ visible: [QueryLogEntry]) { copyToPasteboard(copyText(visible)) }

    private func text(of ids: Set<Int>, in visible: [QueryLogEntry]) -> String {
        Self.script(visible.filter { ids.contains($0.id) })
    }

    static func script(_ entries: [QueryLogEntry]) -> String {
        entries.map { e in
            let t = e.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return t.hasSuffix(";") ? t : t + ";"
        }.joined(separator: "\n\n")
    }
}

/// One statement: time, where it came from, the database, how long it took, what it returned; the text below.
struct QueryLogRow: View {
    let entry: QueryLogEntry
    /// The connection's name, where the list mixes several (the window of all connections).
    var connection: String? = nil

    private static let time: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(spacing: 6) {
                if !entry.ok {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).font(.caption2)
                }
                Text(verbatim: Self.time.string(from: entry.date)).foregroundStyle(.secondary)
                switch entry.origin {
                case .user: EmptyView()
                case .app: badge(L("app"), .secondary)
                case .mcp: badge("MCP", Color.paletteTint)
                }
                if let connection { Text(verbatim: connection).fontWeight(.semibold).foregroundStyle(.primary).lineLimit(1) }
                if !entry.database.isEmpty { Text(verbatim: entry.database).foregroundStyle(.secondary) }
                Text(verbatim: Self.duration(entry.duration)).foregroundStyle(.secondary).monospacedDigit()
                Text(verbatim: outcome).foregroundStyle(entry.ok ? Color.secondary : Color.red).lineLimit(1)
            }
            .font(.system(size: 10.5))
            Text(verbatim: entry.preview)
                .font(.system(size: 11.5, design: .monospaced))
                .lineLimit(2)
                .truncationMode(.tail)
                .foregroundStyle(entry.origin == .app ? Color.secondary : Color.primary)
        }
        .padding(.vertical, 2)
        .listRowBackground(entry.ok ? nil : Color.red.opacity(0.07))
        .help(entry.text.count > 300 ? String(entry.text.prefix(300)) + "…" : entry.text)
    }

    private var outcome: String {
        if let e = entry.error { return QueryRecorder.oneLine(e) }
        if let n = entry.affected, n > 0 || Self.changesRows(entry.preview) { return String(format: L("%d rows affected"), n) }
        if let n = entry.rows { return String(format: L("%d rows"), n) }
        return L("done")
    }

    private func badge(_ s: String, _ color: Color) -> some View {
        Text(verbatim: s).font(.system(size: 9, weight: .semibold))
            .padding(.horizontal, 4).padding(.vertical, 0.5)
            .foregroundStyle(color)
            .overlay(Capsule().stroke(color.opacity(0.5), lineWidth: 0.5))
    }

    /// Statements whose "0 rows" means something (BEGIN, COMMIT or CREATE report 0 too).
    static func changesRows(_ s: String) -> Bool {
        let w = s.prefix(8).uppercased()
        return ["INSERT", "UPDATE", "DELETE", "MERGE", "REPLACE", "WITH"].contains { w.hasPrefix($0) }
    }

    static func duration(_ t: TimeInterval) -> String {
        if t < 0.001 { return "<1 ms" }
        if t < 1 { return String(format: "%.0f ms", t * 1000) }
        if t < 60 { return String(format: "%.2f s", t) }
        return String(format: "%d:%02d min", Int(t) / 60, Int(t) % 60)
    }
}
