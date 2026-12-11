import SwiftUI
import AppKit

/// The content area for one connected connection: its tabs in the top row, the active tab below.
/// The model lives as long as the connection is open; this view is rebuilt when another connection is shown.
struct WorkspaceView: View {
    @Environment(MainModel.self) var main
    @Environment(ConnectionStore.self) var store
    @Bindable var model: WorkspaceModel
    var leadingInset: CGFloat = 0

    var body: some View {
        let _ = MainStallWatch.count("window: workspace body")
        VStack(spacing: 0) {
            if store.settings.verticalTabs {
                // The top band keeps the buttons (and room for the traffic lights); the tabs are a column below it.
                HStack(spacing: 0) {
                    Text(verbatim: model.activeTab.map { t in (model.databaseLabel(of: t).map { $0 + " · " } ?? "") + t.title } ?? "")
                        .font(.callout.weight(.medium)).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                        .padding(.leading, 12)
                    Spacer(minLength: 8)
                    TabStripButtons(model: model)
                }
                .padding(.leading, leadingInset)
                .frame(height: 46)
                Divider()
                HStack(spacing: 0) {
                    if !model.tabs.isEmpty || (store.settings.tabsOfAllConnections && main.workspaces.values.contains { !$0.tabs.isEmpty }) {
                        VerticalTabList(model: model).frame(width: CGFloat(store.settings.tabColumnWidth))
                        TabColumnDivider(width: Binding(get: { store.settings.tabColumnWidth }, set: { w in
                            store.settings.tabColumnWidth = w
                        }))
                        .onChange(of: store.settings.tabColumnWidth) { _, _ in saveWidthSoon() }
                    }
                    content
                }
            } else {
                TabStrip(model: model, leadingInset: leadingInset).frame(height: 46)
                Divider()
                content
            }
        }
        .appSheet(isPresented: $model.reviewing) {
            PendingChangesSheet(model: model).environment(\.locale, Localization.locale)
        }
        .onChange(of: model.selectedTab, initial: true) { _, _ in main.mirror(model) }
        .onChange(of: model.message) { _, m in
            guard let m else { return }
            main.banner = m
            model.message = nil
        }
    }

    /// The column width is written to settings once the drag stops (not on every frame of it).
    private func saveWidthSoon() {
        let w = store.settings.tabColumnWidth
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [store] in
            if store.settings.tabColumnWidth == w { store.settings.save() }
        }
    }

    @ViewBuilder private var content: some View {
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
        case .routine(let m): RoutineTabView(model: m)
        case .roles(let m): RolesTabView(model: m)
        case .slots(let m): SlotsTabView(model: m)
        case .sequences(let m): SequencesTabView(model: m)
        case .enumTypes(let m): EnumTypesTabView(model: m)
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
