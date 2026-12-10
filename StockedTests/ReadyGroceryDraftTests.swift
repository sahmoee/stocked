import XCTest
@testable import Stocked

@MainActor
final class ReadyGroceryDraftTests: XCTestCase {
    func testDraftUsesExactShortageAndDoesNotModifyExistingListChoices() {
        let lines: [(ingredient: RecipeIngredient, line: FinderQuantityPool.Line)] = [
            (RecipeIngredient(name: "rice", amount: "100 g"), .shortfall(family: "weight", amount: 60)),
            (RecipeIngredient(name: "eggs", amount: "3"), .shortfall(family: "count", amount: 2)),
            (RecipeIngredient(name: "salt", amount: ""), .verifyQuantity),
            (RecipeIngredient(name: "oil", amount: "10 mL"), .shortfall(family: "volume", amount: 10)),
            (RecipeIngredient(name: "parsley", amount: ""), .missingUnmeasured)
        ]
        let resolved: [IngredientResolution] = [
            .init(name: "rice", amount: "100 g", status: .inStock),
            .init(name: "eggs", amount: "3", status: .missing),
            .init(name: "salt", amount: "", status: .unconfirmed),
            .init(name: "oil", amount: "10 mL", status: .substituteNeedsReview(suggestion: "butter")),
            .init(name: "parsley", amount: "", status: .missing)
        ]
        XCTAssertEqual(ReadyGroceryItem.draft(lines: lines, resolutions: resolved, listed: ["EGGS"]), [
            .init(name: "rice", size: "60 g"), .init(name: "parsley")
        ])
        XCTAssertEqual(ReadyGroceryItem.draft(lines: lines, resolutions: resolved, listed: [])[1],
                       .init(name: "eggs", count: 2))
    }

    func testDuplicateAndNonfiniteAmountsNeedManualReview() {
        let lines: [(ingredient: RecipeIngredient, line: FinderQuantityPool.Line)] = [
            (RecipeIngredient(name: "apple", amount: "2"), .shortfall(family: "count", amount: 1)),
            (RecipeIngredient(name: "apple", amount: "1"), .shortfall(family: "count", amount: 1)),
            (RecipeIngredient(name: "water", amount: "1 L"), .shortfall(family: "volume", amount: .infinity))
        ]
        let resolved: [IngredientResolution] = [
            .init(name: "apple", amount: "3", status: .missing),
            .init(name: "water", amount: "1 L", status: .missing)
        ]
        XCTAssertTrue(ReadyGroceryItem.draft(lines: lines, resolutions: resolved, listed: []).isEmpty)
    }
}
