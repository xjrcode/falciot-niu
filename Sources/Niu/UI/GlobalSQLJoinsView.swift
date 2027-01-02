import SwiftUI

/// The join check's sentences.
enum GlobalSQLJoinText {
    /// 1 orders → up to 2 payments
    static func short(_ r: GlobalSQLJoins.Repeat) -> String { ratio(r.one, r.most, r.many) }

    static func ratio(_ one: String, _ n: Int, _ many: String) -> String {
        String(format: L("1 %@ → up to %@ %@"), one, n.formatted(), many)
    }

    static func sum(_ s: GlobalSQLJoins.Sum) -> String {
        let of = s.of.joined(separator: " + ")
        let text = String(format: L("%@ counts %@ rows of %@ more than once"), s.expression, s.rows.formatted(), of)
        return s.cause.map { text + ": " + ratio(of, s.most, $0) } ?? text
    }

    static func advice(_ s: GlobalSQLJoins.Sum) -> String? {
        s.cause.map { String(format: L("Group %@ in a block of its own, one row per key, before the JOIN."), $0) }
    }

    static func near(_ n: GlobalSQLJoins.Near) -> String {
        String(format: L("%@ = %@: %@ values did not match only for their case, accents or trailing spaces"), n.left, n.right, n.count.formatted())
    }
}

/// Above the result: what the joins did that changes it.
struct GlobalSQLJoinWarnings: View {
    let model: GlobalSQLModel
    let report: GlobalSQLJoins.Report

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(report.sums.prefix(2), id: \.expression) { s in
                    Text(verbatim: GlobalSQLJoinText.sum(s)).lineLimit(2).textSelection(.enabled)
                }
                ForEach(Array(report.nears.prefix(2).enumerated()), id: \.offset) { _, n in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(verbatim: GlobalSQLJoinText.near(n)).lineLimit(2).textSelection(.enabled)
                        if let fix = n.fix { MatchButton(model: model, fix: fix) }
                    }
                }
            }
            .font(.callout)
            Spacer(minLength: 0)
            Button("Details") { model.showJoins = true }.controlSize(.small)
            Button { model.joinWarningsHidden = true } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).iconControl(L("Dismiss"))
        }
        .padding(.horizontal, 12).padding(.vertical, 6)
    }
}

private struct MatchButton: View {
    let model: GlobalSQLModel
    let fix: GlobalSQLJoins.Fix

    var body: some View {
        Button("Match Them") { model.matchKeys(fix) }
            .controlSize(.small)
            .help("Adds COLLATE AI_CI to the comparison, which ignores case, accents and trailing spaces, and runs the final statement again")
    }
}

/// The Joins popover: each join's rows per row, with the ones that matched the most, and the values left apart.
struct GlobalSQLJoinList: View {
    let model: GlobalSQLModel
    let report: GlobalSQLJoins.Report

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(report.sums, id: \.expression) { s in
                    section("exclamationmark.triangle.fill", .orange, GlobalSQLJoinText.sum(s)) {
                        if let a = GlobalSQLJoinText.advice(s) { Text(verbatim: a).font(.callout).foregroundStyle(.secondary) }
                    }
                }
                ForEach(Array(report.nears.enumerated()), id: \.offset) { _, n in
                    section("exclamationmark.triangle.fill", .orange, GlobalSQLJoinText.near(n)) {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(n.examples.enumerated()), id: \.offset) { _, p in
                                HStack(spacing: 8) {
                                    Text(verbatim: "“\(p.left)”").help(p.left)
                                    Text(verbatim: "≠").foregroundStyle(.secondary)
                                    Text(verbatim: "“\(p.right)”").help(p.right)
                                }
                                .font(.callout).lineLimit(1).truncationMode(.middle)
                            }
                            more(n.count - n.examples.count)
                        }
                        .textSelection(.enabled)
                        if let fix = n.fix { MatchButton(model: model, fix: fix) }
                    }
                }
                ForEach(Array(report.repeats.enumerated()), id: \.offset) { _, r in
                    section("arrow.triangle.branch", .secondary, GlobalSQLJoinText.short(r)) {
                        Text(verbatim: String(format: L("%@ rows of %@ matched more than one"), r.rows.formatted(), r.one)).font(.callout).foregroundStyle(.secondary)
                        Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 2) {
                            GridRow {
                                Text(verbatim: r.one + "." + r.key)
                                Text(verbatim: r.many).gridColumnAlignment(.trailing)
                            }
                            .font(.caption).foregroundStyle(.secondary)
                            ForEach(Array(r.examples.enumerated()), id: \.offset) { _, e in
                                GridRow {
                                    Text(verbatim: e.key).lineLimit(1).truncationMode(.middle)
                                    Text(verbatim: e.rows.formatted())
                                }
                                .font(.callout.monospaced())
                            }
                        }
                        .textSelection(.enabled)
                        more(r.rows - r.examples.count)
                    }
                }
                if report.complete, report.repeats.isEmpty, report.warnings == 0 {
                    section("checkmark.circle.fill", .green, L("Each row matched one row at most")) { EmptyView() }
                }
                if !report.complete {
                    section("clock", .secondary, L("Not every join was looked at: it was taking too long")) { EmptyView() }
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(width: 460)
        .frame(maxHeight: 420)
        .fixedSize(horizontal: false, vertical: true)
        .environment(\.locale, Localization.locale)
    }

    private func section<Content: View>(_ symbol: String, _ colour: Color, _ title: String, @ViewBuilder _ content: () -> Content) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: symbol).foregroundStyle(colour).frame(width: 16).accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(verbatim: title).fontWeight(.medium).fixedSize(horizontal: false, vertical: true)
                content()
            }
        }
    }

    @ViewBuilder private func more(_ n: Int) -> some View {
        if n > 0 { Text(verbatim: String(format: L("and %@ more"), n.formatted())).font(.caption).foregroundStyle(.secondary) }
    }
}
