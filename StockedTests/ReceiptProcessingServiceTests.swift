import XCTest
@testable import Stocked

final class ReceiptProcessingServiceTests: XCTestCase {
    func testNormalizesBrandQuantityAndSize() throws {
        let item = try XCTUnwrap(ReceiptProcessingService.normalize(
            raw: "2 CT GREAT VALUE BLACK BEANS 15 OZ 3.98",
            aiResolved: "Great Value Black Beans 15 oz",
            storeName: "Walmart",
            learnedTranslation: nil,
            abbreviationTranslation: nil
        ))
        XCTAssertEqual(item.resolved, "Black Beans")
        XCTAssertEqual(item.brand, "Great Value")
        XCTAssertEqual(item.quantity, 2)
        XCTAssertEqual(item.sizeAmount, 15)
        XCTAssertEqual(item.sizeUnit, "oz")
    }

    func testProductBeginningWithNumberIsNotQuantity() throws {
        let item = try XCTUnwrap(ReceiptProcessingService.normalize(
            raw: "7 UP 12 OZ", aiResolved: "7 Up 12 oz", storeName: "",
            learnedTranslation: nil, abbreviationTranslation: nil
        ))
        XCTAssertEqual(item.quantity, 1)
        XCTAssertEqual(item.resolved, "7 Up")
    }

    func testRejectsReceiptTotals() {
        XCTAssertNil(ReceiptProcessingService.normalize(
            raw: "SUBTOTAL 42.18", aiResolved: nil, storeName: "",
            learnedTranslation: nil, abbreviationTranslation: nil
        ))
    }

    func testConsolidatesDuplicateCanonicalNames() {
        let rows = [("Black Beans", 2), ("black bean", 1)]
        let consolidated = ReceiptProcessingService.consolidate(
            rows, key: { $0.0 }, quantity: { $0.1 }, merging: { ($0.0, $1) }
        )
        XCTAssertEqual(consolidated.count, 1)
        XCTAssertEqual(consolidated.first?.1, 3)
    }

    func testReceiptReviewPreservesVariantsAndUncertainRows() {
        let regular = row()
        var differentBrand = row(brand: "Other")
        differentBrand.quantity = 2
        let differentPack = row(size: 16)
        let unknown = row(brand: nil, size: nil)
        let consolidated = ReceiptLineReviewPolicy.consolidate(
            [regular, differentBrand, differentPack, row(), unknown, unknown]
        )
        XCTAssertEqual(consolidated.map(\.quantity), [2, 2, 1, 1, 1])
        XCTAssertEqual(consolidated[1].brand, "Other")
        XCTAssertEqual(consolidated[2].sizeAmount, 16)
    }

    func testReceiptReviewDoesNotDropPricesOrCollapseDifferentRawLabels() {
        var priced = row()
        priced.totalPrice = 3.99
        var otherPrice = row()
        otherPrice.totalPrice = 2.99
        let flavored = row(raw: "VAN YOG 8OZ")
        let consolidated = ReceiptLineReviewPolicy.consolidate([priced, otherPrice, priced, row(), flavored])
        XCTAssertEqual(consolidated.count, 5)
        XCTAssertEqual(consolidated.compactMap(\.totalPrice), [3.99, 2.99, 3.99])
    }

    func testAnotherReceiptPageKeepsKnownAndUnknownPurchases() {
        let first = row()
        let sameLabelOnNewPage = row()
        let differentBrand = row(brand: "Other")
        XCTAssertEqual(
            ReceiptLineReviewPolicy.appendPage(reviewed: [first], parsed: [sameLabelOnNewPage, differentBrand]).map(\.id),
            [first.id, sameLabelOnNewPage.id, differentBrand.id]
        )
    }

    func testReceiptRetryProtectsReviewedAndDeletedEvidenceButKeepsNewVariants() {
        var reviewed = row()
        reviewed.resolved = "Corrected yogurt"
        reviewed.quantity = 4
        let deleted = row(raw: "DELETED ROW")
        let new = row(raw: "RECOVERED YOG 8OZ")
        let newVariant = row(raw: "RECOVERED YOG 8OZ", brand: "Other")
        let retry = ReceiptLineReviewPolicy.mergeRetry(
            reviewed: [reviewed], recovered: [row(brand: "AI Guess"), deleted, new, newVariant],
            excluding: [ReceiptLineReviewPolicy.retryEvidence(deleted)]
        )
        XCTAssertEqual(retry.map(\.id), [reviewed.id, new.id, newVariant.id])
        XCTAssertEqual(retry[0].resolved, "Corrected yogurt")
        XCTAssertEqual(retry[0].quantity, 4)
    }

    private func row(raw: String = "YOG 8OZ", brand: String? = "Example",
                     size: Double? = 8) -> ReceiptLineItem {
        ReceiptLineItem(rawText: raw, resolved: "Yogurt", isFood: true,
                        brand: brand, sizeAmount: size, sizeUnit: size == nil ? nil : "oz")
    }

    func testStoreAwarePrivateLabelDetection() throws {
        let item = try XCTUnwrap(ReceiptProcessingService.normalize(
            raw: "KIRKLAND SIGNATURE GREEK YOGURT 48 OZ 11.99",
            aiResolved: nil, storeName: "Costco Wholesale", learnedTranslation: nil,
            abbreviationTranslation: nil
        ))
        XCTAssertEqual(item.resolved, "Greek Yogurt")
        XCTAssertEqual(item.brand, "Kirkland Signature")
        XCTAssertEqual(item.sizeAmount, 48)
        XCTAssertEqual(item.sizeUnit, "oz")
    }

    func testRetailerBrandExpansionHasAtLeastOneHundredUniqueItems() {
        XCTAssertGreaterThanOrEqual(ProductCatalog.retailerBrandItems.count, 100)
        let names = ProductCatalog.retailerBrandItems.map { GroceryKnowledgeBase.normalize($0.name) }
        XCTAssertEqual(Set(names).count, names.count)
        let retailerIDs = Set(GroceryKnowledgeBase.retailers.map(\.id))
        XCTAssertTrue(ProductCatalog.retailerBrandItems.allSatisfy {
            !$0.retailerIDs.isEmpty && Set($0.retailerIDs).isSubset(of: retailerIDs)
        })
    }

    func testCatalogExpansionAdds150DistinctBrandsAcrossEveryAisle() {
        XCTAssertEqual(ProductCatalog.catalogExpansion.count, 150)
        XCTAssertEqual(Set(ProductCatalog.catalogExpansion.map(\.brand)).count, 150)
        XCTAssertEqual(Set(ProductCatalog.catalogExpansion.map(\.resolvedAisle)), Set(GroceryAisle.allCases))
        XCTAssertTrue(ProductCatalog.catalogExpansion.allSatisfy { !$0.name.isEmpty && !$0.brand.isEmpty })
    }

    func testRetailerAliasesAndTypicalAisles() {
        XCTAssertEqual(GroceryKnowledgeBase.retailer(matching: "Fred Meyer #215")?.id, "kroger")
        XCTAssertEqual(GroceryKnowledgeBase.retailer(matching: "Walmart Supercenter")?.id, "walmart")
        XCTAssertEqual(ProductCatalog.entry(for: "Great Value Frosted Flakes Cereal")?.resolvedAisle, .breakfast)
        XCTAssertEqual(CommonGroceryDB.aisle(for: "organic sparkling water"), "Beverages")
    }
}
