// UserRecipeViews.swift — UserRecipeCard, UserRecipeDetailView, RecipeSubstitutionsSection, RecipeKitchenTipsSection.
// Split out of ReadyToCookView.swift (Build 189, code-health refactor #1). No logic changes.
import SwiftUI
import PhotosUI

// MARK: - User Recipe Card (with internet image)
struct UserRecipeCard: View {
    @Environment(AppSession.self) var session
    let recipe: UserRecipe
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                RecipeHeroImage(
                    imageData: recipe.imageData,
                    imageURL: recipe.imageURL,
                    recipeName: recipe.title,
                    height: RecipeCardStyle.imageHeight
                )
                    .frame(height: RecipeCardStyle.imageHeight).clipped()
                // Tip overlay
                if recipe.imageData == nil {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            Image(systemName: "camera.fill").scaledFont(10)
                                .foregroundStyle(Color.stockedWhite.opacity(0.7))
                                .padding(6)
                                .background(Color.black.opacity(0.4))
                                .clipShape(Circle())
                                .padding(6)
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 10) {
                Text(recipe.title.recipeDisplayTitle).scaledFont(RecipeCardStyle.titleSize, weight: .semibold, design: .serif)
                    .foregroundStyle(session.themeTextColor).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 6) {
                    if !recipe.cookTime.isEmpty {
                        Text(recipe.cookTime).scaledFont(RecipeCardStyle.metadataSize).foregroundStyle(session.themeSecondaryText)
                    }
                    if !recipe.difficulty.isEmpty {
                        Text("·").foregroundStyle(session.themeTextColor.opacity(0.7))
                        Text(recipe.difficulty).scaledFont(RecipeCardStyle.metadataSize).foregroundStyle(session.themeSecondaryText)
                    }
                }
            }
            .padding(RecipeCardStyle.padding)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RecipeCardStyle.surface(isDark: session.isDarkMode))
        }
        .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
        .overlay {
            RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd)
                .stroke(session.themeContrastAccent.opacity(0.34), lineWidth: 1.25)
        }
        .shadow(color: .black.opacity(0.07), radius: 4, y: 2)
        .a11yRow(recipeAccessibilitySummary, hint: "Opens recipe")
    }

    private var recipeAccessibilitySummary: String {
        [recipe.title, recipe.sourceName ?? "", recipe.cookTime, recipe.cuisine]
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .joined(separator: ", ")
    }
}

// MARK: - User Recipe Detail View
struct UserRecipeDetailView: View {
    @Environment(AppSession.self) var session
    @Environment(\.dismiss) var dismiss
    @State var recipe: UserRecipe
    private let reviewGroceryShortages: Bool
    @State private var reviewedGroceryDraft: [ReadyGroceryItem] = []
    @State private var showGroceryReview = false
    @State private var showSubstitutions      = false
    @State private var substitutionScrollTarget: String? = nil
    @State private var scaledServings: Int
    @State private var showGroceryPushAlert   = false
    @State private var groceryPushCount       = 0
    @State private var showNotesEdit          = false
    @State private var showOriginalRecipe = false
    @State private var notesText              = ""
    @State private var showRenameAlert        = false
    @State private var renameText             = ""
    @State private var showDeleteConfirm      = false
    @State private var planningContext: CookLaterContext? = nil
    // #9 live cooking — per-recipe step timers (notification + Live Activity backed).
    @State private var timerEngine            = StepTimerEngine()
    // AI instruction cleanup — sends the recipe through the Worker's recipe branch
    // (same one imports use) and replaces the steps with the corrected set.
    @State private var aiFixing               = false
    @State private var aiFixingIngredients    = false
    @State private var detailMetrics          = UserRecipeDetailMetrics.empty
    @State private var substitutionIngredientIDs: Set<UUID> = []
    @State private var substitutionPickerIngredient: RecipeIngredient? = nil
    @State private var recipeSection: RecipeEditorialSection = .ingredients

    // ── Cook Now integration (Direction B) ────────────────────────
    // Present only when a CookNowSession is in the environment (the user
    // arrived through the Cook flow). The vault/browse path renders exactly
    // as before because cookSession is nil there.
    @Environment(CookNowSession.self) private var cookSession: CookNowSession?
    @State private var cookClassification: ClassifiedRecipe? = nil
    @State private var showKitchenCheck = false
    @State private var showSubReview = false

    // Steps as shown: trimmed, with blank entries dropped so imported or hand-entered
    // recipes never render empty numbered rows (e.g. a bare "2" with no text).
    private var displaySteps: [String] {
        recipe.instructions
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    init(recipe: UserRecipe, reviewGroceryShortages: Bool = false) {
        self.reviewGroceryShortages = reviewGroceryShortages
        self._recipe         = State(initialValue: recipe)
        self._scaledServings = State(initialValue: recipe.servings)
        self._notesText      = State(initialValue: recipe.notes)
    }

    // Scale factor vs original servings
    private var scaleFactor: Double {
        guard recipe.servings > 0 else { return 1 }
        return Double(scaledServings) / Double(recipe.servings)
    }

    // Cook history line
    private var cookHistoryLabel: String? {
        guard recipe.cookCount > 0 else { return nil }
        let dateStr = recipe.lastCooked.map { StockedFormatters.mediumDate.string(from: $0) } ?? ""
        return recipe.cookCount == 1
            ? "Made once\(dateStr.isEmpty ? "" : " · \(dateStr)")"
            : "Made \(recipe.cookCount)× · Last \(dateStr)"
    }

    private var averageRating: Double? { detailMetrics.averageRating }

    // Nutrition is precomputed once per original serving. The live stepper only applies a
    // cheap multiplier, so changing servings no longer reparses every ingredient.
    private var nutritionSummary: (cal: Int, protein: Double, carbs: Double, fat: Double)? {
        guard let calories = detailMetrics.calories else { return nil }
        return (
            cal: Int(calories * scaleFactor),
            protein: (detailMetrics.protein * scaleFactor).rounded(toPlaces: 1),
            carbs: (detailMetrics.carbs * scaleFactor).rounded(toPlaces: 1),
            fat: (detailMetrics.fat * scaleFactor).rounded(toPlaces: 1)
        )
    }

    var body: some View {
        detailContent
            .alert("Add these to Grocery?", isPresented: $showGroceryReview) {
                Button("Cancel", role: .cancel) { reviewedGroceryDraft = [] }
                Button("Add to Grocery") { confirmGroceryReview() }
            } message: {
                Text(reviewedGroceryDraft.map(\.display).joined(separator: "\n"))
            }
            .onAppear {
                session.recordRecipeView(recipe.id)   // #240 — Recently Viewed
                // Cook Now: the session's serving choice carries into this
                // screen's existing scaling — set once, user can still adjust.
                if let cs = cookSession { scaledServings = max(1, cs.servings) }
                recomputeCookClassification()
                // #9 — context for step timers surfaced on the Lock Screen / Dynamic Island.
                timerEngine.recipeTitle = recipe.title
                timerEngine.totalSteps  = displaySteps.count
                refreshSubstitutionAvailability()
            }
            .task(id: "\(recipe.id.uuidString)-\(recipe.updatedAt)-\(session.guestStore.pastMeals.count)-\(session.guestStore.priceHistory.count)") {
                detailMetrics = await UserRecipeMetricsCache.shared.metrics(
                    recipe: recipe, pastMeals: session.guestStore.pastMeals,
                    priceHistory: session.guestStore.priceHistory)
            }
            .navigationTitle(recipe.title.recipeDisplayTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(session.themeBgColor, for: .navigationBar)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbarColorScheme(session.isDarkMode ? .dark : .light, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    RecipeEditorialNavigationTitle(title: recipe.title.recipeDisplayTitle)
                }
                recipeOptionsToolbar
            }
            .stockedSheet(isPresented: $showOriginalRecipe) {
                if let url = RecipeBrowserPolicy.url(recipe.attributedSourceURL ?? "") { RecipeBrowserView(initialURL: url) }
            }
            .onChange(of: session.guestStore.inventoryRevision) { _, _ in recomputeCookClassification() }
            .navigationDestination(isPresented: $showKitchenCheck) {
                KitchenCheckView(recipe: recipe)
            }
            .stockedSheet(isPresented: $showSubReview, onDismiss: { recomputeCookClassification() }) {
                SubstitutionReviewSheet(recipe: recipe)
                    .environment(session)
            }
            .stockedSheet(item: $substitutionPickerIngredient) { ingredient in
                RecipeSubstitutionPickerSheet(
                    ingredient: ingredient,
                    allowsCookOnly: cookSession != nil,
                    onReplaceRecipe: { applySubstitution($0, to: ingredient, permanent: true) },
                    onUseForCook: { applySubstitution($0, to: ingredient, permanent: false) }
                )
                .environment(session)
            }
            .stockedSheet(item: $planningContext) { context in
                NavigationStack {
                    CookLaterWorkspaceView(context: context).environment(session)
                }
            }
            .alert("Rename Recipe", isPresented: $showRenameAlert) {
                TextField("Recipe name", text: $renameText)
                Button("Cancel", role: .cancel) { }
                Button("Save") {
                    let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    recipe.title = trimmed
                    session.guestStore.renameUserRecipe(id: recipe.id, name: trimmed)
                }
            } message: {
                Text("This updates the name everywhere in the app.")
            }
            .confirmationDialog("Delete this recipe?", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("Delete Recipe", role: .destructive) {
                    session.guestStore.deleteUserRecipe(id: recipe.id)
                    dismiss()
                }
                Button("Cancel", role: .cancel) { }
            } message: {
                Text("\"\(recipe.title)\" will be removed from your collection. This can't be undone.")
            }
    }

    private func refreshSubstitutionAvailability() {
        let userEntries = session.guestStore.userSubstitutions
        let preferences = session.guestStore.cookingProfile.brandPreferences
        let retailerID = GroceryKnowledgeBase.retailer(matching: session.preferredStore)?.id
        substitutionIngredientIDs = Set(recipe.ingredients.compactMap { ingredient in
            SubstitutionEngine.hasAny(for: ingredient.name, userEntries: userEntries,
                                      brandPreferences: preferences, retailerID: retailerID)
                ? ingredient.id : nil
        })
    }

    private func applySubstitution(_ substitution: Substitution,
                                   to ingredient: RecipeIngredient,
                                   permanent: Bool) {
        let originalName = ingredient.name
        if permanent {
            guard let index = recipe.ingredients.firstIndex(where: { $0.id == ingredient.id }) else { return }
            var updated = recipe
            updated.ingredients[index].name = substitution.substitute
            updated.ingredients[index].brand = nil
            updated.ingredients[index].nutrition = nil
            let provenance = "Substituted for \(originalName.displayNormalized)"
            let existing = updated.ingredients[index].notes?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            updated.ingredients[index].notes = existing.isEmpty ? provenance : "\(existing) · \(provenance)"
            updated.updatedAt = Date().timeIntervalSince1970 * 1000
            session.guestStore.updateUserRecipe(updated)
            recipe = updated
            refreshSubstitutionAvailability()
            ToastCenter.shared.success("Recipe now uses \(substitution.substitute.displayNormalized)")
        } else if let cookSession {
            cookSession.confirmSubstitution(ingredient: originalName, substitute: substitution.substitute)
            cookSession.stage(StagedInventoryChange(
                ingredientName: originalName, kind: .recordSubstitute,
                note: "Used \(substitution.substitute.displayNormalized) instead"))
            ToastCenter.shared.success("Using \(substitution.substitute.displayNormalized) for this cook")
        }
        recomputeCookClassification()
        HapticManager.success()
    }

    @ToolbarContentBuilder
    private var recipeOptionsToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                if !recipe.belongsToMyCollection || !session.guestStore.userRecipes.contains(where: { $0.id == recipe.id }) {
                    Button("Save to My Collection", systemImage: "bookmark", action: saveToCollection)
                }
                if RecipeBrowserPolicy.url(recipe.attributedSourceURL ?? "") != nil {
                    Button("View original recipe", systemImage: "safari") { showOriginalRecipe = true }
                }
                Button { renameText = recipe.title; showRenameAlert = true } label: {
                    Label("Rename", systemImage: "pencil")
                }
                if RecipeImportAI.isAvailable {
                    Button { Task { await fixInstructionsWithAI() } } label: {
                        Label("Clean Up with AI", systemImage: "wand.and.stars")
                    }
                    .disabled(aiFixing)
                }
                Button(role: .destructive) { showDeleteConfirm = true } label: {
                    Label("Delete Recipe", systemImage: "trash")
                }
            } label: {
                Image(systemName: "ellipsis.circle").scaledFont(17, weight: .semibold)
            }
            .accessibilityLabel("Recipe options")
        }
    }

    // ── AI instruction cleanup ─────────────────────────────────────────
    // Reuses the import pipeline: compose the recipe as raw text, send it through the
    // Worker's recipe branch, and adopt the corrected steps. Only the instructions are
    // replaced — title, ingredients, notes, photos, and history are untouched. Any
    // failure (offline, unusable response) leaves the recipe exactly as it was.
    private func fixInstructionsWithAI() async {
        guard !aiFixing else { return }
        aiFixing = true
        defer { aiFixing = false }
        let raw = RecipeImportAI.composeRawText(
            title: recipe.title,
            description: recipe.description,
            ingredients: recipe.ingredients.map { ing in
                ing.amount.isEmpty ? ing.name : "\(ing.amount) \(ing.name)"
            },
            steps: displaySteps)
        guard let ai = await RecipeImportAI.structure(rawText: raw), ai.isUsable else {
            ToastCenter.shared.warning("Couldn't reach the recipe assistant — try again later")
            return
        }
        let cleaned = ai.steps
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else {
            ToastCenter.shared.success("No fixes suggested — steps look good")
            return
        }
        var updated = recipe
        updated.instructions = cleaned
        session.guestStore.updateUserRecipe(updated)
        recipe = updated
        timerEngine.totalSteps = cleaned.count
        HapticManager.light()
        ToastCenter.shared.success("Instructions cleaned up")
    }

    private func fixIngredientsWithAI() async {
        guard !aiFixingIngredients else { return }
        aiFixingIngredients = true
        defer { aiFixingIngredients = false }
        let raw = RecipeImportAI.composeRawText(
            title: recipe.title,
            description: "Repair the ingredient list. Preserve exact quantities, units, preparation notes, and optional ingredients. Remove broken fragments.",
            ingredients: recipe.ingredients.map {
                [$0.amount, $0.name, $0.prep ?? ""].filter { !$0.isEmpty }.joined(separator: " ")
            },
            steps: displaySteps)
        guard let ai = await RecipeImportAI.structure(rawText: raw), !ai.ingredients.isEmpty else {
            ToastCenter.shared.warning("Couldn't repair ingredients — try again later")
            return
        }
        let cleaned = ai.ingredients.filter {
            let name = $0.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.count > 1 && name.rangeOfCharacter(from: .letters) != nil
        }
        guard !cleaned.isEmpty else {
            ToastCenter.shared.warning("No usable ingredient fixes were returned")
            return
        }
        let old = recipe.ingredients
        var rebuilt: [RecipeIngredient] = []
        for (index, fixed) in cleaned.enumerated() {
            let canonical = IngredientSynonyms.canonical(fixed.name)
            let matched = old.first { IngredientSynonyms.canonical($0.name) == canonical }
                ?? (index < old.count ? old[index] : nil)
            var ingredient = RecipeIngredient(name: fixed.name, amount: fixed.amount)
            ingredient.id = matched?.id ?? UUID()
            ingredient.brand = matched?.brand
            ingredient.nutrition = matched?.nutrition
            ingredient.isOptional = matched?.isOptional ?? false
            ingredient.notes = matched?.notes
            ingredient.quantity = fixed.quantity
            ingredient.unit = fixed.unit
            ingredient.prep = fixed.prep
            rebuilt.append(ingredient)
        }
        var updated = recipe
        updated.ingredients = rebuilt
        updated.updatedAt = Date().timeIntervalSince1970 * 1000
        session.guestStore.updateUserRecipe(updated)
        recipe = updated
        refreshSubstitutionAvailability()
        detailMetrics = await UserRecipeMetricsCache.shared.metrics(
            recipe: updated, pastMeals: session.guestStore.pastMeals,
            priceHistory: session.guestStore.priceHistory)
        HapticManager.success()
        ToastCenter.shared.success("Ingredients repaired and saved")
    }

    // ── Cook Now readiness header ─────────────────────────────────

    private func currentGroceryReview() -> [ReadyGroceryItem] {
        let store = session.guestStore
        let classified = CookNowCompute.classify(recipe: recipe, store: store, session: cookSession)
        return CookNowGroceryReview.draft(for: classified, inventory: store.inventoryItems,
                                         listed: store.groceryItems.map(\.name), servingScale: scaleFactor)
    }

    private func openGroceryReview() {
        guard HouseholdSync.shared.authorize(.groceryAdd) else { return }
        reviewedGroceryDraft = currentGroceryReview()
        guard !reviewedGroceryDraft.isEmpty else {
            ToastCenter.shared.info("No new confirmed shortages. Check uncertain items in your kitchen.")
            return
        }
        showGroceryReview = true
    }

    private func confirmGroceryReview() {
        defer { reviewedGroceryDraft = [] }
        guard HouseholdSync.shared.authorize(.groceryAdd) else { return }
        let confirmed = CookNowGroceryReview.verified(reviewedGroceryDraft, against: currentGroceryReview())
        guard !confirmed.isEmpty else {
            ToastCenter.shared.warning("Your kitchen or list changed. Review what’s missing again.")
            return
        }
        session.guestStore.groceryItems.append(contentsOf: confirmed.map {
            LocalGroceryItem(quantity: $0.count, name: $0.name, isRecommended: true,
                             recipeSource: recipe.title, recipeId: recipe.id.uuidString, sizeText: $0.size)
        })
        HapticManager.success()
        ToastCenter.shared.success(confirmed.count == 1 ? "Added 1 item to Grocery." : "Added \(confirmed.count) items to Grocery.")
    }

    private func recomputeCookClassification() {
        guard cookSession != nil else { return }
        cookClassification = CookNowCompute.classify(recipe: recipe,
                                                     store: session.guestStore,
                                                     session: cookSession)
    }

    /// Grouped, honest readiness up top: "9 exact · 1 substitution · 1 missing",
    /// a state-aware primary CTA, and the missing items consolidated in one
    /// place with a single grocery action.
    @ViewBuilder
    private func cookNowReadinessSection(_ c: ClassifiedRecipe) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: c.readiness.isReadyNow ? "checkmark.circle.fill" : "circle.dashed")
                    .scaledFont(15, weight: .semibold)
                    .foregroundStyle(c.readiness.isReadyNow ? Color.stockedSuccessInk : Color.stockedAccentInk)
                Text(c.groupedSummary.isEmpty ? c.readiness.statusLabel : c.groupedSummary)
                    .scaledFont(13.5, weight: .semibold)
                    .foregroundStyle(session.themeTextColor)
                Spacer()
            }

            if c.missingCount > 0 {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Missing: \(c.missingNames.map { $0.displayNormalized }.joined(separator: ", "))")
                        .scaledFont(12.5)
                        .foregroundStyle(session.themeSecondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Button(action: openGroceryReview) {
                        Label("Review Grocery Items", systemImage: "cart.badge.plus")
                            .scaledFont(12, weight: .semibold)
                            .foregroundStyle(Color.stockedAccentInk)
                    }
                    .buttonStyle(.plain)
                }
            }

            // State-aware primary action for the Cook Now path.
            Button {
                HapticManager.light()
                if c.reviewCount > 0 { showSubReview = true }
                else { showKitchenCheck = true }
            } label: {
                Text(c.reviewCount > 0
                     ? "Review \(c.reviewCount) Substitution\(c.reviewCount == 1 ? "" : "s")"
                     : "Check Ingredients")
                    .scaledFont(13.5, weight: .semibold)
                    .foregroundStyle(session.isDarkMode ? Color.stockedAccentInk : Color.stockedCharcoal)
                    .frame(maxWidth: .infinity).padding(.vertical, 10)
                    .background((session.isDarkMode ? Color.stockedGold : Color.stockedCharcoal).opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusSm))
            }
            .buttonStyle(.plain)
        }
        .padding(14)
        .stockedPastelCard(radius: StockedUI.cornerRadiusMd)
    }

    private var detailContent: some View {
        ZStack {
            session.themeBgColor.ignoresSafeArea()
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 20, pinnedViews: [.sectionHeaders]) {

                    RecipeEditorialCover(title: recipe.title.recipeDisplayTitle, byline: recipe.sourceName) {
                        RecipeHeroImage(imageData: recipe.imageData, imageURL: recipe.imageURL,
                                        recipeName: recipe.title, height: 290)
                    }
                    .padding(.horizontal, 20)

                    RecipeCreditsView(recipe: recipe).padding(.horizontal, 20)

                    // Cook Now readiness header — only when arriving via Cook Now
                    if cookSession != nil, let c = cookClassification {
                        cookNowReadinessSection(c)
                            .padding(.horizontal, 20)
                    }

                    // Title + meta
                    VStack(alignment: .leading, spacing: 8) {
                        // Cook history
                        if let history = cookHistoryLabel {
                            HStack(spacing: 6) {
                                Image(systemName: "clock.arrow.circlepath")
                                    .scaledFont(11).foregroundStyle(Color.stockedAccentInk)
                                Text(history)
                                    .scaledFont(12)
                                    .foregroundStyle(session.themeSecondaryText)
                            }
                        }

                        // #6 — estimated cost from the user's OWN paid prices; honest about
                        // coverage rather than pretending an incomplete number is complete.
                        let costEst = detailMetrics.cost
                        if costEst.isUseful {
                            HStack(spacing: 6) {
                                Image(systemName: "dollarsign.circle")
                                    .scaledFont(11).foregroundStyle(Color.stockedSuccessInk)
                                Text("~\(costEst.display) est. · priced \(costEst.pricedCount) of \(costEst.totalCount) ingredients from your receipts")
                                    .scaledFont(12)
                                    .foregroundStyle(session.themeSecondaryText)
                            }
                        }

                        // #5 — average rating earned across past cooks
                        if let avg = averageRating {
                            HStack(spacing: 4) {
                                ForEach(1...5, id: \.self) { i in
                                    Image(systemName: Double(i) <= avg ? "star.fill"
                                          : (Double(i) - 0.5 <= avg ? "star.leadinghalf.filled" : "star"))
                                        .scaledFont(11).foregroundStyle(Color.stockedAccentInk)
                                }
                                Text(String(format: "%.1f", avg))
                                    .scaledFont(12, weight: .semibold)
                                    .foregroundStyle(session.themeSecondaryText)
                                Text("(\(detailMetrics.ratingCount))")
                                    .scaledFont(11)
                                    .foregroundStyle(session.themeSecondaryText)
                            }
                        }

                        HStack(spacing: 16) {
                            // Use estimated cook time from steps if not set
                            let displayTime: String = {
                                if !recipe.cookTime.isEmpty { return "Cook \(recipe.cookTime)" }
                                return CookTimeEstimator.estimate(from: recipe.instructions).map { "Est. " + $0 } ?? "Time not listed"
                            }()
                            metaBadge(icon: "clock",  text: displayTime)
                            metaBadge(icon: "flame",  text: recipe.difficulty)
                        }
                        // Servings on its own row so it doesn't crowd the time/difficulty badges
                        metaBadge(icon: "person.2", text: "\(recipe.servings) servings")
                    }.padding(.horizontal, 24)

                    // Start Cooking
                    NavigationLink(destination: RecipeOverviewView(
                        title: recipe.title, servings: scaledServings,
                        ingredients: recipe.ingredientNames, steps: recipe.instructions,
                        cookTime: recipe.cookTime, prepTime: recipe.prepTime,
                        imageURL: recipe.imageURL, imageData: recipe.imageData)
                    ) {
                        Text("Start Cooking")
                            .scaledFont(17, weight: .semibold, design: .serif)
                            .foregroundStyle(Color.stockedWhite)
                            .frame(maxWidth: .infinity).padding(.vertical, 16)
                            .background(Color.stockedCharcoal).clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusXL))
                    }
                    .buttonStyle(.plain).padding(.horizontal, 24)
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { editorialActions }
                        VStack(alignment: .leading, spacing: 12) { editorialActions }
                    }
                    .padding(.horizontal, 24)

                    Section {
                        VStack(alignment: .leading, spacing: 18) {
                            switch recipeSection {
                            case .ingredients: editorialIngredients
                            case .directions: editorialDirections
                            case .moreInfo: editorialMoreInfo
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } header: {
                        RecipeEditorialSectionPicker(selection: $recipeSection)
                    }
                    // Cook count, last-cooked date and the past-meal record are written once,
                    // by CookingFlow.finishMeal(), when the cook is actually finished.
                }
                .padding(.top, 20)
                .padding(.bottom, 28)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .stockedTrackedScrollScope()
        }
    }

    @ViewBuilder private var editorialIngredients: some View {
        // ── Serving scaler ────────────────────────────────────
        HStack(spacing: 12) {
            Text("Scale servings")
                .scaledFont(13, weight: .semibold)
                .foregroundStyle(session.themeSecondaryText)
            Spacer()
            HStack(spacing: 0) {
                Button { if scaledServings > 1 { scaledServings -= 1 } } label: {
                    Image(systemName: "minus").scaledFont(13, weight: .semibold)
                        .foregroundStyle(session.themeTextColor)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Decrease servings")
                Text("\(scaledServings)")
                    .scaledFont(18, weight: .bold, design: .serif)
                    .foregroundStyle(Color.stockedAccentInk).frame(minWidth: 32)
                Button { scaledServings += 1 } label: {
                    Image(systemName: "plus").scaledFont(13, weight: .semibold)
                        .foregroundStyle(session.themeTextColor)
                        .frame(width: 44, height: 44).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Increase servings")
            }
            .stockedPastelCard(radius: StockedUI.cornerRadiusSm)

            if scaledServings != recipe.servings {
                Button {
                    var updated = recipe
                    updated.servings = scaledServings
                    session.guestStore.updateUserRecipe(updated)
                    recipe = updated
                } label: {
                    Text("Save")
                        .scaledFont(12, weight: .bold)
                        .foregroundStyle(Color.stockedWhite)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(Color.stockedGold).clipShape(Capsule())
                }.buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 24)
        .padding(14)
        .stockedPastelCard(radius: StockedUI.cornerRadiusMd)
        .padding(.horizontal, 24)

        // ── Ingredients ───────────────────────────────────────
        if !recipe.ingredients.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 12) {
                    if RecipeImportAI.isAvailable {
                        Button { Task { await fixIngredientsWithAI() } } label: {
                            HStack(spacing: 4) {
                                if aiFixingIngredients { ProgressView().controlSize(.mini) }
                                else { Image(systemName: "wand.and.stars").scaledFont(10) }
                                Text(aiFixingIngredients ? "Fixing…" : "Fix ingredients")
                                    .scaledFont(10.5, weight: .semibold)
                            }
                            .foregroundStyle(Color.stockedAccentInk)
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .background(Color.stockedGold.opacity(0.12)).clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(aiFixingIngredients)
                        .a11yButton("Fix ingredients with AI")
                    }
                    // Linked grocery push — consolidates duplicates across recipes
                    Button {
                        if reviewGroceryShortages || cookSession != nil {
                            openGroceryReview()
                            return
                        }
                        groceryPushCount = session.guestStore.addRecipeIngredientsToGrocery(
                            recipe.ingredients, recipeName: recipe.title, scale: scaleFactor)
                        showGroceryPushAlert = true
                    } label: {
                        Label(reviewGroceryShortages || cookSession != nil ? "Review Grocery Items" : "Add Missing to List",
                              systemImage: "cart.badge.plus")
                            .scaledFont(11, weight: .semibold)
                            .foregroundStyle(Color.stockedAccentInk)
                    }
                    .buttonStyle(.plain)
                    .alert("Added to Grocery List", isPresented: $showGroceryPushAlert) {
                        Button("OK", role: .cancel) {}
                    } message: {
                        Text(groceryPushCount == 0
                             ? "You already have everything for this recipe."
                             : "\(groceryPushCount) missing ingredient\(groceryPushCount == 1 ? "" : "s") added under \"\(recipe.title)\".")
                    }
                }
                ForEach(recipe.ingredients) { ing in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 10) {
                            Circle()
                                .fill(ing.isOptional ? Color.stockedGold.opacity(0.4) : Color.stockedGold)
                                .frame(width: 6, height: 6)
                            // Scale amount if numeric
                            Text(scaledAmount(ing.amount) + " " + ing.name)
                                .font(.stockedSystem(size: RecipeTextPrefs.shared.scaled(14))).foregroundStyle(session.themeTextColor)
                            if ing.isOptional {
                                Text("(optional)").scaledFont(11)
                                    .foregroundStyle(session.themeSecondaryText)
                            }
                            Spacer()
                            Button {
                                substitutionPickerIngredient = ing
                            } label: {
                                HStack(spacing: 3) {
                                    Text(substitutionIngredientIDs.contains(ing.id) ? "Choose Sub" : "Add Sub")
                                        .scaledFont(9, weight: .semibold)
                                    Image(systemName: "arrow.left.arrow.right.circle").scaledFont(9)
                                }
                                .foregroundStyle(Color.stockedAccentInk)
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(Color.stockedGold.opacity(0.12)).clipShape(Capsule())
                            }.buttonStyle(.plain)
                                .a11yButton("Choose or add a substitution for \(ing.name)")
                        }
                        if let brand = ing.brand {
                            Text(brand).scaledFont(11).foregroundStyle(Color.stockedAccentInk).padding(.leading, 16)
                        }
                    }
                }
            }
            .padding(16)
            .stockedPastelCard(radius: StockedUI.cornerRadiusMd).padding(.horizontal, 24)
        }

        else { Text("No ingredients are listed.").padding(.horizontal, 24) }
    }

    @ViewBuilder private var editorialDirections: some View {
        // ── Instructions ──────────────────────────────────────
        if !displaySteps.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Directions").font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    // AI cleanup — reorders, de-dupes, and rewrites garbled or
                    // missing steps via the Worker; falls back silently offline.
                    if RecipeImportAI.isAvailable {
                        Button {
                            Task { await fixInstructionsWithAI() }
                        } label: {
                            HStack(spacing: 4) {
                                if aiFixing {
                                    ProgressView().controlSize(.mini)
                                } else {
                                    Image(systemName: "wand.and.stars").scaledFont(11)
                                }
                                Text(aiFixing ? "Fixing…" : "Fix with AI")
                                    .scaledFont(12, weight: .semibold)
                            }
                            .foregroundStyle(Color.stockedAccentInk)
                            .padding(.horizontal, 9).padding(.vertical, 4)
                            .background(Color.stockedGold.opacity(0.12))
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .disabled(aiFixing)
                        .a11yButton("Fix instructions with AI")
                    }
                }
                // #9 live cooking — steps mentioning a duration get a tappable
                // timer chip (notification + Live Activity backed).
                    ForEach(Array(displaySteps.enumerated()), id: \.offset) { i, step in
                        TimedStepRow(stepNumber: i + 1, stepText: step, timerEngine: timerEngine)
                    }
            }
            .padding(16)
            .stockedPastelCard(radius: StockedUI.cornerRadiusMd).padding(.horizontal, 24)
        }

        else { Text("No directions are listed.").padding(.horizontal, 24) }
    }

    @ViewBuilder private var editorialMoreInfo: some View {
        // ── Nutrition summary ─────────────────────────────────
        if let n = nutritionSummary {
            let dri = DRITable.adult
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    nutriStat(label: "Cal",
                              value: "\(n.cal)",
                              dv: "\(DRITable.percent(Double(n.cal), of: Double(dri.calories)))%")
                    Divider().frame(height: 40)
                    nutriStat(label: "Protein",
                              value: "\(n.protein)g",
                              dv: "\(DRITable.percent(n.protein, of: dri.protein))%")
                    Divider().frame(height: 40)
                    nutriStat(label: "Carbs",
                              value: "\(n.carbs)g",
                              dv: "\(DRITable.percent(n.carbs, of: dri.totalCarbs))%")
                    Divider().frame(height: 40)
                    nutriStat(label: "Fat",
                              value: "\(n.fat)g",
                              dv: "\(DRITable.percent(n.fat, of: dri.totalFat))%")
                }
                HStack {
                    Spacer()
                    Text("% Daily Value per serving · 2000 cal diet")
                        .scaledFont(9)
                        .foregroundStyle(session.themeSecondaryText)
                        .padding(.horizontal, 12).padding(.bottom, 6)
                }
            }
            .stockedPastelCard(radius: StockedUI.cornerRadiusMd)
            .padding(.horizontal, 24)
        }

        // ── Notes ─────────────────────────────────────────────
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Notes")
                    .scaledFont(16, weight: .bold, design: .serif)
                    .foregroundStyle(session.themeTextColor)
                Spacer()
                Button(showNotesEdit ? "Done" : "Edit") {
                    if showNotesEdit {
                        var updated = recipe
                        updated.notes = notesText
                        session.guestStore.updateUserRecipe(updated)
                        recipe = updated
                    }
                    showNotesEdit.toggle()
                }
                .scaledFont(13, weight: .semibold)
                .foregroundStyle(Color.stockedAccentInk)
                .buttonStyle(.plain)
            }
            if showNotesEdit {
                TextEditor(text: $notesText)
                    .stockedTextEditorContent(minimumHeight: 80)
                    .stockedInputSurface()
            } else {
                Text(recipe.notes.isEmpty ? "Tap Edit to add notes — modifications, tips, what you'd change next time." : recipe.notes)
                    .scaledFont(14)
                    .foregroundStyle(recipe.notes.isEmpty
                        ? session.themeTextColor.opacity(0.35)
                        : session.themeTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
        .stockedPastelCard(radius: StockedUI.cornerRadiusMd).padding(.horizontal, 24)

        // Substitutions
        RecipeSubstitutionsSection(
            ingredientNames: recipe.ingredients.map { $0.name },
            isExpanded: $showSubstitutions,
            scrollTarget: $substitutionScrollTarget
        )
        .id("recipe-substitutions")

        // Kitchen Tips
        RecipeKitchenTipsSection()

        Button {
            planningContext = .recipe(
                title: recipe.title,
                ingredients: recipe.ingredients.map {
                    [$0.amount, $0.name].filter { !$0.isEmpty }.joined(separator: " ")
                },
                servings: scaledServings,
                imageURL: recipe.imageURL,
                suggestedDay: 1
            )
        } label: {
            Label("Plan in Cook Later", systemImage: "calendar.badge.plus")
                .scaledFont(15, weight: .semibold, design: .serif)
                .foregroundStyle(session.themeTextColor)
                .frame(maxWidth: .infinity).padding(.vertical, 15)
                .background(Color.stockedGold.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusXL))
                .overlay(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusXL)
                    .stroke(Color.stockedGold.opacity(0.4), lineWidth: 1))
        }
        .buttonStyle(.plain).padding(.horizontal, 24)

                    recipeDetailTags
                    RecipeEditorialRelatedRecipes(cuisine: recipe.cuisine, excludingID: recipe.id)
    }

    @ViewBuilder private var editorialActions: some View {
        if !recipe.belongsToMyCollection || !session.guestStore.userRecipes.contains(where: { $0.id == recipe.id }) {
            Button("Save to My Collection", systemImage: "bookmark", action: saveToCollection)
                .buttonStyle(.bordered)
        } else {
            Label("Saved", systemImage: "bookmark.fill").foregroundStyle(session.themeSecondaryText)
        }
        ShareLink(item: recipe.title.recipeDisplayTitle) {
            Label("Share Title", systemImage: "square.and.arrow.up")
        }
        .buttonStyle(.bordered)
    }

    private func saveToCollection() {
        var saved = recipe
        saved.collectionSavedByUser = true
        if session.guestStore.userRecipes.contains(where: { $0.id == saved.id }) {
            session.guestStore.updateUserRecipe(saved)
        } else {
            session.guestStore.addUserRecipe(saved)
        }
        recipe = saved
    }

    @ViewBuilder private var recipeDetailTags: some View {
        let tags = ([recipe.cuisine] + (recipe.categories ?? []) + recipe.tags)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        if !tags.isEmpty {
            Text(tags.joined(separator: " · "))
                .font(.subheadline)
                .foregroundStyle(session.themeSecondaryText)
                .padding(.horizontal, 24)
        }
    }

    // MARK: - Helpers

    private func scaledAmount(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard scaleFactor != 1.0 else { return trimmed }
        // Pure number (e.g. "2", "0.5")
        if let num = Double(trimmed) {
            return smartFraction(num * scaleFactor)
        }
        // Quantity string with possible unit (e.g. "1 cup", "2 tbsp")
        let parsed = ParsedQuantity.parse(trimmed)
        if parsed.amount > 0 {
            let scaledAmt = parsed.amount * scaleFactor
            let unitStr   = parsed.canonicalUnit.isEmpty ? "" : " \(parsed.canonicalUnit)"
            return smartFraction(scaledAmt) + unitStr
        }
        return trimmed
    }

    private func metaBadge(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).scaledFont(11).foregroundStyle(Color.stockedAccentInk)
            Text(text).scaledFont(12).foregroundStyle(session.themeSecondaryText)
        }
    }

    private func nutriStat(label: String, value: String, dv: String = "") -> some View {
        VStack(spacing: 2) {
            Text(value)
                .scaledFont(14, weight: .bold, design: .serif)
                .foregroundStyle(session.themeTextColor)
            Text(label)
                .scaledFont(10)
                .foregroundStyle(session.themeSecondaryText)
            if !dv.isEmpty {
                Text(dv)
                    .scaledFont(9, weight: .semibold)
                    .foregroundStyle(session.accentColor.opacity(0.7))
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 8)
    }
}

// MARK: - Recipe Substitutions Section (shared, used in all recipe detail views)
struct RecipeSubstitutionsSection: View {
    @Environment(AppSession.self) var session
    @Environment(\.stockedMotion) private var motion
    let ingredientNames: [String]
    @Binding var isExpanded: Bool
    @Binding var scrollTarget: String?

    @State private var entries: [(name: String, entry: SubstitutionEntry)] = []

    private var ingredientKey: String {
        ingredientNames.map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }
            .joined(separator: "|")
    }

    var body: some View {
        Group {
            if !entries.isEmpty {
            VStack(alignment: .leading, spacing: 0) {
                // Section header — tappable to expand/collapse
                Button {
                    motion.animate(.standard, intent: .spatial) { isExpanded.toggle() }
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "arrow.left.arrow.right")
                            .scaledFont(13).foregroundStyle(Color.stockedAccentInk)
                        Text("Substitutions")
                            .scaledFont(16, weight: .bold, design: .serif)
                            .foregroundStyle(session.themeTextColor)
                        Text("\(entries.count)")
                            .scaledFont(11, weight: .bold)
                            .foregroundStyle(Color.stockedAccentInk)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.stockedGold.opacity(0.14))
                            .clipShape(Capsule())
                        Spacer()
                        Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                            .scaledFont(12).foregroundStyle(session.themeSecondaryText)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 14)
                    .contentShape(Rectangle())
                }.buttonStyle(.plain)

                if isExpanded {
                    VStack(spacing: 12) {
                        ForEach(entries, id: \.name) { item in
                            let isHighlighted = scrollTarget?.lowercased() == item.name.lowercased()
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    Circle()
                                        .fill(isHighlighted ? Color.stockedGold : Color.stockedGold.opacity(0.5))
                                        .frame(width: 5, height: 5)
                                    Text(item.entry.displayName)
                                        .scaledFont(13, weight: .bold, design: .serif)
                                        .foregroundStyle(isHighlighted ? Color.stockedAccentInk : session.themeTextColor)
                                }
                                ForEach(item.entry.substitutions) { sub in
                                    HStack(alignment: .top, spacing: 10) {
                                        Text("→")
                                            .scaledFont(12)
                                            .foregroundStyle(Color.stockedAccentInk)
                                            .frame(width: 14)
                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(sub.substitute)
                                                .scaledFont(13, weight: .semibold)
                                                .foregroundStyle(session.themeTextColor)
                                            if !sub.notes.isEmpty {
                                                Text(sub.notes)
                                                    .scaledFont(11)
                                                    .foregroundStyle(session.themeSecondaryText)
                                                    .lineSpacing(2)
                                            }
                                        }
                                    }
                                    .padding(.leading, 14)
                                }
                            }
                            .padding(.horizontal, 16).padding(.vertical, 8)
                            .background(isHighlighted
                                ? Color.stockedGold.opacity(0.1)
                                : Color.stockedGold.opacity(0.04))
                            .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
                            .animation(StockedMotion.ui(.standard, intent: .opacity), value: isHighlighted)

                            if item.name != entries.last?.name {
                                Divider().padding(.horizontal, 8)
                            }
                        }
                    }
                    .padding(.horizontal, 8).padding(.bottom, 12)
                    .transition(.opacity.combined(with: .stockedMove(edge: .top)))
                }
            }
            .stockedPastelCard(radius: StockedUI.cornerRadiusMd)
            .padding(.horizontal, 24)
            // When scrollTarget changes, ensure expanded
            .onChange(of: scrollTarget) { _, newTarget in
                if newTarget != nil, !isExpanded {
                    motion.animate(.standard, intent: .spatial) { isExpanded = true }
                }
            }
            }
        }
        .task(id: ingredientKey) {
            // Resolve once per ingredient list instead of scanning the substitution database
            // every time the recipe detail body or an accordion animation updates.
            entries = ingredientNames.compactMap { name in
                StockedDatabase.shared.substitutions(for: name).map { (name, $0) }
            }
        }
    }
}

// MARK: - Kitchen Tips snippet for recipe detail
struct RecipeKitchenTipsSection: View {
    @Environment(AppSession.self) var session
    @Environment(\.stockedMotion) private var motion
    @State private var tips: [CookingTip] = []
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                motion.animate(.standard, intent: .spatial) { expanded.toggle() }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "lightbulb.fill")
                        .scaledFont(13).foregroundStyle(Color.stockedAccentInk)
                    Text("Kitchen Tips")
                        .scaledFont(16, weight: .bold, design: .serif)
                        .foregroundStyle(session.themeTextColor)
                    Spacer()
                    Image(systemName: expanded ? "chevron.up" : "chevron.down")
                        .scaledFont(12).foregroundStyle(session.themeSecondaryText)
                }
                .padding(.horizontal, 16).padding(.vertical, 14)
                .contentShape(Rectangle())
            }.buttonStyle(.plain)

            if expanded {
                VStack(spacing: 10) {
                    ForEach(tips) { tip in
                        HStack(alignment: .top, spacing: 10) {
                            Text(tip.emoji).scaledFont(16).frame(width: 22)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(tip.title)
                                    .scaledFont(13, weight: .semibold, design: .serif)
                                    .foregroundStyle(session.themeTextColor)
                                Text(tip.body)
                                    .scaledFont(12)
                                    .foregroundStyle(session.themeSecondaryText)
                                    .lineSpacing(2)
                            }
                            Spacer()
                        }
                        .padding(.horizontal, 8).padding(.vertical, 6)
                    }
                }
                .padding(.horizontal, 8).padding(.bottom, 12)
                .transition(.opacity.combined(with: .stockedMove(edge: .top)))
            }
        }
        .stockedPastelCard(radius: StockedUI.cornerRadiusMd)
        .padding(.horizontal, 24)
        .onAppear {
            if tips.isEmpty { tips = CookingTipsDatabase.shared.randomTips(3) }
        }
    }
}

// Shared reading surface for Stocked's saved and online recipe details.
enum RecipeEditorialSection: String, CaseIterable, Identifiable {
    case ingredients = "Ingredients"
    case directions = "Directions"
    case moreInfo = "More Info"

    var id: Self { self }
}

struct RecipeEditorialSectionPicker: View {
    @Environment(AppSession.self) private var session
    @Binding var selection: RecipeEditorialSection

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { choices }
            Menu {
                ForEach(RecipeEditorialSection.allCases) { section in
                    Button {
                        selection = section
                    } label: {
                        if selection == section {
                            Label(section.rawValue, systemImage: "checkmark")
                        } else {
                            Text(section.rawValue)
                        }
                    }
                }
            } label: {
                Label(selection.rawValue, systemImage: "chevron.up.chevron.down")
                    .font(.subheadline.bold())
                    .foregroundStyle(session.themeTextColor)
                    .frame(minHeight: 44, alignment: .leading)
            }
            .accessibilityLabel("Recipe section")
            .accessibilityValue(selection.rawValue)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(session.themeBgColor)
        .overlay(alignment: .bottom) { Divider().allowsHitTesting(false) }
    }

    private var choices: some View {
        ForEach(RecipeEditorialSection.allCases) { section in
            Button {
                selection = section
            } label: {
                Text(section.rawValue)
                    .font(.subheadline.weight(selection == section ? .bold : .medium))
                    .foregroundStyle(selection == section ? session.themeTextColor : session.themeSecondaryText)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 8)
                    .frame(minHeight: 44)
                    .overlay(alignment: .bottom) {
                        if selection == section {
                            Capsule().fill(session.accentColor).frame(height: 3).accessibilityHidden(true)
                        }
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selection == section ? .isSelected : [])
        }
    }
}

struct RecipeEditorialNavigationTitle: View {
    @Environment(AppSession.self) private var session
    let title: String

    var body: some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(session.themeTextColor)
            .lineLimit(1)
            .accessibilityAddTraits(.isHeader)
    }
}

struct RecipeEditorialCover<Artwork: View>: View {
    @Environment(AppSession.self) private var session
    @Environment(\.dynamicTypeSize) private var typeSize
    let title: String
    let byline: String?
    @ViewBuilder let artwork: () -> Artwork

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 0) {
                    artwork().accessibilityHidden(true).frame(maxWidth: .infinity)
                    caption
                        .foregroundStyle(session.themeTextColor)
                        .padding(20)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(session.themeBgColor)
                }
            } else {
                caption
                    .foregroundStyle(.white)
                    .padding(20)
                    .frame(maxWidth: .infinity, minHeight: 290, alignment: .bottomLeading)
                    .background(alignment: .top) {
                        ZStack(alignment: .top) {
                            artwork().accessibilityHidden(true).frame(maxWidth: .infinity)
                            LinearGradient(stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black.opacity(0.36), location: 0.36),
                                .init(color: .black.opacity(0.78), location: 0.58),
                                .init(color: .black, location: 1)
                            ], startPoint: .top, endPoint: .bottom)
                            .frame(height: 290)
                            .accessibilityHidden(true)
                        }
                    }
                    .background(.black)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
    }

    private var caption: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.largeTitle.bold())
                .accessibilityAddTraits(.isHeader)
            if let byline, !byline.isEmpty {
                Text(byline).font(.subheadline)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }
}

struct RecipeEditorialRelatedRecipes: View {
    @Environment(AppSession.self) private var session
    let cuisine: String
    var excludingID: UUID? = nil

    var body: some View {
        let category = cuisine.trimmingCharacters(in: .whitespacesAndNewlines)
        if !category.isEmpty, category.lowercased() != "other" {
            let related = session.guestStore.userRecipes.lazy.filter {
                $0.id != excludingID && $0.belongsToMyCollection && $0.cuisine.caseInsensitiveCompare(category) == .orderedSame
            }.prefix(3)
            if !related.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Related in My Collection").font(.headline).accessibilityAddTraits(.isHeader)
                    ForEach(Array(related)) { relatedRecipe in
                        NavigationLink {
                            UserRecipeDetailView(recipe: relatedRecipe)
                        } label: {
                            Label(relatedRecipe.title.recipeDisplayTitle, systemImage: "book")
                                .frame(minHeight: 44, alignment: .leading)
                        }
                    }
                }
                .foregroundStyle(session.themeTextColor)
                .padding(.horizontal, 24)
            }
        }
    }
}
