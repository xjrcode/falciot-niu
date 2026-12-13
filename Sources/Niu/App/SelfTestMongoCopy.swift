import Foundation
import AppKit
import CryptoKit

/// Checks of Duplicate…, Copy Collection / Paste Collection and Copy _id (part of `--selftest`).
///
/// Offline: the new name's and the target database's checks, the suggested name, which collections are refused, the
/// `create` command made from the source's options, how the source is read, the insert command and its batches, the
/// state of Paste Collection, what keeps the sheet's button off (Production included), the source driver refusing
/// writes before anything is sent, and the text Copy _id copies (also for a selection in the JSON view).
///
/// Live, with `NIU_MONGO_TEST=1` or `NIU_TLS_TEST=1` and `NIU_MONGO_URL` (or `NIU_TLS_MONGO_URL`): two connection
/// definitions to the test server (the target tagged Production), awkward collections in `niu_test_copy_src`
/// (every BSON type, documents its validator would refuse, a 5 MB document, 30,000 documents, capped, collated,
/// time-series, a view), each copied (duplicated in the source database, pasted into `niu_test_copy_dst`) and
/// compared byte for byte, with options and indexes; a taken name and a view refused with nothing written; Cancel
/// half way leaving a partial collection that only its own UUID can drop; the main thread and the window's session
/// free while it runs; the source unchanged at the end. Both databases are dropped at the start and at the end.
enum SelfTestMongoCopy {
    static let src = "niu_test_copy_src"
    static let dst = "niu_test_copy_dst"

    @MainActor
    static func run(_ check: (Bool, String) -> Void) {
        names(check)
        options(check)
        pasteAndBlocker(check)
        refusesWrites(check)
        ids(check)
        jsonSelection(check)
        let env = ProcessInfo.processInfo.environment
        if env["NIU_MONGO_TEST"] == "1" || env["NIU_TLS_TEST"] == "1",
           let url = env["NIU_MONGO_URL"] ?? env["NIU_TLS_MONGO_URL"] {
            live(url, check)
        }
    }

    // MARK: offline

    @MainActor
    static func names(_ check: (Bool, String) -> Void) {
        let taken: Set<String> = ["orders", "orders_copy"]
        func ok(_ n: String) -> Bool { MongoCollectionCopy.nameProblem(n, database: "shop", existing: taken) == nil }
        check(ok("orders_copy_2") && ok("my orders") && ok("comandes·2024 👋") && ok("a.b"),
              "copy name: plain names, inner spaces, dots, unicode and emoji are accepted")
        check(!ok("") && !ok(" orders") && !ok("orders ") && !ok("a$b") && !ok("a\u{0}b") && !ok(".hidden") && !ok("system.users"),
              "copy name: empty, spaces at the ends, $, the null character, a leading dot and system. are refused")
        check(!ok("orders") && MongoCollectionCopy.nameProblem("orders", database: "shop", existing: taken)?.contains("orders") == true,
              "copy name: a name that exists in the target is refused, naming it")
        check(MongoCollectionCopy.nameProblem("orders", database: "shop", existing: nil) == nil,
              "copy name: before the target's names are read, only the shape is checked (the sheet waits for them)")
        // "shop." is 5 bytes: 250 more make 255 (allowed), 251 make 256.
        check(!ok(String(repeating: "x", count: 251)) && ok(String(repeating: "x", count: 250)), "copy name: database and collection together at most 255 bytes")
        check(MongoCollectionCopy.databaseProblem("shop") == nil && MongoCollectionCopy.databaseProblem("niu_test-2") == nil,
              "copy database: plain names are accepted")
        check(["", "admin", "local", "config", "a b", "a.b", "a/b", "a$b", "a\"b", String(repeating: "d", count: 64)]
                .allSatisfy { MongoCollectionCopy.databaseProblem($0) != nil },
              "copy database: empty, admin/local/config, illegal characters and 64 bytes are refused")
        check(MongoCollectionCopy.suggestedName(for: "orders", existing: []) == "orders_copy"
              && MongoCollectionCopy.suggestedName(for: "orders", existing: taken) == "orders_copy_2"
              && MongoCollectionCopy.suggestedName(for: "orders", existing: taken.union(["orders_copy_2", "orders_copy_3"])) == "orders_copy_4",
              "copy name: the suggestion is the first free orders_copy, orders_copy_2…")
    }

    @MainActor
    static func options(_ check: (Bool, String) -> Void) {
        let r = MongoCollectionCopy.refusal
        check(r("v", "view", BSONDocument()) != nil && r("v", "collection", BSONDocument([("viewOn", .string("x"))])) != nil,
              "copy refuses views (by type, or by viewOn)")
        check(r("system.js", "collection", BSONDocument()) != nil && r("c", "collection", BSONDocument([("encryptedFields", .document(BSONDocument()))])) != nil,
              "copy refuses system collections and Queryable Encryption")
        check(r("c", "collection", BSONDocument()) == nil && r("t", "timeseries", BSONDocument()) == nil
              && r("k", "collection", BSONDocument([("capped", .bool(true))])) == nil,
              "copy takes normal, capped and time-series collections")
        let opts = BSONDocument([
            ("validator", .document(BSONDocument([("a", .document(BSONDocument([("$exists", .bool(true))])))]))),
            ("validationLevel", .string("moderate")), ("collation", .document(BSONDocument([("locale", .string("es"))]))),
            ("capped", .bool(true)), ("size", .int64(4096)), ("max", .int32(10)),
            ("storageEngine", .document(BSONDocument([("wiredTiger", .document(BSONDocument()))]))),
            ("indexOptionDefaults", .document(BSONDocument())), ("changeStreamPreAndPostImages", .document(BSONDocument([("enabled", .bool(true))]))),
            ("clusteredIndex", .document(BSONDocument([("v", .int32(2)), ("key", .document(BSONDocument([("_id", .int32(1))]))), ("unique", .bool(true))]))),
        ])
        let plan = MongoCollectionCopy.createCommand(name: "x_copy", options: opts)
        check(plan.command.elements.first?.key == "create" && plan.command["create"] == .string("x_copy")
              && plan.copied == ["validator", "validationLevel", "collation", "capped", "size", "max", "clusteredIndex"]
              && plan.left == ["storageEngine", "indexOptionDefaults", "changeStreamPreAndPostImages"],
              "copy create: validation, collation, capped size and clustered index carried; storage settings and pre/post images left out (\(plan.copied) / \(plan.left))")
        check(plan.command["validator"] == opts["validator"] && plan.command["size"] == .int64(4096)
              && plan.command["clusteredIndex"]?.documentValue?["v"] == nil && plan.command["clusteredIndex"]?.documentValue?["unique"] == .bool(true),
              "copy create: values carried as they are, the clustered index without its version")
        let ts = MongoCollectionCopy.createCommand(name: "t", options: BSONDocument([("timeseries", .document(BSONDocument([
            ("timeField", .string("at")), ("granularity", .string("minutes")), ("bucketMaxSpanSeconds", .int32(86400))])))]))
        let custom = MongoCollectionCopy.createCommand(name: "t", options: BSONDocument([("timeseries", .document(BSONDocument([
            ("timeField", .string("at")), ("bucketMaxSpanSeconds", .int32(600)), ("bucketRoundingSeconds", .int32(600))])))]))
        check(ts.command["timeseries"]?.documentValue?["bucketMaxSpanSeconds"] == nil && ts.command["timeseries"]?.documentValue?["granularity"] == .string("minutes")
              && custom.command["timeseries"]?.documentValue?["bucketRoundingSeconds"] == .int32(600),
              "copy create: time series keeps its granularity, or its own bucket spans when it has no granularity")
        var f = MongoCollectionCopy.Facts()
        check(MongoCollectionCopy.readHint(f) == BSONDocument([("_id", .int32(1))]), "copy read: a normal collection along its _id index")
        f.options = BSONDocument([("capped", .bool(true))])
        let capped = MongoCollectionCopy.readHint(f)
        f.options = BSONDocument(); f.type = "timeseries"
        let tsHint = MongoCollectionCopy.readHint(f)
        check(capped == nil && tsHint == nil, "copy read: capped and time-series collections in natural order (no _id hint)")
        let docs = [BSONDocument([("_id", .int32(1))])]
        let plain = MongoCollectionCopy.insertCommand(collection: "c", docs: docs, bypassValidation: false)
        let bypass = MongoCollectionCopy.insertCommand(collection: "c", docs: docs, bypassValidation: true)
        check(plain["ordered"] == .bool(true) && plain["bypassDocumentValidation"] == nil && bypass["bypassDocumentValidation"] == .bool(true),
              "copy insert: ordered; validation bypassed only when asked (a validator on the copy)")
        let small = MongoTransfer.batches(Array(repeating: 200, count: 2500))
        let big = MongoTransfer.batches([5 << 20, 5 << 20, 1 << 10, 16 << 20, 100])
        check(small == [0..<1000, 1000..<2000, 2000..<2500] && big == [0..<1, 1..<3, 3..<4, 4..<5],
              "copy insert: batches of at most 1000 documents and 8 MB, a 16 MB document alone (\(big))")
    }

    @MainActor
    static func pasteAndBlocker(_ check: (Bool, String) -> Void) {
        let copied = CopiedCollection(connectionID: UUID(), connectionName: "Prod", database: "shop", collection: "orders")
        check(CopiedCollection.pasteState(copied, targetKind: .postgres, sourceConnected: true) == .hidden
              && CopiedCollection.pasteState(nil, targetKind: .redis, sourceConnected: false) == .hidden,
              "paste: no item on engines other than MongoDB")
        if case .disabled = CopiedCollection.pasteState(nil, targetKind: .mongo, sourceConnected: false) {
            check(true, "paste: greyed while nothing was copied")
        } else { check(false, "paste: greyed while nothing was copied") }
        if case .disabled(let why) = CopiedCollection.pasteState(copied, targetKind: .mongo, sourceConnected: false) {
            check(why.contains("Prod"), "paste: greyed while the source connection is not connected, naming it (\(why))")
        } else { check(false, "paste: greyed while the source connection is not connected") }
        check(CopiedCollection.pasteState(copied, targetKind: .mongo, sourceConnected: true) == .enabled,
              "paste: on when a collection was copied and its connection is connected")

        let facts = MongoCollectionCopy.Facts(estimate: 10)
        func blocker(_ f: MongoCollectionCopy.Facts? = facts, db: String = "shop", name: String = "orders_copy",
                     existing: Set<String>? = ["orders"], production: Bool = false, accepted: Bool = false) -> String? {
            CollectionCopyController.blocker(facts: f, factsError: nil, database: db, name: name, existing: existing,
                                             targetError: nil, production: production, accepted: accepted)
        }
        check(blocker() == nil, "copy sheet: a free name in a readable target can be copied")
        check(blocker(nil) != nil && blocker(existing: nil) != nil, "copy sheet: off until the source and the target are read")
        var view = facts
        view.refusal = "a view"
        check(blocker(view) == "a view" && blocker(name: "orders") != nil && blocker(db: "admin") != nil && blocker(name: "") != nil,
              "copy sheet: off for a refused source, a taken or empty name, or admin")
        check(blocker(production: true) != nil && blocker(production: true, accepted: true) == nil,
              "copy sheet: into a Production target only once the confirmation is ticked")
    }

    /// The source's driver refuses anything that writes before it is sent (an unreachable address: nothing to reach).
    @MainActor
    static func refusesWrites(_ check: (Bool, String) -> Void) {
        var c = ConnectionConfig()
        c.kind = .mongo; c.host = "127.0.0.1"; c.port = 1
        let d = MongoDriver(config: c)
        d.refusesWrites = true
        let writes: [BSONDocument] = [
            BSONDocument([("insert", .string("x")), ("documents", .array([]))]),
            BSONDocument([("create", .string("x"))]), BSONDocument([("drop", .string("x"))]),
            BSONDocument([("createIndexes", .string("x")), ("indexes", .array([]))]),
            BSONDocument([("update", .string("x")), ("updates", .array([]))]), BSONDocument([("delete", .string("x")), ("deletes", .array([]))]),
            BSONDocument([("aggregate", .string("x")), ("pipeline", .array([.document(BSONDocument([("$out", .string("y"))]))])), ("cursor", .document(BSONDocument()))]),
            BSONDocument([("dropDatabase", .int32(1))]),
        ]
        var refused = 0
        for w in writes {
            do { _ = try d.runCommand(w, db: "t") } catch {
                let text = error.localizedDescription
                if text.contains(String(format: L("Refused: %@ would write, and this connection is only read here."), "").components(separatedBy: ":").first ?? "?") { refused += 1 }
            }
        }
        check(refused == writes.count && !d.isConnected, "copy source: insert, create, drop, createIndexes, update, delete, $out and dropDatabase refused before connecting (\(refused) of \(writes.count))")
    }

    @MainActor
    static func ids(_ check: (Bool, String) -> Void) {
        let oid = ObjectId(hex: "65a1b2c3d4e5f60718293a4b")!
        check(MongoIDText.text(.objectId(oid)) == "65a1b2c3d4e5f60718293a4b", "copy _id: an ObjectId as its 24 hex digits")
        check(MongoIDText.text(.string("SKU-42 ñ")) == "SKU-42 ñ" && MongoIDText.text(.int32(-7)) == "-7"
              && MongoIDText.text(.int64(1 << 40)) == "1099511627776",
              "copy _id: strings and Int32/Int64 bare")
        check(MongoIDText.text(.string("a\nb")) == "\"a\\nb\"", "copy _id: a string with a line break stays on one line, quoted")
        check(MongoIDText.text(.double(2.5)) == "2.5" && MongoIDText.text(.datetime(0)).contains("$date")
              && MongoIDText.text(.document(BSONDocument([("a", .int32(1)), ("b", .string("x"))]))) == MongoEJSON.compact(.document(BSONDocument([("a", .int32(1)), ("b", .string("x"))])))
              && MongoIDText.text(.decimal128([0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x3c, 0x30])).contains("$numberDecimal"),
              "copy _id: anything else as one line of relaxed Extended JSON (\(MongoIDText.text(.datetime(0))))")
        let docs = [BSONDocument([("_id", .objectId(oid))]), BSONDocument([("x", .int32(1))]), BSONDocument([("_id", .int32(3))])]
        check(MongoIDText.lines(docs) == "65a1b2c3d4e5f60718293a4b\n3" && MongoIDText.lines([BSONDocument()]) == nil,
              "copy _id: one per line, documents without _id left out; none: no item")
        check(MongoIDText.title(1) == L("Copy _id") && MongoIDText.title(3) == String(format: L("Copy %d _ids"), 3),
              "copy _id: singular and plural titles")
        let ca = Bundle.main.path(forResource: "Localizable", ofType: "strings", inDirectory: nil, forLocalization: "ca")
            .flatMap { NSDictionary(contentsOfFile: $0) as? [String: String] } ?? [:]
        check(ca["Copy _id"] == "Copia l'_id" && ca["Copy %d _ids"] == "Copia els %d _id", "copy _id: Catalan «Copia l'_id» and «Copia els %d _id»")
    }

    /// Copy _id in the JSON view: the documents a selection touches, first to last.
    @MainActor
    static func jsonSelection(_ check: (Bool, String) -> Void) {
        let c = JSONFoldController()
        let scroll = c.makeScrollView()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: true)
        window.contentView = scroll
        defer { window.contentView = nil; window.close() }
        let docs = (0..<5).map { BSONDocument([("_id", .int32(Int32($0))), ("n", .document(BSONDocument([("a", .int32(1))])))]) }
        c.show(docs, version: 1)
        let end = Date().addingTimeInterval(10)
        while (c.building || c.layout == nil) && Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01)) }
        guard let l = c.layout, l.documentLines.count == 5 else { check(false, "json view: the documents are shown for Copy _id"); return }
        // From inside document 1 to inside document 3 (nothing folded: display offsets are the text's).
        let a = l.lineStarts[l.documentLines[1] + 1] + 2, b = l.lineStarts[l.documentLines[3] + 1] + 2
        let range = c.documents(inDisplayRange: NSRange(location: a, length: b - a))
        let all = c.documents(inDisplayRange: NSRange(location: 0, length: l.length))
        check(range == 1...3 && all == 0...4 && MongoIDText.lines(c.documents(Array(range ?? 0...0))) == "1\n2\n3",
              "json view: Copy _id takes the documents the selection touches (\(String(describing: range)), whole text \(String(describing: all)))")
    }

    // MARK: live

    @MainActor
    private static func live(_ url: String, _ check: (Bool, String) -> Void) {
        var a = ConnectionConfig()
        a.name = "Selftest Copy A"; a.kind = .mongo; a.tag = .local
        a.options["mongo.uri"] = url
        var b = a
        b.id = UUID(); b.name = "Selftest Copy B"; b.tag = .production
        let d = MongoDriver(config: a)
        func cleanup() { for db in [src, dst] { _ = try? d.dropDatabase(db) } }
        do {
            try d.connect()
            cleanup()
            defer {
                cleanup()
                let left = (try? d.listDatabases().map(\.name)) ?? [src]
                check(!left.contains(src) && !left.contains(dst), "copy live: \(src) and \(dst) are dropped at the end")
                d.close()
            }
            try make(d)
            let originals = ["a_capped", "c_collated", "events", "people", "ts"]
            let before = try state(d, src, originals)
            check(before.filter { $0.hasPrefix("docs ") }.count == originals.count, "copy live: source made (\(before.count) lines of state)")

            // The window's session of the source, lent to the copy for its SSH tunnel; it must answer meanwhile.
            let window = DBSession(config: a)
            _ = SelfTestBackup.wait(30) { try? await window.connect() }
            defer { window.close() }

            func copy(_ coll: String, to name: String, db: String = dst, target: ConnectionConfig = b, indexes: Bool = true,
                      counters: BackupCounters = BackupCounters()) -> MongoCollectionCopy.Result? {
                SelfTestBackup.wait(600) {
                    await MongoCollectionCopy.run(MongoCollectionCopy.Request(source: a, sourceDatabase: src, collection: coll, target: target,
                                                                              targetDatabase: db, targetName: name, indexes: indexes),
                                                  counters: counters, sourceSharing: window)
                }
            }
            func ended(_ r: MongoCollectionCopy.Result?) -> String {
                guard let r else { return "timed out" }
                switch r.ending {
                case .finished: return "finished, \(r.documents) documents, \(r.indexes) indexes" + (r.indexFailures.isEmpty ? "" : ", index failures \(r.indexFailures)")
                case .cancelled: return "cancelled after \(r.documents)"
                case .failed(let m): return "failed: \(m)"
                }
            }
            func finished(_ r: MongoCollectionCopy.Result?) -> Bool { if case .finished? = r?.ending { return r?.indexFailures.isEmpty == true }; return false }

            // Duplicate: same connection, same database.
            let dup = copy("people", to: "people_copy", db: src, target: a)
            let dupState = try state(d, src, ["people_copy"], renamedFrom: ["people_copy": "people"])
            let peopleState = try state(d, src, ["people"])
            check(finished(dup) && dupState == peopleState,
                  "copy live: Duplicate people → people_copy in the same database: every document byte for byte (every BSON type, the ones its validator refuses too), validator and indexes (\(ended(dup)))")

            // Paste into another database of another connection definition (tagged Production: the engine doesn't care;
            // the sheet asks), with the main thread and the window's session free while it runs.
            let counters = BackupCounters()
            final class Holder { var result: MongoCollectionCopy.Result?; var done = false }
            let h = Holder()
            Task { @MainActor in
                h.result = await MongoCollectionCopy.run(MongoCollectionCopy.Request(source: a, sourceDatabase: src, collection: "events", target: b,
                                                                                     targetDatabase: dst, targetName: "events", indexes: true),
                                                         counters: counters, sourceSharing: window)
                h.done = true
            }
            var worstGap: TimeInterval = 0, last = Date(), pings: [TimeInterval] = []
            let end = Date().addingTimeInterval(600)
            while !h.done && Date() < end {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                worstGap = max(worstGap, Date().timeIntervalSince(last)); last = Date()
                if pings.count < 3, counters.snapshot().rows > Int64(5000 * (pings.count + 1)), let wd = window.mongo {
                    let t0 = Date()
                    _ = SelfTestBackup.wait(10) { try? await window.perform { try wd.runCommand(BSONDocument([("ping", .int32(1))]), db: "admin") } }
                    pings.append(Date().timeIntervalSince(t0))
                    last = Date()
                }
            }
            let events = h.result
            let pasted = try state(d, dst, ["events"])
            let eventsState = try state(d, src, ["events"])
            check(finished(events) && pasted == eventsState && events?.documents == 30_001,
                  "copy live: Paste events (30,001 documents, one of 5 MB) into \(dst) of another connection: documents, _ids and indexes equal (\(ended(events)))")
            check(worstGap < 0.5 && pings.count >= 2 && pings.allSatisfy { $0 < 2 },
                  "copy live: while it runs the main thread turns (worst gap \(String(format: "%.3f", worstGap)) s) and the window's session answers (pings \(pings.map { String(format: "%.3f", $0) }) s)")

            // Capped, collated and time-series: copied as what they are.
            for c in ["a_capped", "c_collated", "ts"] {
                let r = copy(c, to: c)
                let same = (try? state(d, dst, [c])) == (try? state(d, src, [c]))
                check(finished(r) && same, "copy live: \(c) copied with its options, indexes and documents (\(ended(r)); \(same ? "equal" : firstDifference(c, d)))")
            }

            // Without indexes: only _id_.
            let noIdx = copy("events", to: "events_noidx", indexes: false)
            let idx = (try? d.indexes(db: dst, coll: "events_noidx").compactMap { $0["name"]?.stringValue }) ?? []
            check(finished(noIdx) && idx == ["_id_"], "copy live: with Copy the indexes off only _id_ is there (\(idx))")

            // A taken name: refused, nothing created, the collection there untouched.
            let countBefore = (try? d.estimatedCount(db: dst, coll: "events")) ?? -1
            let clash = copy("people", to: "events")
            let clashFailed: Bool = { if case .failed? = clash?.ending { return clash?.created == false }; return false }()
            check(clashFailed && (try? d.estimatedCount(db: dst, coll: "events")) == countBefore && (try? state(d, dst, ["events"])) == pasted,
                  "copy live: into a name that exists: refused before writing, the collection there unchanged (\(ended(clash)))")

            // A view: refused with its reason, nothing created.
            let view = copy("v_recent", to: "v_recent")
            let viewFailed: Bool = { if case .failed(let m)? = view?.ending { return m.contains("v_recent") && view?.created == false }; return false }()
            check(viewFailed && (try? d.collectionInfo(db: dst, name: "v_recent")) == nil, "copy live: a view is refused with its reason (\(ended(view)))")

            // Cancel half way: a partial collection, reported; only its own UUID drops it.
            let cc = BackupCounters()
            let hc = Holder()
            Task { @MainActor in
                hc.result = await MongoCollectionCopy.run(MongoCollectionCopy.Request(source: a, sourceDatabase: src, collection: "events", target: b,
                                                                                      targetDatabase: dst, targetName: "events_partial", indexes: true),
                                                          counters: cc)
                hc.done = true
            }
            let cend = Date().addingTimeInterval(300)
            while !hc.done && Date() < cend {
                RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
                if !cc.isCancelled && cc.snapshot().rows >= 2000 { cc.cancel() }
            }
            let partial = hc.result
            let inTarget = (try? d.count(db: dst, coll: "events_partial", filter: BSONDocument())) ?? -1
            let cancelled: Bool = { if case .cancelled? = partial?.ending { return true }; return false }()
            check(cancelled && partial?.created == true && partial?.createdUUID != nil && (partial?.documents ?? 0) >= 2000
                  && (partial?.documents ?? 0) < 30_001 && inTarget == partial?.documents,
                  "copy live: Cancel half way stops, reports the partial collection and how many documents it holds (\(ended(partial)), \(inTarget) there)")
            let wrong = SelfTestBackup.wait(60) { () -> String? in
                do { try await MongoCollectionCopy.dropCreated(b, database: dst, name: "events_partial", uuid: .binary(4, Data(count: 16)), sharing: nil); return nil }
                catch { return error.localizedDescription }
            } ?? nil
            check(wrong != nil && (try? d.collectionInfo(db: dst, name: "events_partial")) != nil,
                  "copy live: a drop with another collection's UUID drops nothing (\(wrong ?? "dropped!"))")
            let right = SelfTestBackup.wait(60) { () -> String? in
                do { try await MongoCollectionCopy.dropCreated(b, database: dst, name: "events_partial", uuid: partial?.createdUUID, sharing: nil); return nil }
                catch { return error.localizedDescription }
            } ?? "timed out"
            check(right == nil && (try? d.collectionInfo(db: dst, name: "events_partial")) == nil,
                  "copy live: Drop removes the partial collection this copy created (\(right ?? "ok"))")

            // The source driver of a copy refuses writes on a live server too.
            let guarded = MongoDriver(config: a)
            try guarded.connect()
            guarded.refusesWrites = true
            let refused = (try? guarded.insert(db: src, coll: "people", docs: [BSONDocument([("_id", .string("nope"))])])) == nil
            let readable = (try? guarded.estimatedCount(db: src, coll: "people")) != nil
            guarded.close()
            check(refused && readable, "copy live: a read-only source driver reads and refuses an insert")

            let after = try state(d, src, originals)
            check(after == before, "copy live: the source collections are exactly as they were (documents, options, indexes)")
        } catch {
            check(false, "copy live: \(error.localizedDescription)")
        }
    }

    /// The first line that differs between a collection's state in the source and in the target, for the message.
    private static func firstDifference(_ coll: String, _ d: MongoDriver) -> String {
        let a = (try? state(d, src, [coll])) ?? [], b = (try? state(d, dst, [coll])) ?? []
        for (x, y) in zip(a, b) where x != y { return "\(String(x.prefix(300))) ≠ \(String(y.prefix(300)))" }
        return "\(a.count) vs \(b.count) lines"
    }

    private static func make(_ d: MongoDriver) throws {
        // Documents first, the validator after: some of them don't pass it (validationLevel moderate leaves them).
        _ = try d.runCommand(BSONDocument([("create", .string("people"))]), db: src)
        func oid(_ n: UInt8) -> BSON { .objectId(ObjectId(raw: [0x65, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, n])) }
        var people: [BSONDocument] = [
            BSONDocument([("_id", oid(1)), ("name", .string("Núria 'la' \"q\" \\ 👋")), ("i32", .int32(-7)), ("i64", .int64(1 << 40)),
                          ("one64", .int64(1)), ("dbl", .double(1.0)), ("negzero", .double(-0.0)), ("nan", .double(.nan)),
                          ("inf", .double(.infinity)), ("dec", .decimal128([0x01, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0x3c, 0x30])),
                          ("when", .datetime(1_709_251_199_123)), ("old", .datetime(-62_135_596_800_000)),
                          ("bin", .binary(0, Data([0, 1, 2, 255]))), ("uuid", .binary(4, Data((0..<16).map { UInt8($0) }))),
                          ("re", .regex("^a.*b$", "imsx")), ("ts", .timestamp(1_700_000_000, 7)), ("min", .minKey), ("max", .maxKey),
                          ("nested", .document(BSONDocument([("arr", .array([.int32(1), .string("two"), .null, .array([]), .document(BSONDocument())]))]))),
                          ("null", .null), ("t", .bool(true)), ("js", .javascript("function () { return 1; }")), ("undef", .undefined),
                          ("line", .string("a\nb\r\nc\u{2028}d\u{0}e")), ("email", .string("n@x.test"))]),
            BSONDocument([("_id", .int32(2)), ("name", .string("second")), ("email", .string("s@x.test"))]),
            BSONDocument([("_id", .string("three")), ("email", .string("no name: the validator refuses it"))]),
            BSONDocument([("_id", .document(BSONDocument([("k", .int32(1)), ("j", .string("x"))]))), ("name", .string("compound id"))]),
            BSONDocument([("_id", .double(4.5)), ("name", .string("double id"))]),
        ]
        for i in 0..<10 { people.append(BSONDocument([("_id", .int64(Int64(100 + i))), ("name", .string("p\(i)")), ("email", .string("p\(i)@x.test"))])) }
        _ = try d.insert(db: src, coll: "people", docs: people)
        _ = try d.runCommand(BSONDocument([("collMod", .string("people")),
                                           ("validator", .document(BSONDocument([("name", .document(BSONDocument([("$exists", .bool(true))])))]))),
                                           ("validationLevel", .string("moderate"))]), db: src)
        try d.createIndex(db: src, coll: "people", keys: BSONDocument([("email", .int32(1))]),
                          options: BSONDocument([("name", .string("email_unique")), ("unique", .bool(true)),
                                                 ("partialFilterExpression", .document(BSONDocument([("email", .document(BSONDocument([("$exists", .bool(true))])))])))]))
        try d.createIndex(db: src, coll: "people", keys: BSONDocument([("name", .string("text"))]),
                          options: BSONDocument([("name", .string("name_text")), ("default_language", .string("spanish"))]))

        _ = try d.runCommand(BSONDocument([("create", .string("a_capped")), ("capped", .bool(true)), ("size", .int64(1 << 20)), ("max", .int32(1000))]), db: src)
        // Inserted out of _id order: a capped copy keeps the insertion order.
        _ = try d.insert(db: src, coll: "a_capped", docs: [5, 1, 9, 3, 7, 0, 2].map { BSONDocument([("_id", .int32(Int32($0))), ("n", .int32(Int32($0)))]) })
        _ = try d.runCommand(BSONDocument([("create", .string("c_collated")),
                                           ("collation", .document(BSONDocument([("locale", .string("es")), ("strength", .int32(2))])))]), db: src)
        _ = try d.insert(db: src, coll: "c_collated", docs: ["Ábaco", "abaco", "Zeta"].enumerated().map { BSONDocument([("_id", .int32(Int32($0.offset))), ("w", .string($0.element))]) })
        try d.createIndex(db: src, coll: "c_collated", keys: BSONDocument([("w", .int32(1))]), options: BSONDocument([("name", .string("w_1"))]))

        _ = try d.runCommand(BSONDocument([("create", .string("ts")),
                                           ("timeseries", .document(BSONDocument([("timeField", .string("at")), ("metaField", .string("m")),
                                                                                  ("granularity", .string("minutes"))])))]), db: src)
        _ = try d.insert(db: src, coll: "ts", docs: (0..<100).map {
            BSONDocument([("_id", .int32(Int32($0))), ("at", .datetime(1_700_000_000_000 + Int64($0) * 60_000)),
                          ("m", .document(BSONDocument([("sensor", .string("s\($0 % 3)"))]))), ("v", .double(Double($0) / 3))])
        })

        var big = Data(count: 5 * 1024 * 1024)
        big.withUnsafeMutableBytes { p in for i in 0..<p.count { p[i] = UInt8(truncatingIfNeeded: i &* 2654435761 >> 13) } }
        _ = try d.insert(db: src, coll: "events", docs: [BSONDocument([("_id", .int32(0)), ("kind", .string("big")), ("blob", .binary(0, big))])])
        var events: [BSONDocument] = []
        for i in 1...30_000 {
            events.append(BSONDocument([("_id", .int32(Int32(i))), ("kind", .string(i % 3 == 0 ? "a" : "b")), ("at", .datetime(1_600_000_000_000 + Int64(i) * 60_000)),
                                        ("n", i % 2 == 0 ? .int64(Int64(i)) : .double(Double(i) / 7)), ("tags", .array([.string("t\(i % 10)")]))]))
            if events.count == 5000 { _ = try d.insertMany(db: src, coll: "events", docs: events); events = [] }
        }
        if !events.isEmpty { _ = try d.insertMany(db: src, coll: "events", docs: events) }
        try d.createIndex(db: src, coll: "events", keys: BSONDocument([("at", .int32(-1)), ("kind", .int32(1))]), options: BSONDocument([("name", .string("at_kind"))]))
        try d.createIndex(db: src, coll: "events", keys: BSONDocument([("at", .int32(1))]),
                          options: BSONDocument([("name", .string("ttl")), ("expireAfterSeconds", .int32(1_000_000_000))]))
        _ = try d.runCommand(BSONDocument([("create", .string("v_recent")), ("viewOn", .string("events")),
                                           ("pipeline", .array([.document(BSONDocument([("$match", .document(BSONDocument([("kind", .string("a"))])))]))]))]), db: src)
    }

    /// Per collection: its type and options, its indexes, and a hash of its documents in natural order (their BSON
    /// bytes, so every type and every _id counts). `renamedFrom` reads a copy's state under its source's name.
    private static func state(_ d: MongoDriver, _ db: String, _ names: [String], renamedFrom: [String: String] = [:]) throws -> [String] {
        var out: [String] = []
        for name in names {
            guard let info = try d.collectionInfo(db: db, name: name) else { out.append("missing \(name)"); continue }
            let shown = renamedFrom[name] ?? name
            out.append("coll \(shown) \(info["type"]?.stringValue ?? "") " + MongoEJSON.compact(info["options"] ?? .null))
            for i in try d.indexes(db: db, coll: name).map(MongoBackup.cleanIndex).sorted(by: { ($0["name"]?.stringValue ?? "") < ($1["name"]?.stringValue ?? "") }) {
                out.append("index \(shown) " + MongoEJSON.compact(i))
            }
            // Each document's bytes hashed, the hashes sorted: the same documents whatever order they are read in
            // (a copy read along _id is in _id order; the source in insertion order). Capped: in natural order.
            var digests: [String] = []
            var batch = try d.openFind(db: db, coll: name, filter: BSONDocument(), projection: nil, sort: nil, batchSize: 2000)
            while true {
                for doc in batch.docs { digests.append(SHA256.hash(data: Data(doc.encode())).map { String(format: "%02x", $0) }.joined()) }
                guard let cur = batch.cursor else { break }
                batch = try d.getMore(cur, batchSize: 2000)
            }
            let capped = info["options"]?.documentValue?["capped"] == .bool(true)
            var h = SHA256()
            for g in capped ? digests : digests.sorted() { h.update(data: Data(g.utf8)) }
            out.append("docs \(shown) \(digests.count) " + h.finalize().map { String(format: "%02x", $0) }.joined())
        }
        return out
    }
}
