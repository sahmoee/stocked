import Foundation

/// Preview derived locally from current stock, classification, and list choices.
@MainActor
enum CookNowGroceryReview {
    static func draft(for classified: ClassifiedRecipe,
                      inventory: [LocalInventoryItem], listed: [String],
                      servingScale: Double) -> [ReadyGroceryItem] {
        guard classified.readiness != .excluded, servingScale.isFinite, servingScale > 0 else { return [] }
        let lines = FinderData.quantityLines(classified.recipe.ingredients, inventory: inventory)
        return ReadyGroceryItem.draft(lines: lines, resolutions: classified.resolutions, listed: listed)
    }

    static func verified(_ reviewed: [ReadyGroceryItem], against current: [ReadyGroceryItem]) -> [ReadyGroceryItem] {
        !reviewed.isEmpty && reviewed == current ? reviewed : []
    }
}
