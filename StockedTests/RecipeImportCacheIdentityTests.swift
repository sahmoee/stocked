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
        let session = RecipeImportAI.StructuringSession(suiteName: name) { text in
            await requests.result(for: text)
        }
        let original = "Ingredients: 1 cup rice. Cook for 20 minutes."
        let changed = "Ingredients: 2 cups rice. Cook for 30 minutes."
        let first = await session.structure(rawText: original)
        let second = await session.structure(rawText: changed)
        let repeatValue = await session.structure(rawText: "  \(changed)  ")

        XCTAssertEqual(first?.ingredients.first?.amount, "1 cup")
        XCTAssertEqual(second?.ingredients.first?.amount, "2 cups")
        XCTAssertEqual(second?.steps, ["Cook for 30 minutes."])
        XCTAssertEqual(repeatValue?.ingredients.first?.amount, "2 cups")
        let observed = await requests.inputs
        XCTAssertEqual(observed, [original, changed])
    }

    func testConcurrentIdenticalImportsSpendOneHostedCall() async throws {
        let name = "stocked.test.recipe-flight." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let requests = GatedRequests()
        let session = RecipeImportAI.StructuringSession(suiteName: name) { text in
            await requests.result(for: text)
        }
        let text = "Ingredients: 2 cups rice. Cook for 30 minutes."
        let first = Task { await session.structure(rawText: text) }
        await requests.waitForFirstRequest()
        let second = Task { await session.structure(rawText: "  \(text)  ") }
        // Keep the first result unavailable while the follower joins.
        try? await Task.sleep(for: .milliseconds(100))
        await requests.release()
        let a = await first.value
        let b = await second.value
        let count = await requests.count
        XCTAssertEqual(count, 1)
        XCTAssertEqual(a?.title, "Rice")
        XCTAssertEqual(b?.title, "Rice")
    }

    func testCanceledFollowerDoesNotCancelSharedWork() async throws {
        let name = "stocked.test.recipe-cancel." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let requests = GatedRequests()
        let session = RecipeImportAI.StructuringSession(suiteName: name) { text in
            await requests.result(for: text)
        }
        let text = "Ingredients: 2 cups rice. Cook for 30 minutes."
        let first = Task { await session.structure(rawText: text) }
        await requests.waitForFirstRequest()
        let follower = Task { await session.structure(rawText: text) }
        try? await Task.sleep(for: .milliseconds(50))
        follower.cancel()
        await requests.release()
        let firstValue = await first.value
        let followerValue = await follower.value
        let cached = await session.structure(rawText: text)
        let count = await requests.count
        XCTAssertEqual(firstValue?.title, "Rice")
        XCTAssertNil(followerValue)
        XCTAssertEqual(cached?.title, "Rice")
        XCTAssertEqual(count, 1)
    }

    func testDifferentSessionsDoNotShareProviderOrCacheAndFailureCanRetry() async throws {
        let aName = "stocked.test.recipe-a." + UUID().uuidString
        let bName = "stocked.test.recipe-b." + UUID().uuidString
        let aDefaults = try XCTUnwrap(UserDefaults(suiteName: aName))
        let bDefaults = try XCTUnwrap(UserDefaults(suiteName: bName))
        defer {
            aDefaults.removePersistentDomain(forName: aName)
            bDefaults.removePersistentDomain(forName: bName)
        }
        let aRequests = RetryRequests()
        let a = RecipeImportAI.StructuringSession(suiteName: aName) { _ in
            await aRequests.result()
        }
        let b = RecipeImportAI.StructuringSession(suiteName: bName) { _ in
            var recipe = AIRecipe()
            recipe.title = "Separate result"
            return recipe
        }
        let text = "Ingredients: 2 cups rice. Cook for 30 minutes."
        let missing = await a.structure(rawText: text)
        let separate = await b.structure(rawText: text)
        let recovered = await a.structure(rawText: text)
        let count = await aRequests.count
        XCTAssertNil(missing)
        XCTAssertEqual(separate?.title, "Separate result")
        XCTAssertEqual(recovered?.title, "Retry result")
        XCTAssertEqual(count, 2)
    }

    private actor RetryRequests {
        private(set) var count = 0
        func result() -> AIRecipe? {
            count += 1
            guard count > 1 else { return nil }
            var recipe = AIRecipe()
            recipe.title = "Retry result"
            return recipe
        }
    }

    private actor GatedRequests {
        private(set) var count = 0
        private var open = false
        private var entering: [CheckedContinuation<Void, Never>] = []
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func waitForFirstRequest() async {
            if count == 0 { await withCheckedContinuation { entering.append($0) } }
        }

        func release() {
            open = true
            for continuation in waiting { continuation.resume() }
            waiting.removeAll()
        }

        func result(for _: String) async -> AIRecipe {
            count += 1
            for continuation in entering { continuation.resume() }
            entering.removeAll()
            if !open { await withCheckedContinuation { waiting.append($0) } }
            var recipe = AIRecipe()
            recipe.title = "Rice"
            return recipe
        }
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
