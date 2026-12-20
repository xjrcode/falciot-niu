import SwiftUI
import AppKit

/// The filter bar of a table tab: any number of rows, each with its own Apply; Apply All joins the ticked rows with
/// AND or OR. ⌘F shows and hides it (hiding keeps the filter that runs).
struct TableFilterBar: View {
    @Bindable var model: TableTabModel
    @FocusState private var focused: UUID?
    @State private var showSQL = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if model.filters.isEmpty {
                HStack {
                    Text("No filter rows. Add one with + or ⌘I.").font(.callout).foregroundStyle(.secondary)
                    Button { model.addFilter() } label: { Image(systemName: "plus.circle") }
                        .iconControl(L("Add a filter row"), help: L("Add a filter row (⌘I)"))
                }
            }
            ForEach($model.filters) { $f in
                row($f)
                if let e = model.filterErrors[f.id] {
                    Label(e, systemImage: "exclamationmark.circle.fill").font(.caption).foregroundStyle(.red).padding(.leading, 24)
                }
            }
            footer
        }
        .controlSize(.small)
        .padding(.horizontal, 16).padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .chromeSurface()
        .background { shortcuts }
        .onChange(of: focused) { _, id in if let id { model.focusedFilter = id } }
        .onChange(of: model.focusRequest?.token, initial: true) { _, _ in
            guard let id = model.focusRequest?.id else { return }
            // The field of a row added just now exists from the next update on.
            DispatchQueue.main.async { focused = id }
        }
    }

    private func row(_ f: Binding<FilterRule>) -> some View {
        let r = f.wrappedValue
        return HStack(spacing: 6) {
            Toggle("", isOn: f.enabled).labelsHidden().toggleStyle(.checkbox)
                .help("Include this row in Apply All (⌘B)")
            FilterPopupButton(title: ColumnChoices.title(r.target), included: r.enabled, width: 170, label: L("Column"),
                              isPresented: Binding(get: { model.columnListRow == r.id }, set: { open in
                                  if open { model.columnListRow = r.id } else if model.columnListRow == r.id { model.columnListRow = nil }
                              })) {
                ColumnChoiceList(columns: model.filterColumns, primaryKey: model.primaryKey, current: r.target) { t in
                    model.chooseTarget(t, for: r.id)
                }
            }
            if r.target != .raw {
                FilterPopup(title: L(r.op.rawValue), included: r.enabled, width: 130, label: L("Operator")) {
                    Picker("", selection: f.op) {
                        ForEach(model.api?.graph != nil ? FilterOp.offeredGraphQL : model.api != nil ? FilterOp.offeredOData : FilterOp.offered(model.dialect)) { Text(verbatim: L($0.rawValue)).tag($0) }
                    }
                    .pickerStyle(.inline).labelsHidden()
                }
            }
            if r.target == .raw || r.op.needsValue {
                TextField("", text: f.value, prompt: Text(verbatim: prompt(r)))
                    .textFieldStyle(.roundedBorder)
                    .opacity(r.enabled ? 1 : 0.55)   // a row left out of Apply All (the field's text takes no colour)
                    .font(r.target == .raw ? .system(size: 11, design: .monospaced) : nil)
                    .focused($focused, equals: r.id)
                    .onSubmit { model.applyFilter(r.id) }
                if case .column(let name) = r.target, let labels = model.enumLabels[name], !labels.isEmpty {
                    Menu {
                        ForEach(labels, id: \.self) { l in
                            Button(l) {
                                // A list operator takes several: add to what is there.
                                if r.op == .inList || r.op == .notInList, !f.wrappedValue.value.isEmpty {
                                    f.wrappedValue.value += ", " + l
                                } else { f.wrappedValue.value = l }
                            }
                        }
                    } label: { Image(systemName: "list.bullet") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .iconControl(String(format: L("Values of %@"), name))
                }
                if let pick = dateMenu(r, { f.wrappedValue.value = $0 }) { pick }
                if r.target != .raw && r.op.needsSecondValue {
                    Text("and").foregroundStyle(.secondary)
                    TextField("", text: f.value2, prompt: Text("Value")).textFieldStyle(.roundedBorder).opacity(r.enabled ? 1 : 0.55)
                        .onSubmit { model.applyFilter(r.id) }
                    if let pick = dateMenu(r, { f.wrappedValue.value2 = $0 }) { pick }
                }
            } else {
                Spacer()
            }
            Button("Apply") { model.applyFilter(r.id) }
                .help("Filter by this row alone (Return in its value)")
            // The app's icon buttons (SecondaryButtonStyle's glyph), not `.borderless`, which the system draws faint.
            Button { model.removeFilter(r.id) } label: { Image(systemName: "minus.circle") }
                .iconControl(L("Remove this filter row"), help: L("Remove this filter row (⇧⌘⌫)"))
            Button { model.addFilter(after: r.id) } label: { Image(systemName: "plus.circle") }
                .iconControl(L("Add a filter row below"), help: L("Add a filter row below (⌘I)"))
        }
    }


    /// The days by name, for a row on a date column compared as a date.
    private func dateMenu(_ r: FilterRule, _ pick: @escaping (String) -> Void) -> DateWordMenu? {
        guard case .column(let name) = r.target, [.equal, .notEqual, .less, .greater, .lessEq, .greaterEq, .between, .notBetween].contains(r.op),
              let c = model.filterColumns.first(where: { $0.name == name }), let kind = model.api != nil ? SQLDateKind.ofLabel(c.type) : SQLDateKind.of(c.type, dialect: model.dialect) else { return nil }
        return DateWordMenu(withNow: kind != .day, pick: pick)
    }

    private func prompt(_ r: FilterRule) -> String {
        if r.target == .raw { return model.api != nil ? "price gt 10 and status eq 'paid'" : "price > 10 AND status = 'paid'" }
        switch r.op {
        case .inList, .notInList: return "a, b, 'c, d'"
        case .like, .notLike, .ilike: return "abc%"
        default: return L("Value")
        }
    }

    /// The widest of three rows that fits: with the shortcut hint; without it; with short AND / OR and an icon-only SQL
    /// button (a narrow window with the row detail open). The buttons never truncate.
    private var footer: some View {
        ViewThatFits(in: .horizontal) {
            footerRow(hint: true, compact: false)
            footerRow(hint: false, compact: false)
            footerRow(hint: false, compact: true)
        }
    }

    private func footerRow(hint: Bool, compact: Bool) -> some View {
        HStack(spacing: 8) {
            SegmentedPicker(selection: $model.combine, options: [(FilterCombine.and, compact ? "AND" : L("Match all (AND)")),
                                                                 (FilterCombine.or, compact ? "OR" : L("Match any (OR)"))])
            .help("How Apply All joins the ticked rows")
            if hint {
                Text(verbatim: L("⌘I add · ⇧⌘⌫ remove · ⌘B tick · ↩ apply row · ⌘↩ apply all · Esc hide"))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                    .frame(minWidth: 180, idealWidth: 240, alignment: .leading)
            }
            Spacer(minLength: 4)
            settingsMenu
            Button { showSQL.toggle() } label: {
                if compact { Image(systemName: "chevron.left.forwardslash.chevron.right") } else { Label("SQL", systemImage: "chevron.left.forwardslash.chevron.right") }
            }
            .fixedSize()
            .help("The SELECT the grid runs")
            .accessibilityLabel(Text(verbatim: "SQL"))
            .appPopover(isPresented: $showSQL, arrowEdge: .bottom) { SQLPopover(sql: model.lastSQL, pending: pendingNote) }
            Button("Show All") { model.showAllRows() }
                .fixedSize()
                .disabled(model.applied == nil)
                .help("Show every row without a filter; the filter rows stay in the bar to apply again")
            Button("Apply All") { model.applyAll() }
                .keyboardShortcut(.return, modifiers: .command)
                .primaryButton()
                .fixedSize()
                .help("Filter by every ticked row (⌘↩)")
        }
    }

    /// Shown in the SQL popover when the ticked rows say something else than what runs.
    private var pendingNote: String? {
        let now = model.previewWhere
        if now == model.applied?.sql { return nil }
        guard let now else { return nil }
        return L("Apply All would run with:") + (model.api != nil ? " $filter=" : " WHERE ") + now
    }

    private var settingsMenu: some View {
        Menu {
            Picker("Default column", selection: pref(\.filterColumn)) {
                Text("First column").tag(TableSettings.DefaultColumn.first)
                Text("Primary key").tag(TableSettings.DefaultColumn.primaryKey)
                Text("Last used").tag(TableSettings.DefaultColumn.lastUsed)
                Text("Any column").tag(TableSettings.DefaultColumn.any)
            }.valuePopUp()
            Picker("Default operator", selection: pref(\.filterOperator)) {
                Text(verbatim: "=").tag(TableSettings.DefaultOperator.equal)
                Text("Contains").tag(TableSettings.DefaultOperator.contains)
                Text("Last used").tag(TableSettings.DefaultOperator.lastUsed)
            }.valuePopUp()
            Toggle("New rows start ticked", isOn: pref(\.filterNewRowTicked))
            Picker("Column order", selection: pref(\.filterColumnOrder)) {
                Text("Table order").tag(TableSettings.ColumnOrder.table)
                Text("Alphabetical").tag(TableSettings.ColumnOrder.alphabetical)
            }.valuePopUp()
            Picker("Default sort", selection: Binding(get: { TablePrefs.value.defaultSort }, set: { v in
                TablePrefs.update { $0.defaultSort = v }
                model.userReload(keepPage: false)
            })) {
                Text("Primary key, ascending").tag(TableSettings.DefaultSort.keyAscending)
                Text("Primary key, descending").tag(TableSettings.DefaultSort.keyDescending)
                Text("None (the server's order)").tag(TableSettings.DefaultSort.none)
            }.valuePopUp()
        } label: { Image(systemName: "gearshape") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .iconControl(L("Filter settings"))
    }

    private func pref<T>(_ key: WritableKeyPath<TableSettings, T>) -> Binding<T> {
        Binding(get: { TablePrefs.value[keyPath: key] }, set: { v in TablePrefs.update { $0[keyPath: key] = v } })
    }

    /// The bar's keyboard shortcuts, as invisible buttons (they act while the bar is on screen).
    private var shortcuts: some View {
        ZStack {
            Button { model.addFilter(after: model.focusedFilter) } label: { EmptyView() }.keyboardShortcut("i", modifiers: .command)
            // ⇧⌘⌫: SwiftUI's `.delete` is U+0008, while the ⌫ key types U+007F; each button matches one of them only.
            Button { if let id = model.focusedFilter { model.removeFilter(id) } } label: { EmptyView() }.keyboardShortcut(.delete, modifiers: [.command, .shift])
            Button { if let id = model.focusedFilter { model.removeFilter(id) } } label: { EmptyView() }
                .keyboardShortcut(KeyEquivalent("\u{7F}"), modifiers: [.command, .shift])
            Button { if let id = model.focusedFilter { model.toggleFilter(id) } } label: { EmptyView() }.keyboardShortcut("b", modifiers: .command)
            Button { model.showFilters = false } label: { EmptyView() }.keyboardShortcut(.escape, modifiers: [])
        }
        .opacity(0).frame(width: 0, height: 0).allowsHitTesting(false).accessibilityHidden(true)
    }
}

/// The SELECT of the grid, selectable, with Copy.
struct SQLPopover: View {
    let sql: String
    var pending: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("The grid runs").font(.headline)
            ScrollView {
                Text(verbatim: sql.isEmpty ? "—" : sql).font(.system(size: 11, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(minHeight: 40, maxHeight: 180)
            if let pending {
                Text(verbatim: pending).font(.caption).foregroundStyle(.orange).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            HStack { Spacer(); Button("Copy") { copyToPasteboard(sql) } }
        }
        .padding(12)
        .frame(width: 460)
    }
}

/// A pop-up of a filter row (its column, its operator): a menu drawn as the app's push buttons are (variant A: their
/// fill and text, at least 4.5:1, the fill apart from the bar's background, the chrome surface, in light and dark),
/// the title cut at the end, the pop-up chevron at the right, as wide as given. A row left out of Apply All (its
/// checkbox off) draws its pop-ups with the disabled buttons' colours (on the surface, a slot of the surface's colour); they
/// still open (the row can be changed and applied alone).
struct FilterPopup<Choices: View>: View {
    let title: String
    let included: Bool
    let width: CGFloat
    let label: String
    @ViewBuilder var choices: () -> Choices

    var body: some View {
        Menu { choices() } label: { EmptyView() }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .modifier(FilterPopupLook(title: title, included: included, width: width, label: label))
    }
}

/// The Column pop-up: drawn as `FilterPopup`; a click opens `content` in a popover under it instead of a menu (a menu
/// cannot hold a search field).
struct FilterPopupButton<Content: View>: View {
    let title: String
    let included: Bool
    let width: CGFloat
    let label: String
    @Binding var isPresented: Bool
    @ViewBuilder var content: () -> Content

    var body: some View {
        Button { isPresented = true } label: { EmptyView() }
            .modifier(FilterPopupLook(title: title, included: included, width: width, label: label))
            .appPopover(isPresented: $isPresented, arrowEdge: .bottom) { content() }
    }
}

/// What the two pop-ups share: the push buttons' look, the width, the name and value VoiceOver reads, the tooltip.
private struct FilterPopupLook: ViewModifier {
    let title: String
    let included: Bool
    let width: CGFloat
    let label: String

    func body(content: Content) -> some View {
        content
            .buttonStyle(FilterPopupStyle(title: title, included: included))
            .frame(width: width)
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityValue(Text(verbatim: title))
            .help(title)
    }
}

/// A filter row's Column list, in the Column pop-up's popover: a `SearchList` (as an enum cell's value list) with the
/// column order beside its search field (the table's or A–Z; the setting the gear menu's Column order sets too), over
/// "Any column", "Raw SQL" and the table's columns (`ColumnChoices`). A column's name is in the tables' font, cut in
/// the middle (whole in its tooltip), its type dim at the right, a key on the primary key's columns.
struct ColumnChoiceList: View {
    let columns: [FilterColumn]
    let primaryKey: [String]
    let current: FilterTarget
    let onPick: (FilterTarget) -> Void
    /// The setting itself (`TablePrefs` is observed): Settings and the gear menu change it live, and this list them.
    private var order: TableSettings.ColumnOrder { TablePrefs.value.filterColumnOrder }

    var body: some View {
        let order = order
        let names = columns.map(\.name)
        let types = Dictionary(columns.map { ($0.name, $0.type) }, uniquingKeysWith: { a, _ in a })
        let keys = Set(primaryKey)
        SearchList(prompt: L("Search columns"), width: 280, maxHeight: 320,
                   entries: { ColumnChoices.list(names, order: order, query: $0) },
                   isCurrent: { $0 == current },
                   dividerBefore: { prev, t in Self.isColumn(t) && !Self.isColumn(prev) },
                   noMatch: { q, list in ColumnChoices.noMatch(q, list) },
                   tooltip: { ColumnChoices.title($0) },
                   onPick: { onPick($0) },
                   accessory: { orderPicker }) { t in
            entry(t, type: Self.name(t).flatMap { types[$0] }, key: Self.name(t).map { keys.contains($0) } ?? false)
        }
    }

    private static func isColumn(_ t: FilterTarget) -> Bool { name(t) != nil }

    private static func name(_ t: FilterTarget) -> String? {
        if case .column(let n) = t { return n }
        return nil
    }

    private var orderPicker: some View {
        ColumnOrderPicker(selection: Binding(get: { TablePrefs.value.filterColumnOrder }, set: { v in
            TablePrefs.update { $0.filterColumnOrder = v }
        }))
    }

    private func entry(_ t: FilterTarget, type: String?, key: Bool) -> some View {
        HStack(spacing: 4) {
            Text(verbatim: ColumnChoices.title(t))
                .font(Self.isColumn(t) ? Theme.tableMono : .body)
                .lineLimit(1).truncationMode(.middle)
                .layoutPriority(1)
            Spacer(minLength: 6)
            if key {
                Image(systemName: "key.fill").font(.caption2).foregroundStyle(.secondary)
                    .accessibilityLabel(Text(verbatim: L("Primary key")))
            }
            if let type, !type.isEmpty {
                Text(verbatim: type).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
            }
        }
    }
}

private struct FilterPopupStyle: ButtonStyle {
    let title: String
    let included: Bool
    @Environment(\.onChromeSurface) private var onChrome
    @Environment(\.onGlass) private var onGlass
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        typealias S = SecondaryButtonStyle
        let fill = S.fill(onChrome: onChrome, enabled: included, pressed: configuration.isPressed, hover: hovering)
        let text: NSColor = included ? S.text : S.disabledText
        return HStack(spacing: 4) {
            Text(verbatim: title).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 2)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
        }
        .foregroundStyle(Color(nsColor: text))
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 22)
        .pushFill(fill, radius: 6, onChrome: onChrome, raised: included && !configuration.isPressed,
                  glass: onGlass ? GlassKey(enabled: included, pressed: configuration.isPressed, hover: hovering) : nil)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}

/// A calendar button that puts `today`, `yesterday`, `tomorrow` or `now` in a date's filter: the word stays, so a filter
/// kept for another day means that day.
struct DateWordMenu: View {
    var withNow = true
    let pick: (String) -> Void

    var body: some View {
        Menu {
            ForEach(DateWord.allCases.filter { withNow || $0 != .now }, id: \.self) { w in
                Button(w.title) { pick(w.rawValue) }
            }
        } label: { Image(systemName: "calendar") }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .iconControl(L("Dates by Name"), help: L("Today, yesterday, tomorrow or now: read when the filter runs"))
    }
}
