import XCTest
@testable import Stocked

final class RecipeImportCacheIdentityTests: XCTestCase {
    func testRecipeCacheKeysTrackAmountsAndNormalizeOuterWhitespace() {
        let original = "Ingredients: 1 cup rice. Cook for 20 minutes."
        let changed = "Ingredients: 2 cups rice. Cook for 20 minutes."
        XCTAssertNotEqual(RecipeImportAI.cacheKey(for: original), RecipeImportAI.cacheKey(for: changed))
        XCTAssertEqual(RecipeImportAI.cacheKey(for: changed), RecipeImportAI.cacheKey(for: " \(changed) "))
    }

    func testChangedRecipeIsNotServedFromCacheAndExactRepeatAvoidsHostedCall() async throws {
        let name = "stocked.test.cached-recipe." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let requests = HostedRequests()
        let mock: @Sendable (String) async -> AIRecipe? = { text in
            await requests.result(for: text)
        }
        let original = "Ingredients: 1 cup rice. Cook for 20 minutes."
        let changed = "Ingredients: 2 cups rice. Cook for 30 minutes."
        let first = await RecipeImportAI.structure(rawText: original, defaults: defaults, hosted: mock)
        let second = await RecipeImportAI.structure(rawText: changed, defaults: defaults, hosted: mock)
        let repeatValue = await RecipeImportAI.structure(rawText: "  \(changed)  ", defaults: defaults, hosted: mock)

        XCTAssertEqual(first?.ingredients.first?.amount, "1 cup")
        XCTAssertEqual(second?.ingredients.first?.amount, "2 cups")
        XCTAssertEqual(second?.steps, ["Cook for 30 minutes."])
        XCTAssertEqual(repeatValue?.ingredients.first?.amount, "2 cups")
        let observed = await requests.inputs
        XCTAssertEqual(observed, [original, changed])
    }

    private actor HostedRequests {
        private(set) var inputs: [String] = []

        func result(for text: String) -> AIRecipe {
            inputs.append(text)
            let hasTwoCups = text.contains("2 cups")
            var recipe = AIRecipe()
            recipe.title = "Rice"
            recipe.ingredients = [.init(name: "rice", amount: hasTwoCups ? "2 cups" : "1 cup")]
            recipe.steps = [hasTwoCups ? "Cook for 30 minutes." : "Cook for 20 minutes."]
            return recipe
        }
    }
}
