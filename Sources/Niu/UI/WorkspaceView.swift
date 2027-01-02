import SwiftUI
import AppKit

/// The content area: the tabs in the top row (or a column), what is on screen below. The tabs stay as they are (their
/// scrolling included) when another connection is shown; only the content under them is made again.
struct WorkspaceView: View {
    @Environment(MainModel.self) var main
    @Environment(ConnectionStore.self) var store
    /// The connection on screen; nil when it is not connected (or there is none) and other connections' tabs are shown.
    let model: WorkspaceModel?
    var leadingInset: CGFloat = 0
    /// The top band: the tab strip, or with vertical tabs the row of the title and the buttons.
    static let bandHeight: CGFloat = 46
    /// The vertical tab column's frame on screen, as last laid out (read by the `switch-widths` check).
    @MainActor static var columnFrame = CGRect.zero

    var body: some View {
        let _ = MainStallWatch.count("window: workspace body")
        VStack(spacing: 0) {
            if store.settings.verticalTabs {
                // The top band keeps the buttons (and room for the traffic lights); the tabs are a column below it.
                HStack(spacing: 0) {
                    Text(verbatim: bandTitle)
                        .font(.callout.weight(.medium)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .padding(.leading, 12)
                    Spacer(minLength: 8)
                    if let model { TabStripButtons(model: model) }
                }
                .padding(.leading, leadingInset)
                .frame(height: Self.bandHeight)
                .background { TitleBarArea() }
                .chromeSurface()
                Divider().bandDivider()
                HStack(spacing: 0) {
                    if showsColumn {
                        VerticalTabList(model: model).frame(width: CGFloat(store.settings.tabColumnWidth))
                            .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { WorkspaceView.columnFrame = $0 }
                        TabColumnDivider(width: Binding(get: { store.settings.tabColumnWidth }, set: { w in
                            store.settings.tabColumnWidth = w
                        }))
                        .onChange(of: store.settings.tabColumnWidth) { _, _ in saveWidthSoon() }
                    }
                    content
                }
            } else {
                HStack(spacing: 0) {
                    TabStrip()
                    if let model { TabStripButtons(model: model).fixedSize() }
                }
                .padding(.leading, leadingInset)
                .frame(height: 52)
                .background { TitleBarArea() }
                content
            }
        }
        .overlay(alignment: .topLeading) {
            // The tab column's scroll view reaches up under the title bar, in front of the band's left part (the
            // room beside the traffic lights, the start of the title), and takes the clicks there. A marker in
            // front of it marks that part as band for the double-click (TitleBarDoubleClick); it never takes a click
            // itself, so the clicks there still go where they went. Kept clear of the band's buttons on the right.
            if store.settings.verticalTabs && showsColumn {
                GeometryReader { g in
                    TitleBarArea()
                        .frame(width: max(0, min(leadingInset + CGFloat(store.settings.tabColumnWidth), g.size.width - 160)),
                               height: Self.bandHeight)
                }
            }
        }
    }

    /// The active tab's name with its connection's and database's, over the column's content.
    private var bandTitle: String {
        guard let model, let t = model.activeTab else { return "" }
        return (main.origin(of: t, in: model).map { $0 + " · " } ?? "") + t.title
    }

    @ViewBuilder private var content: some View {
        Group {
            if let model {
                WorkspaceContent(model: model).id(ObjectIdentifier(model))
            } else if let c = main.selectedConnection.flatMap(main.config) {
                ConnectionSummary(config: c)
            } else {
                EmptyState()
            }
        }
        // The tab strip must stay above backgrounds that reach up into the band.
        .zIndex(-1)
    }

    /// Whether the vertical layout shows its tab column.
    private var showsColumn: Bool {
        model?.tabs.isEmpty == false || main.keepsOtherTabs
    }

    /// The column width is written to settings once the drag stops (not on every frame of it).
    private func saveWidthSoon() {
        let w = store.settings.tabColumnWidth
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [store] in
            if store.settings.tabColumnWidth == w { store.settings.save() }
        }
    }

}

/// One connected connection's content: its active tab, and the query log. The model lives as long as the connection is
/// open; this view is made again when another connection is shown.
private struct WorkspaceContent: View {
    @Environment(MainModel.self) var main
    @Bindable var model: WorkspaceModel

    var body: some View {
        VStack(spacing: 0) {
            Group {
                switch model.state {
                case .connecting:
                    VStack(spacing: 10) {
                        ProgressView()
                        Text(verbatim: String(format: L("Connecting to %@…"), model.session.config.subtitle)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .failed(let msg):
                    VStack(spacing: 12) {
                        Image(systemName: "bolt.horizontal.circle").font(.system(size: 40)).foregroundStyle(.red)
                        Text("Could not connect").font(.title3.weight(.semibold))
                        Text(verbatim: msg).foregroundStyle(.secondary).multilineTextAlignment(.center).textSelection(.enabled).frame(maxWidth: 520)
                        HStack {
                            Button("Edit Connection…") { main.edit(model.session.config.id) }
                            Button("Try Again") { main.retry(model.session.config.id) }.primaryButton()
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .ready:
                    if let tab = model.activeTab {
                        // The code font changed: the tab's views are made again with it (their models stay).
                        tabView(tab).id("\(tab.id)|\(CodeFont.model.revision)")
                    } else {
                        EmptyWorkspace(model: model)
                    }
                }
            }
            .frame(maxHeight: .infinity)
            // The tab strip must stay above backgrounds that reach up into the band.
            .zIndex(-1)
            if model.showLog { QueryLogPanel(workspace: model) }
        }
        .appSheet(isPresented: $model.reviewing) {
            PendingChangesSheet(model: model).environment(\.locale, Localization.locale)
        }
        .alert(L("Remove missing OpenAPI tables?"), isPresented: $model.reviewingOpenAPI, presenting: model.openAPIRemoval) { snapshot in
            Button("Remove", role: .destructive) { Task { await model.updateOpenAPI(removing: snapshot.revision) } }
            Button("Keep", role: .cancel) {}
        } message: { snapshot in
            Text(verbatim: snapshot.removed.prefix(12).map(\.key).joined(separator: "\n"))
        }
        .alert(L("Your changes are in Change History"), isPresented: $model.historyTip) {
            Button(L("Show Change History")) { model.openChangeHistory() }
            Button("OK", role: .cancel) {}
        } message: {
            Text("Every save from the grids and document editors is kept in Change History, at the end of the sidebar: what each row was and what it became, to restore all of it or some fields.")
        }
        .onChange(of: model.selectedTab, initial: true) { _, _ in main.mirror(model) }
        .onChange(of: model.message) { _, m in
            guard let m else { return }
            main.banner = m
            model.message = nil
        }
    }

    @ViewBuilder private func tabView(_ tab: WorkspaceTab) -> some View {
        switch tab.content {
        case .table(let m): TableTabView(model: m)
        case .query(let m): QueryTabView(model: m, title: tab.title)
        case .mongoCollection(let m): MongoCollectionView(model: m)
        case .mongoShell(let m): MongoShellView(model: m, title: tab.title)
        case .redisKeys(let m): RedisKeysView(model: m)
        case .redisConsole(let m): RedisConsoleView(model: m)
        case .queue(let m): BullQueueView(model: m)
        case .queueBoard(let m): QueueBoardView(model: m)
        case .routine(let m): RoutineTabView(model: m)
        case .roles(let m): RolesTabView(model: m)
        case .slots(let m): SlotsTabView(model: m)
        case .sequences(let m): SequencesTabView(model: m)
        case .enumTypes(let m): EnumTypesTabView(model: m)
        case .globalSQL(let m): GlobalSQLTabView(model: m, title: tab.title)
        case .changes(let m): ChangeHistoryTabView(model: m)
        case .graphQL(let m): GraphQLConsoleView(model: m, title: tab.title)
        case .schemaMap(let m): SchemaMapTabView(model: m)
        }
    }
}

/// A connected connection with no tab open.
struct EmptyWorkspace: View {
    let model: WorkspaceModel

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 40)).foregroundStyle(.tertiary)
            Text(verbatim: prompt).foregroundStyle(.secondary)
            Text(verbatim: L("⌘T new tab · ⌘↩ run · ⌘R reload")).font(.caption).foregroundStyle(.tertiary)
            Button(buttonTitle) { model.openQueryTab() }.padding(.top, 6)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var icon: String {
        switch model.kind { case .mongo: return "doc.text.magnifyingglass"; case .redis: return "key"; default: return "tablecells" }
    }
    private var prompt: String {
        switch model.kind {
        case .mongo: return L("Choose a collection in the sidebar")
        case .redis: return L("Choose keys or a queue in the sidebar")
        default: return L("Choose a table in the sidebar")
        }
    }
    private var buttonTitle: String {
        switch model.kind { case .mongo: return L("Open a Shell"); case .redis: return L("Open the Console"); default: return L("New SQL Query") }
    }
}
