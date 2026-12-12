import AppKit

/// Screenshot scenes of Back Up… and Restore…, with invented names only and nothing run: the sheet's state is set by
/// hand on a made-up PostgreSQL connection (“Botiga”) over the demo window.
///
/// Views: backup (both engines, pg_dump not found), backup-restore (a non-empty database, objects that collide),
/// backup-confirm (the question before restoring into it), backup-progress, backup-done.
extension ScreenshotRunner {
    static let backupViews: Set<String> = ["backup", "backup-restore", "backup-confirm", "backup-progress", "backup-done"]

    static func backupScene(app: AppDelegate, view: String) {
        var c = ConnectionConfig()
        c.name = "Botiga"
        c.kind = .postgres
        c.tag = .staging
        c.host = "db.botiga.example"
        c.port = 5432
        c.user = "app"
        c.database = "botiga"
        let restore = view == "backup-restore" || view == "backup-confirm"
        let b = BackupController(mode: restore ? .restore : .backup, config: c, databases: ["botiga", "botiga_proves", "informes"],
                                 database: restore ? "botiga_proves" : "botiga", toolFolder: "", workspace: nil)
        b.screenshot = true
        b.toolsSearched = true
        b.serverMajor = 18
        if restore {
            b.file = URL(fileURLWithPath: "/Volumes/Demo/Documents/Botiga-botiga-20261208-0930.sql.gz")
            b.fileKind = .niuSQL(dialect: "postgres")
            b.fileSize = 48_213_504
            var objects = DumpObjects()
            objects.tables = ["public.clients", "public.comandes", "public.linies_comanda", "public.productes", "public.magatzems", "public.proveidors"]
            objects.views = ["public.vendes_mensuals", "public.estoc_baix"]
            objects.functions = ["public.total_comanda(integer)"]
            objects.types = ["public.estat_comanda"]
            b.header = BackupHeader(source: ["database": "botiga", "server": "PostgreSQL 18.1", "connection": "Botiga",
                                             "created": "2026-12-08T08:30:00Z"],
                                    objects: objects, notCarried: [])
            b.inspection = BackupInspect.Target(tables: 9, views: 2, others: 3,
                                                names: ["public.clients", "public.comandes", "public.productes", "public.vendes_mensuals", "public.informe_antic"])
            b.askConfirmation = view == "backup-confirm"
        }
        if view == "backup-progress" {
            b.step = .running
            b.target = URL(fileURLWithPath: "/Volumes/Demo/Documents/Botiga-botiga-20261208-0930.sql.gz")
            b.counters.update {
                $0.phase = L("Writing the rows…")
                $0.item = "public.linies_comanda"
                $0.rows = 312_480
                $0.rowsEstimate = 540_000
                $0.itemsDone = 4
                $0.itemsTotal = 11
                $0.bytes = 18_874_368
            }
        }
        if view == "backup-done" {
            b.target = URL(fileURLWithPath: "/Volumes/Demo/Documents/Botiga-botiga-20261208-0930.sql.gz")
            var r = JobResult()
            r.report.tables = 11; r.report.rows = 540_212; r.report.views = 2; r.report.functions = 3; r.report.triggers = 2; r.report.sequences = 4
            r.report.notCarried = ["2 " + L("row-level security policies"), "5 " + L("tables and views with granted privileges")]
            r.fileBytes = 48_213_504
            r.seconds = 41.3
            b.step = .done(r)
        }
        app.main.sheet = .backup(b)
    }
}
