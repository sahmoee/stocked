import XCTest
@testable import Stocked

final class HouseholdMergePolicyTests: XCTestCase {
    func testNewerTimestampWins() {
        XCTAssertTrue(HouseholdMergePolicy.remoteWins(remoteUpdatedAt: 20, remoteWriterID: "a",
                                                       localUpdatedAt: 10, localWriterID: "z"))
    }

    func testWriterIDBreaksEqualTimestampTieDeterministically() {
        XCTAssertTrue(HouseholdMergePolicy.remoteWins(remoteUpdatedAt: 10, remoteWriterID: "z",
                                                       localUpdatedAt: 10, localWriterID: "a"))
        XCTAssertFalse(HouseholdMergePolicy.remoteWins(remoteUpdatedAt: 10, remoteWriterID: "a",
                                                        localUpdatedAt: 10, localWriterID: "z"))
    }

    func testIdenticalVersionDoesNotChurn() {
        XCTAssertFalse(HouseholdMergePolicy.remoteWins(remoteUpdatedAt: 10, remoteWriterID: "same",
                                                        localUpdatedAt: 10, localWriterID: "same"))
    }
    func testHouseholdInventoryEditPreservesLocalDetails() throws {
        var local = LocalInventoryItem(name: "Beans", level: 0.8, zone: "Fridge",
                                       quantity: 3, containerType: "can", sizeAmount: 12, sizeUnit: "oz")
        local.expirationDate = Date(timeIntervalSince1970: 100_000)
        local.purchaseDate = Date(timeIntervalSince1970: 10_000)
        local.subZone = "Door"
        local.brand = "Previous brand"
        local.barcode = "123456"
        local.parQuantity = 4
        local.imageData = Data([42])
        var peer = LocalInventoryItem(name: "Black beans", level: 0.6, zone: "Fridge", quantity: 2)
        peer.id = local.id
        peer.updatedAt = 20
        peer.lastWriterID = "peer"

        let merged = local.applyingHouseholdFields(from: peer)
        XCTAssertEqual(merged.id, local.id)
        XCTAssertEqual(merged.name, peer.name)
        XCTAssertEqual(merged.quantity, 2)
        XCTAssertEqual(merged.level, 0.6)
        XCTAssertNil(merged.brand)
        XCTAssertEqual(merged.updatedAt, 20)
        XCTAssertEqual(merged.lastWriterID, "peer")
        XCTAssertEqual(merged.expirationDate, local.expirationDate)
        XCTAssertEqual(merged.purchaseDate, local.purchaseDate)
        XCTAssertEqual(merged.containerType, "can")
        XCTAssertEqual(merged.sizeAmount, 12)
        XCTAssertEqual(merged.sizeUnit, "oz")
        XCTAssertEqual(merged.barcode, local.barcode)
        XCTAssertEqual(merged.imageData, local.imageData)
        XCTAssertEqual(merged.parQuantity, 4)
        XCTAssertEqual(merged.subZone, "Door")
        XCTAssertEqual(try JSONDecoder().decode(LocalInventoryItem.self, from: JSONEncoder().encode(merged)), merged)

        peer.storageCategory = .pantry
        let moved = local.applyingHouseholdFields(from: peer)
        XCTAssertEqual(moved.storageCategory, .pantry)
        XCTAssertNil(moved.subZone)
        XCTAssertEqual(moved.expirationDate, local.expirationDate)
    }
}
