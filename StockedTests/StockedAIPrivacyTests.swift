import Foundation
import XCTest
@testable import Stocked

final class StockedAIPrivacyTests: XCTestCase {
    func testIndependentOptInIsOffByDefaultAndCannotPermitImageRequests() throws {
        let suite = "StockedSynthetic-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(StockedAIPrivacy.allows(.kitchen, defaults: defaults))
        XCTAssertFalse(StockedAIPrivacy.allows(.receiptText, defaults: defaults))
        defaults.set(true, forKey: StockedAIPrivacy.kitchenKey)
        XCTAssertTrue(StockedAIPrivacy.allows(.kitchen, defaults: defaults))
        XCTAssertFalse(StockedAIPrivacy.allows(.receiptText, defaults: defaults))
        defaults.set(true, forKey: StockedAIPrivacy.receiptTextKey)
        XCTAssertTrue(StockedAIPrivacy.allows(.receiptText, defaults: defaults))
        XCTAssertFalse(StockedAIPrivacy.allows(.disabled, defaults: defaults))
    }

    func testReceiptFilterOmitsCommonIdentityAndPaymentRows() {
        let fixture = """
        FRESH MILK 3.49
        2 EGGS 4.50 A
        551 MAIN ST 3.50
        VISA 4.95
        555-123-4567 TEL 1.99
        person@example.test 0.00
        TOTAL 7.99
        """
        XCTAssertEqual(StockedAIPrivacy.receiptTextForCloud(fixture), "FRESH MILK 3.49\n2 EGGS 4.50 A")
        XCTAssertTrue(StockedAIPrivacy.receiptTextForCloud("TOTAL 7.99").isEmpty)
        let repeated = String(repeating: "FRESH MILK 3.49\n", count: 150)
        XCTAssertEqual(StockedAIPrivacy.receiptTextForCloud(repeated).split(separator: "\n").count, 90)
    }
}
