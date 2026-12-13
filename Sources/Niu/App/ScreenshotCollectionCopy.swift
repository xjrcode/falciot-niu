import AppKit

/// Screenshot scenes of Duplicate… and Paste Collection…, with invented names only and nothing run: the sheet's state
/// is set by hand on made-up MongoDB connections over the demo window.
///
/// Views: collection-copy (Paste into a connection tagged Production, the name taken), collection-copy-duplicate,
/// collection-copy-progress, collection-copy-partial (cancelled, Keep or Drop).
extension ScreenshotRunner {
    static let collectionCopyViews: Set<String> = ["collection-copy", "collection-copy-duplicate", "collection-copy-progress",
                                                   "collection-copy-partial"]

    static func collectionCopyScene(app: AppDelegate, view: String) {
        var src = ConnectionConfig()
        src.name = "Botiga"; src.kind = .mongo; src.tag = .staging; src.host = "mongo.botiga.example"; src.port = 27017
        var dst = src
        dst.id = UUID(); dst.name = "Botiga Live"; dst.tag = .production; dst.host = "live.botiga.example"
        let duplicate = view == "collection-copy-duplicate"
        let target = duplicate ? src : dst
        let copied = CopiedCollection(connectionID: src.id, connectionName: src.name, database: "botiga", collection: "comandes")
        let c = CollectionCopyController(mode: duplicate ? .duplicate : .paste, source: copied, sourceConfig: src,
                                         sourceSession: DBSession(config: src), targetConfig: target, targetSession: DBSession(config: target),
                                         targetWorkspace: nil, databases: duplicate ? ["botiga"] : ["botiga", "informes"],
                                         database: "botiga")
        c.screenshot = true
        var f = MongoCollectionCopy.Facts(estimate: 1_284_330, size: 912_680_448, indexes: 4)
        f.options = BSONDocument([("validator", .document(BSONDocument()))])
        c.facts = f
        c.targetNames = duplicate ? ["comandes", "clients", "comandes_copy"] : ["comandes", "clients", "productes"]
        if duplicate { c.name = MongoCollectionCopy.suggestedName(for: "comandes", existing: c.targetNames ?? []) }
        if view == "collection-copy-progress" {
            c.name = "comandes_2026"
            c.step = .running
            c.counters.update {
                $0.phase = L("Copying the documents…")
                $0.rows = 482_000
                $0.rowsEstimate = 1_284_330
                $0.bytes = 342_884_352
            }
        }
        if view == "collection-copy-partial" {
            c.name = "comandes_2026"
            var r = MongoCollectionCopy.Result()
            r.ending = .cancelled
            r.created = true
            r.createdUUID = .binary(4, Data(count: 16))
            r.documents = 482_000
            r.bytes = 342_884_352
            r.seconds = 38.2
            c.step = .done(r)
        }
        app.main.sheet = .collectionCopy(c)
    }
}
