import Foundation
import XCTest
@testable import Stocked

final class HarvestCatalogueCompatibilityTests: XCTestCase {
    private let worker = "https://worker.example.test"

    func testApprovedRouteUsesNoBundledKeyAndPreservesOpaqueCursor() throws {
        let origin = try XCTUnwrap(URL(string: worker))
        let cursor = "T +=?/cursor"
        let request = try XCTUnwrap(HarvestCatalogueRequest.make(
            origin: origin, legacyBase: origin, mode: .approved, cursor: cursor, legacyKey: "synthetic-not-a-secret"
        ))
        let url = try XCTUnwrap(request.url)
        XCTAssertEqual(url.path, "/stocked/harvest/approved-recipes")
        XCTAssertNil(request.value(forHTTPHeaderField: "X-Stocked-Key"))
        XCTAssertEqual(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems, [
            URLQueryItem(name: "pageSize", value: "100"), URLQueryItem(name: "cursor", value: cursor)
        ])
        XCTAssertNil(HarvestCatalogueRequest.make(
            origin: origin, legacyBase: origin, mode: .legacy, cursor: nil, legacyKey: nil
        ))
        let legacyRequest = try XCTUnwrap(HarvestCatalogueRequest.make(
            origin: origin, legacyBase: origin, mode: .legacy, cursor: nil, legacyKey: "synthetic-not-a-secret"
        ))
        XCTAssertEqual(legacyRequest.url?.path, "/harvest/recipes")
        XCTAssertEqual(legacyRequest.value(forHTTPHeaderField: "X-Stocked-Key"), "synthetic-not-a-secret")
    }

    func testApprovedMacRecipeRetainsDistinctTimesAndAllCategoriesInFinder() throws {
        let json = """
        {"complete":false,"nextCursor":"next-page","recipes":[{
          "id":"fixture-stew","title":"Fixture stew","sourceURL":"https://publisher.example.test/stew",
          "image":"/harvest/img/fixture-stew.jpg","ingredients":[{"name":"beans","amount":"1 cup"}],
          "instructions":["Simmer the beans."],"tags":[" Lunch ","lunch"],"categories":["","Dinner"," One Pot "],
          "cuisine":"Caribbean","prepTime":"10 min","cookTime":"30 min","totalTime":"55 min"
        }]}
        """
        let (imports, next) = try HarvestCataloguePage.decode(Data(json.utf8), workerBase: worker, cursor: nil)
        XCTAssertEqual(next, "next-page")
        let entry = try XCTUnwrap(imports.first?.entry)
        XCTAssertEqual(entry.prepTime, "10 min")
        XCTAssertEqual(entry.cookTime, "30 min")
        XCTAssertEqual(entry.totalTime, "55 min")
        XCTAssertEqual(entry.category, "Dinner")
        XCTAssertEqual(entry.tags, ["Lunch", "Dinner", "One Pot", "Caribbean"])
        XCTAssertTrue(entry.searchIndex.contains("one pot"))
        XCTAssertEqual(entry.ingredients, ["1 cup beans"])
        XCTAssertEqual(entry.imageURL, worker + "/harvest/img/fixture-stew.jpg")
        let repeated = try HarvestCataloguePage.decode(Data(json.utf8), workerBase: worker, cursor: nil)
        // Exercise the same record/filters Recipe Finder uses for its durable catalogue pages.
        var filters = FinderFilters()
        filters.query = "one pot"
        filters[.meal] = [.dinner]
        let record = FinderData.record(FinderData.recipe(entry), entry: entry, history: [], inventory: [], filters: filters)
        XCTAssertTrue(FinderQuery.matches(record, filters: filters))
        XCTAssertEqual(record.totalMinutes, 55)
        XCTAssertEqual(repeated.0.first?.entry.id, entry.id)
    }

    @MainActor
    func testApprovedMacRecipeFlowsFromDurableCatalogueIntoFinderWithoutHousehold() async throws {
        guard StockedOfflineFixtureMode.enabled else {
            throw XCTSkip("Use a disposable simulator with STOCKED_OFFLINE_CATALOGUE_TEST=1.")
        }
        let preferences = UserDefaults.standard
        XCTAssertTrue((preferences.string(forKey: DBKey.householdCode.rawValue) ?? "").isEmpty)
        XCTAssertTrue((preferences.string(forKey: DBKey.appleUserID.rawValue) ?? "").isEmpty)
        let json = """
        {"complete":true,"recipes":[{
          "id":"stocked-qaf673ba","title":"Fixture bean stew","sourceURL":"https://publisher.example.test/stocked-qaf673ba",
          "image":"/harvest/approved-img/stocked-qaf673ba.jpg",
          "ingredients":[{"name":"beans","amount":"1 cup"},{"name":"water","amount":"2 cups"},{"name":"onion","amount":"1"}],
          "instructions":["Simmer the beans."],"tags":["stocked-qaf673ba"],"categories":["Dinner","One Pot"],
          "prepTime":"10 min","cookTime":"30 min","totalTime":"55 min"
        }]}
        """
        let (imports, next) = try HarvestCataloguePage.decode(Data(json.utf8), workerBase: worker, cursor: nil)
        XCTAssertNil(next)
        let entry = try XCTUnwrap(imports.first?.entry)
        try await RecipeDatabaseManager.shared.ingestCataloguePage([entry])
        var filters = FinderFilters()
        filters.query = "stocked-qaf673ba one pot"
        filters[.meal] = [.dinner]
        let found = try await FinderService.query(
            filters: filters, saved: [], history: [], inventory: [], allergens: [], limit: 10
        )
        XCTAssertEqual(found.count, 1)
        let hit = try XCTUnwrap(found.hits.first)
        XCTAssertEqual(hit.recipe.id, entry.id)
        XCTAssertEqual(hit.record.totalMinutes, 55)
        XCTAssertEqual(hit.databaseEntry?.prepTime, "10 min")
        XCTAssertEqual(hit.databaseEntry?.cookTime, "30 min")
    }

    func testLegacyAndTotalOnlyPayloadsDoNotInventDurations() throws {
        let json = """
        {"complete":true,"recipes":[
          {"id":"legacy","title":"Legacy stew","instructions":["Simmer."],
           "image":"/harvest/img/legacy.jpg","cookTime":"30 min"},
          {"id":"total-only","title":"Total only stew","instructions":["Simmer."],
           "image":"/harvest/img/total-only.jpg","totalTime":"50 min"},
          {"id":"missing-art","title":"Missing artwork","instructions":["Simmer."],"totalTime":"50 min"}
        ]}
        """
        let (imports, next) = try HarvestCataloguePage.decode(Data(json.utf8), workerBase: worker, cursor: nil)
        XCTAssertNil(next)
        XCTAssertEqual(imports.count, 2)
        XCTAssertEqual(imports.map { $0.entry.cookTime }, ["30 min", ""])
        XCTAssertEqual(imports.map { $0.entry.totalTime }, ["", "50 min"])
    }

    func testOnlyExplicitManagedWithdrawalsCanDeleteOriginScopedPublicRows() async throws {
        let id = String(repeating: "a", count: 64)
        let otherID = String(repeating: "b", count: 64)
        let digest = String(repeating: "c", count: 64)
        let original = ManagedStockedCatalogue.photoPrefix + id + "/" + digest + ".jpg"
        let otherArt = ManagedStockedCatalogue.photoPrefix + otherID + "/" + digest + ".jpg"
        let foreignCopy = "https://third-party.example.test/stocked/harvest/approved-photo/" + id + "/" + digest + ".jpg"
        let json = """
        {"version":2,"catalogueKind":"managed-v1","complete":true,"recipes":[],
        "withdrawnRecipeIDs":["\(id)"]}
        """
        let managed = try HarvestCataloguePage.decodeWithWithdrawals(Data(json.utf8), workerBase: worker, cursor: nil, allowManaged: true)
        XCTAssertEqual(managed.2, [id])
        XCTAssertTrue(managed.3)
        let legacy = try HarvestCataloguePage.decodeWithWithdrawals(Data(json.utf8), workerBase: worker, cursor: nil, allowManaged: false)
        XCTAssertTrue(legacy.2.isEmpty)
        let malformed = json.replacingOccurrences(of: id, with: "%wildcard")
        XCTAssertThrowsError(try HarvestCataloguePage.decodeWithWithdrawals(Data(malformed.utf8), workerBase: worker, cursor: nil, allowManaged: true))
        let absent = json.replacingOccurrences(of: #""catalogueKind":"managed-v1","#, with: "")
        XCTAssertTrue(try HarvestCataloguePage.decodeWithWithdrawals(Data(absent.utf8), workerBase: worker, cursor: nil, allowManaged: true).2.isEmpty)

        let rows = """
        {"complete":true,"recipes":[
          {"id":"\(id)","title":"Fixture stew","sourceURL":"https://recipe.example.test/managed","imageURL":"\(original)","instructions":["Mix."]},
          {"id":"\(otherID)","title":"Other stew","sourceURL":"https://recipe.example.test/other","imageURL":"\(otherArt)","instructions":["Mix."]},
          {"id":"private-like","title":"Fixture stew","sourceURL":"https://recipe.example.test/legacy","imageURL":"\(foreignCopy)","instructions":["Mix."]}
        ]}
        """
        let (before, _) = try HarvestCataloguePage.decode(Data(rows.utf8), workerBase: worker, cursor: nil)
        XCTAssertEqual(before.count, 3)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let lab = GrowthDatabase(directory: folder)
        try await lab.storeRecipePage(before.map(\.entry))
        try await lab.storeRecipePage([], withdrawingManaged: legacy.2)
        let initialCount = await lab.recipePageCount()
        XCTAssertEqual(initialCount, 3)
        try await lab.storeRecipePage([], withdrawingManaged: managed.2)
        let remaining = try await lab.recipePage(after: 0)
        XCTAssertEqual(Set(remaining.entries.map(\.sourceURL)), ["https://recipe.example.test/other", "https://recipe.example.test/legacy"])
    }
}
