import Foundation

nonisolated struct UnifiedCatalogTransport: Sendable {
    enum TransportError: Error { case configuration, invalidResponse, oversized, httpStatus(Int) }
    typealias Load = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let endpoint: URL
    private let load: Load

    init(endpoint: URL, load: @escaping Load = { try await UnifiedCatalogTransport.loadBounded($0) }) throws {
        guard let parts = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
            parts.scheme == "https", let host = parts.host, !host.isEmpty,
            parts.user == nil, parts.password == nil, parts.query == nil, parts.fragment == nil,
            parts.path == UnifiedCatalogFeed.path || parts.path == "/stocked" + UnifiedCatalogFeed.path
        else { throw TransportError.configuration }
        self.endpoint = endpoint
        self.load = load
    }

    func changes(after: Int, limit: Int, etag: String?) async throws -> UnifiedCatalogSync.FetchResult {
        guard after >= 0, (1...UnifiedCatalogFeed.maxPageLimit).contains(limit),
            var url = URLComponents(url: endpoint, resolvingAgainstBaseURL: false) else { throw TransportError.configuration }
        url.queryItems = [.init(name: "after", value: String(after)), .init(name: "limit", value: String(limit))]
        guard let resolved = url.url else { throw TransportError.configuration }
        var request = URLRequest(url: resolved, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let etag, Self.validTag(etag) { request.setValue(etag, forHTTPHeaderField: "If-None-Match") }
        let (data, response) = try await load(request)
        guard response.url == resolved else { throw TransportError.invalidResponse }
        if response.statusCode == 304, request.value(forHTTPHeaderField: "If-None-Match") != nil { return .notModified }
        guard response.statusCode == 200 else { throw TransportError.httpStatus(response.statusCode) }
        guard response.mimeType == "application/json" else { throw TransportError.invalidResponse }
        guard data.count <= UnifiedCatalogFeed.maxPageBytes else { throw TransportError.oversized }
        let tag = response.value(forHTTPHeaderField: "ETag").flatMap { Self.validTag($0) ? $0 : nil }
        return .page(data, etag: tag)
    }

    private static func validTag(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 256 && value.utf8.allSatisfy { (32...126).contains($0) }
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    static func loadBounded(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw TransportError.invalidResponse }
        guard http.statusCode == 200 else { return (Data(), http) }
        let max = UnifiedCatalogFeed.maxPageBytes
        guard response.expectedContentLength <= Int64(max) else { throw TransportError.oversized }
        var data = Data()
        if response.expectedContentLength > 0 { data.reserveCapacity(Int(response.expectedContentLength)) }
        for try await byte in bytes {
            guard data.count < max else { throw TransportError.oversized }
            data.append(byte)
        }
        return (data, http)
    }
}
