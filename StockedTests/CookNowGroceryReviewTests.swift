import XCTest
@testable import Stocked

@MainActor
final class CookNowGroceryReviewTests: XCTestCase {
    func testServingChangesAndExactReviewedShortfall() {
        let recipe = UserRecipe(title: "Fixture Rice", servings: 2, ingredients: [
            .init(name: "rice", amount: "100 g", quantity: 100, unit: "g"),
            .init(name: "oil", amount: "10 mL", quantity: 10, unit: "mL"),
            .init(name: "salt", amount: "")
        ])
        let classified = ClassifiedRecipe(recipe: recipe, readiness: .missingTwo, resolutions: [
            .init(name: "rice", amount: "100 g", status: .inStock),
            .init(name: "oil", amount: "10 mL", status: .substituteNeedsReview(suggestion: "butter")),
            .init(name: "salt", amount: "", status: .unconfirmed)
        ])
        let inventory = [LocalInventoryItem(name: "rice", sizeAmount: 40, sizeUnit: "g")]
        let single = CookNowGroceryReview.draft(for: classified, inventory: inventory, listed: [], servingScale: 1)
        let doubled = CookNowGroceryReview.draft(for: classified, inventory: inventory, listed: [], servingScale: 2)
        XCTAssertEqual(single, [.init(name: "rice", size: "60 g")])
        XCTAssertEqual(doubled, [.init(name: "rice", size: "160 g")])
        XCTAssertEqual(CookNowGroceryReview.verified(doubled, against: doubled), doubled)
        XCTAssertTrue(CookNowGroceryReview.verified(doubled, against: single).isEmpty)
        let nowListed = CookNowGroceryReview.draft(for: classified, inventory: inventory, listed: ["Rice"], servingScale: 2)
        XCTAssertTrue(CookNowGroceryReview.verified(doubled, against: nowListed).isEmpty)
    }
}
