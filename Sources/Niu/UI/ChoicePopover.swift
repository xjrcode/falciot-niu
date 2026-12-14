import SwiftUI
import AppKit

/// A list that typing filters, for a popover: a search field (focused when it opens; `accessory` beside it) over the
/// entries, the current one with a tick. ↑ ↓ move the highlight (it starts on the current entry, goes to the first
/// entry when the text changes, stays on its entry when the list is reordered, and is scrolled to); Return or a click
/// chooses; Escape closes the popover. `ChoiceListView` (an enum cell's values) and `ColumnChoiceList` (a filter row's
/// column) are made of it.
struct SearchList<Item: Identifiable, Accessory: View, Label: View>: View {
    let prompt: String
    var width: CGFloat = 240
    var maxHeight: CGFloat = 260
    /// The entries shown for the text typed, in order.
    let entries: (String) -> [Item]
    let isCurrent: (Item) -> Bool
    /// Whether a divider goes above an entry, given the one before it.
    var dividerBefore: (Item, Item) -> Bool = { _, _ in false }
    /// The line under the entries for the text typed and the entries shown; nil for none.
    var noMatch: (String, [Item]) -> String? = { _, _ in nil }
    /// An entry's tooltip; nil for none.
    var tooltip: (Item) -> String? = { _ in nil }
    let onPick: (Item) -> Void
    @ViewBuilder var accessory: () -> Accessory
    @ViewBuilder var label: (Item) -> Label

    @State private var query = ""
    @State private var highlightedID: Item.ID?
    @FocusState private var focused: Bool

    var body: some View {
        let list = entries(query)
        let index = highlightedIndex(list)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("", text: $query, prompt: Text(verbatim: prompt))
                    .textFieldStyle(.roundedBorder)
                    .focused($focused)
                    .onSubmit { if let it = highlighted() { onPick(it) } }
                    .onKeyPress(.downArrow) { move(by: 1); return .handled }
                    .onKeyPress(.upArrow) { move(by: -1); return .handled }
                    .onChange(of: query) { _, q in highlightedID = entries(q).first?.id }
                accessory()
            }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, it in
                            if i > 0, dividerBefore(list[i - 1], it) { Divider().padding(.vertical, 3) }
                            row(it, highlighted: i == index)
                        }
                        if let note = noMatch(query, list) {
                            Text(verbatim: note).font(.callout).foregroundStyle(.tertiary).padding(6)
                        }
                    }
                }
                .onChange(of: highlightedID) { _, id in if let id { proxy.scrollTo(id) } }
                .onChange(of: list.map(\.id)) { _, _ in if let id = highlightedID { proxy.scrollTo(id) } }
            }
            .frame(maxHeight: maxHeight)
        }
        .padding(8)
        .frame(width: width)
        .onAppear {
            focused = true
            let start = ListHighlight.start(list, isCurrent: isCurrent)
            highlightedID = start < list.count ? list[start].id : nil
        }
    }

    // The handlers read the state when they run: a key pressed before the view was drawn again must act on the
    // highlight as it is, not as the last drawing saw it.
    private func highlightedIndex(_ list: [Item]) -> Int { list.firstIndex { $0.id == highlightedID } ?? 0 }

    private func highlighted() -> Item? {
        let list = entries(query), i = highlightedIndex(list)
        return i < list.count ? list[i] : nil
    }

    private func move(by step: Int) {
        let list = entries(query)
        guard !list.isEmpty else { return }
        highlightedID = list[ListHighlight.moved(highlightedIndex(list), by: step, count: list.count)].id
    }

    private func row(_ it: Item, highlighted: Bool) -> some View {
        Button { onPick(it) } label: {
            HStack(spacing: 6) {
                Image(systemName: "checkmark").font(.caption.weight(.semibold)).opacity(isCurrent(it) ? 1 : 0)
                label(it)
            }
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(highlighted ? Color.paletteSelection : Color.clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(tooltip(it) ?? "")
        .id(it.id)
    }
}

/// The column order control: Table (the order the columns have in the table) or A–Z (`ColumnChoices.ordered`). The
/// same in the filter's Column list, beside the Row panel's search field and in the grid's Columns popover; each place
/// keeps its own choice.
struct ColumnOrderPicker: View {
    @Binding var selection: TableSettings.ColumnOrder

    var body: some View {
        SegmentedPicker(selection: $selection, options: [(TableSettings.ColumnOrder.table, L("Table")), (TableSettings.ColumnOrder.alphabetical, "A–Z")])
            .controlSize(.small)
            .help(L("Column order: as in the table, or alphabetical"))
            .accessibilityLabel(Text(verbatim: L("Column order")))
    }
}

/// An enum cell's value list: a `SearchList` (typing filters, see `ValueChoices.filter`) over the labels, NULL,
/// DEFAULT and "Manage values…". Shown in a popover at the grid's cell and under the Row panel's field.
struct ChoiceListView: View {
    let choices: [ValueChoice]
    /// The value the cell has now: marked with a tick.
    var current: Cell = nil
    var currentIsDefault = false
    let onPick: (ValueChoice) -> Void

    var body: some View {
        SearchList(prompt: L("Filter values"),
                   entries: { ValueChoices.filter(choices, $0) },
                   isCurrent: { isCurrent($0) },
                   dividerBefore: { prev, ch in ch.kind != .value && (prev.kind == .value || ch.kind == .manage) },
                   noMatch: { q, list in list.allSatisfy { $0.kind == .manage } ? String(format: L("No value matches “%@”."), q) : nil },
                   onPick: { onPick($0) },
                   accessory: { EmptyView() }) { ch in
            Text(verbatim: ch.title)
                .font(ch.kind == .value ? Theme.tableMono : (ch.kind == .manage ? .body : Theme.tableMono.italic()))
                .foregroundStyle(ch.kind == .defaultValue ? Color.purple : ch.kind == .null ? Color.secondary : Color.primary)
                .lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
        }
    }

    private func isCurrent(_ ch: ValueChoice) -> Bool {
        switch ch.kind {
        case .value: return !currentIsDefault && current == ch.value
        case .null: return !currentIsDefault && current == nil
        case .defaultValue: return currentIsDefault
        case .manage: return false
        }
    }
}

/// The grid's popover for `ChoiceListView`, at a cell.
@MainActor
enum ChoicePopover {
    private static var current: NSPopover?

    static func show(_ list: [ValueChoice], current value: Cell = nil, relativeTo rect: NSRect, of view: NSView, pick: @escaping (ValueChoice) -> Void) {
        current?.close()
        let p = NSPopover()
        p.behavior = .transient
        p.animates = false
        let host = NSHostingController(rootView: ChoiceListView(choices: list, current: value) { ch in
            p.close()
            pick(ch)
        }.appChrome())
        p.contentViewController = host
        current = p
        p.show(relativeTo: rect, of: view, preferredEdge: .maxY)
    }

    /// Screenshot and check runs: the list on screen, if any.
    static var isShown: Bool { current?.isShown == true }
    static func close() { current?.close() }
}
