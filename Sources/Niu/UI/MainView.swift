import SwiftUI
import AppKit

/// The one window: connections in the sidebar, the connection on screen (its tabs) in the content area.
struct MainView: View {
    @Environment(MainModel.self) var main
    @Environment(ConnectionStore.self) var store
    /// Room for the traffic lights and the sidebar toggle over the content, derived from the content's left edge in
    /// the window (near zero when the sidebar is hidden). Only this result is stored, so dragging the sidebar does not
    /// redraw the window on every frame.
    @State private var detailInset: CGFloat = 0
    @State private var lockedDismissed = false
    /// Where the content may start with the sidebar hidden: past the traffic lights (to about 76 pt) and the system
    /// sidebar toggle the title bar shows after them (96 to 132 pt), with a gap.
    nonisolated static let hiddenSidebarClearance: CGFloat = 142

    var body: some View {
        let _ = MainStallWatch.count("window: main body")
        @Bindable var bound = main
        // Every push button that does not ask for another style is a SecondaryButtonStyle: set on each column (and on
        // the banner, and by `appSheet` on sheets), never on the split view itself, whose toolbar (the system sidebar
        // toggle) must keep the system's style.
        NavigationSplitView(columnVisibility: $bound.columnVisibility) {
            SidebarView()
                .buttonStyle(SecondaryButtonStyle())
                // The column's part of the title bar (beside the traffic lights and the sidebar toggle) is top band.
                .background { TitleBarArea(titleBarOnly: true).ignoresSafeArea() }
                .navigationSplitViewColumnWidth(min: 230, ideal: 280, max: 440)
        } detail: {
            detail(inset: detailInset)
                .buttonStyle(SecondaryButtonStyle())
                .environment(\.liquidGlass, store.settings.liquidGlass)
                // The band at the top of the content (the tab strip's row, in both tab layouts, or the top of an
                // empty content area): a double-click on its empty parts does the title bar's (TitleBarDoubleClick).
                // Before `ignoresSafeArea`, so it goes up with the content: after it, it sat under the title bar area.
                .background(alignment: .top) { TitleBarArea().frame(height: WorkspaceView.bandHeight) }
                .ignoresSafeArea(.container, edges: .top)
                .onGeometryChange(for: CGFloat.self) { g in
                    // With the sidebar hidden the traffic lights and the toggle sit over the content.
                    let x = g.frame(in: .global).minX
                    return x < 200 ? max(0, MainView.hiddenSidebarClearance - x) : 0
                } action: { detailInset = $0 }
        }
        .searchable(text: $bound.search, placement: .sidebar, prompt: Text("Search connections and tables"))
        .navigationTitle(windowTitle)
        .toolbar(removing: .title)
        .toolbar(removing: .sidebarToggle)
        .appSheet(item: $bound.sheet) { s in sheetView(s).environment(\.locale, Localization.locale) }
        .alert(main.confirmation?.title ?? "", isPresented: Binding(get: { main.confirmation != nil }, set: { if !$0 { main.confirmation = nil } }),
               presenting: main.confirmation) { c in
            Button(c.button, role: .destructive) { main.confirmation = nil; c.action() }
            if let s = c.secondary { Button(s.title) { main.confirmation = nil; s.action() } }
            Button("Cancel", role: .cancel) { main.confirmation = nil }
        } message: { c in Text(verbatim: c.message) }
        .overlay(alignment: .bottom) { bannerView }
    }

    private var windowTitle: String {
        guard let id = main.selectedConnection, let c = main.config(id) else { return "Niu" }
        return c.name.isEmpty ? c.kind.title : c.name
    }

    @ViewBuilder
    private func detail(inset: CGFloat) -> some View {
        if let id = main.selectedConnection, let ws = main.workspaces[id] {
            WorkspaceView(model: ws, leadingInset: inset).id(id)
        } else if let id = main.selectedConnection, let c = main.config(id) {
            ConnectionSummary(config: c)
        } else {
            EmptyState()
        }
    }

    // MARK: banner

    /// Errors and notices, one at a time, at the bottom of the window.
    @ViewBuilder
    private var bannerView: some View {
        if let text = bannerText {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: main.banner == nil ? "lock.trianglebadge.exclamationmark" : "info.circle")
                Text(verbatim: text).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                if main.banner == nil {
                    Button("Settings…") { SettingsWindow.show(tab: 0) }.controlSize(.small)
                }
                Button { dismissBanner() } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).iconControl(L("Dismiss"))
            }
            .buttonStyle(SecondaryButtonStyle())
            .padding(12)
            .glassCard(cornerRadius: 14)
            .padding(.horizontal, 14)
            .padding(.bottom, 46)   // above the tabs' bottom bars
            .frame(maxWidth: 640)
        }
    }

    private var bannerText: String? {
        if let b = main.banner { return b }
        if store.lockedSecrets > 0 && !lockedDismissed {
            return String(format: L("%d passwords cannot be opened with this Mac's key. Set the same key as on the other Mac in Settings › General."), store.lockedSecrets)
        }
        return nil
    }

    private func dismissBanner() {
        if main.banner != nil {
            main.banner = nil
            store.errors = []
        } else {
            lockedDismissed = true
        }
    }

    // MARK: sheets

    @ViewBuilder
    private func sheetView(_ s: MainSheet) -> some View {
        switch s {
        case .editor(let c, let isNew):
            ConnectionEditor(config: c, isNew: isNew, groups: main.groups,
                             onSave: { saved, connect in main.sheet = nil; main.save(saved, connect: connect) },
                             onCancel: { main.sheet = nil })
        case .password(let c):
            let missing = main.missingPasswords(c)
            PasswordPrompt(config: c, askDatabase: missing.db, askSSH: missing.ssh, note: main.store.withheldReason(c.id)) { password, ssh, _, save in
                main.sheet = nil
                main.connect(c, password: password, sshPassword: ssh, save: save)
            } onCancel: { main.sheet = nil }
        case .sshLogin(let c, let need, let account):
            PasswordPrompt(config: c, askDatabase: false, askSSH: need.password, sshAccount: account,
                           passphraseKey: need.passphraseKey, afterRefusal: true) { _, ssh, passphrase, save in
                main.sheet = nil
                main.connect(c, password: nil, sshPassword: ssh, passphrase: passphrase, save: save)
            } onCancel: { main.sheet = nil }
        case .importer:
            ImportSheet { source in
                main.sheet = nil
                // After the sheet is gone: DBeaver and Studio 3T open a file panel.
                if let source { DispatchQueue.main.async { main.importFile(source) } }
            }
        case .newGroup(let id):
            NamePrompt(title: L("New Group"), detail: L("The connection is moved into it."), text: "") { name in
                main.sheet = nil
                if let name { main.move(id, toGroup: name) }
            }
        case .backup(let b):
            BackupSheet(model: b) { main.sheet = nil }
        case .collectionCopy(let c):
            CollectionCopySheet(model: c) { main.sheet = nil }
        case .newCollection(let id, let space):
            NamePrompt(title: L("New Collection"), detail: L("An empty collection is created in the database and opened."), text: "") { name in
                main.sheet = nil
                if let name { main.createCollection(id, space: space, name: name) }
            }
        case .renameGroup(let old):
            NamePrompt(title: L("Rename Group"), detail: nil, text: old) { name in
                main.sheet = nil
                if let name { main.renameGroup(old, to: name) }
            }
        }
    }
}

// MARK: - Empty state

/// Nothing selected: the mark, one line, and the ways in.
struct EmptyState: View {
    @Environment(MainModel.self) var main

    var body: some View {
        VStack(spacing: 14) {
            AppMark(size: 84)
            Text(verbatim: "Niu").font(.largeTitle.weight(.semibold))
            Text("Databases, documents and queues, from files in a folder of yours.")
                .foregroundStyle(.secondary).multilineTextAlignment(.center)
            VStack(spacing: 8) {
                Button { main.newConnection() } label: { actionLabel("New Connection…", "plus") }
                    .primaryButton()
                Button { main.chooseFile() } label: { actionLabel("Open a SQLite or CSV File…", "doc") }
                Button { main.sheet = .importer } label: { actionLabel("Import…", "square.and.arrow.down") }
            }
            .controlSize(.large)
            .padding(.top, 8)
            Text("⌘N new connection · ⌘O open a file · double-click a connection to connect")
                .font(.caption).foregroundStyle(.tertiary).padding(.top, 6)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func actionLabel(_ title: LocalizedStringKey, _ icon: String) -> some View {
        Label(title, systemImage: icon).frame(width: 240)
    }
}

/// A connection that is not open: what it points at, and Connect.
struct ConnectionSummary: View {
    @Environment(MainModel.self) var main
    let config: ConnectionConfig

    var body: some View {
        VStack(spacing: 12) {
            KindBadge(kind: config.kind, size: 56)
            HStack(spacing: 8) {
                Text(verbatim: config.name.isEmpty ? config.kind.title : config.name).font(.title2.weight(.semibold))
                TagPill(tag: config.tag)
            }
            Text(verbatim: config.kind.title + " · " + config.subtitle).foregroundStyle(.secondary).textSelection(.enabled)
            if config.ssh.enabled {
                Label(String(format: L("Through SSH: %@"), config.ssh.user.isEmpty ? config.ssh.host : "\(config.ssh.user)@\(config.ssh.host)"),
                      systemImage: "lock.shield").font(.callout).foregroundStyle(.secondary)
            }
            HStack {
                Button("Edit…") { main.edit(config.id) }
                Button("Connect") { main.connect(config.id) }.primaryAction()
            }
            .controlSize(.large)
            .padding(.top, 8)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// A text prompt sheet (group names).
struct NamePrompt: View {
    let title: String
    let detail: String?
    @State var text: String
    let onDone: (String?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(verbatim: title).font(.headline)
            if let detail { Text(verbatim: detail).font(.callout).foregroundStyle(.secondary) }
            TextField("Name", text: $text).textFieldStyle(.roundedBorder).frame(width: 320)
                .onSubmit { if !text.trimmingCharacters(in: .whitespaces).isEmpty { onDone(text) } }
            HStack {
                Spacer()
                Button("Cancel") { onDone(nil) }.keyboardShortcut(.cancelAction)
                Button("OK") { onDone(text) }.primaryAction()
                    .disabled(text.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(20)
    }
}
