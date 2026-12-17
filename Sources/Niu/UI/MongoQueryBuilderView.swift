import SwiftUI

/// The query builder's popover (the wand beside the find field): conditions, the fields to return and the sort, each
/// field picked from those of the documents on the page or typed. It shows the find it would write; Apply puts it in
/// the find, projection and sort fields and runs it.
struct MongoQueryBuilderView: View {
    @Bindable var model: MongoCollectionModel
    let close: () -> Void

    private var known: [(path: String, sample: BSON)] { MongoQueryBuilder.fields(model.docs) }

    var body: some View {
        let known = known
        let samples = Dictionary(known.map { ($0.path, $0.sample) }, uniquingKeysWith: { a, _ in a })
        let texts = MongoQueryBuilder.texts(model.builder, samples: samples)
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Conditions").font(.headline)
                Spacer()
                SegmentedPicker(selection: $model.builder.any, options: [(false, L("Match all (AND)")), (true, L("Match any (OR)"))])
                    .controlSize(.small)
            }
            VStack(spacing: 6) {
                ForEach($model.builder.conditions) { $c in
                    HStack(spacing: 6) {
                        FieldBox(text: $c.field, known: known)
                        Picker("", selection: $c.op) {
                            ForEach(MongoQueryBuilder.Op.allCases, id: \.self) { Text(verbatim: $0.title).tag($0) }
                        }
                        .labelsHidden().valuePopUp().frame(width: 130)
                        TextField("", text: $c.value, prompt: Text(verbatim: c.op == .inList ? L("values, separated by commas") : L("Value")))
                            .textFieldStyle(.roundedBorder).font(Theme.codeMono)
                            .disabled(!c.op.takesValue).opacity(c.op.takesValue ? 1 : 0.4)
                            .onSubmit(apply)
                        if case .datetime? = samples[c.field.trimmingCharacters(in: .whitespaces)], [.eq, .ne, .gt, .gte, .lt, .lte].contains(c.op) {
                            DateWordMenu { c.value = $0 }
                        }
                        Button { model.builder.conditions.removeAll { $0.id == c.id } } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).iconControl(L("Remove Condition"))
                            .disabled(model.builder.conditions.count == 1)
                    }
                }
            }
            Button { model.builder.conditions.append(.init()) } label: { Label("Add Condition", systemImage: "plus") }
                .controlSize(.small)

            Divider()
            HStack(alignment: .firstTextBaseline) {
                Text("Fields returned").font(.headline)
                Spacer()
                Toggle("Hide _id", isOn: $model.builder.hideID).toggleStyle(.checkbox).controlSize(.small)
                FieldPicker(known: known, exclude: model.builder.projected, pick: { model.builder.projected.append($0) }) {
                    Label("Add Field", systemImage: "plus")
                }
                .controlSize(.small).fixedSize()
            }
            if model.builder.projected.isEmpty {
                Text("All fields are returned.").font(.callout).foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(model.builder.projected, id: \.self) { f in
                            HStack(spacing: 4) {
                                Text(verbatim: f).font(.callout)
                                Button { model.builder.projected.removeAll { $0 == f } } label: { Image(systemName: "xmark") }
                                    .buttonStyle(.borderless).font(.caption2).iconControl(String(format: L("Remove %@"), f))
                            }
                            .padding(.horizontal, 8).padding(.vertical, 3)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                        }
                    }
                }
            }

            Divider()
            HStack {
                Text("Sort").font(.headline)
                Spacer()
                Button { model.builder.sort.append(.init()) } label: { Label("Add Sort Field", systemImage: "plus") }.controlSize(.small)
            }
            if model.builder.sort.isEmpty {
                Text("In the server's own order.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach($model.builder.sort) { $k in
                HStack(spacing: 6) {
                    FieldBox(text: $k.field, known: known)
                    SegmentedPicker(selection: $k.ascending, options: [(true, L("Ascending")), (false, L("Descending"))]).controlSize(.small)
                    Button { model.builder.sort.removeAll { $0.id == k.id } } label: { Image(systemName: "minus.circle") }
                        .buttonStyle(.borderless).iconControl(L("Remove Sort Field"))
                }
            }

            Divider()
            HStack(spacing: 8) {
                Text("Limit").font(.headline)
                TextField("", text: $model.builder.limit, prompt: Text(verbatim: String(model.limit)))
                    .textFieldStyle(.roundedBorder).font(Theme.codeMono).frame(width: 80).onSubmit(apply)
                Text("documents per page").font(.callout).foregroundStyle(.secondary)
                Spacer()
            }

            Divider()
            VStack(alignment: .leading, spacing: 2) {
                preview("find", texts.filter)
                if !texts.projection.isEmpty { preview("projection", texts.projection) }
                if !texts.sort.isEmpty { preview("sort", texts.sort) }
            }
            HStack {
                Text("Fields come from the documents on this page; any other path can be typed.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("Clear") { model.builder = .init() }
                Button("Apply", action: apply).keyboardShortcut(.defaultAction).primaryButton()
            }
        }
        .padding(16)
        .frame(width: 620)
    }

    private func preview(_ label: String, _ text: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(verbatim: label).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary).frame(width: 74, alignment: .trailing)
            Text(verbatim: text).font(Theme.codeMono).textSelection(.enabled).lineLimit(4).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func apply() {
        model.applyBuilder()
        close()
    }
}

/// A field's path: typed, or picked from the fields known (each with its type).
private struct FieldBox: View {
    @Binding var text: String
    let known: [(path: String, sample: BSON)]

    var body: some View {
        HStack(spacing: 2) {
            TextField("", text: $text, prompt: Text("Field")).textFieldStyle(.roundedBorder).font(Theme.codeMono)
            FieldPicker(known: known, current: text, pick: { text = $0 }) { Image(systemName: "chevron.down") }
                .buttonStyle(.borderless).fixedSize().iconControl(L("Choose a Field"))
        }
        .frame(width: 210)
    }
}

/// One of the fields known, for `FieldPicker`'s list.
private struct FieldChoice: Identifiable {
    let path: String
    let type: String
    var id: String { path }
}

/// A button that opens the fields known as a list that typing filters (`SearchList`): each path with its type.
private struct FieldPicker<Label: View>: View {
    let known: [(path: String, sample: BSON)]
    var exclude: [String] = []
    var current = ""
    let pick: (String) -> Void
    @ViewBuilder var label: () -> Label
    @State private var open = false

    var body: some View {
        Button(action: { open = true }, label: label)
            .appPopover(isPresented: $open, arrowEdge: .bottom) {
                let all = known.filter { !exclude.contains($0.path) }.map { FieldChoice(path: $0.path, type: MongoDrill.typeLabel($0.sample)) }
                SearchList(prompt: L("Filter fields"), width: 400, maxHeight: 340,
                           entries: { q in q.isEmpty ? all : all.filter { $0.path.localizedCaseInsensitiveContains(q) } },
                           isCurrent: { $0.path == current },
                           noMatch: { q, list in list.isEmpty ? String(format: L("No field matches “%@”."), q) : nil },
                           onPick: { open = false; pick($0.path) },
                           accessory: { EmptyView() }) { f in
                    Text(verbatim: f.path).font(Theme.tableMono).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 12)
                    Text(verbatim: f.type).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
    }
}
