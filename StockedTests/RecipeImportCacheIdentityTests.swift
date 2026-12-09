import XCTest
@testable import Stocked

final class RecipeImportCacheIdentityTests: XCTestCase {
    func testRecipeCacheKeysTrackAmountsAndNormalizeOuterWhitespace() {
        let original = "Ingredients: 1 cup rice. Cook for 20 minutes."
        let changed = "Ingredients: 2 cups rice. Cook for 20 minutes."
        XCTAssertNotEqual(RecipeImportAI.cacheKey(for: original), RecipeImportAI.cacheKey(for: changed))
        XCTAssertEqual(RecipeImportAI.cacheKey(for: changed), RecipeImportAI.cacheKey(for: " \(changed) "))
    }
}
