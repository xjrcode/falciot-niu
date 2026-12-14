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

/// Which columns a table tab's grid reads (its SELECT lists them) and their order: a search field and the column order
/// (`ColumnOrderPicker`) over a checkbox per column, in that order, filtered as the filter's Column list is
/// (`SearchMatch`); Select All, Select None and Apply below. The columns edits and deletes find a row by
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
                Button("Select All") { hidden = [] }
                    .disabled(hidden.isEmpty)
                Button("Select None") { hidden = Set(columns.map(\.name)).subtracting(locked) }
                    .disabled(allLocked)
                    .help(L("Leave out every column that is not needed to find a row"))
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
