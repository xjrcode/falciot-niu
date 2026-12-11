import SwiftUI
import AppKit

/// Where connections can come from. One source for now; the list keeps room for more.
struct ImportSheet: View {
    enum Action { case tablePlus }
    let done: (Action?) -> Void
    /// Looked up once when the sheet opens, not on every redraw.
    @State private var tablePlusFound = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import Connections").font(.headline)
            Text("What is imported is copied to your data folder; the other app is not touched.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            Text(verbatim: "TablePlus").fontWeight(.medium)
                            if tablePlusFound {
                                Text("Installed").font(.caption2).padding(.horizontal, 6).padding(.vertical, 1)
                                    .background(Color.paletteSelection, in: Capsule()).foregroundStyle(Color.paletteText)
                            }
                        }
                        Text("Reads the connections and groups saved by TablePlus on this Mac, without changing them. Passwords stay in that app: each connection asks for its password the first time. SSH settings come along.")
                            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        if !tablePlusFound {
                            Text("No TablePlus connections were found on this Mac.").font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                    Spacer(minLength: 8)
                    Button("Import All") { done(.tablePlus) }.disabled(!tablePlusFound)
                }
                .padding(.vertical, 10).padding(.horizontal, 12)
            }
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.12)))
            Text("Importing again updates the connections that came from there and keeps the passwords typed here.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Close") { done(nil) }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(18)
        .frame(width: 520)
        .onAppear { tablePlusFound = ImportSheet.screenshotFound ?? TablePlusImport.available }
    }

    /// Screenshots run in a throwaway profile and never look at another app's files: they show the source as found.
    @MainActor static var screenshotFound: Bool?
}
