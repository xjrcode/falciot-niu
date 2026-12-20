import CryptoKit
import FalciotOpenAPI
import Foundation

/// One check per profile, connection and source per run. A failed check is retryable.
actor OpenAPICatalog {
    static let shared = OpenAPICatalog()

    struct Snapshot: Sendable {
        let revision: UUID
        let endpoints: [OpenAPIEndpoint]
        let removed: [OpenAPIEndpoint]
        let modified: [OpenAPIEndpoint]
        let warning: String?
    }

    private var snapshots = [URL: Snapshot]()
    private var pending = [URL: Task<Snapshot, Error>]()

    private func file(_ config: ConnectionConfig) -> URL {
        let source = Data(config.serviceRoot.utf8)
        let hash = SHA256.hash(data: source).map { String(format: "%02x", $0) }.joined()
        return Paths.support.appendingPathComponent("OpenAPI-\(config.id)-\(hash).json")
    }

    func load(_ config: ConnectionConfig, refresh: Bool = false) async throws -> Snapshot {
        if let why = Secrets.unopenedMessage(config) { throw DBError(why) }
        let url = try config.checkedServiceURL()
        let key = file(config)
        if let task = pending[key] { return try await task.value }
        if !refresh, let snapshot = snapshots[key], snapshot.warning == nil { return snapshot }
        let task = Task { try await self.update(config, url: url, file: key) }
        pending[key] = task
        defer { pending[key] = nil }
        return try await task.value
    }

    private func update(_ config: ConnectionConfig, url: URL, file: URL) async throws -> Snapshot {
        let cached = snapshots[file]?.endpoints ?? (try? JSONDecoder().decode([OpenAPIEndpoint].self, from: Data(contentsOf: file)))
        let fresh: [OpenAPIEndpoint]
        do {
            fresh = try await Self.download(url, token: config.password)
        } catch {
            guard let cached else { throw error }
            let fallback = Snapshot(revision: UUID(), endpoints: cached, removed: [], modified: [],
                                    warning: L("Using the last OpenAPI catalog.") + " " + error.localizedDescription)
            snapshots[file] = fallback
            return fallback
        }
        let changes = OpenAPISync.changes(from: cached ?? [], to: fresh)
        let snapshot = Snapshot(revision: UUID(), endpoints: fresh + changes.removed, removed: changes.removed,
                                modified: changes.modified, warning: nil)
        try save(snapshot, file)
        return snapshot
    }

    func removeMissing(_ config: ConnectionConfig, revision: UUID) throws -> Snapshot {
        let key = file(config)
        guard pending[key] == nil, let current = snapshots[key], current.revision == revision else {
            throw DBError(L("The OpenAPI catalog changed. Refresh and try again."))
        }
        let removed = Set(current.removed.map(\.key))
        let result = Snapshot(revision: UUID(), endpoints: current.endpoints.filter { !removed.contains($0.key) },
                              removed: [], modified: [], warning: nil)
        try save(result, key)
        return result
    }

    private func save(_ snapshot: Snapshot, _ file: URL) throws {
        if !ReadOnlyRun.active { try JSONEncoder().encode(snapshot.endpoints).write(to: file, options: .atomic) }
        snapshots[file] = snapshot
    }

    @concurrent private static func download(_ url: URL, token: String) async throws -> [OpenAPIEndpoint] {
        let session = URLSession(configuration: .ephemeral, delegate: BusinessCentralDriver.NoRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        if !token.isEmpty { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        let (bytes, response) = try await session.bytes(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else { throw DBError(OpenAPIService.failure(status, url)) }
        var data = Data()
        for try await byte in bytes {
            guard data.count < OpenAPIParser.catalogLimit else { throw DBError(L("OpenAPI document exceeds 16 MB.")) }
            data.append(byte)
        }
        do { return try OpenAPIParser.catalog(data, url: url) }
        catch { throw DBError(L("Cannot read the OpenAPI or Swagger document.")) }
    }
}
