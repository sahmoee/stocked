import Foundation

/// Publisher picks are links, never imported or published recipe records.
nonisolated struct RecipeSitePicksFeed: Decodable, Sendable, Equatable {
  struct Entry: Decodable, Identifiable, Sendable, Equatable {
    let id: String
    let title: String
    let source: String
    let url: URL
    let collection: String
  }

  enum FeedError: Error { case invalidResponse, invalidFeed }
  static let endpoint = URL(string: "https://api.sowensstudios.com/catalog/v1/discovery")!
  static let byteLimit = 128 * 1024
  static let publisherHosts = [
    "grandbaby-cakes.com", "divascancook.com", "africanbites.com", "southernbite.com",
    "recipetineats.com", "budgetbytes.com", "delish.com", "thepioneerwoman.com",
    "onceuponachef.com", "spendwithpennies.com"
  ]

  let schemaVersion: Int
  let revision: Int
  let entries: [Entry]

  static func decode(_ bytes: Data) throws -> Self {
    guard (1...byteLimit).contains(bytes.count) else { throw FeedError.invalidFeed }
    let feed = try JSONDecoder().decode(Self.self, from: bytes)
    var ids = Set<String>()
    var links = Set<String>()
    var publisherCounts = [String: Int]()
    guard feed.schemaVersion == 1, feed.revision > 0, feed.entries.count == 100
    else { throw FeedError.invalidFeed }
    for entry in feed.entries {
      guard validText(entry.id, bytes: 128), validText(entry.title, bytes: 180),
        validText(entry.source, bytes: 100), validText(entry.collection, bytes: 120),
        let parts = URLComponents(url: entry.url, resolvingAgainstBaseURL: false),
        parts.scheme == "https", let rawHost = parts.host?.lowercased(),
        parts.user == nil, parts.password == nil, parts.port == nil,
        parts.query == nil, parts.fragment == nil, parts.path.count > 1,
        entry.url.absoluteString.utf8.count <= 1800
      else { throw FeedError.invalidFeed }
      let host = rawHost.hasPrefix("www.") ? String(rawHost.dropFirst(4)) : rawHost
      let path = parts.percentEncodedPath.hasSuffix("/") ? String(parts.percentEncodedPath.dropLast()) : parts.percentEncodedPath
      guard publisherHosts.contains(host), ids.insert(entry.id).inserted,
        links.insert(host + path).inserted else { throw FeedError.invalidFeed }
      publisherCounts[host, default: 0] += 1
    }
    guard publisherCounts.count == publisherHosts.count,
      publisherCounts.values.allSatisfy({ $0 == 10 }) else { throw FeedError.invalidFeed }
    return feed
  }

  private static func validText(_ value: String, bytes: Int) -> Bool {
    !value.isEmpty && value.utf8.count <= bytes
      && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
      && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
  }
}

actor RecipeSitePicksStore {
  struct Snapshot: Sendable {
    let feed: RecipeSitePicksFeed
    let servedFromCache: Bool
  }

  typealias Load = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
  private let cacheFile: URL?
  private let starterFile: URL?
  private let load: Load

  init(cacheFile: URL? = nil, starterFile: URL? = nil,
    load: @escaping Load = RecipeSitePicksStore.loadBounded) {
    self.cacheFile = cacheFile
    self.starterFile = starterFile
    self.load = load
  }

  static func applicationStore() -> Self {
    let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
    return Self(cacheFile: root?.appendingPathComponent("Stocked/recipe-site-picks-v1.json"),
      starterFile: Bundle.main.url(forResource: "StockedRecipeDiscoveryStarter", withExtension: "json"))
  }

  func cached() -> RecipeSitePicksFeed? {
    let persisted = read(cacheFile)
    let starter = read(starterFile)
    if let persisted, persisted.revision >= (starter?.revision ?? 0) { return persisted }
    return starter
  }

  private func read(_ file: URL?) -> RecipeSitePicksFeed? {
    guard let file,
      let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
      (1...RecipeSitePicksFeed.byteLimit).contains(size),
      let data = try? Data(contentsOf: file) else { return nil }
    return try? RecipeSitePicksFeed.decode(data)
  }

  func refresh() async throws -> Snapshot {
    var request = URLRequest(url: RecipeSitePicksFeed.endpoint, cachePolicy: .reloadIgnoringLocalCacheData,
      timeoutInterval: 12)
    request.httpMethod = "GET"
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    do {
      let (data, response) = try await load(request)
      try Task.checkCancellation()
      guard response.url == request.url, response.statusCode == 200,
        response.mimeType == "application/json" else { throw RecipeSitePicksFeed.FeedError.invalidResponse }
      let feed = try RecipeSitePicksFeed.decode(data)
      if let old = cached(), feed.revision < old.revision ||
        (feed.revision == old.revision && feed != old) {
        return Snapshot(feed: old, servedFromCache: true)
      }
      if let cacheFile {
        try? FileManager.default.createDirectory(at: cacheFile.deletingLastPathComponent(),
          withIntermediateDirectories: true)
        try? data.write(to: cacheFile, options: .atomic)
      }
      return Snapshot(feed: feed, servedFromCache: false)
    } catch {
      try Task.checkCancellation()
      if let feed = cached() { return Snapshot(feed: feed, servedFromCache: true) }
      throw error
    }
  }

  private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
      completionHandler(nil)
    }
  }

  nonisolated private static func loadBounded(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let config = URLSessionConfiguration.ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
    defer { session.invalidateAndCancel() }
    let (bytes, response) = try await session.bytes(for: request)
    guard let http = response as? HTTPURLResponse, http.statusCode == 200,
      response.expectedContentLength <= Int64(RecipeSitePicksFeed.byteLimit)
    else { throw RecipeSitePicksFeed.FeedError.invalidResponse }
    var data = Data()
    for try await byte in bytes {
      guard data.count < RecipeSitePicksFeed.byteLimit else { throw RecipeSitePicksFeed.FeedError.invalidFeed }
      data.append(byte)
    }
    return (data, http)
  }
}
