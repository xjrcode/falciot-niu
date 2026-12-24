import SwiftUI
import AppKit

/// Which database text a font setting is for (Settings › Appearance). The app's own text (labels, headers, buttons,
/// the filter bar) keeps the system font.
enum FontRole: String, CaseIterable, Sendable {
    /// Tables and fields: grid cells (tables and query results), the Row panel's values (summaries and editors), value
    /// lists, the values of the Structure, Sequences, Enum Types and Replication slots views, the MongoDB tree.
    case table
    /// Code: every code editor (SQL, definitions, DDL, routines, the MongoDB shell, aggregate and edit sheets, Redis
    /// and Bull JSON), the MongoDB JSON view and its find, projection and sort fields, completion lists, the Redis
    /// console.
    case code
}

/// One font setting: a family ("" the system's monospaced font, `CodeFont.systemFamily` the system's proportional
/// font), a face and a size in points. `FontSetting()` is SF Mono regular 12 pt, the Code default; the Tables and
/// fields default is `CodeFont.defaultSetting(.table)`. The face is "" for the family's regular face (the font as before faces
/// existed); for an installed family, the PostScript name of one of its members; for either system font, a token: a
/// weight name, with "-italic" for the italic (`SystemFace`).
struct FontSetting: Equatable, Sendable {
    var family = ""
    var face = ""
    var size = CodeFont.defaultSize
    /// Tables and fields only (off by default): a proportional font's digits made fixed-width (`CodeFont.tabularDigits`).
    var tabularDigits = false
    /// Tables and fields only: how numbers sit in grid cells (`NumberAlignment`, left by default). Not part of the
    /// font itself: Use Default Font leaves it as it is (`fontOnly`).
    var numberAlignment = NumberAlignment.left

    /// The setting without the number alignment: what Use Default Font compares and sets back.
    var fontOnly: FontSetting {
        var s = self
        s.numberAlignment = .left
        return s
    }
}

/// How numbers are aligned in the cells of grids (Settings › Appearance › Tables and fields › Number alignment): table
/// data, query results, the MongoDB Table view and its drilled levels, Redis list indexes and sorted-set scores. Left
/// is the default: every grid drew its values left-aligned before the setting existed. What is a number is what the
/// grid's owner already knows: a SQL column whose type `SQLTypeClass` reads as a number (boolean columns excepted), a
/// MongoDB value of a numeric BSON type (`GridCellKind.number`, the kind the grid colours as a number).
enum NumberAlignment: String, CaseIterable, Sendable {
    case left, center, right

    /// The stored value read back; anything else (a file from before the setting, a value it does not know) is left.
    init(setting: String) { self = NumberAlignment(rawValue: setting) ?? .left }

    var text: NSTextAlignment {
        switch self {
        case .left: return .left
        case .center: return .center
        case .right: return .right
        }
    }

    /// The control's labels, in the app's language. The keys say "(alignment)": "Left" and "Right" alone may mean
    /// other things elsewhere.
    var title: String {
        switch self {
        case .left: return L("Left (alignment)")
        case .center: return L("Centre (alignment)")
        case .right: return L("Right (alignment)")
        }
    }
}

/// A face of a system font, as `FontSetting.face` names it: "medium", "bold-italic"…; "" is regular. Its fonts are
/// made with `monospacedSystemFont(ofSize:weight:)` (SF Mono) or `systemFont(ofSize:weight:)` (SF Pro), plus the
/// italic trait.
struct SystemFace: Equatable, Sendable {
    var weight: NSFont.Weight = .regular
    var italic = false

    /// The weights offered, lightest first, with the token word of each.
    static let weights: [(word: String, weight: NSFont.Weight)] = [
        ("ultralight", .ultraLight), ("thin", .thin), ("light", .light), ("regular", .regular), ("medium", .medium),
        ("semibold", .semibold), ("bold", .bold), ("heavy", .heavy), ("black", .black),
    ]

    /// The face a token names; nil for a token that names none (it falls back to regular).
    init?(token: String) {
        if token.isEmpty { return }
        var word = token
        if word.hasSuffix("-italic") { italic = true; word.removeLast("-italic".count) }
        guard let w = Self.weights.first(where: { $0.word == word }) else { return nil }
        weight = w.weight
    }

    init(weight: NSFont.Weight, italic: Bool) { self.weight = weight; self.italic = italic }

    /// The token ("" for regular).
    var token: String {
        let word = Self.weights.first { $0.weight == weight }?.word ?? "regular"
        if word == "regular" && !italic { return "" }
        return italic ? word + "-italic" : word
    }
}

/// The fonts of database text (Settings › Appearance › Tables and fields, Code): any installed family, monospaced or
/// proportional, "" the system's monospaced font (SF Mono), in one of its faces. The size is the editor's and the Row
/// panel's; the grid uses half a point less, as before.
///
/// Both settings are resolved once when applied (at launch and when they change), not in view bodies: `ns` and `ui`
/// return the fonts made then. The values live behind a lock (read from any thread); `CodeFont.model` is what SwiftUI
/// observes, so views that built AppKit text from an old font are made again (`.id(CodeFont.model.revision)`).
enum CodeFont {
    static let defaultSize: Double = 12
    /// The family token of the system's proportional font (SF Pro). Installed family names never start with "@", and
    /// the system's own family names start with "."; "" stays the system's monospaced font (SF Mono).
    static let systemFamily = "@system"

    /// Whether `family` is one of the system fonts ("" SF Mono, `systemFamily` SF Pro), whose faces are tokens.
    static func isSystem(_ family: String) -> Bool { family.isEmpty || family == systemFamily }

    /// The system font `family` names at `size` and `weight`: SF Pro for `systemFamily`, else SF Mono.
    static func systemFont(_ family: String, size: CGFloat, weight: NSFont.Weight) -> NSFont {
        family == systemFamily ? NSFont.systemFont(ofSize: size, weight: weight) : NSFont.monospacedSystemFont(ofSize: size, weight: weight)
    }

    /// `f` with tabular digits (OpenType `tnum`: every digit as wide as the others), so numbers in a column line up
    /// digit under digit; letters keep their widths. A font without the feature comes back as it was drawn.
    static func tabularDigits(_ f: NSFont) -> NSFont {
        let feature: [NSFontDescriptor.FeatureKey: Int] = [.typeIdentifier: kNumberSpacingType, .selectorIdentifier: kMonospacedNumbersSelector]
        let d = f.fontDescriptor.addingAttributes([.featureSettings: [feature]])
        return NSFont(descriptor: d, size: f.pointSize) ?? f
    }

    /// Whether `family` is a monospaced one ("" SF Mono, or an installed family listed as monospaced): its digits are
    /// fixed-width already, so the tabular digits option does nothing there.
    static func isMonospacedFamily(_ family: String) -> Bool { family.isEmpty || families.monospaced.contains(family) }

    /// What a role uses while settings name nothing for it: Tables and fields the system font (SF Pro) in its medium
    /// weight, Code the system's monospaced font (SF Mono), regular; both 12 pt.
    static func defaultSetting(_ role: FontRole) -> FontSetting {
        role == .table ? FontSetting(family: systemFamily, face: "medium", size: defaultSize) : FontSetting()
    }
    static let sizeRange: ClosedRange<Double> = 9...24

    /// One role's fonts, made when applied.
    struct Resolved: @unchecked Sendable {   // NSFont and Font are immutable values here
        let setting: FontSetting
        let regular: NSFont
        let semibold: NSFont
        /// The grid's cells: half a point less.
        let grid: NSFont
        let ui: Font

        init(_ s: FontSetting) {
            setting = s
            let size = CGFloat(s.size)
            regular = CodeFont.font(s, size: size)
            semibold = CodeFont.font(s, size: size, weight: .semibold)
            grid = CodeFont.font(s, size: size - 0.5)
            ui = Font(regular as CTFont)
        }
    }

    private static let current = LockedValue<[FontRole: Resolved]>([.table: Resolved(defaultSetting(.table)), .code: Resolved(defaultSetting(.code))])

    private static func resolved(_ role: FontRole) -> Resolved { current.get()[role] ?? Resolved(defaultSetting(role)) }

    /// The setting in use for `role`, made valid (`normalized`).
    static func setting(_ role: FontRole) -> FontSetting { resolved(role).setting }

    /// What settings say, made valid: an unknown family falls back to the system font (and its face to regular), a
    /// face the family does not have to regular, a size out of range (or 0) to 12 pt.
    static func normalized(_ s: FontSetting) -> FontSetting {
        let f = s.family.trimmingCharacters(in: .whitespaces)
        let known = isSystem(f) || NSFontManager.shared.availableFontFamilies.contains(f)
        let family = known ? f : ""
        let face = known && hasFace(s.face, family: family) ? s.face : ""
        return FontSetting(family: family, face: face, size: sizeRange.contains(s.size) ? s.size : defaultSize, tabularDigits: s.tabularDigits,
                           numberAlignment: s.numberAlignment)
    }

    /// Whether `face` is one of `family`'s faces ("" always is).
    static func hasFace(_ face: String, family: String) -> Bool {
        if face.isEmpty { return true }
        if isSystem(family) { return SystemFace(token: face) != nil }
        return NSFont(name: face, size: 12)?.familyName == family
    }

    /// Applies the settings' values (at launch and when they change): each role's fonts are made once here.
    @MainActor static func apply(table: FontSetting, code: FontSetting) {
        let t = Resolved(normalized(table)), c = Resolved(normalized(code))
        current.set([.table: t, .code: c])
        // The number alignment is in the tables' revision too: open grids are made again with it (left adds nothing,
        // so revisions from before it read the same).
        let rev = { (s: FontSetting) in
            "\(s.family)|\(s.face)|\(s.size)" + (s.tabularDigits ? "|tnum" : "") + (s.numberAlignment == .left ? "" : "|numbers-\(s.numberAlignment.rawValue)")
        }
        if model.tableRevision != rev(t.setting) { model.tableRevision = rev(t.setting) }
        if model.codeRevision != rev(c.setting) { model.codeRevision = rev(c.setting) }
    }

    /// Both roles the same family and size, regular face (checks and screenshots).
    @MainActor static func apply(family: String, size: Double) {
        let s = FontSetting(family: family, face: "", size: size)
        apply(table: s, code: s)
    }

    @MainActor static let model = Model()

    @Observable @MainActor
    final class Model {
        /// Change with each role's family, face or size.
        var tableRevision = "\(CodeFont.systemFamily)|medium|\(CodeFont.defaultSize)"
        var codeRevision = "||\(CodeFont.defaultSize)"
        /// Either: what a tab's views are made again on (`WorkspaceView`).
        var revision: String { tableRevision + "/" + codeRevision }
    }

    /// `role`'s font at its size plus `delta` points (the grid uses -0.5, small labels -1), bolder for keywords and
    /// keys. The usual ones come made; others are made here.
    static func ns(_ role: FontRole, _ delta: CGFloat = 0, weight: NSFont.Weight = .regular) -> NSFont {
        let r = resolved(role)
        if delta == 0 && weight == .regular { return r.regular }
        if delta == 0 && weight == .semibold { return r.semibold }
        if delta == -0.5 && weight == .regular { return r.grid }
        return font(r.setting, size: CGFloat(r.setting.size) + delta, weight: weight)
    }

    static func ui(_ role: FontRole, _ delta: CGFloat = 0, weight: NSFont.Weight = .regular) -> Font {
        if delta == 0 && weight == .regular { return resolved(role).ui }
        return Font(ns(role, delta, weight: weight) as CTFont)
    }

    /// The font of grid cells (the table font, half a point less).
    static var grid: NSFont { resolved(.table).grid }

    /// How grid cells align numbers (Tables and fields' number alignment, applied with the fonts).
    static var numberAlignment: NumberAlignment { resolved(.table).setting.numberAlignment }

    /// `s` at `size`, `weight` (regular, or semibold for keywords and keys). The regular face ("") is the font as it
    /// was before faces: `font(family:size:weight:)`. A face the family does not have falls back to it.
    static func font(_ s: FontSetting, size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let made = untabulated(s, size: size, weight: weight)
        return s.tabularDigits && !isMonospacedFamily(s.family) ? tabularDigits(made) : made
    }

    private static func untabulated(_ s: FontSetting, size: CGFloat, weight: NSFont.Weight) -> NSFont {
        let size = max(6, size)
        guard !s.face.isEmpty else { return font(family: s.family, size: size, weight: weight) }
        if isSystem(s.family) {
            guard let f = SystemFace(token: s.face) else { return font(family: s.family, size: size, weight: weight) }
            // Keywords and keys: at least semibold, heavier when the face is.
            let w = weight == .regular ? f.weight : NSFont.Weight(max(f.weight.rawValue, weight.rawValue))
            let base = systemFont(s.family, size: size, weight: w)
            return f.italic ? italic(base) : base
        }
        guard let base = NSFont(name: s.face, size: size), base.familyName == s.family else {
            return font(family: s.family, size: size, weight: weight)
        }
        guard weight != .regular else { return base }
        let bold = NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask)
        return bold
    }

    /// The italic of `f`, or `f` when it has none.
    static func italic(_ f: NSFont) -> NSFont {
        let d = f.fontDescriptor.withSymbolicTraits(f.fontDescriptor.symbolicTraits.union(.italic))
        return NSFont(descriptor: d, size: f.pointSize) ?? f
    }

    /// `family` at `size` (the regular face); the system's proportional font for `systemFamily`, its monospaced font
    /// when it is "" or not installed.
    static func font(family: String, size: CGFloat, weight: NSFont.Weight = .regular) -> NSFont {
        let size = max(6, size)
        if family == systemFamily { return systemFont(family, size: size, weight: weight) }
        let system = NSFont.monospacedSystemFont(ofSize: size, weight: weight)
        guard !family.isEmpty, let f = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: size) else { return system }
        guard weight != .regular else { return f }
        // NSFontManager weights: 5 regular, 8-9 semibold/bold.
        return NSFontManager.shared.font(withFamily: family, traits: weight.rawValue >= NSFont.Weight.bold.rawValue ? .boldFontMask : [],
                                         weight: weight.rawValue >= NSFont.Weight.semibold.rawValue ? 9 : 6, size: size)
            ?? NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask)
    }

    /// A face offered in Settings: `id` is what `FontSetting.face` stores ("" for the regular face).
    struct Face: Identifiable, Equatable, Sendable {
        var id: String
        /// The face's own name (installed families) or its weight's name (the system font), for the menu.
        var name: String
        /// NSFontManager's weight scale (0–15, 5 regular) and whether it is italic: the order of the menu, and how a
        /// face is matched in another family.
        var weight: Int
        var italic: Bool
    }

    /// `family`'s faces, lightest first, upright before italic; the regular one's id is "".
    static func faces(family: String) -> [Face] {
        if isSystem(family) {
            var out: [Face] = []
            for (i, w) in SystemFace.weights.enumerated() {
                for it in [false, true] {
                    let f = SystemFace(weight: w.weight, italic: it)
                    out.append(Face(id: f.token, name: systemFaceName(f), weight: managerWeight(i), italic: it))
                }
            }
            return out
        }
        let regular = font(family: family, size: 12).fontName
        let members = NSFontManager.shared.availableMembers(ofFontFamily: family) ?? []
        let out = members.compactMap { m -> Face? in
            guard m.count >= 4, let ps = m[0] as? String, let name = m[1] as? String else { return nil }
            let weight = (m[2] as? Int) ?? (m[2] as? NSNumber)?.intValue ?? 5
            let traits = NSFontTraitMask(rawValue: (m[3] as? UInt) ?? (m[3] as? NSNumber)?.uintValue ?? 0)
            return Face(id: ps == regular ? "" : ps, name: name, weight: weight, italic: traits.contains(.italicFontMask))
        }
        return out.sorted { ($0.weight, $0.italic ? 1 : 0, $0.name) < ($1.weight, $1.italic ? 1 : 0, $1.name) }
    }

    /// The face of `family` closest to `face` of `from`: the same italic and the nearest weight, else regular ("").
    static func closestFace(_ face: String, from: String, in family: String) -> String {
        guard !face.isEmpty, let old = faces(family: from).first(where: { $0.id == face }) else { return "" }
        let candidates = faces(family: family).filter { $0.italic == old.italic }
        return candidates.min { abs($0.weight - old.weight) < abs($1.weight - old.weight) }?.id ?? ""
    }

    /// NSFontManager's weight for the system weights' list position (ultralight 2 … regular 5 … black 12).
    private static func managerWeight(_ index: Int) -> Int { [2, 3, 4, 5, 6, 8, 9, 10, 12][min(index, 8)] }

    /// "Medium", "Bold Italic"…, in the app's language. The keys say "(font weight)": "Light" alone is the light
    /// appearance.
    static func systemFaceName(_ f: SystemFace) -> String {
        let names: [(NSFont.Weight, String)] = [
            (.ultraLight, L("Ultralight (font weight)")), (.thin, L("Thin (font weight)")), (.light, L("Light (font weight)")),
            (.regular, L("Regular (font weight)")), (.medium, L("Medium (font weight)")), (.semibold, L("Semibold (font weight)")),
            (.bold, L("Bold (font weight)")), (.heavy, L("Heavy (font weight)")), (.black, L("Black (font weight)")),
        ]
        let w = names.first { $0.0 == f.weight }?.1 ?? L("Regular (font weight)")
        if !f.italic { return w }
        return f.weight == .regular ? L("Italic (font style)") : String(format: L("%@ Italic (font style)"), w)
    }

    /// Whether a family is monospaced: flagged fixed-pitch by the system, or "i", "M" and space equally wide (some
    /// fonts lack the flag).
    static func isMonospaced(_ family: String) -> Bool {
        guard let f = NSFontManager.shared.font(withFamily: family, traits: [], weight: 5, size: 12) else { return false }
        if f.isFixedPitch { return true }
        let w = ["i", "M", " "].map { ($0 as NSString).size(withAttributes: [.font: f]).width }
        return w[0] > 0 && abs(w[0] - w[1]) < 0.01 && abs(w[0] - w[2]) < 0.01
    }

    /// The name shown for a family: the system fonts' own names, else the family's.
    static func displayName(_ family: String) -> String {
        family.isEmpty ? L("System monospaced (SF Mono)") : family == systemFamily ? L("System (SF Pro)") : family
    }

    /// Installed families (hidden ones, starting with ".", left out, so the system fonts are not here: they are offered
    /// as "" and `systemFamily`), monospaced first, each list sorted.
    static let families: (monospaced: [String], proportional: [String]) = {
        var mono: [String] = [], prop: [String] = []
        for fam in NSFontManager.shared.availableFontFamilies where !fam.hasPrefix(".") {
            if isMonospaced(fam) { mono.append(fam) } else { prop.append(fam) }
        }
        let order: (String, String) -> Bool = { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        return (mono.sorted(by: order), prop.sorted(by: order))
    }()
}

/// Sizes of grid rows and columns, from the font's own metrics (so a larger or proportional font gets taller rows and
/// wider columns). Pure: tested.
enum GridMetrics {
    /// The row height for `font`: its line height plus the padding that gives the default font (SF Mono 11.5) the 21
    /// points rows have always had.
    static func rowHeight(_ font: NSFont) -> CGFloat {
        let base = NSFont.monospacedSystemFont(ofSize: 11.5, weight: .regular)
        return max(16, ceil(lineHeight(font)) + (21 - ceil(lineHeight(base))))
    }

    static func lineHeight(_ font: NSFont) -> CGFloat { NSLayoutManager().defaultLineHeight(for: font) }

    /// A column's starting width: wide enough for its name (in the header's bold font) and its longest sample value (the
    /// first 48 characters, in the cells' font), between 60 and 420 points scaled by the font's size.
    /// The column titles of the grids: bold, at the header's own size.
    static var headerFont: NSFont { .boldSystemFont(ofSize: NSFont.smallSystemFontSize) }

    /// A column's title as the header draws it: bold, the header's text colour (dynamic, so it follows the
    /// appearance), cut at the end when the column is narrower; a number column's title aligned as its numbers.
    static func headerTitle(_ name: String, alignment: NSTextAlignment = .natural, bar: Bool = false) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingTail
        p.alignment = alignment
        // The header cell keeps about 3 pt before a title at its left edge but only 1.5 at its right: a right-aligned
        // title is held 2 pt further in, so it sits as far from its column's edge as a left-aligned one does.
        if alignment == .right { p.tailIndent = -2 }
        // Clear of the bar a column's mark draws at its left edge.
        if bar { p.firstLineHeadIndent = 4; p.headIndent = 4 }
        return NSAttributedString(string: name, attributes: [.font: headerFont, .foregroundColor: NSColor.headerTextColor, .paragraphStyle: p])
    }

    /// `marks`: the room the column's cell marks take from the text (`GridCellContent.markRoom`), added to the values'
    /// width (not to the name's: the header has no marks).
    static func columnWidth(name: String, samples: [String], font: NSFont, headerFont: NSFont = GridMetrics.headerFont,
                            prefix: Int = 48, maxWidth: CGFloat = 420, marks: CGFloat = 0) -> CGFloat {
        func width(_ s: String, _ f: NSFont) -> CGFloat { ceil((s as NSString).size(withAttributes: [.font: f]).width) }
        let header = width(name, headerFont) + 30   // the sort indicator and the header's margins
        let longest = samples.map { width(String($0.prefix(prefix)), font) }.max() ?? 0
        let scale = max(1, font.pointSize / 11.5)
        return min(max(max(header, longest + 16 + marks), 60), maxWidth * scale + marks)
    }

    /// A double-click on a header's right edge: wide enough for the name and every loaded value (their first 160
    /// characters), up to 760 points scaled by the font, at least 60.
    static func fitWidth(name: String, samples: [String], font: NSFont, marks: CGFloat = 0) -> CGFloat {
        columnWidth(name: name, samples: samples, font: font, prefix: 160, maxWidth: 760, marks: marks)
    }
}
