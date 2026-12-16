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
                Menu {
                    ForEach(known.filter { !model.builder.projected.contains($0.path) }, id: \.path) { f in
                        Button(f.path) { model.builder.projected.append(f.path) }
                    }
                } label: { Label("Add Field", systemImage: "plus") }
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
            VStack(alignment: .leading, spacing: 2) {
                preview("find", texts.filter)
                if !texts.projection.isEmpty { preview("projection", texts.projection) }
                if !texts.sort.isEmpty { preview("sort", texts.sort) }
            }
            HStack {
                Text("Fields come from the documents on this page; any other path can be typed. The limit is the page size, in the bottom bar.")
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
            Menu {
                ForEach(known, id: \.path) { f in
                    Button { text = f.path } label: { Text(verbatim: f.path + "  —  " + MongoDrill.typeLabel(f.sample)) }
                }
            } label: { Image(systemName: "chevron.down") }
            .menuIndicator(.hidden).fixedSize().iconControl(L("Choose a Field"))
        }
        .frame(width: 210)
    }
}
