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

    func testLocalSnapshotRejectsConcurrentEditsOrDuplicateIdentity() {
        let rice = LocalInventoryItem(name: "Rice", level: 0.8)
        let salt = LocalInventoryItem(name: "Salt", level: 0.5)
        let preview = CookDeductionPlan.preview(selected: [("rice", 1), ("salt", 1)],
                                                inventory: [rice, salt], matches: match)
        XCTAssertEqual(CookDeductionPlan.applying(preview, to: [rice, salt])?.first?.level ?? -1,
                       0.55, accuracy: 0.000001)
        var newerRice = rice
        newerRice.level = 0.7
        XCTAssertNil(CookDeductionPlan.applying(preview, to: [newerRice, salt]))
        XCTAssertNil(CookDeductionPlan.applying(preview, to: [salt]))
        XCTAssertNil(CookDeductionPlan.applying(preview, to: [rice, salt, rice]))
        XCTAssertNil(CookDeductionPlan.applying(preview, to: [salt, newerRice]))
    }

    func testUndoPreservesUnrelatedEditsAndOnlyRemovesUnchangedGeneratedGroceries() throws {
        let rice = LocalInventoryItem(name: "Rice", level: 0.8)
        var after = rice
        after.level = 0.55
        let unrelated = LocalInventoryItem(name: "Beans", level: 0.4)
        let generated = LocalGroceryItem(name: "Rice")
        let manual = LocalGroceryItem(name: "Milk")
        let receipt = CookDeductionPlan.UndoReceipt(changes: [.init(before: rice, after: after)],
                                                    addedGroceries: [generated])
        let result = try XCTUnwrap(CookDeductionPlan.reversing(receipt, inventory: [unrelated, after],
                                                               groceries: [manual, generated]))
        XCTAssertEqual(result.inventory, [unrelated, rice])
        XCTAssertEqual(result.groceries, [manual])
        var newerRice = after; newerRice.level = 0.2
        XCTAssertNil(CookDeductionPlan.reversing(receipt, inventory: [newerRice], groceries: [generated]))
        var checked = generated; checked.isChecked = true
        XCTAssertNil(CookDeductionPlan.reversing(receipt, inventory: [after], groceries: [checked]))
        XCTAssertNil(CookDeductionPlan.reversing(receipt, inventory: [after], groceries: []))
    }

    private func match(_ ingredient: String, _ item: String) -> Bool {
        ingredient.caseInsensitiveCompare(item) == .orderedSame
    }
}
