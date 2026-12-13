import SwiftUI
import AppKit

/// Where connections can come from: one list of sources, each a row with what it reads and its button. TablePlus is
/// read from its own folder on this Mac (Import All); DBeaver and Studio 3T from a file the person picks (Choose
/// File…). None brings passwords.
struct ImportSheet: View {
    let done: (ImportSource?) -> Void
    /// Looked up once when the sheet opens, not on every redraw.
    @State private var tablePlusFound = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import Connections").font(.headline)
            Text("What is imported is copied to your data folder; the other app and its files are not touched. Only a Studio 3T file exported with passwords brings them; any other connection asks for its password the first time.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            VStack(spacing: 0) {
                ForEach(ImportSource.allCases) { source in
                    if source != ImportSource.allCases.first { Divider().padding(.horizontal, 12) }
                    row(source)
                }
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
        .frame(width: 540)
        .onAppear { tablePlusFound = ImportSheet.screenshotFound ?? TablePlusImport.available }
    }

    private func row(_ source: ImportSource) -> some View {
        HStack(alignment: .top, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(verbatim: source.title).fontWeight(.medium)
                    if source == .tablePlus && tablePlusFound {
                        Text("Installed").font(.caption2).padding(.horizontal, 6).padding(.vertical, 1)
                            .background(Color.paletteSelection, in: Capsule()).foregroundStyle(Color.paletteText)
                    }
                }
                Text(verbatim: Self.detail(source))
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if source == .tablePlus && !tablePlusFound {
                    Text("No TablePlus connections were found on this Mac.").font(.caption).foregroundStyle(.tertiary)
                }
            }
            Spacer(minLength: 8)
            // One width for the three buttons' column, so the descriptions wrap at the same place.
            Group {
                if source == .tablePlus {
                    Button("Import All") { done(.tablePlus) }.disabled(!tablePlusFound)
                } else {
                    Button("Choose File…") { done(source) }
                }
            }
            .frame(width: 124, alignment: .trailing)
        }
        .padding(.vertical, 10).padding(.horizontal, 12)
    }

    /// What each source reads, in the app's language.
    static func detail(_ source: ImportSource) -> String {
        switch source {
        case .tablePlus:
            return L("Reads the connections and groups saved by TablePlus on this Mac, without changing them. Passwords stay in that app: each connection asks for its password the first time. SSH settings come along.")
        case .dbeaver:
            return L("Reads a DBeaver project's data-sources.json that you choose: connections, folders as groups, SSH and SSL settings. Passwords and user names stay in DBeaver's encrypted credentials file, which is not read.")
        case .studio3T:
            return L("Reads a file of MongoDB connection strings exported from Studio 3T's Connection Manager (Export › To File). A password written in a string is imported and kept encrypted, like one typed here.")
        }
    }

    /// Screenshots run in a throwaway profile and never look at another app's files: they show the source as found.
    @MainActor static var screenshotFound: Bool?
}
