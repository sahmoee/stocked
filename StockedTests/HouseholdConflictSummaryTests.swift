import XCTest
@testable import Stocked

final class HouseholdConflictSummaryTests: XCTestCase {
    func testQuantityAndCheckmarkChangesDoNotLookLikeTheSameEdit() {
        let before = LocalGroceryItem(quantity: 1, name: "Milk", sizeText: "1 L")
        var later = before; later.quantity = 2
        XCTAssertNotEqual(HouseholdConflictSummary.grocery(before), HouseholdConflictSummary.grocery(later))
        later = before; later.isChecked = true
        XCTAssertNotEqual(HouseholdConflictSummary.grocery(before), HouseholdConflictSummary.grocery(later))
        later = before; later.lastWriterID = "ignored"
        XCTAssertEqual(HouseholdConflictSummary.grocery(before), HouseholdConflictSummary.grocery(later))
    }

    func testOnlyCurrentRosterNamesAreShown() {
        let roster = [("me", "My account"), ("peer-id", " Casey ")]
        XCTAssertEqual(HouseholdConflictSummary.writerName(id: "peer-id", localID: "me", currentRoster: roster), "Casey")
        XCTAssertEqual(HouseholdConflictSummary.writerName(id: "not-in-roster", localID: "me", currentRoster: roster), "")
        XCTAssertEqual(HouseholdConflictSummary.writerName(id: "me", localID: "me", currentRoster: roster), "")
    }
}
