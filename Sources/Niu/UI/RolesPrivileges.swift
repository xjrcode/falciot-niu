import SwiftUI

// Sections of the Roles / Users tab for default privileges, privileges on single objects (PostgreSQL), and roles,
// limits, password rules and table privileges (MySQL, MariaDB). Like the rest of the tab, they only stage statements.

/// A text field that hands its text over on Return; a refused value puts the model's back.
struct CommitField: View {
    let value: String
    var prompt = ""
    var width: CGFloat = 90
    var disabled = false
    let commit: (String) -> Bool
    @State private var text = ""

    var body: some View {
        TextField("", text: $text, prompt: Text(verbatim: prompt))
            .frame(width: width).multilineTextAlignment(.trailing)
            .onSubmit { if !commit(text) { text = value } }
            .onAppear { text = value }
            .onChange(of: value) { _, v in text = v }
            .disabled(disabled)
    }
}

/// A compact, scrollable list with a selection (rows are buttons: it sits inside a grouped Form).
private struct PickList<Item: Identifiable, Row: View>: View where Item.ID == String {
    let items: [Item]
    @Binding var selection: String?
    @ViewBuilder let row: (Item) -> Row

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(items) { it in
                    Button { selection = it.id } label: {
                        row(it).padding(.horizontal, 8).padding(.vertical, 4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                            .background(selection == it.id ? Color.paletteSelection : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(4)
        }
        .frame(height: 210)
        .background(Color.primary.opacity(0.03), in: RoundedRectangle(cornerRadius: 6))
    }
}

/// Checkboxes that wrap instead of widening the form.
private let checkboxColumns = [GridItem(.adaptive(minimum: 130), alignment: .leading)]

private func summary(_ held: Set<String>, order: [String]) -> String {
    let known = order.filter(held.contains), extra = held.subtracting(order).sorted()
    return (known + extra).joined(separator: ", ")
}

// MARK: - PostgreSQL default privileges

struct PGDefaultPrivilegesSection: View {
    let model: RolesTabModel
    let role: PGRole
    let disabled: Bool
    @State private var grantor = ""
    @State private var schema = ""
    @State private var type = PGDefaultObjectType.tables

    static func typeTitle(_ t: PGDefaultObjectType) -> String {
        switch t {
        case .tables: return L("Tables")
        case .sequences: return L("Sequences")
        case .functions: return L("Functions")
        case .types: return L("Types")
        case .schemas: return L("Schemas")
        case .largeObjects: return L("Large objects")
        }
    }

    private func title(_ r: PGDefaultRule) -> String {
        r.schema.map { String(format: L("%@ created by %@ in schema %@"), Self.typeTitle(r.type), r.grantor, $0) }
            ?? String(format: L("%@ created by %@ in every schema"), Self.typeTitle(r.type), r.grantor)
    }

    var body: some View {
        let version = model.pg.serverVersion
        let rules = model.defaultRules
        Section {
            if model.defaults == nil, let e = model.extraError {
                Text(verbatim: e).font(.callout).foregroundStyle(.red).textSelection(.enabled)
            } else if model.defaults != nil && rules.isEmpty {
                Text("No default privilege gives this role anything.").foregroundStyle(.secondary)
            }
            ForEach(rules) { rule in
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: title(rule)).font(.callout)
                    LazyVGrid(columns: checkboxColumns, alignment: .leading, spacing: 4) {
                        ForEach(rule.type.privileges(version: version), id: \.self) { p in
                            pendingToggle(p, on: model.defaultPrivilege(rule, p), server: rule.privileges.contains(p), disabled: disabled) {
                                model.setDefaultPrivilege(rule, p, $0)
                            }
                            .toggleStyle(.checkbox)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
            HStack(spacing: 6) {
                Picker("Objects", selection: $type) {
                    ForEach(PGDefaultObjectType.allCases.filter { $0.available(version: version) }, id: \.self) {
                        Text(verbatim: Self.typeTitle($0)).tag($0)
                    }
                }.valuePopUp()
                .labelsHidden().frame(maxWidth: 150)
                Text("created by").foregroundStyle(.secondary).fixedSize()
                Picker("Created by", selection: $grantor) {
                    ForEach(model.pg.roles.filter { !$0.isPredefined }.map(\.name), id: \.self) { Text(verbatim: $0).tag($0) }
                }.valuePopUp()
                .labelsHidden().frame(maxWidth: 200)
                Text("in").foregroundStyle(.secondary).fixedSize()
                Picker("In", selection: $schema) {
                    Text("every schema").tag("")
                    ForEach(model.privileges?.schemas.map(\.name) ?? [], id: \.self) { Text(verbatim: $0).tag($0) }
                }.valuePopUp()
                .labelsHidden().frame(maxWidth: 180)
                .disabled(!type.perSchema)
                Spacer(minLength: 4)
                Button("Add Rule") { model.addDefaultRule(grantor: grantor, schema: schema.isEmpty ? nil : schema, type: type) }
                    .disabled(grantor.isEmpty || disabled)
            }
        } header: {
            Text(verbatim: String(format: L("Default privileges in %@ (objects created from now on)"), model.detailDatabase))
        } footer: {
            Text("ALTER DEFAULT PRIVILEGES, in this database: what objects the chosen role creates from now on give this role. Existing objects don't change. A rule for one schema adds to the rule for every schema; it can't take away what that one gives. Only members of the creating role (or superusers) may change its rules.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .onAppear { if grantor.isEmpty { grantor = model.pg.me } }
    }
}

// MARK: - PostgreSQL privileges on single objects

struct PGObjectPrivilegesSection: View {
    @Bindable var model: RolesTabModel
    let role: PGRole
    let disabled: Bool

    static func icon(_ k: PGObjectRef.Kind) -> String {
        switch k {
        case .table, .foreignTable: return "tablecells"
        case .view: return SidebarObjectKind.viewSymbol
        case .materializedView: return SidebarObjectKind.materializedViewSymbol
        case .sequence: return "number"
        case .function, .aggregate: return "function"
        case .procedure: return "gearshape"
        }
    }

    var body: some View {
        let version = model.pg.serverVersion
        Section {
            HStack {
                TextField("", text: $model.objectFilter, prompt: Text("Filter")).textFieldStyle(.roundedBorder)
                    .labelsHidden().multilineTextAlignment(.leading)
                Toggle("Only with privileges", isOn: $model.objectsGrantedOnly).toggleStyle(.checkbox).fixedSize()
            }
            if model.objects?.truncated == true {
                Text(verbatim: String(format: L("Only the first %d objects are listed."), PGRoles.objectCap)).font(.caption).foregroundStyle(.orange)
            }
            let list = model.visibleObjects
            if list.isEmpty {
                Text(verbatim: model.objects == nil ? (model.extraError ?? L("Loading…")) : L("No objects match.")).foregroundStyle(.secondary)
            } else {
                PickList(items: list, selection: $model.selectedObject) { o in
                    HStack(spacing: 6) {
                        Image(systemName: Self.icon(o.ref.kind)).foregroundStyle(.secondary).frame(width: 16)
                        Text(verbatim: o.ref.display).lineLimit(1).truncationMode(.middle)
                        Spacer(minLength: 8)
                        Text(verbatim: o.owner == role.name ? L("owner") : summary(o.direct, order: o.ref.privileges(version: version)))
                            .font(.caption).foregroundStyle(o.owner == role.name ? Color.paletteText : .secondary).lineLimit(1)
                        if o.columnGrants { Image(systemName: "rectangle.split.3x1").font(.caption).foregroundStyle(.secondary).help("Has column privileges") }
                        if model.isObjectWaiting(o) { Circle().fill(Color.orange).frame(width: 7, height: 7) }
                    }
                }
                .onChange(of: model.selectedObject) { _, _ in model.loadColumns() }
            }
            if let o = model.selectedObjectGrant { editor(o, version: version) }
        } header: {
            Text(verbatim: String(format: L("Privileges on single objects in %@"), model.detailDatabase))
        } footer: {
            Text("Tables, views, sequences and routines of this database, with what is granted to this role itself. An owner holds every privilege of what it owns. GRANT … ON ROUTINE covers functions, procedures and aggregates.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func editor(_ o: PGObjectGrant, version: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(verbatim: o.ref.display).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Spacer()
                Text(verbatim: String(format: L("Owner: %@"), o.owner)).font(.caption).foregroundStyle(.secondary)
            }
            LazyVGrid(columns: checkboxColumns, alignment: .leading, spacing: 4) {
                ForEach(o.ref.privileges(version: version), id: \.self) { p in
                    pendingToggle(p, on: model.objectPrivilege(o, p), server: o.direct.contains(p), disabled: disabled) {
                        model.setObjectPrivilege(o, p, $0)
                    }
                    .toggleStyle(.checkbox)
                }
            }
            if o.owner == role.name {
                Text("This role owns it: it holds every privilege whatever is ticked.").font(.caption).foregroundStyle(.secondary)
            }
            if o.ref.isRelation, let cols = model.columns, !cols.isEmpty {
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 4) {
                    GridRow {
                        Text("Column").font(.caption).foregroundStyle(.secondary)
                        ForEach(PGPrivilege.column, id: \.self) { Text(verbatim: $0).font(.caption2).foregroundStyle(.secondary) }
                    }
                    ForEach(cols) { c in
                        GridRow {
                            Text(verbatim: c.name).lineLimit(1)
                            ForEach(PGPrivilege.column, id: \.self) { p in
                                pendingToggle("", on: model.columnPrivilege(c, p), server: c.direct.contains(p), disabled: disabled) {
                                    model.setColumnPrivilege(c, p, $0)
                                }
                                .toggleStyle(.checkbox).labelsHidden()
                            }
                        }
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - MySQL / MariaDB roles of an account

struct MySQLRolesSection: View {
    let model: RolesTabModel
    let account: MySQLAccount
    let disabled: Bool

    var body: some View {
        let granted = model.grantedRoles(account)
        let defaults = model.defaultRoles(account)
        let maria = model.my.flavor == .mariadb
        Section {
            if granted.isEmpty { Text("No roles granted").foregroundStyle(.secondary) }
            ForEach(granted, id: \.self) { r in
                let on = model.hasRole(account, r)
                HStack {
                    Text(verbatim: r.display).foregroundStyle(on != model.serverHasRole(account, r) ? Color.orange : .primary)
                        .strikethrough(!on)
                    Spacer()
                    if on {
                        Toggle(isOn: Binding(get: { defaults.contains(r) }, set: { d in
                            model.setDefaultRoles(account, maria ? (d ? [r] : []) : (d ? defaults + [r] : defaults.filter { $0 != r }))
                        })) {
                            Text("Default").foregroundStyle(model.isDefaultRolesWaiting(account) ? Color.orange : .primary)
                        }
                        .toggleStyle(.checkbox).disabled(disabled)
                        Button("Revoke") { model.setRole(account, r, false) }.disabled(disabled)
                    } else {
                        Button("Keep") { model.setRole(account, r, true) }
                    }
                }
            }
            Menu("Grant Role") {
                ForEach(model.my.roles.map(\.ref).filter { r in r != account.ref && !granted.contains(r) }, id: \.self) { r in
                    Button(r.display) { model.setRole(account, r, true) }
                }
            }
            .fixedSize()
            .disabled(disabled || model.my.roles.isEmpty)
        } header: {
            Text("Roles")
        } footer: {
            Text(verbatim: maria
                 ? L("A default role is active from login (SET DEFAULT ROLE … FOR); MariaDB allows one. Grant a role before making it the default.")
                 : L("Default roles are active from login (SET DEFAULT ROLE … TO); the others need SET ROLE. Grant a role before making it a default."))
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}

struct MySQLRoleMembersSection: View {
    let model: RolesTabModel
    let role: MySQLAccount

    var body: some View {
        let members = model.my.members(of: role.ref)
        Section {
            if members.isEmpty { Text("Not granted to anyone").foregroundStyle(.secondary) }
            ForEach(members, id: \.self) { m in
                HStack {
                    Text(verbatim: m.display)
                    Spacer()
                    if model.my.defaultRoles[m]?.contains(role.ref) == true { Text("default role").font(.caption).foregroundStyle(.secondary) }
                }
            }
        } header: {
            Text("Granted to")
        } footer: {
            Text("To grant this role, select the user and use Grant Role.").font(.caption).foregroundStyle(.secondary)
        }
    }
}

// MARK: - MySQL / MariaDB limits and login rules

struct MySQLLimitsSection: View {
    let model: RolesTabModel
    let account: MySQLAccount
    let disabled: Bool

    private static func title(_ l: MySQLAccountSQL.Limit) -> String {
        switch l {
        case .queries: return L("Queries per hour")
        case .updates: return L("Updates per hour")
        case .connections: return L("Connections per hour")
        case .userConnections: return L("Simultaneous connections")
        }
    }

    private enum Mode: Hashable { case serverDefault, never, days }

    var body: some View {
        Section {
            ForEach(MySQLAccountSQL.Limit.allCases, id: \.self) { l in
                LabeledContent {
                    CommitField(value: model.limitText(account, l), prompt: L("No limit"), disabled: disabled || account.limits.isEmpty) {
                        model.setLimit(account, l, $0)
                    }
                } label: {
                    Text(verbatim: Self.title(l)).foregroundStyle(model.isLimitWaiting(account, l) ? Color.orange : .primary)
                }
            }
        } header: { Text("Limits") } footer: {
            Text("ALTER USER … WITH MAX_…: empty or 0 means no limit. The hourly counts start again every hour.").font(.caption).foregroundStyle(.secondary)
        }
        Section {
            expiryRow
            if let expired = account.passwordExpired {
                LabeledContent("Password") {
                    Text(expired ? L("Expired: a new one must be set at the next login") : L("Not expired"))
                        .foregroundStyle(expired ? Color.orange : .secondary)
                }
            }
            pendingToggle(L("Expire the password now (PASSWORD EXPIRE)"), on: model.isExpireNowWaiting(account), server: false,
                          disabled: disabled) { model.setExpireNow(account, $0) }
            requireRow
        } header: { Text("Login rules") } footer: {
            Text("Setting a new password ends an expiry. Requiring TLS or a certificate locks out clients that connect without one, this app included if its connection doesn't use TLS.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private var expiryRow: some View {
        let e = model.expiry(account)
        let mode: Mode = { switch e { case .never: return .never; case .days: return .days; default: return .serverDefault } }()
        let serverDays = model.my.defaultPasswordLifetime
        let defaultTitle = serverDays.map { $0 == 0 ? L("Server default (never)") : String(format: L("Server default (%d days)"), $0) }
            ?? L("Server default")
        LabeledContent {
            HStack {
                Picker("", selection: Binding(get: { mode }, set: { m in
                    switch m {
                    case .serverDefault: model.setExpiry(account, .serverDefault)
                    case .never: model.setExpiry(account, .never)
                    case .days: model.setExpiry(account, .days(RolesTabModel.defaultExpiryDays))
                    }
                })) {
                    Text(verbatim: defaultTitle).tag(Mode.serverDefault)
                    Text("Never").tag(Mode.never)
                    Text("Every so many days").tag(Mode.days)
                }.valuePopUp()
                .labelsHidden().fixedSize()
                if case .days(let n) = e {
                    CommitField(value: String(n), width: 60, disabled: disabled) { t in
                        guard let n = Int(t.trimmingCharacters(in: .whitespaces)), n > 0, n <= 65535 else { return false }
                        model.setExpiry(account, .days(n)); return true
                    }
                    Text("days").foregroundStyle(.secondary)
                }
            }
            .disabled(disabled || !account.lifetimeKnown)
        } label: {
            Text("Password lifetime").foregroundStyle(model.isExpiryWaiting(account) ? Color.orange : .primary)
        }
    }

    @ViewBuilder private var requireRow: some View {
        let current = model.require(account)
        LabeledContent {
            if current == nil && account.sslType != nil {
                Text("A specific cipher, issuer or subject (change it in SQL)").foregroundStyle(.secondary)
            } else {
                Picker("", selection: Binding(get: { current ?? .none }, set: { model.setRequire(account, $0) })) {
                    Text("Nothing").tag(MySQLAccountSQL.Require.none)
                    Text(verbatim: "TLS (REQUIRE SSL)").tag(MySQLAccountSQL.Require.ssl)
                    Text("A client certificate (REQUIRE X509)").tag(MySQLAccountSQL.Require.x509)
                }.valuePopUp()
                .labelsHidden().fixedSize()
                .disabled(disabled || account.sslType == nil)
            }
        } label: {
            Text("Connections must use").foregroundStyle(model.isRequireWaiting(account) ? Color.orange : .primary)
        }
    }
}

// MARK: - MySQL / MariaDB table privileges

struct MySQLTablePrivilegesSection: View {
    @Bindable var model: RolesTabModel
    let disabled: Bool

    var body: some View {
        Section {
            HStack {
                TextField("", text: $model.tableFilter, prompt: Text("Filter")).textFieldStyle(.roundedBorder)
                    .labelsHidden().multilineTextAlignment(.leading)
                Toggle("Only with privileges", isOn: $model.tablesGrantedOnly).toggleStyle(.checkbox).fixedSize()
            }
            if model.tables?.truncated == true {
                Text(verbatim: String(format: L("Only the first %d tables are listed."), MySQLAccounts.tableCap)).font(.caption).foregroundStyle(.orange)
            }
            let list = model.visibleTables
            if list.isEmpty {
                Text(model.tables == nil ? L("Loading…") : L("No tables match.")).foregroundStyle(.secondary)
            } else {
                PickList(items: list, selection: $model.selectedTable) { t in
                    HStack(spacing: 6) {
                        Image(systemName: t.isView ? SidebarObjectKind.viewSymbol : "tablecells").foregroundStyle(.secondary).frame(width: 16)
                        Text(verbatim: t.name).lineLimit(1).truncationMode(.middle).strikethrough(!t.exists)
                        if !t.exists { Text("gone").font(.caption).foregroundStyle(.orange).help("The table no longer exists; the server kept its grant") }
                        Spacer(minLength: 8)
                        Text(verbatim: summary(t.privileges, order: MySQLAccountSQL.tablePrivileges)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        if model.isTableWaiting(t) { Circle().fill(Color.orange).frame(width: 7, height: 7) }
                    }
                }
            }
            if let t = model.selectedTableGrant {
                VStack(alignment: .leading, spacing: 6) {
                    Text(verbatim: t.name).font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)], alignment: .leading, spacing: 6) {
                        ForEach(MySQLAccountSQL.tablePrivileges, id: \.self) { p in
                            pendingToggle(p, on: model.tablePrivilege(t, p), server: t.privileges.contains(p), disabled: disabled || !t.exists && !t.privileges.contains(p)) {
                                model.setTablePrivilege(t, p, $0)
                            }
                            .toggleStyle(.checkbox)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        } header: {
            Text(verbatim: String(format: L("Table privileges in %@"), model.tables?.database ?? model.grantsDatabase))
        } footer: {
            Text("GRANT … ON database.table, for the database picked above. A table-level grant names the table itself (no wildcards); the server refuses one for a table that doesn't exist.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
