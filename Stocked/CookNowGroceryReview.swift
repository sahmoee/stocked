import Foundation

/// Preview derived locally from current stock, classification, and list choices.
@MainActor
enum CookNowGroceryReview {
    static func draft(for classified: ClassifiedRecipe,
                      inventory: [LocalInventoryItem], listed: [String],
                      servingScale: Double) -> [ReadyGroceryItem] {
        guard classified.readiness != .excluded, servingScale.isFinite, servingScale > 0 else { return [] }
        let ingredients = classified.recipe.ingredients.compactMap { ingredient -> RecipeIngredient? in
            guard let amount = ingredient.quantity else { return ingredient }
            let scaled = amount * servingScale
            guard scaled.isFinite, scaled > 0 else { return nil }
            var item = ingredient
            item.quantity = scaled
            return item
        }
        let lines = FinderData.quantityLines(ingredients, inventory: inventory)
        return ReadyGroceryItem.draft(lines: lines, resolutions: classified.resolutions, listed: listed)
    }

    static func verified(_ reviewed: [ReadyGroceryItem], against current: [ReadyGroceryItem]) -> [ReadyGroceryItem] {
        !reviewed.isEmpty && reviewed == current ? reviewed : []
    }
}
