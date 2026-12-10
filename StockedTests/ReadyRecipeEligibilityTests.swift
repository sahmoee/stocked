import XCTest
@testable import Stocked

final class ReadyRecipeEligibilityTests: XCTestCase {
    func testAlreadyConfirmedStockAndSwapsCanShowReady() {
        XCTAssertTrue(classified(.exact, [.inStock]).canShowReadyWithoutPlanChanges)
        XCTAssertTrue(classified(.readyWithSwap, [.substituted(with: "beans")]).canShowReadyWithoutPlanChanges)
    }

    func testUncertainMissingReservedAndEmptyDoNotShowReady() {
        XCTAssertFalse(classified(.missingOne, [.inStock, .missing]).canShowReadyWithoutPlanChanges)
        XCTAssertFalse(classified(.exact, [.inStock, .unconfirmed]).canShowReadyWithoutPlanChanges)
        XCTAssertFalse(classified(.swapNeedsReview, [.substituteNeedsReview(suggestion: "beans")]).canShowReadyWithoutPlanChanges)
        XCTAssertFalse(classified(.exact, [.optional]).canShowReadyWithoutPlanChanges)
        var reserved = classified(.exact, [.inStock])
        reserved.usesReserved = ["carrots"]
        XCTAssertFalse(reserved.canShowReadyWithoutPlanChanges)
    }

    func testGroceryCandidatesExcludeUnknownAndPossibleSwaps() {
        let result = classified(.missingMany, [.missing, .unconfirmed, .substituteNeedsReview(suggestion: "beans")])
        XCTAssertEqual(result.missingNames, ["Item 0"])
    }

    private func classified(_ readiness: CookNowReadiness,
                            _ statuses: [IngredientResolution.Status]) -> ClassifiedRecipe {
        ClassifiedRecipe(recipe: UserRecipe(title: "Soup"), readiness: readiness,
                         resolutions: statuses.enumerated().map { index, status in
            IngredientResolution(name: "Item \(index)", amount: "1", status: status)
        })
    }
}
