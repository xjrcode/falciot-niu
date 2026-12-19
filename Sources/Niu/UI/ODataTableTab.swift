import FalciotBusinessCentral
import SwiftUI

/// A table of an API connection (Business Central): an entity set of one company, read with OData's own query options
/// and paged as the server pages it (MECHANICS.md, "Business Central"). No SQL is written: the filter is an OData
/// `$filter`, the order an `$orderby`, the columns a `$select`; the first page is read when the tab opens, the next ones
/// on "Load More" (one) or "Load All" (every one, cancellable), following `@odata.nextLink`.
@Observable @MainActor
final class ODataTableModel {
    let session: DBSession
    let driver: BusinessCentralDriver
    /// The API family (the space's database).
    let database: String
    /// The company: the space's schema (the tab follows the sidebar's company picker).
    var company: String?
    let table: String

    var filter = ""
    var orderBy = ""
    var expand = ""
    /// The columns asked for (`$select`); empty: every one.
    var selected: [String] = []
    /// The entity's columns, from `$metadata`.
    private(set) var entityColumns: [ColumnDef] = []
    /// The navigation properties (`$expand` choices).
    private(set) var navigations: [String] = []

    private(set) var columns: [ColumnInfo] = []
    private(set) var rows: [[Cell]] = []
    private(set) var etags: [String?] = []
    private(set) var pages = 0
    private(set) var next: URL?
    private(set) var firstURL: URL?
    private(set) var lastURL: URL?
    private var seen: Set<URL> = []
    private(set) var loading = false
    private(set) var loadingAll = false
    var error: String?
    private(set) var gridVersion = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    /// Which read is the current one: a cancelled read that ends late leaves `loading` alone.
    @ObservationIgnored private var run = 0

    init(session: DBSession, driver: BusinessCentralDriver, database: String, company: String?, table: String) {
        self.session = session
        self.driver = driver
        self.database = database
        self.company = company
        self.table = table
    }

    /// The query options as they are now (a field the person cleared is left out).
    var query: OData.Query {
        OData.Query(select: selected, filter: filter,
                    orderBy: Self.orders(orderBy),
                    expand: expand.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
    }

    /// `number desc, displayName` → the order items. Pure: tested.
    nonisolated static func orders(_ text: String) -> [OData.Order] {
        text.split(separator: ",").compactMap { part in
            let words = part.split(separator: " ").map(String.init).filter { !$0.isEmpty }
            guard let name = words.first else { return nil }
            return OData.Order(name, descending: words.dropFirst().first?.lowercased() == "desc")
        }
    }

    /// Reads the columns once, then the first page.
    func open() {
        guard entityColumns.isEmpty else { reload(); return }
        let d = driver, db = database, t = table
        loading = true
        Task {
            do {
                let (cols, navs) = try await session.perform(origin: .app) { () throws -> ([ColumnDef], [String]) in
                    let e = try d.entity(db, t)
                    return (try d.columns(db, t), e.type.navigation.map(\.name))
                }
                entityColumns = cols
                navigations = navs
            } catch { self.error = error.localizedDescription }
            loading = false
            reload()
        }
    }

    /// The first page again, with the options as they are now.
    func reload() {
        cancel()
        let d = driver, db = database, t = table, q = query, schema = company
        loading = true
        error = nil
        run += 1
        let mine = run
        task = Task {
            defer { if run == mine { loading = false } }
            do {
                let page = try await session.perform(origin: .user) { () throws -> BusinessCentralDriver.Page in
                    try d.read(db, company: try d.company(named: schema), table: t, query: q)
                }
                guard !Task.isCancelled else { return }
                columns = page.columns
                rows = page.rows
                etags = page.etags
                next = page.next
                firstURL = page.url
                lastURL = page.url
                seen = [page.url]
                pages = 1
                gridVersion += 1
            } catch {
                if !Task.isCancelled { self.error = error.localizedDescription }
            }
        }
    }

    /// The next page, added under the rows.
    func loadMore() {
        guard !loading else { return }
        loading = true
        run += 1
        let mine = run
        task = Task {
            defer { if run == mine { loading = false } }
            _ = await readNext()
        }
    }

    /// Every page left, until there is no next link, Cancel, or an error (the rows read stay).
    func loadAll() {
        guard !loading else { return }
        loading = true
        loadingAll = true
        run += 1
        let mine = run
        task = Task {
            defer { if run == mine { loading = false; loadingAll = false } }
            while next != nil, !Task.isCancelled {
                guard await readNext() else { break }
            }
        }
    }

    /// Reads the page `next` names and appends it. False when it failed or there was none.
    private func readNext() async -> Bool {
        guard let link = next, let first = firstURL, let previous = lastURL else { return false }
        let d = driver, db = database, t = table, s = seen
        do {
            let page = try await session.perform(origin: .user) { () throws -> BusinessCentralDriver.Page in
                try d.next(link, previous: previous, first: first, seen: s, database: db, table: t)
            }
            guard !Task.isCancelled else { return false }
            seen.insert(page.url)
            append(page)
            return true
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
            return false
        }
    }

    /// Adds a page under the rows.
    func append(_ page: BusinessCentralDriver.Page) {
        (columns, rows) = Self.merged(columns, rows, page)
        etags += page.etags
        next = page.next
        lastURL = page.url
        pages += 1
        gridVersion += 1
    }

    /// The rows so far with a page under them. A page that brings another key (an expanded relation present only
    /// there) widens the grid: earlier rows are empty in the new columns, and the page's rows take the grid's order.
    /// Pure: tested.
    nonisolated static func merged(_ columns: [ColumnInfo], _ rows: [[Cell]], _ page: BusinessCentralDriver.Page) -> ([ColumnInfo], [[Cell]]) {
        BusinessCentralDriver.merged(columns, rows, page.columns, page.rows)
    }

    func cancel() {
        task?.cancel()
        task = nil
        run += 1
        loading = false
        loadingAll = false
    }

    /// A click on a column's header: the server sorts by it (and reads the first page again).
    func sort(column: Int, ascending: Bool) {
        guard column < columns.count else { return }
        orderBy = columns[column].name + (ascending ? "" : " desc")
        reload()
    }

    func toggleSelected(_ name: String) {
        if let i = selected.firstIndex(of: name) { selected.remove(at: i) } else {
            // Kept in the entity's order.
            let order = entityColumns.map(\.name)
            let chosen = Set(selected + [name])
            selected = order.filter { chosen.contains($0) }
        }
    }

    var numberColumns: Set<Int> {
        let numeric: Set<String> = ["Int16", "Int32", "Int64", "Byte", "SByte", "Decimal", "Double", "Single"]
        return Set(columns.indices.filter { numeric.contains(columns[$0].typeName) })
    }
}

struct ODataTableView: View {
    @Bindable var model: ODataTableModel

    var body: some View {
        VStack(spacing: 0) {
            optionsBar
            Divider()
            if let e = model.error { ErrorBanner(text: e) { model.error = nil }; Divider() }
            DataGrid(data: GridData(columns: model.columns, rows: model.rows, version: model.gridVersion, numberColumns: model.numberColumns),
                     callbacks: GridCallbacks(onSort: { c, asc in model.sort(column: c, ascending: asc) }))
                .overlay {
                    if model.loading && model.rows.isEmpty { ProgressView().controlSize(.small) }
                }
            Divider()
            footer
        }
        .task { if model.pages == 0 && !model.loading { model.open() } }
    }

    private var optionsBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                option("$filter", text: $model.filter, prompt: "displayName eq 'Example' and balance gt 0")
                Button { model.reload() } label: { Label("Run", systemImage: "play.fill") }
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Read the first page with these options (⌘Return)")
            }
            HStack(spacing: 8) {
                option("$orderby", text: $model.orderBy, prompt: "number desc")
                option("$expand", text: $model.expand, prompt: model.navigations.prefix(2).joined(separator: ","))
                selectMenu
            }
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
    }

    private func option(_ name: String, text: Binding<String>, prompt: String) -> some View {
        HStack(spacing: 5) {
            Text(verbatim: name).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
            TextField("", text: text, prompt: Text(verbatim: prompt))
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                .onSubmit { model.reload() }
        }
    }

    private var selectMenu: some View {
        Menu {
            Button("Every Column") { model.selected = [] }
            Divider()
            ForEach(model.entityColumns) { c in
                Toggle(isOn: Binding(get: { model.selected.contains(c.name) }, set: { _ in model.toggleSelected(c.name) })) {
                    Text(verbatim: c.name + (c.isPrimaryKey ? " · " + L("key") : ""))
                }
            }
        } label: {
            Text(verbatim: "$select" + (model.selected.isEmpty ? "" : " (\(model.selected.count))"))
        }
        .fixedSize()
        .help("The columns to read (none ticked: every one)")
    }

    private var footer: some View {
        HStack(spacing: 10) {
            Text(verbatim: String(format: L("%d rows"), model.rows.count) + (model.pages > 1 ? " · " + String(format: L("%d pages"), model.pages) : ""))
                .foregroundStyle(.secondary).monospacedDigit()
            if model.next != nil { Text("More on the server").foregroundStyle(.tertiary) }
            if let u = model.firstURL {
                Text(verbatim: BusinessCentralDriver.shown(u, root: model.driver.root))
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                    .help(u.absoluteString)
            }
            Spacer()
            if model.loading { ProgressView().controlSize(.small) }
            if model.loadingAll {
                Button("Stop") { model.cancel() }
            } else if model.next != nil {
                Button("Load More") { model.loadMore() }
                    .disabled(model.loading)
                    .help("Read the next page the server offers (@odata.nextLink)")
                Button("Load All") { model.loadAll() }
                    .disabled(model.loading)
                    .help("Follow the server's pages to the end")
            }
        }
        .font(.callout)
        .padding(.horizontal, 10).padding(.vertical, 5)
    }
}
