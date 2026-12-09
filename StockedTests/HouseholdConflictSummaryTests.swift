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

    func testExplicitGroceryReviewShowsSizeKnownWriterAndRecordedTime() {
        let now = Date(timeIntervalSince1970: 1_820_000_000)
        let recorded = Date(timeIntervalSince1970: 1_810_000_000)
        let item = LocalGroceryItem(quantity: 2, name: "Milk", isChecked: true, sizeText: "2 L",
                                    updatedAt: recorded.timeIntervalSince1970 * 1000, lastWriterID: "member-id")
        let detail = HouseholdConflictSummary.groceryReviewDetail(
            item, localID: "me", currentRoster: [("member-id", "Casey")], now: now)
        XCTAssertTrue(detail.hasPrefix("2× Milk · 2 L · Checked"))
        XCTAssertTrue(detail.contains("Edited by Casey"))
        XCTAssertTrue(detail.contains(recorded.formatted(date: .abbreviated, time: .shortened)))
        XCTAssertFalse(detail.contains("member-id"))
    }

    func testExplicitGroceryReviewOmitsUnknownWriterAndInvalidTime() {
        let now = Date(timeIntervalSince1970: 1_820_000_000)
        var item = LocalGroceryItem(quantity: 1, name: "Milk", lastWriterID: "former-member-id")
        let values = [0, -1, Double.nan, Double.infinity, now.timeIntervalSince1970,
                      (now.timeIntervalSince1970 + 1) * 1000]
        for value in values {
            item.updatedAt = value
            XCTAssertEqual(HouseholdConflictSummary.groceryReviewDetail(
                item, localID: "me", currentRoster: [("someone-else", "Casey")], now: now),
                "1× Milk · Not checked")
        }
    }
}
