import Foundation

/// Staged public-read cache. This actor is not started by the shipped app.
actor UnifiedCatalogSync {
    enum FetchResult: Sendable {
        case page(Data, etag: String?)
        case notModified
    }
    typealias Fetch = @Sendable (Int, Int, String?) async throws -> FetchResult
    enum SyncError: Error { case invalidStore, invalidRevalidation, storageLimit }
    private struct Snapshot: Codable, Sendable {
        let version: Int
        var cache: UnifiedCatalogFeed.Cache
        var etag: String?
    }
    private static let sizeLimit = 128 * 1024 * 1024
    private let file: URL
    private let fetch: Fetch
    private var state: Snapshot
    private var inFlight = false

    init(file: URL, fetch: @escaping Fetch) throws {
        self.file = file
        self.fetch = fetch
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            guard let count = attributes[.size] as? NSNumber,
                  count.int64Value <= Self.sizeLimit else { throw SyncError.storageLimit }
            let snapshot = try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file))
            guard snapshot.version == 1, snapshot.cache.revision >= 0 else { throw SyncError.invalidStore }
            state = snapshot
        } catch let error as NSError where error.domain == NSCocoaErrorDomain &&
            (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) {
            state = Snapshot(version: 1, cache: .init(), etag: nil)
        }
    }

    func cached() -> UnifiedCatalogFeed.Cache { state.cache }

    /// If a page, disk write, or cancellation fails, the previous usable
    /// snapshot stays intact. Each request and sync pass is bounded.
    @discardableResult
    func refresh() async throws -> UnifiedCatalogFeed.Cache {
        guard !inFlight else { return state.cache }
        inFlight = true
        defer { inFlight = false }
        var pending = state
        let limit = 50
        for _ in 0..<8 {
            let after = pending.cache.revision
            switch try await fetch(after, limit, pending.etag) {
            case .notModified:
                guard pending.etag != nil else { throw SyncError.invalidRevalidation }
                return state.cache
            case .page(let data, let tag):
                guard data.count <= UnifiedCatalogFeed.maxPageBytes else { throw SyncError.storageLimit }
                let page = try JSONDecoder().decode(UnifiedCatalogFeed.Page.self, from: data)
                _ = try pending.cache.apply(data, requestedAfter: after, limit: limit)
                // An ETag belongs to the requested cursor, not the next cursor.
                pending.etag = after == pending.cache.revision ? tag : nil
                if !page.hasMore {
                    try store(pending)
                    return state.cache
                }
            }
        }
        try store(pending)
        return state.cache
    }

    private func store(_ pending: Snapshot) throws {
        try Task.checkCancellation()
        guard pending.cache.revision != state.cache.revision || pending.etag != state.etag else { return }
        let data = try JSONEncoder().encode(pending)
        guard data.count <= Self.sizeLimit else { throw SyncError.storageLimit }
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file, options: .atomic)
        state = pending
    }
}
