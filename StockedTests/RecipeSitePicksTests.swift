import Foundation
import XCTest
@testable import Stocked

final class RecipeSitePicksTests: XCTestCase {
  private nonisolated static func fixture(revision: Int = 1, replaceFirstURL: String? = nil,
    duplicateID: Bool = false, duplicateURL: Bool = false) throws -> Data {
    let entries = RecipeSitePicksFeed.publisherHosts.enumerated().flatMap { hostIndex, host in
      (0..<10).map { index in
        let key = hostIndex * 10 + index
        return [
          "id": duplicateID && key == 1 ? "pick-0" : "pick-\(key)",
          "title": "Recipe \(key)", "source": "Publisher \(hostIndex)", "collection": "Dinner",
          "url": key == 0 ? replaceFirstURL ?? "https://\(host)/recipe-0/" :
            duplicateURL && key == 1 ? "https://www.\(host)/recipe-0" : "https://\(host)/recipe-\(index)/"
        ]
      }
    }
    return try JSONSerialization.data(withJSONObject: ["schemaVersion": 1, "revision": revision, "entries": entries])
  }

  func testCompleteCatalogAndPublisherBoundaries() throws {
    XCTAssertEqual(try RecipeSitePicksFeed.decode(Self.fixture()).entries.count, 100)
    for disallowed in [
      "http://delish.com/recipe", "https://delish.com.example.org/recipe", "https://www.usa.gov/recipe",
      "https://user:secret@delish.com/recipe", "https://delish.com:443/recipe",
      "https://delish.com/recipe?a=1", "https://delish.com/recipe#jump"
    ] {
      XCTAssertThrowsError(try RecipeSitePicksFeed.decode(Self.fixture(replaceFirstURL: disallowed)))
    }
    XCTAssertThrowsError(try RecipeSitePicksFeed.decode(Self.fixture(duplicateID: true)))
    XCTAssertThrowsError(try RecipeSitePicksFeed.decode(Self.fixture(duplicateURL: true)))
    XCTAssertThrowsError(try RecipeSitePicksFeed.decode(Data(count: RecipeSitePicksFeed.byteLimit + 1)))
  }

  func testVerifiedSnapshotSupportsOfflineAndRejectsRollback() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: folder) }
    let file = folder.appendingPathComponent("picks.json")
    let latest = try Self.fixture(revision: 3)
    let store = RecipeSitePicksStore(cacheFile: file) { request in
      guard request.httpMethod == "GET", request.url == RecipeSitePicksFeed.endpoint,
        request.value(forHTTPHeaderField: "Cookie") == nil else {
        throw RecipeSitePicksFeed.FeedError.invalidResponse
      }
      return (latest, Self.response())
    }
    let fresh = try await store.refresh()
    XCTAssertEqual(fresh.feed.revision, 3)
    XCTAssertFalse(fresh.servedFromCache)

    let old = try Self.fixture(revision: 2)
    let rollback = RecipeSitePicksStore(cacheFile: file) { _ in (old, Self.response()) }
    let rolled = try await rollback.refresh()
    XCTAssertEqual(rolled.feed, fresh.feed)
    XCTAssertTrue(rolled.servedFromCache)

    let offline = RecipeSitePicksStore(cacheFile: file) { _ in throw URLError(.notConnectedToInternet) }
    let saved = try await offline.refresh()
    XCTAssertEqual(saved.feed.entries.map(\.id), fresh.feed.entries.map(\.id))
    XCTAssertTrue(saved.servedFromCache)
  }

  func testBundledStarterIsAvailableOfflineAndNewerRemoteWins() async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let starter = folder.appendingPathComponent("starter.json")
    let file = folder.appendingPathComponent("cache.json")
    try Self.fixture().write(to: starter)
    let offline = RecipeSitePicksStore(cacheFile: file, starterFile: starter) { _ in
      throw URLError(.notConnectedToInternet)
    }
    let initial = try await offline.refresh()
    XCTAssertEqual(initial.feed.revision, 1)
    XCTAssertTrue(initial.servedFromCache)
    let liveData = try Self.fixture(revision: 4)
    let online = RecipeSitePicksStore(cacheFile: file, starterFile: starter) { _ in
      (liveData, Self.response())
    }
    _ = try await online.refresh()
    let newer = try await offline.refresh()
    XCTAssertEqual(newer.feed.revision, 4)
    XCTAssertTrue(newer.servedFromCache)
  }

  private nonisolated static func response() -> HTTPURLResponse {
    HTTPURLResponse(url: RecipeSitePicksFeed.endpoint, statusCode: 200, httpVersion: nil,
      headerFields: ["Content-Type": "application/json"])!
  }
}
