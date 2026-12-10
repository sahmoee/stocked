// StockedRecipeDetailRouting.swift — every recipe opens in the native Stocked recipe page.
//
// Created, imported, catalogue (approved or linked) and online recipes all present through
// UserRecipeDetailView: Start Cooking, Ingredients / Directions / More Info, Save to My
// Collection for recipes that aren't saved yet. Source credit is shown as text; there is no
// "view original" browser hand-off.

import SwiftUI

enum StockedRecipeDetail {
    /// Online feed recipe (TheMealDB, database suggestions) as a native Stocked recipe.
    static func recipe(from online: OnlineRecipe) -> UserRecipe {
        var recipe = RecipeAdapter.userRecipe(from: online)
        if recipe.sourceName?.isEmpty ?? true, !online.source.isEmpty { recipe.sourceName = online.source }
        return recipe
    }
}

/// The native recipe page inside a sheet: its own navigation stack plus a Close button.
struct StockedRecipeSheet: View {
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    let recipe: UserRecipe
    let knownTotalTime: String?

    init(recipe: UserRecipe, knownTotalTime: String? = nil) {
        self.recipe = recipe
        self.knownTotalTime = knownTotalTime
    }

    var body: some View {
        NavigationStack {
            UserRecipeDetailView(recipe: recipe, knownTotalTime: knownTotalTime)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Close", systemImage: "xmark") { dismiss() }
                    }
                }
        }
        .environment(session)
    }
}
