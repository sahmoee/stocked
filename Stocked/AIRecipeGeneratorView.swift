// AIRecipeGeneratorView.swift
//
// The "describe a recipe" screen. The user types what they want, optionally lists ingredients
// they have and picks a dietary preference and a rough time limit, then taps Generate. On success
// the generated recipe is shown for review and can be saved to the recipe vault.
//
// Matches the app's editorial style: serif headers, gold accents, dark-aware fields. Calls
// RecipeGeneratorAI, which talks to the Worker's recipeIdea endpoint.

import SwiftUI

struct AIRecipeGeneratorView: View {
    @Environment(AppSession.self) var session
    @Environment(\.dismiss) var dismiss
    @Environment(\.stockedDismiss) var stockedDismiss
    @Environment(\.stockedMotion) private var motion
    private func close() { if let stockedDismiss { stockedDismiss() } else { dismiss() } }


    // Input
    @State private var idea: String = ""
    @State private var haveText: String = ""        // comma-separated on-hand ingredients
    @State private var dietary: String = "Any"
    @State private var maxTime: String = "Any"
    @State private var servings: Int = 4
    @State private var useExpiringInventory = true

    // Flow
    @State private var isGenerating = false
    @State private var result: GeneratedRecipe? = nil
    @State private var errorText: String? = nil
    @State private var didSave = false
    @State private var saveError: String?
    @State private var chipRailPositions: [String: String] = [:]

    @FocusState private var ideaFocused: Bool

    init(initialIdea: String = "", initialIngredients: [String] = []) {
        _idea = State(initialValue: initialIdea)
        _haveText = State(initialValue: initialIngredients.joined(separator: ", "))
    }

    private let dietaryOptions = ["Any", "Vegetarian", "Vegan", "Gluten-free", "High-protein"]
    private let timeOptions    = ["Any", "15 min", "30 min", "1 hour"]

    private var ink: Color { session.isDarkMode ? Color.stockedWhite : Color.stockedCharcoal }
    private var fieldBg: Color { session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.45) }

    var body: some View {
        ZStack {
            session.themeBgColor.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: 22) {
                        if let result {
                            resultCard(result)
                        } else {
                            inputForm
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
                    .padding(.bottom, 40)
                }
            }
        }
        .onAppear {
            // #C1 — default the dietary choice from the saved profile (still changeable).
            if dietary == "Any" {
                let style = session.guestStore.cookingProfile.dietaryStyle
                if dietaryOptions.contains(where: { $0.caseInsensitiveCompare(style) == .orderedSame }) {
                    dietary = dietaryOptions.first { $0.caseInsensitiveCompare(style) == .orderedSame } ?? "Any"
                }
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(result == nil ? "Create with AI" : "Your Recipe")
                    .font(.stockedSerif(24, weight: .bold))
                    .foregroundStyle(session.themeTextColor)
                Text(result == nil ? "Describe it and we'll build the recipe." : "Review, then save it to your vault.")
                    .scaledFont(12.5)
                    .foregroundStyle(session.themeTextColor.opacity(0.7))
            }
            Spacer()
            Button { close() } label: {
                Image(systemName: "xmark")
                    .scaledFont(13, weight: .semibold)
                    .foregroundStyle(session.themeTextColor.opacity(0.7))
                    .frame(width: 44, height: 44)
                    .background((session.isDarkMode ? Color.stockedWhite : Color.stockedCharcoal).opacity(0.08))
                    .clipShape(Circle())
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 20)
        .padding(.top, 12)
        .padding(.bottom, 12)
    }

    // MARK: - Input form

    private var inputForm: some View {
        VStack(alignment: .leading, spacing: 22) {
            // Description
            field(label: "What do you want to make?") {
                TextField("e.g. peanut butter cookies, a cozy soup for a rainy day…",
                          text: $idea, axis: .vertical)
                    .textFieldStyle(.plain)
                    .lineLimit(2...)
                    .scaledFont(15)
                    .foregroundStyle(ink)
                    .focused($ideaFocused)
            }

            // On-hand ingredients
            field(label: "Ingredients you have (optional)") {
                TextField("comma separated — chicken, rice, garlic…", text: $haveText)
                    .textFieldStyle(.plain)
                    .scaledFont(15)
                    .foregroundStyle(ink)
            }

            // Dietary chips
            VStack(alignment: .leading, spacing: 8) {
                fieldLabel("Dietary")
                chipRow(dietaryOptions, selection: $dietary)
            }

            // Time chips
            VStack(alignment: .leading, spacing: 8) {
                fieldLabel("Time")
                chipRow(timeOptions, selection: $maxTime)
            }

            Stepper(value: $servings, in: 1...24) {
                HStack {
                    fieldLabel("Servings")
                    Spacer()
                    Text("\(servings)").scaledFont(14, weight: .bold).foregroundStyle(ink)
                }
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12).fill(fieldBg))

            Toggle(isOn: $useExpiringInventory) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Use expiring inventory").scaledFont(14, weight: .semibold).foregroundStyle(ink)
                    Text("Prioritize up to five safe items that need using soon")
                        .scaledFont(11.5).foregroundStyle(session.themeTextColor.opacity(0.7))
                }
            }
            .tint(Color.stockedGold)

            if let errorText {
                Text(errorText)
                    .scaledFont(13)
                    .foregroundStyle(Color.stockedWarningInk)
                    .padding(.top, 2)
            }

            // Generate
            Button {
                Task { await generate() }
            } label: {
                HStack(spacing: 8) {
                    if isGenerating {
                        ProgressView().tint(Color.stockedWhite)
                        Text("Generating…")
                    } else {
                        Image(systemName: "sparkles")
                        Text("Generate Recipe")
                    }
                }
                .scaledFont(16, weight: .semibold)
                .foregroundStyle(Color.stockedWhite)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(Color.stockedGold.opacity(canGenerate ? 1 : 0.4))
                .clipShape(RoundedRectangle(cornerRadius: 14))
            }
            .buttonStyle(.plain)
            .disabled(!canGenerate || isGenerating)
            .padding(.top, 4)

            if !RecipeGeneratorAI.isOnDeviceAvailable {
                Text("Recipe creation needs Apple Intelligence to be available on this device. You can still browse, import, or write recipes.")
                    .scaledFont(12)
                    .foregroundStyle(session.themeTextColor.opacity(0.7))
            }
        }
    }

    private var canGenerate: Bool {
        idea.trimmingCharacters(in: .whitespacesAndNewlines).count >= 3 && RecipeGeneratorAI.isOnDeviceAvailable
    }

    // MARK: - Result

    private func resultCard(_ r: GeneratedRecipe) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(r.title.recipeDisplayTitle)
                .font(.stockedSerif(22, weight: .bold))
                .foregroundStyle(session.themeTextColor)

            Text("AI-generated. Check ingredients and quantities, especially for allergies, before cooking.")
                .scaledFont(12)
                .foregroundStyle(session.themeTextColor.opacity(0.8))

            HStack(spacing: 14) {
                if !r.cookTime.isEmpty { metaPill(icon: "clock", text: r.cookTime) }
                metaPill(icon: "person.2", text: "\(r.servings) servings")
                metaPill(icon: "chart.bar", text: r.difficulty)
            }

            if !r.ingredients.isEmpty {
                sectionTitle("Ingredients")
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(r.ingredients) { ing in
                        HStack(alignment: .top, spacing: 8) {
                            Text("•").foregroundStyle(Color.stockedAccentInk)
                            Text(ing.amount.isEmpty ? ing.name : "\(ing.amount) \(ing.name)")
                                .scaledFont(14)
                                .foregroundStyle(session.themeTextColor.opacity(0.85))
                        }
                    }
                }
            }

            if !r.steps.isEmpty {
                sectionTitle("Steps")
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(Array(r.steps.enumerated()), id: \.offset) { idx, step in
                        HStack(alignment: .top, spacing: 10) {
                            Text("\(idx + 1)")
                                .scaledFont(12, weight: .bold)
                                .foregroundStyle(Color.stockedWhite)
                                .frame(width: 22, height: 22)
                                .background(Circle().fill(Color.stockedGold))
                            Text(step)
                                .scaledFont(14)
                                .foregroundStyle(session.themeTextColor.opacity(0.85))
                        }
                    }
                }
            }

            if !r.tips.isEmpty {
                sectionTitle("Notes")
                Text(r.tips)
                    .scaledFont(13.5)
                    .foregroundStyle(session.themeTextColor.opacity(0.7))
            }

            if let saveError {
                Text(saveError).scaledFont(13).foregroundStyle(Color.stockedErrorInk)
            }
            // Actions
            HStack(spacing: 12) {
                Button {
                    result = nil
                    didSave = false
                    saveError = nil
                } label: {
                    Text("Start Over")
                        .scaledFont(15, weight: .semibold)
                        .foregroundStyle(session.themeTextColor.opacity(0.7))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(RoundedRectangle(cornerRadius: 14).fill(fieldBg))
                }.buttonStyle(.plain)

                Button {
                    saveGeneratedDraft(r)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: didSave ? "checkmark" : "tray.and.arrow.down")
                        Text(didSave ? "Saved" : "Save Recipe")
                    }
                    .scaledFont(15, weight: .semibold)
                    .foregroundStyle(Color.stockedWhite)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 13)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Color.stockedGold))
                }
                .buttonStyle(.plain)
                .disabled(didSave)
            }
            .padding(.top, 8)
        }
    }

    private func saveGeneratedDraft(_ generated: GeneratedRecipe) {
        saveError = nil
        guard !didSave else { return }
        var recipe = RecipeAdapter.userRecipe(from: generated, persistentID: UUID())
        let original = recipe.instructions.joined(separator: "\n")
        guard !recipe.ingredients.isEmpty, !recipe.instructions.isEmpty,
              var privateSource = try? PortableRecipeSource(
                format: "AI Draft", filename: "Generated recipe", originalText: original) else {
            saveError = "This draft is incomplete. Try creating it again."
            return
        }
        privateSource.catalogueSharingApproved = false
        recipe.portableSource = privateSource
        recipe.sourceName = "Created with AI"
        session.guestStore.addUserRecipe(recipe)
        guard session.guestStore.userRecipes.contains(where: { $0.id == recipe.id }) else {
            saveError = "Your recipe wasn’t saved. Try again."
            return
        }
        didSave = true
        let saved = recipe
        Task(priority: .background) { await RecipeDatabaseManager.shared.save(userRecipe: saved) }
    }

    // MARK: - Generate action

    private func generate() async {
        errorText = nil
        ideaFocused = false
        isGenerating = true
        defer { isGenerating = false }

        let have = haveText.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
        // Pass the saved allergen profile through — the generator previously only
        // saw the free-text dietary chip, so an allergen was invisible to it.
        let mustUse = useExpiringInventory
            ? Array(session.guestStore.inventoryItems
                .filter { $0.effectiveLevel > 0 }
                .sorted { ($0.daysUntilExpiry ?? Int.max) < ($1.daysUntilExpiry ?? Int.max) }
                .prefix(5)
                .map(\.name))
            : []
        let opts = RecipeGeneratorAI.Options(
            haveItems: have,
            dietary: dietary == "Any" ? nil : dietary,
            maxTime: maxTime == "Any" ? nil : maxTime,
            servings: servings,
            cuisinePreference: session.guestStore.cookingProfile.cuisinePrefs,
            mustUse: Array(mustUse),
            dietaryRules: DietaryGuard.Rules(allergens: session.guestStore.cookingProfile.allergens)
        )
        if let recipe = await RecipeGeneratorAI.generateOnDevice(idea: idea, options: opts) {
            motion.animate(.selection, intent: .opacity) { result = recipe }
            AppAnalytics.shared.log(.recipeImported)
        } else {
            errorText = "Couldn't make a recipe from that request. Try a shorter description or simpler ingredients."
        }
    }

    // MARK: - Small building blocks

    @ViewBuilder private func field(label: String, @ViewBuilder content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            fieldLabel(label)
            content()
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(fieldBg))
        }
    }

    private func fieldLabel(_ s: String) -> some View {
        Text(s)
            .scaledFont(12.5, weight: .semibold)
            .foregroundStyle(session.themeTextColor.opacity(0.7))
    }

    private func sectionTitle(_ s: String) -> some View {
        Text(s)
            .scaledFont(13, weight: .bold)
            .foregroundStyle(Color.stockedAccentInk)
            .padding(.top, 4)
    }

    private func chipRow(_ options: [String], selection: Binding<String>) -> some View {
        let railKey = options.joined(separator: "|")
        let position = Binding<String?>(
            get: { chipRailPositions[railKey] },
            set: { value in
                if let value { chipRailPositions[railKey] = value }
                else { chipRailPositions.removeValue(forKey: railKey) }
            }
        )
        return ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 8) {
                ForEach(options, id: \.self) { opt in
                    let isOn = selection.wrappedValue == opt
                    Button {
                        motion.animate(.selection, intent: .spatial) {
                            selection.wrappedValue = opt
                            chipRailPositions[railKey] = opt
                        }
                    } label: {
                        Text(opt)
                            .scaledFont(13, weight: .semibold)
                            .foregroundStyle(isOn ? Color.stockedWhite : session.themeTextColor.opacity(0.7))
                            .padding(.horizontal, 14).padding(.vertical, 8)
                            .background(Capsule().fill(isOn ? Color.stockedGold : fieldBg))
                    }
                    .buttonStyle(.plain)
                    .id(opt)
                }
            }
            .stockedScrollTargetLayout()
        }
        .stockedHorizontalSnap()
        .scrollPosition(id: position, anchor: .center)
    }

    private func metaPill(icon: String, text: String) -> some View {
        HStack(spacing: 4) {
            Image(systemName: icon).scaledFont(11)
            Text(text).scaledFont(12, weight: .medium)
        }
        .foregroundStyle(session.themeTextColor.opacity(0.7))
    }
}

/// The single presentation surface for Create with AI. Every tab uses this wrapper,
/// so new controls and behavior cannot drift between Recipes, Cook, or future entry points.
struct AIRecipeGeneratorSheet: View {
    @Environment(AppSession.self) private var session

    var body: some View {
        NavigationStack {
            AIRecipeGeneratorView().environment(session)
        }
    }
}
