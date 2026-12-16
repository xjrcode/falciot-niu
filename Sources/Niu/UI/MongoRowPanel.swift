import SwiftUI

/// The panel beside the MongoDB Table view's grid, as the Row panel of a table: the selected document field by field
/// (at a drilled level, the selected row's value), in the document's order or A–Z (the Row panel's own setting).
/// A scalar is edited in its field and staged like any other edit; a nested document or array says what it holds and
/// opens as a level of the Table view, the breadcrumb leading back.
struct MongoRowPanel: View {
    @Bindable var model: MongoCollectionModel
    private var order: TableSettings.ColumnOrder { TablePrefs.value.rowPanelColumnOrder }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().bandDivider()
            if model.panelHasRow {
                let fields = model.panelFields(alphabetical: order == .alphabetical)
                if fields.shown.isEmpty {
                    note(String(format: L("No field matches “%@”."), model.detailSearch.trimmingCharacters(in: .whitespaces)))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(fields.shown) { f in
                                MongoPanelField(field: f, open: { model.openPanelField(f) }, commit: { model.setPanelField(f, text: $0) })
                            }
                            if fields.hidden > 0 {
                                Text(verbatim: String(format: L("%d more not shown"), fields.hidden))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(14)
                    }
                }
            } else {
                note(L("Select a row to see all its fields"))
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private func note(_ text: String) -> some View {
        VStack {
            Spacer()
            Text(verbatim: text).font(.callout).foregroundStyle(.tertiary)
                .multilineTextAlignment(.center).padding().frame(maxWidth: .infinity)
            Spacer()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Row").font(.headline)
                .padding(.horizontal, 14).padding(.top, 10).padding(.bottom, 6)
            HStack(spacing: 6) {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).font(.caption)
                    TextField("", text: $model.detailSearch, prompt: Text("Find a field or value"))
                        .textFieldStyle(.plain)
                        .onExitCommand { model.detailSearch = "" }
                    if !model.detailSearch.isEmpty {
                        Button { model.detailSearch = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.borderless).iconControl(L("Clear the search"))
                    }
                }
                .controlSize(.small)
                .padding(.horizontal, 8).padding(.vertical, 4)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
                ColumnOrderPicker(selection: Binding(get: { TablePrefs.value.rowPanelColumnOrder }, set: { v in
                    TablePrefs.update { $0.rowPanelColumnOrder = v }
                }))
            }
            .padding(.horizontal, 10).padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .chromeSurface()
    }
}

/// One field of the panel: its name and type over its value.
/// - A scalar that can be edited is a text field holding the whole value (a string's own text with its line breaks,
///   anything else in shell syntax): Return or leaving the field stages it, Escape puts the value back, ⌥Return adds a
///   line. A value that does not parse stays in the field with the reason under it.
/// - A nested document or array shows the start of its content with a chevron and opens on a click.
/// - Anything else (`_id`, a document marked for deletion, very long text) is shown and opens its editor on a click.
private struct MongoPanelField: View {
    let field: MongoCollectionModel.PanelField
    let open: () -> Void
    let commit: (String) -> String?
    @State private var draft = ""
    @State private var problem: String?
    @State private var hovering = false
    @FocusState private var focused: Bool

    private var inPlace: Bool { field.editable && !field.container }
    private var colour: Color {
        field.container ? .secondary : field.isString ? Color(nsColor: .labelColor) : Color(nsColor: DataGrid.Coordinator.color(field.kind))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: field.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text(verbatim: field.type).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                Spacer(minLength: 0)
            }
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if inPlace {
                    TextField("", text: $draft, prompt: Text(verbatim: field.isString ? L("empty string") : ""), axis: .vertical)
                        .textFieldStyle(.plain).lineLimit(1...12)
                        .font(.system(.callout, design: .monospaced)).foregroundStyle(colour)
                        .focused($focused)
                        .onSubmit(save)
                        .onExitCommand { draft = field.text; problem = nil }
                } else {
                    Text(verbatim: field.text.isEmpty ? L("empty string") : field.text)
                        .font(.system(.callout, design: .monospaced))
                        .italic(field.text.isEmpty)
                        .foregroundStyle(field.text.isEmpty ? Color(nsColor: .tertiaryLabelColor) : colour)
                        .lineLimit(field.container ? 2 : 12).truncationMode(.tail)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if field.container { Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
                }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(field.edited ? Color(nsColor: ValueColors.pendingFill) : Color.primary.opacity(hovering && !inPlace ? 0.08 : 0.04),
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(problem != nil ? Color.red : focused ? Color.accentColor : Color(nsColor: .separatorColor), lineWidth: focused || problem != nil ? 1 : 0.5))
            .contentShape(Rectangle())
            .onTapGesture { if inPlace { focused = true } else { open() } }
            if let problem { Text(verbatim: problem).font(.caption).foregroundStyle(.red).lineLimit(3) }
        }
        .onHover { hovering = $0 }
        .onAppear { draft = field.text }
        .onChange(of: field.text) { _, new in if !focused { draft = new } }
        .onChange(of: focused) { _, now in if !now { save() } }
        .help(field.container ? String(format: L("Open %@"), field.name)
              : !inPlace ? L("Edit Value…")
              : field.isString ? L("Text, saved as typed. Return stages it, ⌥Return adds a line, Escape puts it back.")
              : L("Shell syntax: null, 42, true, ISODate('…'), or 'text' in quotes. Return stages it, Escape puts it back."))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text(verbatim: field.name))
    }

    private func save() {
        guard inPlace, draft != field.text else { problem = nil; return }
        problem = commit(draft)
    }
}
