import SwiftUI

/// The rows-per-page menu of the bar under a data grid (SQL and BigQuery tables, MongoDB collections): the preset sizes,
/// the custom size when one is in use (ticked, and on the button), and Custom…, a popover with the page size and an
/// offset (how many rows to skip before the page). Limits in mechanics.json (`page_custom_rows_max`,
/// `page_offset_max`).
///
/// A preset starts again from the first row; Apply in the popover reads exactly `limit` rows from `offset` (LIMIT /
/// OFFSET, OFFSET … FETCH NEXT, skip / limit), and the paging arrows go on from there by `limit`. The tab keeps both, as
/// it keeps a preset; a new filter or sort starts again from the first row (`OffsetChip` shows when rows are skipped).
struct PageSizeMenu: View {
    let presets: [Int]
    let limit: Int
    let offset: Int
    /// Label of each preset item and of the button ("%d rows per page", "%d per page").
    var itemFormat = "%d rows per page"
    let choose: (Int) -> Void
    let apply: (_ limit: Int, _ offset: Int) -> Void
    @State private var custom = false

    static let maxRows = 100_000
    static let maxOffset = 1_000_000_000
    /// Opens Custom… of the menus on screen (the `page-offset` screenshot scene).
    static let openCustom = Notification.Name("NiuOpenCustomPage")

    var body: some View {
        Menu {
            ForEach(presets, id: \.self) { n in
                Button { choose(n) } label: { item(n) }
            }
            if !presets.contains(limit) {
                Button { choose(limit) } label: { item(limit) }
            }
            Divider()
            Button("Custom…") { custom = true }
        } label: {
            Text(verbatim: String(format: L("%d per page"), limit))
        }
        .fixedSize()
        .help(offset > 0 ? String(format: L("%d rows per page, from row %d"), limit, offset + 1) : String(format: L("%d rows per page"), limit))
        .onReceive(NotificationCenter.default.publisher(for: Self.openCustom)) { _ in custom = true }
        .appPopover(isPresented: $custom, arrowEdge: .top) {
            CustomPagePopover(limit: limit, offset: offset) { l, o in
                custom = false
                apply(l, o)
            } cancel: { custom = false }
        }
    }

    @ViewBuilder private func item(_ n: Int) -> some View {
        let title = String(format: L(itemFormat), n)
        if n == limit { Label(title, systemImage: "checkmark") } else { Text(verbatim: title) }
    }
}

/// Custom…: the page size and the offset, typed. Return applies, Esc closes; the first field has the focus.
struct CustomPagePopover: View {
    let apply: (Int, Int) -> Void
    let cancel: () -> Void
    @State private var rows: String
    @State private var skip: String
    @FocusState private var focus: Field?
    private enum Field { case rows, skip }

    init(limit: Int, offset: Int, apply: @escaping (Int, Int) -> Void, cancel: @escaping () -> Void) {
        self.apply = apply
        self.cancel = cancel
        _rows = State(initialValue: String(limit))
        _skip = State(initialValue: String(offset))
    }

    /// The typed number, or nil when it is not a whole number in `range` (spaces and digit grouping allowed).
    static func number(_ s: String, in range: ClosedRange<Int>) -> Int? {
        let digits = s.filter { !$0.isWhitespace && $0 != "," && $0 != "." && $0 != "\u{2009}" && $0 != "\u{202F}" && $0 != "'" }
        guard !digits.isEmpty, digits.allSatisfy(\.isASCIIDigit), let n = Int(digits), range.contains(n) else { return nil }
        return n
    }

    private var limit: Int? { Self.number(rows, in: 1...PageSizeMenu.maxRows) }
    private var offset: Int? { Self.number(skip, in: 0...PageSizeMenu.maxOffset) }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Custom Page").font(.headline)
            Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 8, verticalSpacing: 8) {
                GridRow {
                    Text("Rows per page")
                    TextField("", text: $rows).frame(width: 110).focused($focus, equals: .rows)
                        .accessibilityLabel(Text("Rows per page"))
                    Text(verbatim: String(format: L("1 to %@"), PageSizeMenu.maxRows.formatted())).font(.caption).foregroundStyle(.secondary)
                }
                GridRow {
                    Text("Offset")
                    TextField("", text: $skip).frame(width: 110).focused($focus, equals: .skip)
                        .accessibilityLabel(Text("Offset"))
                    Text("rows skipped first").font(.caption).foregroundStyle(.secondary)
                }
            }
            .textFieldStyle(.roundedBorder)
            .monospacedDigit()
            if limit == nil || offset == nil {
                Text(limit == nil ? String(format: L("Rows per page: a whole number from 1 to %@."), PageSizeMenu.maxRows.formatted())
                                  : L("Offset: a whole number, 0 or more."))
                    .font(.caption).foregroundStyle(Color(nsColor: SecondaryButtonStyle.destructiveText))
            }
            HStack {
                Spacer()
                Button("Cancel") { cancel() }.keyboardShortcut(.cancelAction)
                Button("Apply") { if let limit, let offset { apply(limit, offset) } }
                    .primaryAction()
                    .disabled(limit == nil || offset == nil)
            }
            .controlSize(.small)
        }
        .padding(14)
        .fixedSize()
        .onAppear { focus = .rows }
    }
}

/// Shown in the bar while the page does not start at the first row: how many rows are skipped, and a click back to the
/// first row, so nobody takes the skipped rows for missing ones.
struct OffsetChip: View {
    let offset: Int
    let clear: () -> Void

    var body: some View {
        if offset > 0 {
            Button { clear() } label: {
                HStack(spacing: 4) {
                    Text(verbatim: String(format: L("Offset %d"), offset)).monospacedDigit()
                    Image(systemName: "xmark").font(.caption2.weight(.semibold))
                }
            }
            .controlSize(.small)
            .fixedSize()
            .help(String(format: L("The first %d rows are skipped. Click to start from the first row."), offset))
            .accessibilityLabel(Text(verbatim: String(format: L("Offset %d"), offset)))
            .accessibilityHint(Text("Starts from the first row"))
        }
    }
}

extension Character {
    var isASCIIDigit: Bool { ("0"..."9").contains(self) }
}
