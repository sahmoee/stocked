import SwiftUI

// Tips name the actual controls and describe one useful action at a time.
// Use a spotlight only when the destination has a stable, visible anchor.
enum InventoryCoachmarks {
    static let steps: [CoachmarkStep] = [
        .spotlight("inv.categories", title: "Find what you have",
                   body: "Choose a kitchen category to see what’s already there."),
        .spotlight("inv.expiring", title: "Use these first",
                   body: "Open Expiring Soon to see which items need attention.")
    ]
}

enum RecipeCoachmarks {
    static let steps: [CoachmarkStep] = [
        .spotlight("recipes.hub", title: "Find a meal for tonight",
                   body: "Open Ready to Cook for ideas that match your kitchen, or My Collection for saved recipes."),
        .card(title: "Narrow down your search",
              body: "Use Find a Recipe to look for an ingredient, a meal, or something that suits your preferences.")
    ]
}

enum GroceryCoachmarks {
    static let steps: [CoachmarkStep] = [
        .spotlight("grocery.segments", title: "Check off what you buy",
                   body: "Use To Buy and Bought to see what’s still on your list."),
        .card(title: "Update your kitchen after shopping",
              body: "Review the items you bought before adding them to Kitchen.")
    ]
}

enum CookCoachmarks {
    static let steps: [CoachmarkStep] = [
        .spotlight("cook.now", title: "Cook with what you have",
                   body: "Start with Cook Now. Open Expiring Soon or pick an ingredient to build a meal around it."),
        .spotlight("cook.later", title: "Plan a meal for later",
                   body: "Use Cook Later to plan meals, check what you need, and make a prep list.")
    ]
}

enum HomeCoachmarks {
    static let steps: [CoachmarkStep] = [
        .spotlight("home.greeting", title: "Start with your kitchen",
                   body: "Add a few foods you already have. Stocked uses them to suggest meals and flag what needs using."),
        .spotlight("shell.title", title: "Open your Daily Brief",
                   body: "Tap Stocked at the top to see what’s expiring, what’s low, and what you might cook."),
        .card(title: "Keep your shortcuts handy",
              body: "Tap Edit next to Your shortcuts to move, resize, or remove tiles.")
    ]
}
