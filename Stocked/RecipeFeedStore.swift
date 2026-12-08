// RecipeFeedStore.swift — explicit RSS/Atom subscriptions with MANUAL refresh and cached previews.
//
// Local-only (not synced, not in backups). Nothing runs in the background: a feed is fetched only
// when the user adds it or taps refresh. Fetches are HTTPS-only, ephemeral (no cookies or stored
// credentials), size-capped, and every redirect is re-validated. This validates URLs and redirects; it
// is not a DNS firewall. Entries are previews: saving a recipe is a separate, explicit import.
import Foundation

nonisolated struct FeedSubscription: Codable, Equatable, Identifiable, Sendable {
    var id = UUID()
    var url: String
    var title: String
    var addedAt = Date()
    var lastFetched: Date?
}

nonisolated private final class FeedRedirectGuard: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var hops = 0
    private(set) var exceeded = false
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        lock.lock(); hops += 1; let n = hops; lock.unlock()
        guard n <= 3 else { lock.lock(); exceeded = true; lock.unlock(); completionHandler(nil); return }
        guard let url = request.url, let safe = RecipeFeedParser.publicHTTPSLink(url.absoluteString), let target = URL(string: safe) else {
            completionHandler(nil); return
        }
        var next = request; next.url = target
        next.httpShouldHandleCookies = false
        completionHandler(next)
    }
}

nonisolated enum RecipeFeedFetcher {
    static func fetch(_ urlText: String) async throws -> (title: String, entries: [FeedEntry]) {
        guard let safe = RecipeFeedParser.publicHTTPSLink(urlText), let url = URL(string: safe) else { throw RecipeFeedError.badURL }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false; config.httpCookieAcceptPolicy = .never
        config.urlCredentialStorage = nil; config.urlCache = nil
        config.timeoutIntervalForRequest = 12; config.timeoutIntervalForResource = 20
        let guardDelegate = FeedRedirectGuard()
        let session = URLSession(configuration: config, delegate: guardDelegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        var request = URLRequest(url: url)
        request.setValue("application/rss+xml, application/atom+xml, application/xml;q=0.9", forHTTPHeaderField: "Accept")
        request.httpShouldHandleCookies = false
        do {
            let (bytes, response) = try await session.bytes(for: request)
            defer { bytes.task.cancel() }
            guard let http = response as? HTTPURLResponse, let final = response.url,
                  RecipeFeedParser.publicHTTPSLink(final.absoluteString) != nil else {
                throw guardDelegate.exceeded ? RecipeFeedError.tooManyRedirects : RecipeFeedError.badURL
            }
            guard (200..<300).contains(http.statusCode) else { throw RecipeFeedError.http(http.statusCode) }
            guard RecipeFeedParser.contentTypeAllowed(response.mimeType) else { throw RecipeFeedError.badContentType }
            if response.expectedContentLength > Int64(RecipeFeedParser.maxBytes) { throw RecipeFeedError.tooLarge }
            var data = Data(); data.reserveCapacity(64 * 1024)
            for try await byte in bytes {
                if data.count % 16384 == 0 { try Task.checkCancellation() }
                guard data.count < RecipeFeedParser.maxBytes else { throw RecipeFeedError.tooLarge }
                data.append(byte)
            }
            return try RecipeFeedParser.parse(data)
        } catch let e as RecipeFeedError { throw e }
        catch is CancellationError { throw CancellationError() }
        catch let e as URLError {
            if guardDelegate.exceeded { throw RecipeFeedError.tooManyRedirects }
            switch e.code {
            case .notConnectedToInternet, .networkConnectionLost, .timedOut, .dataNotAllowed: throw RecipeFeedError.offline
            case .badURL, .unsupportedURL, .cancelled: throw RecipeFeedError.badURL
            default: throw RecipeFeedError.other
            }
        }
    }
}

@MainActor
@Observable
final class RecipeFeedStore {
    static let shared = RecipeFeedStore()
    static let maxSubscriptions = 20
    private let subsKey = "stocked.recipeFeeds.subs.v1", cacheKey = "stocked.recipeFeeds.cache.v1"
    private(set) var subscriptions: [FeedSubscription] = []
    private(set) var cache: [UUID: [FeedEntry]] = [:]
    private(set) var busy: Set<UUID> = []
    private(set) var errors: [UUID: String] = [:]

    private init() {
        subscriptions = LocalDatabase.shared.loadArray(FeedSubscription.self, key: subsKey) ?? []
        if let raw = LocalDatabase.shared.load([String: [FeedEntry]].self, key: cacheKey) {
            cache = Dictionary(uniqueKeysWithValues: raw.compactMap { k, v in UUID(uuidString: k).map { ($0, v) } })
        }
    }

    private func persist() {
        LocalDatabase.shared.save(subscriptions, key: subsKey)
        LocalDatabase.shared.save(Dictionary(uniqueKeysWithValues: cache.map { ($0.key.uuidString, $0.value) }), key: cacheKey)
    }

    static func message(for error: Error) -> String {
        switch error as? RecipeFeedError {
        case .badURL?: return "That isn't a public HTTPS feed address."
        case .offline?: return "You're offline. Reconnect, then refresh."
        case .tooLarge?: return "That feed is too large to read safely."
        case .notXML?, .notAFeed?: return "That address didn't return an RSS or Atom feed."
        case .unsafeDocument?: return "That feed uses features Stocked doesn't read for safety."
        case .badContentType?: return "That address returned a web page or file, not a feed."
        case .http(let code)?: return "The site answered with an error (\(code)). Try again later."
        case .tooManyRedirects?: return "That address redirected too many times."
        default: return "Couldn't read that feed. Saved recipes are unchanged."
        }
    }

    /// Validates by fetching once; only a readable feed becomes a subscription.
    func subscribe(_ urlText: String) async throws {
        guard subscriptions.count < Self.maxSubscriptions else { throw RecipeFeedError.other }
        guard let safe = RecipeFeedParser.publicHTTPSLink(urlText) else { throw RecipeFeedError.badURL }
        guard !subscriptions.contains(where: { $0.url == safe }) else { return }
        let result = try await RecipeFeedFetcher.fetch(safe)
        let sub = FeedSubscription(url: safe, title: result.title.isEmpty ? (URL(string: safe)?.host ?? "Feed") : result.title,
                                   lastFetched: Date())
        subscriptions.append(sub); cache[sub.id] = result.entries; persist()
    }

    func refresh(_ sub: FeedSubscription) async {
        guard !busy.contains(sub.id) else { return }
        busy.insert(sub.id); errors[sub.id] = nil
        defer { busy.remove(sub.id) }
        do {
            let result = try await RecipeFeedFetcher.fetch(sub.url)
            guard let i = subscriptions.firstIndex(where: { $0.id == sub.id }) else { return }   // removed meanwhile
            subscriptions[i].lastFetched = Date()
            if !result.title.isEmpty { subscriptions[i].title = result.title }
            cache[sub.id] = result.entries; persist()
        } catch is CancellationError { return }
        catch { errors[sub.id] = Self.message(for: error) }    // keep the last good cached preview
    }

    func refreshAll() async { for sub in subscriptions { await refresh(sub) } }

    func unsubscribe(_ sub: FeedSubscription) {
        let entries = cache[sub.id]
        subscriptions.removeAll { $0.id == sub.id }; cache[sub.id] = nil; persist()
        ToastCenter.shared.undo("Unsubscribed from \(sub.title)", title: "Restore") { [weak self] in
            guard let self else { return }
            self.subscriptions.append(sub); self.cache[sub.id] = entries; self.persist()
        }
    }
}
