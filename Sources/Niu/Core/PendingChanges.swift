import Foundation

/// One change waiting to be saved: the statement that saves it, what it belongs to, and how to take it back.
/// Table tabs make one per edited, deleted or added row; roles, users, functions and replication slots make them
/// through `StagedChanges`. Both reach the review list through `PendingSource`.
struct PendingChange: Identifiable {
    /// Stable while the change exists: editing the same row again keeps it, so a custom order survives further edits.
    let id: String
    /// When the change was first made (`PendingSeq`): new changes go after the ones already listed.
    let seq: Int
    let statement: String
    /// What it belongs to, shown beside the statement (a table name).
    let label: String
    /// Takes the change back where it was made (the grid shows the original again).
    let revert: @MainActor () -> Void
    /// The database kept it; `affected` is the number of rows it changed when the server said.
    let saved: @MainActor (_ affected: Int?) -> Void
    /// What the review list shows and Copy Statement copies when `statement` carries a secret (a password): the same
    /// statement with the secret as `'********'`. Nil: `statement` itself.
    var shown: String? = nil
    /// The secrets in `statement`, as sent: taken out of the server's message when the save fails.
    var secrets: [String] = []
    /// False when the server commits the statement by itself or cannot undo it (MySQL/MariaDB account statements,
    /// `pg_drop_replication_slot`): a save that contains one runs every statement one by one, without a transaction.
    var transactional = true
    /// Runs before every other change of the save, on its own and committed at once, outside the save's transaction
    /// (PostgreSQL `ALTER TYPE … ADD VALUE`: a value added in a transaction cannot be used by a later statement of that
    /// same transaction). The review list keeps these at the top.
    var runsFirst = false
    /// `.database` changes belong to the database in use (rows, grants on its schemas, its functions) and are lost when
    /// switching database; `.server` changes (roles, accounts, replication slots) stay.
    var scope: PendingScope = .database
    /// SF Symbol shown beside the label.
    var icon = "tablecells"
    /// The open database it belongs to (`DatabaseSpace.id`) and its name, set by the window when it gathers the
    /// changes: each database's changes are saved on its own connection.
    var space: UUID? = nil
    var database = ""
    /// The values it changes, old and new, shown under the statement with the changed characters emphasised (a row's
    /// edited cells, a document's fields). Empty: only the statement is shown.
    var fields: [PendingField] = []
    /// MongoDB: the write that saves it (`statement` is then its shell form, for reading).
    var mongo: MongoWrite? = nil
    /// Business Central: the request that saves it (`statement` is then its method, address and body, for reading).
    var odata: BusinessCentralDriver.Write? = nil
    /// What the change history keeps once the server has kept it (`ChangeHistoryStore`).
    var history: ChangeDraft? = nil

    /// The text to show and copy: never a secret.
    var display: String { shown ?? statement }
}

/// One value a pending change sets: its name (a column, a dotted field path), as it is and as it will be.
struct PendingField: Equatable, Sendable {
    var name: String
    /// nil: there is no value before (a field added) or after (a field removed).
    var before: String?
    var after: String?
}

enum PendingScope: Sendable { case database, server }

/// A statement prepared for review (roles, users, routines, replication slots): what runs, and what may be shown.
struct PreparedStatement: Sendable, Equatable {
    /// What is sent to the server.
    var sql: String
    /// `sql` with every secret replaced by `'********'`: what the review list shows and Copy Statement copies.
    var shown: String
    /// The secrets in `sql` as written there (raw and as quoted), to take out of server messages.
    var secrets: [String] = []
    /// See `PendingChange.transactional`.
    var transactional = true
    /// See `PendingChange.runsFirst`.
    var runsFirst = false

    init(_ sql: String, transactional: Bool = true, runsFirst: Bool = false) {
        self.sql = sql
        shown = sql
        self.transactional = transactional
        self.runsFirst = runsFirst
    }

    init(sql: String, shown: String, secrets: [String], transactional: Bool = true) {
        self.sql = sql
        self.shown = shown
        self.secrets = secrets
        self.transactional = transactional
    }
}

/// Changes prepared outside the grids: one per thing changed (`key`), replaced when the same thing is changed again and
/// dropped when it is set back to what the server has. Owned by the workspace, so they stay listed while their tab is
/// closed; `.database` ones go when switching database.
@Observable @MainActor
final class StagedChanges: PendingSource {
    struct Item: Identifiable {
        let id: String
        /// What it changes ("pg.role:<name>:attr:LOGIN"…): one item per key.
        let key: String
        /// The object it acts on ("pg.role:<name>", "mysql.account:<user>@<host>"…): its tab lists them.
        let subject: String
        let seq: Int
        var statement: PreparedStatement
        var label: String
        var icon: String
        var scope: PendingScope
        /// MongoDB: the write that saves it (a restore from the change history); `statement` is then its shell form.
        var mongo: MongoWrite? = nil
        /// Business Central: the request that saves it (a restore from the change history).
        var odata: BusinessCentralDriver.Write? = nil
        var history: ChangeDraft? = nil
    }

    private(set) var items: [Item] = []
    /// After a save that kept some of these changes: reload what shows them.
    @ObservationIgnored var onSaved: (() -> Void)?

    func stage(key: String, subject: String, label: String, icon: String, scope: PendingScope, _ s: PreparedStatement,
               mongo: MongoWrite? = nil, odata: BusinessCentralDriver.Write? = nil, history: ChangeDraft? = nil) {
        if let i = items.firstIndex(where: { $0.key == key }) {
            items[i].statement = s
            items[i].label = label
            items[i].icon = icon
            items[i].scope = scope
            items[i].mongo = mongo
            items[i].odata = odata
            items[i].history = history
        } else {
            items.append(Item(id: UUID().uuidString, key: key, subject: subject, seq: PendingSeq.next(), statement: s,
                              label: label, icon: icon, scope: scope, mongo: mongo, odata: odata, history: history))
        }
    }

    func unstage(_ key: String) { items.removeAll { $0.key == key } }

    func unstage(id: String) { items.removeAll { $0.id == id } }

    func unstage(subject: String) { items.removeAll { $0.subject == subject } }

    func item(_ key: String) -> Item? { items.first { $0.key == key } }

    func items(subject: String) -> [Item] { items.filter { $0.subject == subject }.sorted { $0.seq < $1.seq } }

    func discard(scope: PendingScope) { items.removeAll { $0.scope == scope } }

    var pendingChanges: [PendingChange] {
        items.map { it in
            let id = it.id
            var p = PendingChange(id: "staged/" + id, seq: it.seq, statement: it.statement.sql, label: it.label,
                                  revert: { [weak self] in self?.unstage(id: id) },
                                  saved: { [weak self] _ in self?.unstage(id: id) },
                                  shown: it.statement.shown == it.statement.sql ? nil : it.statement.shown,
                                  secrets: it.statement.secrets, transactional: it.statement.transactional && it.mongo == nil && it.odata == nil,
                                  runsFirst: it.statement.runsFirst, scope: it.scope, icon: it.icon)
            p.mongo = it.mongo
            p.odata = it.odata
            p.history = it.history
            return p
        }
    }

    func pendingSaveFinished() { onSaved?() }
}

/// How ⌘S and Save Changes save: through Review Changes or at once, and the two first-time steps that show how saving
/// works (the first save goes through Review Changes; the first save kept points at Change History). Set from the
/// settings at launch and on every change; `update` writes a change of them back (the app sets it).
@MainActor
enum SaveFlow {
    static var reviewBeforeSave = false
    static var reviewed = true
    static var historyShown = true
    static var update: ((@MainActor (inout AppSettings) -> Void) -> Void)?
    /// Off for screenshot and probe runs (and the self-tests, which never apply settings): no first-time steps there.
    static var tours = true

    static func apply(_ s: AppSettings) {
        reviewBeforeSave = s.reviewBeforeSave
        reviewed = s.saveTourReviewed || !tours
        historyShown = s.saveTourHistoryShown || !tours
    }

    /// Whether a save opens Review Changes first.
    static var reviewsFirst: Bool { reviewBeforeSave || !reviewed }

    static func markReviewed() {
        guard !reviewed else { return }
        reviewed = true
        update? { $0.saveTourReviewed = true }
    }

    static func markHistoryShown() {
        guard !historyShown else { return }
        historyShown = true
        update? { $0.saveTourHistoryShown = true }
    }

    static func setReviewBeforeSave(_ on: Bool) {
        reviewBeforeSave = on
        update? { $0.reviewBeforeSave = on }
    }
}

/// Something that contributes pending changes to a workspace.
@MainActor
protocol PendingSource: AnyObject {
    var pendingChanges: [PendingChange] { get }
    /// After a save in which some or all of this source's changes were kept (each was told through `saved`).
    func pendingSaveFinished()
}

/// Order in which changes were first made, across every source of the app.
@MainActor
enum PendingSeq {
    private static var last = 0
    static func next() -> Int { last += 1; return last }
}

enum PendingOrder {
    /// The changes in the order the person chose: those in `custom` in that order, then the rest (newer) by `seq`.
    static func arrange<C: Collection>(_ changes: C, custom: [String], id: (C.Element) -> String, seq: (C.Element) -> Int) -> [C.Element] {
        var pos: [String: Int] = [:]
        for (i, c) in custom.enumerated() where pos[c] == nil { pos[c] = i }
        return changes.sorted { a, b in
            switch (pos[id(a)], pos[id(b)]) {
            case let (x?, y?): return x < y
            case (.some, nil): return true
            case (nil, .some): return false
            case (nil, nil): return seq(a) < seq(b)
            }
        }
    }

    /// The changes that run first (`runsFirst`) stay at the top, in their own order.
    static func arrange(_ changes: [PendingChange], custom: [String]) -> [PendingChange] {
        let all = arrange(changes, custom: custom, id: \.id, seq: \.seq)
        return all.filter(\.runsFirst) + all.filter { !$0.runsFirst }
    }

    /// `ids` with `id` moved `delta` places (negative: towards the start), or nil when it is not there or would leave
    /// the list (the first can't go up, the last can't go down).
    static func moving(_ ids: [String], id: String, by delta: Int) -> [String]? {
        guard delta != 0, let i = ids.firstIndex(of: id), ids.indices.contains(i + delta) else { return nil }
        var out = ids
        out.remove(at: i)
        out.insert(id, at: i + delta)
        return out
    }
}

/// Runs the statements of a save, in order, on the session queue (inside one `DBSession.perform`, so nothing else of
/// the app runs on that connection in between).
///
/// In a transaction where the database has one that covers them (PostgreSQL, MySQL/MariaDB, SQL Server, SQLite and
/// CSV): the first error rolls everything back. MySQL and MariaDB commit implicitly before DDL (CREATE USER, ALTER…),
/// so a statement of that kind can't be rolled back there. BigQuery: one by one; what ran before an error stays.
enum PendingApply {
    struct Outcome: Sendable {
        /// Rows each statement changed, for those that ran (and, in a transaction, were committed).
        var affected: [Int?] = []
        /// Index of the statement that failed.
        var failedIndex: Int?
        var error: String?
        var atomic = true
        /// The transaction itself could not be opened or committed.
        var transactionError = false
        /// How many of the statements that run first (`first`) ran and stay done.
        var firstDone = 0
        var ok: Bool { error == nil }
    }

    struct Transaction { let begin: String; let commit: String; let rollback: String }

    static func transaction(for kind: DBKind) -> Transaction? {
        switch kind {
        case .postgres, .sqlite, .csv: return Transaction(begin: "BEGIN", commit: "COMMIT", rollback: "ROLLBACK")
        case .mysql, .mariadb: return Transaction(begin: "START TRANSACTION", commit: "COMMIT", rollback: "ROLLBACK")
        case .sqlserver: return Transaction(begin: "BEGIN TRANSACTION", commit: "COMMIT TRANSACTION", rollback: "IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION")
        case .bigquery, .mongo, .redis, .businesscentral, .duckdb, .steampipe, .pawrly, .openapi, .odata, .graphql: return nil
        }
    }

    /// Runs on the session queue. `inTransaction: false` (a statement the server commits by itself is in the list):
    /// one by one, as on a database without transactions. The first `first` statements run one by one before the
    /// transaction opens, and stay done whatever happens after (`firstDone`).
    static func run(_ d: SQLDriver, kind: DBKind, statements: [String], inTransaction: Bool = true, first: Int = 0) -> Outcome {
        var out = Outcome()
        func rows(_ r: [ResultSet]) -> Int? { r.compactMap(\.affectedRows).last }
        let head = min(max(0, first), statements.count)
        for i in 0..<head {
            do { out.affected.append(rows(try d.execute(statements[i]))); out.firstDone += 1 } catch {
                out.atomic = false; out.failedIndex = i; out.error = error.localizedDescription; return out
            }
        }
        let rest = Array(statements[head...])
        guard !rest.isEmpty else { return out }
        guard inTransaction, let tx = transaction(for: kind) else {
            out.atomic = false
            for (i, s) in rest.enumerated() {
                do { out.affected.append(rows(try d.execute(s))) } catch {
                    out.failedIndex = head + i; out.error = error.localizedDescription; return out
                }
            }
            return out
        }
        d.tap.holdConnection = false
        do { _ = try d.execute(tx.begin) } catch {
            out.error = error.localizedDescription; out.transactionError = true; return out
        }
        // From here on a dropped connection must not be reopened by the driver: the statements after it would run
        // outside the transaction.
        d.tap.holdConnection = true
        defer { d.tap.holdConnection = false }
        var affected: [Int?] = []
        for (i, s) in rest.enumerated() {
            do { affected.append(rows(try d.execute(s))) } catch {
                out.failedIndex = head + i; out.error = error.localizedDescription
                _ = try? d.execute(tx.rollback)
                return out
            }
        }
        do { _ = try d.execute(tx.commit) } catch {
            out.error = error.localizedDescription; out.transactionError = true
            _ = try? d.execute(tx.rollback)
            return out
        }
        out.affected += affected
        return out
    }
}

/// Saves MongoDB changes: one write per document (`updateOne` with `$set`/`$unset`, or `deleteOne`, by `_id`), in
/// order, on the session queue. There is no transaction across documents: the first failure stops the save, the writes
/// before it stay done, that one and the rest are not done. A document no longer found by its `_id` (deleted or
/// replaced meanwhile) is a failure too: nothing was written to it.
enum MongoApply {
    static func run(_ d: MongoDriver, writes: [MongoWrite]) -> PendingApply.Outcome {
        var out = PendingApply.Outcome()
        out.atomic = false
        for (i, w) in writes.enumerated() {
            let filter = BSONDocument([("_id", w.id)])
            do {
                let n: Int
                if let u = w.update {
                    n = try d.update(db: w.db, coll: w.collection, filter: filter, update: .document(u), multi: false, upsert: w.upsert).matched
                } else {
                    n = try d.delete(db: w.db, coll: w.collection, filter: filter, multi: false)
                }
                if n == 0 { throw DBError(L("No document with this _id was found (it was deleted since it was read); nothing was written to it.")) }
                out.affected.append(n)
            } catch {
                out.failedIndex = i
                out.error = error.localizedDescription
                return out
            }
        }
        return out
    }

    /// What a failed save says: which document failed and why, and what stays saved and pending.
    static func failureText(_ out: PendingApply.Outcome, labels: [String]) -> String {
        guard let i = out.failedIndex, i < labels.count else {
            return String(format: L("The changes could not be saved: %@"), out.error ?? "") + "\n" + L("Nothing was saved.")
        }
        let head = String(format: L("Document %d of %d failed (%@): %@"), i + 1, labels.count, labels[i], out.error ?? "")
        let tail = i == 0 ? L("Nothing was saved: this document and the ones after it are still pending.")
            : String(format: L("The %d documents before it were saved (each document is saved on its own, with no transaction across documents); this one and the ones after it are still pending."), i)
        return head + "\n" + tail
    }
}

/// One database's MongoDB changes saved (`MongoApply.run` on the session queue); each change the server kept is told
/// through `saved`. Used by the window's Save Changes, and by a collection tab saving its own changes.
@MainActor
enum MongoSave {
    static func run(_ group: [PendingChange], session: DBSession, driver: MongoDriver) async -> PendingApply.Outcome {
        let writes = group.compactMap(\.mongo)
        var out: PendingApply.Outcome
        do { out = try await session.perform(origin: .user) { MongoApply.run(driver, writes: writes) } } catch {
            out = PendingApply.Outcome()
            out.atomic = false
            out.error = error.localizedDescription
        }
        for (c, n) in zip(group, out.affected) { c.saved(n) }
        return out
    }
}
