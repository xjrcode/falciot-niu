import SwiftUI
import AppKit

/// Niu's segmented choice, used instead of `.pickerStyle(.segmented)` everywhere: the selected segment is drawn
/// by the app (Palette: a white segment with primary text in light mode, a mid-grey one with white text in dark),
/// so it reads the same in a key or background window and with any system accent; the system control picks its
/// colours from the accent and the window state.
///
/// Each segment is a button: with keyboard navigation on (Tab) every segment is reachable and Space chooses it; the
/// left and right arrows move the choice while one has the focus. VoiceOver reads the control as one picker
/// (`accessibilityRepresentation`), with the choices and the selected one.
struct SegmentedPicker<Value: Hashable>: View {
    /// Shown as the row's label in a form; nil (or empty) for none.
    let title: String?
    @Binding var selection: Value
    let options: [(value: Value, label: String)]

    /// Marks the control for UI checks (the click probe finds it by this).
    static var accessibilityID: String { "niu.segmented" }

    @Environment(\.isEnabled) private var enabled
    @Environment(\.controlSize) private var controlSize

    init(_ title: String? = nil, selection: Binding<Value>, options: [(value: Value, label: String)]) {
        self.title = title
        _selection = selection
        self.options = options
    }

    var body: some View {
        if let title, !title.isEmpty {
            LabeledContent { control } label: { Text(verbatim: title) }
        } else {
            control
        }
    }

    private var small: Bool { controlSize == .small || controlSize == .mini }

    private var control: some View {
        HStack(spacing: 1) {
            ForEach(Array(options.enumerated()), id: \.element.value) { i, o in
                segment(o, index: i)
            }
        }
        .padding(2)
        .background(Color(nsColor: Palette.segmentTrack), in: RoundedRectangle(cornerRadius: small ? 6 : 7, style: .continuous))
        .opacity(enabled ? 1 : 0.45)
        .fixedSize()
        .accessibilityRepresentation {
            Picker(title ?? "", selection: $selection) {
                ForEach(options, id: \.value) { o in Text(verbatim: o.label).tag(o.value) }
            }
            .accessibilityIdentifier(Self.accessibilityID)
        }
    }

    private func segment(_ o: (value: Value, label: String), index: Int) -> some View {
        let on = o.value == selection
        return Button { selection = o.value } label: {
            Text(verbatim: o.label)
                .font(.system(size: small ? 11 : 13, weight: on ? .semibold : .regular))
                .foregroundStyle(Color(nsColor: Palette.text))
                .lineLimit(1)
                .padding(.horizontal, small ? 9 : 11)
                .frame(minHeight: small ? 18 : 22)
                .contentShape(Rectangle())
                .background(SegmentAnchor(selected: on))
        }
        .buttonStyle(SegmentButtonStyle(on: on, small: small))
        .onKeyPress(.leftArrow) { move(-1, from: index) }
        .onKeyPress(.rightArrow) { move(1, from: index) }
    }

    private func move(_ by: Int, from index: Int) -> KeyPress.Result {
        let j = index + by
        guard options.indices.contains(j) else { return .ignored }
        selection = options[j].value
        return .handled
    }
}

/// A segment: the selected one on the white / grey band with a faint shadow; an unselected one gets a band of its own
/// under the pointer and a darker one pressed.
private struct SegmentButtonStyle: ButtonStyle {
    let on: Bool
    let small: Bool

    func makeBody(configuration: Configuration) -> some View { SegmentBody(configuration: configuration, on: on, small: small) }

    private struct SegmentBody: View {
        let configuration: ButtonStyleConfiguration
        let on: Bool
        let small: Bool
        @Environment(\.isEnabled) private var enabled
        @Environment(\.forcedButtonLook) private var forced
        @State private var hovering = false

        var body: some View {
            let pressed = enabled && !on && (configuration.isPressed || forced == .pressed)
            let hover = enabled && !on && (hovering || forced == .hover)
            let band: NSColor? = on ? Palette.segmentSelected : pressed ? Palette.segmentPressed : hover ? Palette.segmentHover : nil
            configuration.label
                .background {
                    if let band {
                        RoundedRectangle(cornerRadius: small ? 5 : 6, style: .continuous)
                            .fill(Color(nsColor: band))
                            .shadow(color: .black.opacity(on ? 0.12 : 0), radius: 0.5, y: 0.5)
                    }
                }
                .onHover { hovering = $0 }
        }
    }
}

/// An empty AppKit view behind each segment that says whether it is the selected one: UI checks find the segments by
/// it (SwiftUI buttons are not AppKit views). Draws nothing, takes no clicks, hidden from accessibility.
final class SegmentAnchorView: NSView {
    var selected = false
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func isAccessibilityElement() -> Bool { false }
}

private struct SegmentAnchor: NSViewRepresentable {
    let selected: Bool
    func makeNSView(context: Context) -> SegmentAnchorView { SegmentAnchorView() }
    func updateNSView(_ v: SegmentAnchorView, context: Context) { v.selected = selected }
}
