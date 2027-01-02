import AppKit
import SwiftUI

/// One main window (sidebar of connections, tabs of the selected one), a Settings window, the menus and the local
/// MCP server. Screenshot runs use a throwaway folder and never touch the person's saved connections.
@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    let options: LaunchOptions
    let store: ConnectionStore
    let main: MainModel
    let mcp = MCPServer()
    private(set) var window: NSWindow?
    private var lastLanguage: String
    static private(set) var shared: AppDelegate!

    init(options: LaunchOptions) {
        self.options = options
        if options.screenshotPath != nil {
            // A throwaway folder: the check never reads or changes the person's saved connections.
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("niu-shot-\(getpid())")
            Paths.profile = tmp
        }
        store = ConnectionStore()
        if options.screenshotPath != nil, let lang = Self.argument("--lang") {
            store.settings.language = lang
        }
        lastLanguage = store.settings.language
        Localization.use(store.settings.language)
        Self.preferLanguage(store.settings.language)
        CodeFont.apply(table: store.settings.tableFont, code: store.settings.codeFont)
        main = MainModel(store: store)
        main.screenshot = options.screenshotPath != nil
        super.init()
        AppDelegate.shared = self
    }

    var isScreenshot: Bool { options.screenshotPath != nil }

    /// The chosen language also for what the system resolves by itself (standard menus and panels, and SwiftUI text
    /// in sheets and alerts, which do not always inherit the window's locale). Only for this run: it goes into the
    /// argument domain, never into the saved preferences. A change made later in Settings reaches these at the next
    /// launch; everything else (L() and the windows' locale) changes at once.
    private static func preferLanguage(_ language: String) {
        guard !language.isEmpty else { return }
        let defaults = UserDefaults.standard
        var args = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        args["AppleLanguages"] = [language]
        defaults.setVolatileDomain(args, forName: UserDefaults.argumentDomain)
    }

    /// The value after `flag` on the command line (screenshot helpers parse their own flags here).
    static func argument(_ flag: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        AppTheme.apply(store.settings.theme)
        // The main thread's long stretches of the last minutes, for Help ▸ Copy Performance Report.
        MainStallWatch.shared.record()
        buildMenu()
        installTabKeys()
        store.ensureDemo()
        main.resort()
        showMain()
        // The history and saved queries are read now: a file that does not read is moved aside and said once.
        QueryHistoryStore.shared.enabled = store.settings.historyEnabled
        ChangeHistoryStore.shared.apply(store.settings)
        SaveFlow.tours = options.screenshotPath == nil && !ReadOnlyRun.active
        SaveFlow.apply(store.settings)
        SaveFlow.update = { [weak store] change in
            guard let store else { return }
            change(&store.settings)
            store.settings.save()
        }
        for notice in [QueryHistoryStore.shared.notice, SavedQueryStore.shared.notice].compactMap({ $0 }) { store.errors.append(notice) }
        QueryHistoryStore.shared.notice = nil
        SavedQueryStore.shared.notice = nil
        // Settings changes (from the Settings window or the store) reach the theme, the language and the MCP server.
        observeChanges({ [weak store] in store?.settings }, now: false) { [weak self] s in self?.settingsChanged(s) }
        if let shot = options.screenshotPath {
            ScreenshotRunner.run(app: self, path: shot, view: options.screenshotView)
            return
        }
        if ReadOnlyRun.active {
            // A read-only probe run: no MCP server, the window left behind the others, the probe's plan (PerfProbe).
            PerfProbe.start(app: self)
            return
        }
        mcp.apply(settings: store.settings, store: store)
        // Automatic updates (Updates.swift): never in the runs above, nor in a test or a separate profile.
        AppUpdater.shared.start()
        NSApp.activate(ignoringOtherApps: true)
    }

    private func settingsChanged(_ s: AppSettings) {
        AppTheme.apply(s.theme)
        CodeFont.apply(table: s.tableFont, code: s.codeFont)
        QueryHistoryStore.shared.enabled = s.historyEnabled
        ChangeHistoryStore.shared.apply(s)
        SaveFlow.apply(s)
        if s.language != lastLanguage {
            lastLanguage = s.language
            Localization.use(s.language)
            buildMenu()
            SettingsWindow.relabel()
            ActivityWindow.relabel()
            setMainContent()
        }
        if !isScreenshot, !ReadOnlyRun.active { mcp.apply(settings: s, store: store) }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if isScreenshot { return .terminateNow }
        return main.confirmDiscardEverywhere(L("Quitting closes every connection, and the changes that are not saved yet are lost."),
                                             button: L("Discard and Quit")) ? .terminateNow : .terminateCancel
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { showMain() }
        return true
    }

    /// Closes every session (windows' and MCP's) and waits for their queues to run the close, so drivers say goodbye
    /// and ssh tunnels stop. One shared deadline: quitting waits 1 s at most in all, whatever is stuck.
    func applicationWillTerminate(_ notification: Notification) {
        QueryHistoryStore.shared.flush()
        SavedQueryStore.shared.flush()
        ChangeHistoryStore.shared.flush()
        ColumnWidths.save()
        TableFilterMemory.save()
        let deadline = DispatchTime.now() + .seconds(1)
        var sessions = main.workspaces.values.flatMap(\.allSessions)
        for id in main.workspaces.keys { main.disconnect(id) }
        sessions += mcp.closeSessionsForQuit(deadline: deadline)
        for s in sessions { s.waitUntilClosed(deadline: deadline) }
    }

    func application(_ sender: NSApplication, openFile filename: String) -> Bool {
        // AppKit also hands over the values of our own flags (`--profile <folder>`, `--lang es`) as files to open.
        let args = CommandLine.arguments
        let flagValues = args.indices.dropFirst().filter { args[$0 - 1].hasPrefix("--") }.map { args[$0] }
        if isScreenshot || flagValues.contains(filename) { return true }
        guard FileManager.default.fileExists(atPath: filename) else { return false }
        showMain()
        main.openFile(URL(fileURLWithPath: filename))
        return true
    }

    // MARK: main window

    /// `NIU_SCREENSHOT_BACK=1`: a screenshot or check run puts its window behind the other apps' windows and does
    /// not take the focus (stress runs and captures that need no key window stay out of the way of whoever uses the Mac).
    static var screenshotBehind: Bool { ProcessInfo.processInfo.environment["NIU_SCREENSHOT_BACK"] == "1" }

    @objc func showMain() {
        if let w = window {
            if isScreenshot { Self.screenshotBehind ? w.orderBack(nil) : w.orderFront(nil) } else { w.makeKeyAndOrderFront(nil) }
            return
        }
        // Screenshots with NIU_SCREENSHOT_KEY=1: a window that draws as the key window of the active app (the
        // system does not let a process started in the background take the focus).
        let keyEnv = ProcessInfo.processInfo.environment["NIU_SCREENSHOT_KEY"]
        // The sidebar-reveal check posts real double-clicks, which a window behind other apps' does not take: it is a
        // key-looking window too (still behind, never activated).
        let keyLook = isScreenshot && (keyEnv == "1" || keyEnv == "main" || ["sidebar-reveal", "sidebar-click", "title-zoom", "tab-divider", "grid-widths", "values-pg-keys", "values-pg-grid", "tabs-mru", "format-keys", "viewdef-sqlite", "corner", "corner-hidden", "corner-vertical", "corner-vertical-hidden", "rowdetail-shrink"].contains(options.screenshotView))
        KeyLookingWindow.keyToo = keyEnv != "main"
        let w = (keyLook ? KeyLookingWindow.self : NSWindow.self).init(contentRect: NSRect(x: 0, y: 0, width: 1280, height: 800),
                         styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                         backing: .buffered, defer: false)
        w.title = "Niu"
        w.titleVisibility = .hidden
        w.titlebarAppearsTransparent = true
        w.isReleasedWhenClosed = false
        w.identifier = NSUserInterfaceItemIdentifier("main")
        w.minSize = NSSize(width: 900, height: 560)
        w.tabbingMode = .disallowed
        w.delegate = self
        window = w
        WindowDragPause.install { [weak self] in self?.window }
        setMainContent()
        w.center()
        if !isScreenshot, !ReadOnlyRun.active { w.setFrameAutosaveName("Main") }
        if isScreenshot { Self.screenshotBehind ? w.orderBack(nil) : w.orderFront(nil) } else { w.makeKeyAndOrderFront(nil) }
    }

    /// How many times the window's SwiftUI root was made (the window-perf scene checks it is once).
    static var contentMade = 0

    /// (Re)builds the window's SwiftUI root; done again when the language changes so every literal is re-read.
    private func setMainContent() {
        guard let w = window else { return }
        MainStallWatch.note("window content made (launch or language change)")
        Self.contentMade += 1
        MainStallWatch.count("window: content made")
        let root = MainView()
            .environment(store)
            .environment(main)
            .environment(\.locale, Localization.locale)
            .tint(Color.paletteTint)   // neutral chrome (Palette)
            // The push-button style is set inside MainView (its columns, its banner), not here: set on the root it
            // also reached the system sidebar toggle in the title bar, which then drew our bordered button inside its
            // glass (42 × 24 pt instead of 36 × 36) and the glass came out wider than tall, cut flat at top and bottom.
            .id(store.settings.language)
        let frame = w.frame
        w.contentViewController = MainHostingController(rootView: root)
        w.setFrame(frame, display: true)
    }

    // MARK: menu actions

    private var workspace: WorkspaceModel? {
        guard NSApp.keyWindow == nil || NSApp.keyWindow === window else { return nil }
        return main.selectedWorkspace
    }

    @objc func showSettings() { SettingsWindow.show() }
    @objc func showActivityLog() { ActivityWindow.show() }
    /// The standard About window, with the build number in brackets after the version (CFBundleVersion holds the
    /// version itself: see Updates.swift).
    @objc func showAbout() {
        let build = Bundle.main.infoDictionary?["NiuBuildNumber"] as? String
        NSApp.orderFrontStandardAboutPanel(options: build.map { [.version: $0] } ?? [:])
    }
    @objc func newConnection() { showMain(); main.newConnection() }
    @objc func chooseFile() { showMain(); main.chooseFile() }
    @objc func showImport() { showMain(); main.sheet = .importer }
    @objc func openDataFolder() { main.openDataFolder() }
    @objc func newQueryTab() { workspace?.openQueryTab() }
    @objc func refreshWorkspace() { workspace?.refreshAll() }
    @objc func commitChanges() { workspace?.commitActive() }
    @objc func runQuery() { workspace?.runActive() }
    @objc func reviewChanges() {
        guard let ws = workspace, ws.state == .ready else { return }
        // SQL databases, and MongoDB (staged document edits); Redis has nothing to review.
        if case .redis = ws.session.backend { return }
        ws.reviewing = true
    }
    @objc func backUpDatabase() { if let id = main.selectedConnection { showMain(); main.openBackup(id, restore: false) } }
    @objc func restoreDatabase() { if let id = main.selectedConnection { showMain(); main.openBackup(id, restore: true) } }
    @objc func toggleQueryLog() { workspace?.showLog.toggle() }
    @objc func showQueryHistory() { workspace?.showQueryPane(.history) }
    @objc func showSavedQueries() { workspace?.showQueryPane(.saved) }
    @objc func saveQuery() {
        guard let ws = workspace else { return }
        if case .query(let m)? = ws.activeTab?.content { m.beginSave() } else { ws.showQueryPane(.saved) }
    }
    /// Export and Import of the table or result on screen (they left the table's own bar for the File menu).
    @objc func exportRows() {
        guard let ws = workspace else { return }
        switch ws.activeTab?.content {
        case .table(let m)?: m.beginExport()
        case .query(let m)?:
            let i = min(m.selectedResult, m.results.count - 1)
            if i >= 0, !m.results[i].columns.isEmpty { m.exportSheet = TableExportModel(query: m, result: i) }
        default: break
        }
    }
    @objc func importRows() {
        if case .table(let m)? = workspace?.activeTab?.content { m.beginImport() }
    }
    /// ⌘F: Find in a text view that has the focus (the SQL editor, the JSON view, a definition); in a table tab's data,
    /// the filter bar; otherwise the usual Find.
    @objc func find(_ sender: Any?) { find(in: NSApp.keyWindow, sender) }

    /// What ⌘F does with `window` as the key window (the screenshot checks pass the window: they run in the background).
    func find(in window: NSWindow?, _ sender: Any?) {
        let findAction = #selector(NSTextView.performFindPanelAction(_:))
        if let tv = window?.firstResponder as? NSTextView, !tv.isFieldEditor {
            NSApp.sendAction(findAction, to: tv, from: sender)
            return
        }
        if let ws = workspace, case .table(let m)? = ws.activeTab?.content, m.mode == .data {
            m.toggleFilterBar()
            return
        }
        NSApp.sendAction(findAction, to: nil, from: sender)
    }
    /// ⌘J: the selected row's referenced row (the focused cell's foreign key, a menu when there are several).
    @objc func goToReferencedRow() {
        if let ws = workspace, case .table(let m)? = ws.activeTab?.content, m.mode == .data { m.gridActions.followLink(.outgoing) }
    }
    /// ⇧⌘J: the rows of other tables that reference the selected row.
    @objc func showReferencingRows() {
        if let ws = workspace, case .table(let m)? = ws.activeTab?.content, m.mode == .data { m.gridActions.followLink(.incoming) }
    }
    /// Show or Hide Sidebar (⌃⌘S): the split view's column visibility, which the title bar's toggle sets too. Not the
    /// responder chain's toggleSidebar(_:), which reaches the split view only while something inside it has the focus.
    @objc func toggleSidebar() {
        main.columnVisibility = main.columnVisibility == .detailOnly ? .all : .detailOnly
    }
    /// View › Sidebar Density: the same setting as Settings › Appearance › Sidebar, saved and applied at once.
    @objc func setSidebarDensity(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let d = SidebarDensity(rawValue: raw) else { return }
        store.settings.sidebarDensity = d.rawValue
        store.settings.save()
    }
    /// View › Group Objects by Type: the same setting as Settings › Appearance › Sidebar.
    @objc func toggleGroupObjects() {
        store.settings.sidebarGroupObjects.toggle()
        store.settings.save()
    }
    /// Positional: the tabs in the order they are shown (`MainModel.shownTabs`).
    /// Tabs are in view, those of other connections included, and the main window has the keys.
    private var showsTabs: Bool { (NSApp.keyWindow == nil || NSApp.keyWindow === window) && (main.selectedWorkspace != nil || main.keepsOtherTabs) }
    @objc func nextTab() { if showsTabs { main.selectTab(offset: 1) } }
    @objc func previousTab() { if showsTabs { main.selectTab(offset: -1) } }
    @objc func numberedTab(_ sender: NSMenuItem) { if showsTabs { main.selectTab(number: sender.tag) } }

    /// ⌃Tab / ⌃⇧Tab go by use (`MainModel.walkTabs`): a step on each press while ⌃ is held, the walk committed when ⌃
    /// is released (flagsChanged) or the app is left. Only in the main window with no sheet on it; elsewhere the keys
    /// keep their usual meaning (moving between controls). A key press that arrives without ⌃ held (a menu item, a
    /// remapped key) is committed at once.
    private var tabKeyMonitor: Any?
    private func installTabKeys() {
        tabKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { [weak self] e in
            let type = e.type, code = e.keyCode, flags = e.modifierFlags, number = e.windowNumber
            let used = MainActor.assumeIsolated { self?.tabKey(type, code, flags, window: number) ?? false }
            return used ? nil : e
        }
        NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.main.endTabWalk() }
        }
    }
    /// True: the event was used (a ⌃Tab step).
    func tabKey(_ type: NSEvent.EventType, _ keyCode: UInt16, _ flags: NSEvent.ModifierFlags, window number: Int) -> Bool {
        let mods = flags.intersection([.command, .option, .control, .shift])
        if type == .flagsChanged {
            if main.tabMRU.walking && !mods.contains(.control) { main.endTabWalk() }
            return false
        }
        guard type == .keyDown, keyCode == 48, mods == .control || mods == [.control, .shift],
              let w = window, number == w.windowNumber, w.attachedSheet == nil, showsTabs else { return false }
        main.walkTabs(mods.contains(.shift) ? -1 : 1)
        return true
    }

    /// Help ▸ Copy Performance Report: numbers only (`PerformanceReport`).
    @objc func copyPerformanceReport() { PerformanceReport.copy(workspace) }

    @objc func closeTab() {
        if let ws = workspace, let t = ws.selectedTab { ws.closeTab(t) } else { NSApp.keyWindow?.performClose(nil) }
    }

    private func buildMenu() {
        let bar = NSMenu()
        func add(_ title: String, _ items: [NSMenuItem]) -> NSMenu {
            let top = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let m = NSMenu(title: title)
            items.forEach { m.addItem($0) }
            top.submenu = m
            bar.addItem(top)
            return m
        }
        func item(_ t: String, _ s: Selector?, _ k: String = "", mods: NSEvent.ModifierFlags = .command, mine: Bool = false) -> NSMenuItem {
            let i = NSMenuItem(title: L(t), action: s, keyEquivalent: k)
            i.keyEquivalentModifierMask = mods
            if mine { i.target = self }
            return i
        }
        _ = add("Niu", [
            item("About Niu", #selector(showAbout), mine: true),
            { let i = item("Check for Updates…", #selector(AppUpdater.checkForUpdates(_:))); i.target = AppUpdater.shared; return i }(),
            .separator(),
            item("Settings…", #selector(showSettings), ",", mine: true),
            .separator(),
            item("Hide Niu", #selector(NSApplication.hide(_:)), "h"),
            item("Hide Others", #selector(NSApplication.hideOtherApplications(_:)), "h", mods: [.command, .option]),
            item("Show All", #selector(NSApplication.unhideAllApplications(_:))),
            .separator(),
            item("Quit Niu", #selector(NSApplication.terminate(_:)), "q"),
        ])
        _ = add(L("File"), [
            item("New Connection…", #selector(newConnection), "n", mine: true),
            item("Open File…", #selector(chooseFile), "o", mine: true),
            item("New Query Tab", #selector(newQueryTab), "t", mine: true),
            item("Save Query…", #selector(saveQuery), "s", mods: [.command, .option], mine: true),
            .separator(),
            item("Run", #selector(runQuery), "\r", mine: true),
            item("Save Changes", #selector(commitChanges), "s", mine: true),
            item("Review Changes…", #selector(reviewChanges), "s", mods: [.command, .shift], mine: true),
            .separator(),
            item("Close Tab", #selector(closeTab), "w", mine: true),
            item("Close Window", #selector(NSWindow.performClose(_:)), "w", mods: [.command, .shift]),
            .separator(),
            item("Back Up Database…", #selector(backUpDatabase), mine: true),
            item("Restore Database…", #selector(restoreDatabase), mine: true),
            .separator(),
            item("Export Rows…", #selector(exportRows), "e", mods: [.command, .option], mine: true),
            item("Import Rows into Table…", #selector(importRows), mine: true),
            .separator(),
            item("Import…", #selector(showImport), mine: true),
            item("Open Data Folder", #selector(openDataFolder), mine: true),
        ])
        _ = add(L("Edit"), [
            item("Undo", Selector(("undo:")), "z"),
            item("Redo", Selector(("redo:")), "z", mods: [.command, .shift]),
            .separator(),
            item("Cut", #selector(NSText.cut(_:)), "x"),
            item("Copy", #selector(NSText.copy(_:)), "c"),
            item("Paste", #selector(NSText.paste(_:)), "v"),
            item("Select All", #selector(NSText.selectAll(_:)), "a"),
            .separator(),
            { let f = item("Find…", #selector(find(_:)), "f", mine: true); f.tag = Int(NSFindPanelAction.showFindPanel.rawValue); return f }(),
        ])
        _ = add(L("View (menu)"), [
            item("Reload", #selector(refreshWorkspace), "r", mine: true),
            item("Show or Hide Query Log", #selector(toggleQueryLog), "c", mods: [.command, .shift], mine: true),
            item("Query History", #selector(showQueryHistory), "y", mine: true),
            item("Saved Queries", #selector(showSavedQueries), "y", mods: [.command, .option], mine: true),
            .separator(),
            item("Go to Referenced Row", #selector(goToReferencedRow), "j", mine: true),
            item("Show Referencing Rows", #selector(showReferencingRows), "j", mods: [.command, .shift], mine: true),
            .separator(),
            item("Show or Hide Sidebar", #selector(toggleSidebar), "s", mods: [.command, .control], mine: true),
            { () -> NSMenuItem in
                let top = item("Sidebar Density", nil)
                let sub = NSMenu(title: L("Sidebar Density"))
                for d in SidebarDensity.allCases {
                    let i = NSMenuItem(title: d.title, action: #selector(setSidebarDensity(_:)), keyEquivalent: "")
                    i.target = self
                    i.representedObject = d.rawValue
                    sub.addItem(i)
                }
                top.submenu = sub
                return top
            }(),
            item("Group Objects by Type", #selector(toggleGroupObjects), "", mine: true),
            item("Enter Full Screen", #selector(NSWindow.toggleFullScreen(_:)), "f", mods: [.command, .control]),
        ])
        // ⌘1…⌘9 work without a menu line of their own (hidden items keep their shortcuts); ⌃Tab is `tabKey`.
        func hidden(_ i: NSMenuItem) -> NSMenuItem { i.isHidden = true; i.allowsKeyEquivalentWhenHidden = true; return i }
        var tabItems: [NSMenuItem] = [
            item("Show Next Tab", #selector(nextTab), "]", mods: [.command, .shift], mine: true),
            item("Show Previous Tab", #selector(previousTab), "[", mods: [.command, .shift], mine: true),
        ]
        for n in 1...9 {
            let i = hidden(item("Show Next Tab", #selector(numberedTab(_:)), "\(n)", mine: true))
            i.tag = n
            tabItems.append(i)
        }
        let win = add(L("Window"), [
            item("Minimize", #selector(NSWindow.performMiniaturize(_:)), "m"),
            item("Zoom", #selector(NSWindow.performZoom(_:))),
            .separator(),
        ] + tabItems + [
            .separator(),
            item("Niu", #selector(showMain), "0", mine: true),
            item(ActivityWindow.title, #selector(showActivityLog), "c", mods: [.command, .shift, .option], mine: true),
            .separator(),
            item("Bring All to Front", #selector(NSApplication.arrangeInFront(_:))),
        ])
        let help = add(L("Help"), [
            item("Copy Performance Report", #selector(copyPerformanceReport), mine: true),
        ])
        NSApp.mainMenu = bar
        NSApp.windowsMenu = win
        NSApp.helpMenu = help
    }
}

extension AppDelegate: NSMenuItemValidation {
    /// Back Up and Restore need a connected connection of a kind that has them; the tooltip says why not.
    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(exportRows):
            switch workspace?.activeTab?.content {
            case .table(let m)?: return m.mode == .data
            case .query(let m)?: return m.results.contains { !$0.columns.isEmpty }
            default: return false
            }
        case #selector(importRows):
            if case .table(let m)? = workspace?.activeTab?.content { return m.mode == .data && !m.isView }
            return false
        case #selector(goToReferencedRow), #selector(showReferencingRows):
            guard case .table(let m)? = workspace?.activeTab?.content, m.mode == .data, !m.selection.isEmpty else { return false }
            return item.action == #selector(goToReferencedRow) ? !m.foreignKeys.outgoing.isEmpty : !m.foreignKeys.incoming.isEmpty
        case #selector(toggleGroupObjects):
            item.state = store.settings.sidebarGroupObjects ? .on : .off
            return true
        case #selector(setSidebarDensity(_:)):
            item.state = (item.representedObject as? String) == SidebarDensity(setting: store.settings.sidebarDensity).rawValue ? .on : .off
            return true
        case #selector(showQueryHistory), #selector(showSavedQueries), #selector(saveQuery):
            guard let ws = workspace, case .sql = ws.session.backend, ws.state == .ready else { return false }
            return true
        default: break
        }
        let restore = item.action == #selector(restoreDatabase)
        guard item.action == #selector(backUpDatabase) || restore else { return true }
        let why = main.selectedConnection.map { main.backupBlocker($0, restore: restore) } ?? L("Select a connection first.")
        item.toolTip = why
        return why == nil
    }
}

/// Screenshots only: a window that reports itself key and main, so its controls draw as in the window being used.
final class KeyLookingWindow: NSWindow {
    /// False (NIU_SCREENSHOT_KEY=main): main but not key, as while another window of the app has the focus.
    @MainActor static var keyToo = true
    override var isKeyWindow: Bool { Self.keyToo }
    override var isMainWindow: Bool { true }
}


/// The main window's SwiftUI root: times each layout pass of the whole window while `MainStallWatch` measures (a pass
/// per scroll frame of the grid would be a cost of every view in the window, not of the grid).
final class MainHostingController<Root: View>: NSHostingController<Root> {
    private var started: CFTimeInterval = 0
    override func viewWillLayout() {
        started = CACurrentMediaTime()
        super.viewWillLayout()
    }
    override func viewDidLayout() {
        super.viewDidLayout()
        let ms = (CACurrentMediaTime() - started) * 1000
        MainStallWatch.add("window: root layout", ms: ms)
    }
}
