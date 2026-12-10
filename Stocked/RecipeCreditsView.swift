import SwiftUI

struct RecipeCreditsView: View {
    @Environment(AppSession.self) private var session
    let recipe: UserRecipe
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Credit as text. Recipes are native to Stocked; no hand-off to the original page.
            if let name = recipe.sourceName, !name.isEmpty {
                Text("Source: \(name)")
            } else if let host = RecipeBrowserPolicy.url(recipe.attributedSourceURL ?? "")?.host {
                Text("Source: \(host.replacingOccurrences(of: "www.", with: ""))")
            }
            if let author = recipe.author, !author.isEmpty { Text("Recipe by \(author)") }
            if let credit = recipe.imageAttribution, !credit.isEmpty { Text("Photo: \(credit)") }
            if let license = recipe.license, !license.isEmpty {
                Text("Source license: \(license)")
                if let url = RecipeBrowserPolicy.url(license) { Link("Read source license", destination: url) }
            }
        }.font(.caption).foregroundStyle(session.themeSecondaryText)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
