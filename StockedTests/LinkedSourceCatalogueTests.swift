import Foundation
import XCTest
@testable import Stocked

/// iOS integration of linked source completion. Synthetic fixtures only; no network.
final class LinkedSourceCatalogueTests: XCTestCase {
    typealias F = LinkedSourceCompletionTests
    private var folder: URL!

    override func setUp() {
        super.setUp()
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("linked-app-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: folder)
        super.tearDown()
    }

    @MainActor
    func testSearchShowsOnlyCompletedRecipesAndCompletesAtMostTwo() async throws {
        let rows = (1...4).map { n -> String in
            let url = "https://www.foodnetwork.com/recipes/rolls-\(n)"
            return F.row(id: LinkedSourcePolicy.canonicalKey(url)!, source: url)
        }
        let store = try await F.store(rows, in: folder)
        let fake = F.FakePublisher()
        for n in 1...4 {
            let image = "https://food.fnr.sndimg.com/rolls-\(n).jpg"
            fake.set("https://www.foodnetwork.com/recipes/rolls-\(n)", .init(data: Data(F.publisherHTML(image: image).utf8)))
            fake.set(image, .init(mime: "image/jpeg", data: F.jpeg(width: 800, height: 800)))
        }
        let catalogue = LinkedSourceCatalogue(store: store, fetch: fake.fetch, spacing: .zero, isOnline: { true })

        let before = await catalogue.searchMatches("shortcake rolls", limit: 10)
        XCTAssertTrue(before.isEmpty, "linked metadata is never shown on its own")
        await catalogue.waitForCompletion()
        XCTAssertEqual(fake.urls.filter { $0.contains("foodnetwork.com/recipes") }.count, LinkedSourceCatalogue.perSearchBudget)

        let after = await catalogue.searchMatches("shortcake rolls", limit: 10)
        await catalogue.waitForCompletion()
        XCTAssertEqual(after.count, 2)
        let entry = try XCTUnwrap(after.first)
        XCTAssertEqual(entry.sourceName, "Food Network")
        XCTAssertTrue(entry.sourceURL.hasPrefix("https://www.foodnetwork.com/recipes/rolls-"))
        XCTAssertEqual(entry.steps.count, 3)
        XCTAssertTrue(entry.imageURL.hasPrefix("https://food.fnr.sndimg.com/"))
        XCTAssertEqual(entry.imageAttribution, "Food Network")
        XCTAssertTrue(RecipeDisplayPolicy.isPresentable(title: entry.title, imageURL: entry.imageURL,
                                                        ingredients: entry.ingredients.count, steps: entry.steps.count,
                                                        sourceURL: entry.sourceURL))
        let stored = await store.completedRecipes()
        XCTAssertTrue(stored.map { LinkedSourceCatalogue.entry($0).id }.contains(entry.id))

        // Browsing (Recipe Finder without a query) completes the remaining due rows, up to 4.
        catalogue.noteSearch("")
        await catalogue.waitForCompletion()
        let browsed = await catalogue.completedEntries()
        XCTAssertEqual(browsed.count, 4)

        // Offline: nothing is requested.
        let offline = LinkedSourceCatalogue(store: store, fetch: fake.fetch, spacing: .zero, isOnline: { false })
        let requestsBefore = fake.urls.count
        _ = await offline.searchMatches("rolls", limit: 10)
        await offline.waitForCompletion()
        XCTAssertEqual(fake.urls.count, requestsBefore)
    }
}
extension LinkedSourceCatalogueTests {
    func testBrowseRejectsPartialAndPlaceholderRecipes() {
        let source = "https://www.foodnetwork.com/recipes/test-rolls"
        let complete = RecipeDatabaseEntry(
            title: "Test Rolls", description: "", sourceURL: source,
            prepTime: "5 min", cookTime: "10 min", totalTime: "15 min", servings: "4",
            category: "", cuisine: "", tags: [], ingredients: ["1 cup flour"],
            steps: ["Combine and bake."], imageURL: "https://food.fnr.sndimg.com/rolls.jpg")
        XCTAssertTrue(CatalogueNativeRecipePolicy.isComplete(complete))
        var directionsMissing = complete
        directionsMissing.steps = [" "]
        XCTAssertFalse(CatalogueNativeRecipePolicy.isComplete(directionsMissing))
        var ingredientsMissing = complete
        ingredientsMissing.ingredients = []
        XCTAssertFalse(CatalogueNativeRecipePolicy.isComplete(ingredientsMissing))
        var photoMissing = complete
        photoMissing.imageURL = ""
        XCTAssertFalse(CatalogueNativeRecipePolicy.isComplete(photoMissing))
        var placeholder = complete
        placeholder.imageURL = "https://food.fnr.sndimg.com/content/dam/images/food/editorial/homepage/fn-feature.jpg"
        XCTAssertFalse(CatalogueNativeRecipePolicy.isComplete(placeholder))
    }
}
