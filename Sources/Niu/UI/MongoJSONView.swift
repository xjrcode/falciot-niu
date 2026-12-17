import SwiftUI
import AppKit

// The JSON view of documents: relaxed Extended JSON, coloured, with line numbers and folding. Read-only.
//
// The full text and its tokens are built once per result, off the main thread. What the text view shows is that text
// with the collapsed objects and arrays replaced by a placeholder: a row table says which original line each shown row
// starts with and whether it is collapsed. A fold or unfold replaces only the rows it changes. The gutter numbers rows
// with their original line numbers (collapsed ranges skip numbers), so they match what Copy gives.
//
// The colours are not stored in the text: the layout manager asks for them when it draws (`colourRun`), so only
// what is on screen is coloured, whatever the size of the result. A text holding one colour run per token makes AppKit
// copy its run table once per run when it is set (minutes for a 10 MB document).

extension NSAttributedString.Key {
    /// On a collapsed row's placeholder and count: the original line of the fold (a click there unfolds it).
    static let jsonFold = NSAttributedString.Key("NiuJSONFold")
}

/// The colours of JSON and code (the JSON view, the cards, the editors and the MongoDB filter), close to Xcode's default
/// light / dark themes and the same as Falciot Vola's: in running text every kind needs a hue of its own, so they are not
/// the Tree's and the Table's (`ValueColors`), where the columns already tell the values apart. Punctuation is the text
/// colour. Every colour is at least 4.5:1 on the content and on the fills of a changed or deleted value, and each kind
/// is clearly apart from the others (checked by the self-test).
enum JSONColors {
    static let key = Palette.dynamic(0x0F68A0, 0x5DB8DB)
    static let string = Palette.dynamic(0xC41A16, 0xFC6A5D)
    static let number = Palette.dynamic(0x1C00CF, 0xD0BF69)
    static let keyword = Palette.dynamic(0x9B2393, 0xFC5FA3)
    static let objectId = Palette.dynamic(0x0B6B66, 0x67D6A8)
    static let date = Palette.dynamic(0x8A5300, 0xFD8F3F)
    /// A MongoDB operator (`$gt`) in shell syntax.
    static let operatorName = Palette.dynamic(0x815F03, 0xBF8555)

    static func color(_ k: EJSONLayout.Kind) -> NSColor {
        switch k {
        case .key: return key
        case .string: return string
        case .number: return number
        case .keyword: return keyword
        case .objectId: return objectId
        case .date: return date
        case .other: return .labelColor
        }
    }

    /// The editor's spans (`JSONHighlight`): null as true / false, as the JSON view shows it.
    static func color(_ k: ValueColors.Kind) -> NSColor {
        switch k {
        case .key: return key
        case .string: return string
        case .number: return number
        case .bool, .null: return keyword
        case .objectId: return objectId
        case .date: return date
        case .other: return .labelColor
        }
    }

    /// Every kind, for the self-test: the text colour stands for punctuation.
    static let all: [(String, NSColor)] = [("punctuation", .labelColor), ("key", key), ("string", string),
                                           ("number", number), ("true/false/null", keyword),
                                           ("ObjectId", objectId), ("date", date)]

    /// `color(_:)` of every token kind, made once (asked for each run drawn).
    static let byKind: [EJSONLayout.Kind: NSColor] = Dictionary(uniqueKeysWithValues: [EJSONLayout.Kind.key, .string, .number, .keyword,
                                                                                       .objectId, .date, .other].map { ($0, color($0)) })

    static func font() -> NSFont { CodeFont.ns(.code) }
}

/// What the shown text is drawn with, made on the main thread and handed to the builder.
struct JSONTextStyle: @unchecked Sendable {
    let font: NSFont
    let cursor: NSCursor
    /// Strings show their line breaks as lines (`JSONFoldController.softBreaks`).
    var lineBreaks = false
    @MainActor static func current() -> JSONTextStyle {
        JSONTextStyle(font: JSONColors.font(), cursor: .pointingHand, lineBreaks: TablePrefs.value.mongoJSONLineBreaks)
    }
}

/// How far the JSON view is in laying out a result, for the overlay that says so (`JSONBuildingOverlay`).
/// What a bar's one fold button shows (`FoldAllButton`): whether something is folded (the JSON view) or open (the
/// tree). Written by the view's controller each time it changes, read by SwiftUI.
@Observable @MainActor
final class FoldState {
    var on = false
    func set(_ v: Bool) { if on != v { on = v } }
}

/// One button in place of Collapse All and Expand All: it offers the one that does something now.
struct FoldAllButton: View {
    /// Expand All is the one to offer.
    let expands: Bool
    /// The tooltips, when they say more than the label.
    var expandHelp: String?
    var collapseHelp: String?
    let expand: () -> Void
    let collapse: () -> Void

    var body: some View {
        let label = expands ? L("Expand All") : L("Collapse All")
        Button { if expands { expand() } else { collapse() } } label: {
            Image(systemName: expands ? "rectangle.expand.vertical" : "rectangle.compress.vertical")
        }
        .iconControl(label, help: expands ? expandHelp : collapseHelp)
    }
}

@Observable @MainActor
final class JSONBuildProgress {
    /// Shown: set 50 ms after the work starts, so what takes no time shows nothing.
    var shown = false { didSet { if shown, !oldValue { shownAt = Date() } } }
    /// When `shown` last became true (the checks time it against the switch to JSON).
    @ObservationIgnored private(set) var shownAt: Date?
    /// Documents laid out, of `total` (0: no count, a spinner alone).
    var done = 0
    var total = 0
}

@MainActor
final class JSONFoldController: NSObject {
    let progress = JSONBuildProgress()
    private(set) var layout: EJSONLayout?
    /// `layout.text` as UTF-16 (the offsets are UTF-16 units).
    private var full: NSString = ""
    private var docs: [BSONDocument] = []
    /// Lines shown as changed or to be deleted (see `markedLines`).
    private var editedLines: Set<Int> = []
    private var deletedLines: Set<Int> = []
    private(set) var collapsed: Set<Int> = [] { didSet { foldState.set(!collapsed.isEmpty) } }
    /// On while something is folded: the bar then offers Expand All.
    let foldState = FoldState()
    private var rows = Rows()
    private var rowLine: [Int] { rows.line }
    private var rowStart: [Int] { rows.start }
    private var rowFolded: [Bool] { rows.folded }
    private var shownLength: Int { rows.length }
    /// The result version shown, or being built.
    private(set) var version = -1
    /// The find it belongs to (see `MongoJSONView.result`).
    var result: Int?
    private(set) var building = false {
        didSet {
            guard building != oldValue else { return }
            if !building { progress.shown = false; return }
            // A page that will clearly take a while shows its progress at once: a timer would fire only after the
            // switch's own render, which can hold the main thread 60–90 ms.
            if pageIsHeavy { progress.shown = true; return }
            let v = version
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(50))
                if let self, self.building, self.version == v { self.progress.shown = true }
            }
        }
    }
    weak var textView: JSONTextView?
    weak var gutter: JSONGutter?
    var onEditDocument: ((Int) -> Void)?
    /// Edit Value… on a field's line: the document and the field's dotted path.
    var onEditValue: ((Int, String) -> Void)?
    var onPaste: (() -> Void)?
    /// Staged edits shown (see `markedLines`).
    private(set) var marks = MongoMarks()
    /// Collapsed lines holding a staged change: their placeholder is marked.
    private var foldsWithChanges: Set<Int> = []

    nonisolated static let placeholder = " … "
    nonisolated private static let placeholderLength = (placeholder as NSString).length
    /// Above this many lines a new result opens with every document collapsed to one line.
    nonisolated static let collapseAbove = 100_000

    var rowCount: Int { rowLine.count }
    func line(ofRow r: Int) -> Int { rowLine[r] }
    func start(ofRow r: Int) -> Int { rowStart[r] }
    func isFolded(row r: Int) -> Bool { rowFolded[r] }
    func hasFold(row r: Int) -> Bool { layout?.folds[rowLine[r]] != nil }
    func row(atDisplayOffset d: Int) -> Int { rowStart.isEmpty ? 0 : EJSONLayout.lastIndex(rowStart, notAbove: d) }

    // MARK: building

    func makeScrollView() -> NSScrollView {
        let storage = NSTextStorage()
        let lm = NSLayoutManager()
        lm.allowsNonContiguousLayout = true
        storage.addLayoutManager(lm)
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        lm.addTextContainer(container)
        let tv = JSONTextView(frame: .zero, textContainer: container)
        tv.controller = self
        tv.isEditable = false
        tv.isSelectable = true
        tv.isRichText = false
        // No text checking of any kind: on a read-only page of JSON it only costs (the first check alone sets up the
        // spell checker, about 30 ms on the main thread; on a 300 MB page each check walks the text).
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticDataDetectionEnabled = false
        tv.isAutomaticLinkDetectionEnabled = false
        tv.isAutomaticTextCompletionEnabled = false
        tv.enabledTextCheckingTypes = 0
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.drawsBackground = true
        tv.backgroundColor = .textBackgroundColor
        tv.textContainerInset = NSSize(width: 4, height: 6)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.minSize = .zero
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.font = JSONColors.font()
        tv.setAccessibilityLabel(L("Documents as JSON"))
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.documentView = tv
        let g = JSONGutter(scrollView: scroll, orientation: .verticalRuler)
        g.controller = self
        g.clientView = tv
        // macOS 14+ views draw outside their bounds unless told not to: the ruler's edge line would cross the window.
        g.clipsToBounds = true
        scroll.clipsToBounds = true
        scroll.verticalRulerView = g
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        textView = tv
        gutter = g
        lm.delegate = g
        if layout != nil { renderAll(keepingTopLine: nil) }
        return scroll
    }

    /// Shows `docs` as result `version`; the same version again keeps what is collapsed. `keep`: the same result with
    /// staged edits applied or taken back: what is collapsed (by document and path) and the line at the top stay.
    /// The page being laid out has more than `heavyNodes` values (set before `building`).
    private var pageIsHeavy = false
    /// About 25 ms of layout (about 8.7 million values a second, measured on a page of fifty 10 MB documents).
    nonisolated static let heavyNodes = 200_000

    /// Whether `docs` hold more than `limit` values, counting no further than that (a few ms at most). Pure.
    nonisolated static func heavy(_ docs: [BSONDocument], limit: Int = heavyNodes) -> Bool {
        var n = 0
        func walk(_ v: BSON) -> Bool {
            n += 1
            if n > limit { return true }
            switch v {
            case .document(let d): for e in d.elements where walk(e.value) { return true }
            case .array(let a): for x in a where walk(x) { return true }
            default: break
            }
            return false
        }
        for d in docs { for e in d.elements where walk(e.value) { return true } }
        return false
    }

    func show(_ docs: [BSONDocument], version: Int, marks: MongoMarks = MongoMarks(), keep: Bool = false) {
        guard version != self.version else { return }
        self.version = version
        pageIsHeavy = Self.heavy(docs)
        progress.done = 0
        progress.total = docs.count > 1 ? docs.count : 0
        building = true
        let list = docs
        let keptFolds = keep ? foldKeys(collapsed) : nil
        let keptTop = keep ? topLine().flatMap { foldKeys([$0]).first } : nil
        let style = JSONTextStyle.current()
        let counter = progress
        let report: @Sendable (Int) -> Void = { n in
            Task { @MainActor in if self.version == version, n > counter.done { counter.done = n } }
        }
        Task {
            let p = await Self.prepare(list, marks: marks, keptFolds: keptFolds, keptTop: keptTop, style: style, progress: report)
            guard self.version == version else { return }
            MainStallWatch.section("json: put the result") {
            self.docs = list
            self.layout = p.layout
            self.full = p.full
            self.marks = marks
            self.collapsed = p.collapsed
            self.foldsWithChanges = p.changedFolds
            self.editedLines = p.edited
            self.deletedLines = p.deleted
            self.building = false
            self.apply(p.rows)
            guard let tv = self.textView, let storage = tv.textStorage else { return }
            storage.setAttributedString(p.text)
            self.gutter?.updateThickness(lines: p.layout.lineCount)
            self.gutter?.refresh()
            if let top = p.top {
                self.scroll(toLine: top)
            } else {
                tv.setSelectedRange(NSRange(location: 0, length: 0))
                tv.scroll(.zero)
            }
            }
            // The setting changed while this was being built.
            self.lineBreaks = style.lineBreaks
            self.setLineBreaks(TablePrefs.value.mongoJSONLineBreaks)
        }
    }

    /// What a new result shows, built off the main thread: the layout, the text as UTF-16, what is collapsed, the rows
    /// and the shown text.
    struct Prepared: @unchecked Sendable {
        var layout: EJSONLayout
        var full: NSString
        var collapsed: Set<Int>
        var changedFolds: Set<Int>
        var edited: Set<Int>
        var deleted: Set<Int>
        var rows: Rows
        var text: NSAttributedString
        var top: Int?
    }

    @concurrent nonisolated static func prepare(_ docs: [BSONDocument], marks: MongoMarks, keptFolds: Set<String>?, keptTop: String?,
                                    style: JSONTextStyle, progress: (@Sendable (Int) -> Void)? = nil) async -> Prepared {
        let made = EJSONLayout.makeForView(docs, progress: progress)
        let layout = made.layout
        // The text once, as the view keeps it (`layout.text` is empty then): it can pass a thousand million characters.
        let full = made.text ?? EJSONLayout.textStore(layout.text)
        let collapsed: Set<Int>
        if let keptFolds {
            collapsed = Set((0..<layout.lineCount).filter { layout.folds[$0] != nil && keptFolds.contains(key(layout, $0)) })
        } else {
            collapsed = layout.lineCount > collapseAbove ? depthOneFolds(layout) : []
        }
        let changed = holding(layout, marks)
        let (edited, deleted) = markedLines(layout, marks)
        let rows = makeRows(layout, collapsed)
        let text = layout.lineCount > 0
            ? render(layout, full, collapsed: collapsed, from: 0, through: layout.lineCount - 1, changedFolds: changed,
                     edited: Set(edited), deleted: Set(deleted), style: style)
            : NSAttributedString()
        let top = keptTop.flatMap { k in (0..<layout.lineCount).first { key(layout, $0) == k } }
        return Prepared(layout: layout, full: full, collapsed: collapsed, changedFolds: changed, edited: Set(edited),
                        deleted: Set(deleted), rows: rows, text: text, top: top)
    }

    /// `prepare`'s steps one by one, timed (the mongo-huge scene).
    nonisolated static func prepareTimed(_ docs: [BSONDocument]) -> String {
        var t = Date(), out: [String] = []
        func lap(_ what: String) { out.append("\(what) \(Int(Date().timeIntervalSince(t) * 1000)) ms"); t = Date() }
        let made = EJSONLayout.makeForView(docs); lap("layout and text")
        let layout = made.layout, full = made.text ?? EJSONLayout.textStore(layout.text)
        let collapsed = layout.lineCount > collapseAbove ? depthOneFolds(layout) : []; lap("folds")
        _ = holding(layout, MongoMarks()); _ = markedLines(layout, MongoMarks()); lap("marks")
        let rows = makeRows(layout, collapsed); lap("rows")
        _ = render(layout, full, collapsed: collapsed, from: 0, through: layout.lineCount - 1, changedFolds: [], edited: [], deleted: [],
                   style: JSONTextStyle(font: .monospacedSystemFont(ofSize: 12, weight: .regular), cursor: .arrow)); lap("render")
        _ = rows
        return out.joined(separator: ", ")
    }

    /// A line as document and path, to find it again in a new layout of the same result.
    nonisolated private static func key(_ l: EJSONLayout, _ line: Int) -> String {
        String(l.document(atLine: line) ?? -1) + "\u{1}" + (line < l.linePaths.count ? l.linePaths[line] : "")
            + (l.documentLines.contains(line) ? "\u{1}root" : "")
    }

    private func foldKeys(_ lines: Set<Int>) -> Set<String> {
        guard let l = layout else { return [] }
        return Set(lines.filter { $0 < l.lineCount }.map { Self.key(l, $0) })
    }

    // MARK: staged edits

    /// The lines that show a staged change: a changed value's lines (a document or array changed as a whole: all of
    /// them), a value inside one, and a one-line array or object holding one. Every line of a document to be deleted.
    nonisolated static func markedLines(_ l: EJSONLayout, _ marks: MongoMarks) -> (edited: [Int], deleted: [Int]) {
        guard !marks.isEmpty else { return ([], []) }
        var edited = Set<Int>(), deleted: [Int] = []
        for (d, start) in l.documentLines.enumerated() {
            let end = l.folds[start]?.endLine ?? start
            if marks.deleted.contains(d) { deleted += Array(start...end); continue }
            guard let changed = marks.changed[d]?.map(\.dotted), !changed.isEmpty else { continue }
            for line in start...end {
                let p = line < l.linePaths.count ? l.linePaths[line] : ""
                guard !p.isEmpty else { continue }
                let fold = l.folds[line]
                if changed.contains(where: { p == $0 || p.hasPrefix($0 + ".") }) {
                    edited.insert(line)
                    if let fold, changed.contains(p) { edited.formUnion(line...fold.endLine) }
                } else if fold == nil, changed.contains(where: { $0.hasPrefix(p + ".") }) {
                    edited.insert(line)
                }
            }
        }
        return (edited.sorted(), deleted)
    }

    /// Fold lines (objects and arrays over several lines, documents) with a staged change inside.
    nonisolated static func holding(_ l: EJSONLayout, _ marks: MongoMarks) -> Set<Int> {
        guard !marks.isEmpty else { return [] }
        var out = Set<Int>()
        for (d, start) in l.documentLines.enumerated() {
            guard let changed = marks.changed[d]?.map(\.dotted), !changed.isEmpty, let end = l.folds[start]?.endLine else { continue }
            out.insert(start)
            for line in start...end where l.folds[line] != nil {
                let p = line < l.linePaths.count ? l.linePaths[line] : ""
                if !p.isEmpty, changed.contains(where: { $0.hasPrefix(p + ".") || $0 == p }) { out.insert(line) }
            }
        }
        return out
    }

    /// Unfolds what hides the line of `dotted` in document `doc` (the deepest line there is for it), selects that line and
    /// scrolls to it. False when the view is not shown or the document is not there.
    @discardableResult func reveal(doc: Int, dotted: String) -> Bool {
        guard let l = layout, let tv = textView, l.documentLines.indices.contains(doc) else { return false }
        let start = l.documentLines[doc], end = l.folds[start]?.endLine ?? start
        var target = start, best = -1
        for line in start...end {
            let p = line < l.linePaths.count ? l.linePaths[line] : ""
            if p == dotted { target = line; break }
            if !p.isEmpty, dotted.hasPrefix(p + "."), p.count > best { best = p.count; target = line }
        }
        let hiding = collapsed.filter { $0 < target && (l.folds[$0]?.endLine ?? 0) >= target }
        func select() {
            let r = row(ofLine: target)
            let range = NSRange(location: rowStart[r], length: rowEnd(r) - rowStart[r])
            tv.setSelectedRange(range)
            tv.scrollRangeToVisible(range)
            tv.window?.makeFirstResponder(tv)
        }
        if hiding.isEmpty { select() } else { rerender(collapsed.subtracting(hiding), lines: nil, then: select) }
        return true
    }

    nonisolated private static func depthOneFolds(_ l: EJSONLayout) -> Set<Int> {
        var s = Set<Int>()
        for (i, f) in l.folds.enumerated() where (f?.depth ?? 0) >= 1 && f?.document ?? -1 >= 0 { s.insert(i) }
        return s
    }

    // MARK: folding

    func toggle(line: Int) {
        guard !building, let l = layout, let f = l.folds[line] else { return }
        var next = collapsed
        if next.contains(line) { next.remove(line) } else { next.insert(line) }
        rerender(next, lines: line...f.endLine) { [weak self] in
            guard let self else { return }
            self.textView?.setSelectedRange(NSRange(location: self.rowStart[self.row(ofLine: line)], length: 0))
        }
    }

    /// Every object and array inside the documents; the outer array stays open, so each document is one line.
    func collapseAll() {
        guard !building, let l = layout else { return }
        let top = topLine()
        var s = Set<Int>()
        for (i, f) in l.folds.enumerated() where (f?.depth ?? 0) >= 1 { s.insert(i) }
        rerender(s, lines: nil) { [weak self] in if let top { self?.scroll(toLine: top) } }
    }

    /// The first line in view (checks).
    var visibleTopLine: Int? { topLine() }

    func expandAll() {
        guard !building, !collapsed.isEmpty else { return }
        let top = topLine()
        rerender([], lines: nil) { [weak self] in if let top { self?.scroll(toLine: top) } }
    }

    private var lineBreaks = TablePrefs.value.mongoJSONLineBreaks

    /// Strings with their line breaks as lines, or as JSON writes them: what is shown is drawn again in place.
    func setLineBreaks(_ on: Bool) {
        guard on != lineBreaks else { return }
        lineBreaks = on
        guard !building, layout != nil else { return }
        renderAll(keepingTopLine: topLine())
    }

    /// Above this many characters shown, strings stay as JSON writes them (the pass over the text would cost too much).
    nonisolated static let softBreaksLimit = 30_000_000

    /// Turns each `\n` escape inside a string of `s` (pretty JSON, as shown) into a line break, in place and without
    /// changing its length: the two characters become a zero-width space and a line separator (U+2028, a new line
    /// of the same paragraph), `\r` before it two zero-width spaces. Offsets into the text stay what they were, so
    /// folding, colours, marks and copying (always from the JSON itself) are untouched. Returns the paragraphs changed
    /// with the column their string starts at, for a hanging indent.
    nonisolated static func softBreaks(_ s: NSMutableString) -> [(paragraph: NSRange, column: Int)] {
        let n = s.length
        guard n > 0, n <= softBreaksLimit else { return [] }
        var u = [unichar](repeating: 0, count: n)
        s.getCharacters(&u, range: NSRange(location: 0, length: n))
        var out: [(NSRange, Int)] = []
        var inString = false, lineStart = 0, column = 0, touched: Int? = nil, any = false
        var i = 0
        while i < n {
            let c = u[i]
            if c == 0x0A {   // a string never spans lines of pretty JSON: start clean on each
                if let t = touched { out.append((NSRange(location: lineStart, length: i - lineStart), t)) }
                inString = false; touched = nil; lineStart = i + 1
            } else if !inString {
                if c == 0x22 { inString = true; column = i - lineStart }
            } else if c == 0x22 {
                inString = false
            } else if c == 0x5C, i + 1 < n {
                let e = u[i + 1]
                if e == 0x6E {
                    u[i] = 0x200B; u[i + 1] = 0x2028
                    if touched == nil { touched = column }
                    any = true
                } else if e == 0x72, i + 3 < n, u[i + 2] == 0x5C, u[i + 3] == 0x6E {
                    u[i] = 0x200B; u[i + 1] = 0x200B
                }
                i += 2
                continue
            }
            i += 1
        }
        if let t = touched { out.append((NSRange(location: lineStart, length: n - lineStart), t)) }
        if any { s.setString(String(utf16CodeUnits: u, count: n)) }
        return out
    }

    private func renderAll(keepingTopLine top: Int?) {
        rerender(collapsed, lines: nil) { [weak self] in if let top { self?.scroll(toLine: top) } }
    }

    /// Above this many characters in all, what a fold, Collapse All or Expand All shows is built off the main thread
    /// (`building` meanwhile; further folds wait for it).
    nonisolated static let asyncRenderAbove = 1_000_000

    /// Shows `next` as what is collapsed: replaces the shown rows of original lines `lines` (all when nil), then `then`.
    private func rerender(_ next: Set<Int>, lines: ClosedRange<Int>?, then: @escaping () -> Void) {
        guard let l = layout, l.lineCount > 0, let tv = textView, let storage = tv.textStorage else { collapsed = next; return }
        let a = lines?.lowerBound ?? 0, b = lines?.upperBound ?? l.lineCount - 1
        let old = lines.map { displayRange(lines: $0.lowerBound, through: $0.upperBound) } ?? NSRange(location: 0, length: storage.length)
        let put = { [weak self] (text: NSAttributedString, rows: Rows) in
            guard let self else { return }
            self.collapsed = next
            self.apply(rows)
            if lines == nil { storage.setAttributedString(text) } else { storage.replaceCharacters(in: old, with: text) }
            self.gutter?.updateThickness(lines: l.lineCount)
            self.gutter?.refresh()
            then()
        }
        let full = self.full, changed = foldsWithChanges, edited = editedLines, deleted = deletedLines, style = JSONTextStyle.current()
        guard l.length >= Self.asyncRenderAbove else {
            put(Self.render(l, full, collapsed: next, from: a, through: b, changedFolds: changed, edited: edited, deleted: deleted, style: style),
                Self.makeRows(l, next))
            return
        }
        progress.done = 0
        progress.total = 0
        building = true
        let v = version
        // `full` is never changed once made (a new result gets a new one).
        let input = RenderInput(layout: l, full: full, collapsed: next, a: a, b: b, changed: changed, edited: edited, deleted: deleted, style: style)
        Task {
            let shown = await Self.renderOff(input)
            guard self.version == v else { return }
            self.building = false
            put(shown.text, shown.rows)
        }
    }

    struct Shown: @unchecked Sendable {
        var text: NSAttributedString
        var rows: Rows
    }

    struct RenderInput: @unchecked Sendable {
        let layout: EJSONLayout
        let full: NSString
        let collapsed: Set<Int>
        let a: Int, b: Int
        let changed: Set<Int>, edited: Set<Int>, deleted: Set<Int>
        let style: JSONTextStyle
    }

    @concurrent nonisolated static func renderOff(_ i: RenderInput) async -> Shown {
        Shown(text: render(i.layout, i.full, collapsed: i.collapsed, from: i.a, through: i.b, changedFolds: i.changed, edited: i.edited,
                           deleted: i.deleted, style: i.style),
              rows: makeRows(i.layout, i.collapsed))
    }

    /// Which original line each shown row starts with, where it starts in the shown text, whether it is collapsed.
    struct Rows: Sendable {
        var line: [Int] = []
        var start: [Int] = []
        var folded: [Bool] = []
        var length = 0
    }

    nonisolated static func makeRows(_ l: EJSONLayout, _ collapsed: Set<Int>) -> Rows {
        var r = Rows()
        var i = 0, off = 0
        while i < l.lineCount {
            if i > 0 { off += 1 }   // the newline before the row
            r.line.append(i)
            r.start.append(off)
            if collapsed.contains(i), let f = l.folds[i] {
                r.folded.append(true)
                off += f.prefixEnd + placeholderLength + (l.lineLength(f.endLine) - f.suffixStart) + (badge(l, f) as NSString).length
                i = f.endLine + 1
            } else {
                r.folded.append(false)
                off += l.lineLength(i)
                i += 1
            }
        }
        r.length = off
        return r
    }

    private func apply(_ r: Rows) { rows = r }

    /// The dimmed text after a collapsed row: how many fields or elements it hides, and a document's `_id`.
    nonisolated static func badge(_ l: EJSONLayout, _ f: EJSONLayout.Fold) -> String {
        let n: String
        if f.isArray { n = f.count == 1 ? L("1 item") : String(format: L("%d items"), f.count) }
        else { n = f.count == 1 ? L("1 field") : String(format: L("%d fields"), f.count) }
        if f.document >= 0, f.document < l.documentIDs.count, !l.documentIDs[f.document].isEmpty {
            return "  _id: " + l.documentIDs[f.document] + " · " + n
        }
        return "  " + n
    }

    /// Shown text of original lines `a` through `b` of `full`: plain text in the code font (the colours come when it is
    /// drawn), a placeholder and a dimmed count for each collapsed fold, and the backgrounds of staged changes. A few
    /// attribute runs whatever its length.
    nonisolated static func render(_ l: EJSONLayout, _ full: NSString, collapsed: Set<Int>, from a: Int, through b: Int,
                                   changedFolds: Set<Int>, edited: Set<Int>, deleted: Set<Int>, style: JSONTextStyle) -> NSAttributedString {
        let out = NSMutableString()
        var placeholders: [(NSRange, Int)] = []
        var badges: [(NSRange, Int)] = []
        var marks: [(range: NSRange, deleted: Bool)] = []
        let anyMarks = !edited.isEmpty || !deleted.isEmpty
        var pos = l.lineStarts[a]
        var i = a
        func slice(_ from: Int, _ to: Int) {
            if to > from { out.append(full.substring(with: NSRange(location: from, length: to - from))) }
        }
        /// Marks `length` characters of `line` at shown offset `at`; runs of marked lines become one range.
        func mark(_ line: Int, _ at: Int, _ length: Int) {
            let isDeleted = deleted.contains(line)
            guard isDeleted || edited.contains(line), length > 0 else { return }
            if let last = marks.last, last.deleted == isDeleted, NSMaxRange(last.range) + 1 == at {
                marks[marks.count - 1].range.length = at + length - last.range.location
            } else {
                marks.append((NSRange(location: at, length: length), isDeleted))
            }
        }
        while i <= b {
            guard collapsed.contains(i), let f = l.folds[i] else {
                if anyMarks { mark(i, out.length + l.lineStarts[i] - pos, l.lineLength(i)) }
                i += 1
                continue
            }
            slice(pos, l.lineStarts[i] + f.prefixEnd)
            if anyMarks { mark(i, out.length - f.prefixEnd, f.prefixEnd) }
            placeholders.append((NSRange(location: out.length, length: placeholderLength), i))
            out.append(placeholder)
            let lineEnd = l.lineStarts[f.endLine] + l.lineLength(f.endLine)
            let suffix = lineEnd - (l.lineStarts[f.endLine] + f.suffixStart)
            slice(l.lineStarts[f.endLine] + f.suffixStart, lineEnd)
            if anyMarks { mark(f.endLine, out.length - suffix, suffix) }
            let badge = badge(l, f)
            badges.append((NSRange(location: out.length, length: (badge as NSString).length), i))
            out.append(badge)
            pos = lineEnd
            i = f.endLine + 1
        }
        slice(pos, l.lineStarts[b] + l.lineLength(b))
        let hanging = style.lineBreaks ? softBreaks(out) : []
        let text = NSMutableAttributedString(string: out as String, attributes: [.font: style.font, .foregroundColor: NSColor.labelColor])
        text.beginEditing()
        if !hanging.isEmpty {
            // The lines of a string start under its first character (capped: a deep value keeps room to be read).
            let advance = ("0" as NSString).size(withAttributes: [.font: style.font]).width
            var styles: [Int: NSParagraphStyle] = [:]
            for (range, column) in hanging.prefix(20_000) {
                let col = min(column + 1, 40)
                let p = styles[col] ?? {
                    let p = NSMutableParagraphStyle()
                    p.headIndent = CGFloat(col) * advance
                    styles[col] = p
                    return p
                }()
                text.addAttribute(.paragraphStyle, value: p, range: range)
            }
        }
        for (r, line) in placeholders {
            // A collapsed value with a staged change inside: its placeholder is marked like the change.
            text.addAttributes([.foregroundColor: NSColor.secondaryLabelColor,
                                .backgroundColor: changedFolds.contains(line) ? ValueColors.pendingFill : NSColor.quaternaryLabelColor,
                                .jsonFold: line, .cursor: style.cursor], range: r)
        }
        for (r, line) in badges { text.addAttributes([.foregroundColor: NSColor.tertiaryLabelColor, .jsonFold: line], range: r) }
        for m in marks { text.addAttribute(.backgroundColor, value: m.deleted ? ValueColors.deletedFill : ValueColors.pendingFill, range: m.range) }
        text.endEditing()
        return text
    }

    // MARK: colours (when drawn)

    /// The token kind at shown offset `d` (nil between tokens and on a placeholder or count) and the shown range it
    /// goes on for. Asked by the layout manager for what it draws only.
    func colourRun(at d: Int) -> (kind: EJSONLayout.Kind?, range: NSRange)? {
        guard let l = layout else { return nil }
        return Self.colourRun(l, rows, at: d)
    }

    /// See `colourRun(at:)`. The range always holds `d` (the layout manager asks again from its end).
    nonisolated static func colourRun(_ l: EJSONLayout, _ rows: Rows, at d: Int) -> (kind: EJSONLayout.Kind?, range: NSRange)? {
        guard let run = run(l, rows, at: d) else { return nil }
        return NSLocationInRange(d, run.range) ? run : (nil, NSRange(location: d, length: 1))
    }

    nonisolated private static func run(_ l: EJSONLayout, _ rows: Rows, at d: Int) -> (kind: EJSONLayout.Kind?, range: NSRange)? {
        guard !rows.start.isEmpty, d >= 0, d < rows.length else { return nil }
        let r = EJSONLayout.lastIndex(rows.start, notAbove: d), line = rows.line[r], k = d - rows.start[r]
        let rowEnd = r + 1 < rows.start.count ? rows.start[r + 1] - 1 : rows.length
        // The part of the row that is original text: where it starts (shown), its length, where it starts (original).
        var segment = rows.start[r], length = rowEnd - rows.start[r], origin = l.lineStarts[line]
        if rows.folded[r], let f = l.folds[line] {
            let suffix = l.lineLength(f.endLine) - f.suffixStart, afterPlaceholder = f.prefixEnd + placeholderLength
            if k < f.prefixEnd {
                length = f.prefixEnd
            } else if k >= afterPlaceholder && k < afterPlaceholder + suffix {
                segment += afterPlaceholder
                length = suffix
                origin = l.lineStarts[f.endLine] + f.suffixStart
            } else {
                let from = k < afterPlaceholder ? f.prefixEnd : afterPlaceholder + suffix
                let to = k < afterPlaceholder ? afterPlaceholder : rowEnd - rows.start[r]
                return (nil, NSRange(location: rows.start[r] + from, length: max(1, to - from)))
            }
        }
        let o = origin + d - segment, end = origin + length
        guard o < end else { return (nil, NSRange(location: d, length: 1)) }
        var from = origin, to = end
        var found: EJSONLayout.Kind?
        if let t = token(l.tokens, notAfter: o) {
            let s = Int(l.tokens[t].start), e = s + Int(l.tokens[t].length)
            if o < e {
                found = l.tokens[t].kind
                from = max(s, origin); to = min(e, end)
            } else {
                from = max(e, origin)
                if t + 1 < l.tokens.count { to = min(Int(l.tokens[t + 1].start), end) }
            }
        } else if let first = l.tokens.first {
            to = min(Int(first.start), end)
        }
        return (found, NSRange(location: segment + from - origin, length: max(1, to - from)))
    }

    /// Index of the last token starting at or before `offset`.
    nonisolated static func token(_ tokens: [EJSONLayout.Token], notAfter offset: Int) -> Int? {
        guard let first = tokens.first, Int(first.start) <= offset else { return nil }
        var lo = 0, hi = tokens.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if Int(tokens[mid].start) <= offset { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    private func row(ofLine line: Int) -> Int { rowLine.isEmpty ? 0 : EJSONLayout.lastIndex(rowLine, notAbove: line) }

    private func rowEnd(_ r: Int) -> Int { r + 1 < rowStart.count ? rowStart[r + 1] - 1 : shownLength }

    private func displayRange(lines a: Int, through b: Int) -> NSRange {
        let ra = row(ofLine: a), rb = row(ofLine: b)
        return NSRange(location: rowStart[ra], length: rowEnd(rb) - rowStart[ra])
    }

    private func topLine() -> Int? {
        guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer, !rowLine.isEmpty else { return nil }
        // The view's top edge in the text container's coordinates (below its inset), a point into the first line.
        let edge = max(0, tv.visibleRect.minY - tv.textContainerOrigin.y)
        let g = lm.glyphIndex(for: NSPoint(x: 0, y: edge + 1), in: tc)
        return rowLine[row(atDisplayOffset: lm.characterIndexForGlyph(at: g))]
    }

    /// See `scroll(toLine:)`.
    nonisolated static let exactScrollLayoutLimit = 2_000_000

    private func scroll(toLine line: Int) {
        guard let tv = textView, let lm = tv.layoutManager, !rowStart.isEmpty else { return }
        let start = rowStart[row(ofLine: line)]
        guard start < shownLength else { return }
        // Up to `exactScrollLayoutLimit` characters in, everything above the line is laid out, so it lands exactly at
        // the top. Further in, only the line itself (with non-contiguous layout AppKit places it without the text above):
        // laying out 45 M characters above took seconds, and the place is then AppKit's estimate (can be a line off).
        let from = start < Self.exactScrollLayoutLimit ? 0 : start
        lm.ensureLayout(forCharacterRange: NSRange(location: from, length: start - from + 1))
        let rect = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: start), effectiveRange: nil)
        tv.scroll(NSPoint(x: 0, y: rect.minY + tv.textContainerOrigin.y))
    }

    // MARK: mapping and copying

    /// Position in the full text of shown offset `d`. Inside a placeholder a start maps to after the opening bracket and
    /// an end to the closing one, so a selection over a collapsed row copies what it hides.
    func originalOffset(_ d: Int, isEnd: Bool) -> Int {
        guard let l = layout, !rowStart.isEmpty else { return 0 }
        let r = row(atDisplayOffset: d), line = rowLine[r], k = d - rowStart[r]
        guard rowFolded[r], let f = l.folds[line] else { return min(l.lineStarts[line] + k, l.length) }
        if k <= f.prefixEnd { return l.lineStarts[line] + k }
        let afterPlaceholder = k - f.prefixEnd - Self.placeholderLength
        if afterPlaceholder < 0 { return isEnd ? l.lineStarts[f.endLine] + f.suffixStart : l.lineStarts[line] + f.prefixEnd }
        let suffix = l.lineLength(f.endLine) - f.suffixStart
        return l.lineStarts[f.endLine] + f.suffixStart + min(afterPlaceholder, suffix)
    }

    func originalText(_ range: NSRange) -> String {
        guard layout != nil else { return "" }
        let a = originalOffset(range.location, isEnd: false), b = originalOffset(NSMaxRange(range), isEnd: true)
        guard b > a else { return "" }
        return full.substring(with: NSRange(location: a, length: b - a))
    }

    var allText: String { layout?.text ?? "" }

    func line(atDisplayOffset d: Int) -> Int? { rowLine.isEmpty ? nil : rowLine[row(atDisplayOffset: d)] }

    func document(atLine line: Int) -> Int? { layout?.document(atLine: line) }

    func documentText(_ i: Int) -> String? { docs.indices.contains(i) ? MongoEJSON.pretty(docs[i]) : nil }

    /// The documents `i…` of the page (Copy _id).
    func documents(_ list: [Int]) -> [BSONDocument] { list.filter { docs.indices.contains($0) }.map { docs[$0] } }

    /// The documents a selection (display offsets) touches, first to last; nil when it touches none.
    func documents(inDisplayRange r: NSRange) -> ClosedRange<Int>? {
        guard r.length > 0, let a = line(atDisplayOffset: r.location), let b = line(atDisplayOffset: NSMaxRange(r) - 1), a <= b else { return nil }
        // Only the array's own lines ("[" and "]") belong to no document.
        var first: Int?, last: Int?
        for l in a...min(b, a + 2) { if let d = document(atLine: l) { first = d; break } }
        for l in stride(from: b, through: max(a, b - 2), by: -1) { if let d = document(atLine: l) { last = d; break } }
        guard let first, let last, first <= last else { return nil }
        return first...last
    }

    /// Document `i` found again later by its _id (see `MongoCollectionModel.locator`).
    func locator(_ i: Int) -> () -> Int? {
        guard docs.indices.contains(i) else { return { nil } }
        return MongoCollectionModel.locator(docs[i], at: i) { [weak self] in self?.docs ?? [] }
    }

    func path(atLine line: Int) -> String? {
        guard let l = layout, line < l.linePaths.count, !l.linePaths[line].isEmpty else { return nil }
        return l.linePaths[line]
    }
}

final class JSONTextView: NSTextView {
    weak var controller: JSONFoldController?

    /// ⌘C over collapsed rows copies the full text they stand for, not the placeholder.
    override func copy(_ sender: Any?) {
        guard let c = controller else { return super.copy(sender) }
        let r = selectedRange()
        guard r.length > 0 else { return }
        copyToPasteboard(c.originalText(r))
    }

    override func paste(_ sender: Any?) { controller?.onPaste?() }

    override func validateMenuItem(_ item: NSMenuItem) -> Bool {
        if item.action == #selector(paste(_:)) { return controller?.onPaste != nil }
        if item.action == #selector(expandAllFolds(_:)) { return controller?.collapsed.isEmpty == false }
        return super.validateMenuItem(item)
    }

    override func mouseDown(with event: NSEvent) {
        if let line = foldLine(at: convert(event.locationInWindow, from: nil)) {
            controller?.toggle(line: line)
            return
        }
        super.mouseDown(with: event)
    }

    private func characterIndex(at p: NSPoint) -> Int? {
        guard let lm = layoutManager, let tc = textContainer, let s = textStorage, s.length > 0 else { return nil }
        let q = NSPoint(x: p.x - textContainerOrigin.x, y: p.y - textContainerOrigin.y)
        var fraction: CGFloat = 0
        let g = lm.glyphIndex(for: q, in: tc, fractionOfDistanceThroughGlyph: &fraction)
        let rect = lm.boundingRect(forGlyphRange: NSRange(location: g, length: 1), in: tc)
        guard rect.insetBy(dx: -1, dy: -1).contains(q) else { return nil }
        return lm.characterIndexForGlyph(at: g)
    }

    private func foldLine(at p: NSPoint) -> Int? {
        guard let i = characterIndex(at: p), let s = textStorage, i < s.length else { return nil }
        return s.attribute(.jsonFold, at: i, effectiveRange: nil) as? Int
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let m = NSMenu()
        func add(_ title: String, _ sel: Selector, _ tag: Int = 0) {
            let i = NSMenuItem(title: L(title), action: sel, keyEquivalent: "")
            i.target = self
            i.tag = tag
            m.addItem(i)
        }
        let p = convert(event.locationInWindow, from: nil)
        let offset = characterIndex(at: p) ?? characterIndexForInsertion(at: p)
        let line = controller?.line(atDisplayOffset: offset)
        menuLine = line
        // Edit Document… and Edit Value… act on the document and path under the click, found again by _id when chosen.
        menuTarget = line.flatMap { l in controller?.document(atLine: l).flatMap { d in controller.map { ($0.locator(d), $0.path(atLine: l)) } } }
        if selectedRange().length > 0 { add("Copy", #selector(copy(_:))) }
        // Copy _id: the documents of the selection when the click is inside it, else the document clicked.
        let selection = selectedRange()
        var idDocs: [Int] = []
        if selection.length > 0, offset >= selection.location, offset <= NSMaxRange(selection),
           let range = controller?.documents(inDisplayRange: selection) {
            idDocs = Array(range)
        } else if let line, let d = controller?.document(atLine: line) {
            idDocs = [d]
        }
        let withID = (controller?.documents(idDocs) ?? []).filter { $0["_id"] != nil }
        menuIDs = MongoIDText.lines(withID)
        if let line, controller?.document(atLine: line) != nil {
            add("Copy Document", #selector(copyDocument(_:)))
        }
        if menuIDs != nil {
            let i = NSMenuItem(title: MongoIDText.title(withID.count), action: #selector(copyIDs(_:)), keyEquivalent: "")
            i.target = self
            m.addItem(i)
        }
        if let line, controller?.document(atLine: line) != nil {
            if controller?.path(atLine: line) != nil { add("Copy Field Path", #selector(copyPath(_:))) }
            if controller?.onEditDocument != nil { add("Edit Document…", #selector(editDocument(_:))) }
            if let p = controller?.path(atLine: line), p != "_id", !p.hasPrefix("_id."), controller?.onEditValue != nil {
                add("Edit Value…", #selector(editValue(_:)))
            }
        }
        add("Copy All", #selector(copyAll(_:)))
        if controller?.onPaste != nil { m.addItem(.separator()); add("Paste Documents…", #selector(paste(_:))) }
        m.addItem(.separator())
        add("Collapse All", #selector(collapseAllFolds(_:)))
        add("Expand All", #selector(expandAllFolds(_:)))
        return m
    }

    private var menuLine: Int?
    /// The text Copy _id copies, worked out when the menu opened.
    private var menuIDs: String?
    @objc func copyIDs(_ sender: Any?) { if let t = menuIDs { copyToPasteboard(t) } }
    private var menuTarget: (doc: () -> Int?, path: String?)?

    @objc func copyDocument(_ sender: Any?) {
        guard let c = controller, let line = menuLine, let d = c.document(atLine: line), let t = c.documentText(d) else { return }
        copyToPasteboard(t)
    }
    @objc func copyPath(_ sender: Any?) {
        guard let line = menuLine, let p = controller?.path(atLine: line) else { return }
        copyToPasteboard(p)
    }
    @objc func editDocument(_ sender: Any?) {
        guard let c = controller, let d = menuTarget?.doc() else { return }
        c.onEditDocument?(d)
    }
    @objc func editValue(_ sender: Any?) {
        guard let c = controller, let d = menuTarget?.doc(), let p = menuTarget?.path else { return }
        c.onEditValue?(d, p)
    }
    @objc func copyAll(_ sender: Any?) { if let c = controller { copyToPasteboard(c.allText) } }
    @objc func collapseAllFolds(_ sender: Any?) { controller?.collapseAll() }
    @objc func expandAllFolds(_ sender: Any?) { controller?.expandAll() }
}

/// Line numbers of the full text (collapsed ranges skip numbers) and fold triangles.
final class JSONGutter: NSRulerView, NSLayoutManagerDelegate {
    weak var controller: JSONFoldController?
    private let numberFont = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .regular)
    private let foldColumn: CGFloat = 14

    override init(scrollView: NSScrollView?, orientation: NSRulerView.Orientation) {
        super.init(scrollView: scrollView, orientation: orientation)
        ruleThickness = 40
        if let clip = scrollView?.contentView {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(refreshFromNotification), name: NSView.boundsDidChangeNotification, object: clip)
        }
    }

    required init(coder: NSCoder) { fatalError() }

    @objc private func refreshFromNotification() { needsDisplay = true }
    func refresh() { needsDisplay = true }

    nonisolated func layoutManager(_ layoutManager: NSLayoutManager, didCompleteLayoutFor textContainer: NSTextContainer?, atEnd layoutFinishedFlag: Bool) {
        MainActor.assumeIsolated { needsDisplay = true }
    }

    /// The token colours, for what is drawn (see `JSONFoldController.colourRun`); on the screen and in a print.
    nonisolated func layoutManager(_ layoutManager: NSLayoutManager, shouldUseTemporaryAttributes attrs: [NSAttributedString.Key: Any] = [:],
                                   forDrawingToScreen toScreen: Bool, atCharacterIndex charIndex: Int,
                                   effectiveRange: NSRangePointer?) -> [NSAttributedString.Key: Any]? {
        guard let run = MainActor.assumeIsolated({ controller?.colourRun(at: charIndex) }) else { return attrs }
        effectiveRange?.pointee = run.range
        guard let kind = run.kind else { return attrs }
        var out = attrs
        out[.foregroundColor] = JSONColors.byKind[kind]
        return out
    }

    func updateThickness(lines: Int) {
        let digits = max(3, String(lines).count)
        let w = CGFloat(digits) * 6.5 + foldColumn + 10
        if abs(ruleThickness - w) > 0.5 { ruleThickness = w }
    }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let c = controller, let tv = c.textView, let lm = tv.layoutManager, let tc = tv.textContainer,
              let s = tv.textStorage, s.length > 0, c.rowCount > 0 else { return }
        let visible = tv.visibleRect
        let glyphs = lm.glyphRange(forBoundingRect: visible, in: tc)
        let chars = lm.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let attrs: [NSAttributedString.Key: Any] = [.font: numberFont, .foregroundColor: NSColor.tertiaryLabelColor]
        var r = c.row(atDisplayOffset: chars.location)
        let originY = tv.textContainerOrigin.y
        while r < c.rowCount {
            let start = c.start(ofRow: r)
            if start > NSMaxRange(chars) || start >= s.length { break }
            let frag = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: start), effectiveRange: nil)
            let y = convert(NSPoint(x: 0, y: frag.minY + originY), from: tv).y
            let label = String(c.line(ofRow: r) + 1) as NSString
            let size = label.size(withAttributes: attrs)
            let top = y + (frag.height - size.height) / 2
            label.draw(at: NSPoint(x: bounds.width - foldColumn - 4 - size.width, y: top), withAttributes: attrs)
            if c.hasFold(row: r) {
                drawTriangle(folded: c.isFolded(row: r), center: NSPoint(x: bounds.width - foldColumn / 2 - 1, y: y + frag.height / 2))
            }
            r += 1
        }
    }

    private func drawTriangle(folded: Bool, center p: NSPoint) {
        let path = NSBezierPath()
        let h: CGFloat = 3.5
        if folded {   // ▸
            path.move(to: NSPoint(x: p.x - h * 0.7, y: p.y - h))
            path.line(to: NSPoint(x: p.x + h * 0.9, y: p.y))
            path.line(to: NSPoint(x: p.x - h * 0.7, y: p.y + h))
        } else {      // ▾ (the view is flipped: y grows downwards)
            path.move(to: NSPoint(x: p.x - h, y: p.y - h * 0.6))
            path.line(to: NSPoint(x: p.x + h, y: p.y - h * 0.6))
            path.line(to: NSPoint(x: p.x, y: p.y + h * 0.9))
        }
        path.close()
        (folded ? Palette.text : Palette.icon).setFill()
        path.fill()
    }

    /// A click on a triangle folds or unfolds; on a number, selects that row.
    override func mouseDown(with event: NSEvent) {
        guard let c = controller, let tv = c.textView, let lm = tv.layoutManager, let tc = tv.textContainer,
              let s = tv.textStorage, s.length > 0 else { return }
        let p = convert(event.locationInWindow, from: nil)
        let inText = tv.convert(p, from: self)
        let g = lm.glyphIndex(for: NSPoint(x: 0, y: inText.y - tv.textContainerOrigin.y), in: tc)
        let r = c.row(atDisplayOffset: lm.characterIndexForGlyph(at: g))
        if p.x >= bounds.width - foldColumn - 2, c.hasFold(row: r) {
            c.toggle(line: c.line(ofRow: r))
            return
        }
        let start = c.start(ofRow: r)
        let end = r + 1 < c.rowCount ? c.start(ofRow: r + 1) : s.length
        tv.setSelectedRange(NSRange(location: start, length: end - start))
        tv.window?.makeFirstResponder(tv)
    }
}

/// Over the JSON view while a large result is laid out (or a large fold drawn): a spinner, and how many documents are
/// done when there are several. The view stays usable around it: nothing waits on the main thread.
struct JSONBuildingOverlay: View {
    let progress: JSONBuildProgress

    var body: some View {
        if progress.shown {
            VStack(spacing: 8) {
                if progress.total > 1 {
                    ProgressView(value: Double(progress.done), total: Double(progress.total)).frame(width: 220)
                    Text(String(format: L("Preparing the JSON view: %d of %d documents…"), progress.done, progress.total))
                        .font(.callout).foregroundStyle(.secondary).monospacedDigit()
                } else {
                    ProgressView().controlSize(.small)
                    Text("Preparing the JSON view…").font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(16)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.updatesFrequently)
        }
    }
}

/// The JSON view in SwiftUI. The controller lives in the model, so what is collapsed survives a switch to another view
/// mode and back, and the bottom bar can collapse and expand.
struct MongoJSONView: NSViewRepresentable {
    let controller: JSONFoldController
    let docs: [BSONDocument]
    let version: Int
    var marks = MongoMarks()
    /// Changes only with a new result (a find): a new `version` of the same result keeps what is collapsed.
    var result: Int? = nil
    /// Strings show their line breaks as lines (the setting; passed so a change draws the view again).
    var lineBreaks = false
    var onEditDocument: ((Int) -> Void)? = nil
    var onEditValue: ((Int, String) -> Void)? = nil
    var onPaste: (() -> Void)? = nil

    private func wire() {
        controller.onEditDocument = onEditDocument
        controller.onEditValue = onEditValue
        controller.onPaste = onPaste
    }

    func makeNSView(context: Context) -> NSScrollView {
        MainStallWatch.section("json: make view") {
            wire()
            let v = controller.makeScrollView()
            controller.show(docs, version: version, marks: marks, keep: result != nil && result == controller.result)
            controller.result = result
            return v
        }
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        MainStallWatch.section("json: update view") {
            wire()
            controller.show(docs, version: version, marks: marks, keep: result != nil && result == controller.result)
            controller.result = result
            controller.setLineBreaks(lineBreaks)
        }
    }
}
