import Foundation

/// Runs a backup or restore tool as a child that never outlives the app: the same supervisor the SSH tunnel uses
/// (`Niu --ssh-supervise <app pid> -- <tool> …`, see `SSHTunnel`). Standard output is the backup (written to a
/// `BackupSink`) or, for restores, read and shown like standard error; standard input carries the backup file to a
/// restore tool. Every line shown has the secrets taken out. Blocking until the tool ends: call it through
/// `onBlockingThread`, never on the main thread nor on the concurrency pool (`offMain`).
enum ToolRunner {
    struct Result: Sendable {
        var status: Int32
        var cancelled: Bool
        /// The last lines the tool printed, secrets taken out.
        var lastLines: [String]
    }

    /// The environment of the tool: the app's own, without the SSH helper's variables, plus the invocation's.
    static func environment(_ inv: DumpTools.Invocation, base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        for k in [SSHTunnel.askpassSecretVar, SSHTunnel.askpassPassphraseVar, SSHTunnel.askpassAccountVar, "SSH_ASKPASS", "SSH_ASKPASS_REQUIRE",
                  "PGPASSWORD", "PGPASSFILE", "MYSQL_PWD"] {
            env.removeValue(forKey: k)
        }
        for (k, v) in inv.environment { env[k] = v }
        return env
    }

    static func run(_ inv: DumpTools.Invocation, output: BackupSink?, input: URL?, counters: BackupCounters) throws -> Result {
        guard let me = SSHTunnel.selfExecutable else { throw DBError("Can't find the app's own executable") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: me)
        p.arguments = [SSHTunnel.superviseFlag, String(getpid()), "--", inv.executable] + inv.arguments
        p.environment = environment(inv)
        let errPipe = Pipe(), outPipe = Pipe()
        p.standardError = errPipe
        p.standardOutput = outPipe
        let inPipe: Pipe? = input != nil ? Pipe() : nil
        p.standardInput = inPipe ?? FileHandle.nullDevice
        let secrets = inv.secrets
        let lines = LockedValue<[String]>([])
        @Sendable func line(_ s: String) {
            let clean = DumpTools.scrub(s, secrets)
            counters.toolLine(clean)
            lines.update { $0.append(clean); if $0.count > 40 { $0.removeFirst($0.count - 40) } }
        }
        let group = DispatchGroup()
        let failure = LockedValue<String?>(nil)
        // stderr → lines.
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            var reader = LineReader()
            let h = errPipe.fileHandleForReading
            while true {
                let d = h.availableData
                if d.isEmpty { break }
                for l in reader.feed(d) where !l.isEmpty { line(l) }
            }
            for l in reader.finish() where !l.isEmpty { line(l) }
            group.leave()
        }
        // stdout → the backup file, or more lines.
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            let h = outPipe.fileHandleForReading
            var reader = LineReader()
            while true {
                let d = h.availableData
                if d.isEmpty { break }
                if let sink = output {
                    if failure.get() != nil { continue }
                    do {
                        try sink.write(d)
                        let n = sink.fileBytes
                        counters.update { $0.bytes = n }
                    } catch { failure.set(error.localizedDescription) }
                } else {
                    for l in reader.feed(d) where !l.isEmpty { line(l) }
                }
            }
            if output == nil { for l in reader.finish() where !l.isEmpty { line(l) } }
            group.leave()
        }
        do { try p.run() } catch {
            throw DBError(String(format: L("Can't start %@: %@"), (inv.executable as NSString).lastPathComponent, error.localizedDescription))
        }
        // The file → stdin, decompressed when it is gzip.
        if let input, let inPipe {
            group.enter()
            DispatchQueue.global(qos: .userInitiated).async {
                let w = inPipe.fileHandleForWriting
                // A tool that stops reading (it failed) must not kill the app with SIGPIPE: the write fails instead.
                _ = fcntl(w.fileDescriptor, F_SETNOSIGPIPE, 1)
                do {
                    let src = try BackupSource(url: input)
                    var filter = inv.inputFilter
                    counters.update { $0.bytesTotal = src.fileSize }
                    while let block = try src.read() {
                        if counters.isCancelled { break }
                        try w.write(contentsOf: filter?.pass(block) ?? block)
                        let n = src.fileBytesRead
                        counters.update { $0.bytes = n }
                    }
                } catch let e as DBError {
                    failure.set(e.message)   // the file could not be read
                } catch {
                    // The tool closed its input (it failed): its own message says why.
                }
                try? w.close()
                group.leave()
            }
        }
        var cancelled = false
        while p.isRunning {
            if counters.isCancelled && !cancelled {
                cancelled = true
                p.terminate()   // the supervisor ends the tool (SIGTERM, then SIGKILL after 2 s)
            }
            usleep(50_000)
        }
        _ = group.wait(timeout: .now() + 10)
        if let f = failure.get(), !cancelled { line(f) }
        return Result(status: p.terminationStatus, cancelled: cancelled || counters.isCancelled, lastLines: lines.get())
    }
}
