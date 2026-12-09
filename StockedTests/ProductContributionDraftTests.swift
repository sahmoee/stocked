import XCTest
@testable import Stocked

final class ProductContributionDraftTests: XCTestCase {
    func testDifferentSizesStaySeparateButSpacingAndCaseNormalize() throws {
        let small = try XCTUnwrap(ProductContributionDraft.prepare(product: " Rolled   Oats ",
            brand: "Fixture Farm", rawGTIN: nil, pack: .init(amount: 250, unit: .grams)))
        let large = try XCTUnwrap(ProductContributionDraft.prepare(product: "rolled oats",
            brand: "fixture farm", rawGTIN: nil, pack: .init(amount: 500, unit: .grams)))
        let alias = try XCTUnwrap(ProductContributionDraft.prepare(product: "rolled oats",
            brand: "FIXTURE FARM", rawGTIN: nil, pack: .init(amount: 250, unit: .grams)))
        XCTAssertEqual(small.product, "Rolled Oats")
        XCTAssertNotEqual(small.identity, large.identity)
        XCTAssertEqual(small.identity, alias.identity)
        XCTAssertNil(ProductContributionDraft.prepare(product: "Milk", brand: nil, rawGTIN: nil, pack: nil)?.identity)
    }

    func testBarcodeValidationAndPublicFieldAllowlist() throws {
        let row = try XCTUnwrap(ProductContributionDraft.prepare(product: "Fixture Soup",
            brand: "Test Kitchen", rawGTIN: "036000291452", pack: nil))
        XCTAssertEqual(row.identity, .barcode("00036000291452"))
        XCTAssertNil(ProductContributionDraft.prepare(product: "Soup", brand: nil, rawGTIN: "12345", pack: nil))
        XCTAssertNil(ProductContributionDraft.prepare(product: "Fixture\nPrivate notes", brand: nil, rawGTIN: nil, pack: nil))
        XCTAssertNil(ProductContributionDraft.prepare(product: "Fixture Soup", brand: "test@example.test", rawGTIN: nil, pack: nil))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(row)) as? [String: Any])
        XCTAssertEqual(Set(object.keys), Set(["product", "brand", "gtin"]))
        XCTAssertFalse(ProductContributionDraft.submissionEnabled)
    }
}
