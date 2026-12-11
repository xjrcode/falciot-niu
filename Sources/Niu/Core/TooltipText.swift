import Foundation

/// The text of a tooltip for a long value: its real line breaks (a cell shows `↵` on one line; the tooltip breaks the
/// line), at most `maxLines` lines, each at most `lineChars` characters, and `maxChars` in all, with an ellipsis
/// wherever something was left out. Windows (`\r\n`) and old Mac (`\r`) line ends count as one break.
enum TooltipText {
    static func make(_ s: String, maxLines: Int = 20, lineChars: Int = 160, maxChars: Int = 1500) -> String {
        // Only the start of a very long value is looked at (a cell's value can be megabytes).
        let head = s.prefix(maxChars * 2)
        var cut = head.endIndex < s.endIndex
        let normalized = String(head).replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        var lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        if lines.count > maxLines {
            lines = Array(lines.prefix(maxLines))
            cut = true
        }
        lines = lines.map { $0.count > lineChars ? String($0.prefix(lineChars)) + "…" : $0 }
        var out = ""
        for (i, line) in lines.enumerated() {
            let piece = (i == 0 ? "" : "\n") + line
            if out.count + piece.count > maxChars {
                out += String(piece.prefix(max(0, maxChars - out.count)))
                cut = true
                break
            }
            out += piece
        }
        if cut { out += out.hasSuffix("\n") || out.isEmpty ? "…" : "\n…" }
        return out
    }
}
