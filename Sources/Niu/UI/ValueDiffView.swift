import SwiftUI
import AppKit

/// A value before and after a change, with only the characters that change emphasised (`TextDiff`): removed ones on
/// a strong red, added ones on a strong green, in the primary text colour; the unchanged rest of a changed value on a
/// faint tint of the same colour. Values with little in common are emphasised whole (see `TextDiff.isWhole`). Two layouts:
/// - columns: the old value, then the new one beside it;
/// - inline: the old value struck through in red, then the new one in green, on one line.
/// A missing value (a field added or removed) reads as `missing`.
struct ValueDiffView: View {
    let before: String?
    let after: String?
    var inline = false
    /// Shown for a value that is not there.
    var missing = L("(no field)")
    /// Shown instead of the new value of a document to be deleted.
    var afterLabel: String? = nil
    var font = Font.system(size: 12, design: .monospaced)
    /// Lines a value may take before it is cut.
    var lines = 2

    static let removedBackground = Color(nsColor: .systemRed).opacity(0.42)
    static let addedBackground = Color(nsColor: .systemGreen).opacity(0.42)
    /// The unchanged characters of a value that changed.
    static let removedFaint = Color(nsColor: .systemRed).opacity(0.10)
    nonisolated static let addedFaint = Color(nsColor: .systemGreen).opacity(0.10)
    static let removedText = Color(nsColor: .systemRed)
    static let addedText = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? .systemGreen : NSColor(srgbRed: 0.10, green: 0.50, blue: 0.20, alpha: 1)
    })

    var body: some View {
        let d = TextDiff.diff(TextDiff.oneLine(before ?? ""), TextDiff.oneLine(after ?? ""))
        if inline {
            Text(inlineText(d)).font(font).lineLimit(lines).truncationMode(.tail).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(side(d.before, present: before != nil, removed: true, struck: false))
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(afterSide(d))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .font(font).lineLimit(lines).truncationMode(.tail).textSelection(.enabled)
        }
    }

    private func afterSide(_ d: TextDiff.Result) -> AttributedString {
        if let afterLabel { return label(afterLabel) }
        return side(d.after, present: after != nil, removed: false, struck: false)
    }

    private func label(_ s: String) -> AttributedString {
        var a = AttributedString(s)
        a.foregroundColor = .secondary
        a.font = .system(size: 11).italic()
        return a
    }

    /// One side. `removed`: the old value (changed parts on red), else the new one (on green).
    private func side(_ segs: [TextDiff.Segment], present: Bool, removed: Bool, struck: Bool) -> AttributedString {
        guard present else { return label(missing) }
        if segs.isEmpty { return label(L("(empty)")) }
        var out = AttributedString()
        let changed = segs.contains { $0.kind == .removed || $0.kind == .added }
        for s in segs {
            var a = AttributedString(s.text)
            switch s.kind {
            case .same:
                if struck || changed { a.foregroundColor = removed ? Self.removedText : Self.addedText }
                if changed { a.backgroundColor = removed ? Self.removedFaint : Self.addedFaint }
            case .removed:
                a.backgroundColor = Self.removedBackground
                a.foregroundColor = Color(nsColor: .labelColor)
            case .added:
                a.backgroundColor = Self.addedBackground
                a.foregroundColor = Color(nsColor: .labelColor)
            case .elided:
                a.foregroundColor = .secondary
            }
            if struck && s.kind != .elided { a.strikethroughStyle = .single }
            out += a
        }
        return out
    }

    /// An empty `missing` leaves the missing side out (an inserted row has only its new values).
    private func inlineText(_ d: TextDiff.Result) -> AttributedString {
        var parts: [AttributedString] = []
        if before != nil { parts.append(side(d.before, present: true, removed: true, struck: true)) }
        else if !missing.isEmpty { parts.append(label(missing)) }
        if let afterLabel { parts.append(label(afterLabel)) }
        else if after != nil { parts.append(side(d.after, present: true, removed: false, struck: false).recoloured(Self.addedText)) }
        else if !missing.isEmpty { parts.append(label(missing)) }
        var out = AttributedString()
        for (i, p) in parts.enumerated() {
            if i > 0 { out += AttributedString("  ") }
            out += p
        }
        return out
    }
}

private extension AttributedString {
    /// Unchanged parts of the new value in green too (inline layout: the whole new value reads as added).
    func recoloured(_ c: Color) -> AttributedString {
        var a = self
        for run in a.runs where (run.backgroundColor == nil || run.backgroundColor == ValueDiffView.addedFaint) && run.foregroundColor != .secondary {
            a[run.range].foregroundColor = c
        }
        return a
    }
}

/// The fields of a pending change under its statement in Review Changes: name, then the value before and after.
struct PendingFieldsView: View {
    let fields: [PendingField]
    /// At most this many; the rest are counted.
    static let shown = 8

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(fields.prefix(Self.shown).enumerated()), id: \.offset) { _, f in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(verbatim: f.name).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle).frame(maxWidth: 160, alignment: .leading)
                    ValueDiffView(before: f.before, after: f.after, inline: true, font: .system(size: 11, design: .monospaced))
                }
            }
            if fields.count > Self.shown {
                Text(verbatim: String(format: L("and %d more"), fields.count - Self.shown)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}
