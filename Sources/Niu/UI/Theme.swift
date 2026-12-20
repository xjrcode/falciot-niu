import SwiftUI
import AppKit

enum Theme {
    static func color(_ tag: EnvTag) -> Color {
        switch tag {
        case .local: return Color(red: 0.36, green: 0.62, blue: 0.36)
        case .development: return Color(red: 0.25, green: 0.52, blue: 0.86)
        case .testing: return Color(red: 0.55, green: 0.42, blue: 0.80)
        case .staging: return Color(red: 0.92, green: 0.58, blue: 0.18)
        case .production: return Color(red: 0.86, green: 0.27, blue: 0.24)
        }
    }

    static func color(_ kind: DBKind) -> Color {
        switch kind {
        case .postgres: return Color(red: 0.20, green: 0.40, blue: 0.60)
        case .mysql: return Color(red: 0.00, green: 0.46, blue: 0.56)
        case .mariadb: return Color(red: 0.62, green: 0.42, blue: 0.27)
        case .sqlserver: return Color(red: 0.75, green: 0.18, blue: 0.18)
        case .sqlite: return Color(red: 0.27, green: 0.47, blue: 0.70)
        case .csv: return Color(red: 0.20, green: 0.58, blue: 0.35)
        case .bigquery: return Color(red: 0.26, green: 0.52, blue: 0.96)
        case .redis: return Color(red: 0.84, green: 0.22, blue: 0.17)
        case .mongo: return Color(red: 0.07, green: 0.55, blue: 0.29)
        case .steampipe: return .indigo
        case .duckdb: return .orange
        case .pawrly: return .purple
        case .openapi: return .indigo
        case .odata: return .blue
        case .graphql: return .pink
        case .businesscentral: return Color(red: 0.00, green: 0.50, blue: 0.52)
        }
    }

    static func redisTypeColor(_ type: String) -> Color {
        switch type {
        case "string": return .blue
        case "hash": return .purple
        case "list": return .orange
        case "set": return .teal
        case "zset": return .pink
        case "stream": return .green
        default: return .gray
        }
    }

    static func bullColor(_ s: BullState) -> Color {
        switch s {
        case .waiting: return .blue
        case .active: return .orange
        case .delayed: return .purple
        case .prioritized: return .indigo
        case .waitingChildren: return .teal
        case .completed: return .green
        case .failed: return .red
        case .paused: return .gray
        }
    }

    /// The queue board's cards (`QueueBoardView`): the card, the bar's grey track, and the bar's parts with the
    /// "FAILED n" mark. Green and red are a vivid pair chosen by eye, the same in light and dark (`#65C728`,
    /// `#FF4D4D`). Every part is at least 3:1 on the card and on the track and the red text at least 4.5:1 on the
    /// card, with exceptions taken knowingly on the light card: the green is 2.0:1 there (1.7:1 on the track) and the
    /// red 3.05:1 (2.55:1 on the track, and so is its "FAILED n" text, under the 4.5:1 of text). The bar repeats what
    /// the card says in text, and the failed count sits beside a dot and the word, so colour is never the only
    /// carrier. Checked by `SelfTestQueueBoard`.
    static let bullCardHex: (light: UInt32, dark: UInt32) = (0xF7F7F8, 0x262628)
    static let bullTrackHex: (light: UInt32, dark: UInt32) = (0xE3E3E6, 0x3E3E42)
    static let bullHealthyHex: (light: UInt32, dark: UInt32) = (0x65C728, 0x65C728)
    static let bullFailedHex: (light: UInt32, dark: UInt32) = (0xFF4D4D, 0xFF4D4D)
    static let bullActiveHex: (light: UInt32, dark: UInt32) = (0xC93400, 0xFFB340)
    static let bullPendingHex: (light: UInt32, dark: UInt32) = (0x0040DD, 0x409CFF)
    static var bullCard: Color { Color(nsColor: Palette.dynamic(bullCardHex.light, bullCardHex.dark)) }
    static var bullTrack: Color { Color(nsColor: Palette.dynamic(bullTrackHex.light, bullTrackHex.dark)) }
    static var bullHealthy: Color { Color(nsColor: Palette.dynamic(bullHealthyHex.light, bullHealthyHex.dark)) }
    static var bullFailed: Color { Color(nsColor: Palette.dynamic(bullFailedHex.light, bullFailedHex.dark)) }
    static var bullActive: Color { Color(nsColor: Palette.dynamic(bullActiveHex.light, bullActiveHex.dark)) }
    static var bullPending: Color { Color(nsColor: Palette.dynamic(bullPendingHex.light, bullPendingHex.dark)) }

    /// The chrome surface: the bands around a tab's content (the tab strip, a tab's header, the table's filter bar,
    /// the Row panel's header, the bottom bar) on one grey a step apart from the content (the grid, the fields, the
    /// editors), which keeps the window's white (dark: its near black), with the hairline the bands already have where
    /// they meet it. Solid, not a material: a material inside the window has only white content under it, so it would
    /// show nothing through, and it goes flat grey in a background window and with Reduce transparency; one colour is
    /// the same in all of them. Light: a cool grey 1.09:1 from white that keeps the push buttons' fill apart from it;
    /// dark: a step lighter than the content (checked by `SelfTestChromeSurface`). Applied with `chromeSurface()`.
    static let chromeSurfaceHex: (light: UInt32, dark: UInt32) = (0xF5F5F7, 0x262628)
    static var nsChromeSurface: NSColor { Palette.dynamic(chromeSurfaceHex.light, chromeSurfaceHex.dark) }
    static var chromeSurface: Color { Color(nsColor: nsChromeSurface) }

    /// Behind the statement Run would send, in a SQL editor with several statements.
    static let statementBandHex: (light: UInt32, dark: UInt32) = (0xEDF2FA, 0x2B313A)
    static var nsStatementBand: NSColor { Palette.dynamic(statementBandHex.light, statementBandHex.dark) }

    /// Database text in tables and fields (Settings › Appearance › Tables and fields), at its size.
    static var tableMono: Font { CodeFont.ui(.table) }
    static var nsTableMono: NSFont { CodeFont.ns(.table) }
    /// Code (Settings › Appearance › Code), at its size.
    static var codeMono: Font { CodeFont.ui(.code) }
    static var nsCodeMono: NSFont { CodeFont.ns(.code) }
}

/// The rounded square with a two-letter code used for each database kind.
struct KindBadge: View {
    let kind: DBKind
    var size: CGFloat = 30
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24)
            .fill(Theme.color(kind).gradient)
            .frame(width: size, height: size)
            .overlay(Text(kind.short).font(.system(size: size * 0.4, weight: .bold)).foregroundStyle(.white))
    }
}

struct TagPill: View {
    let tag: EnvTag
    /// Text size and vertical padding (the sidebar's density makes them smaller).
    var font: CGFloat = 10
    var vertical: CGFloat = 1.5
    /// Increased on a row drawn in the accent colour (a focused list's own selection): the pill then gets an opaque
    /// backing, so its colour still reads on any accent.
    @Environment(\.backgroundProminence) private var prominence
    var body: some View {
        Text(verbatim: L(tag.title).lowercased())
            .font(.system(size: font, weight: .semibold))
            .padding(.horizontal, 6).padding(.vertical, vertical)
            .background(Theme.color(tag).opacity(0.18), in: Capsule())
            .background(prominence == .increased ? Color(nsColor: .windowBackgroundColor) : Color.clear, in: Capsule())
            .foregroundStyle(Theme.color(tag))
    }
}

struct ErrorBanner: View {
    let text: String
    var onClose: (() -> Void)? = nil
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red)
            Text(verbatim: text).font(.callout).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
            if let onClose { Button { onClose() } label: { Image(systemName: "xmark") }.buttonStyle(.borderless).iconControl(L("Dismiss")) }
        }
        .padding(.horizontal, 12).padding(.vertical, 7)
        .background(Color.red.opacity(0.08))
    }
}

struct BarDivider: View {
    var body: some View { Divider().frame(height: 14) }
}

func formatBytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}

/// How long something took, as the bars under the results say it: milliseconds under a second ("412 ms"), seconds
/// from there ("11,08 s", one decimal from ten seconds), minutes and seconds from a minute ("2 min 05 s"). The
/// exact milliseconds are the tooltip (`ElapsedText`).
func formatElapsed(_ t: TimeInterval) -> String {
    let ms = Int((t * 1000).rounded(.down))
    if ms < 1000 { return String(format: L("%d ms"), ms) }
    if t < 60 { return t.formatted(.number.precision(.fractionLength(t < 10 ? 2 : 1)).locale(Localization.locale)) + " s" }
    let s = Int(t.rounded())
    return String(format: "%d min %02d s", s / 60, s % 60)
}

/// The time a result took, short, with the exact milliseconds when the pointer rests on it.
struct ElapsedText: View {
    let seconds: TimeInterval
    var body: some View {
        Text(verbatim: formatElapsed(seconds)).monospacedDigit().foregroundStyle(.secondary)
            .help(String(format: L("%d ms"), Int((seconds * 1000).rounded(.down))))
    }
}

/// Shared: a DateFormatter is costly to create, and tables call `formatMillis` for every row they draw.
/// Formatting with one instance from several threads is safe (macOS 10.9 and later).
private let millisFormatter: DateFormatter = {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return f
}()

func formatMillis(_ ms: Int64?) -> String {
    guard let ms, ms > 0 else { return "—" }
    return millisFormatter.string(from: Date(timeIntervalSince1970: Double(ms) / 1000))
}

func prettyJSONIfPossible(_ s: String) -> String {
    guard let d = s.data(using: .utf8),
          let obj = try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed]),
          obj is [Any] || obj is [String: Any],
          let out = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
          let str = String(data: out, encoding: .utf8) else { return s }
    return str
}

/// A two-pane split whose side pane keeps a fixed, draggable width (HSplitView shares space evenly
/// and ignores ideal widths). `side` is the pane at the leading or trailing edge.
struct SidePaneSplit<Side: View, Main: View>: View {
    enum Edge { case leading, trailing }
    let edge: Edge
    @State var width: CGFloat
    var minWidth: CGFloat = 160
    var maxWidth: CGFloat = 600
    var showSide = true
    /// The side pane stays made while hidden (laid out at its width, clipped to nothing, no clicks, hidden from
    /// VoiceOver), so showing it again makes nothing: the Row panel's fields took 30–40 ms to make again each time.
    var keepsSide = false
    /// The width the person dragged the pane to (when the drag ends): an owner that keeps it passes it back as
    /// `width` when the pane is made again.
    var onResize: ((CGFloat) -> Void)? = nil
    @ViewBuilder let side: () -> Side
    @ViewBuilder let main: () -> Main
    @State private var dragStart: CGFloat?

    var body: some View {
        HStack(spacing: 0) {
            if edge == .leading && showSide { side().frame(width: width); handle }
            main().frame(maxWidth: .infinity, maxHeight: .infinity)
            if edge == .trailing {
                if keepsSide {
                    if showSide { handle }
                    side().frame(width: width)
                        .frame(width: showSide ? width : 0, alignment: .leading).clipped()
                        .allowsHitTesting(showSide).accessibilityHidden(!showSide)
                } else if showSide {
                    handle; side().frame(width: width)
                }
            }
        }
    }

    private var handle: some View {
        Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1)
            .overlay(Color.clear.frame(width: 7).contentShape(Rectangle())
                .onHover { inside in if inside { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() } }
                .gesture(DragGesture(minimumDistance: 1).onChanged { g in
                    let start = dragStart ?? width
                    dragStart = start
                    let delta = edge == .leading ? g.translation.width : -g.translation.width
                    width = min(maxWidth, max(minWidth, start + delta))
                }.onEnded { _ in dragStart = nil; onResize?(width) }))
    }
}

extension Font.Weight {
    /// The AppKit weight of the same name.
    var ns: NSFont.Weight {
        switch self {
        case .ultraLight: return .ultraLight
        case .thin: return .thin
        case .light: return .light
        case .medium: return .medium
        case .semibold: return .semibold
        case .bold: return .bold
        case .heavy: return .heavy
        case .black: return .black
        default: return .regular
        }
    }
}
