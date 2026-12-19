import SwiftUI

/// The bottom bar's Columns button of a table tab: opens `GridColumnsPopover`. While columns are left out it says how
/// many are shown ("12/45") with the filled symbol.
struct GridColumnsButton: View {
    @Bindable var model: TableTabModel

    var body: some View {
        let total = model.columns.count, hidden = model.hiddenColumns.count
        Button { model.showColumnChooser = true } label: {
            if hidden > 0 {
                Label(String(format: "%d/%d", total - hidden, total), systemImage: "rectangle.split.3x1.fill")
                    .fontWeight(.semibold).monospacedDigit()
            } else {
                Image(systemName: "rectangle.split.3x1")
            }
        }
        .fixedSize()
        .disabled(total == 0)
        .iconControl(L("Columns"), help: hidden > 0 ? String(format: L("Columns: %d of %d shown. Choose the columns the grid reads, and their order"), total - hidden, total)
                     : L("Choose the columns the grid reads, and their order"))
        .appPopover(isPresented: $model.showColumnChooser, arrowEdge: .top) {
            GridColumnsPopover(columns: model.filterColumns, primaryKey: model.primaryKey, locked: model.lockedColumns,
                               isView: model.isView, initial: model.gridChoice) { c in
                model.showColumnChooser = false
                model.setGridChoice(c)
            }
        }
    }
}

/// The bottom bar's sort: the column the rows are sorted by and its direction (just the symbol while the table's
/// default order holds); a click lists the columns it can sort by (`TableTabModel.sortableColumns`: on a GraphQL API
/// only its sortKey's, on SQL those whose type has an order), the direction, and the default order.
struct GridSortButton: View {
    @Bindable var model: TableTabModel
    @State private var open = false

    var body: some View {
        let o = model.order
        Button { open = true } label: {
            if let o {
                Label(o.column + (o.asc ? " ↑" : " ↓"), systemImage: "arrow.up.arrow.down.circle.fill")
                    .fontWeight(.semibold).lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(Color.primary)
            } else {
                Image(systemName: "arrow.up.arrow.down")
            }
        }
        .frame(maxWidth: 220)
        .fixedSize(horizontal: o == nil, vertical: false)
        .disabled(model.grid.columns.isEmpty)
        .iconControl(L("Sort"), help: o.map { String(format: L("Sorted by %@, %@. Choose the column and the direction"), $0.column,
                                                            $0.asc ? L("ascending") : L("descending")) }
                     ?? L("In the table's default order. Choose a column to sort by"))
        .appPopover(isPresented: $open, arrowEdge: .top) {
            GridSortPopover(model: model) { open = false }
        }
    }
}

/// The Sort popover: a search field, the direction, the columns one can sort by (the current one ticked), and Default
/// Order. A click sorts at once and closes it.
struct GridSortPopover: View {
    let model: TableTabModel
    let done: () -> Void
    @State private var query = ""
    @State private var ascending: Bool
    @FocusState private var focused: Bool

    init(model: TableTabModel, done: @escaping () -> Void) {
        self.model = model
        self.done = done
        _ascending = State(initialValue: model.order?.asc ?? true)
    }

    var body: some View {
        let all = model.sortableColumns
        let list = SearchMatch.ranked(all, query) { $0 }
        let current = model.order
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("", text: $query, prompt: Text(verbatim: L("Search columns")))
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                Picker("", selection: $ascending) {
                    Image(systemName: "arrow.up").help(L("Ascending")).tag(true)
                    Image(systemName: "arrow.down").help(L("Descending")).tag(false)
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
                .onChange(of: ascending) { _, asc in
                    // Turning the direction re-sorts the current column that way, when it can.
                    if let c = current, c.asc != asc, model.unsortable(c.column, descending: !asc) == nil {
                        model.sortBy(c.column, asc: asc)
                    }
                }
            }
            let hiddenCount = model.columns.count - model.grid.columns.count
            let cannot = model.grid.columns.count - all.count
            if cannot > 0 || hiddenCount > 0 {
                Text(verbatim: [cannot > 0 ? String(format: L("%d columns can't be sorted."), cannot) : nil,
                                hiddenCount > 0 ? String(format: L("%d columns left out of the grid are not listed."), hiddenCount) : nil]
                    .compactMap { $0 }.joined(separator: " "))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(list, id: \.self) { name in
                        let on = current?.column == name
                        let blocked = model.unsortable(name, descending: !ascending) != nil
                        Button {
                            model.sortBy(name, asc: ascending)
                            done()
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: "checkmark").opacity(on ? 1 : 0).frame(width: 14)
                                Text(verbatim: name).font(Theme.tableMono).lineLimit(1).truncationMode(.middle)
                                Spacer(minLength: 4)
                            }
                            .padding(.vertical, 3).padding(.horizontal, 4)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(blocked)
                        .help(blocked ? (model.unsortable(name, descending: !ascending) ?? "") : "")
                    }
                    if list.isEmpty {
                        Text(verbatim: all.isEmpty ? L("No column can be sorted.")
                             : String(format: L("No column matches “%@”."), query.trimmingCharacters(in: .whitespaces)))
                            .font(.callout).foregroundStyle(.tertiary).padding(6)
                    }
                }
            }
            .frame(maxHeight: 320)
            Divider()
            HStack {
                Button("Default Order") { model.clearSort(); done() }
                    .disabled(current == nil)
                    .help(L("Back to the table's default order"))
                Spacer()
            }
            .controlSize(.small)
        }
        .padding(8)
        .frame(width: 280)
        .onAppear { focused = true }
    }
}

/// Which columns a table tab's grid reads (its SELECT lists them) and their order: a search field and the column order
/// (`ColumnOrderPicker`) over a checkbox per column, in that order, filtered as the filter's Column list is
/// (`SearchMatch`); one box to show or leave out all, and Apply below. The columns edits and deletes find a row by
/// (`GridColumns.locked`) stay ticked. Nothing changes until Apply; closing the popover drops the draft.
struct GridColumnsPopover: View {
    let columns: [FilterColumn]
    let primaryKey: [String]
    let locked: Set<String>
    let isView: Bool
    let initial: GridColumnChoice
    let apply: (GridColumnChoice) -> Void
    /// What the popover opened with (Apply is offered once the draft differs).
    private let initialHidden: Set<String>
    @State private var hidden: Set<String>
    @State private var order: TableSettings.ColumnOrder
    @State private var query = ""
    @FocusState private var focused: Bool

    init(columns: [FilterColumn], primaryKey: [String], locked: Set<String>, isView: Bool, initial: GridColumnChoice,
         apply: @escaping (GridColumnChoice) -> Void) {
        self.columns = columns
        self.primaryKey = primaryKey
        self.locked = locked
        self.isView = isView
        self.initial = initial
        self.apply = apply
        initialHidden = Set(initial.hidden).intersection(columns.map(\.name)).subtracting(locked)
        _hidden = State(initialValue: initialHidden)
        initialOrder = initial.order ?? TablePrefs.value.gridColumnOrder
        _order = State(initialValue: initialOrder)
    }

    /// The order the popover opened with: the table's own, or the default in Settings.
    private let initialOrder: TableSettings.ColumnOrder
    private var draft: GridColumnChoice {
        GridColumnChoice(hidden: columns.map(\.name).filter { hidden.contains($0) },
                         order: GridColumns.own(order, defaultOrder: TablePrefs.value.gridColumnOrder))
    }
    private var shownCount: Int { columns.count - hidden.count }
    /// Every column is locked: a table without a primary key.
    private var allLocked: Bool { !isView && primaryKey.isEmpty }

    var body: some View {
        let list = SearchMatch.ranked(ColumnChoices.ordered(columns, order) { $0.name }, query) { $0.name }
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("", text: $query, prompt: Text(verbatim: L("Search columns")))
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                ColumnOrderPicker(selection: $order)
            }
            if allLocked {
                Text("This table has no primary key: every column is read, so that edits and deletes find their row. The order can still be chosen.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(list, id: \.name) { c in row(c) }
                    if list.isEmpty {
                        Text(verbatim: String(format: L("No column matches “%@”."), query.trimmingCharacters(in: .whitespaces)))
                            .font(.callout).foregroundStyle(.tertiary).padding(6)
                    }
                }
            }
            .frame(maxHeight: 320)
            Divider()
            HStack(spacing: 6) {
                // One box for all, as Change History has: ticked when every column shows, empty when only those
                // needed to find a row do, a dash between; a click shows all, or from all leaves out all it may.
                let all = hidden.isEmpty
                // The system's own checkbox, mixed while some are shown: the same box as the columns' below.
                let free = columns.map(\.name).filter { !locked.contains($0) }
                let boxes = free.map { n in Binding(get: { !hidden.contains(n) }, set: { v in
                    if v { hidden.remove(n) } else { hidden.insert(n) }
                }) }
                Toggle(sources: boxes, isOn: \.self) { EmptyView() }
                    .toggleStyle(.checkbox).labelsHidden()
                    .help(all ? L("Leave out every column that is not needed to find a row") : L("Show every column"))
                    .accessibilityLabel(Text(verbatim: all ? L("Deselect All") : L("Select All")))
                    .disabled(allLocked || free.isEmpty)
                Spacer(minLength: 4)
                Text(verbatim: String(format: L("%d of %d"), shownCount, columns.count)).font(.caption).foregroundStyle(.secondary).monospacedDigit()
                Button("Apply") { apply(draft) }
                    .keyboardShortcut(.defaultAction)
                    .disabled((hidden == initialHidden && order == initialOrder) || shownCount == 0)
            }
            .controlSize(.small)
        }
        .padding(8)
        .frame(width: 300)
        .onAppear { focused = true }
    }

    private func row(_ c: FilterColumn) -> some View {
        let isLocked = locked.contains(c.name)
        let on = Binding(get: { !hidden.contains(c.name) }, set: { v in
            if v { hidden.remove(c.name) } else { hidden.insert(c.name) }
        })
        return Toggle(isOn: on) {
            HStack(spacing: 4) {
                Text(verbatim: c.name).font(Theme.tableMono).lineLimit(1).truncationMode(.middle).layoutPriority(1)
                Spacer(minLength: 6)
                if primaryKey.contains(c.name) {
                    Image(systemName: "key.fill").font(.caption2).foregroundStyle(.secondary)
                        .accessibilityLabel(Text(verbatim: L("Primary key")))
                }
                if !c.type.isEmpty { Text(verbatim: c.type).font(.caption).foregroundStyle(.tertiary).lineLimit(1) }
            }
        }
        .toggleStyle(.checkbox)
        .disabled(isLocked)
        .padding(.horizontal, 6).padding(.vertical, 3)
        .help(isLocked ? (allLocked ? c.name : String(format: L("%@ is part of the primary key: always read, so that edits and deletes find their row"), c.name))
                       : c.name)
    }
}
