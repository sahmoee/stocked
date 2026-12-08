import Foundation
import XCTest
@testable import Stocked

final class StockedInventoryAssistantTests: XCTestCase {
    func testSuggestedNameIsTiedToExistingItemAndOnlyIncludedForActualChange() throws {
        let fixture = LocalInventoryItem(name: "GRK YGRT", zone: "Fridge")
        let unchanged = LocalInventoryItem(name: "Milk", zone: "Fridge")
        let worker = try JSONSerialization.data(withJSONObject: ["updates": [
            ["id": fixture.id.uuidString, "newName": "  Greek Yogurt  "],
            ["id": unchanged.id.uuidString, "newName": "milk"],
            ["id": UUID().uuidString, "newName": "Made-up item"]
        ]])
        let result = AIInventoryScanner.decode(worker, items: [fixture, unchanged])
        XCTAssertEqual(result.count, 1)
        XCTAssertEqual(result.first?.itemID, fixture.id)
        XCTAssertEqual(result.first?.currentName, "GRK YGRT")
        XCTAssertEqual(result.first?.newName, "Greek Yogurt")
        XCTAssertEqual(fixture.name, "GRK YGRT")
    }

    @MainActor
    func testLocalInventoryScanDoesNotChangeItemsUntilConfirmedApply() async throws {
        guard StockedOfflineFixtureMode.enabled else {
            throw XCTSkip("Requires a disposable offline simulator.")
        }

        let defaults = UserDefaults.standard
        XCTAssertTrue((defaults.string(forKey: DBKey.householdCode.rawValue) ?? "").isEmpty)
        let originalCloudSetting = defaults.object(forKey: StockedAIPrivacy.kitchenKey)
        defaults.removeObject(forKey: StockedAIPrivacy.kitchenKey)
        defer { defaults.set(originalCloudSetting, forKey: StockedAIPrivacy.kitchenKey) }
        XCTAssertFalse(StockedAIPrivacy.allows(.kitchen))
        let store = GuestDataStore()
        let hydrationDeadline = Date().addingTimeInterval(10)
        while !store.hasCompletedInitialHydration && Date() < hydrationDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(store.hasCompletedInitialHydration)
        let prior = store.inventoryItems
        let applyingRemote = store.isApplyingHouseholdRemote
        store.isApplyingHouseholdRemote = true
        defer {
            store.inventoryItems = prior
            store.flushPendingSaves()
            store.isApplyingHouseholdRemote = applyingRemote
        }
        let fixture = LocalInventoryItem(name: "Milk", zone: "Fridge")
        store.inventoryItems = [fixture]
        let previous = store.inventoryItems
        let scanner = AIInventoryScanner()
        let result = await scanner.scan(store: store)
        let updates = try XCTUnwrap(result)
        XCTAssertTrue(scanner.usedOnDeviceFallback)
        XCTAssertEqual(store.inventoryItems, previous, "A scan must only propose changes")
        var suggestion = try XCTUnwrap(updates.first(where: { $0.itemID == fixture.id && $0.expiryDays != nil }))
        suggestion.isConfirmed = false
        XCTAssertEqual(store.applyScanUpdates([suggestion]), 0)
        XCTAssertEqual(store.inventoryItems, previous, "Unselected suggestions must not change inventory")
        suggestion.isConfirmed = true
        XCTAssertEqual(store.applyScanUpdates([suggestion]), 1)
        XCTAssertNotNil(store.inventoryItems.first?.expirationDate, "Only an explicit confirmed apply updates the item")
    }
}
