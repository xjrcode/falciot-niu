import SwiftUI

/// The bottom panel of a collection tab while edits are staged: one line per changed field (one per document to be
/// deleted) with its `_id`, its dotted path and the value before and after, the changed characters emphasised.
/// Columns shows before and after side by side; Inline shows the old value struck through, then the new one. A click on
/// a line shows that value in the view in use. Discard takes back one line; Discard All and Save Changes act on the
/// tab's edits (Save Changes saves every pending change of the window, as ⌘S does). Collapsed, only its header shows;
/// the collapsed state and the layout are remembered.
struct MongoReviewPanel: View {
    @Bindable var model: MongoCollectionModel

    /// Lines shown before the list scrolls.
    static let visibleLines = 6
    static let lineHeight: CGFloat = 24

    var body: some View {
        let lines = model.reviewLines
        VStack(spacing: 0) {
            header(lines)
            if !model.reviewCollapsed {
                Divider()
                columnTitles
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(lines) { line in row(line) }
                    }
                }
                .frame(height: CGFloat(min(lines.count, Self.visibleLines)) * Self.lineHeight + 2)
            }
        }
        .background(.bar)
    }

    private func header(_ lines: [MongoReviewLine]) -> some View {
        HStack(spacing: 10) {
            Button { model.reviewCollapsed.toggle() } label: {
                Image(systemName: model.reviewCollapsed ? "chevron.up" : "chevron.down").frame(width: 14)
            }
            .buttonStyle(.borderless)
            .iconControl(model.reviewCollapsed ? L("Show the changes") : L("Hide the changes"))
            Text("Unsaved changes").font(.callout.weight(.semibold)).foregroundStyle(.orange)
            Text(verbatim: Self.summary(lines: lines.count, documents: model.staging.count))
                .font(.callout).foregroundStyle(.secondary).monospacedDigit()
            Spacer()
            if !model.reviewCollapsed {
                SegmentedPicker(selection: $model.reviewInline, options: [(false, L("Columns")), (true, L("Inline"))])
                .help("Before and after side by side, or the old value struck through followed by the new one")
            }
            Button("Discard All") { model.discardAll() }
            if let review = model.review { Button("Review…") { review() } }
            Button("Save Changes") { model.saveAll?() }.primaryButton()
                .help("Save every pending change (⌘S): one update per document, by _id")
        }
        .controlSize(.small)
        .padding(.horizontal, 10).padding(.vertical, 6)
    }

    private var columnTitles: some View {
        HStack(spacing: 10) {
            Text("_id").frame(width: 110, alignment: .leading)
            Text("Field").frame(width: 180, alignment: .leading)
            if model.reviewInline {
                Text("Change").frame(maxWidth: .infinity, alignment: .leading)
            } else {
                HStack(spacing: 12) {
                    Text("Before").frame(maxWidth: .infinity, alignment: .leading)
                    Text("After").frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            Color.clear.frame(width: 22, height: 1)
        }
        .font(.caption.weight(.medium)).foregroundStyle(.secondary)
        .padding(.horizontal, 12).padding(.vertical, 3)
    }

    private func row(_ line: MongoReviewLine) -> some View {
        let selected = model.reviewSelection == line.id
        return HStack(spacing: 10) {
            Text(verbatim: line.shortID).font(.system(size: 12, design: .monospaced)).foregroundStyle(.secondary)
                .lineLimit(1).frame(width: 110, alignment: .leading)
            Text(verbatim: line.kind == .deleted ? L("(whole document)") : line.dotted)
                .font(.system(size: 12, design: .monospaced))
                .lineLimit(1).truncationMode(.middle).frame(width: 180, alignment: .leading)
            ValueDiffView(before: line.before, after: line.after, inline: model.reviewInline,
                          afterLabel: line.kind == .deleted ? L("(document deleted)") : nil)
                .lineLimit(1)
            Button { model.discard(line) } label: { Image(systemName: "arrow.uturn.backward") }
                .buttonStyle(.borderless)
                .iconControl(L("Discard"), help: L("Discard this change: the value is shown as it was read"))
                .frame(width: 22)
        }
        .padding(.horizontal, 12)
        .frame(height: Self.lineHeight)
        .background(selected ? Color.paletteSelection : Color.clear)
        .contentShape(Rectangle())
        .onTapGesture { model.reveal(line) }
        .help(L("Click to show this value"))
    }

    /// "1 field in 1 document", "3 fields in 2 documents".
    static func summary(lines: Int, documents: Int) -> String {
        let f = lines == 1 ? L("1 change") : String(format: L("%d changes"), lines)
        let d = documents == 1 ? L("in 1 document") : String(format: L("in %d documents"), documents)
        return f + " " + d
    }
}
