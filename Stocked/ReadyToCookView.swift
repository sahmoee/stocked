// ReadyToCookView.swift — "Ready to Cook Now" tab. Extracted from RecipeVaultViews.swift
import SwiftUI
import PhotosUI

private struct ReadyRecipe: Identifiable {
    let id: UUID
    let title: String
    let ingredients: [String]
    let source: String
    let score: Int
    let classified: ClassifiedRecipe
    let substitutions: [String]
    var missing: [String] { classified.missingNames }
    var unconfirmed: [String] {
        classified.resolutions.compactMap { if case .unconfirmed = $0.status { return $0.name }; return nil }
    }
    var isReady: Bool { classified.canShowReadyWithoutPlanChanges }
    let substitutionsNeedReview: Bool
    let imageURL: String?
    let imageData: Data?
}

struct ReadyToCoookNowView: View {
    var onBrowseOnline: () -> Void = {}
    var onAddRecipe: () -> Void = {}
    @Environment(AppSession.self) var session

    // Async ready recipes — computed in background, not on main thread (#18)
    @State private var cachedReadyRecipes: [ReadyRecipe] = []
    @State private var isComputingReady = false
    @State private var isGeneratingRecipe = false
    @State private var generationMessage: String?

    // Trigger recompute when anything that affects readiness changes. Item IDs alone aren't
    // enough — readiness is computed from the pantry NAMES (pantrySet) and the recipe
    // collections, so editing/restocking an item or adding a recipe must also refresh.
    private var inventoryFingerprint: String {
        CookNowCompute.revisionKey(store: session.guestStore, session: nil)
    }

    // #12: lastComputedFingerprint guards against recompute when nothing changed
    @State private var lastComputedFingerprint: String = ""

    func computeReadyRecipes() async {
        let fp = inventoryFingerprint
        guard fp != lastComputedFingerprint else { return }
        isComputingReady = true
        defer { if !Task.isCancelled { isComputingReady = false } }
        guard !session.guestStore.pantrySet.isEmpty else { cachedReadyRecipes = []; return }

        // Use the same full catalog and classifier as Cook Now. This automatically includes
        // saved recipes, newly generated recipes, and newly synced Mac/Discover recipes, and
        // resolves in-stock substitutions before deciding how many ingredients are missing.
        guard let snapshot = await CookNowCompute.runYielding(store: session.guestStore, session: nil),
              !Task.isCancelled else { return }
        lastComputedFingerprint = fp
        let ownIDs = Set(session.guestStore.userRecipes.map(\.id))
        let generatedIDs = Set(session.guestStore.savedGeneratedRecipes.map {
            RecipeAdapter.userRecipe(from: $0).id
        })
        let allowed = snapshot.classified.filter { $0.readiness != .excluded }
        let close = allowed.filter { $0.unresolvedCount <= 5 }
        // Don't show an empty screen merely because every safe match needs
        // more than five ingredients. Bound the fallback before making rows.
        let candidates = close.isEmpty ? Array(allowed.sorted { lhs, rhs in
            if lhs.unresolvedCount != rhs.unresolvedCount { return lhs.unresolvedCount < rhs.unresolvedCount }
            if lhs.exactCount != rhs.exactCount { return lhs.exactCount > rhs.exactCount }
            return lhs.recipe.id.uuidString < rhs.recipe.id.uuidString
        }.prefix(8)) : close
        let result = candidates.map { classified -> ReadyRecipe in
            var substitutions: [String] = []
            var needsReview = false
            for resolution in classified.resolutions {
                switch resolution.status {
                case .substituted(let substitute):
                    substitutions.append("\(resolution.name) → \(substitute)")
                case .substituteNeedsReview(let suggestion):
                    substitutions.append("\(resolution.name) → \(suggestion)")
                    needsReview = true
                default: break
                }
            }
            let required = classified.resolutions.filter {
                if case .optional = $0.status { return false }
                return true
            }.count
            let score = required == 0 ? 0
                : Int(Double(classified.exactCount + classified.substitutionCount) / Double(required) * 100)
            let source: String
            if ownIDs.contains(classified.recipe.id) { source = "My Recipes" }
            else if generatedIDs.contains(classified.recipe.id) { source = "AI Generated" }
            else { source = "Recipe Database" }
            return ReadyRecipe(
                id: classified.recipe.id,
                title: classified.recipe.title,
                ingredients: classified.recipe.ingredientNames,
                source: source,
                score: score,
                classified: classified,
                substitutions: substitutions,
                substitutionsNeedReview: needsReview,
                imageURL: classified.recipe.imageURL, imageData: classified.recipe.imageData
            )
        }.sorted {
            if $0.isReady != $1.isReady { return $0.isReady }
            if $0.classified.unresolvedCount != $1.classified.unresolvedCount {
                return $0.classified.unresolvedCount < $1.classified.unresolvedCount
            }
            return $0.score > $1.score
        }

        cachedReadyRecipes = result
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if session.guestStore.inventoryItems.isEmpty {
                StockedEmptyState(
                    icon: "🧊", title: "Pantry is empty",
                    subtitle: "Browse recipes now, or add ingredients to see what you can make.",
                    ctaLabel: "Browse Recipes", onCTA: onBrowseOnline,
                    tips: ["Scan a barcode to add items instantly",
                           "Use the receipt scanner after grocery shopping",
                           "Manually add staples like rice, pasta and oil"]
                ).padding(.top, 16)
            } else {
                ReadyToCoookContent(
                    cachedReadyRecipes: cachedReadyRecipes,
                    isComputingReady: isComputingReady,
                    isGeneratingRecipe: isGeneratingRecipe,
                    generationMessage: generationMessage,
                    onGenerateRecipe: generateRecipe,
                    onBrowseOnline: onBrowseOnline
                )
            }
        }
        // Single source of truth for (re)computing: .task(id:) runs once on appear and
        // re-runs ONLY when the inventory fingerprint actually changes, automatically
        // cancelling any in-flight run. This replaces the old .task + .onChange(+Task)
        // pair, which could feed back into itself (render → onChange → Task → state change
        // → render …) and allocate unbounded memory until the OS killed the app on iPad.
        .task(id: inventoryFingerprint) {
            await computeReadyRecipes()
            // Ensure the Browse pool is loaded so Ready to Cook reflects the same recipes. When
            // it populates, the fingerprint (which includes the Browse count) changes and this
            // task re-runs once to fold the now-makeable recipes in.
            if OnlineRecipesLoader.shared.recipes.isEmpty {
                OnlineRecipesLoader.shared.loadIfNeeded()
            }
        }
    }

    private func generateRecipe() {
        guard !isGeneratingRecipe else { return }
        isGeneratingRecipe = true
        generationMessage = nil
        Task {
            let savedID = await MealsReadyNowGenerator.shared.generateAndStore(in: session.guestStore)
            generationMessage = savedID == nil
                ? "Couldn't create a recipe right now. Check your connection and try again."
                : "Created and saved a recipe from your inventory."
            isGeneratingRecipe = false
        }
    }
}

// MARK: - Ready to Cook content (extracted to fix type-check timeout)
private struct ReadyToCoookContent: View {
    @Environment(AppSession.self) var session
    @Environment(\.stockedLayout) private var layoutMetrics
    let cachedReadyRecipes: [ReadyRecipe]
    let isComputingReady: Bool
    let isGeneratingRecipe: Bool
    let generationMessage: String?
    let onGenerateRecipe: () -> Void
    let onBrowseOnline: () -> Void

    private var readyNow: Int { cachedReadyRecipes.filter(\.isReady).count }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            let headerLayout = layoutMetrics.prefersVerticalControls || layoutMetrics.isAccessibilityText
                ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                : AnyLayout(HStackLayout(spacing: 12))
            headerLayout {
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(readyNow) ready now · \(cachedReadyRecipes.count) total")
                        .scaledFont(13, weight: .bold)
                        .foregroundStyle(session.themeSecondaryText)
                    Text(readyNow == 0 && !cachedReadyRecipes.isEmpty
                         ? "Closest matches · check what you still need"
                         : "Recipes you can make now come first")
                        .scaledFont(11)
                        .foregroundStyle(session.themeSecondaryText)
                }
                Spacer()
                if isComputingReady {
                    ProgressView().tint(Color.stockedGold).scaleEffect(0.75)
                }
                Button(action: onGenerateRecipe) {
                    Label(isGeneratingRecipe ? "Creating…" : "Create from inventory",
                          systemImage: "sparkles")
                        .scaledFont(12, weight: .bold)
                }
                .stockedSecondary(accent: session.themeTextColor)
                .disabled(isGeneratingRecipe)
            }
            .padding(.horizontal, 24).padding(.bottom, 10)

            if let generationMessage {
                Text(generationMessage)
                    .scaledFont(11, weight: .semibold)
                    .foregroundStyle(session.themeTextColor.opacity(0.7))
                    .padding(.horizontal, 24)
                    .padding(.bottom, 8)
            }

            if cachedReadyRecipes.isEmpty && !isComputingReady {
                StockedEmptyState(
                    icon: "🔍", title: "No matches yet",
                    subtitle: "No recipes in this view match your current kitchen and filters. You can browse the catalogue separately.",
                    ctaLabel: "Browse Online", onCTA: onBrowseOnline,
                    tips: ["Add pantry items to see matching recipes",
                           "Tap Browse Online to find something new"]
                ).padding(.top, 16)
            } else {
                ScrollView(showsIndicators: false) {
                    LazyVStack(spacing: 10) {
                        // Unique id per row (title+source+index) — duplicate titles across
                        // sources would otherwise collide as SwiftUI IDs and thrash diffing.
                        ForEach(cachedReadyRecipes) { recipe in
                            ReadyToCoookRecipeRow(recipe: recipe)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 20)
                }
            }
        }
    }
}

// MARK: - Consistent recipe icon for list rows
// This list deliberately avoids mixing food photography with ingredient emoji fallbacks.
// Every recipe receives the same neutral symbol so the visual hierarchy stays cohesive.
private struct ReadyToCookThumb: View {
    @Environment(AppSession.self) private var session
    let isReady: Bool

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd)
                .fill(Color.stockedGold.opacity(0.12))
                .frame(width: 52, height: 52)
                .overlay {
                    Image(systemName: "fork.knife")
                        .scaledFont(21, weight: .semibold)
                        .foregroundStyle(Color.stockedAccentInk)
                }
                .overlay {
                    RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd)
                        .stroke(Color.stockedGold.opacity(0.18), lineWidth: 1)
                }
            if isReady {
                Image(systemName: "checkmark.circle.fill")
                    .scaledFont(16)
                    .foregroundStyle(Color.stockedSuccessInk)
                    .background(Circle().fill(session.themeCardColor).frame(width: 16, height: 16))
                    .padding(3)
            }
        }
    }
}

// MARK: - Individual ready-to-cook recipe row
private struct ReadyToCoookRecipeRow: View {
    @Environment(AppSession.self) var session
    let recipe: ReadyRecipe
    @State private var groceryReview: [ReadyGroceryItem] = []
    @State private var showGroceryReview = false
    @State private var groceryMessage: String?

    private var isReady: Bool { recipe.isReady }
    private var pct: Int { recipe.score }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
          NavigationLink(destination: RecipeOverviewView(
            title: recipe.title, servings: 2, ingredients: recipe.ingredients,
            imageURL: recipe.imageURL, imageData: recipe.imageData)
        ) {
            HStack(spacing: 14) {
                iconView
                infoView
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .scaledFont(12)
                    .foregroundStyle(session.themeTextColor.opacity(0.7))
            }
            .padding(14)
            .background(rowBackground)
            .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
            .overlay(rowOverlay)
            .contentShape(Rectangle())
        }
          .buttonStyle(.plain)
          if canReviewGrocery && HouseholdSync.shared.can(.groceryAdd) {
              Button("Review Grocery Items", systemImage: "cart.badge.plus") {
                  groceryReview = currentGroceryDraft()
                  if groceryReview.isEmpty {
                      groceryMessage = "No confirmed shortages to add right now."
                  } else {
                      showGroceryReview = true
                  }
              }
              .stockedSecondary(accent: session.themeTextColor)
          }
          if let groceryMessage {
              Text(groceryMessage).font(.stocked(.footnote))
                  .foregroundStyle(session.themeSecondaryText)
          }
        }
        .alert("Add these to Grocery?", isPresented: $showGroceryReview) {
            Button("Cancel", role: .cancel) {}
            Button("Add to Grocery") { addReviewedGrocery() }
        } message: {
            Text(groceryReview.map(\.display).joined(separator: "\n"))
        }
    }

    private var canReviewGrocery: Bool {
        !recipe.missing.isEmpty || recipe.classified.recipe.ingredients.contains {
            !$0.isOptional && $0.quantity.map { $0.isFinite && $0 > 0 } == true
        }
    }

    private func currentGroceryDraft() -> [ReadyGroceryItem] {
        let store = session.guestStore
        let current = CookNowCompute.classify(recipe: recipe.classified.recipe, store: store, session: nil)
        guard current.readiness != .excluded else { return [] }
        let lines = FinderData.quantityLines(current.recipe.ingredients, inventory: store.inventoryItems)
        return ReadyGroceryItem.draft(lines: lines, resolutions: current.resolutions,
                                     listed: store.groceryItems.map(\.name))
    }

    private func addReviewedGrocery() {
        guard HouseholdSync.shared.myCanEdit, HouseholdSync.shared.authorize(.groceryAdd) else { return }
        guard !groceryReview.isEmpty, groceryReview == currentGroceryDraft() else {
            groceryMessage = "Your kitchen or list changed. Review what’s missing again."
            return
        }
        let store = session.guestStore
        let additions = groceryReview.map {
            LocalGroceryItem(quantity: $0.count, name: $0.name, isRecommended: true,
                             recipeSource: recipe.title, sizeText: $0.size)
        }
        store.groceryItems.append(contentsOf: additions)
        let count = additions.count
        groceryMessage = count == 1 ? "Added 1 item to Grocery." : "Added \(count) items to Grocery."
        HapticManager.success()
    }

    private var iconView: some View {
        ReadyToCookThumb(isReady: isReady)
    }

    private var infoView: some View {
        VStack(alignment: .leading, spacing: 5) {
            // Title + source
            HStack(spacing: 6) {
                Text(recipe.title.recipeDisplayTitle)
                    .scaledFont(15, weight: .semibold, design: .serif)
                    .foregroundStyle(session.themeTextColor)
                    .fixedSize(horizontal: false, vertical: true)
                Text(recipe.source)
                    .scaledFont(9, weight: .bold)
                    .foregroundStyle(Color.stockedAccentInk)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(Color.stockedGold.opacity(0.12))
                    .clipShape(Capsule())
            }
            // Progress bar + pill
            HStack(spacing: 8) {
                // Fixed 70pt track — fill sized directly from pct (no GeometryReader)
                ZStack(alignment: .leading) {
                    RoundedRectangle(cornerRadius: 2)
                        .fill(Color.stockedCharcoal.opacity(0.12))
                    RoundedRectangle(cornerRadius: 2)
                        .fill(isReady ? Color.stockedGold : Color.stockedGold.opacity(0.5))
                        .frame(width: max(0, 70 * CGFloat(pct) / 100))
                }
                .frame(width: 70, height: 4)

                statusPill
            }
            // Missing ingredients
            if !recipe.missing.isEmpty {
                let shown = recipe.missing.prefix(2).joined(separator: ", ")
                let extra = recipe.missing.count > 2 ? " +\(recipe.missing.count - 2)" : ""
                Text("Need: \(shown)\(extra)")
                    .scaledFont(10)
                    .foregroundStyle(session.themeTextColor.opacity(0.7))
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !recipe.unconfirmed.isEmpty {
                Text("Check: \(recipe.unconfirmed.prefix(2).joined(separator: ", "))")
                    .scaledFont(10)
                    .foregroundStyle(session.themeSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !recipe.substitutions.isEmpty {
                Text((recipe.substitutionsNeedReview ? "Review swap: " : "Using swap: ")
                     + recipe.substitutions.prefix(2).joined(separator: ", "))
                    .scaledFont(10, weight: .semibold)
                    .foregroundStyle(Color.stockedAccentInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var statusPill: some View {
        Group {
            if recipe.substitutionsNeedReview {
                Text("Review Swap")
                    .scaledFont(9, weight: .bold)
                    .foregroundStyle(Color.stockedAccentInk)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Color.stockedGold.opacity(0.14))
                    .clipShape(Capsule())
            } else if isReady {
                Text(recipe.classified.readiness == .readyWithSwap ? "Ready with Swap" : "Ready Now")
                    .scaledFont(9, weight: .bold)
                    .foregroundStyle(Color.stockedWhite)
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Color.stockedGold)
                    .clipShape(Capsule())
            } else {
                Text(recipe.classified.usesReservedIngredients ? "Uses Reserved Food"
                     : recipe.unconfirmed.isEmpty && !recipe.missing.isEmpty ? "\(recipe.missing.count) Short" : "Check Ingredients")
                    .scaledFont(9, weight: .semibold)
                    .foregroundStyle(session.themeTextColor.opacity(0.7))
                    .padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Color.stockedCharcoal.opacity(0.1))
                    .clipShape(Capsule())
            }
        }
    }

    private var rowBackground: Color {
        if isReady {
            return session.isDarkMode ? Color.stockedGold.opacity(0.08) : Color.stockedGold.opacity(0.07)
        }
        return session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.3)
    }

    @ViewBuilder
    private var rowOverlay: some View {
        if isReady {
            RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd)
                .stroke(Color.stockedGold.opacity(0.3), lineWidth: 1)
        }
    }
}


// A conservative draft: never update an existing list entry or guess amounts
// for a possible swap, mixed unit, or multiple ambiguous recipe lines.
nonisolated struct ReadyGroceryItem: Equatable, Sendable {
    var name: String
    var count: Int = 1
    var size: String = ""
    var display: String {
        if !size.isEmpty { return "\(size) \(name)" }
        return count == 1 ? name : "\(count) × \(name)"
    }

    @MainActor
    static func draft(lines: [(ingredient: RecipeIngredient, line: FinderQuantityPool.Line)],
                      resolutions: [IngredientResolution], listed: [String]) -> [ReadyGroceryItem] {
        var out: [ReadyGroceryItem] = []
        for (ingredient, line) in lines {
            let name = ingredient.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty,
                  !GroceryDedup.isDuplicate(name, in: listed),
                  !GroceryDedup.isDuplicate(name, in: out.map(\.name)),
                  lines.filter({ GroceryDedup.isDuplicate(name, in: [$0.ingredient.name]) }).count == 1 else { continue }
            let matches = resolutions.filter { GroceryDedup.isDuplicate(name, in: [$0.name]) }
            guard matches.count == 1, let status = matches.first?.status else { continue }
            switch (status, line) {
            case (.inStock, .shortfall(let family, let amount)),
                 (.missing, .shortfall(let family, let amount)):
                guard amount.isFinite && amount > 0 else { continue }
                switch family {
                case "count" where amount <= 10_000:
                    out.append(.init(name: name, count: Int(amount.rounded(.up))))
                case "weight" where amount <= 1_000_000, "volume" where amount <= 1_000_000:
                    let unit = family == "weight" ? "g" : "mL"
                    let rounded = (amount * 100).rounded(.up) / 100
                    out.append(.init(name: name, size: "\(rounded.clean) \(unit)"))
                default: break
                }
            case (.missing, .missingUnmeasured):
                out.append(.init(name: name))
            default: break
            }
        }
        return out
    }
}
