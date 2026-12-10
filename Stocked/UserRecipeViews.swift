// UserRecipeViews.swift — UserRecipeCard, UserRecipeDetailView, RecipeSubstitutionsSection, RecipeKitchenTipsSection.
// Split out of ReadyToCookView.swift (Build 189, code-health refactor #1). No logic changes.
import SwiftUI
import PhotosUI
import ImageIO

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
    private let knownTotalTime: String?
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
    // Redesign: the compact title appears only once the photo-led cover has scrolled away.
    @State private var showCompactTitle = false
    // Colour sampled from the bottom of the photo; the cover fades into it and the
    // pinned header uses it, the way a magazine recipe page does.
    @State private var coverTint: Color = RecipeCoverTint.fallback
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.horizontalSizeClass) private var sizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var isRegularWidth: Bool { sizeClass == .regular }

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

    init(recipe: UserRecipe, reviewGroceryShortages: Bool = false,
         initialSection: RecipeEditorialSection = .ingredients,
         knownTotalTime: String? = nil) {
        self.knownTotalTime = knownTotalTime
        self.reviewGroceryShortages = reviewGroceryShortages
        self._recipeSection = State(initialValue: initialSection)
        self._recipe         = State(initialValue: recipe)
        self._scaledServings = State(initialValue: recipe.servings)
        self._notesText      = State(initialValue: recipe.notes)
    }

    /// Overview time: an explicit total, else prep + cook when both parse, else cook time.
    private var overviewTime: String {
        if let knownTotalTime, let minutes = FinderDuration.minutes(knownTotalTime) {
            return "Total \(Self.durationText(minutes))"
        }
        let prep = FinderDuration.minutes(recipe.prepTime), cook = FinderDuration.minutes(recipe.cookTime)
        if let prep, let cook { return "Total \(Self.durationText(prep + cook))" }
        if !recipe.cookTime.isEmpty { return "Cook \(recipe.cookTime)" }
        if let prep { return "Prep \(Self.durationText(prep))" }
        return CookTimeEstimator.estimate(from: recipe.instructions).map { "Est. " + $0 } ?? "Time not listed"
    }

    private static func durationText(_ minutes: Int) -> String {
        minutes < 60 ? "\(minutes) min" : (minutes % 60 == 0 ? "\(minutes / 60) hr" : "\(minutes / 60) hr \(minutes % 60) min")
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
            .toolbarBackground(coverTint, for: .navigationBar)
            .toolbarBackground(showCompactTitle ? .visible : .hidden, for: .navigationBar)
            .toolbarColorScheme(.dark, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(recipe.title.recipeDisplayTitle)
                        .font(.headline)
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .accessibilityAddTraits(.isHeader)
                        .opacity(showCompactTitle ? 1 : 0)
                        .accessibilityHidden(!showCompactTitle)
                }
                recipeOptionsToolbar
            }
            .task(id: "\(recipe.imageURL ?? "")-\(recipe.imageData?.count ?? 0)") {
                let data = recipe.imageData
                let cached = data == nil ? recipe.imageURL.flatMap { ImageCache.shared.memoryImage(for: $0)?.cgImage } : nil
                let sampled = await Task.detached(priority: .utility) {
                    RecipeCoverTint.sample(data: data, cached: cached)
                }.value
                if let sampled { coverTint = sampled }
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

    private var coverHeight: CGFloat {
        if dynamicTypeSize.isAccessibilitySize { return isRegularWidth ? 420 : 300 }
        return isRegularWidth ? 560 : 460
    }
    private var readingWidth: CGFloat { isRegularWidth ? 760 : .infinity }

    private var detailContent: some View {
        ZStack {
            coverTint.ignoresSafeArea()
            ScrollView(showsIndicators: false) {
                LazyVStack(alignment: .leading, spacing: 0, pinnedViews: [.sectionHeaders]) {
                    recipeCover
                    Section {
                        VStack(alignment: .leading, spacing: 18) {
                            switch recipeSection {
                            case .ingredients: editorialIngredients
                            case .directions: editorialDirections
                            case .moreInfo: editorialMoreInfo
                            }
                        }
                        .padding(.top, 22)
                        .padding(.bottom, 36)
                        .frame(maxWidth: readingWidth, alignment: .leading)
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 520, alignment: .top)
                        .background(session.themeBgColor)
                    } header: {
                        RecipeNewsTabStrip(selection: $recipeSection, tint: coverTint, contentWidth: readingWidth)
                    }
                    // Cook count, last-cooked date and the past-meal record are written once,
                    // by CookingFlow.finishMeal(), when the cook is actually finished.
                }
            }
            .stockedTrackedScrollScope()
            .onScrollGeometryChange(for: Bool.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top > coverHeight * 0.72
            } action: { _, scrolledPast in
                guard scrolledPast != showCompactTitle else { return }
                if reduceMotion { showCompactTitle = scrolledPast }
                else { withAnimation(.easeInOut(duration: 0.18)) { showCompactTitle = scrolledPast } }
            }
        }
    }

    // ── Cover: full-bleed photo, title over it, Stocked facts and actions on the tint ──

    private var coverEyebrow: String {
        let source = recipe.sourceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !source.isEmpty { return source }
        if let host = RecipeBrowserPolicy.url(recipe.attributedSourceURL ?? "")?.host {
            return host.replacingOccurrences(of: "www.", with: "")
        }
        return "My Recipe"
    }

    private var coverByline: String? {
        if let author = recipe.author?.trimmingCharacters(in: .whitespacesAndNewlines), !author.isEmpty { return author }
        return nil
    }

    private var totalTimeValue: String? {
        let text = overviewTime
        guard text.hasPrefix("Total ") else { return nil }
        return String(text.dropFirst("Total ".count))
    }

    private var recipeCover: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(coverEyebrow)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.78))
                Text(recipe.title.recipeDisplayTitle)
                    .font(.largeTitle.bold())
                    .foregroundStyle(.white)
                    .accessibilityAddTraits(.isHeader)
                    .fixedSize(horizontal: false, vertical: true)
                if let coverByline {
                    Text(coverByline).font(.subheadline).foregroundStyle(.white.opacity(0.85))
                }
            }
            .padding(.horizontal, 22)
            .padding(.bottom, 14)
            .frame(maxWidth: readingWidth, alignment: .leading)
            .frame(maxWidth: .infinity, minHeight: coverHeight, alignment: .bottom)
            .background(alignment: .bottom) {
                // The photo runs up under the transparent navigation bar.
                ZStack(alignment: .bottom) {
                    RecipeHeroImage(imageData: recipe.imageData, imageURL: recipe.imageURL,
                                    recipeName: recipe.title, height: coverHeight + 180)
                        .frame(maxWidth: .infinity)
                        .clipped()
                    LinearGradient(stops: [
                        .init(color: coverTint.opacity(0), location: 0),
                        .init(color: coverTint.opacity(0.6), location: 0.5),
                        .init(color: coverTint, location: 1)
                    ], startPoint: .top, endPoint: .bottom)
                    .frame(height: coverHeight * 0.58)
                }
                .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 18) {
                coverStats
                coverKitchenFacts
                if cookSession != nil, let c = cookClassification {
                    cookNowReadinessSection(c)
                }
                coverActions
                let summary = recipe.description.trimmingCharacters(in: .whitespacesAndNewlines)
                if !summary.isEmpty {
                    Text(summary)
                        .font(.subheadline)
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(5)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 22)
            .padding(.top, 6)
            .padding(.bottom, 22)
            .frame(maxWidth: readingWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
            .background(coverTint)
        }
    }

    private var coverStats: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 30) { coverStatItems }
            VStack(alignment: .leading, spacing: 12) { coverStatItems }
        }
    }

    @ViewBuilder private var coverStatItems: some View {
        coverStat("Total Time", totalTimeValue ?? "Not listed")
        coverStat("Yield", "\(scaledServings)")
        let difficulty = recipe.difficulty.trimmingCharacters(in: .whitespacesAndNewlines)
        if !difficulty.isEmpty { coverStat("Difficulty", difficulty) }
    }

    private func coverStat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label.uppercased())
                .font(.caption2.weight(.semibold))
                .kerning(0.6)
                .foregroundStyle(.white.opacity(0.62))
            Text(value)
                .font(.callout.weight(.semibold))
                .foregroundStyle(.white)
        }
        .accessibilityElement(children: .combine)
    }

    // Stocked's own facts about this recipe in your kitchen: history, cost, rating.
    @ViewBuilder private var coverKitchenFacts: some View {
        let costEst = detailMetrics.cost
        if cookHistoryLabel != nil || costEst.isUseful || averageRating != nil {
            VStack(alignment: .leading, spacing: 6) {
                if let history = cookHistoryLabel {
                    Label(history, systemImage: "clock.arrow.circlepath")
                }
                // #6 — estimated cost from the user's OWN paid prices; honest about coverage.
                if costEst.isUseful {
                    Label("~\(costEst.display) est. · priced \(costEst.pricedCount) of \(costEst.totalCount) ingredients from your receipts",
                          systemImage: "dollarsign.circle")
                }
                // #5 — average rating earned across past cooks
                if let avg = averageRating {
                    HStack(spacing: 3) {
                        ForEach(1...5, id: \.self) { i in
                            Image(systemName: Double(i) <= avg ? "star.fill"
                                  : (Double(i) - 0.5 <= avg ? "star.leadinghalf.filled" : "star"))
                                .foregroundStyle(Color.stockedGold)
                        }
                        Text(String(format: "%.1f (%d)", avg, detailMetrics.ratingCount))
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(String(format: "Rated %.1f out of 5 from %d cooks", avg, detailMetrics.ratingCount))
                }
            }
            .font(.footnote)
            .foregroundStyle(.white.opacity(0.82))
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var coverActions: some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: dynamicTypeSize.isAccessibilitySize ? 150 : 72), spacing: 10)],
                  spacing: 10) {
            NavigationLink(destination: RecipeOverviewView(
                title: recipe.title, servings: scaledServings,
                ingredients: recipe.ingredientNames, steps: recipe.instructions,
                cookTime: recipe.cookTime, prepTime: recipe.prepTime,
                imageURL: recipe.imageURL, imageData: recipe.imageData)
            ) {
                coverActionLabel("Cook", systemImage: "frying.pan", primary: true)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Start Cooking")
            if !recipe.belongsToMyCollection || !session.guestStore.userRecipes.contains(where: { $0.id == recipe.id }) {
                Button(action: saveToCollection) { coverActionLabel("Save", systemImage: "bookmark") }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Save to My Collection")
            } else {
                coverActionLabel("Saved", systemImage: "bookmark.fill")
                    .opacity(0.7)
                    .accessibilityLabel("Saved to My Collection")
            }
            ShareLink(item: recipe.title.recipeDisplayTitle) {
                coverActionLabel("Share", systemImage: "square.and.arrow.up")
            }
            .buttonStyle(.plain)
            Button(action: planInCookLater) { coverActionLabel("Plan", systemImage: "calendar.badge.plus") }
                .buttonStyle(.plain)
                .accessibilityLabel("Plan in Cook Later")
        }
    }

    private func coverActionLabel(_ title: String, systemImage: String, primary: Bool = false) -> some View {
        Label(title, systemImage: systemImage)
            .font(.subheadline.weight(.semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .foregroundStyle(primary ? coverTint : .white)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(primary ? Color.white.opacity(0.92) : Color.white.opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }

    private func sectionHeading(_ title: String, subtitle: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.title2.bold())
                .foregroundStyle(session.themeTextColor)
                .accessibilityAddTraits(.isHeader)
            if let subtitle {
                Text(subtitle).font(.subheadline).foregroundStyle(session.themeSecondaryText)
            }
        }
    }

    private func toolChip(_ title: String, systemImage: String, busy: Bool = false) -> some View {
        HStack(spacing: 5) {
            if busy { ProgressView().controlSize(.mini) } else { Image(systemName: systemImage) }
            Text(title)
        }
        .font(.footnote.weight(.semibold))
        .foregroundStyle(Color.stockedAccentInk)
        .padding(.horizontal, 12)
        .frame(minHeight: 34)
        .background(Color.stockedGold.opacity(0.14), in: Capsule())
    }

    @ViewBuilder private var editorialIngredients: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center) {
                sectionHeading("Ingredients", subtitle: "Yield: \(scaledServings)")
                Spacer(minLength: 12)
                servingsStepper
            }
            VStack(alignment: .leading, spacing: 12) {
                sectionHeading("Ingredients", subtitle: "Yield: \(scaledServings)")
                servingsStepper
            }
        }
        .padding(.horizontal, 20)

        // Pantry tools: grocery push and AI repair.
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button {
                    if reviewGroceryShortages || cookSession != nil {
                        openGroceryReview()
                        return
                    }
                    groceryPushCount = session.guestStore.addRecipeIngredientsToGrocery(
                        recipe.ingredients, recipeName: recipe.title, scale: scaleFactor)
                    showGroceryPushAlert = true
                } label: {
                    toolChip(reviewGroceryShortages || cookSession != nil ? "Review Grocery Items" : "Add Missing to List",
                             systemImage: "cart.badge.plus")
                }
                .buttonStyle(.plain)
                .alert("Added to Grocery List", isPresented: $showGroceryPushAlert) {
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(groceryPushCount == 0
                         ? "You already have everything for this recipe."
                         : "\(groceryPushCount) missing ingredient\(groceryPushCount == 1 ? "" : "s") added under \"\(recipe.title)\".")
                }
                if RecipeImportAI.isAvailable {
                    Button { Task { await fixIngredientsWithAI() } } label: {
                        toolChip(aiFixingIngredients ? "Fixing…" : "Fix Ingredients", systemImage: "wand.and.stars",
                                 busy: aiFixingIngredients)
                    }
                    .buttonStyle(.plain)
                    .disabled(aiFixingIngredients)
                    .a11yButton("Fix ingredients with AI")
                }
            }
            .padding(.horizontal, 20)
        }

        if recipe.ingredients.isEmpty {
            Text("No ingredients are listed.")
                .foregroundStyle(session.themeSecondaryText)
                .padding(.horizontal, 20)
        } else {
            VStack(spacing: 10) {
                ForEach(recipe.ingredients) { ing in
                    HStack(alignment: .center, spacing: 10) {
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Text([scaledAmount(ing.amount), ing.name].filter { !$0.isEmpty }.joined(separator: " "))
                                    .font(.stockedSystem(size: RecipeTextPrefs.shared.scaled(16)))
                                    .foregroundStyle(session.themeTextColor)
                                    .fixedSize(horizontal: false, vertical: true)
                                if ing.isOptional {
                                    Text("optional").font(.caption).foregroundStyle(session.themeSecondaryText)
                                }
                            }
                            if let brand = ing.brand {
                                Text(brand).font(.caption).foregroundStyle(Color.stockedAccentInk)
                            }
                        }
                        Spacer(minLength: 8)
                        Button {
                            substitutionPickerIngredient = ing
                        } label: {
                            Image(systemName: "arrow.left.arrow.right.circle")
                                .font(.body)
                                .foregroundStyle(substitutionIngredientIDs.contains(ing.id)
                                                 ? Color.stockedAccentInk : session.themeSecondaryText)
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .a11yButton(substitutionIngredientIDs.contains(ing.id)
                                    ? "Choose a substitution for \(ing.name)"
                                    : "Add a substitution for \(ing.name)")
                    }
                    .padding(.leading, 16)
                    .padding(.trailing, 4)
                    .padding(.vertical, 6)
                    .frame(minHeight: 52)
                    .stockedPastelCard(radius: 12)
                }
            }
            .padding(.horizontal, 20)
        }
    }

    private var servingsStepper: some View {
        HStack(spacing: 8) {
            HStack(spacing: 0) {
                Button { if scaledServings > 1 { scaledServings -= 1 } } label: {
                    Image(systemName: "minus").font(.subheadline.weight(.semibold))
                        .foregroundStyle(session.themeTextColor)
                        .frame(width: 44, height: 40).contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityLabel("Decrease servings")
                Text("\(scaledServings)")
                    .font(.headline)
                    .foregroundStyle(Color.stockedAccentInk)
                    .frame(minWidth: 26)
                    .accessibilityLabel("\(scaledServings) servings")
                Button { scaledServings += 1 } label: {
                    Image(systemName: "plus").font(.subheadline.weight(.semibold))
                        .foregroundStyle(session.themeTextColor)
                        .frame(width: 44, height: 40).contentShape(Rectangle())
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
                        .font(.footnote.bold())
                        .foregroundStyle(Color.stockedWhite)
                        .padding(.horizontal, 12).frame(minHeight: 32)
                        .background(Color.stockedGold, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Save \(scaledServings) servings as the default")
            }
        }
    }

    @ViewBuilder private var editorialDirections: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center) {
                sectionHeading("Directions", subtitle: totalTimeValue.map { "Total Time: \($0)" })
                Spacer(minLength: 12)
                directionsRepairButton
            }
            VStack(alignment: .leading, spacing: 12) {
                sectionHeading("Directions", subtitle: totalTimeValue.map { "Total Time: \($0)" })
                directionsRepairButton
            }
        }
        .padding(.horizontal, 20)

        if displaySteps.isEmpty {
            Text("No directions are listed.")
                .foregroundStyle(session.themeSecondaryText)
                .padding(.horizontal, 20)
        } else {
            // #9 live cooking — steps mentioning a duration get a tappable
            // timer chip (notification + Live Activity backed).
            VStack(alignment: .leading, spacing: 22) {
                ForEach(Array(displaySteps.enumerated()), id: \.offset) { i, step in
                    TimedStepRow(stepNumber: i + 1, stepText: step, timerEngine: timerEngine, style: .eyebrow)
                }
            }
            .padding(.horizontal, 20)
        }
    }

    @ViewBuilder private var directionsRepairButton: some View {
        // AI cleanup — reorders, de-dupes, and rewrites garbled or missing steps via the
        // Worker; falls back silently offline.
        if RecipeImportAI.isAvailable && !displaySteps.isEmpty {
            Button { Task { await fixInstructionsWithAI() } } label: {
                toolChip(aiFixing ? "Fixing…" : "Fix with AI", systemImage: "wand.and.stars", busy: aiFixing)
            }
            .buttonStyle(.plain)
            .disabled(aiFixing)
            .a11yButton("Fix instructions with AI")
        }
    }

    private var exploreChips: [String] {
        var chips: [String] = []
        func add(_ value: String?) {
            let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !trimmed.isEmpty, trimmed.lowercased() != "other",
                  !chips.contains(where: { $0.caseInsensitiveCompare(trimmed) == .orderedSame }) else { return }
            chips.append(trimmed)
        }
        if coverEyebrow != "My Recipe" { add(coverEyebrow) }
        let minutes = (FinderDuration.minutes(recipe.prepTime) ?? 0) + (FinderDuration.minutes(recipe.cookTime) ?? 0)
        if minutes > 0 {
            add(minutes <= 30 ? "< 30 Min" : minutes <= 60 ? "< 1 Hr" : "Over 1 Hr")
        }
        add(recipe.cuisine)
        for value in (recipe.categories ?? []) + recipe.tags { add(value) }
        return Array(chips.prefix(10))
    }

    @ViewBuilder private var editorialMoreInfo: some View {
        if !exploreChips.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                sectionHeading("More to Explore", subtitle: nil)
                RecipeChipFlow(spacing: 8) {
                    ForEach(exploreChips, id: \.self) { chip in
                        Text(chip)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(session.themeTextColor)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .stockedPastelCard(radius: 16)
                    }
                }
            }
            .padding(.horizontal, 20)
        }

        // ── Nutrition summary ─────────────────────────────────
        if let n = nutritionSummary {
            let dri = DRITable.adult
            VStack(alignment: .leading, spacing: 12) {
                sectionHeading("Nutrition", subtitle: "Per serving")
                VStack(spacing: 0) {
                    HStack(spacing: 0) {
                        nutriStat(label: "Cal", value: "\(n.cal)",
                                  dv: "\(DRITable.percent(Double(n.cal), of: Double(dri.calories)))%")
                        Divider().frame(height: 40)
                        nutriStat(label: "Protein", value: "\(n.protein)g",
                                  dv: "\(DRITable.percent(n.protein, of: dri.protein))%")
                        Divider().frame(height: 40)
                        nutriStat(label: "Carbs", value: "\(n.carbs)g",
                                  dv: "\(DRITable.percent(n.carbs, of: dri.totalCarbs))%")
                        Divider().frame(height: 40)
                        nutriStat(label: "Fat", value: "\(n.fat)g",
                                  dv: "\(DRITable.percent(n.fat, of: dri.totalFat))%")
                    }
                    .padding(.top, 10)
                    HStack {
                        Spacer()
                        Text("% Daily Value per serving · 2000 cal diet")
                            .scaledFont(9)
                            .foregroundStyle(session.themeSecondaryText)
                            .padding(.horizontal, 12).padding(.vertical, 6)
                    }
                }
                .stockedPastelCard(radius: 12)
            }
            .padding(.horizontal, 20)
        }

        // ── Notes ─────────────────────────────────────────────
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                sectionHeading("Notes", subtitle: nil)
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
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(Color.stockedAccentInk)
                .buttonStyle(.plain)
                .frame(minHeight: 44)
            }
            Group {
                if showNotesEdit {
                    TextEditor(text: $notesText)
                        .stockedTextEditorContent(minimumHeight: 80)
                        .stockedInputSurface()
                } else {
                    Text(recipe.notes.isEmpty ? "Tap Edit to add notes — modifications, tips, what you'd change next time." : recipe.notes)
                        .font(.subheadline)
                        .foregroundStyle(recipe.notes.isEmpty
                            ? session.themeTextColor.opacity(0.4)
                            : session.themeTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .stockedPastelCard(radius: 12)
                }
            }
        }
        .padding(.horizontal, 20)

        // Substitutions
        RecipeSubstitutionsSection(
            ingredientNames: recipe.ingredients.map { $0.name },
            isExpanded: $showSubstitutions,
            scrollTarget: $substitutionScrollTarget
        )
        .id("recipe-substitutions")

        // Kitchen Tips
        RecipeKitchenTipsSection()

        RecipeMoreLikeThis(cuisine: recipe.cuisine, excludingID: recipe.id)

        // Source credit stays discreet, at the end of More Info. Text only, no hand-off.
        VStack(alignment: .leading, spacing: 6) {
            Text("Source").font(.subheadline.bold()).foregroundStyle(session.themeTextColor)
                .accessibilityAddTraits(.isHeader)
            RecipeCreditsView(recipe: recipe)
        }
        .padding(.horizontal, 20)
    }

    private func planInCookLater() {
        planningContext = .recipe(
            title: recipe.title,
            ingredients: recipe.ingredients.map {
                [$0.amount, $0.name].filter { !$0.isEmpty }.joined(separator: " ")
            },
            servings: scaledServings,
            imageURL: recipe.imageURL,
            suggestedDay: 1
        )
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
    var height: CGFloat = 290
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
                    .frame(maxWidth: .infinity, minHeight: height, alignment: .bottomLeading)
                    .background(alignment: .top) {
                        ZStack(alignment: .top) {
                            artwork().accessibilityHidden(true).frame(maxWidth: .infinity)
                            LinearGradient(stops: [
                                .init(color: .clear, location: 0),
                                .init(color: .black.opacity(0.36), location: 0.36),
                                .init(color: .black.opacity(0.78), location: 0.58),
                                .init(color: .black, location: 1)
                            ], startPoint: .top, endPoint: .bottom)
                            .frame(height: height)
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
    @State private var catalogue: [UserRecipe] = []

    private var category: String { cuisine.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        if !category.isEmpty, category.lowercased() != "other" {
            let saved = Array(session.guestStore.userRecipes.lazy.filter {
                $0.id != excludingID && $0.belongsToMyCollection && $0.cuisine.caseInsensitiveCompare(category) == .orderedSame
            }.prefix(3))
            let savedIDs = Set(saved.map(\.id))
            let related = saved + catalogue.filter { !savedIDs.contains($0.id) }.prefix(max(0, 4 - saved.count))
            VStack(alignment: .leading, spacing: 10) {
                if !related.isEmpty {
                    Text("Related Recipes").font(.headline).accessibilityAddTraits(.isHeader)
                    ForEach(related) { relatedRecipe in
                        NavigationLink {
                            UserRecipeDetailView(recipe: relatedRecipe)
                        } label: {
                            Label(relatedRecipe.title.recipeDisplayTitle,
                                  systemImage: savedIDs.contains(relatedRecipe.id) ? "bookmark" : "book")
                                .frame(minHeight: 44, alignment: .leading)
                        }
                    }
                }
            }
            .foregroundStyle(session.themeTextColor)
            .padding(.horizontal, 24)
            .task(id: category) {
                // Only complete recipes: directions plus a usable photo, same as everywhere else.
                let found = await RecipeDatabaseManager.shared.suggestions(for: category, limit: 12)
                catalogue = found.filter {
                    $0.id != excludingID && !$0.steps.isEmpty && $0.ingredients.count >= 3
                        && RecipeDisplayPolicy.isLikelyRecipeImageURL($0.imageURL, sourceURL: $0.sourceURL)
                }.prefix(4).map { FinderData.recipe($0) }
            }
        }
    }
}


// MARK: - Recipe page (magazine layout) components

/// Colour sampled from the bottom band of a recipe photo, darkened so white text reads on it.
nonisolated enum RecipeCoverTint {
    static let fallback = Color(red: 0.29, green: 0.22, blue: 0.17)

    static func sample(data: Data?, cached: CGImage?) -> Color? {
        if let data, let source = CGImageSourceCreateWithData(data as CFData, nil),
           let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, [
               kCGImageSourceCreateThumbnailFromImageAlways: true,
               kCGImageSourceCreateThumbnailWithTransform: true,
               kCGImageSourceThumbnailMaxPixelSize: 48
           ] as CFDictionary) {
            return tint(of: thumb)
        }
        if let cached { return tint(of: cached) }
        return nil
    }

    static func tint(of image: CGImage) -> Color? {
        let band = CGRect(x: 0, y: image.height * 2 / 3, width: image.width, height: max(1, image.height / 3))
        let cropped = image.cropping(to: band) ?? image
        var pixel = [UInt8](repeating: 0, count: 4)
        let drawn: Bool = pixel.withUnsafeMutableBytes { buffer in
            guard let context = CGContext(data: buffer.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .medium
            context.draw(cropped, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn else { return nil }
        let color = UIColor(red: CGFloat(pixel[0]) / 255, green: CGFloat(pixel[1]) / 255,
                            blue: CGFloat(pixel[2]) / 255, alpha: 1)
        var hue: CGFloat = 0, saturation: CGFloat = 0, brightness: CGFloat = 0, alpha: CGFloat = 0
        guard color.getHue(&hue, saturation: &saturation, brightness: &brightness, alpha: &alpha) else { return nil }
        return Color(hue: hue, saturation: min(saturation, 0.55),
                     brightness: min(max(brightness * 0.5, 0.17), 0.34))
    }
}

/// Pinned Ingredients / Directions / More Info control, on the cover tint.
struct RecipeNewsTabStrip: View {
    @Binding var selection: RecipeEditorialSection
    let tint: Color
    var contentWidth: CGFloat = .infinity
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        Group {
            if typeSize.isAccessibilitySize {
                // Large text: keep each label whole and let the strip scroll.
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 22) { tabs(equalWidth: false) }.padding(.horizontal, 20)
                }
            } else {
                HStack(spacing: 0) { tabs(equalWidth: true) }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: contentWidth)
            }
        }
        .frame(maxWidth: .infinity)
        .background(tint)
        .overlay(alignment: .bottom) {
            Rectangle().fill(.white.opacity(0.12)).frame(height: 0.5).accessibilityHidden(true)
        }
    }
}

extension RecipeNewsTabStrip {
    @ViewBuilder fileprivate func tabs(equalWidth: Bool) -> some View {
        ForEach(RecipeEditorialSection.allCases) { section in
            Button {
                selection = section
            } label: {
                Text(section.rawValue)
                    .font(.footnote.weight(selection == section ? .bold : .semibold))
                    .foregroundStyle(.white.opacity(selection == section ? 1 : 0.55))
                    .lineLimit(1)
                    .fixedSize(horizontal: !equalWidth, vertical: false)
                    .minimumScaleFactor(equalWidth ? 0.7 : 1)
                    .frame(maxWidth: equalWidth ? .infinity : nil, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(selection == section ? .isSelected : [])
        }
    }
}

/// Wrapping row for the More to Explore chips.
struct RecipeChipFlow: Layout {
    var spacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowHeight: CGFloat = 0, widest: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > 0, x + size.width > width { x = 0; y += rowHeight + spacing; rowHeight = 0 }
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
            widest = max(widest, x - spacing)
        }
        return CGSize(width: proposal.width ?? widest, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x > bounds.minX, x + size.width > bounds.maxX { x = bounds.minX; y += rowHeight + spacing; rowHeight = 0 }
            view.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}

/// More Like This: your saved recipes in the same cuisine first, then complete recipes
/// (directions, ingredients and a usable photo) from the shared catalogue.
struct RecipeMoreLikeThis: View {
    @Environment(AppSession.self) private var session
    let cuisine: String
    var excludingID: UUID? = nil
    @State private var catalogue: [UserRecipe] = []

    private var category: String { cuisine.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        if !category.isEmpty, category.lowercased() != "other" {
            let saved = Array(session.guestStore.userRecipes.lazy.filter {
                $0.id != excludingID && $0.belongsToMyCollection && $0.cuisine.caseInsensitiveCompare(category) == .orderedSame
            }.prefix(4))
            let savedIDs = Set(saved.map(\.id))
            let related = saved + catalogue.filter { !savedIDs.contains($0.id) }.prefix(max(0, 8 - saved.count))
            VStack(alignment: .leading, spacing: 12) {
                if !related.isEmpty {
                    Text("More Like This")
                        .font(.title2.bold())
                        .foregroundStyle(session.themeTextColor)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.horizontal, 20)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(alignment: .top, spacing: 12) {
                            ForEach(related) { item in
                                NavigationLink {
                                    UserRecipeDetailView(recipe: item)
                                } label: {
                                    card(item, saved: savedIDs.contains(item.id))
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 20)
                    }
                }
            }
            .task(id: category) {
                let found = await RecipeDatabaseManager.shared.suggestions(for: category, limit: 16)
                catalogue = found.filter {
                    $0.id != excludingID && !$0.steps.isEmpty && $0.ingredients.count >= 3
                        && RecipeDisplayPolicy.isLikelyRecipeImageURL($0.imageURL, sourceURL: $0.sourceURL)
                }.prefix(8).map { FinderData.recipe($0) }
            }
        }
    }

    private func card(_ item: UserRecipe, saved: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            RecipeHeroImage(imageData: item.imageData, imageURL: item.imageURL, recipeName: item.title, height: 190)
                .frame(width: 160, height: 190)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(alignment: .topLeading) {
                    Text(saved ? "MY COLLECTION" : (item.sourceName?.uppercased() ?? "RECIPE"))
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(.black.opacity(0.45), in: Capsule())
                        .padding(8)
                }
            Text(item.title.recipeDisplayTitle)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(session.themeTextColor)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            let total = (FinderDuration.minutes(item.prepTime) ?? 0) + (FinderDuration.minutes(item.cookTime) ?? 0)
            if total > 0 {
                Text("\(total) min").font(.caption).foregroundStyle(session.themeSecondaryText)
            }
        }
        .frame(width: 160, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
