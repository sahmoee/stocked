import XCTest
@testable import Stocked

final class CookDeductionPlanTests: XCTestCase {
    func testDuplicateLinesKeepOnlyLargestEstimateAgainstSameStableItem() {
        let rice = LocalInventoryItem(name: "Rice", level: 0.8)
        let result = CookDeductionPlan.preview(selected: [("rice", 0.5), ("rice", 1)],
                                              inventory: [rice], matches: match)
        XCTAssertEqual(result.changes.count, 1)
        XCTAssertEqual(result.changes.first?.item.id, rice.id)
        XCTAssertEqual(result.changes.first?.newLevel ?? -1, 0.55, accuracy: 0.000001)
    }

    func testAmbiguousMissingOrSkippedItemsDoNotGetPatched() {
        let first = LocalInventoryItem(name: "Rice", level: 1)
        let second = LocalInventoryItem(name: "rice", level: 0.5)
        let result = CookDeductionPlan.preview(selected: [("rice", 1), ("oil", 1), ("beans", 0), ("salt", .nan)],
                                              inventory: [first, second], matches: match)
        XCTAssertTrue(result.changes.isEmpty)
        XCTAssertEqual(result.unresolvedIngredients, ["rice", "oil"])
    }

    func testPreviewNeverGoesNegativeAndDoesNotMutateInput() {
        let oil = LocalInventoryItem(name: "Oil", level: 0.1)
        let result = CookDeductionPlan.preview(selected: [("oil", 1)], inventory: [oil], matches: match)
        XCTAssertEqual(result.changes.first?.newLevel, 0)
        XCTAssertEqual(oil.level, 0.1)
    }

    private func match(_ ingredient: String, _ item: String) -> Bool {
        ingredient.caseInsensitiveCompare(item) == .orderedSame
    }
}
