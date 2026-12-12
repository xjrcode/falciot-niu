import AppKit
import SwiftUI

/// The two fonts of database text (Tables and fields, Code), each a family, a face and a size: settings files from
/// before them, each role reaching only its own views, faces read back, faces that are not there, and the grid's row
/// height. Part of `--selftest`.
enum SelfTestFonts {
    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        let saved = (CodeFont.setting(.table), CodeFont.setting(.code))
        defer { CodeFont.apply(table: saved.0, code: saved.1) }
        migration(check)
        independent(check)
        faces(check)
        fallback(check)
        rowHeight(check)
        systemProportional(check)
        tabularDigits(check)
        pickerSelection(check)
        cards(check)
    }

    // MARK: fixed-width digits

    /// "Fixed-width digits" (Tables and fields, off by default): off, SF Pro's digits are its own proportional ones;
    /// on, every digit is as wide as the others wherever the font is made (grid, fields, keys in semibold, the italic
    /// of NULL, another proportional family), letters keep their widths, and it is saved and read back. On a
    /// monospaced family it changes nothing.
    @MainActor
    private static func tabularDigits(_ check: (Bool, String) -> Void) {
        func width(_ s: String, _ f: NSFont) -> CGFloat { (s as NSString).size(withAttributes: [.font: f]).width }
        func fixed(_ f: NSFont) -> Bool {
            let w = "0123456789".map { width(String($0), f) }
            return w.allSatisfy { abs($0 - w[0]) < 0.01 } && abs(width("1111.11", f) - width("8888.88", f)) < 0.01
        }
        let (none, _) = decode("{}")
        CodeFont.apply(table: CodeFont.defaultSetting(.table), code: FontSetting())
        let offGrid = CodeFont.grid
        var on = CodeFont.defaultSetting(.table)
        on.tabularDigits = true
        CodeFont.apply(table: on, code: FontSetting())
        let fonts = [CodeFont.grid, CodeFont.ns(.table), CodeFont.ns(.table, weight: .semibold), CodeFont.italic(CodeFont.grid),
                     CodeFont.ns(.table, -1)]
        // Another proportional family keeps the setting too (Helvetica's digits are of one width already, but kerned
        // in pairs, so only each digit's width is compared there).
        let helvetica = CodeFont.font(FontSetting(family: "Helvetica", face: "", size: 12, tabularDigits: true), size: 12)
        let helveticaDigits = Set("0123456789".map { (width(String($0), helvetica) * 100).rounded() }).count == 1
        let letters = width("iiii", CodeFont.grid) < width("MMMM", CodeFont.grid)
        check(none?.tableFont.tabularDigits == false && !fixed(offGrid) && fonts.allSatisfy(fixed) && helveticaDigits && letters && !CodeFont.grid.isFixedPitch
              && CodeFont.model.tableRevision.hasSuffix("|tnum"),
              "fonts: fixed-width digits are off by default (SF Pro's 1111 and 8888 differ); on, the grid, fields, keys, italics and other sizes and families have tabular digits, letters stay proportional (off fixed \(fixed(offGrid)), on \(fonts.map(fixed)), Helvetica \(helveticaDigits), \(CodeFont.model.tableRevision))")
        var n = AppSettings()
        n.tableFont = on
        let back = (try? JSONEncoder().encode(n)).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        let monoOn = CodeFont.font(FontSetting(family: "", face: "", size: 12, tabularDigits: true), size: 12)
        check(back?.tableFont == on && back?.codeFont.tabularDigits == false && CodeFont.isMonospacedFamily("") && CodeFont.isMonospacedFamily("Menlo")
              && !CodeFont.isMonospacedFamily(CodeFont.systemFamily) && same(monoOn, NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)),
              "fonts: fixed-width digits are saved and read back for the tables only; a monospaced family is left as it is")
        CodeFont.apply(table: FontSetting(), code: FontSetting())
    }

    // MARK: the pickers' selected item

    /// Each picker shows the setting in use as its chosen item: the face pop-up's selection is one of its items' tags
    /// (the default with nothing stored included), and the family list has a row for the family in use.
    @MainActor
    private static func pickerSelection(_ check: (Bool, String) -> Void) {
        let (none, _) = decode("{}")
        let cases: [FontSetting] = [none?.tableFont, none?.codeFont].compactMap { $0 } + [
            FontSetting(family: "Menlo", face: "Menlo-Bold", size: 12), FontSetting(family: "Menlo", face: "", size: 12),
            FontSetting(family: CodeFont.systemFamily, face: "light-italic", size: 12), FontSetting(family: "", face: "semibold", size: 12),
            FontSetting(family: "Menlo", face: "NoSuchFace", size: 12),
        ]
        var bad: [String] = []
        for c in cases {
            let s = CodeFont.normalized(c)
            let tag = FontFacePicker.selection(face: s.face, family: s.family)
            let ids = CodeFont.faces(family: s.family).map(\.id)
            let row = CodeFontList.rowID(s.family)
            let rows = ["", CodeFont.systemFamily] + CodeFont.families.monospaced + CodeFont.families.proportional
            let expectedTag = c.face == "NoSuchFace" ? "" : c.face
            if !ids.contains(tag) || tag != expectedTag || row != s.family || !rows.contains(row) { bad.append("\(c.family)/\(c.face)→\(tag),\(row)") }
        }
        check(bad.isEmpty && none.map { FontFacePicker.selection(face: $0.tableFont.face, family: $0.tableFont.family) } == "medium",
              "fonts: the face pop-up's selection is one of its items and the family list has the family in use, defaults included (tables: medium) \(bad)")
    }

    // MARK: the proportional system font (SF Pro)

    @MainActor
    private static func systemProportional(_ check: (Bool, String) -> Void) {
        let sys = CodeFont.systemFamily
        let mono = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular), pro = NSFont.systemFont(ofSize: 12, weight: .regular)
        check(!NSFontManager.shared.availableFontFamilies.contains(sys) && !CodeFont.families.monospaced.contains(sys)
              && !CodeFont.families.proportional.contains(sys) && sys != "",
              "system font: its token is no installed family's name and not the monospaced system font's \"\"")
        // Its faces: the same tokens as SF Mono's, made in SF Pro.
        let faces = CodeFont.faces(family: sys)
        let made = faces.allSatisfy { f in
            let s = CodeFont.normalized(FontSetting(family: sys, face: f.id, size: 12))
            let font = CodeFont.font(s, size: 12)
            let t = font.fontDescriptor.symbolicTraits
            return s.face == f.id && !font.isFixedPitch && t.contains(.italic) == f.italic
        }
        check(faces.map(\.id) == CodeFont.faces(family: "").map(\.id) && faces.count == 18 && made
              && same(CodeFont.font(FontSetting(family: sys, face: "", size: 12), size: 12), pro)
              && same(CodeFont.font(FontSetting(family: sys, face: "semibold", size: 12), size: 12), NSFont.systemFont(ofSize: 12, weight: .semibold)),
              "system font: its faces are the 9 weights upright and italic, each read back as itself and made in SF Pro")
        var n = AppSettings()
        n.tableFont = FontSetting(family: sys, face: "bold-italic", size: 13)
        n.codeFont = FontSetting(family: sys, face: "", size: 14)
        let back = (try? JSONEncoder().encode(n)).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        check(back?.tableFont == n.tableFont && back?.codeFont == n.codeFont && back.map { CodeFont.normalized($0.tableFont) } == n.tableFont,
              "system font: the token and its faces are saved and read back")
        let unknown = FontSetting(family: sys, face: "purple", size: 12), stray = FontSetting(family: sys, face: "Menlo-Bold", size: 12)
        check(CodeFont.normalized(unknown).face == "" && CodeFont.normalized(unknown).family == sys && same(CodeFont.font(unknown, size: 12), pro)
              && CodeFont.normalized(stray).face == "" && same(CodeFont.font(stray, size: 12), pro)
              && CodeFont.closestFace("bold-italic", from: "", in: sys) == "bold-italic" && CodeFont.closestFace("medium", from: sys, in: "") == "medium",
              "system font: an unknown face falls back to its regular face (SF Pro, not SF Mono); the other system font keeps the face")
        // As the tables' font: grid, row height, bold, NULL italics, column widths. The code font stays SF Mono.
        CodeFont.apply(table: FontSetting(family: sys, face: "light", size: 12), code: FontSetting())
        let grid = CodeFont.grid, italic = NSFontManager.shared.convert(grid, toHaveTrait: .italicFontMask)
        let bold = CodeFont.ns(.table, weight: .semibold)
        let narrow = GridMetrics.columnWidth(name: "x", samples: ["iiiiiiiiiiiiiiiiiiii"], font: grid)
        let monoWidth = GridMetrics.columnWidth(name: "x", samples: ["iiiiiiiiiiiiiiiiiiii"], font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular))
        check(grid.pointSize == 11.5 && !grid.isFixedPitch && GridMetrics.rowHeight(grid) == 21 && italic.fontDescriptor.symbolicTraits.contains(.italic)
              && same(bold, NSFont.systemFont(ofSize: 12, weight: .semibold)) && narrow < monoWidth && same(CodeFont.ns(.code), mono),
              "system font: as the tables' font, the grid is SF Pro at 11.5 in rows of 21 pt, NULL italic, keys semibold, columns measured in it (\(narrow) < \(monoWidth)); the code stays SF Mono")
        CodeFont.apply(table: FontSetting(family: sys, face: "", size: 18), code: FontSetting(family: sys, face: "", size: 12))
        let tall = GridMetrics.rowHeight(CodeFont.grid)
        check(tall > 25 && same(CodeFont.ns(.code), pro) && CodeFont.ns(.code).familyName == pro.familyName,
              "system font: the grid's row height follows it (18 pt: \(tall)); the Code font can be SF Pro too")
        CodeFont.apply(table: FontSetting(), code: FontSetting())
    }

    // MARK: Settings

    /// Both cards lay out off screen, with a face set and with one that is not there (what is drawn is not checked).
    @MainActor
    private static func cards(_ check: (Bool, String) -> Void) {
        let store = ConnectionStore()
        store.settings.tableFont = FontSetting(family: "", face: "bold-italic", size: 14)
        store.settings.codeFont = FontSetting(family: "Menlo", face: "NoSuchFace", size: 13)
        var heights: [CGFloat] = []
        for role in FontRole.allCases {
            let host = NSHostingView(rootView: FontSettingCard(role: role).environment(store).frame(width: 640))
            heights.append(host.fittingSize.height)
        }
        check(heights.allSatisfy { $0 > 150 }, "fonts: the Tables and fields and the Code cards lay out (\(heights.map { Int($0) }) pt)")
    }

    private static func decode(_ json: String) -> (AppSettings?, [String]) {
        let dec = JSONDecoder(), invalid = AppSettings.InvalidFields()
        dec.userInfo[AppSettings.invalidFieldsKey] = invalid
        return (try? dec.decode(AppSettings.self, from: Data(json.utf8)), invalid.names)
    }

    /// The same font: name and size.
    private static func same(_ a: NSFont, _ b: NSFont) -> Bool { a.fontName == b.fontName && a.pointSize == b.pointSize }

    // MARK: files from before

    /// A settings file with one code font: both settings take it, and every font is the one it gave before.
    @MainActor
    private static func migration(_ check: (Bool, String) -> Void) {
        let (old, bad) = decode(#"{"theme":"dark","codeFontFamily":"Menlo","codeFontSize":15}"#)
        let menlo = FontSetting(family: "Menlo", face: "", size: 15)
        check(old?.codeFont == menlo && old?.tableFont == menlo && bad.isEmpty,
              "fonts: a file with one code font gives both settings that font (\(String(describing: old?.tableFont)))")
        if let old { CodeFont.apply(table: old.tableFont, code: old.codeFont) }
        // What the one font gave before: `font(family:size:)`, the grid half a point less.
        let before = CodeFont.font(family: "Menlo", size: 15), beforeGrid = CodeFont.font(family: "Menlo", size: 14.5)
        let beforeBold = CodeFont.font(family: "Menlo", size: 15, weight: .semibold)
        check(same(CodeFont.ns(.table), before) && same(CodeFont.ns(.code), before) && same(CodeFont.grid, beforeGrid)
              && same(CodeFont.ns(.code, weight: .semibold), beforeBold) && same(Theme.nsTableMono, before) && same(Theme.nsCodeMono, before),
              "fonts: after the move to two settings, the tables, the code and the grid look as before (\(CodeFont.grid.fontName) \(CodeFont.grid.pointSize))")
        let (none, _) = decode(#"{"theme":"light"}"#)
        if let none { CodeFont.apply(table: none.tableFont, code: none.codeFont) }
        let proMedium = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        check(none?.tableFont == FontSetting(family: CodeFont.systemFamily, face: "medium", size: 12) && none?.codeFont == FontSetting()
              && CodeFont.grid.pointSize == 11.5 && CodeFont.grid.familyName == proMedium.familyName && CodeFont.grid.fontName == proMedium.fontName
              && GridMetrics.rowHeight(CodeFont.grid) == 21 && same(CodeFont.ns(.code), NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)),
              "fonts: a file with no font gives the defaults: tables SF Pro Medium 12 (grid 11.5 in rows of 21 pt), code SF Mono 12 (\(CodeFont.grid.fontName))")
        let fresh = AppSettings()
        check(fresh.tableFont == CodeFont.defaultSetting(.table) && fresh.codeFont == CodeFont.defaultSetting(.code)
              && CodeFont.defaultSetting(.code) == FontSetting(),
              "fonts: new settings (no file) have the same defaults: tables @system medium, code SF Mono regular")
        // Stored values are used as they are, "" (SF Mono chosen) included; only missing keys take the default.
        let (mono, _) = decode(#"{"tableFontFamily":"","tableFontFace":"","tableFontSize":12,"codeFontFamily":"","codeFontFace":"","codeFontSize":12}"#)
        let (menloT, _) = decode(#"{"tableFontFamily":"Menlo","tableFontFace":"Menlo-Bold","tableFontSize":14}"#)
        let (noFace, _) = decode(#"{"tableFontFamily":"","tableFontSize":12,"codeFontFamily":"","codeFontSize":12}"#)
        let (sizeOnly, _) = decode(#"{"codeFontFamily":"","codeFontFace":"","codeFontSize":12}"#)
        let (bigCode, _) = decode(#"{"codeFontFamily":"","codeFontSize":15}"#)
        check(mono?.tableFont == FontSetting() && menloT?.tableFont == FontSetting(family: "Menlo", face: "Menlo-Bold", size: 14)
              && menloT?.codeFont == FontSetting() && noFace?.tableFont == FontSetting()
              && sizeOnly?.tableFont == CodeFont.defaultSetting(.table)
              && bigCode?.tableFont == FontSetting(family: "", face: "", size: 15),
              "fonts: stored table fonts are kept (SF Mono \"\" too, a family without a face is its regular face); no table key and the code default gives the new default; no table key and a code font that was a choice keeps it")
        var n = AppSettings()
        n.tableFont = FontSetting(family: "Menlo", face: "Menlo-Bold", size: 14)
        n.codeFont = FontSetting(family: "", face: "medium-italic", size: 13)
        let back = (try? JSONEncoder().encode(n)).flatMap { try? JSONDecoder().decode(AppSettings.self, from: $0) }
        check(back?.tableFont == n.tableFont && back?.codeFont == n.codeFont, "fonts: both settings, faces included, are saved and read back")
        let (wrong, names) = decode(#"{"codeFontFamily":"Menlo","codeFontSize":15,"tableFontFamily":"Menlo","tableFontSize":"big"}"#)
        check(wrong?.tableFontSize == CodeFont.defaultSize && wrong?.tableFontFamily == "Menlo" && names == ["tableFontSize"],
              "fonts: a table font size of the wrong type keeps the default size, the rest is kept, and it is reported")
    }

    // MARK: each role reaches its own views

    @MainActor
    private static func independent(_ check: (Bool, String) -> Void) {
        let base = FontSetting()
        CodeFont.apply(table: base, code: base)
        let code0 = CodeFont.ns(.code), grid0 = CodeFont.grid, codeRev0 = CodeFont.model.codeRevision
        CodeFont.apply(table: FontSetting(family: "Menlo", face: "", size: 14), code: base)
        check(CodeFont.ns(.table).familyName == "Menlo" && CodeFont.ns(.table).pointSize == 14 && CodeFont.grid.familyName == "Menlo"
              && CodeFont.grid.pointSize == 13.5 && same(CodeFont.ns(.code), code0) && same(Theme.nsCodeMono, code0)
              && CodeFont.model.codeRevision == codeRev0,
              "fonts: changing the tables' font changes the grid and the fields, not the code")
        let tableRev = CodeFont.model.tableRevision
        CodeFont.apply(table: base, code: FontSetting(family: "Menlo", face: "", size: 16))
        let tableRevBack = CodeFont.model.tableRevision
        CodeFont.apply(table: base, code: FontSetting(family: "Courier New", face: "", size: 16))
        check(same(CodeFont.grid, grid0) && same(CodeFont.ns(.table), NSFont.monospacedSystemFont(ofSize: 12, weight: .regular))
              && CodeFont.model.tableRevision == tableRevBack && tableRevBack != tableRev
              && CodeFont.ns(.code).pointSize == 16 && CodeFont.ns(.code).familyName != CodeFont.ns(.table).familyName,
              "fonts: changing the code font changes the code, not the grid or the fields (\(CodeFont.ns(.code).familyName ?? "?"))")
        // Made once when applied (no lookup in view bodies): the same font object each time.
        check(CodeFont.ns(.table) === CodeFont.ns(.table) && CodeFont.grid === CodeFont.grid
              && CodeFont.ns(.code, weight: .semibold) === CodeFont.ns(.code, weight: .semibold),
              "fonts: each role's fonts are made once when applied and reused")
        CodeFont.apply(table: base, code: base)
    }

    // MARK: faces

    @MainActor
    private static func faces(_ check: (Bool, String) -> Void) {
        // The system font: every weight upright and italic, a token each, read back the same.
        let system = CodeFont.faces(family: "")
        let tokens = system.map(\.id)
        let roundTrip = tokens.allSatisfy { SystemFace(token: $0)?.token == $0 }
        check(system.count == 18 && Set(tokens).count == 18 && tokens.filter(\.isEmpty).count == 1 && roundTrip
              && tokens.contains("bold-italic") && tokens.contains("light") && tokens.contains("regular-italic"),
              "fonts: the system font's faces are its weights, upright and italic, each a token read back as it was (\(tokens.prefix(4)))")
        let boldItalic = CodeFont.font(FontSetting(family: "", face: "bold-italic", size: 12), size: 12)
        let traits = boldItalic.fontDescriptor.symbolicTraits
        let medium = CodeFont.font(FontSetting(family: "", face: "medium", size: 12), size: 12)
        check(traits.contains(.bold) && traits.contains(.italic) && !medium.fontDescriptor.symbolicTraits.contains(.italic)
              && medium.fontName != NSFont.monospacedSystemFont(ofSize: 12, weight: .regular).fontName,
              "fonts: a system face makes that weight and italic (\(boldItalic.fontName), \(medium.fontName))")
        // An installed family: its members, the regular one stored as "", each read back as itself.
        let menlo = CodeFont.faces(family: "Menlo")
        let regular = CodeFont.font(family: "Menlo", size: 12)
        let each = menlo.allSatisfy { f in
            let s = CodeFont.normalized(FontSetting(family: "Menlo", face: f.id, size: 12))
            let font = CodeFont.font(s, size: 12)
            return s.face == f.id && (f.id.isEmpty ? same(font, regular) : font.fontName == f.id)
        }
        check(menlo.count >= 4 && menlo.filter { $0.id.isEmpty }.count == 1 && each && menlo.first?.id == "",
              "fonts: Menlo's faces are its members, regular first and stored as \"\", each made as itself (\(menlo.map(\.name)))")
        check(CodeFont.closestFace("bold-italic", from: "", in: "Menlo") == "Menlo-BoldItalic"
              && CodeFont.closestFace("Menlo-Bold", from: "Menlo", in: "") == "bold"
              && CodeFont.closestFace("", from: "Menlo", in: "") == "",
              "fonts: another family keeps the closest weight and italic")
    }

    // MARK: faces that are not there

    @MainActor
    private static func fallback(_ check: (Bool, String) -> Void) {
        let regular = CodeFont.font(family: "Menlo", size: 12), system = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)
        let missing = FontSetting(family: "Menlo", face: "NoSuchFace-Bold", size: 12)
        let other = FontSetting(family: "Menlo", face: "Courier-Bold", size: 12)
        let token = FontSetting(family: "", face: "purple-italic", size: 12)
        let gone = FontSetting(family: "No Such Family 77", face: "NoSuchFamily-Bold", size: 12)
        check(CodeFont.normalized(missing).face == "" && same(CodeFont.font(missing, size: 12), regular)
              && CodeFont.normalized(other).face == "" && same(CodeFont.font(other, size: 12), regular)
              && CodeFont.normalized(token).face == "" && same(CodeFont.font(token, size: 12), system)
              && CodeFont.normalized(gone) == FontSetting(family: "", face: "", size: 12),
              "fonts: a face the family does not have (or a family not installed) falls back to the regular face")
        CodeFont.apply(table: missing, code: token)
        check(same(CodeFont.ns(.table), regular) && same(CodeFont.ns(.code), system) && CodeFont.setting(.table).face == "",
              "fonts: applied, an unknown face is the regular one")
        CodeFont.apply(table: FontSetting(), code: FontSetting())
    }

    // MARK: the grid's rows

    @MainActor
    private static func rowHeight(_ check: (Bool, String) -> Void) {
        CodeFont.apply(table: FontSetting(), code: FontSetting(family: "", face: "", size: 20))
        let codeOnly = GridMetrics.rowHeight(CodeFont.grid)
        CodeFont.apply(table: FontSetting(family: "", face: "", size: 18), code: FontSetting())
        let tableBig = GridMetrics.rowHeight(CodeFont.grid)
        CodeFont.apply(table: FontSetting(family: "", face: "heavy-italic", size: 12), code: FontSetting())
        let face = GridMetrics.rowHeight(CodeFont.grid)
        check(codeOnly == 21 && tableBig > 25 && face >= 21,
              "fonts: the grid's row height follows the tables' font, not the code's (code 20 pt: \(codeOnly), tables 18 pt: \(tableBig), a heavy italic face: \(face))")
        CodeFont.apply(table: FontSetting(), code: FontSetting())
    }
}
