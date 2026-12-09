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

    @MainActor
    func testOpeningReadyRecipePreservesInstructionsAndMeasurements() {
        let recipe = UserRecipe(title: "Fixture Bean Soup", cookTime: "45 min", prepTime: "12 min",
                                servings: 6,
                                ingredients: [
                                    RecipeIngredient(name: "beans", amount: "2 cups"),
                                    RecipeIngredient(name: "pepper", amount: "")
                                ],
                                instructions: ["Rinse the beans.", "Simmer until tender."],
                                imageData: Data([1, 2, 3]), imageURL: "https://recipes.example/soup.jpg")
        let overview = RecipeOverviewView(readyRecipe: recipe)
        XCTAssertEqual(overview.title, recipe.title)
        XCTAssertEqual(overview.servings, 6)
        XCTAssertEqual(overview.ingredients, ["2 cups beans", "pepper"])
        XCTAssertEqual(overview.steps, recipe.instructions)
        XCTAssertEqual(overview.cookTime, "45 min")
        XCTAssertEqual(overview.prepTime, "12 min")
        XCTAssertEqual(overview.imageURL, recipe.imageURL)
        XCTAssertEqual(overview.imageData, recipe.imageData)
    }

    private func classified(_ readiness: CookNowReadiness,
                            _ statuses: [IngredientResolution.Status]) -> ClassifiedRecipe {
        ClassifiedRecipe(recipe: UserRecipe(title: "Soup"), readiness: readiness,
                         resolutions: statuses.enumerated().map { index, status in
            IngredientResolution(name: "Item \(index)", amount: "1", status: status)
        })
    }
}
