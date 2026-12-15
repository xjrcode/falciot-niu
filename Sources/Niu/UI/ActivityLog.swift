import SwiftUI
import AppKit
import Observation

/// What the "Query Log of All Connections" window shows of `QueryActivity`: every statement sent on any connection,
/// also those a client reaches through MCP without the connection being open in the main window. Filters: the text,
/// one connection, who sent it, and whether the app's own queries show.
@Observable @MainActor
final class ActivityLogModel {
    enum Sender: String, CaseIterable { case everyone, mcp, user }

    let activity: QueryActivity
    private let token = UUID()
    private(set) var entries: [ActivityEntry] = []
    var filter = ""
    var showApp = false
    var sender: Sender = .everyone
    /// nil: every connection.
    var connection: UUID?
    @ObservationIgnored private var lastID = 0

    init(activity: QueryActivity = .shared) {
        self.activity = activity
        pull()
        activity.observe(token) { [weak self] in self?.pull() }
    }

    deinit { activity.stopObserving(token) }

    func pull() {
        let new = activity.entries(after: lastID)
        guard let last = new.last else { return }
        lastID = last.id
        var all = entries
        all.append(contentsOf: new)
        if all.count > QueryActivity.capacity { all.removeFirst(all.count - QueryActivity.capacity) }
        entries = all
    }

    func clear() {
        activity.clear()
        entries = []
    }

    /// The connections that have sent something, in the order they first did.
    var connections: [UUID] {
        var seen = Set<UUID>(), out: [UUID] = []
        for e in entries where seen.insert(e.connection).inserted { out.append(e.connection) }
        return out
    }

    /// `name`: the connection's name, which the filter text also looks in.
    func visible(name: (UUID) -> String) -> [ActivityEntry] {
        let f = filter.trimmingCharacters(in: .whitespaces)
        return entries.filter { a in
            let e = a.entry
            guard showApp || e.origin != .app else { return false }
            switch sender {
            case .everyone: break
            case .mcp: if e.origin != .mcp { return false }
            case .user: if e.origin != .user { return false }
            }
            if let connection, a.connection != connection { return false }
            return f.isEmpty || e.text.range(of: f, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                || e.database.range(of: f, options: .caseInsensitive) != nil
                || name(a.connection).range(of: f, options: [.caseInsensitive, .diacriticInsensitive]) != nil
                || (e.error?.range(of: f, options: .caseInsensitive) != nil)
        }
    }
}

/// The window's content: the filters on top, the statements below, newest at the bottom.
struct ActivityLogView: View {
    @Bindable var model: ActivityLogModel
    /// A connection's name by id; nil for one that no longer exists.
    let nameOf: (UUID) -> String?
    @State private var selection = Set<Int>()

    private func name(_ id: UUID) -> String { nameOf(id) ?? L("Deleted connection") }

    var body: some View {
        let visible = model.visible(name: name)
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Picker("", selection: $model.connection) {
                    Text("All Connections").tag(UUID?.none)
                    ForEach(model.connections, id: \.self) { id in Text(verbatim: name(id)).tag(UUID?.some(id)) }
                }
                .labelsHidden().fixedSize()
                Picker("", selection: $model.sender) {
                    Text("Everything").tag(ActivityLogModel.Sender.everyone)
                    Text(verbatim: "MCP").tag(ActivityLogModel.Sender.mcp)
                    Text("Mine").tag(ActivityLogModel.Sender.user)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .help("Everything, only what a client sent through MCP, or only what you ran")
                TextField("Filter", text: $model.filter, prompt: Text("Filter"))
                    .textFieldStyle(.roundedBorder).frame(minWidth: 90, maxWidth: 220)
                Spacer(minLength: 4)
                Toggle("App Queries", isOn: $model.showApp)
                    .toggleStyle(.checkbox)
                    .help("Also show the queries Niu runs by itself: the schema for completion, counts, keep-alive pings")
                Button { copyToPasteboard(copyText(visible)) } label: { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless)
                    .iconControl(L("Copy Statements"), help: L("Copy the selected statements, or all the listed ones"))
                    .disabled(visible.isEmpty)
                Button { model.clear(); selection = [] } label: { Image(systemName: "trash") }
                    .buttonStyle(.borderless)
                    .iconControl(L("Clear the log"))
                    .disabled(model.entries.isEmpty)
            }
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.vertical, 8)
            Divider()
            if visible.isEmpty {
                Text(verbatim: model.entries.isEmpty
                     ? L("Nothing has run yet. Statements show here as they are sent, also on connections that are not open in the window.")
                     : L("No statement matches."))
                    .font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .padding(24)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    List(selection: $selection) {
                        ForEach(visible) { a in QueryLogRow(entry: a.entry, connection: name(a.connection)).id(a.id) }
                    }
                    .listStyle(.plain)
                    .environment(\.defaultMinListRowHeight, 18)
                    .onCopyCommand { [NSItemProvider(object: copyText(visible) as NSString)] }
                    .contextMenu(forSelectionType: Int.self) { ids in
                        if !ids.isEmpty {
                            Button(ids.count == 1 ? L("Copy Statement") : L("Copy Statements")) {
                                copyToPasteboard(QueryLogPanel.script(visible.filter { ids.contains($0.id) }.map(\.entry)))
                            }
                        }
                    }
                    .onChange(of: visible.last?.id) { _, last in
                        if let last, selection.isEmpty { proxy.scrollTo(last, anchor: .bottom) }
                    }
                    .onAppear { if let last = visible.last?.id { proxy.scrollTo(last, anchor: .bottom) } }
                }
            }
            Divider()
            HStack {
                Text(verbatim: countText(visible.count)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                Spacer()
                Text("Kept in memory only, until Niu quits.").font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
        }
        .frame(minWidth: 520, minHeight: 240)
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func countText(_ shown: Int) -> String {
        let all = model.entries.count
        return shown == all ? String(format: L("%d statements"), all) : String(format: L("%d of %d statements"), shown, all)
    }

    private func copyText(_ visible: [ActivityEntry]) -> String {
        QueryLogPanel.script((selection.isEmpty ? visible : visible.filter { selection.contains($0.id) }).map(\.entry))
    }
}

/// The window itself (Window › Query Log of All Connections, ⌥⇧⌘C): one, small, kept where it was left.
@MainActor
enum ActivityWindow {
    private static var window: NSWindow?
    private static var model: ActivityLogModel?
    static let title = "Query Log of All Connections"

    static var current: NSWindow? { window }

    /// `names`: the screenshot's own connection names; nil reads the store's.
    static func show(orderFrontOnly: Bool = false, names: [UUID: String]? = nil) {
        guard let app = AppDelegate.shared else { return }
        if window == nil {
            let m = ActivityLogModel()
            let store = app.store
            let root = ActivityLogView(model: m, nameOf: { id in names?[id] ?? store.connections.first { $0.id == id }?.name })
                .environment(\.locale, Localization.locale)
                .tint(Color.paletteTint)
                .buttonStyle(SecondaryButtonStyle())
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 680, height: 380),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
            w.contentViewController = NSHostingController(rootView: root)
            w.setContentSize(NSSize(width: 680, height: 380))
            w.isReleasedWhenClosed = false
            w.identifier = NSUserInterfaceItemIdentifier("ActivityLog")
            w.center()
            w.setFrameAutosaveName("ActivityLog")
            window = w
            model = m
        }
        window?.title = L(title)
        if orderFrontOnly { window?.orderFront(nil) } else { window?.makeKeyAndOrderFront(nil) }
    }

    /// The title follows the language setting.
    static func relabel() { window?.title = L(title) }
}
