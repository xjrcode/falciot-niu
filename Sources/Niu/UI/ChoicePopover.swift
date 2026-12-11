import SwiftUI
import AppKit

/// An enum cell's value list: a search field (typing filters, see `ValueChoices.filter`) over the labels, NULL,
/// DEFAULT and "Manage values…". ↑ ↓ move, Return chooses, Escape closes. Shown in a popover at the grid's cell and
/// under the Row panel's field.
struct ChoiceListView: View {
    let choices: [ValueChoice]
    /// The value the cell has now: marked with a tick.
    var current: Cell = nil
    var currentIsDefault = false
    let onPick: (ValueChoice) -> Void
    @State private var query = ""
    @State private var highlighted = 0
    @FocusState private var focused: Bool

    private var shown: [ValueChoice] { ValueChoices.filter(choices, query) }

    var body: some View {
        let list = shown
        VStack(alignment: .leading, spacing: 6) {
            TextField("", text: $query, prompt: Text("Filter values"))
                .textFieldStyle(.roundedBorder)
                .focused($focused)
                .onSubmit { if highlighted < list.count { onPick(list[highlighted]) } }
                .onKeyPress(.downArrow) { highlighted = min(highlighted + 1, max(0, list.count - 1)); return .handled }
                .onKeyPress(.upArrow) { highlighted = max(highlighted - 1, 0); return .handled }
                .onChange(of: query) { _, _ in highlighted = 0 }
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(list.enumerated()), id: \.element.id) { i, ch in
                            if i > 0, ch.kind != .value, list[i - 1].kind == .value || ch.kind == .manage { Divider().padding(.vertical, 3) }
                            row(ch, i)
                        }
                        if list.allSatisfy({ $0.kind == .manage }) {
                            Text(verbatim: String(format: L("No value matches “%@”."), query)).font(.callout).foregroundStyle(.tertiary).padding(6)
                        }
                    }
                }
                .onChange(of: highlighted) { _, h in if h < list.count { proxy.scrollTo(list[h].id) } }
            }
            .frame(maxHeight: 260)
        }
        .padding(8)
        .frame(width: 240)
        .onAppear {
            focused = true
            highlighted = list.firstIndex { isCurrent($0) } ?? 0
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

    private func row(_ ch: ValueChoice, _ i: Int) -> some View {
        Button { onPick(ch) } label: {
            HStack(spacing: 6) {
                Image(systemName: "checkmark").font(.caption.weight(.semibold)).opacity(isCurrent(ch) ? 1 : 0)
                Text(verbatim: ch.title)
                    .font(ch.kind == .value ? Theme.tableMono : (ch.kind == .manage ? .body : Theme.tableMono.italic()))
                    .foregroundStyle(ch.kind == .defaultValue ? Color.purple : ch.kind == .null ? Color.secondary : Color.primary)
                    .lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6).padding(.vertical, 3)
            .background(i == highlighted ? Color.paletteSelection : Color.clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .id(ch.id)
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
