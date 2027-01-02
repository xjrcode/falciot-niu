import SwiftUI
import AppKit

// MARK: - Window

/// Settings (⌘,): a window of its own with toolbar tabs, one SwiftUI page each.
@MainActor
enum SettingsWindow {
    private static var window: NSWindow?
    private static var tabs: NSTabViewController?

    static let titles = ["General", "Appearance", "MCP"]

    static func show(tab: Int? = nil, orderFrontOnly: Bool = false) {
        guard let app = AppDelegate.shared else { return }
        if window == nil { build(app) }
        if let tab, let t = tabs, tab < t.tabViewItems.count { t.selectedTabViewItemIndex = tab }
        if orderFrontOnly { window?.orderFront(nil) } else { window?.makeKeyAndOrderFront(nil) }
    }

    static var current: NSWindow? { window }

    /// The labels follow the language setting.
    static func relabel() {
        guard let t = tabs else { return }
        for (i, item) in t.tabViewItems.enumerated() where i < titles.count {
            item.label = L(titles[i])
            item.viewController?.title = L(titles[i])
        }
        window?.title = L(titles[t.selectedTabViewItemIndex])
    }

    private static func build(_ app: AppDelegate) {
        let t = NSTabViewController()
        t.tabStyle = .toolbar
        func addPage<Page: View>(_ page: Page, icon: String) {
            let i = t.tabViewItems.count
            let root = LocalizedRoot { page }
                .environment(app.store)
                .environment(app.main)
                .tint(Color.paletteTint)   // neutral chrome (Palette)
                .buttonStyle(SecondaryButtonStyle())   // every push button that does not ask for another style
            let host = NSHostingController(rootView: root)
            host.sizingOptions = .preferredContentSize
            host.title = L(titles[i])   // the window title follows the selected tab's title
            let item = NSTabViewItem(viewController: host)
            item.label = L(titles[i])
            item.image = NSImage(systemSymbolName: icon, accessibilityDescription: nil)
            t.addTabViewItem(item)
        }
        addPage(GeneralSettings(), icon: "gearshape")
        addPage(AppearanceSettings(), icon: "paintbrush")
        addPage(MCPSettings(mcp: app.mcp), icon: "sparkles")
        let w = NSWindow(contentViewController: t)
        w.styleMask = [.titled, .closable]
        w.title = L(titles[0])
        w.isReleasedWhenClosed = false
        w.identifier = NSUserInterfaceItemIdentifier("Settings")
        w.center()
        window = w
        tabs = t
    }
}

/// Re-reads the language setting so a page redraws in the new language at once.
private struct LocalizedRoot<Content: View>: View {
    @Environment(ConnectionStore.self) var store
    @ViewBuilder var content: () -> Content
    var body: some View {
        content().environment(\.locale, Localization.locale).id(store.settings.language)
    }
}

// MARK: - Rows and cards

/// One setting: its name, one sentence on what it does, and the control on the right.
struct SettingRow<Control: View>: View {
    let title: String
    var detail: String? = nil
    @ViewBuilder var control: () -> Control

    var body: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(verbatim: title).font(.body.weight(.medium))
                if let d = detail, !d.isEmpty {
                    Text(verbatim: d).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 12)
            control().labelsHidden().fixedSize()
        }
        .padding(.vertical, 10)
    }
}

/// A titled card of setting rows, separated by hairlines.
struct SettingCard<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary).padding(.leading, 4)
            VStack(spacing: 0) {
                // By the subviews themselves, not their positions: no index into a collection that may have changed.
                Group(subviews: content()) { subviews in
                    ForEach(subviews) { subview in
                        subview
                        if subview.id != subviews.last?.id { Divider() }
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 2)
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator.opacity(0.6)))
        }
    }
}

/// The height cap of a Settings page (see `SettingsPage`), apart so the self-test can check it.
enum SettingsPageHeight {
    /// Room left for the title bar and the toolbar tabs, and the least a page gets.
    static let screenMargin: CGFloat = 120, minimum: CGFloat = 240
    /// The screen's visible height minus the margin (no screen: 800), never under the minimum; a positive number in
    /// `override` instead (anything else in it is ignored).
    static func cap(screen: CGFloat?, override: String?) -> CGFloat {
        if let override, let v = Double(override), v > 0, v.isFinite { return CGFloat(v) }
        return max(minimum, (screen ?? 800) - screenMargin)
    }
    /// The tallest a page is on any screen: General and Appearance, both longer, scroll inside it, so the window
    /// keeps one height on every tab (a shorter page, MCP, stays shorter).
    static let preferred: CGFloat = 684
    /// The cap a page gets: the screen's, never over `preferred` unless `override` asks for it.
    static func pageCap(screen: CGFloat?, override: String?) -> CGFloat {
        let c = cap(screen: screen, override: override)
        if let override, let v = Double(override), v > 0, v.isFinite { return c }
        return min(c, preferred)
    }
}

private struct SettingsPage<Content: View>: View {
    @ViewBuilder var content: () -> Content
    /// The tallest a page may be: what the screen leaves under the title bar and the toolbar tabs. A page taller
    /// than this scrolls, so every setting stays reachable on a small screen. `NIU_SETTINGS_MAX_HEIGHT`
    /// overrides it (checks and screenshots of the scrolling state).
    @MainActor static var maxHeight: CGFloat {
        SettingsPageHeight.pageCap(screen: (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame.height,
                                   override: ProcessInfo.processInfo.environment["NIU_SETTINGS_MAX_HEIGHT"])
    }

    private var page: some View {
        VStack(alignment: .leading, spacing: 18) { content() }
            .padding(20)
            .frame(width: 680, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
    }

    var body: some View {
        // As tall as its content when that fits; otherwise capped, and the same page inside a vertical scroll.
        ViewThatFits(in: .vertical) {
            page
            ScrollView(.vertical) { page }.frame(width: 680)
        }
        .frame(maxHeight: SettingsPage<Content>.maxHeight, alignment: .top)
        .background(Color(nsColor: .textBackgroundColor))
    }
}

// MARK: - General

struct GeneralSettings: View {
    @Environment(ConnectionStore.self) var store
    @Environment(MainModel.self) var main

    var body: some View {
        SettingsPage {
            SettingCard(title: L("Connections")) {
                SettingRow(title: L("Import"),
                           detail: L("Brings in connections from TablePlus, DBeaver or Studio 3T. Also in the File menu.")) {
                    Button("Import…") {
                        SettingsWindow.current?.close()
                        NSApp.windows.first { $0.identifier?.rawValue == "main" }?.makeKeyAndOrderFront(nil)
                        DispatchQueue.main.async { main.sheet = .importer }
                    }
                }
            }
            SettingCard(title: L("Queries")) {
                SettingRow(title: L("Keep a query history"),
                           detail: L("The SQL you run from query tabs is kept in history.json of the app's folder, passwords masked, for the history panel (⌘Y). Off: nothing new is kept.")) {
                    Toggle("", isOn: Binding(get: { store.settings.historyEnabled }, set: { store.settings.historyEnabled = $0; store.settings.save() }))
                        .toggleStyle(.switch)
                }
            }
            SettingCard(title: L("Saving")) {
                SettingRow(title: L("Review changes before saving"),
                           detail: L("⌘S and Save Changes open Review Changes, with the statements that will run, and Apply there saves them. Off: ⌘S saves at once, and Review Changes stays in ⇧⌘S.")) {
                    Toggle("", isOn: Binding(get: { store.settings.reviewBeforeSave }, set: { store.settings.reviewBeforeSave = $0; store.settings.save() }))
                        .toggleStyle(.switch)
                }
            }
            ChangeHistorySettingsCard()
            SettingCard(title: L("Tips")) {
                SettingRow(title: L("Show the tips again"),
                           detail: L("The first save goes through Review Changes again, the first save kept points at Change History, and Global SQL's button glows and its explanation shows, as the first time.")) {
                    Button("Reset Tips") { store.settings.resetTips(); store.settings.save() }
                        .disabled(!store.settings.tipsSeen)
                }
            }
            SettingCard(title: L("Data")) {
                SettingRow(title: L("Keep passwords out of the files"),
                           detail: L("On (team work): passwords are kept encrypted in the .secrets folder of the data folder, which git ignores, and the connection files carry none. Off (personal use): each file carries its passwords, encrypted with your key.")) {
                    Toggle("", isOn: Binding(get: { store.settings.separateSecrets }, set: { store.setSeparateSecrets($0) }))
                        .toggleStyle(.switch)
                }
                SecretKeyRow()
                SettingRow(title: L("Data folder"), detail: (store.folder.path as NSString).abbreviatingWithTildeInPath) {
                    HStack(spacing: 6) {
                        Button("Reveal") { NSWorkspace.shared.activateFileViewerSelecting([store.folder]) }
                        Button("Choose…") {
                            let p = NSOpenPanel(); p.canChooseDirectories = true; p.canChooseFiles = false; p.canCreateDirectories = true
                            p.prompt = L("Use This Folder")
                            if p.runModal() == .OK, let u = p.url,
                               main.confirmDiscardEverywhere(L("Another data folder closes every connection, and the changes that are not saved yet are lost."),
                                                             button: L("Discard and Change Folder")) {
                                for id in Array(main.workspaces.keys) { main.disconnect(id) }
                                main.selectedConnection = nil
                                main.sidebarSelection = nil
                                store.setDataFolder(u)
                            }
                        }
                    }
                }
            }
            UpdateSettingsCard()
            Text("Niu has no accounts or telemetry. Connections can contact databases, APIs and sign-in services. MCP clients can receive query results.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
        }
    }
}

/// Settings › General › Change History: keep it or not, for how long, and clear it.
struct ChangeHistorySettingsCard: View {
    @Environment(ConnectionStore.self) var store
    @State private var confirmClear = false
    private var history: ChangeHistoryStore { ChangeHistoryStore.shared }

    var body: some View {
        SettingCard(title: L("Change History")) {
            SettingRow(title: L("Keep a change history"),
                       detail: L("The rows and documents you change from the grids and document editors, and the SQL that changes data, are kept, as they were and as they became, encrypted with your key, so Change History can show and restore them. It can be turned off for one connection there.")) {
                Toggle("", isOn: Binding(get: { store.settings.changeHistoryEnabled },
                                         set: { store.settings.changeHistoryEnabled = $0; store.settings.save() }))
                    .toggleStyle(.switch)
            }
            SettingRow(title: L("SQL statements"),
                       detail: L("Statements that change data, run from a query tab or by an MCP client. Rows: Niu reads the rows a statement changes before and after it runs, in the same transaction, so the change can be restored like one saved from a grid. Statement only: the statement and the number of rows it changed, which cannot be restored. Statements that Niu cannot follow row by row are always kept as statements.")) {
                Picker("", selection: Binding(get: { store.settings.changeHistorySQL },
                                              set: { store.settings.changeHistorySQL = $0; store.settings.save() })) {
                    Text("Rows, restorable").tag(SQLChangeCapture.Mode.rows.rawValue)
                    Text("Statement only").tag(SQLChangeCapture.Mode.statement.rawValue)
                }.valuePopUp()
            }
            .disabled(!store.settings.changeHistoryEnabled)
            SettingRow(title: L("Days kept"), detail: L("Older changes are deleted. 0 keeps them for ever.")) {
                TextField("", value: Binding(get: { store.settings.changeHistoryDays },
                                             set: { store.settings.changeHistoryDays = max(0, $0); store.settings.save() }),
                          format: .number.grouping(.never))
                    .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 60)
            }
            SettingRow(title: L("Recorded changes"),
                       detail: history.loaded ? String(format: L("%d changes kept in ChangeHistory of the app's folder."), history.entries.count) : L("Reading…")) {
                Button(L("Clear Change History…"), role: .destructive) { confirmClear = true }
                    .disabled(history.loaded && history.entries.isEmpty && history.unreadable == 0)
            }
        }
        .task { await history.load() }
        .confirmationDialog(L("Clear the change history?"), isPresented: $confirmClear) {
            Button(L("Clear Change History"), role: .destructive) { history.removeAll() }
        } message: {
            Text("Every recorded change of every connection is deleted. This cannot be undone.")
        }
    }
}

/// Updates: Sparkle's two settings (`AppUpdater`), or why updates are off in this copy or this run.
struct UpdateSettingsCard: View {
    private var updater: AppUpdater { AppUpdater.shared }

    var body: some View {
        SettingCard(title: L("Updates")) {
            SettingRow(title: L("Automatically check for updates"),
                       detail: updater.offExplanation ?? L("Daily or manual checks contact GitHub. GitHub sees your IP address and may receive your language and the Niu and Sparkle versions.")) {
                Toggle("", isOn: Binding(get: { updater.automaticChecks }, set: { v in updater.setAutomaticChecks(v) }))
                    .toggleStyle(.switch)
                    .disabled(updater.off != nil)
            }
            SettingRow(title: L("Automatically download and install"),
                       detail: L("A new version is downloaded in the background and installed when you quit Niu.")) {
                Toggle("", isOn: Binding(get: { updater.automaticDownloads }, set: { v in updater.setAutomaticDownloads(v) }))
                    .toggleStyle(.switch)
                    .disabled(updater.off != nil || !updater.automaticChecks || !updater.allowsAutomaticDownloads)
            }
        }
    }
}

/// The key that encrypts the passwords: shown or hidden, copied, replaced by one typed (another Mac's) or a new one.
struct SecretKeyRow: View {
    @Environment(ConnectionStore.self) var store
    @State private var current = ""
    @State private var draft = ""
    @State private var editing = false
    @State private var shown = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SettingRow(title: L("Encryption key"),
                       detail: L("Encrypts the saved passwords. To open them on another Mac, set this same key there. If it is lost, the passwords encrypted with it cannot be recovered.")) {
                HStack(spacing: 6) {
                    Button(shown ? L("Hide") : L("Show")) { shown.toggle() }
                    Button("Copy") { copyToPasteboard(current) }
                    Button("Change…") { draft = current; error = nil; editing = true }
                }
            }
            if editing {
                HStack(spacing: 6) {
                    TextField("Key", text: $draft).textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                        .onSubmit(save)
                    Button("Generate") { draft = SecretKey.generate() }
                    Button("Cancel") { editing = false; error = nil }
                    Button("Save", action: save).primaryAction().disabled(draft == current || SecretKey.problem(draft) != nil)
                }
                Text(verbatim: error ?? SecretKey.problem(draft) ?? L("When saved, this Mac's passwords are encrypted again with the new key, and those another Mac encrypted with it open."))
                    .font(.caption).foregroundStyle(error != nil || SecretKey.problem(draft) != nil ? Color.red : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.bottom, 10)   // as the other two states: the row ends 10 pt above the divider
            } else if let problem = store.secretKeyProblem {
                Text(verbatim: problem).font(.caption).foregroundStyle(Color.red)
                    .fixedSize(horizontal: false, vertical: true).padding(.bottom, 10)
            } else {
                Text(verbatim: shown ? current : String(repeating: "•", count: min(current.count, 29)))
                    .font(.system(.body, design: .monospaced)).textSelection(.enabled)
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 6))
                    .padding(.bottom, 10)
            }
        }
        .onAppear { current = store.secretKey ?? "" }
    }

    private func save() {
        guard SecretKey.problem(draft) == nil else { return }
        do {
            try store.setSecretKey(draft)
            current = store.secretKey ?? ""; editing = false; error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }
}

// MARK: - Appearance

struct AppearanceSettings: View {
    @Environment(ConnectionStore.self) var store

    var body: some View {
        SettingsPage {
            SettingCard(title: L("Interface")) {
                SettingRow(title: L("Language"), detail: L("The language of menus and texts. Applied at once.")) {
                    Picker("", selection: Binding(get: { store.settings.language }, set: { store.settings.language = $0; store.settings.save() })) {
                        Text("Same as the system").tag("")
                        Divider()
                        Text(verbatim: "English").tag("en")
                        Text(verbatim: "Español").tag("es")
                        Text(verbatim: "Català").tag("ca")
                    }.valuePopUp()
                }
            }
            SettingCard(title: L("Theme")) {
                ThemePicker(theme: Binding(get: { store.settings.theme }, set: { store.settings.theme = $0; store.settings.save() }))
            }
            SettingCard(title: L("Liquid Glass")) {
                SettingRow(title: L("Glass panels"),
                           detail: L("The sidebar, the tab strip, each tab's header, the filter bar and the bottom bars are floating glass panels instead of flat bands. Applied at once.")) {
                    Toggle("", isOn: Binding(get: { store.settings.liquidGlass },
                                             set: { store.settings.liquidGlass = $0; store.settings.save() }))
                        .toggleStyle(.switch)
                }
            }
            SettingCard(title: L("Tabs")) {
                TabLayoutPicker(layout: Binding(get: { store.settings.tabLayout }, set: { store.settings.tabLayout = $0; store.settings.save() }))
                SettingRow(title: L("Tabs shown"),
                           detail: L("The tabs of every connected connection stay in view whichever is on screen, each with its connection's name; in the column, grouped under it. Or only those of the connection on screen.")) {
                    Picker(selection: TabScopePicker.choice(store)) { TabScopePicker.options } label: { EmptyView() }
                        .pickerStyle(.menu).valuePopUp().labelsHidden().fixedSize()
                }
                SettingRow(title: L("Icons in colour"),
                           detail: L("Each tab's icon in the colour its kind has in the sidebar: tables blue, views purple, queues pink… Off, every icon is grey.")) {
                    Toggle("", isOn: Binding(get: { store.settings.tabIconsInColor },
                                             set: { store.settings.tabIconsInColor = $0; store.settings.save() }))
                        .toggleStyle(.switch)
                }
            }
            SettingCard(title: L("Sidebar")) {
                SettingRow(title: L("Density"),
                           detail: L("How tightly the sidebar lists connections, databases, tables and queues. Comfortable follows the system's sidebar size; Cosy uses its small rows; Compact fits the most. Also in View › Sidebar Density.")) {
                    SegmentedPicker(selection: Binding(get: { SidebarDensity(setting: store.settings.sidebarDensity) },
                                                       set: { store.settings.sidebarDensity = $0.rawValue; store.settings.save() }),
                                    options: SidebarDensity.allCases.map { ($0, $0.title) })
                    .fixedSize()
                }
                SettingRow(title: L("Group objects by type"),
                           detail: L("A database's tables, views, functions and other objects in folders by type. Off, they are one alphabetical list, each with its own icon. Also in View › Group Objects by Type.")) {
                    Toggle("", isOn: Binding(get: { store.settings.sidebarGroupObjects },
                                             set: { store.settings.sidebarGroupObjects = $0; store.settings.save() }))
                        .toggleStyle(.switch)
                }
                SettingRow(title: L("Translucent sidebar"),
                           detail: L("The desktop shows, blurred, behind the sidebar. Applied at once.")) {
                    Toggle("", isOn: Binding(get: { store.settings.translucentSidebar },
                                             set: { store.settings.translucentSidebar = $0; store.settings.save() }))
                        .toggleStyle(.switch)
                }
            }
            SettingCard(title: L("MongoDB")) {
                SettingRow(title: L("Document view"),
                           detail: L("How a collection tab shows its documents when it opens. Each tab can still switch, for itself.")) {
                    SegmentedPicker(selection: Binding(get: { DocViewMode(rawValue: store.settings.mongo.defaultView) ?? .tree },
                                                       set: { v in MongoPrefs.update { $0.defaultView = v.rawValue } }),
                                    options: DocViewMode.allCases.map { ($0, L($0.rawValue)) })
                    .fixedSize()
                }
            }
            DefaultSortSettingsCard()
            ColumnOrderSettingsCard()
            MongoViewSettingsCard()
            FontSettingCard(role: .table)
            FontSettingCard(role: .code)
            SettingCard(title: L("SQL formatting")) {
                SettingRow(title: L("Indentation"),
                           detail: L("Format (⌘I in a query tab) indents clauses, the select list, joins and conditions by this much per level.")) {
                    HStack(spacing: 8) {
                        Text(verbatim: store.settings.formatUseTabs ? L("Tab") : String(format: L("%d spaces"), store.settings.formatIndentWidth))
                            .monospacedDigit().foregroundStyle(.secondary)
                        Stepper("", value: Binding(get: { store.settings.formatIndentWidth }, set: { store.settings.formatIndentWidth = $0; store.settings.save() }),
                                in: 1...8, step: 1)
                        .labelsHidden()
                        .disabled(store.settings.formatUseTabs)
                    }
                }
                SettingRow(title: L("Indent with tabs"), detail: L("One tab per level instead of spaces.")) {
                    Toggle("", isOn: Binding(get: { store.settings.formatUseTabs }, set: { store.settings.formatUseTabs = $0; store.settings.save() }))
                        .labelsHidden().toggleStyle(.switch)
                }
            }
        }
    }

}

/// Column order: the three places that list a table's columns, each its own setting. The first two are the settings
/// the in-place controls change (the Column list's and the Row panel's Table / A–Z), shown live both ways
/// (`TablePrefs` is observed); the grid's is the default for a table without an order of its own (`GridColumnChoice`).
struct MongoViewSettingsCard: View {
    var body: some View {
        SettingCard(title: L("MongoDB documents")) {
            SettingRow(title: L("Line breaks in JSON"),
                       detail: L("The JSON view shows a string's line breaks as lines instead of \\n. Also the view's own button. What is copied is always the JSON itself.")) {
                Toggle("", isOn: Binding(get: { TablePrefs.value.mongoJSONLineBreaks }, set: { v in TablePrefs.update { $0.mongoJSONLineBreaks = v } }))
                    .labelsHidden().toggleStyle(.switch)
            }
            SettingRow(title: L("Compact tree"),
                       detail: L("The tree view with smaller text and tighter rows, to read more of a large document. Also the view's own button.")) {
                Toggle("", isOn: Binding(get: { TablePrefs.value.mongoTreeCompact }, set: { v in TablePrefs.update { $0.mongoTreeCompact = v } }))
                    .labelsHidden().toggleStyle(.switch)
            }
            SettingRow(title: L("Raw values in cards"),
                       detail: L("The Cards view writes values as the shell does instead of for reading (dates in your format, links, text without quotes). Also the view's own button.")) {
                Toggle("", isOn: Binding(get: { TablePrefs.value.mongoCardsRaw }, set: { v in TablePrefs.update { $0.mongoCardsRaw = v } }))
                    .labelsHidden().toggleStyle(.switch)
            }
            SettingRow(title: L("Shell documents at first"),
                       detail: L("How many documents a find or an aggregate without a .limit() of its own brings in the shell. Under the results, Load More brings as many again and Show All the rest; a .limit() in the command is always followed.")) {
                Picker("", selection: Binding(get: { TablePrefs.value.mongoShellLimit }, set: { v in TablePrefs.update { $0.mongoShellLimit = v } })) {
                    ForEach(ShellLimitMenu.choices, id: \.self) { n in Text(verbatim: n.formatted()).tag(n) }
                }
                .labelsHidden().fixedSize()
            }
        }
    }
}

/// Default sort: the order of a table's rows and of a collection's documents when the tab has none of its own. The
/// same setting as the filter bar's gear menu; open tabs take it at their next load.
struct DefaultSortSettingsCard: View {
    var body: some View {
        SettingCard(title: L("Rows")) {
            SettingRow(title: L("Default sort"),
                       detail: L("The order of a table or a collection that has no sort of its own, filtered or not. Descending shows the newest first: by primary key in SQL, by _id in MongoDB. Open tabs take it the next time they load.")) {
                Picker("", selection: Binding(get: { TablePrefs.value.defaultSort }, set: { v in TablePrefs.update { $0.defaultSort = v } })) {
                    Text("Primary key, ascending").tag(TableSettings.DefaultSort.keyAscending)
                    Text("Primary key, descending").tag(TableSettings.DefaultSort.keyDescending)
                    Text("None (the server's order)").tag(TableSettings.DefaultSort.none)
                }
                .labelsHidden().valuePopUp().fixedSize()
            }
        }
    }
}

struct ColumnOrderSettingsCard: View {
    var body: some View {
        SettingCard(title: L("Column order")) {
            SettingRow(title: L("Filter columns list"),
                       detail: L("The Column list of a filter row. Also its Table / A–Z control, and the filter bar's gear menu.")) {
                picker(\.filterColumnOrder)
            }
            SettingRow(title: L("Row panel fields"),
                       detail: L("The fields of the Row panel. Also its Table / A–Z control. Only what is shown changes: what is edited and saved is the same.")) {
                picker(\.rowPanelColumnOrder)
            }
            SettingRow(title: L("Table grid"),
                       detail: L("The columns of a table's grid, for a table without an order of its own. A table can have its own, chosen in its Columns popover (bottom bar), and keeps it.")) {
                picker(\.gridColumnOrder)
            }
        }
    }

    private func picker(_ key: WritableKeyPath<TableSettings, TableSettings.ColumnOrder>) -> some View {
        SegmentedPicker(selection: Binding(get: { TablePrefs.value[keyPath: key] }, set: { v in TablePrefs.update { $0[keyPath: key] = v } }),
                        options: [(.table, L("Table order")), (.alphabetical, L("Alphabetical"))])
        .fixedSize()
    }
}

/// One font setting (Tables and fields, or Code): family, face and size (and, for Tables and fields, fixed-width
/// digits), a preview, and "Use Default Font" in a row of its own. The family and face controls are the same width,
/// trailing-aligned, both pop-up looking with the chevrons; their titles are in the system font like every other
/// control in Settings (the family list draws each name in its own font). Labels and the rest of the app's own text
/// keep the system font.
struct FontSettingCard: View {
    @Environment(ConnectionStore.self) var store
    let role: FontRole

    /// The width of the family and face controls, so they line up on both edges.
    static let controlWidth: CGFloat = 300

    private var setting: FontSetting { CodeFont.normalized(store.settings.font(role)) }
    private var defaults: FontSetting { CodeFont.defaultSetting(role) }

    private func set(_ change: (inout FontSetting) -> Void) {
        var s = store.settings.font(role)
        change(&s)
        store.settings.setFont(role, s)
        store.settings.save()
    }

    var body: some View {
        SettingCard(title: role == .table ? L("Tables and fields") : L("Code")) {
            SettingRow(title: L("Font"), detail: role == .table
                       ? L("Values in grids (tables and query results), the Row panel, value lists, the Structure, Sequences, Enum Types and Replication Slots views, and the MongoDB tree.")
                       : L("Code editors (SQL, definitions, routines, the MongoDB and Redis editors), the MongoDB JSON view and find fields, completion lists and the Redis console.")) {
                CodeFontPicker(role: role, family: Binding(get: { setting.family }, set: { f in
                    let old = setting
                    set { $0.family = f; $0.face = CodeFont.closestFace(old.face, from: old.family, in: f) }
                }))
            }
            SettingRow(title: L("Style"), detail: L("The font's faces that are installed. Bold and italic text in the views (keywords, NULL) may not stand out in a bold or italic face.")) {
                FontFacePicker(family: setting.family, face: Binding(get: { setting.face }, set: { v in set { $0.face = v } }))
            }
            SettingRow(title: L("Size"), detail: String(format: L("From %d to %d pt. The default is %d pt."),
                                                        Int(CodeFont.sizeRange.lowerBound), Int(CodeFont.sizeRange.upperBound), Int(defaults.size))) {
                HStack(spacing: 8) {
                    Text(verbatim: String(format: L("%d pt"), Int(setting.size))).monospacedDigit().foregroundStyle(.secondary)
                    Stepper("", value: Binding(get: { setting.size }, set: { v in set { $0.size = v } }),
                            in: CodeFont.sizeRange, step: 1)
                    .labelsHidden()
                }
            }
            if role == .table {
                let mono = CodeFont.isMonospacedFamily(setting.family)
                SettingRow(title: L("Fixed-width digits"),
                           detail: mono ? L("Numbers line up in columns. This font's digits are fixed-width already.")
                                        : L("Numbers line up in columns: every digit as wide as the others. Letters keep their widths.")) {
                    Toggle("", isOn: Binding(get: { setting.tabularDigits || mono }, set: { v in set { $0.tabularDigits = v } }))
                        .toggleStyle(.switch)
                        .disabled(mono)
                }
                SettingRow(title: L("Number alignment"),
                           detail: L("Where numbers sit in cells and column titles: tables, query results, the MongoDB Table view and Redis lists. A number is a value of a numeric column type, or a numeric value in MongoDB.")) {
                    SegmentedPicker(selection: Binding(get: { setting.numberAlignment }, set: { v in set { $0.numberAlignment = v } }),
                                    options: NumberAlignment.allCases.map { ($0, $0.title) })
                    .fixedSize()
                }
            }
            preview
                .padding(.vertical, 10)
            // A row of its own with the same padding as every other row (10 pt above and below), its button on the
            // trailing edge the pop-ups and the stepper end on. It used to sit 6 pt under the divider and 18 pt above
            // the card's edge.
            HStack {
                Spacer()
                // The font only: the number alignment is not part of it and stays as chosen.
                Button(L("Use Default Font")) { set { let a = $0.numberAlignment; $0 = defaults; $0.numberAlignment = a } }
                    .disabled(setting.fontOnly == defaults.fontOnly)
                    .help(String(format: L("Sets the font, style and size of %@ back to %@."),
                                 role == .table ? L("Tables and fields") : L("Code"), Self.describe(defaults)))
            }
            .padding(.vertical, 10)
        }
    }

    /// "System (SF Pro), Medium, 12 pt", in the app's language.
    static func describe(_ s: FontSetting) -> String {
        let face = CodeFont.faces(family: s.family).first { $0.id == s.face }?.name ?? L("Regular (font weight)")
        return CodeFont.displayName(s.family) + ", " + face + ", " + String(format: L("%d pt"), Int(s.size))
    }

    /// Samples in the setting itself (not the applied fonts), so they change with the controls at once: for the
    /// tables two rows of a grid whose number columns (the id and the total) are aligned as the number alignment says,
    /// and a NULL in italics, at the grid's size; for code a statement and a document.
    @ViewBuilder private var preview: some View {
        Group {
            if role == .table {
                let numbers = Self.horizontal(setting.numberAlignment)
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 4) {
                    GridRow {
                        Text(verbatim: "1042").gridColumnAlignment(numbers); Text(verbatim: "Ana Ferrer"); Text(verbatim: "2024-05-17")
                        Text(verbatim: "149.90").gridColumnAlignment(numbers)
                    }
                    GridRow {
                        Text(verbatim: "1043"); Text(verbatim: "Pau Vidal")
                        Text(verbatim: "NULL").font(font(-0.5, italic: true)).foregroundStyle(.secondary)
                        Text(verbatim: "1118.25")
                    }
                }
                .font(font(-0.5))
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: "SELECT id, total FROM orders;")
                    Text(verbatim: "{ \"status\": \"paid\", \"total\": 149.9 }").foregroundStyle(.secondary)
                }
                .font(font(0))
            }
        }
        .lineLimit(1)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: .textBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator.opacity(0.6)))
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L("Preview"))
    }

    /// The preview's column alignment for a number alignment.
    static func horizontal(_ a: NumberAlignment) -> HorizontalAlignment {
        switch a {
        case .left: return .leading
        case .center: return .center
        case .right: return .trailing
        }
    }

    private func font(_ delta: CGFloat, italic: Bool = false) -> Font {
        let f = CodeFont.font(setting, size: CGFloat(setting.size) + delta)
        return Font((italic ? CodeFont.italic(f) : f) as CTFont)
    }
}

/// The face of a family, from those installed (the system font: its weights, upright and italic). An AppKit pop-up
/// button (`FacePopUp`), so the menu opens on the face in use, ticked, as every pop-up does, and it takes the card's
/// control width exactly: a SwiftUI menu picker kept its own narrower width, centred, and a pull-down `Menu` of
/// buttons (as before) ticked nothing and opened below the button. Its items are the family's faces by `Face.id`;
/// the one shown is `selection(face:family:)`.
struct FontFacePicker: View {
    let family: String
    @Binding var face: String

    /// The menu item that `face` of `family` selects: `face` itself when the family has it, else the regular face
    /// (""), which every family has, so some item is always ticked (also when the setting holds nothing, the default).
    static func selection(face: String, family: String) -> String {
        CodeFont.faces(family: family).contains { $0.id == face } ? face : ""
    }

    var body: some View {
        let faces = CodeFont.faces(family: family)
        // An NSPopUpButton's bezel starts 4 pt further in than the Font button above (measured in a capture); 4 pt
        // wider, both start and end on the same lines.
        FacePopUp(faces: faces, selection: Self.selection(face: face, family: family)) { face = $0 }
            .frame(width: FontSettingCard.controlWidth + 4)
            .disabled(faces.count < 2)
            .help("Choose the font's style")
    }
}

/// An `NSPopUpButton` of faces: one item per face (its name; `representedObject` its id), the selection's item
/// selected.
struct FacePopUp: NSViewRepresentable {
    let faces: [CodeFont.Face]
    let selection: String
    let changed: (String) -> Void

    @MainActor final class Coordinator: NSObject {
        var changed: (String) -> Void = { _ in }
        @objc func picked(_ sender: NSPopUpButton) {
            if let id = sender.selectedItem?.representedObject as? String { changed(id) }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSPopUpButton {
        let b = NSPopUpButton(frame: .zero, pullsDown: false)
        b.bezelStyle = .push
        b.target = context.coordinator
        b.action = #selector(Coordinator.picked(_:))
        return b
    }

    func updateNSView(_ b: NSPopUpButton, context: Context) {
        context.coordinator.changed = changed
        let ids = faces.map(\.id)
        if b.itemArray.compactMap({ $0.representedObject as? String }) != ids || b.itemTitles != faces.map(\.name) {
            b.removeAllItems()
            for f in faces {
                b.addItem(withTitle: f.name)
                b.lastItem?.representedObject = f.id
            }
        }
        if let i = ids.firstIndex(of: selection), b.indexOfSelectedItem != i { b.selectItem(at: i) }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSPopUpButton, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? nsView.intrinsicContentSize.width, height: nsView.intrinsicContentSize.height)
    }
}

/// The font of a role, chosen from a searchable list of the installed families, each name drawn in its own font
/// (monospaced ones first). The list opens scrolled to the family in use, which is ticked and highlighted.
struct CodeFontPicker: View {
    let role: FontRole
    @Binding var family: String
    @State private var open = false

    /// Screenshots only: the role whose list opens by itself.
    @MainActor static var screenshotOpens: FontRole?

    var body: some View {
        Button { open = true } label: {
            HStack(spacing: 6) {
                Text(verbatim: CodeFont.displayName(family)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
            }
            .frame(width: FontSettingCard.controlWidth - 20, alignment: .leading)
        }
        .help("Choose the font")
        .appPopover(isPresented: $open, arrowEdge: .bottom) {
            CodeFontList(family: $family) { open = false }
                .environment(\.locale, Localization.locale)
        }
        .onAppear {
            if Self.screenshotOpens == role {
                Self.screenshotOpens = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { open = true }
            }
        }
    }
}

struct CodeFontList: View {
    @Binding var family: String
    let done: () -> Void
    @State private var query = ""

    var body: some View {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        let mono = CodeFont.families.monospaced.filter { q.isEmpty || $0.lowercased().contains(q) }
        let other = CodeFont.families.proportional.filter { q.isEmpty || $0.lowercased().contains(q) }
        VStack(spacing: 0) {
            TextField(L("Search fonts"), text: $query)
                .textFieldStyle(.roundedBorder)
                .padding(10)
            ScrollViewReader { proxy in
                List {
                    ForEach(["", CodeFont.systemFamily], id: \.self) { f in
                        if q.isEmpty || CodeFont.displayName(f).lowercased().contains(q) { row(f, CodeFont.displayName(f)) }
                    }
                    if !mono.isEmpty {
                        Section(L("Monospaced")) { ForEach(mono, id: \.self) { row($0, $0) } }
                    }
                    if !other.isEmpty {
                        Section(L("Proportional")) { ForEach(other, id: \.self) { row($0, $0) } }
                    }
                    if mono.isEmpty && other.isEmpty && !q.isEmpty && !["", CodeFont.systemFamily].contains(where: { CodeFont.displayName($0).lowercased().contains(q) }) {
                        Text("No font matches").foregroundStyle(.secondary)
                    }
                }
                .listStyle(.inset)
                // Opens on the family in use (a family far down the list was ticked out of sight before).
                .onAppear { DispatchQueue.main.async { proxy.scrollTo(Self.rowID(family), anchor: .center) } }
            }
        }
        .frame(width: 320, height: 420)
    }

    /// The row a family is listed under: its own, or the system monospaced font's for a family the list does not have
    /// (settings are normalized first, so that happens only between an uninstall and the next apply).
    static func rowID(_ family: String) -> String {
        family == CodeFont.systemFamily || CodeFont.families.monospaced.contains(family)
            || CodeFont.families.proportional.contains(family) ? family : ""
    }

    private func row(_ value: String, _ title: String) -> some View {
        let chosen = value == Self.rowID(family)
        return Button { family = value; done() } label: {
            HStack {
                Text(verbatim: title).font(Font(CodeFont.font(family: value, size: 14) as CTFont)).lineLimit(1)
                Spacer()
                if chosen { Image(systemName: "checkmark").foregroundStyle(Color.paletteText) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowBackground(RoundedRectangle(cornerRadius: 5).fill(chosen ? Color.primary.opacity(0.08) : Color.clear).padding(.horizontal, 6))
        .id(value)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}

/// Tabs in a row above the content, or in a column beside the sidebar, chosen from two pictures of the window.
struct TabLayoutPicker: View {
    @Binding var layout: String

    var body: some View {
        HStack(spacing: 28) {
            option("horizontal", L("Horizontal"), L("In a row above the content"))
            option("vertical", L("Vertical"), L("In a column beside the sidebar"))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }

    private func option(_ value: String, _ title: String, _ detail: String) -> some View {
        let selected = (layout == "vertical" ? "vertical" : "horizontal") == value
        return Button { layout = value } label: {
            VStack(spacing: 6) {
                TabSketch(vertical: value == "vertical")
                    .frame(width: 150, height: 99)
                    .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12)))
                    .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(selected ? Color.primary : .clear, lineWidth: 2).padding(-4))
                    .padding(4)
                Text(verbatim: title).font(.body.weight(selected ? .semibold : .regular))
                Text(verbatim: detail).font(.callout).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// A window in miniature: sidebar, the tabs drawn in the accent colour where they sit, rows of a table.
    private struct TabSketch: View {
        let vertical: Bool
        var body: some View {
            let bar = Color.primary.opacity(0.16)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 3) {
                        ForEach([Color.red, .yellow, .green], id: \.self) { Circle().fill($0).frame(width: 5, height: 5) }
                    }
                    .padding(.bottom, 4)
                    ForEach(0..<4, id: \.self) { _ in RoundedRectangle(cornerRadius: 2).fill(bar).frame(height: 6) }
                    Spacer(minLength: 0)
                }
                .padding(8)
                .frame(width: 42)
                if vertical {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(0..<4, id: \.self) { i in
                            RoundedRectangle(cornerRadius: 2).fill(Color.paletteTint.opacity(i == 0 ? 1 : 0.4)).frame(height: 7)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 18).padding(.horizontal, 4)
                    .frame(width: 30)
                }
                VStack(alignment: .leading, spacing: 5) {
                    if !vertical {
                        HStack(spacing: 4) {
                            ForEach(0..<3, id: \.self) { i in Capsule().fill(Color.paletteTint.opacity(i == 0 ? 1 : 0.4)).frame(width: 18, height: 7) }
                        }
                    }
                    ForEach(0..<4, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 2).fill(bar.opacity(i == 1 ? 1 : 0.6)).frame(height: 5)
                    }
                    Spacer(minLength: 0)
                }
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
                .padding([.vertical, .trailing], 4)
            }
        }
    }
}

/// Light, dark or whatever the system uses, chosen from three small pictures of the window.
struct ThemePicker: View {
    @Binding var theme: String

    var body: some View {
        HStack(spacing: 22) {
            option("system", L("Same as the system"), L("Follows macOS"))
            option("light", L("Light"), L("Always light"))
            option("dark", L("Dark"), L("Always dark"))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 16)
    }

    private func option(_ value: String, _ title: String, _ detail: String) -> some View {
        let selected = theme == value
        return Button { theme = value } label: {
            VStack(spacing: 6) {
                sketch(value)
                    .frame(width: 150, height: 99)
                    .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(selected ? Color.primary : .clear, lineWidth: 2).padding(-4))
                    .padding(4)
                Text(verbatim: title).font(.body.weight(selected ? .semibold : .regular))
                Text(verbatim: detail).font(.callout).foregroundStyle(.secondary)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    @ViewBuilder
    private func sketch(_ value: String) -> some View {
        switch value {
        case "light": tinted(.light)
        case "dark": tinted(.dark)
        default:
            ZStack {
                tinted(.light)
                tinted(.dark).mask(alignment: .topLeading) {
                    GeometryReader { g in
                        Path { p in
                            p.move(to: CGPoint(x: g.size.width, y: 0))
                            p.addLine(to: CGPoint(x: g.size.width, y: g.size.height))
                            p.addLine(to: CGPoint(x: 0, y: g.size.height))
                            p.closeSubpath()
                        }
                    }
                }
            }
        }
    }

    private func tinted(_ scheme: ColorScheme) -> some View {
        WindowSketch()
            .background(scheme == .dark ? Color(white: 0.13) : Color(white: 0.93), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12)))
            .environment(\.colorScheme, scheme)
    }

    /// A window in miniature: sidebar with connections, tab chips in the accent colour, rows of a table.
    private struct WindowSketch: View {
        var body: some View {
            let bar = Color.primary.opacity(0.16)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 3) {
                        ForEach([Color.red, .yellow, .green], id: \.self) { Circle().fill($0).frame(width: 5, height: 5) }
                    }
                    .padding(.bottom, 4)
                    ForEach(0..<4, id: \.self) { _ in RoundedRectangle(cornerRadius: 2).fill(bar).frame(height: 6) }
                    Spacer(minLength: 0)
                }
                .padding(8)
                .frame(width: 50)
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 4) {
                        ForEach(0..<3, id: \.self) { i in Capsule().fill(Color.paletteTint.opacity(i == 0 ? 1 : 0.4)).frame(width: 22, height: 8) }
                    }
                    ForEach(0..<4, id: \.self) { i in
                        RoundedRectangle(cornerRadius: 2).fill(bar.opacity(i == 1 ? 1 : 0.6)).frame(height: 5)
                    }
                    Spacer(minLength: 0)
                }
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
                .padding([.vertical, .trailing], 4)
            }
        }
    }
}

// MARK: - MCP

/// Settings › MCP: switch, port, token, writes, state, and what a client needs to connect.
struct MCPSettings: View {
    @Environment(ConnectionStore.self) var store
    @Environment(MainModel.self) var main
    var mcp: MCPServer
    @State private var showToken = false
    @State private var clients = MCPClientsModel(mode: MCPClientsModel.appMode)

    private var url: String { "http://127.0.0.1:\(store.settings.mcpPort)/mcp" }

    private func update(_ change: (inout AppSettings) -> Void) {
        var s = store.settings
        change(&s)
        if s.mcpEnabled && s.mcpToken.isEmpty { s.mcpToken = MCPServer.newToken() }
        store.settings = s
        s.save()
    }

    var body: some View {
        SettingsPage {
            SettingCard(title: L("Server")) {
                SettingRow(title: L("Local MCP server"),
                           detail: L("Lets an AI client on this Mac (Claude Code or another MCP client) list the connections, read their tables and run queries. It only listens on 127.0.0.1 and requires the token. Passwords are never sent to the client; query results are.")) {
                    Toggle("", isOn: Binding(get: { store.settings.mcpEnabled }, set: { v in update { $0.mcpEnabled = v } })).toggleStyle(.switch)
                }
                SettingRow(title: L("Port"), detail: L("The server listens on 127.0.0.1 on this port.")) {
                    TextField("", value: Binding(get: { store.settings.mcpPort }, set: { v in update { $0.mcpPort = v } }),
                              format: .number.grouping(.never))
                        .textFieldStyle(.roundedBorder).multilineTextAlignment(.trailing).frame(width: 70)
                }
                VStack(alignment: .leading, spacing: 4) {
                    SettingRow(title: L("Allow statements that change data"),
                               detail: L("Off, a client can only read: SELECT and other statements that change nothing. On, it can also insert, update, delete and change structure.")) {
                        Toggle("", isOn: Binding(get: { store.settings.mcpAllowWrites }, set: { v in update { $0.mcpAllowWrites = v } })).toggleStyle(.switch)
                    }
                    Label("Connections tagged production are never writable from MCP, whatever this setting says.", systemImage: "exclamationmark.shield")
                        .font(.callout).foregroundStyle(Theme.color(EnvTag.production))
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.bottom, 10)
                }
                if store.settings.mcpEnabled {
                    SettingRow(title: L("Status"), detail: mcp.lastError) {
                        if mcp.running {
                            Label("Running", systemImage: "circle.fill").foregroundStyle(.green).labelStyle(StatusLabelStyle())
                        } else if mcp.lastError != nil {
                            Label("Not running", systemImage: "circle.fill").foregroundStyle(.red).labelStyle(StatusLabelStyle())
                        } else {
                            Label("Stopped", systemImage: "circle.fill").foregroundStyle(.secondary).labelStyle(StatusLabelStyle())
                        }
                    }
                }
            }
            clientSetup
            if store.settings.mcpEnabled {
                SettingCard(title: L("Connection")) {
                    SettingRow(title: L("Access token"),
                               detail: L("Clients send it in the Authorization header. With a new token, connected clients lose access until they get it.")) {
                        HStack(spacing: 6) {
                            Button(showToken ? L("Hide") : L("Show")) { showToken.toggle() }
                            Button("Copy") { copy(store.settings.mcpToken) }
                            Button("New Token") { update { $0.mcpToken = MCPServer.newToken() } }
                        }
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        snippetRow(L("Address"), url)
                        snippetRow(L("Token"), showToken ? store.settings.mcpToken : String(repeating: "•", count: 24), copyValue: store.settings.mcpToken)
                        HStack {
                            Text("Client configuration (JSON)").font(.callout.weight(.medium))
                            Spacer()
                            Button("Copy Claude Code Command") {
                                copy("claude mcp add --transport http niu \(url) --header \"Authorization: Bearer \(store.settings.mcpToken)\"")
                            }
                            Button("Copy JSON") { copy(jsonSnippet(token: store.settings.mcpToken)) }
                        }
                        .controlSize(.small)
                        Text(verbatim: jsonSnippet(token: showToken ? store.settings.mcpToken : "••••••"))
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(10)
                            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                    }
                    .padding(.vertical, 10)
                }
            }
        }
    }

    /// Client setup: this server added to Claude Code, Codex… in one click (MCPClientsSection.swift).
    private var clientSetup: some View {
        MCPClientsSection(model: clients,
                          target: MCPClientTarget(name: "niu", url: url, token: store.settings.mcpToken),
                          serverOn: store.settings.mcpEnabled,
                          turnOn: { update { $0.mcpEnabled = true } },
                          manualJSON: jsonSnippet(token: "••••••"),
                          copyJSON: { copy(jsonSnippet(token: store.settings.mcpToken)) })
    }

    private func snippetRow(_ label: String, _ value: String, copyValue: String? = nil) -> some View {
        HStack(spacing: 8) {
            Text(verbatim: label).foregroundStyle(.secondary).frame(width: 70, alignment: .leading)
            Text(verbatim: value).font(.system(.callout, design: .monospaced)).textSelection(.enabled).lineLimit(1).truncationMode(.middle)
            Spacer()
            Button { copy(copyValue ?? value) } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.borderless).iconControl(L("Copy"))
        }
    }

    private func jsonSnippet(token: String) -> String {
        "{\n  \"mcpServers\": {\n    \"niu\": {\n      \"type\": \"http\",\n      \"url\": \"\(url)\",\n      \"headers\": { \"Authorization\": \"Bearer \(token)\" }\n    }\n  }\n}"
    }

    private func copy(_ s: String) {
        copyToPasteboard(s)
        main.banner = L("Copied. It contains the access token: do not share it.")
    }
}

private struct StatusLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 6) { configuration.icon.font(.system(size: 8)); configuration.title.foregroundStyle(.primary) }
    }
}
