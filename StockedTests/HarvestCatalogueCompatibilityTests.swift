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
}
