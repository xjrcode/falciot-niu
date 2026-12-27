import SwiftUI
import AppKit

/// New or edited connection, as a sheet: kind, name, group and tag, then the fields of that kind, then SSH.
struct ConnectionEditor: View {
    @State var config: ConnectionConfig
    let isNew: Bool
    let groups: [String]
    var onSave: (ConnectionConfig, Bool) -> Void
    var onCancel: () -> Void
    @State private var testState: TestState = .idle
    /// Host names of the ssh config, offered in the SSH host field.
    @State private var sshAliases: [String] = []
    /// What ssh will use when the SSH host is one of them (`ssh -G`), shown as placeholders.
    @State private var sshEffective: SSHConfigFile.Effective?
    /// Screenshots: scroll to the SSH card when the sheet opens.
    static var screenshotShowsSSH = false
    /// Screenshots: scroll to the CSV Columns card once the file is read.
    static var screenshotShowsColumns = false

    enum TestState: Equatable { case idle, running, ok(String), failed(String) }
    /// Business Central: the APIs the environment has, offered in the API field (read by Test, or when an existing
    /// connection with its secret opens).
    @State private var apiFamilies: [String] = []
    @State private var readingFamilies = false
    /// CSV: the columns of the file (of `csvFile`, in a folder), each with what it is read as.
    @State private var csvPreview: CSVFilePreview?
    @State private var csvFile = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(verbatim: isNew ? L("New Connection") : L("Edit Connection")).font(.headline)
                .padding(.horizontal, 20).padding(.top, 18).padding(.bottom, 12)
            kindPicker.padding(.horizontal, 20).padding(.bottom, 12)
            Divider()
            ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    EditorCard(title: L("Connection")) {
                        FieldRow(L("Name")) {
                            TextField("", text: $config.name, prompt: Text(verbatim: config.kind.title)).textFieldStyle(.roundedBorder)
                        }
                        FieldRow(L("Group")) { groupField }
                        FieldRow(L("Tag")) {
                            Picker("", selection: $config.tag) {
                                ForEach(EnvTag.allCases) { t in Text(verbatim: L(t.title)).tag(t) }
                            }.valuePopUp()
                            .labelsHidden().fixedSize()
                            Circle().fill(Theme.color(config.tag)).frame(width: 10, height: 10)
                            Spacer()
                        }
                    }
                    fields
                    if !config.kind.isFileBased && config.kind != .bigquery && !config.kind.isAPI && config.kind != .pawrly { sshCard.id("ssh") }
                }
                .padding(20)
            }
            .onAppear { if Self.screenshotShowsSSH { DispatchQueue.main.async { proxy.scrollTo("ssh", anchor: .bottom) } } }
            .onChange(of: csvPreview) { if Self.screenshotShowsColumns { DispatchQueue.main.async { proxy.scrollTo("csv-columns", anchor: .bottom) } } }
            }
            .frame(minHeight: 300, idealHeight: 560, maxHeight: 640)
            Divider()
            HStack(spacing: 8) {
                testResult
                Spacer(minLength: 8)
                Button("Test") { test() }.disabled(testState == .running)
                Button("Cancel") { onCancel() }.keyboardShortcut(.cancelAction)
                Button("Save") { onSave(finalized, false) }
                Button("Connect") { onSave(finalized, true) }.primaryAction()
            }
            .padding(.horizontal, 20).padding(.vertical, 14)
        }
        .frame(width: 690)
    }

    @ViewBuilder private var testResult: some View {
        switch testState {
        case .idle: EmptyView()
        case .running:
            ProgressView().controlSize(.small)
            Text("Connecting…").foregroundStyle(.secondary)
        case .ok(let m):
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            Text(verbatim: m).lineLimit(2).font(.callout)
        case .failed(let m):
            Image(systemName: "xmark.octagon.fill").foregroundStyle(.red)
            Text(verbatim: m).lineLimit(5).font(.callout).textSelection(.enabled)
        }
    }

    /// A text field that suggests the groups already in use, and a menu with them.
    private var groupField: some View {
        HStack(spacing: 6) {
            TextField("", text: $config.group, prompt: Text("No group"))
                .textFieldStyle(.roundedBorder)
                .textInputSuggestions {
                    ForEach(groups.filter { config.group.isEmpty || $0.localizedCaseInsensitiveContains(config.group) }, id: \.self) { g in
                        Text(verbatim: g).textInputCompletion(g)
                    }
                }
            Menu {
                Button("No Group") { config.group = "" }
                if !groups.isEmpty { Divider() }
                ForEach(groups, id: \.self) { g in Button(g) { config.group = g } }
            } label: { Image(systemName: "chevron.down") }
            .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize()
            .iconControl(L("Groups in use"))
        }
    }

    private var finalized: ConnectionConfig {
        var c = config
        c.name = c.name.trimmingCharacters(in: .whitespaces)
        c.group = c.group.trimmingCharacters(in: .whitespaces)
        if c.name.isEmpty {
            c.name = c.kind.isFileBased ? (c.filePath as NSString).lastPathComponent : c.kind.title
        }
        if c.kind.isFileBased || c.kind == .bigquery || c.kind.isAPI || c.kind == .pawrly { c.ssh.enabled = false }
        if c.kind == .duckdb && c.name.isEmpty { c.name = c.kind.title }
        if c.kind == .openapi || c.kind == .odata || c.kind == .graphql || c.kind == .pawrly {
            c.database = ""
            if c.kind == .pawrly && !c.opt("pawrly.workspace").isEmpty { c.password = "" }
            if c.kind == .pawrly && c.opt("service.url").isEmpty { c.options["service.url"] = "http://127.0.0.1:8787" }
        }
        return Self.movingConnectionString(c)
    }

    /// MongoDB: a connection string pasted into the Host field (a mongodb:// or mongodb+srv:// address is no host
    /// name) goes to the connection string field when that is empty, and the Host field goes back to its default.
    /// Pure: tested.
    static func movingConnectionString(_ config: ConnectionConfig) -> ConnectionConfig {
        var c = config
        let host = c.host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard c.kind == .mongo, host.hasPrefix("mongodb://") || host.hasPrefix("mongodb+srv://") else { return c }
        if c.opt("mongo.uri").isEmpty { c.options["mongo.uri"] = host }
        c.host = "127.0.0.1"
        return c
    }

    /// The databases on one row, the APIs read as a database (Business Central) on another, each under its heading.
    private var kindPicker: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Databases").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            kindRow(DBKind.databaseKinds)
            Text("SQL over API").font(.caption.weight(.medium)).foregroundStyle(.secondary).padding(.top, 2)
            kindRow(DBKind.apiKinds)
        }
    }

    private func kindRow(_ kinds: [DBKind]) -> some View {
        HStack(spacing: 2) {
            ForEach(kinds) { k in
                let selected = config.kind == k
                Button {
                    let oldDefault = config.kind.defaultPort
                    if config.kind != k && (config.kind.readOnlySource || k.readOnlySource) {
                        config.password = ""
                        config.user = k == .steampipe ? "steampipe" : ""
                        config.database = k == .steampipe ? "steampipe" : ""
                        config.host = "127.0.0.1"
                        config.port = k.defaultPort
                        config.useTLS = false
                        config.tlsSkipVerify = false
                        config.filePath = ""
                        config.options = [:]
                    }
                    config.kind = k
                    if config.port == oldDefault || config.port == 0 { config.port = k.defaultPort }
                    if !k.isFileBased && config.host.isEmpty { config.host = "127.0.0.1" }
                    testState = .idle
                } label: {
                    // Every tile's badge and name at the same place from the top; the Redis tile has room under its
                    // name for "Valkey" (the same protocol: the kind covers both).
                    VStack(spacing: 4) {
                        KindBadge(kind: k, size: 28)
                        VStack(spacing: 0) {
                            Text(verbatim: k.tileTitle).font(.caption2).lineLimit(2).multilineTextAlignment(.center)
                                .minimumScaleFactor(0.75).foregroundStyle(selected ? .primary : .secondary)
                            if let also = k.alsoCovers {
                                Text(verbatim: also).font(.system(size: 8.5)).lineLimit(1).foregroundStyle(selected ? .secondary : .tertiary)
                            }
                        }
                    }
                    .padding(.top, 5)
                    .padding(.horizontal, 3).frame(width: 62, height: 64, alignment: .top)
                    .background(selected ? Color.paletteSelection : .clear, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(selected ? Color.paletteTint.opacity(0.7) : .clear, lineWidth: 1.5))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func option(_ key: String, _ fallback: String = "") -> Binding<String> {
        Binding(get: { config.options[key] ?? fallback }, set: { config.options[key] = $0 })
    }

    private func number(_ value: Binding<Int>) -> Binding<String> {
        Binding(get: { value.wrappedValue == 0 ? "" : String(value.wrappedValue) }, set: { value.wrappedValue = Int($0.filter(\.isNumber)) ?? 0 })
    }

    @ViewBuilder private var fields: some View {
        switch config.kind {
        case .openapi, .odata, .pawrly:
            EditorCard(title: config.kind.title + " · " + L("Read-only connection")) {
                FieldRow("URL") {
                    TextField("", text: option("service.url"), prompt: Text(verbatim: config.kind == .openapi ? "https://example.com/openapi.json" : config.kind == .odata
                        ? "https://services.odata.org/V4/TripPinServiceRW/" : "http://127.0.0.1:8787")).textFieldStyle(.roundedBorder)
                }
                if config.kind == .openapi {
                    FieldRow("API base URL") {
                        TextField("", text: option("openapi.base"), prompt: Text("From the specification")).textFieldStyle(.roundedBorder)
                    }
                    Text("The catalog updates on first connection. Set the API base URL explicitly for a different server.")
                        .font(.caption)
                }
                FieldRow("Bearer token") { SecureField("", text: $config.password).textFieldStyle(.roundedBorder) }
                if config.kind == .pawrly {
                    FieldRow("pawrly.yaml") {
                        TextField("", text: option("pawrly.workspace")).textFieldStyle(.roundedBorder)
                        Button("Choose…") { if let p = pick(directories: false) { config.options["pawrly.workspace"] = p } }
                    }
                    Text("A local pawrly.yaml uses the installed Pawrly CLI instead of the URL. Only open trusted workspaces.")
                        .font(.caption)
                }
            }
        case .graphql:
            let mutations = config.opt(GraphQLAPI.mutationsOption) == "1"
            EditorCard(title: mutations ? "GraphQL" : "GraphQL · " + L("Read-only connection")) {
                FieldRow("URL") {
                    TextField("", text: option("service.url"), prompt: Text(verbatim: "https://example.com/graphql")).textFieldStyle(.roundedBorder)
                }
                FieldRow(L("Token")) { SecureField("", text: $config.password).textFieldStyle(.roundedBorder) }
                FieldRow(L("Token header")) {
                    TextField("", text: option(GraphQLAPI.tokenHeaderOption), prompt: Text(verbatim: "Authorization")).textFieldStyle(.roundedBorder)
                }
                Text("In Authorization a token without a scheme is sent as Bearer. Some APIs take it in a header of their own (X-Access-Token, for example).")
                    .font(.caption)
                Toggle("Allow mutations", isOn: Binding(get: { mutations },
                                                        set: { config.options[GraphQLAPI.mutationsOption] = $0 ? "1" : "0" }))
                Text("The console runs the mutations you type, and the grid saves its edits with each table's update, create and delete mutations, after Review Changes. A connection tagged production stays read-only.")
                    .font(.caption)
            }
            EditorCard(title: L("Advanced")) {
                FieldRow(L("Rows per page")) {
                    TextField("", text: option(GraphQLAPI.pageSizeOption), prompt: Text(verbatim: String(GraphQLAPI.defaultPageSize)))
                        .textFieldStyle(.roundedBorder)
                }
                FieldRow(L("Headers")) {
                    TextField("", text: option(GraphQLAPI.headersOption), prompt: Text("Optional: one per line, Name: value"), axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                }
                Text("Every list of the query root is a table, read a page at a time with only the columns shown.")
                    .font(.caption)
            }
        case .steampipe:
            serverCard(databaseLabel: L("Database"), databasePrompt: "steampipe") {
                Text(verbatim: "steampipe service start --database-listen local  ·  " + L("Read-only connection")).font(.caption)
            }
        case .duckdb:
            EditorCard(title: "DuckDB · " + L("Read-only connection")) {
                FieldRow(L("File")) { fileRow(directories: false) }
                Text("Leave the file empty for an in-memory database.").font(.caption)
                Toggle("Allow DuckDB to read local files and remote URLs", isOn: Binding(
                    get: { config.opt("duckdb.external") == "1" },
                    set: { config.options["duckdb.external"] = $0 ? "1" : "0" }))
            }
        case .sqlite:
            EditorCard(title: L("Database file")) { FieldRow(L("File")) { fileRow(directories: false) } }
        case .csv:
            EditorCard(title: L("CSV file, or a folder of CSV files (each file becomes a table)")) {
                FieldRow(L("Path")) { fileRow(directories: true) }
                FieldRow(L("Delimiter")) {
                    Picker("", selection: option("csv.delimiter", "auto")) {
                        Text("Detect").tag("auto"); Text("Comma ,").tag(","); Text("Semicolon ;").tag(";")
                        Text("Tab").tag("tab"); Text("Pipe |").tag("|")
                    }.valuePopUp()
                    .labelsHidden().fixedSize()
                    Spacer()
                }
                FieldRow("") {
                    Toggle("First row has the column names", isOn: Binding(get: { config.opt("csv.header", "yes") != "no" },
                                                                             set: { config.options["csv.header"] = $0 ? "yes" : "no" }))
                    .toggleStyle(.checkbox)
                    Spacer()
                }
            }
            csvNumbersCard
            csvColumnsCard.id("csv-columns")
        case .bigquery:
            EditorCard(title: L("Google Cloud")) {
                FieldRow(L("Project ID")) { TextField("", text: option("bigquery.project"), prompt: Text(verbatim: "my-project")).textFieldStyle(.roundedBorder) }
                FieldRow(L("Key file")) {
                    TextField("", text: option("bigquery.keyFile"), prompt: Text("Optional: service account JSON key")).textFieldStyle(.roundedBorder)
                    Button("Choose…") { if let p = pick(directories: false) { config.options["bigquery.keyFile"] = p } }
                }
                FieldRow(L("Default dataset")) {
                    TextField("", text: option(BigQueryDriver.defaultDatasetOption), prompt: Text("Optional: opened on connect; unqualified table names in queries")).textFieldStyle(.roundedBorder)
                }
                FieldRow(L("Location")) { TextField("", text: option("bigquery.location"), prompt: Text("Optional fallback, e.g. EU or US")).textFieldStyle(.roundedBorder) }
                Text("Queries run where the datasets they name are (each dataset's own location); Location is used only when a dataset's location cannot be read.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.vertical, 4)
                Text("Without a key file, the gcloud command-line sign-in on this Mac is used.")
                    .font(.caption).foregroundStyle(.secondary).padding(.vertical, 6)
            }
        case .mongo:
            EditorCard(title: L("Connection string")) {
                FieldRow(L("URI")) {
                    TextField("", text: option("mongo.uri"), prompt: Text(verbatim: "mongodb://user:pass@host:27017/db · mongodb+srv://…"))
                        .textFieldStyle(.roundedBorder)
                }
                Text("Leave it empty to use the server fields below.").font(.caption).foregroundStyle(.secondary).padding(.vertical, 6)
            }
            serverCard(databaseLabel: L("Database"), databasePrompt: "test") {
                FieldRow(L("Auth database")) { TextField("", text: option("mongo.authSource"), prompt: Text(verbatim: "admin")).textFieldStyle(.roundedBorder) }
            }
            EditorCard(title: L("TLS certificate")) {
                FieldRow(L("CA certificate")) {
                    TextField("", text: option("mongo.tlsCAFile"), prompt: Text("Optional: the server's CA file (PEM)")).textFieldStyle(.roundedBorder)
                    Button("Choose…") { if let p = pick(directories: false) { config.options["mongo.tlsCAFile"] = p } }
                }
                FieldRow("") {
                    Toggle("Don't check the certificate (insecure)", isOn: $config.tlsSkipVerify)
                        .toggleStyle(.checkbox)
                        .help("Accept any certificate, also a self-signed one. Anyone between this Mac and the server could then read and change the traffic.")
                    Spacer()
                }
                Text("For TLS, from the server fields or the connection string (unless it sets tlsCAFile or tlsInsecure). Without a CA file the certificate must come from an authority this Mac trusts; its name is always checked against the server's.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.vertical, 6)
            }
        case .businesscentral:
            EditorCard(title: L("Business Central")) {
                FieldRow(L("Tenant")) {
                    TextField("", text: option(BusinessCentralDriver.tenantOption), prompt: Text("Directory id or domain, e.g. contoso.onmicrosoft.com"))
                        .textFieldStyle(.roundedBorder)
                }
                FieldRow(L("Environment")) {
                    TextField("", text: option(BusinessCentralDriver.environmentOption), prompt: Text(verbatim: "production")).textFieldStyle(.roundedBorder)
                }
                FieldRow(L("Company")) {
                    TextField("", text: option(BusinessCentralDriver.companyOption), prompt: Text("Optional: the company shown first (its name)"))
                        .textFieldStyle(.roundedBorder)
                }
                FieldRow(L("API")) {
                    TextField("", text: $config.database, prompt: Text("Optional: the API opened first, e.g. api/v2.0"))
                        .textFieldStyle(.roundedBorder)
                    Menu {
                        if apiFamilies.isEmpty {
                            Button(readingFamilies ? L("Reading the APIs…") : L("Read the APIs from Business Central")) { readFamilies() }
                                .disabled(readingFamilies)
                        } else {
                            Button("The standard API (first)") { config.database = "" }
                            Divider()
                            ForEach(apiFamilies, id: \.self) { f in Button(f) { config.database = f } }
                        }
                    } label: {
                        if readingFamilies { ProgressView().controlSize(.small) } else { Image(systemName: "chevron.down") }
                    }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help(L("The APIs of this environment (read with the connection's sign-in)"))
                }
                .onAppear { if !isNew && !config.password.isEmpty && apiFamilies.isEmpty { readFamilies() } }
            }
            EditorCard(title: L("App registration (Microsoft Entra)")) {
                FieldRow(L("Client ID")) {
                    TextField("", text: $config.user, prompt: Text(verbatim: "00000000-0000-0000-0000-000000000000")).textFieldStyle(.roundedBorder)
                }
                FieldRow(L("Client secret")) {
                    SecureField("", text: $config.password, prompt: Text("Asked when connecting if empty")).textFieldStyle(.roundedBorder)
                }
                Text("Signs in with the OAuth 2.0 client credentials of an app registration that has the API.ReadWrite.All or Automation permission of Business Central and is allowed in the environment (Microsoft Entra applications page). Changes are saved with the row's etag, so a row someone changed meanwhile is not overwritten.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.vertical, 6)
            }
            EditorCard(title: L("Advanced")) {
                FieldRow(L("Root URL")) {
                    TextField("", text: option(BusinessCentralDriver.rootOption), prompt: Text("Optional: another server than the online service"))
                        .textFieldStyle(.roundedBorder)
                }
                FieldRow(L("Token URL")) {
                    TextField("", text: option(BusinessCentralDriver.tokenURLOption), prompt: Text(verbatim: "https://login.microsoftonline.com/<tenant>/oauth2/v2.0/token"))
                        .textFieldStyle(.roundedBorder)
                }
                FieldRow(L("Scope")) {
                    TextField("", text: option(BusinessCentralDriver.scopeOption), prompt: Text(verbatim: "https://api.businesscentral.dynamics.com/.default"))
                        .textFieldStyle(.roundedBorder)
                }
                FieldRow(L("Rows per page")) {
                    TextField("", text: option(BusinessCentralDriver.pageSizeOption), prompt: Text(verbatim: String(BusinessCentralDriver.defaultPageSize)))
                        .textFieldStyle(.roundedBorder).frame(width: 90)
                    Spacer()
                }
                FieldRow("") {
                    Toggle("Read from the read-only replica", isOn: Binding(get: { config.options[BusinessCentralDriver.readReplicaOption] == "1" },
                                                                         set: { config.options[BusinessCentralDriver.readReplicaOption] = $0 ? "1" : nil }))
                        .toggleStyle(.checkbox)
                    Spacer()
                }
                FieldRow(L("Headers")) {
                    TextField("", text: option(BusinessCentralDriver.headersOption), prompt: Text("Optional: one per line, Name: value"), axis: .vertical)
                        .lineLimit(2...5).textFieldStyle(.roundedBorder).font(.body.monospaced())
                }
                FieldRow(L("Parameters")) {
                    TextField("", text: option(BusinessCentralDriver.paramsOption), prompt: Text(verbatim: "$schemaversion=2.1"), axis: .vertical)
                        .lineLimit(2...5).textFieldStyle(.roundedBorder).font(.body.monospaced())
                }
                Text("Reads go to the environment's read-only replica with Data-Access-Intent: ReadOnly when the replica is on; changes always go to the main database. The headers and the parameters (one name=value per line) are added to every request; the ones Niu sets itself are left out.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.vertical, 6)
                Text("Each API family is a database (the standard API, each extension's API, the web services), each company a schema and each entity set a table. Rows are read page by page as the server pages them.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.vertical, 6)
            }
        case .redis:
            serverCard(databaseLabel: L("Database index"), databasePrompt: "0") {
                FieldRow(L("Queue prefixes")) {
                    TextField("", text: option("redis.queuePrefixes"), prompt: Text(verbatim: "bull")).textFieldStyle(.roundedBorder)
                }
                Text("Bull and BullMQ queues under these prefixes (comma separated) show in the sidebar with their jobs.")
                    .font(.caption).foregroundStyle(.secondary).padding(.vertical, 6)
            }
        default:
            serverCard(databaseLabel: L("Database"),
                       databasePrompt: config.kind == .postgres ? "postgres" : (config.kind == .sqlserver ? "master" : L("optional"))) { EmptyView() }
        }
    }

    private var csvNumbersCard: some View {
        EditorCard(title: L("Numbers")) {
            FieldRow(L("Decimals")) {
                Picker("", selection: option(CSVReadOptions.decimalOption, "auto")) {
                    Text("Detect").tag("auto"); Text("Comma ,").tag(","); Text("Point .").tag(".")
                }.valuePopUp()
                .labelsHidden().fixedSize()
                Text("Thousands").foregroundStyle(.secondary).padding(.leading, 12)
                Picker("", selection: option(CSVReadOptions.thousandsOption, "auto")) {
                    Text("Detect").tag("auto"); Text("No separator").tag("none"); Text("Point .").tag("."); Text("Comma ,").tag(",")
                    Text("Space").tag("space"); Text("Apostrophe '").tag("'")
                }.valuePopUp()
                .labelsHidden().fixedSize()
                Spacer()
            }
            Text("The table holds plain numbers (1234.50), so they sort and add up; the file keeps its own way of writing them.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .task(id: "\(config.filePath)|\(csvFile)|" + ["csv.delimiter", "csv.header", CSVReadOptions.decimalOption, CSVReadOptions.thousandsOption,
                                                      CSVReadOptions.columnsOption].map { config.opt($0) }.joined(separator: "|")) {
            // A path still being typed is not read at every key.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let c = config, file = csvFile
            let read = await onBlockingThread { CSVFilePreview.read(c, file: file) }
            if !Task.isCancelled { csvPreview = read }
        }
    }

    /// Each column of the file with its first value and what it is read as.
    @ViewBuilder private var csvColumnsCard: some View {
        if let p = csvPreview, !p.columns.isEmpty {
            EditorCard(title: L("Columns")) {
                if p.files.count > 1 {
                    FieldRow(L("File")) {
                        Picker("", selection: Binding(get: { p.file }, set: { csvFile = $0 })) {
                            ForEach(p.files, id: \.self) { Text(verbatim: $0).tag($0) }
                        }.valuePopUp()
                        .labelsHidden().fixedSize()
                        Spacer()
                    }
                }
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(p.columns) { c in
                        HStack(spacing: 8) {
                            Text(verbatim: c.name).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
                                .frame(width: 110, alignment: .trailing).help(c.name)
                            Picker("", selection: csvKind(p.file, c.name)) {
                                Text(verbatim: c.detectsNumber.map { $0 ? L("Detect (number)") : L("Detect (text)") } ?? L("Detect")).tag(CSVColumnKind.detect)
                                Divider()
                                Text("Text").tag(CSVColumnKind.text)
                                Text("Number").tag(CSVColumnKind.number)
                                Text("Date, day/month/year").tag(CSVColumnKind.dayFirst)
                                Text("Date, month/day/year").tag(CSVColumnKind.monthFirst)
                            }.valuePopUp()
                            .labelsHidden().frame(width: 190, alignment: .leading)
                            .accessibilityLabel(Text(verbatim: c.name))
                            Text(verbatim: c.value == c.sample ? c.sample : "\(c.sample)  →  \(c.value)")
                                .font(.callout.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1).truncationMode(.tail)
                            Spacer(minLength: 0)
                        }
                    }
                }
                Text("Beside each column, its first value and how the table holds it. A value that does not read as chosen stays as it is.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func csvKind(_ file: String, _ column: String) -> Binding<CSVColumnKind> {
        Binding(get: { CSVReadOptions.kinds(config.opt(CSVReadOptions.columnsOption))[file]?[column] ?? .detect }, set: { kind in
            var all = CSVReadOptions.kinds(config.opt(CSVReadOptions.columnsOption))
            all[file, default: [:]][column] = kind
            config.options[CSVReadOptions.columnsOption] = CSVReadOptions.json(all)
        })
    }

    private func serverCard<Extra: View>(databaseLabel: String, databasePrompt: String, @ViewBuilder extra: () -> Extra) -> some View {
        let extra = extra()
        return EditorCard(title: L("Server")) {
            FieldRow(L("Host")) {
                TextField("", text: $config.host, prompt: Text(verbatim: "127.0.0.1")).textFieldStyle(.roundedBorder)
                Text("Port").foregroundStyle(.secondary)
                TextField("", text: number($config.port), prompt: Text(verbatim: String(config.kind.defaultPort))).textFieldStyle(.roundedBorder).frame(width: 70)
            }
            FieldRow(L("User")) {
                TextField("", text: $config.user, prompt: Text(verbatim: config.kind == .redis ? L("optional") : "user")).textFieldStyle(.roundedBorder)
            }
            FieldRow(L("Password")) {
                SecureField("", text: $config.password, prompt: Text("Asked when connecting if empty")).textFieldStyle(.roundedBorder)
            }
            FieldRow(databaseLabel) { TextField("", text: $config.database, prompt: Text(verbatim: databasePrompt)).textFieldStyle(.roundedBorder) }
            extra
            FieldRow("") { Toggle("Use TLS", isOn: $config.useTLS).toggleStyle(.checkbox); Spacer() }
            // MongoDB has its own TLS card (a CA file too); the other engines check against this Mac's trusted roots.
            if config.useTLS && config.kind != .mongo {
                FieldRow("") {
                    Toggle("Don't check the certificate (insecure)", isOn: $config.tlsSkipVerify)
                        .toggleStyle(.checkbox)
                        .help("Accept any certificate, also a self-signed one. Anyone between this Mac and the server could then read and change the traffic.")
                    Spacer()
                }
            }
        }
    }

    private var sshCard: some View {
        EditorCard(title: L("SSH tunnel")) {
            FieldRow("") {
                Toggle("Connect through an SSH server", isOn: $config.ssh.enabled).toggleStyle(.checkbox)
                Spacer()
            }
            if config.ssh.enabled {
                FieldRow(L("SSH host")) {
                    sshHostField
                    Text("Port").foregroundStyle(.secondary)
                    TextField("", text: number($config.ssh.port), prompt: Text(verbatim: sshEffective.map { String($0.port) } ?? "22"))
                        .textFieldStyle(.roundedBorder).frame(width: 70)
                }
                if let e = sshEffective {
                    FieldRow("") {
                        Label(Self.summary(e), systemImage: "doc.text").font(.caption).foregroundStyle(.secondary).lineLimit(2)
                        Spacer()
                    }
                }
                FieldRow(L("SSH user")) {
                    TextField("", text: $config.ssh.user, prompt: Text(verbatim: sshEffective.map { String(format: L("%@ (from ssh config)"), $0.user) } ?? "deploy"))
                        .textFieldStyle(.roundedBorder)
                }
                FieldRow(L("Authentication")) {
                    SegmentedPicker(selection: $config.ssh.useKey, options: [(true, L("Key or agent")), (false, L("Password"))])
                    Spacer()
                }
                if config.ssh.useKey {
                    FieldRow(L("Private key")) {
                        TextField("", text: $config.ssh.keyPath, prompt: Text(verbatim: keyPrompt)).textFieldStyle(.roundedBorder)
                        Button("Choose…") {
                            let p = NSOpenPanel()
                            p.canChooseFiles = true; p.canChooseDirectories = false
                            p.showsHiddenFiles = true
                            p.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".ssh")
                            if p.runModal() == .OK, let u = p.url { config.ssh.keyPath = u.path }
                        }
                    }
                } else {
                    FieldRow(L("SSH password")) {
                        SecureField("", text: $config.ssh.password, prompt: Text("Asked when connecting if empty")).textFieldStyle(.roundedBorder)
                    }
                }
                Text("Fields left empty are decided by ssh and its configuration (~/.ssh/config). The database host and port above are reached from the SSH server.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.vertical, 6)
                if config.kind == .mongo {
                    Text("MongoDB: every server (the host, those of the connection string, the replica set's primary) is reached by its name from the SSH server. The servers of a mongodb+srv:// address are looked up on this Mac.")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).padding(.bottom, 6)
                }
            }
        }
        .task(id: config.ssh.enabled) {
            guard config.ssh.enabled, sshAliases.isEmpty else { return }
            sshAliases = await offMain { SSHConfigFile.hostAliases() }
        }
        .task(id: "\(config.ssh.enabled)|\(config.ssh.host)|\(config.ssh.user)|\(config.ssh.port)|\(sshAliases.count)") {
            let host = config.ssh.host.trimmingCharacters(in: .whitespaces), user = config.ssh.user, port = config.ssh.port
            // Only for a Host of the config: ssh -G is not run on text that is still being typed.
            guard config.ssh.enabled, sshAliases.contains(host), SSHConfigFile.isAlias(user) || user.isEmpty else { sshEffective = nil; return }
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled else { return }
            let e = await onBlockingThread { try? SSHConfigFile.effective(host: host, user: user, port: port) }
            if !Task.isCancelled { sshEffective = e }
        }
    }

    /// The SSH host: free text, with the Host names of the ssh config as suggestions and in a menu.
    private var sshHostField: some View {
        HStack(spacing: 6) {
            TextField("", text: $config.ssh.host, prompt: Text(verbatim: sshAliases.first ?? "bastion.example.com"))
                .textFieldStyle(.roundedBorder)
                .textInputSuggestions {
                    ForEach(Array(sshAliases.filter { config.ssh.host.isEmpty || $0.localizedCaseInsensitiveContains(config.ssh.host) }.prefix(50)), id: \.self) { a in
                        Text(verbatim: a).textInputCompletion(a)
                    }
                }
            if !sshAliases.isEmpty {
                Menu {
                    ForEach(sshAliases, id: \.self) { a in Button(a) { config.ssh.host = a } }
                } label: { Image(systemName: "chevron.down") }
                .menuStyle(.button).buttonStyle(.borderless).menuIndicator(.hidden).fixedSize()
                .iconControl(L("Hosts of the ssh config"))
            }
        }
    }

    /// "From ssh config: tunnel@10.0.4.12:2222 · through bastion".
    static func summary(_ e: SSHConfigFile.Effective) -> String {
        var s = "\(e.user)@\(e.hostname)" + (e.port == 22 ? "" : ":\(e.port)")
        if let j = e.proxyJump { s += " · " + String(format: L("through %@"), j) } else if e.proxyCommand != nil { s += " · ProxyCommand" }
        return String(format: L("From ssh config: %@"), s)
    }

    private var keyPrompt: String {
        if let e = sshEffective, !e.identitiesAreDefaults, let f = e.identityFiles.first {
            return String(format: L("%@ (from ssh config)"), f)
        }
        return L("Optional: the keys of the ssh config and the agent")
    }

    private func fileRow(directories: Bool) -> some View {
        HStack {
            TextField("", text: $config.filePath, prompt: Text(verbatim: "/path/to/file")).textFieldStyle(.roundedBorder)
            Button("Choose…") { if let p = pick(directories: directories) { config.filePath = p } }
        }
    }

    private func pick(directories: Bool) -> String? {
        let p = NSOpenPanel()
        p.canChooseDirectories = directories
        p.canChooseFiles = true
        p.allowsMultipleSelection = false
        guard p.runModal() == .OK else { return nil }
        return p.url?.path
    }

    /// Signs in with the fields as they are and lists the environment's APIs for the API field. A failure leaves the
    /// list empty (Test says why).
    private func readFamilies() {
        guard config.kind == .businesscentral, !readingFamilies else { return }
        readingFamilies = true
        let c = finalized
        Task {
            let s = DBSession(config: c)
            defer { s.close(); readingFamilies = false }
            guard (try? await s.connect()) != nil, case .api(let d) = s.backend,
                  let f = try? await s.perform({ try d.families() }) else { return }
            apiFamilies = f.map(\.path)
        }
    }

    private func test() {
        testState = .running
        let c = finalized
        Task {
            let s = DBSession(config: c)
            do {
                if c.kind == .openapi {
                    let snapshot = try await OpenAPICatalog.shared.load(c, refresh: true)
                    if let warning = snapshot.warning { throw DBError(warning) }
                }
                try await s.connect()
                var info = L("Connected")
                switch s.backend {
                case .sql(let d):
                    let dbs = (try? await s.perform { try d.databases() }) ?? []
                    if !dbs.isEmpty { info += " · " + String(format: L("%d databases"), dbs.count) }
                case .mongo(let d):
                    if let b = try? await s.perform({ try d.serverInfo() }), case .string(let v)? = b["version"] { info += " · MongoDB \(v)" }
                case .redis(let d):
                    // Required: a server that accepts the connection and answers nothing is not "Connected".
                    let r = try await s.perform { try d.command(["PING"]) }
                    info += " · \(r.string ?? "PONG")"
                case .api(let d):
                    let companies = (try? await s.perform { try d.companies() }) ?? []
                    if c.kind == .businesscentral { info += " · " + String(format: L("%d companies"), companies.count) }
                    if c.kind == .graphql, let t = try? await s.perform({ try d.tables(GraphQLAPI.database) }) {
                        info += " · " + String(format: L("%d lists"), t.count)
                    }
                    if let f = try? await s.perform({ try d.families() }) { apiFamilies = f.map(\.path) }
                }
                s.close()
                testState = .ok(info)
            } catch {
                s.close()
                testState = .failed(error.localizedDescription)
            }
        }
    }
}

/// A titled card of labelled rows, in the style of the Settings cards.
struct EditorCard<Content: View>: View {
    let title: String
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: title).font(.subheadline.weight(.medium)).foregroundStyle(.secondary).padding(.leading, 4)
            VStack(alignment: .leading, spacing: 8) { content() }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.separator.opacity(0.6)))
        }
    }
}

/// A label on the left (fixed width, right-aligned) and the controls.
struct FieldRow<Content: View>: View {
    let label: String
    @ViewBuilder var content: () -> Content

    init(_ label: String, @ViewBuilder content: @escaping () -> Content) {
        self.label = label
        self.content = content
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(verbatim: label).foregroundStyle(.secondary).frame(width: 110, alignment: .trailing)
            content()
        }
    }
}

// MARK: - Password at connect time

/// A connection with no saved password (imported ones arrive like that): ask for it now, and save it if wanted. Also
/// asked after ssh refused the login for want of the SSH password or of a key's passphrase (`afterRefusal`).
struct PasswordPrompt: View {
    let config: ConnectionConfig
    let askDatabase: Bool
    let askSSH: Bool
    /// `user@host` ssh logs in as, when known (from `ssh -G`).
    var sshAccount: String = ""
    /// The passphrase-protected key to ask the passphrase of.
    var passphraseKey: String? = nil
    var afterRefusal = false
    /// Why a saved password was not used (`ConnectionStore.withheldReason`), said instead of "no saved password".
    var note: String? = nil
    /// Database password, SSH password, key passphrase (nil when not asked), save.
    var onConnect: (String?, String?, String?, Bool) -> Void
    var onCancel: () -> Void
    @State private var password = ""
    @State private var sshPassword = ""
    @State private var passphrase = ""
    @State private var save = true

    private var sshLabel: String {
        if !sshAccount.isEmpty { return String(format: L("SSH password for %@"), sshAccount) }
        if config.ssh.user.isEmpty { return String(format: L("SSH password for %@"), config.ssh.host) }
        return String(format: L("SSH password for %@@%@"), config.ssh.user, config.ssh.host)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                KindBadge(kind: config.kind, size: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: String(format: L("Connect to “%@”"), config.name)).font(.headline)
                    Text(verbatim: config.subtitle).font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(verbatim: afterRefusal ? L("The SSH server refused the login. Fill in the fields below to connect again.")
                                        : note ?? L("This connection has no saved password. Type it to connect."))
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if askDatabase {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: String(format: L("Password for %@"), config.user)).font(.callout)
                    SecureField("", text: $password).textFieldStyle(.roundedBorder).onSubmit(connect)
                }
            }
            if askSSH {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: sshLabel).font(.callout)
                    SecureField("", text: $sshPassword).textFieldStyle(.roundedBorder).onSubmit(connect)
                }
            }
            if let key = passphraseKey {
                let shown = (key as NSString).abbreviatingWithTildeInPath
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: String(format: L("Passphrase for the key %@"), shown)).font(.callout)
                    SecureField("", text: $passphrase).textFieldStyle(.roundedBorder).onSubmit(connect)
                    Text("Kept until Niu quits, never saved. To stop being asked, add the key to the agent:")
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    Text(verbatim: "ssh-add --apple-use-keychain \(shown)")
                        .font(.caption.monospaced()).foregroundStyle(.secondary).textSelection(.enabled)
                        .lineLimit(1).truncationMode(.middle)
                }
            }
            if askDatabase || askSSH {
                Toggle("Save the password", isOn: $save).toggleStyle(.checkbox)
                Text("Saved passwords are encrypted with this Mac's key (Settings › General).")
                    .font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel") { onCancel() }.keyboardShortcut(.cancelAction)
                Button("Connect", action: connect).primaryAction()
            }
        }
        .padding(20)
        .frame(width: 440)
    }

    private func connect() {
        onConnect(askDatabase ? password : nil, askSSH ? sshPassword : nil, passphraseKey != nil ? passphrase : nil, save)
    }
}
