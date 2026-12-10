import XCTest
@testable import Stocked

final class ReceiptReviewRetryTests: XCTestCase {
    func testRetryRetainsEarlierPageAndManualReviewEdits() {
        let firstPage = ReceiptLineItem(rawText: "RICE 2.99", resolved: "Rice", isFood: true)
        let edited = ReceiptLineItem(rawText: "BN 1.99", resolved: "My black beans",
                                    isFood: true, isChecked: false, zone: "Freezer", quantity: 7)
        let reinterpreted = ReceiptLineItem(rawText: "bn 1.99", resolved: "Beans", isFood: true)
        let recovered = ReceiptLineItem(rawText: "OIL 6.99", resolved: "Oil", isFood: true)
        let merged = ReceiptReviewRetry.merging(reviewed: [firstPage, edited],
                                                recovered: [reinterpreted, recovered, recovered]) {
            FoodNameMatcher.normalized($0.rawText)
        }
        XCTAssertEqual(merged.map(\.id), [firstPage.id, edited.id, recovered.id])
        XCTAssertEqual(merged[1].resolved, "My black beans")
        XCTAssertEqual(merged[1].quantity, 7)
        XCTAssertEqual(merged[1].zone, "Freezer")
        XCTAssertFalse(merged[1].isChecked)
    }

    func testRetryDoesNotRestoreADeletedRow() {
        let result = ReceiptReviewRetry.merging(reviewed: ["rice"], recovered: ["bread", "oil"],
                                               excluding: ["bread"]) { $0.lowercased() }
        XCTAssertEqual(result, ["rice", "oil"])
    }

    func testEmptyOrUnidentifiableRetryCannotReplaceAnyReview() {
        XCTAssertEqual(ReceiptReviewRetry.merging(reviewed: ["Reviewed"], recovered: ["", "REVIEWED"]) {
            $0.lowercased()
        }, ["Reviewed"])
        XCTAssertEqual(ReceiptReviewRetry.merging(reviewed: ["Reviewed"], recovered: []) {
            $0.lowercased()
        }, ["Reviewed"])
    }
}
