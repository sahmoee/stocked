import Foundation

nonisolated struct RecipeContributionTransport: Sendable {
    enum ClientError: Error { case disabled, signInRequired, response, http(Int), invalidPayload }
    enum Status: String, Decodable, Sendable { case pending, published, rejected, withdrawn }
    struct Receipt: Decodable, Sendable { let submissionId: UUID; let status: Status }
    struct Session: Sendable { fileprivate let token: String; let subject: String; fileprivate let expiry: Date }
    private struct Exchange: Decodable { let session: String }
    private struct Claims: Decodable { let sub: String; let guest: Bool; let exp: Double }
    private struct AppleIdentity: Encodable { let identityToken: String }
    typealias Load = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    private let enabled: Bool
    private let appKey: String
    private let load: Load
    private static let origin = URL(string: "https://api.sowensstudios.com")!

    init(enabled: Bool, appKey: String, load: @escaping Load = { try await Self.loadBounded($0) }) {
        self.enabled = enabled; self.appKey = appKey; self.load = load
    }

    func authenticate(appleIdentity: String, expectedSubject: String) async throws -> Session {
        guard !expectedSubject.isEmpty, expectedSubject != "guest", !appleIdentity.isEmpty,
              appleIdentity.utf8.count <= 16_384 else { throw ClientError.signInRequired }
        let body = try JSONEncoder().encode(AppleIdentity(identityToken: appleIdentity))
        let response: Exchange = try await request("/session/apple", method: "POST", body: body, good: [200])
        // The fixed HTTPS server verifies Apple identity and signs this token; claims here are
        // an extra fail-closed client guard, not a replacement for server signature checking.
        let pieces = response.session.split(separator: ".", omittingEmptySubsequences: false)
        guard response.session.utf8.count <= 4096, pieces.count == 3,
              pieces.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy {
                  (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95
              }}), let payload = Self.unbase64(String(pieces[1])),
              let claims = try? JSONDecoder().decode(Claims.self, from: payload),
              claims.sub == expectedSubject, claims.guest == false,
              claims.exp.isFinite, claims.exp > Date().timeIntervalSince1970 else { throw ClientError.signInRequired }
        return .init(token: response.session, subject: claims.sub, expiry: Date(timeIntervalSince1970: claims.exp))
    }

    func submit(_ draft: RecipeContributionPolicy.Payload, idempotencyKey: UUID, session: Session) async throws -> Receipt {
        let body = try JSONEncoder().encode(draft)
        guard body.count <= 32 * 1024 else { throw ClientError.invalidPayload }
        return try await request("/recipes/contributions", method: "POST", body: body,
                                 session: session, idempotencyKey: idempotencyKey, good: [200, 202])
    }

    func status(_ id: UUID, session: Session) async throws -> Receipt {
        try await tracking(id, method: "GET", session: session)
    }

    func withdraw(_ id: UUID, session: Session) async throws -> Receipt {
        let result = try await tracking(id, method: "DELETE", session: session)
        guard result.status == .withdrawn else { throw ClientError.response }
        return result
    }

    private func tracking(_ id: UUID, method: String, session: Session) async throws -> Receipt {
        let result: Receipt = try await request("/recipes/contributions/" + id.uuidString.lowercased(),
                                                method: method, session: session, good: [200])
        guard result.submissionId == id else { throw ClientError.response }
        return result
    }

    private func request<T: Decodable>(_ path: String, method: String, body: Data? = nil,
        session: Session? = nil, idempotencyKey: UUID? = nil, good: Set<Int>) async throws -> T {
        guard enabled else { throw ClientError.disabled }
        if let session, session.expiry <= .now { throw ClientError.signInRequired }
        let url = Self.origin.appendingPathComponent(String(path.dropFirst()))
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if !appKey.isEmpty { req.setValue(appKey, forHTTPHeaderField: "X-Stocked-Key") }
        if let session { req.setValue(session.token, forHTTPHeaderField: "X-Stocked-Session") }
        if let idempotencyKey { req.setValue(idempotencyKey.uuidString.lowercased(), forHTTPHeaderField: "Idempotency-Key") }
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        let (data, http) = try await load(req)
        guard http.url == url, data.count <= 16_384 else { throw ClientError.response }
        guard good.contains(http.statusCode) else { throw ClientError.http(http.statusCode) }
        guard http.mimeType == "application/json" else { throw ClientError.response }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func unbase64(_ value: String) -> Data? {
        let b64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        return Data(base64Encoded: b64 + String(repeating:"=", count:(4 - b64.count % 4) % 4))
    }

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static func loadBounded(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse, response.expectedContentLength <= 16_384 else { throw ClientError.response }
        var data = Data()
        for try await byte in bytes {
            guard data.count < 16_384 else { throw ClientError.response }
            data.append(byte)
        }
        return (data, http)
    }
}
