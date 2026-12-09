import XCTest
import SwiftUI
@testable import Stocked

@MainActor
final class RecipePhotoPlumbingTests: XCTestCase {
    func testRecipeHeroForwardsURLAndPersonalPhotoToSharedLoader() throws {
        let url = "https://example.com/chicken-wings.jpg"
        let data = Data([1, 2, 3])
        let hero = RecipeHeroImage(imageData: data, imageURL: url, recipeName: "Chicken Wings", height: 180)
        let child = try XCTUnwrap(hero.body as? CachedAsyncImage)
        XCTAssertEqual(child.url, url)
        XCTAssertEqual(child.imageData, data)
        XCTAssertEqual(child.height, 180)
        XCTAssertEqual(child.resolveName, "Chicken Wings")
    }

    func testRetainedPhotoRejectsDifferentValidBytesAndRepairsOnResave() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let original = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC"))
        let other = try XCTUnwrap(Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYPgPAAEDAQAIicLsAAAAAElFTkSuQmCC"))
        XCTAssertTrue(RecipeMediaStore.isDecodableImage(other))
        let saved = try RecipeMediaStore(rootDirectory: directory).retain(original)
        guard case .retained(let key, let file) = saved else { return XCTFail("Expected a retained photo") }
        let reopened = RecipeMediaStore(rootDirectory: directory)
        XCTAssertEqual(try reopened.retainedData(for: key.absoluteString), original)

        try other.write(to: file, options: .atomic)
        XCTAssertEqual(reopened.validateReference(key.absoluteString), .failure(.retainedAssetInvalid))
        XCTAssertThrowsError(try reopened.retainedData(for: key.absoluteString)) {
            XCTAssertEqual($0 as? RecipeMediaFailure, .retainedAssetInvalid)
        }

        XCTAssertEqual(try reopened.retain(original), saved)
        XCTAssertEqual(try reopened.retainedData(for: key.absoluteString), original)
    }
}
