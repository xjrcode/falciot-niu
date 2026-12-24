import SwiftUI
import AppKit

enum CodeLanguage { case sql, javascript, json, plain }

/// Lets a view ask the editor for its selection or the statement under the cursor. A plain reference held by a
/// tab model (no view observes it); it only touches the text view, on the main actor.
@MainActor
final class EditorHandle {
    weak var textView: NSTextView?

    var selectedText: String? {
        guard let tv = textView else { return nil }
        let r = tv.selectedRange()
        guard r.length > 0 else { return nil }
        return (tv.string as NSString).substring(with: r)
    }

    /// The statement around the cursor: text between blank-line or semicolon boundaries.
    var currentStatement: String? {
        guard let tv = textView else { return nil }
        let parts = SQLSplitter.split(tv.string)
        guard parts.count > 1 else { return tv.string }
        return currentStatementRange.map { (tv.string as NSString).substring(with: $0) } ?? parts.last
    }

    /// Where `currentStatement` is in the text (one statement: the whole text without its outer whitespace).
    var currentStatementRange: NSRange? {
        guard let tv = textView else { return nil }
        return Self.statementRange(in: tv.string, cursor: tv.selectedRange().location).range
    }

    /// The statement of `text` the cursor is in or just after, and how many statements the text has.
    static func statementRange(in text: String, cursor: Int) -> (range: NSRange?, count: Int) {
        let s = text as NSString
        let parts = SQLSplitter.split(text)
        guard parts.count > 1 else {
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return (t.isEmpty ? nil : s.range(of: t), parts.count)
        }
        var searchFrom = 0, last: NSRange?
        for p in parts {
            let r = s.range(of: p, options: [], range: NSRange(location: searchFrom, length: s.length - searchFrom))
            if r.location == NSNotFound { continue }
            if cursor <= r.location + r.length + 1 { return (r, parts.count) }
            searchFrom = r.location + r.length
            last = r
        }
        return (last, parts.count)
    }

    /// Replaces `range` as one edit: one Undo puts the old text back. The cursor is left after the new text, with
    /// nothing selected, so typing goes on from there.
    @discardableResult
    func replace(_ range: NSRange, with text: String, action: String = L("Format SQL")) -> Bool {
        guard let tv = textView, NSMaxRange(range) <= (tv.string as NSString).length else { return false }
        tv.breakUndoCoalescing()
        guard tv.shouldChangeText(in: range, replacementString: text) else { return false }
        // Typing just before is not merged into it, nor typing just after.
        tv.breakUndoCoalescing()
        tv.textStorage?.replaceCharacters(in: range, with: text)
        tv.didChangeText()
        tv.breakUndoCoalescing()
        tv.undoManager?.setActionName(action)
        tv.setSelectedRange(NSRange(location: range.location + (text as NSString).length, length: 0))
        return true
    }

    func insert(_ text: String) {
        textView?.insertText(text, replacementRange: textView?.selectedRange() ?? NSRange())
    }

    /// Inserts a statement brought from the history or the saved queries: on a line of its own and ended with `;`,
    /// so it does not run together with what is already there or with the next one inserted. The editor takes
    /// the focus, with the cursor after it.
    func insertStatement(_ sql: String) {
        guard let tv = textView else { return }
        let sel = tv.selectedRange()
        let before = (tv.string as NSString).substring(to: min(sel.location, (tv.string as NSString).length))
        tv.window?.makeFirstResponder(tv)
        tv.insertText(Self.statementInsertion(sql, before: before), replacementRange: sel)
    }

    /// What `insertStatement` inserts after `before` (the editor's text up to the cursor).
    nonisolated static func statementInsertion(_ sql: String, before: String) -> String {
        var s = sql.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "" }
        if !s.hasSuffix(";") { s += ";" }
        let lead = before.isEmpty || before.hasSuffix("\n") ? "" : "\n"
        return lead + s + "\n"
    }
}

struct CodeEditor: NSViewRepresentable {
    @Binding var text: String
    var language: CodeLanguage = .sql
    var handle: EditorHandle? = nil
    var editable = true
    var onRun: (() -> Void)? = nil
    /// A find's field: Return runs too (a new line is ⇧↩ or ⌥↩) and Tab goes to the next field (⇧Tab to the one
    /// before) instead of indenting.
    var returnRuns = false
    /// The text view lost the focus (the Row panel's tall fields commit then).
    var onEndEditing: (() -> Void)? = nil
    /// The height the text needs (laid out at the view's width, insets included), after each change.
    var onContentHeight: ((CGFloat) -> Void)? = nil
    /// SQL completion (see `CompletingTextView`); nil: none.
    var completion: ((String, Int) -> SQLCompletion.Result?)? = nil
    /// ⌘I / ⇧⌘I in the editor (true: compact); nil: the keys do nothing here.
    var onFormat: ((Bool) -> Void)? = nil
    /// Which font setting the text is in: code (the default), or the tables' for a value edited in the Row panel
    /// (its summary and its editor must be the same height).
    var fontRole: FontRole = .code
    /// The Global SQL tab's editor: `AT` before an `@alias` is a keyword and the alias has a colour of its own.
    var globalSQL = false
    /// The colour of each open database's alias (lowercased) in that editor; one without a colour yet is teal.
    var aliasColours: [String: SourceColour] = [:]
    /// Notes after the end of some lines (`CompletingTextView.LineNote`).
    var lineNotes: [CompletingTextView.LineNote] = []

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        let tv = CompletingTextView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        // The layout manager from the start. A text view begins on the newer text system and moves to this one the
        // first time `layoutManager` is read; the statement band reads it while drawing, and a move in the middle
        // of drawing can leave the text undrawn.
        _ = tv.layoutManager
        tv.minSize = NSSize(width: 0, height: 0)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: 400, height: CGFloat.greatestFiniteMagnitude)
        tv.drawsBackground = true
        tv.backgroundColor = .textBackgroundColor
        tv.textColor = .labelColor
        tv.insertionPointColor = .labelColor
        tv.isSelectable = true
        // ⌘F (Find…) opens the find bar over the text; without it the menu item would do nothing here.
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        scroll.documentView = tv
        tv.completer = completion
        tv.onFormat = onFormat
        tv.isRichText = false
        tv.allowsUndo = true
        tv.font = CodeFont.ns(fontRole)
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.textContainerInset = NSSize(width: 6, height: 6)
        tv.isEditable = editable
        tv.delegate = context.coordinator
        tv.string = text
        context.coordinator.textView = tv
        handle?.textView = tv
        context.coordinator.highlight()
        context.coordinator.markStatement()
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let recolour = context.coordinator.parent.aliasColours != aliasColours
        context.coordinator.parent = self
        guard let tv = scroll.documentView as? NSTextView else { return }
        handle?.textView = tv
        (tv as? CompletingTextView)?.completer = completion
        (tv as? CompletingTextView)?.onFormat = onFormat
        (tv as? CompletingTextView)?.lineNotes = lineNotes
        tv.isEditable = editable
        if tv.string != text {
            tv.string = text
            context.coordinator.highlight()
            context.coordinator.markStatement()
        } else if recolour {
            context.coordinator.highlight()
        }
        context.coordinator.reportHeight()
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeEditor
        weak var textView: NSTextView?
        init(_ p: CodeEditor) { parent = p }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            parent.text = tv.string
            highlight()
            markStatement()
            reportHeight()
        }

        func textViewDidChangeSelection(_ notification: Notification) { markStatement() }

        /// In an editor that runs SQL with more than one statement and nothing selected: the band behind the
        /// statement Run would send (`CompletingTextView.statementBand`). Not in a text over the colouring limit.
        func markStatement() {
            guard let tv = textView as? CompletingTextView else { return }
            var band: NSRange?
            if parent.onRun != nil, parent.language == .sql, tv.selectedRange().length == 0,
               (tv.string as NSString).length <= Self.fullHighlightLimit {
                let s = EditorHandle.statementRange(in: tv.string, cursor: tv.selectedRange().location)
                if s.count > 1 { band = s.range }
            }
            if tv.statementBand != band { tv.statementBand = band }
        }

        func textDidEndEditing(_ notification: Notification) { parent.onEndEditing?() }

        private var reported: CGFloat = -1
        /// `onContentHeight`, on the next turn of the run loop (the text is laid out at its width by then).
        func reportHeight() {
            guard parent.onContentHeight != nil else { return }
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, let tv = self.textView, let lm = tv.layoutManager, let tc = tv.textContainer else { return }
                    lm.ensureLayout(for: tc)
                    let h = ceil(lm.usedRect(for: tc).height + tv.textContainerInset.height * 2)
                    guard h != self.reported else { return }
                    self.reported = h
                    self.parent.onContentHeight?(h)
                }
            }
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            if commandSelector == #selector(NSResponder.insertNewline(_:)),
               NSApp.currentEvent?.modifierFlags.contains(.command) == true {
                parent.onRun?()
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)), parent.returnRuns, parent.onRun != nil {
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                    textView.insertNewlineIgnoringFieldEditor(nil)
                } else {
                    parent.onRun?()
                }
                return true
            }
            if commandSelector == #selector(NSResponder.insertNewline(_:)), !parent.returnRuns, textView.isEditable,
               textView.selectedRanges.count == 1 {
                let p = EditorNewline.plan(textView.string as NSString, selection: textView.selectedRange())
                if textView.shouldChangeText(in: p.replace, replacementString: p.text) {
                    textView.replaceCharacters(in: p.replace, with: p.text)
                    textView.didChangeText()
                    textView.setSelectedRange(NSRange(location: p.replace.location + p.caret, length: 0))
                    textView.scrollRangeToVisible(textView.selectedRange())
                }
                return true
            }
            if parent.returnRuns, commandSelector == #selector(NSResponder.insertTab(_:)) {
                textView.window?.selectNextKeyView(nil)
                return true
            }
            if parent.returnRuns, commandSelector == #selector(NSResponder.insertBacktab(_:)) {
                textView.window?.selectPreviousKeyView(nil)
                return true
            }
            if commandSelector == #selector(NSResponder.insertTab(_:)) {
                textView.insertText("  ", replacementRange: textView.selectedRange())
                return true
            }
            return false
        }

        private static let sqlKeywords: Set<String> = Set("""
        select from where and or not null is in like ilike between order by group having limit offset insert into values update set delete \
        create table view index drop alter add column primary key foreign references unique default join left right inner outer full cross on as \
        distinct union all case when then else end exists returning with begin commit rollback truncate asc desc fetch next rows only top if \
        database schema use show describe explain grant revoke cast true false
        """.split(whereSeparator: { $0 == " " || $0 == "\n" }).map(String.init))

        /// Above this many UTF-16 units only the lines around what is on screen are coloured, as the layout manager's
        /// temporary attributes (again when it scrolls or changes): colouring all of a long text on every change would
        /// hold up typing, and its runs would make setting the text slow.
        static let fullHighlightLimit = 100_000
        private var highlighted: NSRange?
        private var observingScroll = false
        private var visiblePending = false

        func highlight() {
            guard let tv = textView, let storage = tv.textStorage else { return }
            let full = NSRange(location: 0, length: storage.length)
            if full.length > Self.fullHighlightLimit {
                tv.layoutManager?.allowsNonContiguousLayout = true
                if !observingScroll, let clip = tv.enclosingScrollView?.contentView {
                    observingScroll = true
                    clip.postsBoundsChangedNotifications = true
                    NotificationCenter.default.addObserver(self, selector: #selector(scrolled), name: NSView.boundsDidChangeNotification, object: clip)
                }
                highlightVisible()
                return
            }
            if let old = highlighted {
                tv.layoutManager?.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSIntersectionRange(old, full))
                highlighted = nil
            }
            storage.beginEditing()
            storage.setAttributes([.font: CodeFont.ns(parent.fontRole), .foregroundColor: NSColor.labelColor], range: full)
            for sp in Self.spans(tv.string, language: parent.language, globalSQL: parent.globalSQL, aliases: parent.aliasColours) {
                storage.addAttribute(.foregroundColor, value: sp.color, range: sp.range)
                if sp.bold { storage.addAttribute(.font, value: CodeFont.ns(parent.fontRole, weight: .semibold), range: sp.range) }
            }
            storage.endEditing()
        }

        @objc private func scrolled() {
            guard !visiblePending else { return }
            visiblePending = true
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    self?.visiblePending = false
                    self?.highlightVisible()
                }
            }
        }

        /// Colours the whole lines around what is shown (a screenful either side), as temporary attributes.
        func highlightVisible() {
            guard let tv = textView, let lm = tv.layoutManager, let tc = tv.textContainer, let storage = tv.textStorage,
                  storage.length > Self.fullHighlightLimit else { return }
            let text = storage.string as NSString
            let shown = lm.characterRange(forGlyphRange: lm.glyphRange(forBoundingRect: tv.visibleRect, in: tc), actualGlyphRange: nil)
            let margin = max(shown.length, 4_000)
            let start = max(0, shown.location - margin), end = min(text.length, NSMaxRange(shown) + margin)
            let range = text.lineRange(for: NSRange(location: start, length: end - start))
            if let old = highlighted {
                lm.removeTemporaryAttribute(.foregroundColor, forCharacterRange: NSIntersectionRange(old, NSRange(location: 0, length: text.length)))
            }
            for sp in Self.spans(text.substring(with: range), language: parent.language, globalSQL: parent.globalSQL, aliases: parent.aliasColours) {
                lm.addTemporaryAttribute(.foregroundColor, value: sp.color, forCharacterRange: NSRange(location: range.location + sp.range.location, length: sp.range.length))
            }
            highlighted = range
        }

        /// The coloured ranges of `text` (UTF-16), and which are bold (SQL keywords).
        static func spans(_ text: String, language: CodeLanguage, globalSQL: Bool, aliases: [String: SourceColour] = [:]) -> [(range: NSRange, color: NSColor, bold: Bool)] {
            if language == .json {
                // The JSON colours, as the JSON view shows documents.
                return JSONHighlight.spans(text).map { ($0.range, JSONColors.color($0.kind), false) }
            }
            guard language != .plain else { return [] }
            let ns = text as NSString
            let full = NSRange(location: 0, length: ns.length)
            var out: [(range: NSRange, color: NSColor, bold: Bool)] = []
            func paint(_ pattern: String, _ color: NSColor, options: NSRegularExpression.Options = []) {
                guard let re = try? NSRegularExpression(pattern: pattern, options: options) else { return }
                for m in re.matches(in: text, range: full) { out.append((m.range, color, false)) }
            }
            paint(#"\b\d+(\.\d+)?\b"#, JSONColors.number)
            if language == .sql {
                let re = try! NSRegularExpression(pattern: #"\b[A-Za-z_]+\b"#)
                for m in re.matches(in: text, range: full) where Self.sqlKeywords.contains(ns.substring(with: m.range).lowercased()) {
                    out.append((m.range, JSONColors.keyword, true))
                }
                if globalSQL {
                    if let at = try? NSRegularExpression(pattern: #"(?i)\bAT(?=\s+@)"#) {
                        for m in at.matches(in: text, range: full) { out.append((m.range, JSONColors.keyword, true)) }
                    }
                    if let alias = try? NSRegularExpression(pattern: #"(?<![A-Za-z0-9_@])@[A-Za-z0-9_]+"#) {
                        for m in alias.matches(in: text, range: full) {
                            out.append((m.range, aliases[ns.substring(with: m.range).dropFirst().lowercased()]?.text ?? NSColor.systemTeal, true))
                        }
                    }
                }
            } else {
                paint(#"\b(db|true|false|null|ObjectId|ISODate|NumberLong|NumberInt|NumberDecimal|UUID|Long|Decimal128|Timestamp|BinData|new|Date)\b"#, JSONColors.keyword)
                paint(#"\$[A-Za-z_]+"#, JSONColors.operatorName)
                // A key is only its name: the brace or comma before it keeps the text colour, as every other one.
                if let re = try? NSRegularExpression(pattern: #"(?m)(?:^|[{,])\s*([A-Za-z_$][A-Za-z0-9_$]*)(?=\s*:)"#) {
                    for m in re.matches(in: text, range: full) { out.append((m.range(at: 1), JSONColors.key, false)) }
                }
            }
            if language == .sql {
                paint(#"'(?:[^'\\]|\\.|'')*'|"(?:[^"\\]|\\.)*""#, JSONColors.string)
            } else if let re = try? NSRegularExpression(pattern: #"'(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*""#) {
                // A quoted key ('a.b': 1) is a key as much as a bare one; the rest are strings, in the JSON view's colours.
                for m in re.matches(in: text, range: full) {
                    var k = NSMaxRange(m.range)
                    while k < ns.length, let c = Unicode.Scalar(ns.character(at: k)), CharacterSet.whitespacesAndNewlines.contains(c) { k += 1 }
                    let isKey = k < ns.length && ns.character(at: k) == 58
                    out.append((m.range, isKey ? JSONColors.key : JSONColors.string, false))
                }
            }
            paint(#"--[^\n]*|//[^\n]*|/\*[\s\S]*?\*/"#, .secondaryLabelColor)
            return out
        }
    }
}

/// What Return writes in a code editor: the new line keeps the current line's indent, two spaces more when the line
/// before the cursor leaves a `{`, `(` or `[` open; when a closing one follows the cursor there (`{ id | }`), it goes
/// to a line of its own, so the cursor lands on an indented empty line between them. Blanks around the cursor go.
/// Pure: tested.
enum EditorNewline {
    struct Plan: Equatable {
        /// The range replaced (the selection, plus the blanks around the cursor when they go).
        var replace: NSRange
        var text: String
        /// Where the cursor goes, from `replace.location`.
        var caret: Int
    }

    static func plan(_ s: NSString, selection: NSRange) -> Plan {
        let blank: (unichar) -> Bool = { $0 == 32 || $0 == 9 }
        let lineStart = s.lineRange(for: NSRange(location: selection.location, length: 0)).location
        var indentEnd = lineStart
        while indentEnd < selection.location, blank(s.character(at: indentEnd)) { indentEnd += 1 }
        let indent = s.substring(with: NSRange(location: lineStart, length: indentEnd - lineStart))
        var start = selection.location
        while start > indentEnd, blank(s.character(at: start - 1)) { start -= 1 }
        var end = selection.location + selection.length
        while end < s.length, blank(s.character(at: end)) { end += 1 }
        let after: unichar? = end < s.length ? s.character(at: end) : nil
        // How many brackets the line leaves open before the cursor (strings skipped).
        var open = 0, inString = false, i = lineStart
        while i < start {
            let c = s.character(at: i)
            if inString { if c == 92 { i += 1 } else if c == 34 || c == 39 { inString = false } }
            else if c == 34 || c == 39 { inString = true }
            else if c == 123 || c == 40 || c == 91 { open += 1 }
            else if c == 125 || c == 41 || c == 93 { open -= 1 }
            i += 1
        }
        let opens = open > 0
        if start == indentEnd { start = selection.location }          // only blanks before: they stay
        let replace = NSRange(location: start, length: end - start)
        if opens, let a = after, a == 125 || a == 41 || a == 93 {
            let inner = "\n" + indent + "  "
            return Plan(replace: replace, text: inner + "\n" + indent, caret: (inner as NSString).length)
        }
        if after == nil || after == 10 || opens {
            let text = "\n" + indent + (opens ? "  " : "")
            return Plan(replace: replace, text: text, caret: (text as NSString).length)
        }
        // Text follows the cursor on this line: it moves down at the same indent.
        let text = "\n" + indent
        return Plan(replace: replace, text: text, caret: (text as NSString).length)
    }
}
