import Foundation

/// Text shown to the person, in the language chosen in Settings (English is the source: the key is the text).
func L(_ s: String) -> String { Localization.bundle.localizedString(forKey: s, value: s, table: nil) }

/// The interface language. "" follows the system (the bundle's own choice); "en", "es" or "ca" use that `.lproj`.
/// SwiftUI text takes it from the `locale` environment value the windows are given (see `Localization.locale`).
enum Localization {
    /// Set on the main actor, read from any thread (drivers and the MCP server build messages with `L`): under a lock.
    private static let current = LockedValue<(language: String, bundle: Bundle)>(("", Bundle.main))
    static var language: String { current.get().language }
    static var bundle: Bundle { current.get().bundle }

    static func use(_ language: String) {
        if !language.isEmpty, let p = Bundle.main.path(forResource: language, ofType: "lproj"), let b = Bundle(path: p) {
            current.set((language, b))
        } else {
            current.set((language, .main))
        }
    }

    /// The locale SwiftUI looks strings up with: the chosen language, or the one the bundle picked from the system.
    /// When that is the bundle's own language, the current locale itself: SwiftUI looks a text up in the bundle's
    /// cached table only when given the current locale; with any other locale (an equal one made from an identifier
    /// too) it reads and parses Localizable.strings again for every text it resolves, about 3 ms a text (measured;
    /// `SelfTestLocalization`), which made every update of the window stall. A language chosen in Settings during the
    /// run (the bundle keeps the one it picked at launch) uses that path until the next launch.
    static var locale: Locale {
        let own = Bundle.main.preferredLocalizations.first ?? "en"
        let wanted = language.isEmpty ? own : language
        return wanted == own ? .current : Locale(identifier: wanted)
    }
}

enum Paths {
    /// `--profile <folder>`: this run keeps its settings, key and (by default) its connections in that folder
    /// instead of the person's own, so a demo or a test never touches their data.
    /// Set on the main actor (launch, self-test), read from any thread through `support`: under a lock.
    static var profile: URL? {
        get { profileBox.get() }
        set { profileBox.set(newValue) }
    }
    private static let profileBox = LockedValue<URL?>({
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--profile"), i + 1 < args.count else { return nil }
        return URL(fileURLWithPath: args[i + 1], isDirectory: true)
    }())

    /// The app's folder in `Application Support`.
    static let folderName = "Niu"

    static var support: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let u = profile ?? base.appendingPathComponent(folderName, isDirectory: true)
        if !ReadOnlyRun.active { try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true) }
        return u
    }

    /// Where the connection files go until the person chooses a folder of their own (a git repository, a synced
    /// folder): inside the app's folder, so the first run asks for no permission.
    static var defaultDataFolder: URL { support.appendingPathComponent("Connections", isDirectory: true) }
}

struct AppSettings: Codable, Equatable {
    /// nil: `Paths.defaultDataFolder`.
    var dataFolder: String?
    /// "Team" (the default): connection files are written without their passwords.
    var separateSecrets = true
    /// Local MCP server for AI clients: off by default, loopback only, bearer token required.
    var mcpEnabled = false
    var mcpPort = 7398
    var mcpToken = ""
    /// Statements that change data or structure, when they come from an MCP client. Off by default; never allowed
    /// on a connection tagged production.
    var mcpAllowWrites = false
    /// "system", "light" or "dark".
    var theme = "system"
    /// "" follows the system; otherwise "en", "es" or "ca".
    var language = ""
    /// The folder of pg_dump, mysqldump, mongodump… chosen in the backup sheet ("" = only the usual places).
    var dumpToolFolder = ""
    /// Executables chosen one by one for the official tools (tool name → path), ahead of the folder and the search.
    var dumpToolPaths: [String: String] = [:]
    /// Filter bar defaults and the default order of table tabs.
    var table = TableSettings()
    /// The SQL run from query tabs is kept on disk (passwords masked) for the history panel.
    var historyEnabled = true
    /// Changes saved from grids and document editors are kept, sealed, for Change History (`ChangeHistoryStore`):
    /// on by default, for `changeHistoryDays` days (0: for ever), except for the connections in `changeHistoryOff`.
    var changeHistoryEnabled = true
    var changeHistoryDays = 90
    var changeHistoryOff: [String] = []
    /// How Change History keeps SQL written by hand, from query tabs and MCP clients (`SQLChangeCapture.Mode`):
    /// "rows", read before and after so it can be restored (the default), or "statement", the statement and its row
    /// count only.
    var changeHistorySQL = "rows"
    /// ⌘S and Save Changes open Review Changes (the statements that will run) instead of saving at once. Off by
    /// default; the very first save opens it anyway (`saveTourReviewed`), and the first save kept by the server points
    /// at Change History (`saveTourHistoryShown`).
    var reviewBeforeSave = false
    var saveTourReviewed = false
    var saveTourHistoryShown = false

    /// Settings › Reset Tips: the first-time steps come back as on a new Mac — the first save through Review Changes,
    /// the first save kept pointing at Change History, Global SQL's explanation and its glowing button. What was
    /// chosen (Review changes before saving, the donation note's state) stays.
    mutating func resetTips() {
        saveTourReviewed = false
        saveTourHistoryShown = false
        globalSQL.guideHidden = false
        globalSQL.buttonUsed = false
    }

    /// Whether any first-time step was already seen (Reset Tips has something to do).
    var tipsSeen: Bool { saveTourReviewed || saveTourHistoryShown || globalSQL.guideHidden || globalSQL.buttonUsed }
    /// The Code font (code editors, the MongoDB JSON view and find fields, completion lists, the Redis console): a
    /// family name ("" the system's monospaced font), a face (`FontSetting.face`, "" regular) and a size. Settings
    /// files from before them lack the keys: the defaults apply.
    var codeFontFamily = ""
    var codeFontSize = CodeFont.defaultSize
    var codeFontFace = ""
    /// The Tables and fields font (grid cells, the Row panel's values, value lists, structure values, the MongoDB
    /// tree). Default: the system font (SF Pro) in its medium weight (`CodeFont.defaultSetting(.table)`). A stored
    /// value is used as it is ("" is SF Mono, chosen). Files from before it lack the keys: when the Code font there is
    /// a choice (another family or face than SF Mono regular), the tables take it, as they did then; otherwise the
    /// default.
    var tableFontFamily = CodeFont.systemFamily
    var tableFontSize = CodeFont.defaultSize
    var tableFontFace = "medium"
    /// Tables and fields: a proportional font's digits fixed-width ("Fixed-width digits", off by default).
    var tableFontTabularDigits = false
    /// Tables and fields: how numbers are aligned in grid cells, "left" (the default, as grids always drew them),
    /// "center" or "right" (`NumberAlignment`; an unknown value reads as left).
    var tableNumberAlignment = NumberAlignment.left.rawValue

    var codeFont: FontSetting {
        get { FontSetting(family: codeFontFamily, face: codeFontFace, size: codeFontSize) }
        set { codeFontFamily = newValue.family; codeFontFace = newValue.face; codeFontSize = newValue.size }
    }
    var tableFont: FontSetting {
        get {
            FontSetting(family: tableFontFamily, face: tableFontFace, size: tableFontSize, tabularDigits: tableFontTabularDigits,
                        numberAlignment: NumberAlignment(setting: tableNumberAlignment))
        }
        set {
            tableFontFamily = newValue.family; tableFontFace = newValue.face; tableFontSize = newValue.size
            tableFontTabularDigits = newValue.tabularDigits
            tableNumberAlignment = newValue.numberAlignment.rawValue
        }
    }
    func font(_ role: FontRole) -> FontSetting { role == .table ? tableFont : codeFont }
    mutating func setFont(_ role: FontRole, _ s: FontSetting) { if role == .table { tableFont = s } else { codeFont = s } }
    /// "horizontal" (a strip above the content) or "vertical" (a column beside the sidebar).
    var tabLayout = "horizontal"
    /// Width of the vertical tab column, set by dragging its edge.
    var tabColumnWidth = 200.0
    /// Settings › Appearance › Tabs › Icons in colour: each tab's symbol in the colour its kind has in the sidebar
    /// (on, the default), or all in the chrome's grey.
    var tabIconsInColor = true
    /// The tabs shown, in the row and in the column: "all" (those of every connected connection, the default) or
    /// "connection" (those of the connection on screen). Until 0.7.4 this was `tabScope`, for the column only,
    /// "connection" by default and saved with every other setting, chosen or not: that key is not read.
    var tabsShown = "all"
    /// The sidebar's rows: "comfortable" (the default, the system's row size), "cosy" or "compact" (`SidebarDensity`).
    var sidebarDensity = "comfortable"
    /// A database's objects in the sidebar: in Tables, Views, Functions… folders (true, the default), or in one
    /// alphabetical list.
    var sidebarGroupObjects = true
    /// Settings › Appearance › Liquid Glass › Glass panels: the sidebar and the bands around a tab's content (tab
    /// strip, headers, filter bar, bottom bars) are floating glass panels instead of flat surfaces. Off by default.
    var liquidGlass = false
    /// Settings › Appearance › Sidebar › Translucent sidebar: the desktop shows, blurred, behind the sidebar
    /// (`SidebarSurface`). Off by default.
    var translucentSidebar = false
    /// The order of the sidebar's connections: "tag" (sections by environment, the default), "group" or "lastUsed"
    /// (`ConnectionSort`).
    var sidebarConnectionSort = "tag"
    /// When each connection last connected on this Mac (its id → seconds since 1970), for the "last connection"
    /// order. Ids of deleted connections are dropped when the next one is noted.
    var connectionLastUsed: [String: Double] = [:]
    /// Format (⌘I) in the query editor: spaces per level (1–8), or a tab per level.
    var formatIndentWidth = 2
    var formatUseTabs = false
    /// The Pivot view tints its cells by their value ("Colours" in its bar). On by default. In 0.7.0 and 0.7.1 this was
    /// `pivotColours`, off by default and saved with every other setting, chosen or not: that key is not read.
    var pivotTinted = true
    /// MongoDB collection tabs: pinned tree columns per collection, and the review panel's state.
    var mongo = MongoSettings()
    /// Global SQL: the guide's state and the one-time thank-you note (`GlobalSQLSettings`).
    var globalSQL = GlobalSQLSettings()

    var verticalTabs: Bool { tabLayout == "vertical" }
    /// One level of indentation for Format.
    var formatIndent: String { formatUseTabs ? "\t" : String(repeating: " ", count: min(8, max(1, formatIndentWidth))) }
    var tabsOfAllConnections: Bool { tabsShown != "connection" }

    init() {}

    /// Each field on its own: one of the wrong type keeps its default (and is named in `invalidFieldsKey`'s list)
    /// instead of costing the others. Only a file that is not a JSON object at all fails as a whole.
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        let invalid = d.userInfo[AppSettings.invalidFieldsKey] as? InvalidFields
        func value<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
            do { return try c.decodeIfPresent(T.self, forKey: key) ?? fallback } catch {
                invalid?.add(key.stringValue)
                return fallback
            }
        }
        dataFolder = value(.dataFolder, nil as String?)
        separateSecrets = value(.separateSecrets, true)
        mcpEnabled = value(.mcpEnabled, false)
        mcpPort = value(.mcpPort, 7398)
        mcpToken = value(.mcpToken, "")
        mcpAllowWrites = value(.mcpAllowWrites, false)
        changeHistorySQL = value(.changeHistorySQL, "rows")
        theme = value(.theme, "system")
        language = value(.language, "")
        dumpToolFolder = value(.dumpToolFolder, "")
        dumpToolPaths = value(.dumpToolPaths, [:])
        table = value(.table, TableSettings())
        historyEnabled = value(.historyEnabled, true)
        changeHistoryEnabled = value(.changeHistoryEnabled, true)
        changeHistoryDays = value(.changeHistoryDays, 90)
        changeHistoryOff = value(.changeHistoryOff, [])
        reviewBeforeSave = value(.reviewBeforeSave, false)
        saveTourReviewed = value(.saveTourReviewed, false)
        saveTourHistoryShown = value(.saveTourHistoryShown, false)
        codeFontFamily = value(.codeFontFamily, "")
        codeFontSize = value(.codeFontSize, CodeFont.defaultSize)
        codeFontFace = value(.codeFontFace, "")
        // Before there were two settings, the code font was the tables' too: a file with no table font key and a
        // code font other than the Code default (a choice that reached the tables then) keeps it for the tables.
        // Otherwise a missing key takes the Tables and fields default; a stored family without a face (a file from
        // before faces) is that family's regular face, as it was.
        let legacy = !c.contains(.tableFontFamily) && !c.contains(.tableFontFace) && !c.contains(.tableFontSize)
            && codeFont != CodeFont.defaultSetting(.code)
        let tableDefault = legacy ? codeFont : CodeFont.defaultSetting(.table)
        tableFontFamily = value(.tableFontFamily, tableDefault.family)
        tableFontSize = value(.tableFontSize, tableDefault.size)
        tableFontFace = value(.tableFontFace, c.contains(.tableFontFamily) ? "" : tableDefault.face)
        tableFontTabularDigits = value(.tableFontTabularDigits, false)
        tableNumberAlignment = value(.tableNumberAlignment, NumberAlignment.left.rawValue)
        tabLayout = value(.tabLayout, "horizontal")
        tabColumnWidth = value(.tabColumnWidth, 200.0)
        tabIconsInColor = value(.tabIconsInColor, true)
        tabsShown = value(.tabsShown, "all")
        sidebarDensity = value(.sidebarDensity, "comfortable")
        sidebarGroupObjects = value(.sidebarGroupObjects, true)
        liquidGlass = value(.liquidGlass, false)
        translucentSidebar = value(.translucentSidebar, false)
        sidebarConnectionSort = value(.sidebarConnectionSort, "tag")
        connectionLastUsed = value(.connectionLastUsed, [:])
        formatIndentWidth = value(.formatIndentWidth, 2)
        formatUseTabs = value(.formatUseTabs, false)
        pivotTinted = value(.pivotTinted, true)
        mongo = value(.mongo, MongoSettings())
        globalSQL = value(.globalSQL, GlobalSQLSettings())
    }

    /// Decoder `userInfo` values must be Sendable; the list sits behind a lock.
    final class InvalidFields: Sendable {
        private let list = LockedValue<[String]>([])
        var names: [String] { list.get() }
        func add(_ name: String) { list.update { $0.append(name) } }
    }
    static let invalidFieldsKey = CodingUserInfoKey(rawValue: "niu.settings.invalidFields")!

    /// How the file was found at launch.
    enum LoadState: Equatable {
        /// No file: first run (or deleted). The only case in which the defaults are saved on their own.
        case missing
        /// Read; `invalidFields` lists those of the wrong type, which keep their default.
        case loaded(invalidFields: [String])
        /// There but unreadable or not a JSON object: copied aside (`backup`, nil if even that failed) and left as
        /// it is. The defaults are used and nothing is saved until a setting is changed.
        case corrupt(backup: URL?, reason: String)
    }

    static var file: URL { Paths.support.appendingPathComponent("settings.json") }

    static func load() -> (settings: AppSettings, state: LoadState) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: file.path) else { return (AppSettings(), .missing) }
        do {
            let data = try Data(contentsOf: file)
            let dec = JSONDecoder(), invalid = InvalidFields()
            dec.userInfo[invalidFieldsKey] = invalid
            let s = try dec.decode(AppSettings.self, from: data)
            return (s, .loaded(invalidFields: invalid.names))
        } catch {
            let stamp = ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: [.withYear, .withMonth, .withDay, .withTime])
            let backup = file.deletingLastPathComponent().appendingPathComponent("settings.corrupt-\(stamp).json")
            let copied = !ReadOnlyRun.blocksWrite("settings copy") && (try? fm.copyItem(at: file, to: backup)) != nil
            if copied { try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: backup.path) }
            return (AppSettings(), .corrupt(backup: copied ? backup : nil, reason: error.localizedDescription))
        }
    }

    /// Owner-only (0600): the file holds the MCP token.
    @discardableResult
    func save() -> Error? {
        if ReadOnlyRun.blocksWrite("settings") { return nil }
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        do {
            try PrivateFile.write(try enc.encode(self), to: AppSettings.file)
            return nil
        } catch { return error }
    }
}

/// A file only its owner may read (0600) from the moment it exists: written to a temporary file made with those
/// permissions in the same folder, then renamed over the old one in one step.
enum PrivateFile {
    static func write(_ data: Data, to url: URL) throws {
        if ReadOnlyRun.blocksWrite("private file") { return }
        let fm = FileManager.default
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(UUID().uuidString).tmp")
        guard fm.createFile(atPath: tmp.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        // rename(2) replaces the old file whole and keeps the new one's permissions.
        guard rename(tmp.path, url.path) == 0 else {
            let code = errno
            try? fm.removeItem(at: tmp)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
