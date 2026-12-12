import SwiftUI
import AppKit

/// `buttons`: the push-button styles in a window of their own with the app's root tint and button style (as the main
/// window and Settings have them): the primary one (Apply), the secondary one (Close), a destructive one (Discard
/// All…), an icon-only one (`iconControl`, small as in the bottom bars), a segmented choice and the ControlGroup arrows
/// of Review Changes, each normal, under the pointer, pressed and disabled. Under the pointer and pressed are drawn
/// with `forcedButtonLook` (no pointer here); the system's ControlGroup and pop-ups ignore it.
extension ScreenshotRunner {
    static func buttonsWindow() -> NSWindow {
        // NIU_SCREENSHOT_KEY=1: drawn as the key window (the user saw the dim buttons in a key sheet).
        let key = ProcessInfo.processInfo.environment["NIU_SCREENSHOT_KEY"] == "1"
        let w = (key ? KeyLookingWindow.self : NSWindow.self).init(contentRect: NSRect(x: 0, y: 0, width: 720, height: 470),
                                                                    styleMask: [.titled], backing: .buffered, defer: false)
        w.title = "Buttons"
        w.contentView = NSHostingView(rootView: ButtonSampler()
            .tint(Color.paletteTint)
            .buttonStyle(SecondaryButtonStyle()))
        w.center()
        if AppDelegate.screenshotBehind { w.orderBack(nil) } else { w.orderFront(nil) }
        return w
    }
}

private struct ButtonSampler: View {
    private enum State: String, CaseIterable { case normal, hover, pressed, disabled }

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 14) {
            GridRow {
                Color.clear.frame(width: 80, height: 1)
                ForEach(State.allCases, id: \.self) { Text(verbatim: $0.rawValue).font(.caption).foregroundStyle(.secondary) }
            }
            row("Primary") { Button {} label: { Text(verbatim: "Apply") }.primaryAction() }
            row("Secondary") { Button {} label: { Text(verbatim: "Close") } }
            row("Destructive") { Button(role: .destructive) {} label: { Text(verbatim: "Discard All…") } }
            row("Bar icon") { Button {} label: { Image(systemName: "plus") }.iconControl("Add").controlSize(.small) }
            row("Segmented") { SegmentedSample().controlSize(.small) }
            row("Arrows") {
                ControlGroup {
                    Button {} label: { Image(systemName: "arrow.up") }.iconControl("Up")
                    Button {} label: { Image(systemName: "arrow.down") }.iconControl("Down")
                }
                .fixedSize()
            }
            row("Pop-ups") {
                HStack {
                    PickerSample()
                    Menu { Button {} label: { Text(verbatim: "Close") } } label: { Text(verbatim: "Menu") }.fixedSize()
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func row<V: View>(_ title: String, @ViewBuilder _ sample: @escaping () -> V) -> some View {
        GridRow {
            Text(verbatim: title).foregroundStyle(.secondary).frame(width: 80, alignment: .leading)
            ForEach(State.allCases, id: \.self) { st in
                sample()
                    .environment(\.forcedButtonLook, st == .hover ? .hover : st == .pressed ? .pressed : nil)
                    .disabled(st == .disabled)
            }
        }
    }
}

private struct SegmentedSample: View {
    @State private var v = 0
    var body: some View { SegmentedPicker(selection: $v, options: [(0, "Data"), (1, "Structure")]) }
}

private struct PickerSample: View {
    @State private var v = "Staging"
    var body: some View {
        Picker("", selection: $v) { ForEach(["Local", "Staging", "Production"], id: \.self) { Text(verbatim: $0).tag($0) } }
            .labelsHidden().fixedSize()
    }
}
