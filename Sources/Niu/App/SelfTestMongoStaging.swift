import AppKit
import Foundation

/// Offline checks of staged MongoDB edits and of the before/after highlighting: `TextDiff`, `MongoStaging` (staging,
/// discarding, the writes it makes, the review lines), the marks the views draw, and the save's failure text.
@MainActor
enum SelfTestMongoStaging {
    static func run(_ check: (Bool, String) -> Void) {
        diff(check)
        staging(check)
        writes(check)
        review(check)
        marks(check)
        settings(check)
        palette(check)
        tooltips(check)
    }

    // MARK: Tooltips

    private static func tooltips(_ check: (Bool, String) -> Void) {
        check(TooltipText.make("one\ntwo\r\nthree\rfour") == "one\ntwo\nthree\nfour",
              "tooltip: real line breaks (\\n, \\r\\n, \\r), no ↵")
        let many = (1...30).map { "line \($0)" }.joined(separator: "\n")
        let t = TooltipText.make(many)
        check(t.split(separator: "\n").count == 21 && t.hasSuffix("\n…") && t.hasPrefix("line 1\nline 2"),
              "tooltip: at most 20 lines, then an ellipsis")
        let long = TooltipText.make(String(repeating: "x", count: 400))
        check(long.count == 161 && long.hasSuffix("…"), "tooltip: a long line is cut with an ellipsis")
        let huge = TooltipText.make((1...15).map { _ in String(repeating: "y", count: 150) }.joined(separator: "\n"))
        check(huge.count <= 1502 && huge.hasSuffix("…"), "tooltip: at most 1,500 characters in all, then an ellipsis")
        check(TooltipText.make("short") == "short", "tooltip: a short value is left as it is")
    }

    // MARK: Neutral chrome

    private static func palette(_ check: (Bool, String) -> Void) {
        func rgb(_ c: NSColor, _ name: NSAppearance.Name) -> UInt32? {
            var out: UInt32?
            NSAppearance(named: name)?.performAsCurrentDrawingAppearance {
                guard let s = c.usingColorSpace(.sRGB) else { return }
                out = UInt32((s.redComponent * 255).rounded()) << 16 | UInt32((s.greenComponent * 255).rounded()) << 8 | UInt32((s.blueComponent * 255).rounded())
            }
            return out
        }
        func luminance(_ v: UInt32) -> Double {
            func ch(_ x: UInt32) -> Double { let c = Double(x) / 255; return c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
            return 0.2126 * ch(v >> 16 & 255) + 0.7152 * ch(v >> 8 & 255) + 0.0722 * ch(v & 255)
        }
        func contrast(_ a: UInt32, _ b: UInt32) -> Double {
            let la = luminance(a), lb = luminance(b)
            return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
        }
        let light = rgb(Palette.tint, .aqua), dark = rgb(Palette.tint, .darkAqua)
        check(light == 0x3A3A3C && dark == 0x636366, "palette: the neutral tint is #3A3A3C light, #636366 dark")

        // Our own row view: a selected row is never emphasised (grey band, the row's own text colours), and only
        // our subclass is changed.
        let row = NeutralRowView()
        row.isEmphasized = true
        row.isSelected = true
        check(!row.isEmphasized && row.interiorBackgroundStyle == .normal,
              "palette: a selected row of our tables is a grey band with the row's own colours, never emphasised")
        let plain = NSTableRowView()
        plain.isEmphasized = true
        check(plain.isEmphasized, "palette: AppKit's own row views are left alone (no method swapping)")
        // Value colours: every kind at least 4.5:1 on every row background and fill, light and dark.
        for k in ValueColors.Kind.allCases where k != .string && k != .other {
            for ap in [NSAppearance.Name.aqua, .darkAqua] {
                guard let c = rgb(ValueColors.ns(k), ap) else { continue }
                let fills = [ValueColors.pendingFill, ValueColors.deletedFill, ValueColors.insertedFill].compactMap { rgb($0, ap) }
                let backs = (ap == .aqua ? ValueColors.lightBackgrounds : ValueColors.darkBackgrounds) + fills
                let worst = backs.map { contrast(c, $0) }.min() ?? 0
                check(worst >= 4.5, "palette: \(k) values are at least 4.5:1 on every background (\(ap == .aqua ? "light" : "dark"), worst \(String(format: "%.2f", worst)))")
            }
        }
        // Push buttons (variant A): the default action the one coloured button, white text 4.5:1 at least and its fill
        // 3:1 against the window; the other push buttons' text and destructive text 4.5:1 on their soft fill, darker
        // under the pointer and pressed; bare glyphs 3:1; disabled clearly different (grey text under 3:1), and a
        // disabled default action never on the fill of an enabled button.
        for ap in [NSAppearance.Name.aqua, .darkAqua] {
            let name = ap == .aqua ? "light" : "dark"
            let S = SecondaryButtonStyle.self
            guard let action = rgb(Palette.action, ap), let hover = rgb(Palette.actionHover, ap), let pressed = rgb(Palette.actionPressed, ap),
                  let fill = rgb(S.fill, ap), let sHover = rgb(S.hoverFill, ap), let sPressed = rgb(S.pressedFill, ap),
                  let text = rgb(S.text, ap), let red = rgb(S.destructiveText, ap), let glyph = rgb(S.glyph, ap),
                  let dFill = rgb(S.disabledFill, ap), let dText = rgb(S.disabledText, ap) else { continue }
            let windows: [UInt32] = ap == .aqua ? [0xFFFFFF, 0xECECEC, 0xF6F6F6] : [0x1E1E1E, 0x262626, 0x2C2C2E, 0x323232]
            check(action == (ap == .aqua ? 0x0B5CC7 : 0x2D6BD0) && contrast(hover, action) >= 1.1 && contrast(pressed, hover) >= 1.1, "buttons: the default action is #0B5CC7 light, #2D6BD0 dark, and changes under the pointer and again pressed (\(name))")
            let onAction = [action, hover, pressed].map { contrast(0xFFFFFF, $0) }.min() ?? 0
            check(onAction >= 4.5, "buttons: white text on the default action at least 4.5:1, under the pointer and pressed too (\(name), worst \(String(format: "%.2f", onAction)))")
            // Against the window's background (light: the window, sheet and panel greys; dark: the window's). On the
            // lighter dark greys of sheets and panels a blue that keeps white text at 4.5:1 cannot reach 3:1: printed.
            let edge = (ap == .aqua ? windows : [0x1E1E1E]).map { contrast(action, $0) }.min() ?? 0
            check(edge >= 3, "buttons: the default action's fill at least 3:1 against the window (\(name), worst \(String(format: "%.2f", edge)))")
            if ap == .darkAqua {
                print("INFO buttons: the dark default action against the lighter dark backgrounds: " + windows.dropFirst().map { String(format: "#%06X %.2f:1", $0, contrast(action, $0)) }.joined(separator: ", "))
            }
            let enabled = [fill, sHover, sPressed].map { contrast(text, $0) }.min() ?? 0
            let destructive = [fill, sHover, sPressed].map { contrast(red, $0) }.min() ?? 0
            check(enabled >= 4.5 && destructive >= 4.5,
                  "buttons: secondary text \(String(format: "%.1f", enabled)):1 and destructive \(String(format: "%.1f", destructive)):1 at worst on their fills (\(name))")
            check(contrast(sHover, fill) >= 1.1 && contrast(sPressed, fill) >= 1.1 && contrast(sPressed, sHover) >= 1.1,
                  "buttons: a secondary button changes under the pointer and again pressed (\(name))")
            let bare = windows.map { contrast(glyph, $0) }.min() ?? 0
            check(bare >= 3, "buttons: an icon-only button's glyph at least 3:1 on the window (\(name), worst \(String(format: "%.2f", bare)))")
            let disabled = contrast(dText, dFill)
            check(disabled < 3 && contrast(text, fill) - disabled >= 4 && dFill != fill,
                  "buttons: a disabled push button is clearly different (text \(String(format: "%.1f", disabled)):1, other fill) (\(name))")
            check(dFill != fill && dFill != action && contrast(dFill, fill) > 1.05,
                  "buttons: a disabled default action is not on the fill of an enabled button (\(name), \(String(format: "%.2f", contrast(dFill, fill))):1 from the secondary fill)")
        }
        // Selected segment and selected tab: primary text on our own fills, 4.5:1 at least, light and dark.
        for (name, fill) in [("segment", Palette.segmentSelected), ("tab", Palette.selectedTab), ("selection", Palette.selection)] {
            for ap in [NSAppearance.Name.aqua, .darkAqua] {
                guard let f = rgb(fill, ap), let t = rgb(.labelColor, ap) else { continue }
                let r = contrast(f, t)
                check(r >= 4.5, "palette: primary text on the selected \(name) is \(String(format: "%.1f", r)):1 (\(ap == .aqua ? "light" : "dark"))")
            }
        }
    }

    private static func text(_ segs: [TextDiff.Segment]) -> String { segs.map(\.text).joined() }
    private static func parts(_ segs: [TextDiff.Segment], _ k: TextDiff.Kind) -> [String] { segs.filter { $0.kind == k }.map(\.text) }

    // MARK: TextDiff

    private static func diff(_ check: (Bool, String) -> Void) {
        let empty = TextDiff.diff("", "")
        check(empty.before.isEmpty && empty.after.isEmpty && !empty.changed, "text diff: two empty texts, nothing to show")
        let added = TextDiff.diff("", "new")
        check(added.before.isEmpty && added.after == [TextDiff.Segment(.added, "new")], "text diff: from empty, all of it added")
        let removed = TextDiff.diff("old", "")
        check(removed.before == [TextDiff.Segment(.removed, "old")] && removed.after.isEmpty, "text diff: to empty, all of it removed")
        let same = TextDiff.diff("same text", "same text")
        check(same.before == [TextDiff.Segment(.same, "same text")] && same.after == same.before && !same.changed,
              "text diff: identical texts, nothing emphasised")

        let suffix = TextDiff.diff("order-1041", "order-1042")
        check(parts(suffix.before, .removed) == ["1"] && parts(suffix.after, .added) == ["2"] && parts(suffix.after, .same) == ["order-104"],
              "text diff: one character changed at the end is emphasised alone (\(suffix.after))")
        let inside = TextDiff.diff("customer_entity", "customee_entity")
        check(parts(inside.before, .removed) == ["r"] && parts(inside.after, .added) == ["e"]
              && parts(inside.after, .same) == ["custome", "_entity"] && text(inside.before) == "customer_entity",
              "text diff: customer_entity → customee_entity marks only r → e (\(inside.after))")
        let prefix = TextDiff.diff("draft: shipped", "final: shipped")
        check(parts(prefix.before, .removed) == ["draft"] && parts(prefix.after, .added) == ["final"] && text(prefix.after) == "final: shipped",
              "text diff: a change at the start, the rest plain")
        let middle = TextDiff.diff("the quick brown fox", "the slow brown fox")
        check(parts(middle.before, .removed) == ["quick"] && parts(middle.after, .added) == ["slow"]
              && text(middle.before) == "the quick brown fox" && text(middle.after) == "the slow brown fox",
              "text diff: one word changed inside a sentence is emphasised alone")
        let words = TextDiff.diff("status paid on time", "status refunded on time later")
        check(parts(words.before, .removed) == ["paid"] && parts(words.after, .added) == ["refunded", " later"],
              "text diff: words compared as words (\(words.after))")

        // Grapheme clusters: never cut in two, whatever their scalars.
        let flag = TextDiff.diff("🇪🇸 Barcelona", "🇫🇷 Barcelona")
        check(parts(flag.before, .removed) == ["🇪🇸"] && parts(flag.after, .added) == ["🇫🇷"], "text diff: a flag (two scalars) changes as one character")
        // Inside a word longer than the context (24 characters), so compared character by character.
        let stem = String(repeating: "x", count: 30)
        let accent = TextDiff.diff(stem + "cafe\u{301}", stem + "cafe")
        check(text(accent.before) == stem + "cafe\u{301}" && parts(accent.before, .removed) == ["e\u{301}"] && parts(accent.after, .added) == ["e"],
              "text diff: a combining accent stays with its letter (\(accent.before))")
        let quoted = TextDiff.diff("'shipped'", "'paid'")
        check(quoted.before == [TextDiff.Segment(.removed, "'shipped'")] && quoted.after == [TextDiff.Segment(.added, "'paid'")],
              "text diff: values with little in common are emphasised whole, not around a shared letter (\(quoted.after))")
        let null = TextDiff.diff("NULL", "NULLABLE"), def = TextDiff.diff("DEFAULT", "DEFAULT_X")
        check(null.after == [TextDiff.Segment(.added, "NULLABLE")] && def.before == [TextDiff.Segment(.removed, "DEFAULT")],
              "text diff: NULL and DEFAULT are replaced whole, never compared character by character")
        let hexA = "\\x" + String(repeating: "0a1b", count: 8), hexB = "\\x" + String(repeating: "0a1b", count: 7) + "0a1c"
        let bin = TextDiff.diff(hexA, hexB), ctl = TextDiff.diff("ab\u{1}cd", "ab\u{2}cd")
        check(bin.before == [TextDiff.Segment(.removed, hexA)] && ctl.after == [TextDiff.Segment(.added, "ab\u{2}cd")],
              "text diff: binary-looking values (a hex blob, control characters) are replaced whole")
        let scattered = TextDiff.diff("abcdefghij", "aXcXeXgXiX")
        check(scattered.before == [TextDiff.Segment(.removed, "abcdefghij")], "text diff: many scattered changes: replaced whole")
        let fewEdits = TextDiff.diff("2026-05-02 10:00:00", "2026-05-03 10:30:00")
        check(parts(fewEdits.before, .removed) == ["2", "0"] && parts(fewEdits.after, .added) == ["3", "3"],
              "text diff: two small edits in a long value stay character by character (\(fewEdits.after))")
        let family = TextDiff.diff("👨‍👩‍👧 x", "👨‍👩‍👦 x")
        check(parts(family.before, .removed) == ["👨‍👩‍👧"] && parts(family.after, .added) == ["👨‍👩‍👦"],
              "text diff: an emoji sequence joined by ZWJ is one character")

        // Long values: cut around the change, the cuts marked.
        let long = String(repeating: "a", count: 3000) + "X" + String(repeating: "b", count: 3000)
        let longNew = String(repeating: "a", count: 3000) + "Y" + String(repeating: "b", count: 3000)
        let cut = TextDiff.diff(long, longNew, limit: 80, context: 10)
        check(text(cut.before).count < 100 && parts(cut.before, .removed) == ["X"] && parts(cut.after, .added) == ["Y"]
              && cut.before.first?.kind == .elided && cut.before.last?.kind == .elided,
              "text diff: a long value is cut around its change, with the cuts marked (\(text(cut.before).count) characters)")
        check(text(cut.after).contains("aaaaaaaaaaY") && text(cut.after).contains("Ybbbbbbbbbb"),
              "text diff: the cut keeps the characters around the change")
        let huge = TextDiff.diff(String(repeating: "x ", count: 400), String(repeating: "y ", count: 400), limit: 0)
        check(huge.changed && text(huge.before).count == 800, "text diff: a middle too large to compare word by word is one change")
        let unchangedLong = TextDiff.diff(String(repeating: "z", count: 500), String(repeating: "z", count: 500), limit: 50)
        check(text(unchangedLong.before).count <= 51 && unchangedLong.before.last?.kind == .elided, "text diff: an unchanged long value is cut too")
        check(TextDiff.oneLine("a\nb\tc") == "a↵b⇥c", "text diff: line breaks and tabs shown on one line")
    }

    // MARK: staging

    static func order() -> BSONDocument {
        BSONDocument([
            ("_id", .int32(7)),
            ("status", .string("paid")),
            ("total", .int64(120)),
            ("note", .string("leave at the door")),
            ("items", .array([.document(BSONDocument([("sku", .string("A-1")), ("qty", .int32(1))])),
                              .document(BSONDocument([("sku", .string("B-2")), ("qty", .int32(2))]))])),
            ("customer", .document(BSONDocument([("name", .string("Ona")), ("city", .string("Girona"))]))),
        ])
    }

    private static func staging(_ check: (Bool, String) -> Void) {
        let doc = order()
        var s = MongoStaging()
        do { try s.set(doc, at: [.key("status"), ], to: .string("shipped"), seq: 1) } catch { check(false, "staging: set threw \(error)") }
        check(s.count == 1 && s.entry(MongoStaging.key(.int32(7)))?.changes.map(\.dotted) == ["status"]
              && s.current(doc)["status"] == .string("shipped") && s.current(doc)["total"] == .int64(120),
              "staging: a field set is one change; the document shows it, the rest as read")
        // Set back to what was read: no change left.
        let shown = s.current(doc)
        try? s.set(shown, at: [.key("status")], to: .string("paid"), seq: 2)
        check(s.isEmpty && s.current(doc) == doc, "staging: setting a value back to what was read takes the change away")

        // Two fields, a nested one through an array index, then one of them discarded.
        try? s.set(doc, at: [.key("items"), .index(1), .key("qty")], to: .int32(5), seq: 3)
        try? s.set(s.current(doc), at: [.key("customer"), .key("city")], to: .string("Lleida"), seq: 4)
        try? s.set(s.current(doc), at: [.key("customer"), .key("city")], to: .string("Reus"), seq: 5)
        let key = MongoStaging.key(.int32(7))
        check(s.entry(key)?.changes.map(\.dotted) == ["items.1.qty", "customer.city"] && s.entry(key)?.seq == 3,
              "staging: changes listed by path, a field set twice is one change, the document keeps its first place")
        s.discard(key, path: [.key("items"), .index(1), .key("qty")])
        check(s.entry(key)?.changes.map(\.dotted) == ["customer.city"]
              && MongoDrill.value(in: s.current(doc), [.key("items"), .index(1), .key("qty")]) == .int32(2),
              "staging: discarding one line puts that value back, the other change stays")
        s.discard(key, path: [.key("customer"), .key("city")])
        check(s.isEmpty, "staging: discarding the last line leaves nothing pending")

        // Discard all.
        var other = order(); other["_id"] = .int32(8)
        try? s.set(doc, at: [.key("note")], to: nil, seq: 6)
        try? s.set(other, at: [.key("total")], to: .int64(1), seq: 7)
        check(s.count == 2 && s.current(doc)["note"] == nil, "staging: a removed field is gone from the document shown")
        s.discardAll()
        check(s.isEmpty && s.current(doc) == doc && s.current(other) == other, "staging: Discard All leaves every document as read")

        // Refused: the _id, a document without one, an unaddressable key, a path through a scalar, editing a deleted one.
        func throwsProblem(_ f: () throws -> Void) -> MongoStaging.Problem? {
            do { try f(); return nil } catch { return error as? MongoStaging.Problem }
        }
        check(throwsProblem { try s.set(doc, at: [.key("_id")], to: .int32(9), seq: 8) } == .idChanged
              && throwsProblem { try s.replace(doc, with: BSONDocument([("_id", .int32(9))]), seq: 8) } == .idChanged,
              "staging: the _id cannot be changed")
        check(throwsProblem { try s.set(BSONDocument([("a", .int32(1))]), at: [.key("a")], to: .int32(2), seq: 8) } == .noID,
              "staging: a document without _id cannot be staged")
        check(throwsProblem { try s.set(doc, at: [.key("a.b")], to: .int32(2), seq: 8) } == .unaddressable("a.b")
              && throwsProblem { try s.set(doc, at: [.key("$x")], to: .int32(2), seq: 8) } == .unaddressable("$x"),
              "staging: a field with a dot or a leading $ is refused ($set cannot name it)")
        check(throwsProblem { try s.set(doc, at: [.key("status"), .key("x")], to: .int32(2), seq: 8) } == .path("status.x"),
              "staging: a path through a string is refused")
        check(s.isEmpty, "staging: a refused edit stages nothing")
        try? s.setDeleted(doc, true, seq: 9)
        check(throwsProblem { try s.set(doc, at: [.key("status")], to: .string("x"), seq: 10) } == .deleted && s.entry(key)?.deleted == true,
              "staging: a document marked for deletion cannot be edited")
        try? s.setDeleted(doc, false, seq: 11)
        check(s.isEmpty, "staging: taking the deletion back leaves nothing pending")

        // The whole document edited: only what differs, key order ignored.
        var edited = BSONDocument([("note", .string("leave at the door")), ("status", .string("paid")), ("total", .int64(120)),
                                   ("items", doc["items"]!), ("customer", doc["customer"]!)])
        try? s.replace(doc, with: edited, seq: 12)
        check(s.isEmpty, "staging: the same fields in another order (and the _id left out) are no change")
        edited["total"] = .int32(120)
        edited["gift"] = .bool(true)
        try? s.replace(doc, with: edited, seq: 13)
        let ch = s.entry(key)?.changes ?? []
        check(ch.map(\.dotted) == ["total", "gift"] && ch[0].before == .int64(120) && ch[0].after == .int32(120) && ch[1].before == nil,
              "staging: a type change (Long 120 to 120) is a change; a new field is added")
        s.discardAll()

        // Arrays: same length element by element, another length as a whole.
        var grown = doc
        grown["items"] = .array((doc["items"]!.arrayValue ?? []) + [.string("C-3")])
        try? s.replace(doc, with: grown, seq: 14)
        check(s.entry(key)?.changes.map(\.dotted) == ["items"], "staging: an array that grew is one change of the whole array")
        s.discardAll()
        check(MongoStaging.setting(.document(doc), [.key("items"), .index(5)][...], to: .int32(1)) == nil
              && MongoStaging.setting(.document(doc), [.key("items"), .index(0)][...], to: nil) == nil,
              "staging: an element past the end, or removing an element, is refused")
        let deep = MongoStaging.setting(.document(doc), [.key("meta"), .key("tags")][...], to: .array([]))
        check(deep?.documentValue?["meta"]?.documentValue?["tags"] == .array([]), "staging: a missing document on the way is created")
    }

    // MARK: writes

    private static func writes(_ check: (Bool, String) -> Void) {
        let doc = order()
        var s = MongoStaging()
        try? s.set(doc, at: [.key("items"), .index(1), .key("qty")], to: .int32(5), seq: 1)
        try? s.set(s.current(doc), at: [.key("note")], to: nil, seq: 2)
        try? s.set(s.current(doc), at: [.key("customer"), .key("zip")], to: .string("17001"), seq: 3)
        guard let e = s.entry(MongoStaging.key(.int32(7))) else { check(false, "writes: no entry"); return }
        let u = MongoStaging.update(e.changes)
        let expected = BSONDocument([
            ("$set", .document(BSONDocument([("items.1.qty", .int32(5)), ("customer.zip", .string("17001"))]))),
            ("$unset", .document(BSONDocument([("note", .string(""))]))),
        ])
        check(u == expected, "writes: one $set with dotted paths (array elements by index) and one $unset (\(MongoJSON.format(u, pretty: false)))")
        let w = MongoStaging.write(e, db: "shop", collection: "orders")
        check(w.db == "shop" && w.collection == "orders" && w.id == .int32(7) && w.update == expected, "writes: an updateOne of that _id")
        check(MongoStaging.shellText(e, collection: "orders")
              == "db.getCollection('orders').updateOne({ _id: 7 }, { $set: { 'items.1.qty': 5, 'customer.zip': '17001' }, $unset: { note: '' } })",
              "writes: the shell form shown in Review Changes (\(MongoStaging.shellText(e, collection: "orders")))")
        var only = MongoStaging()
        try? only.set(doc, at: [.key("status")], to: .string("x"), seq: 1)
        check(MongoStaging.update(only.entries[0].changes).keys == ["$set"], "writes: no $unset when nothing is removed")
        var del = MongoStaging()
        try? del.setDeleted(doc, true, seq: 1)
        let dw = MongoStaging.write(del.entries[0], db: "shop", collection: "orders")
        check(dw.update == nil && MongoStaging.shellText(del.entries[0], collection: "orders") == "db.getCollection('orders').deleteOne({ _id: 7 })",
              "writes: a document marked for deletion is one deleteOne by _id")

        // The failure text names the document, and what stays saved and pending.
        var out = PendingApply.Outcome()
        out.failedIndex = 1
        out.error = "boom"
        let text = MongoApply.failureText(out, labels: ["orders · _id 1", "orders · _id 2", "orders · _id 3"])
        check(text.contains("2") && text.contains("3") && text.contains("orders · _id 2") && text.contains("boom"),
              "writes: a failed save names the document that failed (\(text))")
        out.failedIndex = 0
        check(MongoApply.failureText(out, labels: ["orders · _id 1"]).contains("orders · _id 1"), "writes: a first document failing too")
    }

    // MARK: review lines

    private static func review(_ check: (Bool, String) -> Void) {
        let doc = order()
        var oid = BSONDocument([("_id", .objectId(ObjectId(hex: "65a1b2c3d4e5f60718293a4b")!)), ("v", .string("a"))])
        var s = MongoStaging()
        try? s.set(oid, at: [.key("v")], to: .string("b"), seq: 1)
        try? s.set(doc, at: [.key("total")], to: .int32(99), seq: 2)
        try? s.set(s.current(doc), at: [.key("note")], to: nil, seq: 3)
        try? s.set(s.current(doc), at: [.key("gift")], to: .bool(true), seq: 4)
        oid["_id"] = .int32(70)
        try? s.setDeleted(oid, true, seq: 5)
        let lines = MongoStaging.reviewLines(s)
        check(lines.map(\.dotted) == ["v", "total", "note", "gift", ""], "review: one line per field, documents in the order first staged")
        check(lines[0].shortID == "…18293a4b",
              "review: the _id shortened as the drill breadcrumb shows it (\(lines[0].shortID))")
        check(lines[0].before == "'a'" && lines[0].after == "'b'" && lines[0].kind == .changed, "review: strings in quotes")
        check(lines[1].before == "Long('120')" && lines[1].after == "99", "review: a type change shows (Long('120') → 99)")
        check(lines[2].kind == .removed && lines[2].after == nil && lines[3].kind == .added && lines[3].before == nil && lines[3].after == "true",
              "review: a removed field has no after, an added one no before")
        check(lines[4].kind == .deleted && lines[4].shortID == "70" && lines[4].before?.hasPrefix("{ _id: 70") == true,
              "review: a document to be deleted is one line")
        check(Set(lines.map(\.id)).count == lines.count, "review: every line has its own id")
    }

    // MARK: marks

    private static func marks(_ check: (Bool, String) -> Void) {
        let doc = order()
        var other = order(); other["_id"] = .int32(8)
        var s = MongoStaging()
        try? s.set(doc, at: [.key("items"), .index(1), .key("qty")], to: .int32(5), seq: 1)
        try? s.setDeleted(other, true, seq: 2)
        var third = order(); third["_id"] = .int32(9)
        let shown = [s.current(doc), other, third]
        let m = MongoMarks.of(shown, s)
        let qty: [MongoStep] = [.key("items"), .index(1), .key("qty")]
        check(m.isChanged(0, qty) && !m.isChanged(0, [.key("items")]) && m.holdsChange(0, [.key("items")]) && m.holdsChange(0, [.key("items"), .index(1)])
              && !m.touches(0, [.key("status")]) && m.deleted == [1] && m.changed[2] == nil && m.changed[1] == nil,
              "marks: the changed value, the values that hold it, and the document to be deleted")

        // The table: the cell of a column that holds a change, the deleted row.
        var t = MongoTable.build(shown, flattened: [], version: 1, sorted: nil)
        MongoCollectionModel.mark(&t, m)
        let itemsCol = t.paths.firstIndex(of: ["items"]) ?? -1
        check(t.grid.edited[0] == [itemsCol] && t.grid.deleted == [1], "marks: the table marks the items cell and the deleted row (\(t.grid.edited))")

        // The JSON view: the lines of the change, every line of the deleted document.
        let l = EJSONLayout.make(shown)
        let (edited, deleted) = JSONFoldController.markedLines(l, m)
        let editedPaths = Set(edited.map { l.linePaths[$0] })
        check(editedPaths == ["items.1.qty"], "marks: the JSON view marks the line of the changed value (\(editedPaths))")
        let d1 = l.documentLines[1], d1end = l.folds[d1]?.endLine ?? d1
        check(deleted == Array(d1...d1end), "marks: the JSON view marks every line of the document to be deleted")
        let holding = JSONFoldController.holding(l, m)
        check(holding.contains(l.documentLines[0]) && holding.contains { l.linePaths[$0] == "items" } && holding.contains { l.linePaths[$0] == "items.1" },
              "marks: a collapsed document, array or element holding the change is marked")

        // The tree: the changed value's cell, a dot on what holds it, the pinned column's value.
        let c = DocumentOutlineController()
        c.show(shown, version: 1, marks: m, pins: ["customer.city", "status"])
        let titles = c.outline.tableColumns.map(\.identifier.rawValue)
        check(titles == ["key", "pin:customer.city", "pin:status", "value", "type"], "marks: pinned fields are columns between Key and Value (\(titles))")
        let pin = c.outlineView(c.outline, viewFor: c.outline.tableColumns[1], item: c.outline.item(atRow: 0)!) as? NSTableCellView
        check(pin?.textField?.stringValue == "'Girona'", "marks: a pinned column shows the document's value (\(pin?.textField?.stringValue ?? "nil"))")
        let deletedCell = c.outlineView(c.outline, viewFor: c.outline.tableColumns[3], item: c.outline.item(atRow: 1)!) as? NSTableCellView
        check(deletedCell?.layer?.backgroundColor != nil, "marks: the tree marks a document to be deleted")
        check(c.reveal(doc: 0, steps: qty), "marks: the tree opens down to a changed value")
        let row = c.outline.selectedRow
        let node = c.node(atRow: row)
        let valueCell = c.outlineView(c.outline, viewFor: c.outline.tableColumns[3], item: c.outline.item(atRow: row)!) as? NSTableCellView
        check(node?.steps == qty && valueCell?.layer?.backgroundColor != nil, "marks: the revealed row is the changed value, marked")
        let itemsRow = (0..<c.outline.numberOfRows).first { c.node(atRow: $0)?.steps == [.key("items")] } ?? -1
        let keyCell = itemsRow >= 0 ? c.outlineView(c.outline, viewFor: c.outline.tableColumns[0], item: c.outline.item(atRow: itemsRow)!) as? NSTableCellView : nil
        check(keyCell?.textField?.stringValue.hasSuffix("●") == true, "marks: a row holding a change has a dot after its key")
        c.show(shown, version: 1, marks: m, pins: [])
        check(c.outline.tableColumns.count == 3, "marks: unpinning removes the column")
        check(DocumentOutlineController.pinPath(DocNode(id: "x", docIndex: 0, steps: [.key("customer"), .key("city")], key: "city", value: .string("x"))) == "customer.city"
              && DocumentOutlineController.pinPath(DocNode(id: "y", docIndex: 0, steps: [.key("items"), .index(0), .key("sku")], key: "sku", value: .string("x"))) == nil,
              "marks: a field can be pinned by its dotted path, not through an array element")
    }

    // MARK: settings

    private static func settings(_ check: (Bool, String) -> Void) {
        let data = Data(#"{"pins": {"k": ["a", "b.c"]}, "reviewCollapsed": "x", "reviewInline": true}"#.utf8)
        let m = try? JSONDecoder().decode(MongoSettings.self, from: data)
        check(m?.pins == ["k": ["a", "b.c"]] && m?.reviewCollapsed == false && m?.reviewInline == true,
              "settings: pins and the review panel's state are read, a mistyped field keeps its default")
        let none = try? JSONDecoder().decode(MongoSettings.self, from: Data("{}".utf8))
        check(none == MongoSettings(), "settings: a file without them gets the defaults")
        let view = { (json: String) in (try? JSONDecoder().decode(MongoSettings.self, from: Data(json.utf8)))?.defaultView }
        check(none?.defaultView == "Cards" && view(#"{"defaultView": "JSON"}"#) == "JSON" && view(#"{"defaultView": "Table"}"#) == "Table"
              && view(#"{"defaultView": "Grid"}"#) == "Cards" && view(#"{"defaultView": 3}"#) == "Cards"
              && view(#"{"defaultView": "Tree"}"#) == "Tree",
              "settings: the default document view is read (Cards when missing, unknown or mistyped)")
        check(MongoSettings.views == DocViewMode.allCases.map(\.rawValue), "settings: the default view's choices are the tab's views")
        // A boolean and a date are chosen, not typed (`DocEdit.Pick`): the date control works in seconds.
        let anId = BSON.int32(1), at: Int64 = 1_700_000_000_123
        let picked = { (v: BSON) in MongoCollectionModel.fieldEdit(id: anId, [.key("f")], v).pick }
        let sameSecond = MongoCollectionModel.DocEdit.Pick.date(Date(timeIntervalSince1970: 1_700_000_000), original: at).value
        let another = MongoCollectionModel.DocEdit.Pick.date(Date(timeIntervalSince1970: 1_700_000_060), original: at).value
        let before1970 = MongoCollectionModel.DocEdit.Pick.date(Date(timeIntervalSince1970: -2), original: -1_500).value
        check(picked(.bool(false)) == .bool(false) && picked(.datetime(at)) == .date(Date(timeIntervalSince1970: 1_700_000_000.123), original: at)
              && picked(.string("x")) == nil && picked(.int32(3)) == nil && picked(.null) == nil,
              "edit: a boolean and a date get their own control, anything else its text")
        check(sameSecond == .datetime(at) && another == .datetime(1_700_000_060_000) && before1970 == .datetime(-1_500)
              && MongoCollectionModel.DocEdit.Pick.bool(true).value == .bool(true),
              "edit: a date left on its second keeps its milliseconds, a changed one is whole seconds")
        // The dates' card (`DateHint`, `DateHover`).
        check(DateHint.seconds(1999) == 1 && DateHint.seconds(-1) == -1 && DateHint.seconds(-1000) == -1 && DateHint.seconds(-1001) == -2
                && DateHint.seconds(.min) == Int64.min / 1000 - 1 && DateHint.seconds(.max) == Int64.max / 1000,
              "dates: the second of a millisecond, at the ends too")
        check(!DateHint.lines(.min, zone: .gmt, locale: Locale(identifier: "en_GB")).seconds.isEmpty
                && MongoCollectionModel.DocEdit.Pick.date(Date(timeIntervalSince1970: Double(Int64.max) / 1000), original: .max).value == .datetime(.max)
                && MongoCollectionModel.DocEdit.Pick.date(Date(timeIntervalSince1970: Double(Int64.min) / 1000), original: .min).value == .datetime(.min),
              "dates: a date at the ends of Int64 has its card and is edited without a trap")
        var laughs = "a: &a [x, x, x, x, x, x, x, x, x]\n"
        for (k, p) in zip("bcdefghij", "abcdefghi") { laughs += "\(k): &\(k) [" + Array(repeating: "*\(p)", count: 9).joined(separator: ", ") + "]\n" }
        check(EmbeddedText.parse(laughs) == nil, "embedded texts: aliases that open out without end are left as text")
        check(EmbeddedText.parse(#"{"id": 12345678901234567890}"#) == nil && EmbeddedText.parse(#"{"n": 01}"#) == nil
                && EmbeddedText.parse(#"{"n": +1}"#) == nil && EmbeddedText.parse(#"{"n": -1.5e3, "m": 0}"#) != nil,
              "embedded texts: an integer too long, or a number JSON does not write, stays a text")
        let at2 = { (t: String) in DateHint.parse(t) }
        check(at2("2023-11-14T22:13:20Z") == .init(ms: 1_700_000_000_000, zoned: true)
              && at2("2023-11-14 22:13:20.5") == .init(ms: 1_700_000_000_500, zoned: false)
              && at2("2023-11-15T00:13:20.123+02:00") == .init(ms: 1_700_000_000_123, zoned: true)
              && at2("2023-11-14 17:13:20-05") == .init(ms: 1_700_000_000_000, zoned: true)
              && at2("1970-01-01") == .init(ms: 0, zoned: false, dayOnly: true) && at2("1969-12-31T23:59:59Z")?.ms == -1000
              && at2("2024-02-29")?.ms == 1_709_164_800_000,
              "date hint: a text that is a date is read, with its zone or as UTC")
        check(at2("2023-02-29") == nil && at2("2023-13-01") == nil && at2("2023-11-14T25:00:00Z") == nil && at2("2023-11-14 x") == nil
              && at2("hello world") == nil && at2("") == nil && at2("2023-11-14T22:13:20Zx") == nil && at2("12345678901") == nil,
              "date hint: a text that is not a date is not read as one")
        check(DateHover.instancesRespond(to: NSSelectorFromString("mouseEntered:"))
              && DateHover.instancesRespond(to: NSSelectorFromString("mouseExited:")),
              "date hint: a place with a date answers the tracking area's messages")
        check(MongoPrefs.collectionKey(connection: UUID(uuidString: "00000000-0000-0000-0000-000000000001")!, db: "shop", collection: "orders")
              == "00000000-0000-0000-0000-000000000001/shop/orders", "settings: pins are kept per connection, database and collection")
    }
}
