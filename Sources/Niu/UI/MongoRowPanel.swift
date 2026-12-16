import SwiftUI

/// The panel beside the MongoDB Table view's grid, as the Row panel of a table: the selected document field by field
/// (at a drilled level, the selected row's value). A scalar is edited as its cell is (`$set`, staged); a nested
/// document or array says what it holds and opens as a level of the Table view, the breadcrumb leading back.
struct MongoRowPanel: View {
    @Bindable var model: MongoCollectionModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider().bandDivider()
            if model.panelHasRow {
                let fields = model.panelFields
                if fields.shown.isEmpty {
                    note(String(format: L("No field matches “%@”."), model.detailSearch.trimmingCharacters(in: .whitespaces)))
                } else {
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 10) {
                            ForEach(fields.shown) { f in
                                MongoPanelField(field: f) { model.openPanelField(f) }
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
            .padding(.horizontal, 10).padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .chromeSurface()
    }
}

/// One field of the panel: its name and type, and its value in the grid's colours. A nested document or array shows
/// what it holds (its type and count, and the start of its content) with a chevron, and opens on a click.
private struct MongoPanelField: View {
    let field: MongoCollectionModel.PanelField
    let open: () -> Void
    @State private var hovering = false

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(verbatim: field.name).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Text(verbatim: field.type).font(.caption).foregroundStyle(.tertiary).lineLimit(1)
                Spacer(minLength: 0)
            }
            HStack(spacing: 6) {
                Text(verbatim: field.text.isEmpty ? L("empty string") : field.text)
                    .font(.system(.callout, design: .monospaced))
                    .italic(field.text.isEmpty || field.kind == .null)
                    .foregroundStyle(field.text.isEmpty ? Color(nsColor: .tertiaryLabelColor)
                                     : field.container ? Color.secondary : Color(nsColor: DataGrid.Coordinator.color(field.kind)))
                    .lineLimit(field.container ? 2 : 6).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if field.container { Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .background(Color.primary.opacity(hovering ? 0.08 : 0.04), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5))
        }
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture(perform: open)
        .help(field.container ? String(format: L("Open %@"), field.name) : L("Edit Value…"))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: field.name))
        .accessibilityValue(Text(verbatim: field.container ? field.type : field.text))
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, open)
    }
}
