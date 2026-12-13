import SwiftUI

// MARK: - Model

/// The rows of Settings › MCP › Client setup: one per client in `MCPClientSetup.integrations`, its state, and what is
/// running for it. When the page appears nothing is run (`MCPClientSetup.look`: files only); a client's tool runs only
/// when one of its buttons is clicked, off the main thread (`onBlockingThread`). A screenshot run shows invented
/// states and runs nothing.
@MainActor @Observable
final class MCPClientsModel {
    enum Mode { case live, demo, off }

    struct Row: Identifiable, Equatable {
        let id: String
        let name: String
        let location: String
        var state: MCPClientState = .unknown
        var busy = false
        /// The last action's failure, in the tool's words.
        var message: String?
        /// The target the state was last read for by a click (kept while the page comes and goes, if it is the same).
        var checkedFor: MCPClientTarget?
    }

    private(set) var rows: [Row]
    let mode: Mode
    @ObservationIgnored private let clients: [any MCPClientIntegration]
    @ObservationIgnored private var environment: MCPClientEnvironment?
    /// Bumped by each refresh and action: an older check's answer is dropped.
    @ObservationIgnored private var generation = 0

    init(mode: Mode, clients: [any MCPClientIntegration] = MCPClientSetup.integrations, environment: MCPClientEnvironment? = nil) {
        self.mode = mode
        self.clients = clients
        self.environment = environment
        rows = clients.map { Row(id: $0.id, name: $0.displayName, location: $0.location) }
        if mode == .demo {
            let states = Self.demoStates(ProcessInfo.processInfo.environment["NIU_MCP_CLIENTS_DEMO"])
            for n in rows.indices { rows[n].state = states[n % states.count] }
        }
    }

    /// The mode for the Settings window: invented states in a screenshot run, nothing at all in a read-only probe run.
    static var appMode: Mode {
        if AppDelegate.shared?.isScreenshot == true { return .demo }
        return ReadOnlyRun.active ? .off : .live
    }

    /// `NIU_MCP_CLIENTS_DEMO=added,stale,…` (screenshots): the rows' states in order; default one added, one not.
    static func demoStates(_ spec: String?) -> [MCPClientState] {
        let names: [String: MCPClientState] = ["added": .added, "notAdded": .notAdded, "stale": .stale, "notInstalled": .notInstalled,
                                               "unchecked": .unchecked,
                                               "failed": .failed(String(format: L("%@ failed: %@"), "Claude Code", String(format: L("exit status %d"), 1)))]
        let states = (spec ?? "").split(separator: ",").compactMap { names[String($0)] }
        return states.isEmpty ? [.added, .notAdded] : states
    }

    private var env: MCPClientEnvironment {
        if let environment { return environment }
        let e = MCPClientEnvironment.live()
        environment = e
        return e
    }

    /// Looks at every client again (the page appeared, the port or the token changed), running nothing: what a
    /// click read for the same target is kept where the files cannot tell.
    func refresh(_ target: MCPClientTarget) {
        guard mode == .live else { return }
        generation += 1
        let g = generation, clients = clients, env = env
        Task { @MainActor [weak self] in
            let states = await onBlockingThread { clients.map { MCPClientSetup.look($0, target, in: env) } }
            guard let self, g == self.generation else { return }
            for n in self.rows.indices where !self.rows[n].busy {
                if states[n] == .unchecked, self.rows[n].checkedFor == target, self.rows[n].state != .unknown { continue }
                self.rows[n].state = states[n]
                self.rows[n].checkedFor = nil
            }
        }
    }

    /// Does what was clicked for one client, then shows its state.
    func perform(_ action: MCPClientAction, _ id: String, _ target: MCPClientTarget, keepMessage: Bool = false) {
        guard mode == .live, let n = rows.firstIndex(where: { $0.id == id }), !rows[n].busy else { return }
        rows[n].busy = true
        if !keepMessage { rows[n].message = nil }
        generation += 1
        let client = clients[n], env = env
        Task { @MainActor [weak self] in
            let result: Result<MCPClientState, MCPClientError> = await onBlockingThread {
                do { return .success(try MCPClientSetup.perform(action, client, target, in: env)) }
                catch let e as MCPClientError { return .failure(e) }
                catch { return .failure(MCPClientError(target.scrub(error.localizedDescription))) }
            }
            guard let self else { return }
            self.rows[n].busy = false
            switch result {
            case .success(let state):
                self.rows[n].state = state
                self.rows[n].checkedFor = target
            case .failure(let e):
                self.rows[n].message = e.message
                // Read the state again (still this click's doing), keeping the message under the row.
                if action != .check { self.perform(.check, id, target, keepMessage: true) }
            }
        }
    }
}

// MARK: - Views

/// Settings › MCP › Client setup: a row per client with its one-click button, "Others…" with the manual
/// configuration, and the footer.
struct MCPClientsSection: View {
    var model: MCPClientsModel
    let target: MCPClientTarget
    let serverOn: Bool
    let turnOn: @MainActor () -> Void
    /// The generic client configuration, token hidden.
    let manualJSON: String
    let copyJSON: @MainActor () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            SettingCard(title: L("Client setup")) {
                if !serverOn {
                    SettingRow(title: L("The server is off"),
                               detail: L("Turn it on first: a client added now could not reach Niu.")) {
                        Button("Turn On") { turnOn() }
                    }
                }
                ForEach(model.rows) { row in
                    MCPClientRow(row: row, serverOn: serverOn, demo: model.mode != .live) { action in
                        model.perform(action, row.id, target)
                    }
                }
                MCPOthersRow(serverOn: serverOn, manualJSON: manualJSON, copyJSON: copyJSON)
            }
            Text("Adds Niu to a coding agent installed on this Mac. Restart the agent after adding it.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4)
        }
        .task(id: target.url + "\u{1F}" + target.token) { model.refresh(target) }
    }
}

private struct MCPClientRow: View {
    let row: MCPClientsModel.Row
    let serverOn: Bool
    let demo: Bool
    let act: @MainActor (MCPClientAction) -> Void

    private var detail: String {
        if case .failed(let m) = row.state, row.message == nil { return m }
        if row.state == .notInstalled { return L("Not found in the usual folders for command-line tools.") }
        return row.location
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            SettingRow(title: row.name, detail: detail) { controls }
            if let m = row.message {
                Text(verbatim: m).font(.callout).foregroundStyle(.red).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true).padding(.bottom, 10)
            }
        }
    }

    @ViewBuilder private var controls: some View {
        HStack(spacing: 8) {
            if row.busy || (row.state == .unknown && !demo) {
                ProgressView().controlSize(.small)
            } else {
                stateControls
            }
        }
    }

    @ViewBuilder private var stateControls: some View {
        switch row.state {
        case .unknown:
            Text(verbatim: "—").foregroundStyle(.secondary)
        case .notInstalled:
            Text("Not installed").foregroundStyle(.secondary)
            Button("Check Again") { act(.check) }
                .help(L("Looks for it again, also where your login shell finds commands."))
        case .unchecked:
            Button("Check Status") { act(.check) }
                .help(String(format: L("Runs %@'s own command to see whether Niu is added."), row.name))
            addButton
        case .notAdded:
            addButton
        case .added:
            Label("Added", systemImage: "checkmark.circle.fill").foregroundStyle(.green).labelStyle(ClientStatusLabelStyle())
            Button(String(format: L("Remove from %@"), row.name)) { act(.remove) }
        case .stale:
            Label("Needs update", systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange).labelStyle(ClientStatusLabelStyle())
                .help(L("It has another address or token than this server's now (the port changed, or a new token was made)."))
            Button("Update") { act(.update) }
                .disabled(!serverOn)
            Button(String(format: L("Remove from %@"), row.name)) { act(.remove) }
        case .failed:
            Button("Check Again") { act(.check) }
        }
    }

    private var addButton: some View {
        Button(String(format: L("Add to %@"), row.name)) { act(.add) }
            .disabled(!serverOn)
            .help(serverOn ? "" : L("Turn the server on first."))
    }
}

/// "Others…": clients without a one-click button get the manual configuration.
private struct MCPOthersRow: View {
    let serverOn: Bool
    let manualJSON: String
    let copyJSON: @MainActor () -> Void
    @State private var shown = false

    var body: some View {
        SettingRow(title: L("Others…"),
                   detail: L("Cursor, VS Code, Claude Desktop, Gemini CLI or any other MCP client: add the address and the token to its own configuration.")) {
            Button("Manual Setup…") { shown = true }
                .disabled(!serverOn)
                .appPopover(isPresented: $shown, arrowEdge: .bottom) { popover }
        }
    }

    private var popover: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add this to the client's MCP configuration. Where that is depends on the client: see its documentation. Restart the client afterwards.")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            Text(verbatim: manualJSON)
                .font(.system(size: 11, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(10)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Spacer()
                Button("Copy JSON") { copyJSON(); shown = false }
            }
        }
        .padding(16)
        .frame(width: 440)
    }
}

private struct ClientStatusLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) { configuration.icon; configuration.title.foregroundStyle(.primary) }
    }
}
