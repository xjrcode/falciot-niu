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
                    Button { model.addFilter() } label: { Image(systemName: "plus.circle") }.buttonStyle(.borderless)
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
            FilterPopup(title: targetTitle(r.target), included: r.enabled, width: 170, label: L("Column")) {
                Picker("", selection: f.target) {
                    Text("Any column").tag(FilterTarget.any)
                    Text("Raw SQL").tag(FilterTarget.raw)
                    Divider()
                    ForEach(model.pickerColumns, id: \.self) { Text(verbatim: $0).tag(FilterTarget.column($0)) }
                }
                .pickerStyle(.inline).labelsHidden()
            }
            if r.target != .raw {
                FilterPopup(title: L(r.op.rawValue), included: r.enabled, width: 130, label: L("Operator")) {
                    Picker("", selection: f.op) {
                        ForEach(FilterOp.offered(model.dialect)) { Text(verbatim: L($0.rawValue)).tag($0) }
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
                if r.target != .raw && r.op.needsSecondValue {
                    Text("and").foregroundStyle(.secondary)
                    TextField("", text: f.value2, prompt: Text("Value")).textFieldStyle(.roundedBorder).opacity(r.enabled ? 1 : 0.55)
                        .onSubmit { model.applyFilter(r.id) }
                }
            } else {
                Spacer()
            }
            Button("Apply") { model.applyFilter(r.id) }
                .help("Filter by this row alone (Return in its value)")
            Button { model.removeFilter(r.id) } label: { Image(systemName: "minus.circle") }
                .buttonStyle(.borderless).iconControl(L("Remove this filter row"), help: L("Remove this filter row (⇧⌘⌫)"))
            Button { model.addFilter(after: r.id) } label: { Image(systemName: "plus.circle") }
                .buttonStyle(.borderless).iconControl(L("Add a filter row below"), help: L("Add a filter row below (⌘I)"))
        }
        .background(model.focusedFilter == r.id && model.filters.count > 1 ? Color.primary.opacity(0.05) : Color.clear,
                    in: RoundedRectangle(cornerRadius: 5))
    }

    private func targetTitle(_ t: FilterTarget) -> String {
        switch t {
        case .any: return L("Any column")
        case .raw: return L("Raw SQL")
        case .column(let name): return name
        }
    }

    private func prompt(_ r: FilterRule) -> String {
        if r.target == .raw { return "price > 10 AND status = 'paid'" }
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
        return L("Apply All would run with:") + " WHERE " + now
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
/// fill and text, at least 4.5:1, the fill apart from the bar's background in light and dark), the title cut at the
/// end, the pop-up chevron at the right, as wide as given. A row left out of Apply All (its checkbox off) draws its
/// pop-ups with the disabled buttons' colours; they still open (the row can be changed and applied alone).
struct FilterPopup<Choices: View>: View {
    let title: String
    let included: Bool
    let width: CGFloat
    let label: String
    @ViewBuilder var choices: () -> Choices

    var body: some View {
        Menu { choices() } label: { EmptyView() }
            .menuStyle(.button)
            .buttonStyle(FilterPopupStyle(title: title, included: included))
            .menuIndicator(.hidden)
            .frame(width: width)
            .accessibilityLabel(Text(verbatim: label))
            .accessibilityValue(Text(verbatim: title))
            .help(title)
    }
}

private struct FilterPopupStyle: ButtonStyle {
    let title: String
    let included: Bool
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        typealias S = SecondaryButtonStyle
        let fill: NSColor = !included ? S.disabledFill : configuration.isPressed ? S.pressedFill : hovering ? S.hoverFill : S.fill
        let text: NSColor = included ? S.text : S.disabledText
        return HStack(spacing: 4) {
            Text(verbatim: title).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 2)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
        }
        .foregroundStyle(Color(nsColor: text))
        .padding(.horizontal, 8)
        .frame(maxWidth: .infinity, minHeight: 22)
        .background(Color(nsColor: fill), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
    }
}
