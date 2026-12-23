import FalciotOpenAPI
import AppKit
import FalciotBusinessCentral
import FalciotDates
import SwiftUI

/// The filter the grid runs: the rows applied (a copy, so editing the bar changes nothing until applied again), how
/// they combine, and the WHERE built from them.
struct AppliedFilter: Equatable {
    var rules: [FilterRule]
    var combine: FilterCombine
    var sql: String
}

@Observable @MainActor
final class TableTabModel: PendingSource {
    enum Mode: String, CaseIterable { case data = "Data", structure = "Structure", definition = "Definition", info = "Info" }

    let session: DBSession
    let driver: SQLDriver
    let table: TableRef
    var mode: Mode = .data
    var columns: [ColumnDef] = []
    var indexes: [IndexDef] = []
    var ddl = ""
    /// Structure tab: triggers, auto-increment / sequences, and what could not be read.
    var triggers: [TriggerInfo] = []
    var autoIncrement: AutoIncrementState?
    var structureError: String?
    /// The labels of each enum column (PostgreSQL enum types, MySQL/MariaDB ENUM): cell editor, row detail, filter.
    var enumLabels: [String: [String]] = [:]
    /// PostgreSQL: functions that return `trigger`, offered by the trigger editor.
    var triggerFunctions: [String] = []
    /// PostgreSQL server_version_num (CREATE OR REPLACE TRIGGER from 14).
    var cachedPGVersion = 0
    /// Stages structure changes and opens Review Changes.
    @ObservationIgnored weak var workspace: DatabaseSpace?
    /// Whose column widths (and Row panel field heights) these are, in `ColumnWidths`.
    var widthKey: String { ColumnWidths.key(connection: session.config.id, database, table.schema, table.name) }
    /// "Manage values…" of a PostgreSQL enum cell: opens Enum Types on that type (set by the workspace).
    @ObservationIgnored var manageEnum: ((String) -> Void)?
    /// MySQL / MariaDB "Manage values…": the column whose Edit ENUM Values… sheet the Structure view opens.
    var structureEnumColumn: String?
    var grid = GridData()
    var total: Int?
    var offset = 0
    var limit = 300
    /// The rows-per-page menu's presets (mechanics.json `table_page_rows_choices`).
    static let pageSizes = [100, 300, 500, 1000, 5000]
    /// A GraphQL table's presets: what one request may ask for (at most `GraphQLAPI.maxPageSize`).
    static let graphPageSizes = [25, 50, 100, 250]
    /// The page menu's presets: an API table's are the rows one page of the API can be, its connection's own size
    /// among them.
    var pagePresets: [Int] {
        guard let api else { return Self.pageSizes }
        let base = api.graph != nil ? Self.graphPageSizes : Self.pageSizes
        return Array(Set(base + [api.tablePageSize]).filter { $0 <= api.tablePageMax }).sorted()
    }
    var order: (column: String, asc: Bool)?
    var error: String?
    var loading = false
    @ObservationIgnored private var loadToken = 0
    /// When the page on its way was asked for (nil when none is): the grid shows the running panel over it, with what
    /// is read, the seconds and Cancel (as the MongoDB tabs do).
    var pageStarted: Date?
    /// What the running panel says is being read.
    var pagePhase = ""
    /// The page is on screen and the rows are being counted (the bar says "counting…").
    var counting = false
    /// A note that is not an error (Cancel stopped waiting).
    var notice: String?
    var selection = IndexSet()
    var elapsed: TimeInterval = 0
    var showDetail = true
    /// The row detail's search: kept while the tab is open, across rows.
    var detailSearch = ""
    /// Bumped to put the focus in the row detail's search field (⌥⌘F).
    var detailSearchFocus = 0

    // Filters: the rows of the bar, how ticked rows combine, what runs and whether the bar is shown. Kept per table
    // between launches (`TableFilterMemory`) at every change, once the remembered ones are back (see `restoreFilters`).
    var filters: [FilterRule] = [] { didSet { filtersChanged() } }
    var combine = FilterCombine.and { didSet { filtersChanged() } }
    var applied: AppliedFilter? { didSet { filtersChanged() } }
    /// Why a row could not be applied, by row id (shown under the row).
    var filterErrors: [UUID: String] = [:]
    var showFilters = false { didSet { filtersChanged() } }
    /// The remembered filter has been read back (or there was none): from then on changes are kept.
    @ObservationIgnored private var filterMemoryOn = false
    /// The remembered sort has been read back (or there was none).
    @ObservationIgnored private var sortRead = false
    /// A followed link set the filter and the person has not changed it since: what is remembered stays as it was
    /// before the link (its rows are the link's, for this visit), until the person's next change of the filter.
    @ObservationIgnored private(set) var linkHolds = false
    /// While above zero, filter changes are the app's own (restoring, a link): not kept.
    @ObservationIgnored private var quietFilters = 0
    /// The row whose value field has (or last had) the focus: ⌘B and ⇧⌘⌫ act on it.
    var focusedFilter: UUID?
    /// Asks the bar to focus a row's value field (a new value each time).
    var focusRequest: (id: UUID, token: Int)?
    /// The row whose Column list (`ColumnChoiceList`, a popover) is open; nil when none is.
    var columnListRow: UUID?
    /// The columns the grid reads and shows, and their order (the bottom bar's Columns popover), kept per table
    /// (`GridColumnChoices`, read at the first load, once the workspace has said which database the table is in).
    private(set) var gridChoice = GridColumnChoice()
    /// The Columns popover is open.
    var showColumnChooser = false
    @ObservationIgnored private var gridChoiceRead = false
    /// The order the grid's column titles were dragged to (every column of the table by name, `GridColumns.kept`; nil:
    /// the table's own order). Kept per table with the filter (`TableFilterState.columnOrder`), read back with the sort.
    private(set) var columnOrder: [String]?
    /// The remembered column order has been read back (or there was none).
    @ObservationIgnored private var columnOrderRead = false
    /// The SELECT of the page on screen, as sent.
    var lastSQL = ""

    /// Export… and Import… sheets.
    var exportSheet: TableExportModel?
    var importSheet: TableImportModel?

    /// Rows as loaded from the server (to build WHERE clauses for updates). No view reads them.
    @ObservationIgnored private var originals: [[Cell]] = []
    /// Observed: `hasChanges` (shown in the header) reads it.
    private var edits: [Int: [Int: Cell]] = [:]
    /// One id per row of `grid.rows` (loaded and added), so a change keeps its identity while rows come and go.
    @ObservationIgnored private var rowIDs: [UUID] = []
    /// When each change ("u:", "d:", "i:" + row id) was first made (`PendingSeq`); gone when the change is.
    @ObservationIgnored private var seqs: [String: Int] = [:]
    /// "Affected N rows" warnings from the last save, shown once the tab has reloaded.
    @ObservationIgnored private var saveWarning: String?
    /// Prefix of this tab's change ids.
    let uid = UUID()
    /// Asks before something that would drop unsaved changes (set by the workspace; without it, it goes ahead).
    @ObservationIgnored var ask: ((Confirmation) -> Void)?
    /// Saves the pending changes (the workspace's, in the order shown in Review Changes). Without it, this tab's own.
    @ObservationIgnored var saveAll: (() -> Void)?
    /// Opens Review Changes for the connection.
    @ObservationIgnored var review: (() -> Void)?

    // Foreign keys: read once after the first page (and again on Reload), never before the rows are on screen.
    /// The database the tab's table belongs to (set by the workspace): links carry it.
    @ObservationIgnored var database = ""
    var foreignKeys = TableForeignKeys()
    @ObservationIgnored private var foreignKeysRead = false
    /// Filter rows a followed link added, with the value it gave them (see `ForeignKeyCatalog.merge`).
    @ObservationIgnored private var linkMarks: [UUID: String] = [:]
    /// A link to apply once the columns are read (a tab opened by following a foreign key).
    @ObservationIgnored private var pendingLink: [LinkFilter.Condition]?
    /// Opens the table a link leads to, filtered (set by the workspace).
    @ObservationIgnored var follow: ((LinkFilter) -> Void)?
    /// ⌘J / ⇧⌘J reach the grid through it (it knows the focused cell).
    @ObservationIgnored let gridActions = GridActions()
    /// The Pivot and Chart views of the rows shown.
    let summary = SummaryModel()
    /// The Row panel's width as last dragged: the panel is made again on every tab or mode switch, and starts at it.
    @ObservationIgnored var rowPanelWidth: CGFloat = 280
    /// Where the Row panel's fields were scrolled to, and for which row and search: put back when the panel is made
    /// again showing the same row with the same search (another row or search starts at the top, as before).
    @ObservationIgnored var rowPanelScroll: RowPanelScroll?
    /// The Row panel's "Referenced by" counts, by `referenceKey`.
    var referenceCounts: [String: ReferenceCount] = [:]

    init(session: DBSession, driver: SQLDriver, table: TableRef, link: [LinkFilter.Condition]? = nil) {
        self.session = session
        self.driver = driver
        self.table = table
        pendingLink = link
        info = Self.infoModel(session: session, driver: driver, table: table)
        reload()
    }

    // MARK: Business Central (an API connection)

    /// A table of a Business Central connection: the same tab, read and written through the driver instead of SQL
    /// (`reloadAPI`, `apiChanges`). Its filter is an OData `$filter` (`FilterOData`), its pages the server's
    /// (`@odata.nextLink`), its foreign keys the `$metadata`'s.
    @ObservationIgnored private(set) var api: BusinessCentralDriver?
    /// The company the rows are read in (the sidebar's schema).
    @ObservationIgnored var apiCompany: String?
    /// Where the rows are, as the writes need it (read with the first page).
    @ObservationIgnored private var apiPlace: BusinessCentralDriver.Place?
    /// A GraphQL table: what its mutations let the grid do (nothing while mutations are off for the connection).
    private(set) var graphWrites = GraphQLAPI.Writes()
    /// Each loaded row's `@odata.etag`, parallel to `originals`: what a change is checked against.
    @ObservationIgnored private var etags: [String?] = []
    /// The next links found so far (page number → its address), for the query of `pageFirst`: the server pages, so a
    /// page is reached by following them, never with `$skip`.
    @ObservationIgnored private var pageLinks: [Int: URL] = [:]
    @ObservationIgnored private var pageFirst: URL?
    /// The page size the links in `pageLinks` were given for (`Prefer` is not in the address).
    @ObservationIgnored private var pageLimit = 0
    /// How many rows each page read had (page number → rows): the server may give fewer than asked for.
    @ObservationIgnored private var pageRows: [Int: Int] = [:]
    /// The page shown (from 0).
    private(set) var apiPage = 0
    /// The size of the bodies the last load read.
    var bytes: Int?
    /// The enum columns' members as the `$metadata` names them (the grid shows them decoded): filters send these.
    @ObservationIgnored private var apiEnums: [String: [String]] = [:]

    init(session: DBSession, api: BusinessCentralDriver, company: String?, table: TableRef, link: [LinkFilter.Condition]? = nil,
         database: String) {
        self.session = session
        self.database = database
        self.driver = APINoSQLDriver.shared
        self.table = table
        self.api = api
        limit = api.tablePageSize
        apiCompany = company
        pendingLink = link
        info = Self.infoModel(session: session, driver: APINoSQLDriver.shared, table: table)
        reload()
    }

    /// The company changed in the sidebar: the first page of the rows there.
    func switchCompany(_ company: String?) {
        guard api != nil, company != apiCompany else { return }
        guarded { [weak self] in
            guard let self else { return }
            apiCompany = company
            pageFirst = nil
            reload(keepPage: false)
        }
    }

    /// The filter rows as the WHERE of a SQL table, or the `$filter` of a Business Central one.
    func buildFilter(_ rules: [FilterRule], combine: FilterCombine, columns: [FilterColumn], dialect: SQLDialect) throws -> String? {
        if api?.graph != nil { return try FilterGraphQL.build(rules, combine: combine, columns: columns) }
        if api != nil { return try FilterOData.build(rules, combine: combine, columns: columns, enums: apiEnums) }
        return try FilterSQL.build(rules, combine: combine, columns: columns, dialect: dialect)
    }

    /// The page of a Business Central table: the rows shown go at once (what is on screen is not what is being read),
    /// then the columns (once), the foreign keys (once), and the page `offset / limit` reached by following the next
    /// links from the nearest page already known. `$count` gives the total with the page.
    var openAPIFields: [OpenAPIEndpoint.Field] = []
    var openAPIValues: [String: String] = [:]
    var openAPIPath = ""
    var isOpenAPI: Bool { session.config.kind == .openapi }

    /// Keep parameter values local to this tab. Changing a value starts a new page chain.
    private func reloadOpenAPI(_ driver: BusinessCentralDriver, keepPage: Bool) {
        loadToken &+= 1
        let token = loadToken, name = table.name, size = limit, values = openAPIValues
        loading = true
        error = nil
        let start = Date()
        Task {
            defer { if token == loadToken { loading = false } }
            do {
                let service = try await session.perform {
                    guard let service = driver.openAPI else { throw DBError("OpenAPI") }
                    return service
                }
                guard token == loadToken else { return }
                let op = try service.endpoint(name)
                openAPIFields = op.parameters.filter { $0.location == "path" || $0.location == "query" }
                openAPIPath = op.key
                columns = try service.columns(name)
                let first = try service.url(name, values: values, size: size)
                if !keepPage || first != pageFirst || size != pageLimit {
                    pageLinks = [:]
                    pageRows = [:]
                    apiPage = 0
                    pageFirst = first
                    pageLimit = size
                }
                let index = apiPage
                let url = pageLinks[index] ?? first
                var visited = Set(pageLinks.filter { $0.key < index }.values)
                if index > 0 { visited.insert(first) }
                let seen = visited
                let page = try await session.perform(origin: .user) {
                    try service.fetch(name, url: url, first: first, seen: seen)
                }
                guard token == loadToken else { return }
                pageLinks = pageLinks.filter { $0.key <= index }
                pageLinks[index + 1] = page.next
                pageRows[index] = page.rows.count
                offset = (0..<index).reduce(0) { $0 + (pageRows[$1] ?? 0) }
                total = page.count ?? (page.next == nil ? offset + page.rows.count : nil)
                bytes = page.bytes
                elapsed = Date().timeIntervalSince(start)
                lastSQL = op.key
                show(ResultSet(columns: page.columns, rows: page.rows))
            } catch {
                guard token == loadToken else { return }
                self.error = error.localizedDescription
                total = nil
                pageLinks = [:]
                pageRows = [:]
                apiPage = 0
                offset = 0
                show(ResultSet(columns: [], rows: []))
            }
        }
    }

    private func reloadAPI(keepPage: Bool) {
        guard let d = api else { return }
        if isOpenAPI { reloadOpenAPI(d, keepPage: keepPage); return }
        if !keepPage { offset = 0; apiPage = 0 }
        let lim = limit
        let needColumns = columns.isEmpty
        let needKeys = !foreignKeysRead
        foreignKeysRead = true
        loading = true
        loadToken &+= 1
        let token = loadToken
        pageStarted = Date()
        pagePhase = needColumns ? L("Reading the columns…") : L("Reading the rows…")
        counting = false
        notice = nil
        if !hasChanges { show(ResultSet(columns: grid.columns, rows: [])); total = nil; bytes = nil }
        let db = database, name = table.name, companyName = apiCompany
        Task {
            defer { if token == loadToken { loading = false; pageStarted = nil } }
            do {
                if needColumns {
                    let cols = try await session.perform { try d.columns(db, name) }
                    guard token == loadToken else { return }
                    columns = cols
                    if let g = d.graph { graphWrites = (try? await session.perform { try g.writes(name) }) ?? GraphQLAPI.Writes() }
                    apiEnums = (try? await session.perform { try d.enumMembers(db, name) }) ?? [:]
                    enumLabels = apiEnums.mapValues { $0.map(BusinessCentralDriver.decodeName) }
                    pagePhase = L("Reading the rows…")
                }
                if !filterMemoryOn { restoreFilters() }
                if let link = pendingLink { pendingLink = nil; installLink(link) }
                if !gridChoiceRead { gridChoiceRead = true; gridChoice = GridColumnChoices.choice(widthKey) }
                if !sortRead { restoreSort() }
                if !columnOrderRead { restoreColumnOrder() }
                if needKeys {
                    let keys = (try? await session.perform { try d.foreignKeys(db, name) }) ?? TableForeignKeys()
                    guard token == loadToken else { return }
                    foreignKeys = keys
                    referenceCounts = [:]
                }
                let hidden = hiddenColumns
                let select = hidden.isEmpty ? [] : columns.map(\.name).filter { !hidden.contains($0) || primaryKey.contains($0) }
                var orderBy: [OData.Order] = []
                if let o = order { orderBy.append(OData.Order(o.column, descending: !o.asc)) }
                let query = OData.Query(select: select, filter: applied?.sql, orderBy: orderBy, count: !d.readOnlyAPI)
                let start = Date()
                let (place, first) = try await session.perform {
                    let c = try d.company(named: companyName)
                    return (try d.place(db, company: c, table: name), try d.url(db, company: c, table: name, query: query))
                }
                guard token == loadToken else { return }
                apiPlace = place
                if first != pageFirst || lim != pageLimit { pageLinks = [:]; pageRows = [:]; pageFirst = first; pageLimit = lim; if keepPage { apiPage = 0 } }
                let want = apiPage
                var index = pageLinks.keys.filter { $0 <= want }.max() ?? 0
                let url = index == 0 ? first : (pageLinks[index] ?? first)
                if pageLinks[index] == nil { index = 0 }
                var size = 0
                let start0 = url
                var page = try await session.perform(origin: .user) { try d.fetch(start0, first: first, database: db, table: name, size: lim) }
                size += page.bytes
                while index < want, let n = page.next, index < BusinessCentralDriver.maxPages {
                    guard token == loadToken else { return }
                    pageRows[index] = page.rows.count
                    index += 1
                    pageLinks[index] = n
                    pagePhase = String(format: L("Reading page %d…"), index + 1)
                    page = try await session.perform(origin: .user) { try d.fetch(n, first: first, database: db, table: name, size: lim) }
                    size += page.bytes
                }
                guard token == loadToken else { return }
                if let n = page.next { pageLinks[index + 1] = n }
                pageRows[index] = page.rows.count
                apiPage = index
                offset = (0..<index).reduce(0) { $0 + (pageRows[$1] ?? lim) }
                elapsed = Date().timeIntervalSince(start)
                pageStarted = nil
                bytes = size
                lastSQL = page.statement ?? "GET " + BusinessCentralDriver.shown(page.url, root: d.root)
                show(ResultSet(columns: page.columns, rows: page.rows))
                etags = page.etags
                if let c = page.count { total = c } else if page.next == nil { total = offset + page.rows.count }
                error = saveWarning
                saveWarning = nil
            } catch {
                guard token == loadToken else { return }
                self.error = error.localizedDescription
                if needKeys { foreignKeysRead = false }
            }
        }
    }

    /// A Business Central column that takes no value: the key, a read-only property, or a key of an expanded row.
    private func apiReadOnly(_ col: Int) -> Bool {
        guard col < grid.columns.count else { return true }
        let name = grid.columns[col].name
        guard let def = columns.first(where: { $0.name == name }) else { return true }
        return def.isPrimaryKey || !def.extra.isEmpty
    }

    /// The pending changes of a Business Central table: `DELETE`, `PATCH` (the changed cells) and `POST` (the cells
    /// set), each checked against the row's etag; saved together in one `$batch` (`WorkspaceModel.applyPending`).
    private var apiChanges: [PendingChange] {
        guard let place = apiPlace else { return [] }
        var out: [PendingChange] = []
        func add(_ k: String, _ w: BusinessCentralDriver.Write, fields: [PendingField] = [], history: ChangeRow, op: ChangeOp) {
            var p = PendingChange(id: uid.uuidString + "/" + k, seq: seqs[k] ?? Int.max, statement: w.display, label: label,
                                  revert: { [weak self] in self?.revert(k) },
                                  saved: { [weak self] n in self?.markSaved(k, affected: n) })
            p.odata = w
            p.icon = "cloud"
            p.fields = fields
            // The change history keeps it under the company (the schema of a Business Central table).
            p.history = ChangeDraft(op: op, schema: apiCompany, table: table.name, rows: [history])
            out.append(p)
        }
        func keyCells(_ r: Int) -> [ChangeValue] {
            place.key.map { k in ChangeValue(name: k.name, value: keyValues(r)[k.name] ?? nil) }
        }
        func rowCells(_ r: Int, _ cols: [Int]) -> [ChangeValue] {
            cols.map { ChangeValue(name: grid.columns[$0].name, value: r < originals.count && $0 < originals[r].count ? originals[r][$0] : nil) }
        }
        func keyValues(_ r: Int) -> [String: String?] {
            var v: [String: String?] = [:]
            for (i, c) in grid.columns.enumerated() where place.key.contains(where: { $0.name == c.name }) {
                v[c.name] = r < originals.count && i < originals[r].count ? originals[r][i] : nil
            }
            return v
        }
        // A GraphQL table's: its `<type>Delete`, `Update` and `Create` mutations, by the row's id.
        let graph = api?.graph
        func graphID(_ r: Int) -> String? { keyValues(r)["id"] ?? nil }
        for r in grid.deleted.sorted() where !grid.inserted.contains(r) && r < rowIDs.count {
            let w: BusinessCentralDriver.Write
            if let graph {
                guard let g = graph.write(.delete, table: table.name, id: graphID(r), values: []) else { continue }
                w = g
            } else {
                guard let path = place.rowPath(keyValues(r)) else { continue }
                w = .init(method: .delete, path: path, etag: r < etags.count ? etags[r] : nil, body: nil)
            }
            add(key("d", r), w,
                history: ChangeRow(key: keyCells(r), before: rowCells(r, Array(grid.columns.indices)), after: []), op: .delete)
        }
        for (r, cols) in edits.sorted(by: { $0.key < $1.key }) where !grid.deleted.contains(r) && r < rowIDs.count {
            let sorted = cols.sorted { $0.key < $1.key }
            let w: BusinessCentralDriver.Write
            if let graph {
                guard let g = graph.write(.update, table: table.name, id: graphID(r), values: sorted.map { (grid.columns[$0.key].name, $0.value) })
                else { continue }
                w = g
            } else {
                guard let path = place.rowPath(keyValues(r)) else { continue }
                let body = BusinessCentralDriver.body(sorted.map { (grid.columns[$0.key].name, $0.value) }, types: place.types, enums: place.enums)
                w = .init(method: .patch, path: path, etag: r < etags.count ? etags[r] : nil, body: body)
            }
            let fields = sorted.map { c, v in
                PendingField(name: grid.columns[c].name, before: (r < originals.count ? originals[r][c] : nil) ?? "null", after: v ?? "null")
            }
            add(key("u", r), w, fields: fields,
                history: ChangeRow(key: keyCells(r), before: rowCells(r, sorted.map(\.key)),
                                   after: sorted.map { ChangeValue(name: grid.columns[$0.key].name, value: $0.value) }), op: .update)
        }
        for r in grid.inserted.sorted() where r < grid.rows.count && r < rowIDs.count {
            let idx = (grid.edited[r] ?? []).sorted().filter { !isDefault(row: r, col: $0) }
            let w: BusinessCentralDriver.Write
            if let graph {
                guard let g = graph.write(.create, table: table.name, id: nil, values: idx.map { (grid.columns[$0].name, grid.rows[r][$0]) })
                else { continue }
                w = g
            } else {
                let body = BusinessCentralDriver.body(idx.map { (grid.columns[$0].name, grid.rows[r][$0]) }, types: place.types, enums: place.enums)
                w = .init(method: .post, path: place.setPath, etag: nil, body: body)
            }
            // The key is the server's: `WorkspaceModel.createdKeys` fills it from the answer once saved.
            add(key("i", r), w,
                history: ChangeRow(key: place.key.map { ChangeValue(name: $0.name, value: nil) }, before: [],
                                   after: idx.map { ChangeValue(name: grid.columns[$0].name, value: grid.rows[r][$0]) }), op: .insert)
        }
        return out.sorted { $0.seq < $1.seq }
    }

    // MARK: query results (a query tab's Row panel)

    /// A query tab's result shown through this model, for its Row panel: the rows as they came, nothing read again.
    /// `table` nil: read-only, `queryNote` says why. Otherwise the result's rows are that table's: `sources` names the
    /// table column of each result column (nil: not editable), and edits become UPDATEs by primary key, staged and
    /// saved like a table tab's (see `QueryResultSource`).
    init(session: DBSession, driver: SQLDriver, result rs: ResultSet, table: TableRef?, columns: [ColumnDef] = [],
         sources: [String?]? = nil, note: String? = nil) {
        self.session = session
        self.driver = driver
        self.table = table ?? TableRef(name: "")
        queryResult = true
        queryEditable = table != nil
        queryNote = note
        sourceColumns = table != nil ? (sources ?? rs.columns.map { _ in nil }) : rs.columns.map { _ in nil }
        self.columns = table != nil ? columns : []
        showDetail = false
        info = Self.infoModel(session: session, driver: driver, table: self.table)
        show(rs)
        if table != nil { loadEnumLabels() }
    }

    /// The model shows a query tab's result (see the init above): no paging, filters, sort or reload of its own.
    @ObservationIgnored private(set) var queryResult = false
    /// A query result whose rows can be edited (some columns may still not be: `sourceColumns`).
    @ObservationIgnored private(set) var queryEditable = false
    /// What the Row panel says about a query result: why it is read-only, or which columns are not editable.
    @ObservationIgnored private(set) var queryNote: String?
    /// A query result: the table column each grid column is (nil: not editable). Nil: a table tab, whose grid
    /// columns are the table's own.
    @ObservationIgnored private(set) var sourceColumns: [String?]?

    /// The table column grid column `col` is (a table tab: the grid column itself).
    func tableColumn(_ col: Int) -> String? {
        guard col < grid.columns.count else { return nil }
        guard let s = sourceColumns else { return grid.columns[col].name }
        return col < s.count ? s[col] : nil
    }

    /// The table column of result column `i` named `name`: itself without `sources` (a table tab), else what
    /// `sources` says.
    nonisolated static func source(_ i: Int, of name: String, in sources: [String?]?) -> String? {
        guard let sources else { return name }
        return i < sources.count ? sources[i] : nil
    }

    /// The grid's columns as table columns (see `tableColumn`).
    private var tableColumnNames: [String?] { grid.columns.indices.map { tableColumn($0) } }

    /// Whether grid column `col`'s values can be changed: not in a view, nor in a query result's column that is not a
    /// plain column of its table.
    func canEdit(_ col: Int) -> Bool {
        if isView { return false }
        if api != nil { return !apiReadOnly(col) }
        if queryResult { return queryEditable && tableColumn(col) != nil }
        return true
    }

    /// Rows can be added (a table tab's, not a view's nor a query result's).
    var canAddRows: Bool { !isView && !queryResult && (api?.graph == nil || graphWrites.create) }
    /// Rows can be deleted: a table tab's, and an editable query result's (DELETE … WHERE primary key).
    var canDeleteRows: Bool { (!isView && !queryResult && (api?.graph == nil || graphWrites.delete)) || (queryResult && queryEditable) }

    /// A query result: the order its columns were dragged to in the grid (the Row panel's Table order follows it).
    func showColumnOrder(_ names: [String]?) {
        guard queryResult else { return }
        columnOrder = names
    }

    /// The Info mode: row count, sizes and what the catalog says (read when first shown).
    @ObservationIgnored private(set) var info: TableInfoModel!

    private static func infoModel(session: DBSession, driver: SQLDriver, table: TableRef) -> TableInfoModel {
        let kind = session.config.kind
        let read: @MainActor () async throws -> TableInfo = {
            try await session.perform { try TableInfoReader.read(driver, kind: kind, table: table) }
        }
        let count: @MainActor () async throws -> Int64 = {
            try await session.perform(origin: .user) { try TableInfoReader.exactCount(driver, table: table) }
        }
        // BigQuery: the metadata's row count is exact, and a COUNT would be a billed query job.
        return TableInfoModel(read: read, count: kind == .bigquery ? nil : count)
    }

    var dialect: SQLDialect { driver.dialect }
    var hasChanges: Bool { !edits.isEmpty || !grid.inserted.isEmpty || !grid.deleted.isEmpty }
    var primaryKey: [String] { columns.filter(\.isPrimaryKey).map(\.name) }
    var isView: Bool { table.kind == .view || (session.config.kind.readOnlySource && !graphWrites.any) }
    /// The modes of the bottom bar: a view has a Definition too.
    var modes: [Mode] { api != nil || session.config.kind.readOnlySource ? [.data] : (isView ? Mode.allCases : [.data, .structure, .info]) }
    /// Unsaved changes of any kind: rows, or the view's definition.
    var hasAnyChanges: Bool { hasChanges || viewChanged }

    // MARK: view definition (see `ViewDefinition`)

    /// The definition read from the server; nil until the Definition mode is first shown.
    var viewDefinition: ViewDefinition?
    /// What the Definition editor holds. While it differs from the server's query it is a pending change.
    var viewDraft = "" {
        didSet { if viewChanged { if viewSeq == nil { viewSeq = PendingSeq.next() } } else { viewSeq = nil } }
    }
    var viewLoading = false
    /// The definition could not be read.
    var viewLoadError: String?
    /// The last save of the definition failed (a save run by this tab itself; the window's failures are its
    /// `applyFailure`, shown in place too).
    var viewSaveError: String?
    /// Format could not format the query without changing it.
    var viewNote: String?
    @ObservationIgnored let viewEditor = EditorHandle()
    @ObservationIgnored private var viewSeq: Int?
    var viewChanged: Bool { viewDefinition.map { $0.editable && $0.changed(viewDraft) } ?? false }
    /// The id of the definition's pending change.
    var viewChangeID: String { uid.uuidString + "/viewdef" }

    /// Reads the definition (`force`: again, also when read before); an unsaved draft is kept.
    func loadViewDefinition(force: Bool = false) {
        guard isView, force || (viewDefinition == nil && !viewLoading) else { return }
        let d = driver, kind = session.config.kind, t = table
        viewLoading = true
        Task {
            defer { viewLoading = false }
            do {
                let def = try await session.perform(origin: .user) { try ViewDefinitionSQL.load(d, kind: kind, view: t) }
                let keep = viewChanged
                viewDefinition = def
                if !keep { viewDraft = def.body }
                viewLoadError = nil
            } catch { viewLoadError = error.localizedDescription }
        }
    }

    /// Takes the draft back to the server's query.
    func revertView() {
        viewDraft = viewDefinition?.body ?? ""
        viewSaveError = nil
        if let w = workspace?.workspace, w.applyFailure?.changeID == viewChangeID { w.applyFailure = nil }
    }

    /// The definition was saved: it is what the server has now (read again, with the columns, the structure, the
    /// rows and the sidebar, in `pendingSaveFinished`).
    private func viewSaved() {
        viewDefinition?.body = ViewDefinition.clean(viewDraft)
        viewSeq = nil
        viewSaveError = nil
        viewNeedsReload = true
    }
    @ObservationIgnored private var viewNeedsReload = false

    /// The pending change of the definition, when the draft differs from the server's query.
    var viewChanges: [PendingChange] {
        guard let def = viewDefinition, viewChanged else { return [] }
        let label = def.method == .dropAndCreate ? String(format: L("%@ · view dropped and created again in one transaction"), self.label)
                                                 : String(format: L("%@ · view definition"), self.label)
        return [PendingChange(id: viewChangeID, seq: viewSeq ?? Int.max, statement: def.statement(viewDraft), label: label,
                              revert: { [weak self] in self?.revertView() },
                              saved: { [weak self] _ in self?.viewSaved() }, icon: SidebarObjectKind.viewSymbol)]
    }

    /// Format (⌘I) / on one line (⇧⌘I) in the Definition editor.
    func formatView(compact: Bool, indent: String) {
        if let n = EditorFormat.apply(viewEditor, dialect: dialect, compact: compact, indent: indent) { viewNote = n }
    }

    // MARK: loading

    /// The columns filters and exports work with: the table's, or the grid's while those are not read yet.
    var filterColumns: [FilterColumn] {
        if !columns.isEmpty { return columns.map { FilterColumn(name: $0.name, type: $0.type) } }
        return grid.columns.map { FilterColumn(name: $0.name, type: $0.typeName) }
    }

    /// The columns always read, whatever the choice (`GridColumns.locked`: what edits and deletes find a row by).
    var lockedColumns: Set<String> { GridColumns.locked(columns: columns.map(\.name), primaryKey: primaryKey, isView: isView) }
    /// The table's columns the grid leaves out now.
    var hiddenColumns: Set<String> { GridColumns.hidden(columns: columns.map(\.name), choice: gridChoice, locked: lockedColumns) }

    /// A new choice of columns (the Columns popover's Apply): kept for the table, and the page read again with it
    /// (asking first about unsaved changes, as a new page size does). A sort on a column left out is dropped (it
    /// would have no header to show or undo it). A column order dragged in the grid stays when only the columns shown
    /// change (one shown again comes back where it was), and gives way when another order (Table, A–Z) is chosen.
    func setGridChoice(_ c: GridColumnChoice) {
        let next = GridColumns.pruned(c, columns: columns.map(\.name))
        guard !columns.isEmpty, next != gridChoice else { return }
        guarded { [weak self] in
            guard let self else { return }
            let defaultOrder = TablePrefs.value.gridColumnOrder
            let reordered = (next.order ?? defaultOrder) != (gridChoice.order ?? defaultOrder)
            gridChoice = next
            gridChoiceRead = true
            GridColumnChoices.set(widthKey, next)
            if let s = order, hiddenColumns.contains(s.column) { order = nil; sortChanged() }
            if reordered && columnOrder != nil { columnOrder = nil; columnOrderChanged() }
            reload()
        }
    }

    // MARK: column order dragged by hand

    /// Every column of the table in its own order: the Columns popover's (Table or A–Z), or the default in Settings.
    var ownColumnOrder: [String] {
        ColumnChoices.ordered(columns.map(\.name), gridChoice.order ?? TablePrefs.value.gridColumnOrder)
    }

    /// The grid's columns are not in the table's own order (Reset Column Order has something to do).
    var columnOrderDiffers: Bool {
        let names = grid.columns.map(\.name)
        return GridColumns.arranged(columnOrder, shown: names) != names
    }

    /// The person dragged a column title (`GridCallbacks.onColumnsMoved`): `shown` is the grid's columns as they stand.
    /// Kept for the table with the columns left out where they were; the table's own order keeps nothing.
    func columnsMoved(_ shown: [String]) {
        guard !columns.isEmpty else { return }
        let next = GridColumns.kept(moved: shown, previous: columnOrder, own: ownColumnOrder)
        guard next != columnOrder else { return }
        columnOrder = next
        columnOrderChanged()
    }

    /// Back to the table's own order (the column title's menu): the order dragged is forgotten.
    func resetColumnOrder() {
        guard columnOrder != nil else { return }
        columnOrder = nil
        columnOrderChanged()
    }

    /// The column order changed: kept with the table's entry, alone (as the sort: while a followed link holds the
    /// filter, what is remembered of the filter stays as it was).
    private func columnOrderChanged() {
        guard filterMemoryOn else { return }
        var st = TableFilterMemory.state(widthKey) ?? TableFilterState()
        st.columnOrder = columnOrder
        TableFilterMemory.set(widthKey, st)
    }

    /// The first load, once the columns and the column choice are read: the remembered order, so the grid's columns
    /// come in it with the first page. The names the table no longer has are dropped (and forgotten); a new column
    /// comes after the column before it in the table's own order (`GridColumns.arranged`). Not before the columns are
    /// known: a table whose columns could not be read keeps what is remembered.
    private func restoreColumnOrder() {
        guard !columns.isEmpty else { return }
        columnOrderRead = true
        guard columnOrder == nil, let kept = TableFilterMemory.state(widthKey)?.columnOrder else { return }
        let left = GridColumns.pruned(order: kept, own: ownColumnOrder)
        columnOrder = left
        if left != kept { columnOrderChanged() }
    }

    /// ORDER BY of the grid as it stands (sort, key, the default from Settings).
    var currentOrderBy: String? {
        Self.orderClause(dialect, sort: order, primaryKey: TablePrefs.value.defaultSort == .none && order == nil ? [] : primaryKey,
                         keyAscending: TablePrefs.value.defaultSort != .keyDescending)
    }

    func reload(keepPage: Bool = true) {
        if api != nil { reloadAPI(keepPage: keepPage); return }
        if !keepPage { offset = 0 }
        let t = table, d = driver, kind = session.config.kind
        let lim = limit
        let needColumns = columns.isEmpty
        let needKeys = !foreignKeysRead
        foreignKeysRead = true
        loading = true
        // Only the latest load ends `loading`: an earlier one still running (a reload right after the tab opened) would
        // otherwise say the grid is loaded while the latest page and count are still on their way.
        loadToken &+= 1
        let token = loadToken
        pageStarted = Date()
        pagePhase = needColumns ? L("Reading the columns…") : L("Reading the rows…")
        counting = false
        notice = nil
        Task {
            defer { if token == loadToken { loading = false; pageStarted = nil; counting = false } }
            do {
                if needColumns {
                    let cols = (try? await session.perform { try d.columns(of: t) }) ?? []
                    // Cancelled, or another load started: what comes back is not this tab's any more.
                    guard token == loadToken else { return }
                    columns = cols
                    loadEnumLabels()
                    pagePhase = L("Reading the rows…")
                }
                // The remembered filter, now that the columns' types are known (and the database is set).
                if !filterMemoryOn { restoreFilters() }
                // A tab opened by following a link: its filter, now that the columns' types are known.
                if let link = pendingLink {
                    pendingLink = nil
                    installLink(link)
                }
                // The table's column choice, now that the workspace has said which database the table is in.
                if !gridChoiceRead {
                    gridChoiceRead = true
                    gridChoice = GridColumnChoices.choice(widthKey)
                }
                // The remembered sort, now that the columns and the choice are known (a tab opened by a link too).
                if !sortRead { restoreSort() }
                // The remembered column order (dragged titles), at the same moment: the grid's columns come in it.
                if !columnOrderRead { restoreColumnOrder() }
                let whereSQL = applied?.sql, off = offset
                let list = GridColumns.selectList(columns: columns.map(\.name), choice: gridChoice, locked: lockedColumns,
                                                  defaultOrder: TablePrefs.value.gridColumnOrder)
                // After the columns: the primary key orders the rows when the person has not sorted.
                let sql = dialect.selectPage(t, columns: list, where: whereSQL, orderBy: currentOrderBy, limit: lim, offset: off)
                lastSQL = sql
                let start = Date()
                let rs = try await session.perform(origin: .user) { try d.query(sql) }
                guard token == loadToken else { return }
                elapsed = Date().timeIntervalSince(start)
                pageStarted = nil
                show(rs)
                error = saveWarning
                saveWarning = nil
                // The foreign keys after the first page is on screen (before the count, which can be slow); a failure
                // leaves none (the reason is in the query log).
                if needKeys && ForeignKeyCatalog.supported(kind) && !isView {
                    let keys = (try? await session.perform { try ForeignKeyCatalog.load(d, kind: kind, table: t) }) ?? TableForeignKeys()
                    guard token == loadToken else { return }
                    foreignKeys = keys
                    referenceCounts = [:]
                    markLinks()
                }
                if kind == .steampipe || kind == .pawrly {
                    total = nil
                    return
                }
                counting = true
                let countSQL = dialect.count(t, where: whereSQL)
                let cnt = try? await session.perform { try d.query(countSQL) }
                guard token == loadToken else { return }
                total = cnt?.rows.first?.first.flatMap { $0.flatMap { Int($0) } }
            } catch {
                guard token == loadToken else { return }
                self.error = error.localizedDescription
                if needKeys { foreignKeysRead = false }
            }
        }
    }

    /// Stops waiting for the page or the count: the panel goes, and what comes back later is dropped. The server may
    /// still be running the statement (the session runs one at a time, so the next request starts after it).
    func cancelLoad() {
        guard pageStarted != nil || counting else { return }
        let waitedForPage = pageStarted != nil
        loadToken &+= 1
        pageStarted = nil
        counting = false
        loading = false
        if needsKeysAgainAfterCancel { foreignKeysRead = false }
        if waitedForPage { notice = L("Stopped waiting. The server may still be working on that request; the next one starts after it.") }
    }

    /// The foreign keys are read after the first page: a load cancelled before that reads them next time.
    private var needsKeysAgainAfterCancel: Bool { foreignKeys == TableForeignKeys() }

    /// Puts `rs` in the grid as the rows loaded from the server (no pending change left).
    func show(_ rs: ResultSet) {
        forgetUndo()
        originals = rs.rows
        rowIDs = rs.rows.map { _ in UUID() }
        seqs = [:]
        edits = [:]
        var g = GridData(columns: rs.columns.enumerated().map { i, c in
            let source: String? = Self.source(i, of: c.name, in: sourceColumns)
            let def = source.flatMap { n in columns.first { $0.name == n } }
            return ColumnInfo(name: c.name, typeName: def?.type ?? c.typeName)
        }, rows: rs.rows)
        g.version = grid.version + 1
        g.rowSet = grid.rowSet + 1
        referenceCounts = [:]
        Self.markLinks(&g, foreignKeys, rowKey: apiRowKey)
        Self.markChoices(&g, columns: columns, enumLabels: enumLabels, kind: session.config.kind, sources: sourceColumns)
        // A query result: its columns that are not plain columns of its table are not typed into, nor offered values.
        if queryResult { Self.markReadOnly(&g, sources: queryEditable ? sourceColumns : nil) }
        g.numberColumns = api != nil
            ? Set(g.columns.indices.filter { BusinessCentralDriver.typeClass(g.columns[$0].typeName).isNumber })
            : GridData.numberColumns(g.columns, dialect: dialect)
        // The header shows the sort the page was read in (a remembered one too).
        if let o = order, let i = g.columns.firstIndex(where: { $0.name == o.column }) { g.sorted = GridSort(column: i, ascending: o.asc) }
        g.unsortable = Set(g.columns.indices.filter { unsortable(g.columns[$0].name, descending: false) != nil })
        grid = g
        selection = []
    }

    /// The grid's link marks: an arrow in the columns of the table's own foreign keys, the "referenced by" mark in the
    /// columns other keys point at.
    /// `rowKey`: Business Central, the row's key, which carries the mark of every relation pointing at the row (they
    /// often point at another column, such as the document number, while the key is what one looks at first).
    static func markLinks(_ g: inout GridData, _ fks: TableForeignKeys, rowKey: [String] = []) {
        let out = fks.outgoingColumns, inc = fks.incomingColumns.union(fks.incoming.isEmpty ? [] : rowKey)
        g.outLinks = Set(g.columns.indices.filter { out.contains(g.columns[$0].name) })
        g.inLinks = Set(g.columns.indices.filter { inc.contains(g.columns[$0].name) })
    }

    /// The grid is drawn again only when the marks change: a reload re-makes every cell of the rows in view (all the
    /// columns, see GridCell), which for a wide result is noticeable.
    private func markLinks() {
        let before = (grid.outLinks, grid.inLinks)
        Self.markLinks(&grid, foreignKeys, rowKey: apiRowKey)
        if before != (grid.outLinks, grid.inLinks) { grid.version += 1 }
    }

    /// ORDER BY of a page: the person's sort, then the primary key's columns not already in it, so rows with equal
    /// values keep one order from page to page; without a sort, the primary key (descending when Settings say so).
    /// Nil (no ORDER BY) when there is neither, e.g. a view or a table without a key: the server's order, as before.
    nonisolated static func orderClause(_ dialect: SQLDialect, sort: (column: String, asc: Bool)?, primaryKey: [String],
                                        keyAscending: Bool = true) -> String? {
        var parts: [String] = []
        if let s = sort { parts.append("\(dialect.quoteIdent(s.column)) \(s.asc ? "ASC" : "DESC")") }
        let keyDir = sort == nil && !keyAscending ? "DESC" : "ASC"
        for k in primaryKey where k != sort?.column { parts.append("\(dialect.quoteIdent(k)) \(keyDir)") }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    /// Whether what the Structure mode shows was read (or is being read) since it last went stale. Showing the mode
    /// again (a tab switch, Data and back, a new code font: the view is made again) reads nothing while it is fresh;
    /// `structureChanged` makes it stale.
    @ObservationIgnored private var structureFresh = false
    /// The latest read of the structure: an older one still running when the structure went stale stops writing.
    @ObservationIgnored private var structureToken = 0

    /// Reads the structure (columns, indexes, definition, triggers, auto-increment) unless it is fresh.
    func loadStructure() {
        guard !structureFresh else { return }
        structureFresh = true
        structureToken &+= 1
        let token = structureToken
        let t = table, d = driver, kind = session.config.kind
        Task {
            let cols = (try? await session.perform { try d.columns(of: t) }) ?? columns
            guard token == structureToken else { return }
            columns = cols
            let idx = (try? await session.perform { try d.indexes(of: t) }) ?? []
            guard token == structureToken else { return }
            indexes = idx
            let def = (try? await session.perform { try d.ddl(of: t) }) ?? ""
            guard token == structureToken else { return }
            ddl = def
            guard !isView || kind == .postgres || kind == .sqlite || kind == .sqlserver else { return }
            var problems: [String] = []
            let trg: [TriggerInfo]
            do { trg = try await session.perform { try StructureCatalog.triggers(d, kind: kind, table: t) } }
            catch { trg = []; problems.append(String(format: L("Triggers: %@"), error.localizedDescription)) }
            guard token == structureToken else { return }
            triggers = trg
            if kind == .postgres {
                let fns = (try? await session.perform { try StructureCatalog.pgTriggerFunctions(d) }) ?? []
                let version = (try? await session.perform { StructureCatalog.pgVersion(d) }) ?? 0
                guard token == structureToken else { return }
                triggerFunctions = fns
                cachedPGVersion = version
            }
            if !isView {
                let auto: AutoIncrementState?
                do { auto = try await session.perform { try StructureCatalog.autoIncrement(d, kind: kind, table: t, columns: cols) } }
                catch { auto = nil; problems.append(String(format: L("Auto-increment: %@"), error.localizedDescription)) }
                guard token == structureToken else { return }
                autoIncrement = auto
            }
            structureError = problems.isEmpty ? nil : problems.joined(separator: "\n")
            loadEnumLabels()
        }
    }

    /// The structure may have changed (a reload asked for, a save, a structure change saved or typed in a query tab):
    /// read again now when the Structure mode is on screen, otherwise the next time it is shown.
    func structureChanged() {
        structureFresh = false
        structureToken &+= 1
        if mode == .structure { loadStructure() }
    }

    /// Reads the enum columns' labels (after the columns).
    func loadEnumLabels() {
        let t = table, d = driver, kind = session.config.kind, cols = columns
        guard kind == .postgres || kind == .mysql || kind == .mariadb else { return }
        Task {
            enumLabels = (try? await session.perform { try StructureCatalog.enumLabels(d, kind: kind, table: t, columns: cols) }) ?? [:]
            let before = (grid.boolColumns, grid.choiceColumns)
            Self.markChoices(&grid, columns: columns, enumLabels: enumLabels, kind: kind, sources: sourceColumns)
            if queryResult { Self.markReadOnly(&grid, sources: queryEditable ? sourceColumns : nil) }
            if before != (grid.boolColumns, grid.choiceColumns) { grid.version += 1 }
        }
    }

    /// A query result's columns that are not editable (`sources` nil: all of them).
    static func markReadOnly(_ g: inout GridData, sources: [String?]?) {
        g.readOnlyColumns = Set(g.columns.indices.filter { i in sources.map { i >= $0.count || $0[i] == nil } ?? true })
        g.choiceColumns.subtract(g.readOnlyColumns)
    }

    /// The boolean columns (TRUE / FALSE) and the columns with a value list (enums and booleans) of a grid.
    /// `sources`: a query result's table columns (see `sourceColumns`); nil: the grid's columns are the table's.
    static func markChoices(_ g: inout GridData, columns: [ColumnDef], enumLabels: [String: [String]], kind: DBKind,
                            sources: [String?]? = nil) {
        var bools = Set<Int>(), choices = Set<Int>()
        for (i, c) in g.columns.enumerated() {
            let name: String? = Self.source(i, of: c.name, in: sources)
            let type = name.flatMap { n in columns.first { $0.name == n }?.type } ?? c.typeName
            if BoolColumn.isBoolean(type: type, kind: kind) { bools.insert(i); choices.insert(i) }
            else if let n = name, let l = enumLabels[n], !l.isEmpty { choices.insert(i) }
        }
        g.boolColumns = bools
        g.choiceColumns = choices
    }

    /// The value list of a cell: an enum's labels or TRUE / FALSE, then NULL and DEFAULT when valid, and for an enum
    /// "Manage values…" (PostgreSQL: Enum Types; MySQL / MariaDB: the column's Edit ENUM Values…). Nil: none.
    func valueChoices(row: Int, col: Int) -> [ValueChoice]? {
        guard canEdit(col), row < grid.rows.count, !grid.deleted.contains(row), col < grid.columns.count else { return nil }
        let nullable = canSetNull(col), hasDefault = canSetDefault(row: row, col: col)
        if grid.boolColumns.contains(col) { return ValueChoices.forBoolean(kind: session.config.kind, nullable: nullable, hasDefault: hasDefault) }
        guard let l = labels(col) else { return nil }
        let kind = session.config.kind
        return ValueChoices.forEnum(l, nullable: nullable, hasDefault: hasDefault,
                                    manage: !queryResult && ((kind == .postgres && manageEnum != nil) || kind == .mysql || kind == .mariadb))
    }

    /// An entry of a cell's value list chosen.
    func choose(row: Int, col: Int, _ ch: ValueChoice) {
        switch ch.kind {
        case .value: edit(row: row, col: col, value: ch.value)
        case .null: edit(row: row, col: col, value: nil)
        case .defaultValue: setDefault(row: row, col: col)
        case .manage: manageValues(col)
        }
    }

    /// PostgreSQL: Enum Types with the column's type selected; MySQL / MariaDB: Structure, the column's Edit ENUM
    /// Values… sheet.
    func manageValues(_ col: Int) {
        guard let def = columnDef(col) else { return }
        switch session.config.kind {
        case .postgres:
            // The type as the catalog names it: without its schema and quotes ("shop"."mood" → mood).
            let name = def.type.split(separator: ".").last.map { String($0).trimmingCharacters(in: CharacterSet(charactersIn: "\"")) } ?? def.type
            manageEnum?(name)
        case .mysql, .mariadb:
            structureEnumColumn = def.name
            mode = .structure
        default: break
        }
    }

    /// The labels of the grid's column `col` when it is an enum.
    func labels(_ col: Int) -> [String]? {
        guard let name = tableColumn(col), let l = enumLabels[name], !l.isEmpty else { return nil }
        return l
    }

    /// Runs `action` (which reloads the rows) at once, or after asking when there are unsaved changes.
    func guarded(_ action: @escaping () -> Void) {
        guard hasChanges, let ask else { action(); return }
        let n = gridChanges.count
        ask(Confirmation(title: String(format: L("Discard %d unsaved changes in %@?"), n, table.name),
                         message: L("Reloading the rows drops the changes that are not saved yet."),
                         button: L("Discard Changes"), action: action))
    }

    /// A reload the person asked for (⌘R, ⌘↩): asks first when there are unsaved changes. `refreshKeys` (the
    /// workspace's Reload) reads the foreign keys again too.
    func userReload(keepPage: Bool = true, refreshKeys: Bool = false) {
        guarded { [weak self] in
            if refreshKeys { self?.foreignKeysRead = false }
            // What the person reloads for may be the structure too (Reload in the Structure mode, rows imported).
            self?.structureChanged()
            self?.reload(keepPage: keepPage)
        }
    }

    func sort(column index: Int, asc: Bool) {
        guard !isOpenAPI else { return }
        guard index < grid.columns.count else { return }
        let name = grid.columns[index].name
        // A GraphQL list sorts only by the values of its sortKey: the rows stay as they are, the header as it was.
        if let why = unsortable(name, descending: !asc) {
            notice = why
            grid.sortToken += 1
            return
        }
        guarded { [weak self] in
            self?.order = (name, asc)
            self?.sortChanged()
            self?.reload(keepPage: false)
        }
    }

    /// Sorts by a column of the grid by its name (the Sort popover of the bottom bar).
    func sortBy(_ name: String, asc: Bool) {
        guard let i = grid.columns.firstIndex(where: { $0.name == name }) else { return }
        sort(column: i, asc: asc)
    }

    /// The grid's columns the table can be sorted by, in the grid's order (the Sort popover lists them).
    var sortableColumns: [String] {
        grid.columns.map(\.name).filter { unsortable($0, descending: false) == nil }
    }

    /// Whether an ORDER BY on a column of this type works on the engine: PostgreSQL's json, xml and geometric types,
    /// SQL Server's text, ntext, image, xml and spatial types, BigQuery's ARRAY, STRUCT, JSON and GEOGRAPHY have no
    /// order. Nil dialect (an API): every type. Pure: tested.
    static func sortable(type: String, dialect: SQLDialect?) -> Bool {
        guard let d = dialect else { return true }
        let t = type.lowercased().trimmingCharacters(in: .whitespaces)
        let base = String(t.prefix { $0 != "(" && $0 != "<" && $0 != " " })
        switch d {
        case .postgres: return !["json", "xml", "point", "line", "lseg", "box", "path", "polygon", "circle"].contains(base)
        case .sqlserver: return !["text", "ntext", "image", "xml", "geography", "geometry"].contains(base)
        case .bigquery: return !["array", "struct", "record", "json", "geography"].contains(base)
        case .mysql, .sqlite: return true
        }
    }

    /// Why the table can't be sorted by `column` (that way), or nil when it can: a GraphQL list only by its sortKey's
    /// values, an SQL table by any column whose type has an order.
    func unsortable(_ column: String, descending: Bool) -> String? {
        if api == nil, let c = columns.first(where: { $0.name == column }), !Self.sortable(type: c.type, dialect: dialect) {
            return String(format: L("A %@ column can't be sorted."), c.type)
        }
        guard let g = api?.graph, !g.canSort(table.name, by: column, descending: descending) else { return nil }
        return g.canSort(table.name, by: column, descending: false)
            ? String(format: L("This GraphQL API can't sort %@ in descending order."), table.name)
            : String(format: L("This GraphQL API can't sort %@ by %@."), table.name, column)
    }

    /// Back to the default order (Settings): the remembered sort is forgotten.
    func clearSort() {
        guard order != nil else { return }
        guarded { [weak self] in
            self?.order = nil
            self?.sortChanged()
            self?.reload(keepPage: false)
        }
    }

    /// A column title's menu: Filter… (a row for the column), Filter by This Value (These Values) when rows are
    /// selected, then sort by it either way, or clear the sort; last, Reset Column Order (dimmed while the columns are
    /// in the table's own order).
    func headerMenu(column index: Int) -> [GridMenuItem] {
        guard index < grid.columns.count else { return [] }
        var items: [GridMenuItem] = []
        if filterColumns.contains(where: { $0.name == grid.columns[index].name }) {
            items.append(GridMenuItem(title: L("Filter…")) { [weak self] in self?.addColumnFilter(index) })
            if !selection.isEmpty { items += filterMenuItems(rows: selection, col: index) }
            items.append(.separator)
        }
        let name = grid.columns[index].name
        items += [
            GridMenuItem(title: L("Sort Ascending"), enabled: unsortable(name, descending: false) == nil) { [weak self] in
                self?.sort(column: index, asc: true)
            },
            GridMenuItem(title: L("Sort Descending"), enabled: unsortable(name, descending: true) == nil) { [weak self] in
                self?.sort(column: index, asc: false)
            },
        ]
        if order != nil { items.append(GridMenuItem(title: L("Clear Sort")) { [weak self] in self?.clearSort() }) }
        let moved = columnOrderDiffers
        items.append(.separator)
        items.append(GridMenuItem(title: L("Reset Column Order"), enabled: moved,
                                  toolTip: moved ? nil : L("The columns are in the table's own order. Drag a column title to move it.")) { [weak self] in
            self?.resetColumnOrder()
        })
        return items
    }

    /// Whether there is a page after this one (a Business Central table: the server gave its link).
    var hasNextPage: Bool {
        if api != nil { return pageLinks[apiPage + 1] != nil }
        return !(total.map { offset + limit >= $0 } ?? (grid.rows.count < limit))
    }
    var hasPreviousPage: Bool { api != nil ? apiPage > 0 : offset > 0 }

    func nextPage() {
        if api != nil {
            guard pageLinks[apiPage + 1] != nil else { return }
            guarded { [weak self] in guard let self else { return }; apiPage += 1; reload() }
            return
        }
        if let t = total, offset + limit >= t { return }
        guarded { [weak self] in guard let self else { return }; offset += limit; reload() }
    }
    func prevPage() {
        if api != nil { guarded { [weak self] in guard let self else { return }; apiPage = max(0, apiPage - 1); reload() }; return }
        guarded { [weak self] in guard let self else { return }; offset = max(0, offset - limit); reload() }
    }

    func changeLimit(_ n: Int) {
        let n = api.map { min(n, $0.tablePageMax) } ?? n
        guarded { [weak self] in self?.limit = n; self?.reload(keepPage: false) }
    }
    /// Custom… (`PageSizeMenu`): `n` rows from row `from` + 1, exactly what the next SELECT asks for.
    func setPage(limit n: Int, offset from: Int) {
        let n = api.map { min(n, $0.tablePageMax) } ?? n
        guarded { [weak self] in guard let self else { return }; limit = n; offset = from; apiPage = from / max(1, n); reload() }
    }
    /// The offset chip: back to the first row, the page size kept.
    func clearOffset() { guarded { [weak self] in self?.reload(keepPage: false) } }

    // MARK: filters

    /// The filter as kept for the table.
    var filterState: TableFilterState {
        TableFilterState(rules: filters, combine: combine, showBar: showFilters, running: applied?.rules,
                         runningCombine: applied?.combine ?? .and, sort: order.map { TableSort(column: $0.column, ascending: $0.asc) },
                         columnOrder: columnOrder)
    }

    /// The sort changed (a header click, Clear Sort, its column left out): kept with the table's entry. Only the sort:
    /// while a followed link holds the filter, what is remembered of the filter stays as it was.
    private func sortChanged() {
        guard filterMemoryOn else { return }
        var st = TableFilterMemory.state(widthKey) ?? TableFilterState()
        st.sort = order.map { TableSort(column: $0.column, ascending: $0.asc) }
        TableFilterMemory.set(widthKey, st)
    }

    /// The first load, once the column choice is read: the remembered sort, so the first page is already in that
    /// order. One on a column the table no longer has, or that the Columns popover leaves out, is dropped and
    /// forgotten (as the popover drops a sort on a column it hides).
    private func restoreSort() {
        sortRead = true
        guard order == nil, let s = TableFilterMemory.state(widthKey)?.sort else { return }
        if columns.contains(where: { $0.name == s.column }) && !hiddenColumns.contains(s.column)
            && unsortable(s.column, descending: !s.ascending) == nil {
            order = (s.column, s.ascending)
        } else {
            sortChanged()
        }
    }

    private func filtersChanged() {
        guard filterMemoryOn, quietFilters == 0 else { return }
        linkHolds = false
        TableFilterMemory.set(widthKey, filterState)
    }

    /// Runs `change` as the app's own change of the filter (not kept).
    private func quietly(_ change: () -> Void) {
        quietFilters += 1
        change()
        quietFilters -= 1
    }

    /// The first load, once the columns are read: the remembered rows, combination and bar, and the filter that was
    /// running, so the first page is already filtered. A running filter that no longer reads (a column the table lost)
    /// does not run: its error shows under its row, as Apply would show it, and the page is the whole table.
    private func restoreFilters() {
        filterMemoryOn = true
        guard filters.isEmpty, let st = TableFilterMemory.state(widthKey) else { return }
        quietly {
            filters = st.rules
            combine = st.combine
            showFilters = st.showBar
            guard let run = st.running else { return }
            do {
                applied = try buildFilter(run, combine: st.runningCombine, columns: filterColumns, dialect: dialect)
                    .map { AppliedFilter(rules: run, combine: st.runningCombine, sql: $0) }
                offset = 0
            } catch let e as FilterError {
                filterErrors = [e.rule: e.message]
                showFilters = true
            } catch {}
        }
    }

    /// A choice in a row's Column list: the row's column becomes `target` (what the pop-up's menu did) and the list
    /// closes. Nothing else follows the column: the operator, the values and the focus stay as they are.
    func chooseTarget(_ target: FilterTarget, for id: UUID) {
        if columnListRow == id { columnListRow = nil }
        if let i = filters.firstIndex(where: { $0.id == id }) { filters[i].target = target }
    }

    /// A new row as Settings describe it: its column, operator and tick.
    func newRule() -> FilterRule {
        let p = TablePrefs.value
        let names = filterColumns.map(\.name)
        var r = FilterRule()
        r.enabled = p.filterNewRowTicked
        switch p.filterColumn {
        case .any: r.target = .any
        case .first: r.target = names.first.map { .column($0) } ?? .any
        case .primaryKey: r.target = (primaryKey.first ?? names.first).map { .column($0) } ?? .any
        case .lastUsed:
            if let l = TablePrefs.lastColumn, l == "\u{1}any" { r.target = .any }
            else if let l = TablePrefs.lastColumn, names.contains(l) { r.target = .column(l) }
            else { r.target = names.first.map { .column($0) } ?? .any }
        }
        switch p.filterOperator {
        case .equal: r.op = .equal
        case .contains: r.op = .contains
        case .lastUsed: r.op = TablePrefs.lastOperator ?? .equal
        }
        if !FilterOp.offered(dialect).contains(r.op) { r.op = .equal }
        return r
    }

    /// Adds a row below `after` (or at the end) and focuses its value field.
    func addFilter(after: UUID? = nil) {
        let r = newRule()
        if let after, let i = filters.firstIndex(where: { $0.id == after }) { filters.insert(r, at: i + 1) } else { filters.append(r) }
        showFilters = true
        focus(r.id)
    }

    func removeFilter(_ id: UUID) {
        guard let i = filters.firstIndex(where: { $0.id == id }) else { return }
        filters.remove(at: i)
        filterErrors[id] = nil
        if !filters.isEmpty { focus(filters[min(i, filters.count - 1)].id) } else { focusedFilter = nil }
    }

    func toggleFilter(_ id: UUID) {
        if let i = filters.firstIndex(where: { $0.id == id }) { filters[i].enabled.toggle() }
    }

    func focus(_ id: UUID) {
        focusedFilter = id
        focusRequest = (id, (focusRequest?.token ?? 0) + 1)
    }

    /// ⌘F: shows the bar (adding a row when there is none) and focuses a value field; when the bar is shown, hides it.
    /// Hiding never clears the filter that runs.
    func toggleFilterBar() {
        guard !isOpenAPI else { return }
        if showFilters { showFilters = false; return }
        showFilters = true
        if filters.isEmpty { addFilter() } else { focus(focusedFilter.flatMap { id in filters.first { $0.id == id }?.id } ?? filters[0].id) }
    }

    /// Validates `rules` and, when every one reads, makes them the filter that runs (asking first about unsaved changes).
    private func apply(_ rules: [FilterRule], remember: Bool = true) {
        filterErrors = [:]
        let sql: String?
        do { sql = try buildFilter(rules, combine: combine, columns: filterColumns, dialect: dialect) } catch let e as FilterError {
            filterErrors[e.rule] = e.message
            return
        } catch {
            self.error = error.localizedDescription
            return
        }
        if remember, let last = rules.last {
            switch last.target {
            case .column(let c): TablePrefs.lastColumn = c
            case .any: TablePrefs.lastColumn = "\u{1}any"
            case .raw: break
            }
            if last.target != .raw { TablePrefs.lastOperator = last.op }
        }
        let next = sql.map { AppliedFilter(rules: rules, combine: combine, sql: $0) }
        guarded { [weak self] in
            self?.applied = next
            self?.reload(keepPage: false)
        }
    }

    /// The row's own Apply (and Return in its value field): that row alone becomes the filter.
    func applyFilter(_ id: UUID) {
        guard let r = filters.first(where: { $0.id == id }) else { return }
        apply([r])
    }

    /// Apply All (⌘↩): every ticked row, joined with AND or OR.
    func applyAll() { apply(filters.filter(\.enabled)) }

    /// Show All: the table without a filter, every filter row left as it is in the bar (column, operator, value, tick)
    /// so Apply or Apply All puts it back. Rows are removed only with − or ⇧⌘⌫.
    func showAllRows() {
        guarded { [weak self] in
            guard let self else { return }
            filterErrors = [:]
            let had = applied != nil
            applied = nil
            if had { reload(keepPage: false) }
        }
    }

    // MARK: filtering from the grid

    /// What Filter by This Value (These Values) would put in the bar for data column `col` of `rows`: `=` the value,
    /// IN the distinct values (written as the bar's IN reads them), or IS NULL; booleans as `true` / `false` where the
    /// bar reads those. `problem`: why it cannot (the item is shown dimmed with it as tooltip); `note`: what the tooltip says
    /// of a filter that leaves something out (NULLs among other values: Match all / Match any is the bar's one choice,
    /// kept with the person's rows, so it is not switched to OR to add IS NULL).
    struct ValueFilterOffer: Sendable {
        var rule: FilterRule?
        var problem: String?
        var note: String?
    }

    func valueFilter(rows: IndexSet, col: Int) -> ValueFilterOffer? {
        guard col < grid.columns.count, !rows.isEmpty else { return nil }
        let name = grid.columns[col].name
        guard let fc = filterColumns.first(where: { $0.name == name }) else { return nil }
        let list = rows.filter { $0 < grid.rows.count }
        if list.contains(where: { grid.inserted.contains($0) || grid.edited[$0]?.contains(col) == true }) {
            return ValueFilterOffer(problem: L("This value is not saved yet: save or revert it first."))
        }
        let cells: [Cell] = list.map { col < grid.rows[$0].count ? grid.rows[$0][col] : nil }
        return Self.valueFilter(cells, column: fc, boolean: grid.boolColumns.contains(col), dialect: dialect)
    }

    /// The same for the values `cells` of column `fc` (`boolean`: the grid shows it as TRUE / FALSE). Pure: tested.
    nonisolated static func valueFilter(_ cells: [Cell], column fc: FilterColumn, boolean: Bool, dialect: SQLDialect) -> ValueFilterOffer {
        if cells.contains(where: { $0.map { $0.count > DataGrid.Coordinator.cellLimit } ?? false }) {
            return ValueFilterOffer(problem: L("The value is longer than a cell shows: use Contains in the filter bar."))
        }
        if !FilterSQL.searchable(fc, dialect) {
            return ValueFilterOffer(problem: L("Values of this type cannot be compared with ="))
        }
        // true / false where the bar reads them as a boolean (PostgreSQL, SQL Server's bit, BigQuery); elsewhere (SQLite's
        // BOOL, MySQL's tinyint(1): numbers to the filter) the value as stored, 0 or 1, which the bar reads the same way.
        let isBool = boolean && SQLTypeClass.of(fc.type, dialect: dialect) == .boolean
        var distinct: [String] = []
        for case let v? in cells {
            let shown = isBool ? (SQLValue.boolValue(v).map { $0 ? "true" : "false" } ?? v) : v
            if !distinct.contains(shown) { distinct.append(shown) }
        }
        let hasNull = cells.contains { $0 == nil }
        var r = FilterRule(enabled: true, target: .column(fc.name))
        if distinct.isEmpty { r.op = .isNull }
        else if distinct.count == 1 { r.op = .equal; r.value = distinct[0] }
        else { r.op = .inList; r.value = distinct.map(listItem).joined(separator: ", ") }
        do { _ = try FilterSQL.columnClause(r, column: fc, dialect: dialect) } catch let p as ValueProblem {
            return ValueFilterOffer(problem: p.message)
        } catch { return ValueFilterOffer(problem: error.localizedDescription) }
        let note = hasNull && !distinct.isEmpty ? L("NULL is left out: Match all / Match any stays as the bar has it.") : nil
        return ValueFilterOffer(rule: r, note: note)
    }

    /// One value of an IN list as the bar reads it (`FilterSQL.list`): quoted, its quotes doubled, when it has a comma,
    /// a quote at its start, spaces around it, or is empty.
    nonisolated static func listItem(_ v: String) -> String {
        let plain = !v.isEmpty && !v.contains(",") && v.first != "'" && v.first != "\"" && v.trimmingCharacters(in: .whitespaces) == v
        return plain ? v : "'" + v.replacingOccurrences(of: "'", with: "''") + "'"
    }

    /// The grid's Filter by This Value (These Values) for `rows` and data column `col`; none for a column the
    /// filter does not know.
    func filterMenuItems(rows: IndexSet, col: Int) -> [GridMenuItem] {
        guard !isOpenAPI else { return [] }
        guard let offer = valueFilter(rows: rows, col: col) else { return [] }
        let title = rows.count > 1 ? L("Filter by These Values") : L("Filter by This Value")
        return [GridMenuItem(title: title, enabled: offer.rule != nil, toolTip: offer.problem ?? offer.note) { [weak self] in
            self?.filterByValue(rows: rows, col: col)
        }]
    }

    /// Filter by This Value: the row (`valueFilter`) put in the bar as a followed link puts its rows (one that already
    /// says the same is reused; every other row unticked, none removed), the bar shown, and Apply All run, so only it
    /// runs. Asks first about unsaved changes, like any filter; kept with the table like any change of the filter.
    func filterByValue(rows: IndexSet, col: Int) {
        guard let rule = valueFilter(rows: rows, col: col)?.rule else { return }
        let m = ForeignKeyCatalog.merge(rules: [rule], into: filters, marks: linkMarks, mark: false)
        let sql: String?
        do { sql = try buildFilter(m.applied, combine: combine, columns: filterColumns, dialect: dialect) } catch {
            self.error = error.localizedDescription
            return
        }
        guarded { [weak self] in
            guard let self else { return }
            filters = m.filters
            linkMarks = m.marks
            filterErrors = [:]
            showFilters = true
            applied = sql.map { AppliedFilter(rules: m.applied, combine: combine, sql: $0) }
            reload(keepPage: false)
        }
    }

    /// A stretch marked on the chart becomes the filter: `rules` added to the bar (one that says the same is reused),
    /// the ticked rows on the same columns unticked (none removed), the others left as they are; then it runs. When
    /// the bar joins its rows with OR, or the stretch has no rows of its own, it goes in as one SQL row (`condition`), with the
    /// filter in use when OR would otherwise widen it.
    func filterByMarked(_ rules: [FilterRule]?, condition: String) {
        var next = filters
        let wanted: [FilterRule]
        let inUse = next.filter(\.enabled)
        if combine != .and, !inUse.isEmpty, api == nil,
           let had = try? buildFilter(inUse, combine: combine, columns: filterColumns, dialect: dialect), !had.isEmpty {
            // Joined with OR the stretch would add rows instead of narrowing them: the filter in use and the stretch
            // go in as one row, the others unticked.
            wanted = [FilterRule(enabled: true, target: .raw, value: "(\(had)) AND (\(condition))")]
            for i in next.indices { next[i].enabled = false }
        } else if let rules, combine == .and || next.allSatisfy({ !$0.enabled }) {
            if combine != .and, rules.count > 1 { wanted = [FilterRule(enabled: true, target: .raw, value: condition)] } else { wanted = rules }
        } else {
            wanted = [FilterRule(enabled: true, target: .raw, value: condition)]
        }
        let columns = Set(wanted.compactMap { r -> String? in if case .column(let c) = r.target { return c }; return nil })
        for i in next.indices {
            if case .column(let c) = next[i].target, columns.contains(c) { next[i].enabled = false }
        }
        for w in wanted {
            if let j = next.firstIndex(where: { $0.target == w.target && $0.op == w.op && $0.value == w.value && $0.value2 == w.value2 }) {
                next[j].enabled = true
            } else {
                next.append(w)
            }
        }
        let running = next.filter(\.enabled)
        let sql: String?
        do { sql = try buildFilter(running, combine: combine, columns: filterColumns, dialect: dialect) } catch {
            self.error = error.localizedDescription
            return
        }
        guarded { [weak self] in
            guard let self else { return }
            filters = next
            filterErrors = [:]
            showFilters = true
            applied = sql.map { AppliedFilter(rules: running, combine: combine, sql: $0) }
            reload(keepPage: false)
        }
    }

    /// A column title's Filter…: a ticked row on that column added at the end (the others as they are), the bar shown
    /// and the row's value field focused. Nothing runs until the person applies.
    func addColumnFilter(_ col: Int) {
        guard col < grid.columns.count else { return }
        var r = newRule()
        r.target = .column(grid.columns[col].name)
        r.enabled = true
        if !r.op.needsValue { r.op = .equal }
        filters.append(r)
        showFilters = true
        focus(r.id)
    }

    // MARK: links (foreign keys)

    /// Following a link into this tab: the link's rows are put in the bar (reusing rows that already say the same,
    /// see `ForeignKeyCatalog.merge`), ticked, every other row unticked but kept, and only the link's rows applied
    /// (AND). Asks first about unsaved changes, like any filter.
    func applyLink(_ conds: [LinkFilter.Condition]) {
        let m = ForeignKeyCatalog.merge(conds, into: filters, marks: linkMarks)
        let sql: String?
        do { sql = try buildFilter(m.applied, combine: .and, columns: filterColumns, dialect: dialect) } catch let e as FilterError {
            quietly { filters = m.filters; linkMarks = m.marks; showFilters = true }
            linkHolds = true
            filterErrors = [e.rule: e.message]
            return
        } catch { self.error = error.localizedDescription; return }
        guarded { [weak self] in
            guard let self else { return }
            quietly {
                filters = m.filters
                linkMarks = m.marks
                if m.applied.count > 1 { combine = .and }
                filterErrors = [:]
                showFilters = true
                applied = sql.map { AppliedFilter(rules: m.applied, combine: .and, sql: $0) }
            }
            linkHolds = true
            reload(keepPage: false)
        }
    }

    /// A tab opened by a link, before its first page: the same, without asking (nothing is unsaved yet).
    private func installLink(_ conds: [LinkFilter.Condition]) {
        let m = ForeignKeyCatalog.merge(conds, into: filters, marks: linkMarks)
        linkHolds = true
        quietly {
            filters = m.filters
            linkMarks = m.marks
            if m.applied.count > 1 { combine = .and }
            showFilters = true
            offset = 0
            do {
                applied = try buildFilter(m.applied, combine: .and, columns: filterColumns, dialect: dialect)
                    .map { AppliedFilter(rules: m.applied, combine: .and, sql: $0) }
            } catch let e as FilterError { filterErrors = [e.rule: e.message] } catch { self.error = error.localizedDescription }
        }
    }

    /// A cell of row `row`, by column name (the value shown: an unsaved edit included).
    func cell(row: Int, column: String) -> Cell? {
        guard row < grid.rows.count, let i = grid.columns.firstIndex(where: { $0.name == column }), i < grid.rows[row].count else { return nil }
        return .some(grid.rows[row][i])
    }

    /// Business Central: the key's columns, which list every relation pointing at the row.
    var apiRowKey: [String] { api == nil ? [] : apiPlace?.key.map(\.name) ?? [] }

    /// Where row `row` links to through column `col` (nil: every column), one per foreign key that can be followed.
    func links(row: Int, col: Int?, direction: GridLinkDirection) -> [(fk: ForeignKey, filter: LinkFilter)] {
        guard row < grid.rows.count else { return [] }
        let name = col.flatMap { $0 < grid.columns.count ? grid.columns[$0].name : nil }
        let value = { (c: String) in self.cell(row: row, column: c) }
        switch direction {
        case .outgoing:
            let fks = name.map { foreignKeys.outgoing(column: $0) } ?? foreignKeys.outgoing
            return fks.compactMap { fk in ForeignKeyCatalog.outgoing(fk, database: database, value: value).map { (fk, $0) } }
        case .incoming:
            // A new row is not saved: nothing references it yet.
            guard !grid.inserted.contains(row) else { return [] }
            let fks = name.map { apiRowKey.contains($0) ? foreignKeys.incoming : foreignKeys.incoming(column: $0) } ?? foreignKeys.incoming
            return fks.compactMap { fk in ForeignKeyCatalog.incoming(fk, database: database, value: value).map { (fk, $0) } }
        }
    }

    /// The grid's link items: one runs at once, several pop up as a menu (incoming ones under a "Referenced by" title).
    func linkItems(row: Int, col: Int?, direction: GridLinkDirection) -> [GridMenuItem] {
        let ls = links(row: row, col: col, direction: direction)
        // One place: its whole title (a tooltip shows it). Several, in a menu: the place, and the key's name under it.
        let items = ls.map { l in
            let out = direction == .outgoing
            if ls.count == 1 { return GridMenuItem(title: out ? l.fk.targetTitle : l.fk.sourceTitle) { [weak self] in self?.follow?(l.filter) } }
            return GridMenuItem(title: out ? l.fk.targetPlace : l.fk.sourcePlace, subtitle: l.fk.name) { [weak self] in self?.follow?(l.filter) }
        }
        if direction == .incoming && items.count > 1 { return [.header(L("Referenced by"))] + items }
        return items
    }

    /// The grid's context menu entries for the clicked cell: Go to Referenced Row, and Referenced By (a submenu when there
    /// is more than one place to go).
    func linkMenuItems(rows: IndexSet, col: Int?) -> [GridMenuItem] {
        guard rows.count == 1, let r = rows.first, let col else { return [] }
        var out: [GridMenuItem] = []
        let outs = links(row: r, col: col, direction: .outgoing)
        if outs.count == 1, let l = outs.first {
            out.append(GridMenuItem(title: L("Go to Referenced Row")) { [weak self] in self?.follow?(l.filter) })
        } else if outs.count > 1 {
            out.append(GridMenuItem(title: L("Go to Referenced Row"), children: linkItems(row: r, col: col, direction: .outgoing)))
        }
        let ins = links(row: r, col: col, direction: .incoming)
        if ins.count == 1, let l = ins.first {
            out.append(GridMenuItem(title: String(format: L("Show Referencing Rows in %@"), ForeignKey.describe(l.fk.table, l.fk.columns))) { [weak self] in
                self?.follow?(l.filter)
            })
        } else if ins.count > 1 {
            out.append(GridMenuItem(title: L("Referenced By"), children: ins.map { l in
                GridMenuItem(title: l.fk.sourcePlace, subtitle: l.fk.name) { [weak self] in self?.follow?(l.filter) }
            }))
        }
        return out.isEmpty ? [] : out + [.separator]
    }

    /// The key of a "Referenced by" count: the key and the referenced values of the row.
    static func referenceKey(_ f: LinkFilter, _ fk: ForeignKey) -> String {
        fk.id + "\u{1f}" + f.conditions.map(\.value).joined(separator: "\u{1f}")
    }

    /// Counts the rows that reference row `row`, one key at a time on the session queue (the app's queries), after a
    /// short pause so moving through rows quickly sends nothing. Cancelling the task (the panel shows another row)
    /// stops before the next count. BigQuery: none (every query there is billed).
    func countReferences(row: Int) async {
        MainStallWatch.count("row panel: reference count started")
        guard session.config.kind != .bigquery else { return }
        let ls = links(row: row, col: nil, direction: .incoming)
        guard !ls.isEmpty else { return }
        try? await Task.sleep(nanoseconds: 250_000_000)
        if let api {
            // A GraphQL API gives no number of rows: the links open the rows without one.
            if api.graph != nil { return }
            // Business Central: `$count` of the referencing table, filtered on the key (in the same company).
            let db = database, company = apiCompany
            for l in ls {
                if Task.isCancelled { return }
                let key = Self.referenceKey(l.filter, l.fk)
                if let c = referenceCounts[key], c != .loading { continue }
                let target = l.fk.table.name
                referenceCounts[key] = .loading
                do {
                    let n = try await session.perform {
                        let cols = try api.columns(db, target)
                        let fc = cols.map { FilterColumn(name: $0.name, type: $0.type) }
                        let rules = l.filter.conditions.map { FilterRule(target: .column($0.column), op: .equal, value: $0.value) }
                        let f = try FilterOData.build(rules, combine: .and, columns: fc, enums: try api.enumMembers(db, target))
                        return try api.count(db, company: try api.company(named: company), table: target, filter: f)
                    }
                    referenceCounts[key] = .count(min(n, ForeignKeyCatalog.countCap), capped: n > ForeignKeyCatalog.countCap)
                } catch {
                    referenceCounts[key] = .failed(error.localizedDescription)
                }
            }
            return
        }
        let types = Dictionary(columns.map { ($0.name, $0.type) }, uniquingKeysWith: { a, _ in a })
        let d = driver, dl = dialect
        for l in ls {
            if Task.isCancelled { return }
            let key = Self.referenceKey(l.filter, l.fk)
            if let c = referenceCounts[key], c != .loading { continue }
            // The referencing column's type is taken as the referenced one's (a key's columns match in type).
            var childTypes: [String: String] = [:]
            for (c, rc) in zip(l.fk.columns, l.fk.refColumns) { childTypes[c] = types[rc] ?? "" }
            guard let sql = try? ForeignKeyCatalog.countSQL(l.filter, types: childTypes, dialect: dl) else { continue }
            referenceCounts[key] = .loading
            do {
                let rs = try await session.perform { try d.query(sql) }
                let n = Int(rs.rows.first?.first.flatMap { $0 } ?? "") ?? 0
                referenceCounts[key] = .count(min(n, ForeignKeyCatalog.countCap), capped: n > ForeignKeyCatalog.countCap)
            } catch {
                referenceCounts[key] = .failed(error.localizedDescription)
            }
        }
    }

    /// The WHERE the ticked rows would give now (shown in the bar), or nil when there is none or one does not read.
    var previewWhere: String? {
        try? buildFilter(filters.filter(\.enabled), combine: combine, columns: filterColumns, dialect: dialect)
    }

    // MARK: editing

    private func key(_ kind: Character, _ row: Int) -> String { "\(kind):\(rowIDs[row].uuidString)" }

    private func noteChange(_ k: String) { if seqs[k] == nil { seqs[k] = PendingSeq.next() } }

    // MARK: Undo

    /// The rows and their pending changes as they were before one change (see `checkpoint`).
    private struct EditState {
        var grid: GridData
        var originals: [[Cell]]
        var edits: [Int: [Int: Cell]]
        var rowIDs: [UUID]
        var seqs: [String: Int]
        var selection: IndexSet
    }

    /// ⌘Z: the state before each pending change, the latest last. A reload, a save or Discard empties it (what it
    /// holds would bring back changes that are gone).
    @ObservationIgnored private var undoStack: [EditState] = []
    /// The event of the last checkpoint: the changes one event makes (a paste over many cells) are undone together.
    @ObservationIgnored private var undoStamp: TimeInterval?
    static let undoLimit = 200

    var canUndo: Bool { !isView && !undoStack.isEmpty }

    /// Keeps the state before a change, once per event.
    private func checkpoint() {
        let stamp = NSApp?.currentEvent?.timestamp
        if let stamp, stamp == undoStamp { return }
        undoStamp = stamp
        undoStack.append(EditState(grid: grid, originals: originals, edits: edits, rowIDs: rowIDs, seqs: seqs, selection: selection))
        if undoStack.count > Self.undoLimit { undoStack.removeFirst(undoStack.count - Self.undoLimit) }
    }

    private func forgetUndo() {
        undoStack = []
        undoStamp = nil
    }

    /// Takes back the latest pending change: an edited cell gets its value back, a deleted row is no longer deleted, an
    /// added row goes.
    func undo() {
        guard !isView, let s = undoStack.popLast() else { return }
        let version = grid.version, rowSet = grid.rowSet, moved = s.rowIDs != rowIDs
        grid = s.grid
        grid.version = version + 1
        grid.rowSet = moved ? rowSet + 1 : rowSet
        originals = s.originals
        edits = s.edits
        rowIDs = s.rowIDs
        seqs = s.seqs
        selection = IndexSet(s.selection.filter { $0 < grid.rows.count })
        undoStamp = nil
    }

    /// The definition of grid column `col` (nil while the columns are not read, or for a column the table has not).
    func columnDef(_ col: Int) -> ColumnDef? {
        guard let name = tableColumn(col) else { return nil }
        return columns.first { $0.name == name }
    }

    func typeClass(_ col: Int) -> SQLTypeClass {
        SQLTypeClass.of(columnDef(col)?.type ?? (col < grid.columns.count ? grid.columns[col].typeName : ""), dialect: dialect)
    }

    func isDefault(row: Int, col: Int) -> Bool { grid.defaulted[row]?.contains(col) == true }

    /// The identity of grid row `r`: kept while the row stays in the grid (rows above it may come and go); a reload
    /// gives every row a new one. What acts on a row later (a field's commit, a menu's action, a callback) holds
    /// this and the column's name, not their positions, and finds them again with `rowIndex` / `columnIndex`.
    func rowID(_ r: Int) -> UUID? { r >= 0 && r < rowIDs.count ? rowIDs[r] : nil }
    func rowIndex(_ id: UUID) -> Int? { rowIDs.firstIndex(of: id) }
    func columnIndex(_ name: String) -> Int? { grid.columns.firstIndex { $0.name == name } }

    func isEdited(row: Int, col: Int) -> Bool { grid.edited[row]?.contains(col) == true }

    /// Set NULL is offered for nullable columns (and when the columns are not known).
    func canSetNull(_ col: Int) -> Bool { columnDef(col)?.nullable ?? true }

    /// Set DEFAULT: the column has a default or is filled by the database. On a saved row the statement is an UPDATE:
    /// SQLite (and CSV) have no DEFAULT keyword there, so the column's own default expression is written instead, and a
    /// column without one (an INTEGER PRIMARY KEY) can't be set back.
    func canSetDefault(row: Int, col: Int) -> Bool {
        guard let def = columnDef(col), def.hasDefaultOrGenerated else { return false }
        if grid.inserted.contains(row) { return true }
        if dialect == .sqlite { return !(def.defaultValue ?? "").isEmpty }
        return true
    }

    /// Set Empty String: text columns.
    func canSetEmpty(_ col: Int) -> Bool {
        let c = typeClass(col)
        return c == .text || (dialect == .sqlite && c == .other)
    }

    /// Pretty-print and Minify: JSON columns, and text holding a JSON object or array.
    func jsonValue(row: Int, col: Int) -> String? {
        guard row < grid.rows.count, col < grid.columns.count, let v = grid.rows[row][col] else { return nil }
        let c = typeClass(col)
        guard c == .json || c == .text || c == .other else { return nil }
        return JSONFormat.isDocument(v) ? v : nil
    }

    func edit(row: Int, col: Int, value: Cell) {
        guard canEdit(col), row < grid.rows.count, col < grid.columns.count else { return }
        if grid.rows[row][col] != value || grid.defaulted[row]?.contains(col) == true { checkpoint() }
        grid.rows[row][col] = value
        grid.defaulted[row]?.remove(col)
        if grid.defaulted[row]?.isEmpty == true { grid.defaulted[row] = nil }
        if grid.inserted.contains(row) {
            grid.edited[row, default: []].insert(col)
        } else {
            let orig = row < originals.count ? originals[row][col] : nil
            if orig == value {
                edits[row]?[col] = nil
                grid.edited[row]?.remove(col)
                if edits[row]?.isEmpty == true { edits[row] = nil; grid.edited[row] = nil }
            } else {
                edits[row, default: [:]][col] = value
                grid.edited[row, default: []].insert(col)
            }
            if edits[row] == nil { seqs[key("u", row)] = nil } else { noteChange(key("u", row)) }
        }
        grid.version += 1
    }

    /// The cell becomes DEFAULT: the statement says `DEFAULT` for it (see `canSetDefault`).
    func setDefault(row: Int, col: Int) {
        guard canEdit(col), row < grid.rows.count, col < grid.columns.count, canSetDefault(row: row, col: col) else { return }
        if grid.defaulted[row]?.contains(col) != true { checkpoint() }
        grid.rows[row][col] = nil
        grid.defaulted[row, default: []].insert(col)
        grid.edited[row, default: []].insert(col)
        if !grid.inserted.contains(row) {
            edits[row, default: [:]].updateValue(nil, forKey: col)
            noteChange(key("u", row))
        }
        grid.version += 1
    }

    /// Takes one cell back: a saved row's cell gets its loaded value, a new row's cell its default again.
    func revertCell(row: Int, col: Int) {
        guard row < grid.rows.count, col < grid.columns.count else { return }
        if grid.inserted.contains(row) {
            checkpoint()
            grid.rows[row][col] = nil
            grid.edited[row]?.remove(col)
            if grid.edited[row]?.isEmpty == true { grid.edited[row] = nil }
            grid.defaulted[row, default: []].insert(col)
            grid.version += 1
        } else if row < originals.count {
            edit(row: row, col: col, value: originals[row][col])
        }
    }

    func addRow() {
        guard canAddRows else { return }
        // A new row's cells start as DEFAULT: left out of the INSERT, so defaults and auto-numbering are the database's.
        let row = [Cell](repeating: nil, count: grid.columns.count)
        checkpoint()
        grid.rows.append(row)
        rowIDs.append(UUID())
        let r = grid.rows.count - 1
        grid.inserted.insert(r)
        grid.defaulted[r] = Set(grid.columns.indices)
        noteChange(key("i", r))
        grid.version += 1
    }

    func deleteRows(_ rows: IndexSet) {
        guard canDeleteRows else { return }
        guard rows.contains(where: { $0 < grid.rows.count }) else { return }
        checkpoint()
        for r in rows where r < grid.rows.count && !grid.inserted.contains(r) {
            if grid.deleted.contains(r) { grid.deleted.remove(r); seqs[key("d", r)] = nil }
            else { grid.deleted.insert(r); noteChange(key("d", r)) }
        }
        for r in rows.sorted(by: >) where grid.inserted.contains(r) { removeRow(r) }
        grid.version += 1
    }

    /// Takes row `r` out of the grid and every structure indexed by row.
    private func removeRow(_ r: Int) {
        guard r < grid.rows.count else { return }
        let id = rowIDs[r].uuidString
        for k in ["u:", "d:", "i:"] { seqs[k + id] = nil }
        grid.rows.remove(at: r)
        rowIDs.remove(at: r)
        grid.rowSet += 1   // the rows below moved up one place
        if r < originals.count { originals.remove(at: r) }
        if r < etags.count { etags.remove(at: r) }
        func shift<V>(_ d: [Int: V]) -> [Int: V] {
            var out: [Int: V] = [:]
            for (k, v) in d where k != r { out[k > r ? k - 1 : k] = v }
            return out
        }
        func shift(_ s: Set<Int>) -> Set<Int> { Set(s.compactMap { $0 == r ? nil : ($0 > r ? $0 - 1 : $0) }) }
        edits = shift(edits)
        grid.edited = shift(grid.edited)
        grid.defaulted = shift(grid.defaulted)
        grid.deleted = shift(grid.deleted)
        grid.inserted = shift(grid.inserted)
        selection = IndexSet(selection.compactMap { $0 == r ? nil : ($0 > r ? $0 - 1 : $0) })
    }

    /// Discard in the header: the rows' changes and the definition's.
    func discardAll() {
        discard()
        if viewChanged { revertView() }
    }

    func discard() {
        forgetUndo()
        grid.rows = originals
        rowIDs = Array(rowIDs.prefix(originals.count))
        grid.edited = [:]
        grid.defaulted = [:]
        grid.inserted = []
        grid.deleted = []
        edits = [:]
        seqs = [:]
        // New rows went: a selection on them would point past the end.
        selection = IndexSet(selection.filter { $0 < grid.rows.count })
        grid.version += 1
    }

    private func row(of k: String) -> Int? {
        guard let colon = k.firstIndex(of: ":"), let id = UUID(uuidString: String(k[k.index(after: colon)...])) else { return nil }
        return rowIDs.firstIndex(of: id)
    }

    /// Takes one change back: the cells show their loaded values, the row is no longer deleted, the new row goes.
    func revert(_ k: String) {
        guard let r = row(of: k) else { return }
        checkpoint()
        switch k.first {
        case "u":
            for (c, _) in edits[r] ?? [:] where r < originals.count { grid.rows[r][c] = originals[r][c] }
            edits[r] = nil
            grid.edited[r] = nil
            grid.defaulted[r] = nil
            seqs[k] = nil
        case "d":
            grid.deleted.remove(r)
            seqs[k] = nil
        case "i":
            removeRow(r)
        default: return
        }
        grid.version += 1
    }

    /// The database kept change `k`: it stops being pending (the grid shows it as saved until the next reload).
    func markSaved(_ k: String, affected: Int?) {
        if primaryKey.isEmpty, k.first != "i", let n = affected, n > 1 {
            saveWarning = String(format: L("A change affected %d rows, not one: the table has no primary key and other rows had the same values."), n)
        }
        forgetUndo()
        guard let r = row(of: k) else { return }
        switch k.first {
        case "u":
            for (c, _) in edits[r] ?? [:] where r < originals.count { originals[r][c] = grid.rows[r][c] }
            edits[r] = nil
            grid.edited[r] = nil
            grid.defaulted[r] = nil
            seqs[k] = nil
        default:
            removeRow(r)
        }
        grid.version += 1
    }

    /// A statement for several rows was kept: each stops being pending. When the server changed another number of rows
    /// than the statement names, the tab says so: more cannot happen through a primary key; fewer means rows went
    /// away since they were read. MySQL and MariaDB count only rows whose value really changed (a row that already
    /// had it is not counted), so there only more is reported.
    func markSaved(group keys: [String], affected: Int?) {
        let mysql = [.mysql, .mariadb].contains(session.config.kind)
        if let n = affected, n > keys.count || (n < keys.count && !mysql) {
            saveWarning = String(format: L("An update meant for %d rows changed %d."), keys.count, n)
        }
        for k in keys { markSaved(k, affected: 1) }
    }

    private func whereFor(row: Int) -> String {
        let cols = tableColumnNames
        let keyCols = primaryKey.isEmpty ? cols.compactMap { $0 } : primaryKey
        return keyCols.compactMap { name -> String? in
            guard let i = cols.firstIndex(of: name), row < originals.count else { return nil }
            let v = originals[row][i]
            return v == nil ? "\(dialect.quoteIdent(name)) IS NULL" : "\(dialect.quoteIdent(name)) = \(dialect.literal(v))"
        }.joined(separator: " AND ")
    }

    private var singleRowSuffix: String { primaryKey.isEmpty && dialect == .mysql ? " LIMIT 1" : "" }

    /// The columns that find row `r` (its primary key, else every column) as loaded: what the change history keeps.
    /// The table's name for grid column `c` (a query result's column may be an alias), for the history.
    private func historyName(_ c: Int) -> String { tableColumn(c) ?? grid.columns[c].name }

    private func keyValues(row r: Int) -> [ChangeValue] {
        let cols = grid.columns.indices.map(historyName)
        return (primaryKey.isEmpty ? cols : primaryKey).compactMap { name in
            guard let i = cols.firstIndex(of: name), r < originals.count, i < originals[r].count else { return nil }
            return ChangeValue(name: name, value: originals[r][i])
        }
    }

    private func draft(_ op: ChangeOp, _ rows: [ChangeRow]) -> ChangeDraft {
        ChangeDraft(op: op, schema: table.schema, table: table.name, rows: rows)
    }

    /// Shown beside each statement in Review Changes.
    var label: String { table.schema.map { "\($0).\(table.name)" } ?? table.name }

    /// What an UPDATE writes for a DEFAULT cell: the keyword, or on SQLite (which has none in UPDATE) the column's
    /// default expression.
    private func defaultSQL(_ col: Int) -> String {
        if dialect == .sqlite, let e = columnDef(col)?.defaultValue, !e.isEmpty { return "(\(e))" }
        return "DEFAULT"
    }

    /// The rows' changes and the view definition's, in the order they were made.
    var pendingChanges: [PendingChange] { (gridChanges + viewChanges).sorted { $0.seq < $1.seq } }

    /// One change per deleted, edited or added row, in the order they were made (see `PendingChange`).
    var gridChanges: [PendingChange] {
        if api != nil { return apiChanges }
        let t = dialect.qualified(table)
        var out: [PendingChange] = []
        func add(_ k: String, _ sql: String, _ history: ChangeDraft? = nil) {
            let full = uid.uuidString + "/" + k
            var p = PendingChange(id: full, seq: seqs[k] ?? Int.max, statement: sql, label: label,
                                  revert: { [weak self] in self?.revert(k) },
                                  saved: { [weak self] n in self?.markSaved(k, affected: n) })
            p.history = history
            out.append(p)
        }
        for r in grid.deleted.sorted() where !grid.inserted.contains(r) && r < rowIDs.count {
            // The whole row as it was: the table's columns only (not a query result's computed ones).
            let whole = r < originals.count
                ? originals[r].indices.compactMap { c in tableColumn(c).map { ChangeValue(name: $0, value: originals[r][c]) } } : []
            add(key("d", r), "DELETE FROM \(t) WHERE \(whereFor(row: r))\(singleRowSuffix)",
                draft(.delete, [ChangeRow(key: keyValues(row: r), before: whole)]))
        }
        // Updates: the SET names only the cells that differ from what was loaded. Rows given the same SET in a table
        // with a one-column primary key share one statement (`WHERE key IN (…)`, 500 keys at most), whose row count
        // is checked against the number of keys when it is saved.
        let names = tableColumnNames
        let pkCol = primaryKey.count == 1 ? names.firstIndex { $0 == primaryKey[0] } : nil
        var rows: [UpdateGrouping.Row] = []
        // A single row's update also lists its cells as they were and as they will be (Review Changes shows the
        // characters that change).
        var fieldsOf: [String: [PendingField]] = [:]
        var historyOf: [String: ChangeRow] = [:]
        let byRow = edits.filter { !grid.deleted.contains($0.key) && $0.key < rowIDs.count }
            .sorted { (seqs[key("u", $0.key)] ?? Int.max, $0.key) < (seqs[key("u", $1.key)] ?? Int.max, $1.key) }
        for (r, cols) in byRow {
            let sets = cols.sorted { $0.key < $1.key }.map { c, v in
                "\(dialect.quoteIdent(names[c] ?? grid.columns[c].name)) = \(isDefault(row: r, col: c) ? defaultSQL(c) : dialect.literal(v))"
            }.joined(separator: ", ")
            let keyLit = pkCol.flatMap { i in r < originals.count ? originals[r][i].map { dialect.literal($0) } : nil }
            rows.append(.init(key: key("u", r), sets: sets, keyLiteral: keyLit, whereSQL: whereFor(row: r)))
            fieldsOf[key("u", r)] = cols.sorted { $0.key < $1.key }.map { c, v in
                let before = r < originals.count && c < originals[r].count ? originals[r][c] : nil
                return PendingField(name: names[c] ?? grid.columns[c].name, before: before ?? "NULL", after: isDefault(row: r, col: c) ? "DEFAULT" : (v ?? "NULL"))
            }
            let sorted = cols.sorted { $0.key < $1.key }
            historyOf[key("u", r)] = ChangeRow(
                key: keyValues(row: r),
                before: sorted.map { c, _ in ChangeValue(name: historyName(c), value: r < originals.count && c < originals[r].count ? originals[r][c] : nil) },
                after: sorted.map { c, v in
                    isDefault(row: r, col: c) ? ChangeValue(name: historyName(c), value: nil, isDefault: true) : ChangeValue(name: historyName(c), value: v)
                })
        }
        let keyName = pkCol.map { dialect.quoteIdent(names[$0] ?? grid.columns[$0].name) }
        for st in UpdateGrouping.statements(table: t, keyColumn: keyName, rows: rows, suffix: singleRowSuffix) {
            if st.keys.count == 1 {
                add(st.keys[0], st.sql, historyOf[st.keys[0]].map { draft(.update, [$0]) })
                out[out.count - 1].fields = fieldsOf[st.keys[0]] ?? []
                continue
            }
            let keys = st.keys, n = keys.count
            // Named after its first row: the custom order keeps it while that row stays in it.
            let full = uid.uuidString + "/ug:" + (keys.first ?? "")
            var p = PendingChange(id: full, seq: keys.compactMap { seqs[$0] }.min() ?? Int.max, statement: st.sql,
                                  label: String(format: L("%@ · %d rows"), label, n),
                                  revert: { [weak self] in for k in keys { self?.revert(k) } },
                                  saved: { [weak self] a in self?.markSaved(group: keys, affected: a) })
            p.history = draft(.update, keys.compactMap { historyOf[$0] })
            out.append(p)
        }
        for r in grid.inserted.sorted() where r < grid.rows.count && r < rowIDs.count {
            // Cells set by hand: their value, or DEFAULT when set back to it (SQLite has no DEFAULT in VALUES: left out).
            let idx = (grid.edited[r] ?? []).sorted().filter { !(isDefault(row: r, col: $0) && dialect == .sqlite) }
            // The history finds the row again by its primary key when every key column was set by hand.
            let set = idx.map { c in
                isDefault(row: r, col: c) ? ChangeValue(name: historyName(c), value: nil, isDefault: true)
                    : ChangeValue(name: historyName(c), value: grid.rows[r][c])
            }
            let pk = primaryKey.compactMap { n in set.first { $0.name == n && $0.isDefault != true } }
            let history = draft(.insert, [ChangeRow(key: !primaryKey.isEmpty && pk.count == primaryKey.count ? pk : [], after: set)])
            if idx.isEmpty {
                add(key("i", r), dialect == .mysql ? "INSERT INTO \(t) () VALUES ()" : "INSERT INTO \(t) DEFAULT VALUES", history)
            } else {
                let names = idx.map { dialect.quoteIdent(grid.columns[$0].name) }.joined(separator: ", ")
                let vals = idx.map { isDefault(row: r, col: $0) ? "DEFAULT" : dialect.literal(grid.rows[r][$0]) }.joined(separator: ", ")
                add(key("i", r), "INSERT INTO \(t) (\(names)) VALUES (\(vals))", history)
            }
        }
        return out.sorted { $0.seq < $1.seq }
    }

    /// The statements that save the pending changes, in the order they were made.
    func pendingStatements() -> [String] { pendingChanges.map(\.statement) }

    func pendingSaveFinished() {
        // A query result keeps its rows: the saved values are in place already (`markSaved`); running the query again
        // is the person's call (it may not be a plain SELECT).
        if queryResult { error = saveWarning; saveWarning = nil; return }
        if viewNeedsReload {
            // The view's columns may have changed: read them again, and what shows them.
            viewNeedsReload = false
            columns = []
            loadViewDefinition(force: true)
            if mode != .structure { ddl = "" }
            if let w = workspace { w.loadCatalog(); Task { await w.loadItems() } }
        }
        // Saved rows move the auto-increment counter; a saved definition changes the view's columns.
        structureChanged()
        if hasChanges { error = saveWarning; saveWarning = nil } else { reload() }
    }

    /// ⌘S / Save Changes: the workspace saves every pending change of the connection.
    func commit() {
        if let saveAll { saveAll(); return }
        // Without a workspace (checks): this tab's changes, in one transaction where there is one.
        let changes = pendingChanges
        guard !changes.isEmpty else { return }
        if let api {
            let writes = changes.compactMap(\.odata), db = database
            Task {
                let out = (try? await session.perform(origin: .user) { api.save(writes, database: db) })
                    ?? BusinessCentralDriver.SaveOutcome(saved: 0, error: L("The connection was closed."))
                if out.error == nil {
                    for c in changes { c.saved(1) }
                    ChangeHistoryStore.shared.record(WorkspaceModel.createdKeys(changes, out.created), config: session.config, database: db)
                }
                if let e = out.error { error = e } else { pendingSaveFinished() }
            }
            return
        }
        let d = driver, kind = session.config.kind, stmts = changes.map(\.statement)
        Task {
            let out = (try? await session.perform(origin: .user) { PendingApply.run(d, kind: kind, statements: stmts) }) ?? PendingApply.Outcome(error: "The connection was closed.")
            for (c, n) in zip(changes, out.affected) { c.saved(n) }
            if let e = out.error {
                if viewChanged { viewSaveError = e } else { error = e }
            } else { pendingSaveFinished() }
        }
    }

    func insertSQL(_ rows: IndexSet) -> String {
        let t = dialect.qualified(table)
        let names = grid.columns.map { dialect.quoteIdent($0.name) }.joined(separator: ", ")
        return rows.filter { $0 < grid.rows.count }.map { r in
            "INSERT INTO \(t) (\(names)) VALUES (\(grid.rows[r].map { dialect.literal($0) }.joined(separator: ", ")));"
        }.joined(separator: "\n")
    }

    // MARK: export and import

    func beginExport() {
        exportSheet = TableExportModel(tableTab: self)
    }

    func beginImport() {
        guard !isView else { return }
        importSheet = TableImportModel(tab: self)
    }
}

struct TableTabView: View {
    @Bindable var model: TableTabModel

    var body: some View {
        let _ = MainStallWatch.count("table tab: body")
        VStack(spacing: 0) {
            header
            Divider()
            if model.mode == .data {
                if model.isOpenAPI { OpenAPIParameters(model: model); Divider() }
                else if model.showFilters { TableFilterBar(model: model); Divider() }
                if let e = model.error { ErrorBanner(text: e) { model.error = nil }; Divider() }
                if let n = model.notice { NoticeBanner(text: n) { model.notice = nil }; Divider() }
                if model.summary.view != .grid {
                    SummaryPane(model: model.summary, data: model.grid, scope: summaryScope, widthKey: "summary|" + model.widthKey,
                                actions: model.gridActions, drill: summaryDrill)
                        // A page that is not everything: the summary is the server's, of every row (see `summarySource`).
                        .onChange(of: summarySource, initial: true) { _, source in model.summary.remote = source.map(summaryRemote) }
                        .overlay {
                            if model.pageStarted != nil {
                                RunningOverlay(started: model.pageStarted, what: model.pagePhase) { model.cancelLoad() }
                            }
                        }
                } else {
                SidePaneSplit(edge: .trailing, width: model.rowPanelWidth, minWidth: 200, maxWidth: 560, showSide: model.showDetail, keepsSide: true,
                              onResize: { model.rowPanelWidth = $0 }) {
                    RowDetail(model: model, shown: model.showDetail)
                } main: {
                    DataGrid(data: model.grid, editable: !model.isView, selection: model.selection, callbacks: GridCallbacks(
                        onEdit: { r, c, v in model.edit(row: r, col: c, value: v) },
                        onSelect: { model.selection = $0 },
                        onSort: { c, asc in model.sort(column: c, asc: asc) },
                        onDeleteRows: { model.deleteRows($0) },
                        onCopySQL: { model.insertSQL($0) },
                        headerMenu: { model.headerMenu(column: $0) },
                        cellMenu: model.isView ? nil : { rows, c in
                            let values = CellValueMenu.items(model, rows: rows, col: c)
                            let links = model.linkMenuItems(rows: rows, col: c)
                            return values.isEmpty ? Array(links.dropLast()) : links + values
                        },
                        tailMenu: model.api != nil ? nil : {
                            [GridMenuItem(title: L("Export Rows…")) { model.beginExport() }]
                                + (model.isView ? [] : [GridMenuItem(title: L("Import Rows…")) { model.beginImport() }])
                        },
                        links: { r, c, dir in model.linkItems(row: r, col: c, direction: dir) },
                        valueChoices: { r, c in model.valueChoices(row: r, col: c) },
                        onChoose: { r, c, ch in model.choose(row: r, col: c, ch) },
                        filterMenu: { rows, c in model.filterMenuItems(rows: rows, col: c) },
                        onColumnsMoved: { model.columnsMoved($0) },
                        onUndo: { model.undo() },
                        canUndo: { model.canUndo }), actions: model.gridActions)
                    .widths(model.widthKey)
                    .remembers("data")
                    .arranged(model.columnOrder)
                    .frame(minWidth: 300)
                    .overlay {
                        // From the click on: the page being read, the seconds, and Cancel (stop waiting).
                        if model.pageStarted != nil {
                            RunningOverlay(started: model.pageStarted, what: model.pagePhase) { model.cancelLoad() }
                        }
                    }
                }
                }
            } else if model.mode == .definition {
                ViewDefinitionPane(model: model)
            } else if model.mode == .info {
                TableInfoPanel(model: model.info)
            } else {
                StructureView(model: model)
            }
            Divider()
            bottomBar
        }
        .onChange(of: model.mode, initial: true) { _, m in
            if m == .structure { model.loadStructure() }
            if m == .definition { model.loadViewDefinition() }
        }
        .appSheet(isPresented: Binding(get: { model.exportSheet != nil }, set: { if !$0 { model.exportSheet = nil } })) {
            if let m = model.exportSheet { TableExportSheet(model: m) }
        }
        .appSheet(isPresented: Binding(get: { model.importSheet != nil }, set: { if !$0 { model.importSheet = nil } })) {
            if let m = model.importSheet { TableImportSheet(model: m) }
        }
    }

    private var subtitle: String {
        var parts: [String] = [model.isView ? L("View") : L("Table")]
        if let s = model.table.schema, !s.isEmpty { parts.append(s) }
        if !model.primaryKey.isEmpty { parts.append(String(format: L("primary key %@"), model.primaryKey.joined(separator: ", "))) }
        return parts.joined(separator: " · ")
    }

    /// "Filtered: 2 conditions (OR)" while a filter runs, shown also with the bar hidden.
    private var filterChip: String? {
        guard let a = model.applied else { return nil }
        let n = a.rules.count
        let conditions = n == 1 ? L("1 condition") : String(format: L("%d conditions"), n)
        return String(format: L("Filtered: %@"), conditions) + (n > 1 ? " (\(a.combine.rawValue))" : "")
    }

    /// The tab's name, Save / Discard while there are unsaved changes, and at the trailing end the sections (Data /
    /// Structure / Definition for a view / Info). Short of room the title gives way first (`TabHeader`); then the
    /// "Unsaved changes" note, then the sections become a pop-up: every control keeps its natural width, so none is
    /// drawn over another or cut at the edge.
    private var header: some View {
        TabHeader(title: model.table.name, subtitle: subtitle) {
            if model.loading { ProgressView().controlSize(.small) }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) { changes(note: true); sectionPicker }
                HStack(spacing: 10) { changes(note: false); sectionPicker }
                HStack(spacing: 10) { changes(note: false); sectionMenu }
            }
        }
    }

    @ViewBuilder private func changes(note: Bool) -> some View {
        if model.hasAnyChanges {
            if note { Text("Unsaved changes").font(.callout).foregroundStyle(.orange) }
            Button("Discard") { model.discardAll() }
            if let review = model.review { Button("Review…") { review() } }
            Button("Save Changes") { model.commit() }.keyboardShortcut("s", modifiers: .command).primaryButton()
        }
    }

    /// The tab's sections, in the header (`sectionsID` names it for accessibility checks).
    /// Nothing when there is one section alone (a Business Central table: Data).
    @ViewBuilder private var sectionPicker: some View {
        if model.modes.count > 1 {
            SegmentedPicker(selection: $model.mode, options: model.modes.map { ($0, L($0.rawValue)) })
                .accessibilityIdentifier(Self.sectionsID)
        }
    }

    /// The sections as a pop-up, for when the segmented control does not fit.
    @ViewBuilder private var sectionMenu: some View {
        if model.modes.count > 1 { sectionPopUp }
    }

    private var sectionPopUp: some View {
        Picker("", selection: $model.mode) {
            ForEach(model.modes, id: \.self) { Text(verbatim: L($0.rawValue)).tag($0) }
        }.valuePopUp()
        .pickerStyle(.menu).labelsHidden().fixedSize()
        .accessibilityIdentifier(Self.sectionsID)
    }

    static let sectionsID = "table-sections"

    /// The one bar under the grid: the filter, add and delete row, the rows shown, paging, page size and the row detail
    /// (Data); Revert and Reload (Definition); read again (Info). Export and Import are in the File menu and the grid's
    /// menu.
    private var bottomBar: some View {
        BottomBar {
            if model.mode == .definition {
                Spacer()
                ViewDefinitionPane.barButtons(model)
            } else if model.mode == .data {
                let rows = model.summary.view == .grid
                ResultViewPicker(model: model.summary)
                if !model.isOpenAPI { filterButton }
                if rows {
                    Button { model.addRow() } label: { Image(systemName: "plus") }
                        .disabled(model.isView).iconControl(L("Add Row"), help: L("Add a row"))
                    Button { model.deleteRows(model.selection) } label: { Image(systemName: "minus") }
                        .disabled(model.selection.isEmpty || model.isView)
                        .iconControl(L("Delete Rows"), help: L("Mark the selected rows for deletion"))
                }
                BarDivider()
                OffsetChip(offset: model.offset) { model.clearOffset() }
                Text(verbatim: rangeText).monospacedDigit().foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.tail).layoutPriority(-1)
                    .help(String(format: L("%d ms"), Int(model.elapsed * 1000)))
                Spacer(minLength: 4)
                if rows {
                    if !model.isOpenAPI { GridSortButton(model: model) }
                    GridColumnsButton(model: model)
                }
                Button { model.prevPage() } label: { Image(systemName: "chevron.left") }.disabled(!model.hasPreviousPage).iconControl(L("Previous page"))
                Button { model.nextPage() } label: { Image(systemName: "chevron.right") }
                    .disabled(!model.hasNextPage)
                    .iconControl(L("Next page"))
                PageSizeMenu(presets: model.pagePresets, limit: model.limit, offset: model.offset,
                             choose: { model.changeLimit($0) }, apply: { model.setPage(limit: $0, offset: $1) })
                if rows {
                    Button { model.showDetail.toggle() } label: { Image(systemName: "sidebar.right") }.iconControl(L("Row detail"))
                        .accessibilityAddTraits(model.showDetail ? .isSelected : [])
                }
            } else if model.mode == .info {
                Spacer()
                Button { model.info.load() } label: { Image(systemName: "arrow.clockwise") }
                    .disabled(model.info.loading).iconControl(L("Read the information again"))
            } else {
                // Structure: nothing of its own here (its sections and actions are in its own bar above); the bar stays,
                // as tall as with a control in it, so the band under the tab lines up with the sidebar's footer and the
                // content does not change height between sections.
                Spacer().frame(height: 20)
            }
        }
    }

    /// Shows and hides the filter bar (⌘F); while a filter runs it says so, tinted, with its SQL as the tooltip.
    private var filterButton: some View {
        let active = model.applied != nil
        let ticked = model.filters.filter(\.enabled).count
        let title = filterChip ?? (model.filters.isEmpty ? L("Filter") : String(format: L("Filter (%d)"), ticked))
        return Button { model.toggleFilterBar() } label: {
            Label(title, systemImage: active ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease")
                .lineLimit(1)
                .foregroundStyle(Color.primary).fontWeight(active ? .semibold : .regular)
        }
        .fixedSize()
        .help(model.applied.map { L("Filter (⌘F)") + (model.api != nil ? "\n$filter=" : "\nWHERE ") + $0.sql } ?? L("Show or hide the filters (⌘F)"))
    }

    /// A stretch marked on the chart: the table's rows it keeps (with the filter in use), as a query in a new tab.
    /// Not for the tables read over an API, which have no SQL.
    private var summaryDrill: SummaryDrill? {
        guard model.api == nil, !model.isOpenAPI, model.session.sql != nil else { return nil }
        let d = model.dialect, table = d.qualified(model.table), filter = model.applied?.sql
        let source = "SELECT * FROM " + table + (filter.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : " WHERE " + $0 } ?? "")
        return SummaryDrill(dialect: d, select: { SummaryFilter.select(table: table, filter: filter, condition: $0) },
                            open: { model.workspace?.openQueryTab($0) },
                            filter: { model.filterByMarked($0, condition: $1) },
                            grouped: { SummarySQL.readable(statement: source, spec: $0, dated: $1, dialect: d) })
    }

    private var pageIsPart: Bool { model.pageIsPart }
    private var summarySource: String? { model.summarySource }
    private func summaryRemote(_ statement: String) -> SummaryRemote { model.summaryRemote(statement) }

    /// Said above a Pivot or Chart when the page is not the whole table (or the whole filter's result).
    private var summaryScope: String? {
        let n = model.grid.rows.count
        guard pageIsPart else { return nil }
        if summarySource != nil {
            return L("The page holds part of the rows: Summarise asks the server for the summary of every row, with the filter in use.")
        }
        return String(format: L("This summarises the %d rows of this page, not every row. A larger page or a filter changes what it covers."), n)
    }

    private var rangeText: String {
        let n = model.grid.rows.count
        let from = n == 0 ? 0 : model.offset + 1
        let to = model.offset + n
        var ms = formatElapsed(model.elapsed)
        if let b = model.bytes { ms += " · " + ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .file) }
        let filtered = model.applied != nil ? " " + L("(filtered)") : ""
        if model.counting { return String(format: L("Rows %d–%d"), from, to) + filtered + " · " + L("counting…") }
        if let t = model.total { return String(format: L("Rows %d–%d of %d"), from, to, t) + filtered + " · " + ms }
        return String(format: L("Rows %d–%d"), from, to) + filtered
    }
}

/// The special values a cell can be given (grid context menu and the row detail's field menu).
@MainActor
enum CellValueMenu {
    /// Whether `items` has any (the Row panel's summaries show the menu's mark by it): the same conditions, cheapest
    /// first, without making the items or reading the value as JSON.
    static func hasItems(_ m: TableTabModel, rows: IndexSet, col: Int?) -> Bool {
        guard let col, col < m.grid.columns.count, m.canEdit(col) else { return false }
        let rows = rows.filter { $0 < m.grid.rows.count && !m.grid.deleted.contains($0) }
        guard !rows.isEmpty else { return false }
        if m.canSetNull(col) || m.labels(col) != nil || m.canSetEmpty(col) { return true }
        if rows.contains(where: { m.isEdited(row: $0, col: col) }) || rows.allSatisfy({ m.canSetDefault(row: $0, col: col) }) { return true }
        return rows.count == 1 && m.jsonValue(row: rows[0], col: col) != nil
    }

    /// The items act on the rows and column they were made for, found again by identity when chosen (the grid may
    /// have changed while the menu was open): a row that went is left alone.
    static func items(_ m: TableTabModel, rows: IndexSet, col: Int?) -> [GridMenuItem] {
        guard let col, col < m.grid.columns.count, m.canEdit(col) else { return [] }
        let rows = IndexSet(rows.filter { $0 < m.grid.rows.count && !m.grid.deleted.contains($0) })
        guard !rows.isEmpty else { return [] }
        let ids = rows.compactMap { m.rowID($0) }, name = m.grid.columns[col].name
        func each(_ f: @escaping (Int, Int) -> Void) -> () -> Void {
            { guard let c = m.columnIndex(name) else { return }; for id in ids { if let r = m.rowIndex(id) { f(r, c) } } }
        }
        var out: [GridMenuItem] = []
        if let labels = m.labels(col) {
            for l in labels { out.append(GridMenuItem(title: String(format: L("Set “%@”"), l), action: each { m.edit(row: $0, col: $1, value: l) })) }
            out.append(.separator)
        }
        if m.canSetNull(col) { out.append(GridMenuItem(title: L("Set NULL"), action: each { m.edit(row: $0, col: $1, value: nil) })) }
        if rows.allSatisfy({ m.canSetDefault(row: $0, col: col) }) {
            out.append(GridMenuItem(title: L("Set DEFAULT"), action: each { m.setDefault(row: $0, col: $1) }))
        }
        if m.canSetEmpty(col) { out.append(GridMenuItem(title: L("Set Empty String"), action: each { m.edit(row: $0, col: $1, value: "") })) }
        if rows.count == 1, let r = rows.first, let json = m.jsonValue(row: r, col: col) {
            out.append(.separator)
            out.append(GridMenuItem(title: L("Pretty-print JSON"), action: each { m.edit(row: $0, col: $1, value: JSONFormat.pretty(json)) }))
            out.append(GridMenuItem(title: L("Minify JSON"), action: each { m.edit(row: $0, col: $1, value: JSONFormat.minify(json)) }))
        }
        if rows.contains(where: { m.isEdited(row: $0, col: col) }) {
            out.append(.separator)
            out.append(GridMenuItem(title: L("Revert Value"), action: each { m.revertCell(row: $0, col: $1) }))
        }
        return out
    }
}

struct RowDetail: View {
    @Bindable var model: TableTabModel
    /// Whether the panel is shown. Hidden, it stays made (`SidePaneSplit.keepsSide`) and shows the selection it had when
    /// it was hidden (`frozen`): selecting rows with the panel closed does no work in it.
    var shown = true
    @State private var frozen: IndexSet?
    /// The rows the panel shows.
    private var selection: IndexSet { shown ? model.selection : (frozen ?? []) }
    @FocusState private var searchFocused: Bool
    /// The field whose text field has the focus (its column).
    @FocusState private var fieldFocus: Int?
    /// Which fields have their editor (`RowPanelLive`); the others are drawn (`FieldSummary`).
    @State private var live = RowPanelLive()
    /// The fields' order (Settings keep it: `TableSettings.rowPanelColumnOrder`). Display only: what is edited and
    /// saved does not depend on it; Tab follows it.
    private var order: TableSettings.ColumnOrder { TablePrefs.value.rowPanelColumnOrder }

    /// The columns shown for row `r`: those whose name or value contains the search (case and accents ignored). NULL
    /// and DEFAULT are not text and never match; a staged edit matches on its new value.
    static func matching(_ m: TableTabModel, row r: Int, search: String) -> [Int] {
        let q = search.trimmingCharacters(in: .whitespaces)
        let all = Array(m.grid.columns.indices)
        guard !q.isEmpty, r < m.grid.rows.count else { return all }
        let opts: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return all.filter { i in
            if m.grid.columns[i].name.range(of: q, options: opts) != nil { return true }
            guard !m.isDefault(row: r, col: i), i < m.grid.rows[r].count, let v = m.grid.rows[r][i], !v.isEmpty else { return false }
            return v.range(of: q, options: opts) != nil
        }
    }

    /// The rows several selected rows are edited through: the selected rows on screen, those marked for deletion left
    /// out (when every one is, they are shown but not editable).
    static func bulkRows(_ m: TableTabModel, _ selection: IndexSet? = nil) -> (shown: [Int], editable: [Int]) {
        let rows = (selection ?? m.selection).filter { $0 < m.grid.rows.count }
        let live = rows.filter { !m.grid.deleted.contains($0) }
        return (live.isEmpty ? Array(rows) : live, live)
    }

    /// The row and column a field of the panel was made for, found again when it acts (a commit, a chosen value): by
    /// the row's identity and the column's name, so a row that moved acts where it is now, and one that went (a
    /// reload, another page, fewer columns) is left alone; never the row that took its place.
    /// A field's value as a date (`DateHint`), as the grid's cell shows its card: a MongoDB ObjectId holds the second
    /// it was made. Nil for a boolean column or a value that is no date.
    static func moment(_ m: TableTabModel, row r: Int, col i: Int) -> DateHint.Moment? {
        guard r < m.grid.rows.count, i < m.grid.rows[r].count, !m.grid.boolColumns.contains(i),
              let v = m.grid.rows[r][i], !v.isEmpty else { return nil }
        if r < m.grid.kinds.count, i < m.grid.kinds[r].count, m.grid.kinds[r][i] == .objectId { return DateHint.objectId(v) }
        return DateHint.parse(v)
    }

    /// The field menu's Show in Grid: the grid scrolls the field's cell to its middle, selects its row and marks the
    /// cell for a moment. The row and column are found again when chosen (by the row's key, else where it was).
    static func showInGrid(_ m: TableTabModel, row r: Int, col i: Int) -> () -> Void {
        let id = m.rowID(r), name = i < m.grid.columns.count ? m.grid.columns[i].name : nil
        return { [weak m] in
            guard let m, let name, let c = m.columnIndex(name) else { return }
            let row = id.flatMap { m.rowIndex($0) } ?? (id == nil ? r : nil)
            guard let row, row < m.grid.rows.count else { return }
            m.grid.reveal = GridReveal(row: row, column: c, center: true)
        }
    }

    static func target(_ m: TableTabModel, row r: Int, col i: Int) -> () -> (row: Int, col: Int)? {
        let id = m.rowID(r), name = i < m.grid.columns.count ? m.grid.columns[i].name : nil
        return { [weak m] in
            guard let m, let id, let name, let r = m.rowIndex(id), let c = m.columnIndex(name) else { return nil }
            return (r, c)
        }
    }

    /// A field's commit: its value into its own row and column (see `target`).
    static func commit(_ m: TableTabModel, row r: Int, col i: Int) -> (Cell) -> Void {
        let at = target(m, row: r, col: i)
        return { [weak m] v in if let m, let p = at() { m.edit(row: p.row, col: p.col, value: v) } }
    }

    /// Several rows: their identities, and the commit that writes into those still in the grid.
    static func commit(_ m: TableTabModel, rows: [Int], col i: Int) -> (Cell) -> Void {
        let ats = rows.map { target(m, row: $0, col: i) }
        return { [weak m] v in if let m { for at in ats { if let p = at() { m.edit(row: p.row, col: p.col, value: v) } } } }
    }

    /// The value column `col` has across `rows` (stops at the first difference).
    static func bulkValue(_ m: TableTabModel, rows: [Int], col: Int) -> BulkValue {
        let rows = rows.filter { $0 < m.grid.rows.count }
        return BulkValue.of(rows.map { col < m.grid.rows[$0].count ? m.grid.rows[$0][col] : nil }, defaulted: rows.map { m.isDefault(row: $0, col: col) })
    }

    /// Several rows: the columns whose name, or whose value when every row has the same one, contains the search.
    static func matchingBulk(_ m: TableTabModel, rows: [Int], search: String) -> [Int] {
        let q = search.trimmingCharacters(in: .whitespaces)
        let all = Array(m.grid.columns.indices)
        guard !q.isEmpty, !rows.isEmpty else { return all }
        let opts: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        return all.filter { i in
            if m.grid.columns[i].name.range(of: q, options: opts) != nil { return true }
            if case .same(let v?) = bulkValue(m, rows: rows, col: i), !v.isEmpty { return v.range(of: q, options: opts) != nil }
            return false
        }
    }

    /// The fields `cols` (grid columns) in the panel's order.
    static func ordered(_ m: TableTabModel, _ cols: [Int], _ order: TableSettings.ColumnOrder) -> [Int] {
        // "Table" is the grid as it stands: with columns dragged there (`columnOrder`), the fields follow them.
        if order == .table, let dragged = m.columnOrder, !dragged.isEmpty {
            let name = { (i: Int) in i < m.grid.columns.count ? m.grid.columns[i].name : "" }
            var byName: [String: Int] = [:]
            for i in cols where byName[name(i)] == nil { byName[name(i)] = i }
            let arranged = GridColumns.arranged(dragged, shown: cols.map(name)).compactMap { byName[$0] }
            if arranged.count == cols.count { return arranged }
        }
        return ColumnChoices.ordered(cols, order) { $0 < m.grid.columns.count ? m.grid.columns[$0].name : "" }
    }

    private static let topID = "rowpanel-top"

    /// Where to put the fields back to when the panel is made showing row `r`: kept for that row (by identity) and
    /// the same search; nil otherwise (the top).
    static func keptScroll(_ m: TableTabModel, row r: Int) -> CGFloat? {
        guard let k = m.rowPanelScroll, let id = m.rowID(r), k.row == id, k.search == m.detailSearch else { return nil }
        return k.y
    }

    /// The panel's header block: its title (or the count of rows), the search and the field order, on the chrome
    /// surface; the search field keeps the content's background, as a text field does.
    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: selection.count > 1 ? String(format: L("%d rows selected"), selection.count) : L("Row"))
                .font(.headline)
                .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, selection.count > 1 ? 2 : 6)
            if selection.count > 1 && (!model.queryResult || model.queryEditable) {
                Text("A value typed here is staged for every selected row.")
                    .font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 14).padding(.bottom, 6)
            }
            // A query result: why its rows are read-only, or which of its columns are.
            if let n = model.queryNote {
                Label { Text(verbatim: n) } icon: { Image(systemName: model.queryEditable ? "info.circle" : "lock") }
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 14).padding(.bottom, 6)
            }
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.caption)
                    TextField("", text: $model.detailSearch, prompt: Text("Find a field or value"))
                        .textFieldStyle(.plain).focused($searchFocused)
                        .disabled(!shown)
                        .onExitCommand { model.detailSearch = "" }
                        // Tab: into the first field with a text field (only the live fields have one to tab to).
                        .onKeyPress(keys: [.tab]) { p in
                            guard !p.modifiers.contains(.shift), let first = textFields().first else { return .ignored }
                            live.activate(first, .typeText)
                            return .handled
                        }
                    if !model.detailSearch.isEmpty {
                        Button { model.detailSearch = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.borderless).iconControl(L("Clear the search"))
                    }
                }
                .controlSize(.small)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
                .help("Show only the fields whose name or value contains this text (⌥⌘F)")
                .background {
                    if shown { Button("") { searchFocused = true }.keyboardShortcut("f", modifiers: [.command, .option]).hidden() }
                }
                ColumnOrderPicker(selection: Binding(get: { TablePrefs.value.rowPanelColumnOrder }, set: { v in
                    TablePrefs.update { $0.rowPanelColumnOrder = v }
                }))
                .disabled(!shown)
            }
            .padding(.horizontal, 10).padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .chromeSurface()
    }

    var body: some View {
        let _ = MainStallWatch.count("row panel: panel body")
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if let r = selection.first, selection.count == 1, r < model.grid.rows.count {
                let shown = Self.ordered(model, Self.matching(model, row: r, search: model.detailSearch), order)
                if shown.isEmpty {
                    noMatch
                } else {
                    ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            Color.clear.frame(height: 0).id(Self.topID)
                                .background(EnclosingScrollViewTap { ScrollPerf.rowPanel.follow($0) })
                                .background(ScrollPositionTap(restoreY: Self.keptScroll(model, row: r)) { y in
                                    guard let id = model.rowID(r) else { return }
                                    model.rowPanelScroll = RowPanelScroll(row: id, search: model.detailSearch, y: y)
                                })
                            ForEach(shown, id: \.self) { i in
                                // A lazy child can be rebuilt after the grid changed under it (reload, another page,
                                // fewer columns) with the row and column it was made for: draw nothing then.
                                if i < model.grid.columns.count, r < model.grid.rows.count, i < model.grid.rows[r].count {
                                let c = model.grid.columns[i]
                                let value = model.grid.rows[r][i], isDefault = model.isDefault(row: r, col: i)
                                let editable = model.canEdit(i) && !model.grid.deleted.contains(r)
                                let links = model.grid.outLinks.contains(i) ? model.linkItems(row: r, col: i, direction: .outgoing) : []
                                let incoming = model.grid.inLinks.contains(i) ? model.linkItems(row: r, col: i, direction: .incoming) : []
                                let choices = model.valueChoices(row: r, col: i), isBoolean = model.grid.boolColumns.contains(i)
                                let menu = { [at = Self.target(model, row: r, col: i)] in
                                    at().map { CellValueMenu.items(model, rows: IndexSet(integer: $0.row), col: $0.col) } ?? []
                                }
                                let moment = Self.moment(model, row: r, col: i)
                                let showInGrid = Self.showInGrid(model, row: r, col: i)
                                LiveField(index: i, live: live) {
                                    FieldSummary(name: c.name, type: c.typeName, value: value, isDefault: isDefault, editable: editable,
                                                 links: links, incoming: incoming, choices: choices, isBoolean: isBoolean,
                                                 hasMenu: editable && CellValueMenu.hasItems(model, rows: IndexSet(integer: r), col: i),
                                                 moment: moment, showInGrid: showInGrid,
                                                 heightKey: model.widthKey) { live.activate(i, $0) }
                                } editor: {
                                    FieldEditor(name: c.name, type: c.typeName, value: value, isDefault: isDefault,
                                                row: r, editable: editable, links: links, incoming: incoming, choices: choices, isBoolean: isBoolean,
                                                onChoose: { [at = Self.target(model, row: r, col: i)] ch in
                                                    if let p = at() { model.choose(row: p.row, col: p.col, ch) }
                                                }, heightKey: model.widthKey, menu: menu, moment: moment, showInGrid: showInGrid,
                                                onChange: Self.commit(model, row: r, col: i),
                                                index: i, focus: $fieldFocus, activation: live.activation?.index == i ? live.activation?.kind : nil,
                                                onActivated: { live.activationDone(i) }, onTab: { tab(from: i, back: $0) },
                                                onDraft: { live.setDraft(i, $0) }, onBusy: { live.setBusy(i, $0) })
                                }
                                }
                            }
                        }
                        .padding(14)
                    }
                    // The panel starts at the top for each row; no field stays live from the previous row. A field
                    // made live keeps its editor from row to row while it is (each editor takes its new row's value
                    // when the row changes, `FieldEditor.row`, so text typed and not staged in the previous row never
                    // lands in this one).
                    .onChange(of: r) { _, _ in proxy.scrollTo(Self.topID, anchor: .top); live.reset() }
                    .onChange(of: live.focusRequest) { _, _ in reveal(proxy) }
                    }
                }
                if !model.links(row: r, col: nil, direction: .incoming).isEmpty {
                    ReferencedBySection(model: model, row: r)
                }
            } else if selection.count > 1 {
                let rows = Self.bulkRows(model, selection)
                let selectionToken = selection.hashValue
                let shown = Self.ordered(model, Self.matchingBulk(model, rows: rows.shown, search: model.detailSearch), order)
                if shown.isEmpty {
                    noMatch
                } else {
                    ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            Color.clear.frame(height: 0)
                                .background(EnclosingScrollViewTap { ScrollPerf.rowPanel.follow($0) })
                            ForEach(shown, id: \.self) { i in
                                // Same guard as the single row: stale rows or columns draw nothing.
                                if i < model.grid.columns.count, rows.shown.allSatisfy({ $0 < model.grid.rows.count }),
                                   rows.editable.allSatisfy({ $0 < model.grid.rows.count }) {
                                let c = model.grid.columns[i]
                                let bv = Self.bulkValue(model, rows: rows.shown, col: i)
                                let editable = model.canEdit(i) && !rows.editable.isEmpty
                                let choices = rows.editable.first.flatMap { model.valueChoices(row: $0, col: i) }, isBoolean = model.grid.boolColumns.contains(i)
                                let menu = { [ats = rows.editable.map { Self.target(model, row: $0, col: i) }] in
                                    let ps = ats.compactMap { $0() }
                                    return ps.first.map { CellValueMenu.items(model, rows: IndexSet(ps.map(\.row)), col: $0.col) } ?? []
                                }
                                LiveField(index: i, live: live) {
                                    FieldSummary(name: c.name, type: c.typeName, value: bv.cell, isDefault: bv == .allDefault, mixed: bv == .mixed,
                                                 editable: editable, choices: choices, isBoolean: isBoolean,
                                                 hasMenu: editable && CellValueMenu.hasItems(model, rows: IndexSet(rows.editable), col: i),
                                                 heightKey: model.widthKey) { live.activate(i, $0) }
                                } editor: {
                                    FieldEditor(name: c.name, type: c.typeName, value: bv.cell, isDefault: bv == .allDefault, mixed: bv == .mixed,
                                                row: selectionToken, editable: editable, choices: choices, isBoolean: isBoolean,
                                                onChoose: { [ats = rows.editable.map { Self.target(model, row: $0, col: i) }] ch in
                                                    for at in ats { if let p = at() { model.choose(row: p.row, col: p.col, ch) } }
                                                }, heightKey: model.widthKey, menu: menu, onChange: Self.commit(model, rows: rows.editable, col: i),
                                                index: i, focus: $fieldFocus, activation: live.activation?.index == i ? live.activation?.kind : nil,
                                                onActivated: { live.activationDone(i) }, onTab: { tab(from: i, back: $0) },
                                                onDraft: { live.setDraft(i, $0) }, onBusy: { live.setBusy(i, $0) })
                                }
                                }
                            }
                        }
                        .padding(14)
                    }
                    // Another set of rows resets each field to its value (`FieldEditor.row`), dropping text typed and
                    // not staged; no field stays live from the previous set.
                    .onChange(of: selectionToken) { _, _ in live.reset() }
                    .onChange(of: live.focusRequest) { _, _ in reveal(proxy) }
                    }
                }
            } else {
                Spacer()
                Text("Select a row to see all its fields").font(.callout).foregroundStyle(.tertiary)
                    .multilineTextAlignment(.center).padding().frame(maxWidth: .infinity)
                Spacer()
            }
        }
        .onChange(of: model.detailSearchFocus) { _, _ in searchFocused = true }
        // Another tab's panel may have changed the setting since this one was made.
        .onChange(of: fieldFocus) { _, f in if let f { live.pinned = f } }
        // Hidden: the rows shown stay, no field stays live (no editor, no focus in a hidden panel).
        .onChange(of: shown) { _, s in
            if !s { frozen = model.selection; live.reset(); fieldFocus = nil; searchFocused = false }
        }
    }

    /// The columns shown with a text field, in the panel's order (Tab goes from one to the next).
    private func textFields() -> [Int] {
        if let r = selection.first, selection.count == 1, r < model.grid.rows.count {
            let deleted = model.grid.deleted.contains(r)
            return Self.ordered(model, Self.matching(model, row: r, search: model.detailSearch), order).filter { i in
                i < model.grid.rows[r].count && FieldEditor.showsTextField(type: model.grid.columns[i].typeName, value: model.grid.rows[r][i],
                    isDefault: model.isDefault(row: r, col: i), mixed: false, editable: model.canEdit(i) && !deleted, choices: model.valueChoices(row: r, col: i))
            }
        }
        guard selection.count > 1 else { return [] }
        let rows = Self.bulkRows(model, selection)
        return Self.ordered(model, Self.matchingBulk(model, rows: rows.shown, search: model.detailSearch), order).filter { i in
            let bv = Self.bulkValue(model, rows: rows.shown, col: i)
            return FieldEditor.showsTextField(type: model.grid.columns[i].typeName, value: bv.cell, isDefault: bv == .allDefault, mixed: bv == .mixed,
                                              editable: model.canEdit(i) && !rows.editable.isEmpty, choices: rows.editable.first.flatMap { model.valueChoices(row: $0, col: i) })
        }
    }

    /// Tab (back: Shift-Tab) from field `i`: the next field with a text field gets its editor and the focus. False at
    /// either end (the window's own key loop goes on from there).
    private func tab(from i: Int, back: Bool) -> Bool {
        let fields = textFields()
        let next: Int?
        if let p = fields.firstIndex(of: i) {
            next = back ? (p > 0 ? fields[p - 1] : nil) : (p + 1 < fields.count ? fields[p + 1] : nil)
        } else {
            next = nil
        }
        guard let next else { return false }
        live.activate(next, .typeText)
        return true
    }

    /// A field asked for (`RowPanelLive.activate`) brought into view, and focused when it is a text.
    private func reveal(_ proxy: ScrollViewProxy) {
        guard let t = live.focusTarget else { return }
        proxy.scrollTo(t.index)
        if t.text { DispatchQueue.main.async { fieldFocus = t.index } }
    }

    private var noMatch: some View {
        VStack {
            Spacer()
            Text(verbatim: String(format: L("No field matches “%@”."), model.detailSearch.trimmingCharacters(in: .whitespaces)))
                .font(.callout).foregroundStyle(.tertiary).multilineTextAlignment(.center).padding().frame(maxWidth: .infinity)
            Spacer()
        }
    }
}

extension BulkValue {
    /// The value a field shows: the common one, or nil (a NULL badge, or nothing when mixed or DEFAULT).
    var cell: Cell {
        if case .same(let v) = self { return v }
        return nil
    }
}

/// The Row panel's "Referenced by" list: each foreign key that points at this row, with how many rows it finds (read
/// after a short pause, one key at a time; a new row, the panel closing or another row stops it).
struct ReferencedBySection: View {
    @Bindable var model: TableTabModel
    let row: Int

    var body: some View {
        let _ = MainStallWatch.count("row panel: referenced-by body")
        let ls = model.links(row: row, col: nil, direction: .incoming)
        let key = "\(row)|" + ls.map { TableTabModel.referenceKey($0.filter, $0.fk) }.joined(separator: "|")
        VStack(alignment: .leading, spacing: 0) {
            Divider()
            HStack(spacing: 6) {
                Image(systemName: GridCell.inSymbol).foregroundStyle(.teal)
                Text("Referenced by").font(.headline)
                Spacer()
            }
            .padding(.horizontal, 14).padding(.top, 8).padding(.bottom, 4)
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(ls.enumerated()), id: \.element.fk.id) { _, l in
                        Button { model.follow?(l.filter) } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(verbatim: ForeignKey.describe(l.fk.table, l.fk.columns)).font(.callout).lineLimit(1).truncationMode(.middle)
                                    if !l.fk.name.isEmpty {
                                        Text(verbatim: l.fk.name).font(.caption).foregroundStyle(.tertiary).lineLimit(1).truncationMode(.middle)
                                    }
                                }
                                Spacer(minLength: 4)
                                count(TableTabModel.referenceKey(l.filter, l.fk))
                                Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                            }
                            .padding(.horizontal, 6).padding(.vertical, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(String(format: L("Open %@ filtered to the rows that reference this one"), l.fk.table.id))
                    }
                }
                .padding(.horizontal, 8).padding(.bottom, 8)
            }
            .frame(maxHeight: 160)
            .fixedSize(horizontal: false, vertical: true)
        }
        .task(id: key) { await model.countReferences(row: row) }
    }

    @ViewBuilder private func count(_ key: String) -> some View {
        switch model.referenceCounts[key] {
        // Drawn by SwiftUI, not an AppKit spinner: a spinner added and taken away again at every row (each count is
        // read for each row) made the window go over all of its views for its drag regions twice a click.
        case .loading?:
            Text(verbatim: "…").font(.callout).foregroundStyle(.tertiary).accessibilityLabel(L("counting…"))
        case .count(let n, let capped)?:
            let shown = Text(verbatim: capped ? "\(n)+" : "\(n)").font(.callout.monospacedDigit()).foregroundStyle(n == 0 ? .tertiary : .secondary)
            if capped { shown.help(String(format: L("At least %d rows (counting stops there)"), n)) } else { shown }
        case .failed(let e)?: Text(verbatim: "—").foregroundStyle(.tertiary).help(e)
        case nil: EmptyView()
        }
    }
}

/// One field of the row detail: its value, and a menu of special values (NULL, DEFAULT, empty string, JSON
/// re-spacing). NULL, DEFAULT and the empty string each show as their own badge. With several rows selected, a field
/// whose rows differ is `mixed`: empty, with "Multiple values" as placeholder; Return with nothing typed changes
/// nothing (Set Empty String in the menu sets the empty string).
struct FieldEditor: View {
    let name: String
    let type: String
    let value: Cell
    var isDefault = false
    var mixed = false
    /// The row shown (single-row panel): another row resets the field to its value, even an equal one, dropping text
    /// typed and not staged.
    var row: Int? = nil
    let editable: Bool
    /// The column's foreign keys from this row, and the keys of other tables pointing at its value: the grid's marks
    /// beside the value menu (`FieldLinkMarks`).
    var links: [GridMenuItem] = []
    var incoming: [GridMenuItem] = []
    /// An enum's or a boolean's value list (`ValueChoices`): the field is a dropdown of it instead of free text.
    var choices: [ValueChoice]? = nil
    var isBoolean = false
    var onChoose: (ValueChoice) -> Void = { _ in }
    /// Where a tall field's height is kept (`ColumnWidths`, under this key and the column's name); nil: not kept.
    var heightKey: String? = nil
    var menu: () -> [GridMenuItem] = { [] }
    /// The value as a date: a clock before the menu shows its card (`DateHintMark`).
    var moment: DateHint.Moment? = nil
    /// Show in Grid, first in the menu; nil: not offered (several rows shown).
    var showInGrid: (() -> Void)? = nil
    let onChange: (Cell) -> Void
    /// The panel's focus (`RowDetail`): the text field takes it as `index`.
    var index = 0
    var focus: FocusState<Int?>.Binding? = nil
    /// What the field does first when it was made live from its summary (`RowPanelLive`), and its report that it did.
    var activation: FieldActivation? = nil
    var onActivated: () -> Void = {}
    /// Tab (false) or Shift-Tab (true) in the text field: true when the panel moved to another field.
    var onTab: (Bool) -> Bool = { _ in false }
    /// Typed text not staged (true) or none; the value list open or closed: the panel keeps the field live meanwhile.
    var onDraft: (Bool) -> Void = { _ in }
    var onBusy: (Bool) -> Void = { _ in }
    @State private var choosing = false
    @State private var text = ""
    @State private var typing = false
    /// Screenshot mode: the field whose value menu is drawn open (a menu is a window of its own that a window picture
    /// does not hold, so its items are drawn in place, from the same list the menu shows).
    static var screenshotMenu: String?
    /// The name line's height, the same in the summary (`FieldSummary`).
    static let headerHeight: CGFloat = 20
    /// The value menu's width, the same in the summary: the marks left of it stay put when a field goes live.
    static let menuWidth: CGFloat = 22
    /// The value menu's mark, the same in the summary.
    static var menuMark: some View { Image(systemName: "ellipsis.circle").foregroundStyle(.secondary) }
    /// The text field's height at most: 8 lines as AppKit sets them, and the field's insets (measured: SwiftUI's
    /// rounded field stops there at every size of the code font).
    static var textCap: CGFloat {
        let font = Theme.nsTableMono
        if let c = cap, c.font == font { return c.height }
        let h = 8 * NSLayoutManager().defaultLineHeight(for: font) + 8
        cap = (font, h)
        return h
    }
    @MainActor private static var cap: (font: NSFont, height: CGFloat)?

    /// Whether a field shows its text field (Tab goes from one to the next of these).
    static func showsTextField(type: String, value: Cell, isDefault: Bool, mixed: Bool, editable: Bool, choices: [ValueChoice]?) -> Bool {
        guard editable else { return false }
        if let choices, !choices.isEmpty { return false }
        if (isDefault || value == nil) && !mixed { return false }
        return mixed || !TallValueField.wants(type: type, value: value)
    }

    var body: some View {
        let _ = MainStallWatch.count("row panel: field body")
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: name).font(.callout.weight(.medium))
                Text(verbatim: type).font(.caption).foregroundStyle(.tertiary)
                Spacer()
                FieldLinkMarks(outgoing: links, incoming: incoming)
                if let moment { DateHintMark(moment: moment) }
                do {
                    let values = editable ? menu() : []
                    let items = (showInGrid.map { [GridMenuItem(title: L("Show in Grid"), action: $0)] } ?? [])
                        + (showInGrid != nil && !values.isEmpty ? [.separator] : []) + values
                    if !items.isEmpty {
                        // A plain button that pops the menu up, drawn as the summary draws the mark (a SwiftUI Menu
                        // draws its own darker glyph: the mark changed under the pointer as the field went live).
                        Button { FieldLinkMarks.popUp(items) } label: { Self.menuMark }
                        .buttonStyle(.plain)
                        .frame(width: Self.menuWidth)
                        .iconControl(String(format: L("Values for %@"), name))
                        .overlay(alignment: .topTrailing) {
                            if Self.screenshotMenu == name { MenuPicture(items: items).offset(y: 20).fixedSize() }
                        }
                    }
                }
            }
            .frame(height: Self.headerHeight)
            if let choices, editable, !choices.isEmpty {
                choiceField(choices)
            } else if (isDefault || value == nil) && !typing && !mixed {
                // A click on the badge starts typing a value in its place.
                SpecialValueBadge(kind: isDefault ? .defaultValue : .null)
                    .contentShape(Rectangle())
                    .onTapGesture { if editable { typeOverBadge() } }
                    .help(editable ? L("Click to type a value") : "")
            } else if !mixed, TallValueField.wants(type: type, value: value) {
                TallValueField(text: $text, json: TallValueField.isJSON(type: type, value: value), editable: editable,
                               heightKey: heightKey, column: name) {
                    if text != (value ?? "") || value == nil { onChange(text) }
                }
            } else if !editable {
                // Read-only (a query's or Global SQL's result, a read-only table): the value as text that can be
                // selected and copied, where a disabled text field would let nothing be selected.
                FieldSummary.textBox(value: value, mixed: mixed, editable: false, selectable: true)
            } else {
                TextField("", text: $text, prompt: Text(verbatim: mixed ? L("Multiple values") : (value == "" ? L("empty string") : "")), axis: .vertical)
                    .font(Theme.tableMono)
                    .lineLimit(1...8)
                    // Drawn as the summary's box (`FieldSummary.textBox`): a field does not change under the pointer
                    // as it goes live; the focus shows as an accent edge.
                    .textFieldStyle(.plain)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 5).padding(.vertical, 4)
                    .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
                    .overlay {
                        let on = focus.map { $0.wrappedValue == index } ?? false
                        RoundedRectangle(cornerRadius: 5).stroke(on ? Color.accentColor : Color.primary.opacity(0.18), lineWidth: on ? 2 : 1)
                    }
                    .disabled(!editable)
                    .modifier(OptionalFocus(focus: focus, index: index))
                    .onKeyPress(keys: [.tab]) { p in onTab(p.modifiers.contains(.shift)) ? .handled : .ignored }
                    .onSubmit {
                        if mixed && text.isEmpty { return }
                        onChange(text)
                    }
            }
        }
        .zIndex(Self.screenshotMenu == name ? 1 : 0)
        .onAppear { sync(); activate() }
        .onChange(of: activation) { _, _ in activate() }
        .onChange(of: value) { _, _ in sync() }
        .onChange(of: row) { _, _ in sync(); choosing = false }
        .onChange(of: isDefault) { _, _ in sync() }
        .onChange(of: mixed) { _, _ in sync() }
        .onChange(of: text) { _, t in onDraft(t != (mixed ? "" : (value ?? ""))) }
        .onChange(of: choosing) { _, c in onBusy(c) }
    }

    /// Typing a value in place of the NULL or DEFAULT badge: the text field, empty and focused.
    private func typeOverBadge() {
        text = ""; typing = true
        if let focus { DispatchQueue.main.async { focus.wrappedValue = index } }
    }

    /// The activation the panel asked for, once.
    private func activate() {
        guard let a = activation else { return }
        switch a {
        case .typeOverBadge: if editable { typeOverBadge() }
        case .openChoices: if editable, !(choices ?? []).isEmpty, !isBoolean { choosing = true }
        case .typeText: if let focus { DispatchQueue.main.async { focus.wrappedValue = index } }
        case .look: break
        }
        onActivated()
    }

    /// What the dropdown shows: TRUE / FALSE for a boolean, the value, NULL, DEFAULT, or "Multiple values".
    static func choiceTitle(value: Cell, isDefault: Bool, mixed: Bool, isBoolean: Bool) -> String {
        if mixed { return L("Multiple values") }
        if isDefault { return "DEFAULT" }
        guard let v = value else { return "NULL" }
        return isBoolean ? (BoolColumn.display(v) ?? v) : v
    }

    private var choiceTitle: String { Self.choiceTitle(value: value, isDefault: isDefault, mixed: mixed, isBoolean: isBoolean) }

    /// The value list's button as drawn (the field's and the summary's).
    static func choiceLabel(title: String, value: Cell, isDefault: Bool, mixed: Bool) -> some View {
        HStack(spacing: 6) {
            Text(verbatim: title)
                .font(value == nil || isDefault || mixed ? Theme.tableMono.italic() : Theme.tableMono)
                .foregroundStyle(isDefault ? Color.purple : (value == nil || mixed) ? Color.secondary : Color.primary)
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            Image(systemName: "chevron.up.chevron.down").font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
        }
        .padding(.horizontal, 7).padding(.vertical, 4)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
        .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.18)))
        .contentShape(Rectangle())
    }

    @ViewBuilder private func choiceField(_ choices: [ValueChoice]) -> some View {
        let label = Self.choiceLabel(title: choiceTitle, value: value, isDefault: isDefault, mixed: mixed)
        if isBoolean {
            Menu {
                ForEach(Array(choices.enumerated()), id: \.element.id) { i, ch in
                    if i > 0, ch.kind != .value, choices[i - 1].kind == .value { Divider() }
                    Button(ch.title) { onChoose(ch) }
                }
            } label: { label }
            .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
            .accessibilityLabel(Text(verbatim: name))
            .accessibilityValue(Text(verbatim: choiceTitle))
        } else {
            Button { choosing = true } label: { label }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(verbatim: name))
                .accessibilityValue(Text(verbatim: choiceTitle))
                .help(L("Choose a value"))
                .appPopover(isPresented: $choosing, arrowEdge: .bottom) {
                    ChoiceListView(choices: choices, current: mixed ? "\u{0}" : value, currentIsDefault: isDefault) { ch in
                        choosing = false
                        onChoose(ch)
                    }
                }
        }
    }

    private func sync() { text = mixed ? "" : (value ?? ""); typing = false }
}

/// A Row panel field for JSON and long text: the code editor (JSON coloured with the value palette), Format / Compact
/// for valid JSON (invalid JSON is shown as it is, with a notice, and never re-spaced), and a grip at the bottom edge
/// that makes it taller, up to the height of its content; that height is kept per column. The value is staged when
/// the field loses the focus or on ⌘↩.
struct TallValueField: View {
    @Binding var text: String
    let json: Bool
    let editable: Bool
    var heightKey: String?
    let column: String
    let commit: () -> Void
    @State private var height: CGFloat = 0
    @State private var content: CGFloat = 0
    @State private var dragStart: CGFloat?
    @State private var hovering = false
    static let minHeight: CGFloat = 46
    /// The height a field starts at when none is kept: its content, up to this.
    static let startHeight: CGFloat = 150

    /// JSON columns, a JSON document in any text column, and text over 120 characters or with a line break.
    static func wants(type: String, value: Cell) -> Bool {
        isJSON(type: type, value: value) || (value.map { $0.count > 120 || $0.contains("\n") } ?? false)
    }

    static func isJSON(type: String, value: Cell) -> Bool {
        type.lowercased().contains("json") || (value.map { JSONFormat.isDocument($0) } ?? false)
    }

    /// Kept height, else the start height; never under the minimum, never over the content (once it is known).
    static func height(kept: CGFloat?, content: CGFloat) -> CGFloat {
        let wanted = kept ?? startHeight
        return max(minHeight, content > 0 ? min(wanted, max(content, minHeight)) : wanted)
    }

    /// The JSON bar's height (Format, Compact, the notice), the same in the summary.
    static let barHeight: CGFloat = 20

    /// The content heights the editor measured, per column and text: the summary of a field and its editor made
    /// again later start at the height the editor settled on.
    @MainActor private static var contentHeights: [String: CGFloat] = [:]
    /// Per font too: a height measured in one font is wrong in another (the tables' font changed in Settings).
    @MainActor private static func contentKey(_ column: String, _ text: String) -> String {
        let f = Theme.nsTableMono
        return "\(column)\u{1}\(f.fontName)\u{1}\(f.pointSize)\u{1}\(text.utf16.count)\u{1}\(text.hashValue)"
    }

    /// The height a field of `text` is shown at, editor or summary.
    @MainActor static func shownHeight(text: String, heightKey: String?, column: String) -> CGFloat {
        let kept = heightKey.flatMap { ColumnWidths.width("rowpanel|" + $0, column) }
        return height(kept: kept, content: contentHeights[contentKey(column, text)] ?? 0)
    }

    private var valid: Bool { JSONFormat.isDocument(text) || SQLValue.isJSON(text.trimmingCharacters(in: .whitespacesAndNewlines)) }
    private var key: String? { heightKey.map { "rowpanel|" + $0 } }

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            if json {
                HStack(spacing: 6) {
                    if !valid && !text.isEmpty {
                        Label("Not valid JSON: shown as it is", systemImage: "exclamationmark.triangle")
                            .font(.caption).foregroundStyle(.secondary).labelStyle(.titleAndIcon)
                    }
                    Spacer()
                    Button("Format") { text = JSONFormat.pretty(text); commit() }
                        .controlSize(.small).disabled(!editable || !JSONFormat.isDocument(text))
                        .help(L("Pretty-print: one member per line, indented"))
                    Button("Compact") { text = JSONFormat.minify(text); commit() }
                        .controlSize(.small).disabled(!editable || !JSONFormat.isDocument(text))
                        .help(L("Compact: no spaces or line breaks between members"))
                }
                .frame(height: Self.barHeight)
            }
            CodeEditor(text: $text, language: json ? .json : .plain, editable: editable, onRun: commit,
                       onEndEditing: commit, onContentHeight: { h in
                           content = h
                           Self.contentHeights[Self.contentKey(column, text)] = h
                           height = Self.height(kept: key.flatMap { ColumnWidths.width($0, column) }, content: h)
                       }, fontRole: .table)
                .frame(height: max(Self.minHeight, height == 0 ? Self.shownHeight(text: text, heightKey: heightKey, column: column) : height))
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.primary.opacity(0.18)))
            // The bottom edge: drag to make the field taller (up to its content) or shorter.
            Capsule().fill(Color.primary.opacity(hovering || dragStart != nil ? 0.35 : 0.15)).frame(width: 34, height: 4)
                .frame(maxWidth: .infinity).frame(height: 8).contentShape(Rectangle())
                .onHover { inside in
                    guard inside != hovering else { return }
                    hovering = inside
                    if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
                }
                .onDisappear { if hovering { NSCursor.pop(); hovering = false } }
                .gesture(DragGesture(minimumDistance: 1).onChanged { g in
                    let start = dragStart ?? height
                    dragStart = start
                    height = min(max(Self.minHeight, start + g.translation.height), max(content, Self.minHeight))
                }.onEnded { _ in
                    dragStart = nil
                    if let key { ColumnWidths.set(key, column, height, persist: true) }
                })
                .help(L("Drag to make the field taller or shorter"))
        }
    }
}

/// Screenshot mode only: a menu's items drawn as the open menu looks.
struct MenuPicture: View {
    let items: [GridMenuItem]
    /// The item drawn highlighted (by title); nil: the first that can be chosen.
    var highlight: String? = nil
    private var highlighted: Int {
        if let h = highlight, let i = items.firstIndex(where: { $0.title == h }) { return i }
        return items.firstIndex { !$0.isHeader && !$0.title.isEmpty } ?? 0
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.offset) { i, it in
                if it.title.isEmpty {
                    Rectangle().fill(Color.primary.opacity(0.15)).frame(height: 1).padding(.vertical, 4).padding(.horizontal, 10)
                } else if it.isHeader {
                    Text(verbatim: it.title).font(.system(size: 12, weight: .semibold)).foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.vertical, 3)
                } else {
                    Text(verbatim: it.title).font(.system(size: 13))
                        .foregroundStyle(it.enabled ? Color.primary : Color.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10).padding(.vertical, 3)
                        .background(i == highlighted ? Color.paletteSelection : Color.clear, in: RoundedRectangle(cornerRadius: 4))
                }
            }
        }
        .padding(5)
        .frame(minWidth: 190)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.15)))
        .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
    }
}

/// NULL, DEFAULT and empty string as the grid and the row detail show them.
struct SpecialValueBadge: View {
    enum Kind { case null, defaultValue }
    let kind: Kind

    var body: some View {
        Text(verbatim: kind == .null ? "NULL" : "DEFAULT").font(Theme.tableMono).italic()
            .foregroundStyle(kind == .null ? Color.secondary : Color.purple)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(5).background((kind == .null ? Color.primary : Color.purple).opacity(0.06), in: RoundedRectangle(cornerRadius: 5))
    }
}

private struct OpenAPIParameters: View {
    @Bindable var model: TableTabModel

    var body: some View {
        HStack {
            ScrollView(.horizontal) {
                HStack {
                    Text(verbatim: model.openAPIPath).font(.system(.caption, design: .monospaced))
                    ForEach(model.openAPIFields, id: \.id) { field in
                        Text(verbatim: field.name + (field.required ? " *" : ""))
                            .help(field.location + " · " + field.type)
                        TextField("", text: Binding(get: { model.openAPIValues[field.id] ?? "" }, set: { model.openAPIValues[field.id] = $0 }), prompt: Text(verbatim: field.type))
                            .frame(width: 120).textFieldStyle(.roundedBorder)
                            .accessibilityLabel(Text(verbatim: field.id))
                            .onSubmit { model.userReload(keepPage: false) }
                    }
                }
            }
            // The HTTP method, the same in every language.
            Button { model.userReload(keepPage: false) } label: { Text(verbatim: "GET") }.disabled(model.loading)
        }
        .padding(8)
    }
}

extension TableTabModel {
    /// Whether the page is not the whole table (or the whole filter's result).
    var pageIsPart: Bool {
        offset > 0 || hasNextPage || (total.map { $0 > grid.rows.count } ?? false)
    }

    /// The statement that reads every row the table shows page by page (its filter kept), when the page is not all
    /// of them and the table is read with SQL: its Pivot and Chart are then worked out by the server. Nil: by the page's rows.
    var summarySource: String? {
        guard pageIsPart, api == nil, !isOpenAPI, session.sql != nil else { return nil }
        let filter = applied?.sql.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return "SELECT * FROM " + dialect.qualified(table) + (filter.isEmpty ? "" : " WHERE " + filter)
    }

    func summaryRemote(_ statement: String) -> SummaryRemote {
        let d = driver, session = session
        return SummaryRemote(id: statement) { spec, dated in
            try await session.perform(origin: .user) {
                try SummarySQL.make(statement: statement, spec: spec, dated: dated, dialect: d.dialect) { try d.query($0).rows }
            }
        }
    }
}
