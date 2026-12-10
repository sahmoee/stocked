import Foundation
import XCTest
@testable import Stocked

final class StockedAIPrivacyTests: XCTestCase {
    func testStaleOptInsDoNotEnableCloudWithoutUserOwnedConnection() throws {
        let suite = "StockedSynthetic-" + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertFalse(StockedAIPrivacy.hasUserOwnedCloudConnection)
        XCTAssertFalse(StockedAIPrivacy.allows(.kitchen, defaults: defaults))
        XCTAssertFalse(StockedAIPrivacy.allows(.receiptText, defaults: defaults))
        defaults.set(true, forKey: StockedAIPrivacy.kitchenKey)
        XCTAssertFalse(StockedAIPrivacy.allows(.kitchen, defaults: defaults))
        XCTAssertFalse(StockedAIPrivacy.allows(.receiptText, defaults: defaults))
        defaults.set(true, forKey: StockedAIPrivacy.receiptTextKey)
        XCTAssertFalse(StockedAIPrivacy.allows(.receiptText, defaults: defaults))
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
    func testLinkedImportSharesOnlyTheConsentedPublicPublisherURL() throws {
        let source = "https://www.foodnetwork.com/recipes/example#directions"
        for (allowed, consent, candidate) in [
            (false, true, source), (true, false, source),
            (true, true, "https://recipes.local/private"),
            (true, true, "https://www.foodnetwork.com/recipes/example?access=private"),
            (true, true, "https://www.foodnetwork.com")
        ] {
            XCTAssertNil(RecipeContributionPolicy.makeLinkedDraft(sourceURL: candidate,
                agreementAccepted: consent, featureEnabled: allowed))
        }
        let draft = try XCTUnwrap(RecipeContributionPolicy.makeLinkedDraft(sourceURL: source,
            agreementAccepted: true, featureEnabled: true))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(draft)) as? [String: Any])
        XCTAssertEqual(Set(payload.keys), ["schemaVersion", "contentMode", "consent", "sourceURL"])
        XCTAssertEqual(payload["sourceURL"] as? String, "https://www.foodnetwork.com/recipes/example")
        XCTAssertFalse(RecipeContributionPolicy.linkedReviewEnabled)
    }
}
