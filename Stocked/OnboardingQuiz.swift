// OnboardingQuiz.swift — adaptive, profile-backed onboarding questionnaire.
import SwiftUI

struct OnboardingQuiz: View {
    @Environment(AppSession.self) var session
    @Environment(\.dismiss) var quizDismiss
    @Environment(\.stockedMotion) private var motion

    // ── State ──────────────────────────────────────────────────────
    @State private var step:          Int    = 0
    // Welcome + six decisions that immediately change recipe safety or ranking.
    // Scheduling and equipment remain editable later; they no longer delay first value.
    let totalSteps = 7

    @State private var householdSize  = 2
    @State private var cookingGoal    = ""
    @State private var dietaryStyle   = ""
    @State private var allergens:     [String] = []
    @State private var cuisinePrefs:  [String] = []
    @State private var skillLevel     = ""
    @State private var weeklyMeals    = 5
    @State private var mealPrepDay    = ""
    @State private var budgetLevel    = ""
    @State private var cookingEquipment: [String] = []

    @State private var avatarEmoji      = "👨‍🍳"
    @State private var showAvatarPicker = false
    @State private var didHydrateProfile = false
    @State private var isCompleting = false

    private let avatarGrid: [[String]] = [
        ["👨‍🍳","👨🏻‍🍳","👨🏼‍🍳","👨🏽‍🍳","👨🏾‍🍳","👨🏿‍🍳"],
        ["👩‍🍳","👩🏻‍🍳","👩🏼‍🍳","👩🏽‍🍳","👩🏾‍🍳","👩🏿‍🍳"],
        ["🧑‍🍳","🧑🏻‍🍳","🧑🏼‍🍳","🧑🏽‍🍳","🧑🏾‍🍳","🧑🏿‍🍳"],
    ]

    // ── Layout ─────────────────────────────────────────────────────

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                if step > 0 && step < totalSteps {
                    Button(action: goBack) {
                        Label("Back", systemImage: "chevron.backward")
                            .font(.stocked(.subheadline))
                            .frame(minHeight: 44)
                    }
                    .buttonStyle(.plain)
                }
                Spacer(minLength: 8)
                if step < totalSteps {
                    Text("Step \(step + 1) of \(totalSteps)")
                        .font(.stocked(.caption)).monospacedDigit()
                        .foregroundStyle(session.themeSecondaryText)
                    Spacer(minLength: 8)
                    Button("Skip setup") { completeOnboarding() }
                        .font(.stocked(.subheadline))
                        .frame(minHeight: 44)
                        .buttonStyle(.plain)
                }
            }
            .foregroundStyle(session.themeTextColor)
            .padding(.horizontal, 22)
            if step < totalSteps {
                ProgressView(value: Double(step + 1), total: Double(totalSteps))
                    .tint(session.accentColor)
                    .accessibilityLabel("Setup progress")
                    .padding(.horizontal, 22)
            }
            ScrollView {
                stepContent
                    .id(step)
                    .transition(.opacity)
                    .padding(.vertical, 24)
                    .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .frame(maxWidth: 600)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(session.themeBgColor.ignoresSafeArea())
        .stockedThemeEnvironment()
        .disabled(isCompleting)
        .onAppear { hydrateFromPersistedProfileIfNeeded() }
    }

    private func goForward() {
        guard step < totalSteps - 1 else { return }
        motion.animate(.navigation, intent: .opacity) { step += 1 }
    }

    private func goBack() {
        guard step > 0 else { return }
        motion.animate(.navigation, intent: .opacity) { step -= 1 }
    }

    private func advance() { goForward() }

    // ── Step content router ─────────────────────────────────────────
    @ViewBuilder
    private var stepContent: some View {
        switch step {
        case 0:  welcomeCard
        case 1:  householdCard
        case 2:  goalCard
        case 3:  dietCard
        case 4:  allergenCard
        case 5:  cuisineCard
        case 6:  skillCard
        default: finishCard   // budget/kids step removed
        }
    }

    // ── Card shared components ──────────────────────────────────────
    private func cardHeader(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 10) {
            Image(systemName: icon)
                .font(.stockedSans(23, weight: .semibold))
                .foregroundStyle(Color.stockedAccentInk)
                .frame(width: 54, height: 54)
                .background(session.themeCardColor, in: Circle())
                .accessibilityHidden(true)
            Text(title)
                .scaledFont(22, weight: .bold, design: .serif)
                .foregroundStyle(session.themeTextColor)
                .multilineTextAlignment(.center)
            Text(subtitle)
                .scaledFont(14)
                .foregroundStyle(session.themeSecondaryText)
                .multilineTextAlignment(.center)
        }
        .padding(.horizontal, 22)
        .padding(.top, 8)
    }

    private func continueButton(label: String = "Continue", enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .scaledFont(16, weight: .semibold, design: .serif)
                .foregroundStyle(enabled ? Color.stockedWhite : Color.stockedWhite.opacity(0.7))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 15)
                .background(
                    RoundedRectangle(cornerRadius: 50)
                        .fill(enabled ? Color.stockedCharcoal : Color.stockedCharcoal.opacity(0.35))
                )
        }
        .disabled(!enabled)
        .buttonStyle(.plain)
        .padding(.horizontal, 22)
    }

    private func chip(_ label: String, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(label)
                .font(.stockedSystem(size: 13, weight: selected ? .bold : .medium, design: .serif))
                .foregroundStyle(selected ? Color.white : session.themeTextColor)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, minHeight: 44, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd)
                        .fill(selected ? session.themeButtonColor : session.themeCardColor)
                )
        }
        .buttonStyle(StockedTactileButtonStyle())
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // ── Step 0: Welcome ─────────────────────────────────────────────
    private var welcomeCard: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Set up your kitchen")
                    .scaledFont(25, weight: .bold, design: .serif)
                    .foregroundStyle(session.themeTextColor)
                    .accessibilityAddTraits(.isHeader)
                Text("Pick a few preferences for recipes and portions, or go straight to your kitchen.")
                    .scaledFont(15)
                    .foregroundStyle(session.themeSecondaryText)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 22)

            continueButton(label: "Set up preferences") { advance() }

            Button {
                motion.animate(.selection, intent: .opacity) { showAvatarPicker.toggle() }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "person.crop.circle")
                        .font(.system(size: 22)).accessibilityHidden(true)
                    Text(showAvatarPicker ? "Hide avatar choices" : "Change avatar")
                        .font(.stocked(.subheadline))
                    Spacer(minLength: 4)
                }
                .foregroundStyle(session.themeTextColor)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityHint("Optional")
            .padding(.horizontal, 22)

            if showAvatarPicker {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 44), spacing: 4)], spacing: 4) {
                    ForEach(avatarGrid.flatMap { $0 }, id: \.self) { e in
                        Button {
                            motion.animate(.selection, intent: .opacity) {
                                avatarEmoji = e
                                showAvatarPicker = false
                            }
                        } label: {
                            Text(e)
                                .font(.system(size: 23))
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(avatarEmoji == e ? Color.stockedGold.opacity(0.2) : Color.clear,
                                            in: RoundedRectangle(cornerRadius: StockedUI.cornerRadiusSm))
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(avatarEmoji == e ? .isSelected : [])
                    }
                }
                .padding(.horizontal, 22)
                .transition(.opacity)
            }
        }
    }

    // ── Step 1: Household ───────────────────────────────────────────
    private var householdCard: some View {
        VStack(spacing: 16) {
            cardHeader(icon: "person.2", title: "How many are you cooking for?",
                       subtitle: "Include yourself. Stocked uses this as your usual serving count.")
            StockedEqualHeightGrid(items: [1,2,3,4,5,6], id: \.self, columns: 2, spacing: 10) { n in
                    chip(n == 1 ? "Just me" : n == 6 ? "6 or more" : "\(n) people",
                         selected: householdSize == n) { householdSize = n }

            }.padding(.horizontal, 22)
            continueButton { advance() }
        }
    }

    // ── Step 2: Goal ────────────────────────────────────────────────
    private var goalCard: some View {
        let goals = ["Eat Healthier", "Cook Faster", "Explore Cuisines",
                     "Reduce Waste", "Stress Less", "Decision Fatigue"]
        return VStack(spacing: 16) {
            cardHeader(icon: "target", title: "What would make cooking easier?",
                       subtitle: "Pick one to help order your recommendations.")
            StockedEqualHeightGrid(items: goals, id: \.self, columns: 2, spacing: 10) { label in
                    chip(label, selected: cookingGoal == label) { cookingGoal = label }

            }.padding(.horizontal, 22)
            continueButton(enabled: !cookingGoal.isEmpty) { advance() }
        }
    }

    // ── Step 3: Diet ────────────────────────────────────────────────
    private var dietCard: some View {
        let styles = ["Omnivore", "Pescatarian", "Vegetarian",
                      "Vegan", "Keto / Low-Carb", "No Preference"]
        return VStack(spacing: 16) {
            cardHeader(icon: "fork.knife", title: "How do you like to eat?",
                       subtitle: "Choose a dietary preference, or pick No Preference.")
            StockedEqualHeightGrid(items: styles, id: \.self, columns: 2, spacing: 10) { label in
                    chip(label, selected: dietaryStyle == label) { dietaryStyle = label }

            }.padding(.horizontal, 22)
            continueButton(enabled: !dietaryStyle.isEmpty) { advance() }
        }
    }

    // ── Step 4: Allergens ───────────────────────────────────────────
    private var allergenCard: some View {
        let all = ["Peanuts", "Tree Nuts", "Dairy", "Eggs", "Fish",
                   "Shellfish", "Gluten", "Soy", "Corn", "None"]
        return VStack(spacing: 16) {
            cardHeader(icon: "exclamationmark.shield", title: "Any foods to avoid?",
                       subtitle: "Choose all that apply. Always check ingredient labels.")
            StockedEqualHeightGrid(items: all, id: \.self, columns: 2, spacing: 10) { item in
                    chip(item, selected: item == "None" ? allergens.isEmpty : allergens.contains(item)) {
                        if item == "None" { allergens.removeAll() }
                        else if allergens.contains(item) { allergens.removeAll { $0 == item } }
                        else { allergens.append(item) }
                    }

            }.padding(.horizontal, 22)
            continueButton { advance() }
        }
    }

    // ── Step 5: Cuisines ────────────────────────────────────────────
    // Consolidated: Greek→Mediterranean, Korean/Japanese/Vietnamese/Thai/Chinese→Asian, Spanish→Mediterranean, Sri Lankan→Indian
    private var cuisineCard: some View {
        let cuisines = RecipeTaxonomy.cuisines
        return VStack(spacing: 16) {
            cardHeader(icon: "globe", title: "Which cuisines do you enjoy?",
                       subtitle: "Pick any favorites, or continue without choosing.")
            StockedEqualHeightGrid(items: cuisines, id: \.self, columns: 3, spacing: 10) { label in
                    chip(label, selected: cuisinePrefs.contains(label)) {
                        if cuisinePrefs.contains(label) { cuisinePrefs.removeAll { $0 == label } }
                        else { cuisinePrefs.append(label) }
                    }

            }.padding(.horizontal, 22)
            continueButton { advance() }
        }
    }

    // ── Step 6: Skill ───────────────────────────────────────────────
    private var skillCard: some View {
        let levels: [(String,String,String)] = [
            ("🥚","Beginner","I can scramble eggs and boil water"),
            ("🍳","Home Cook","I follow recipes confidently"),
            ("👨‍🍳","Experienced","I improvise and experiment often"),
            ("⭐️","Enthusiast","I study techniques and love to push limits"),
        ]
        return VStack(spacing: 16) {
            cardHeader(icon: "book", title: "What’s your cooking experience?",
                       subtitle: "Choose the level that works for you.")
            VStack(spacing: 8) {
                ForEach(levels, id: \.1) { emoji, label, desc in
                    Button { skillLevel = label } label: {
                        HStack(spacing: 12) {
                            Text(emoji).scaledFont(22)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(label).scaledFont(14, weight: .semibold, design: .serif)
                                    .foregroundStyle(session.themeTextColor)
                                Text(desc).scaledFont(11).foregroundStyle(session.themeSecondaryText)
                            }
                            Spacer()
                            if skillLevel == label {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(Color.stockedAccentInk)
                            }
                        }
                        .padding(14)
                        .background(skillLevel == label ? Color.stockedGold.opacity(0.1) : session.themeCardColor)
                        .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
                        .overlay(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd).stroke(skillLevel == label ? Color.stockedGold : Color.clear, lineWidth: 1.5))
                    }.buttonStyle(.plain)
                }
            }.padding(.horizontal, 22)
            continueButton(label: "Save preferences", enabled: !skillLevel.isEmpty) { finishQuiz() }
        }
    }

    // ── Finish card ─────────────────────────────────────────────────
    private var finishCard: some View {
        VStack(spacing: 16) {
            Image(systemName: "checkmark.circle").scaledFont(38).foregroundStyle(Color.stockedSuccessInk).accessibilityHidden(true)
            Text("You’re ready to start")
                .scaledFont(22, weight: .bold, design: .serif)
                .foregroundStyle(session.themeTextColor)
                .multilineTextAlignment(.center)
            Text("Preferences saved. Add a few ingredients on Home to see meals that use what you already have.")
                .scaledFont(14).foregroundStyle(session.themeSecondaryText)
                .multilineTextAlignment(.center).padding(.horizontal, 22)
            continueButton(label: "Open my kitchen") {
                completeOnboarding()
            }
        }
    }

    // ── Save profile ────────────────────────────────────────────────
    private func finishQuiz() {
        persistCurrentProfile()
        // NOTE: do NOT set quizCompleted here — that would make RootView swap to
        // MainTabView mid-animation (blanks iPad). Only the finish card's "Start
        // Cooking" button flips quizCompleted, via completeOnboarding().
        motion.animate(.navigation, intent: .opacity) { step = totalSteps }
    }

    private func persistCurrentProfile() {
        var p = session.guestStore.cookingProfile
        p.householdSize  = householdSize
        p.cookingGoal    = cookingGoal
        p.dietaryStyle   = dietaryStyle
        p.allergens      = allergens
        p.cuisinePrefs   = cuisinePrefs
        p.skillLevel     = skillLevel
        p.weeklyMealCount = weeklyMeals
        p.mealPrepDay    = mealPrepDay
        p.cookingEquipment = cookingEquipment
        p.avatarEmoji    = avatarEmoji
        p.completedSetup = true
        session.guestStore.cookingProfile = p
    }

    /// Re-running onboarding edits the existing profile instead of silently resetting
    /// answers to view-local defaults. Fresh installs still receive the model defaults.
    private func hydrateFromPersistedProfileIfNeeded() {
        guard !didHydrateProfile else { return }
        didHydrateProfile = true
        let p = session.guestStore.cookingProfile
        householdSize = p.householdSize
        cookingGoal = p.cookingGoal
        dietaryStyle = p.dietaryStyle
        allergens = p.allergens.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0 != "None" }
        cuisinePrefs = p.cuisinePrefs
        skillLevel = p.skillLevel
        weeklyMeals = p.weeklyMealCount
        mealPrepDay = p.mealPrepDay
        budgetLevel = p.budgetLevel
        cookingEquipment = p.cookingEquipment
        avatarEmoji = p.avatarEmoji
    }

    /// Single, reliable path out of onboarding into the app (Home).
    /// Order matters: settle login/name/profile first, then flip quizCompleted on a
    /// later runloop tick so RootView swaps to a fully-settled MainTabView instead of
    /// rebuilding mid-update (which showed a blank screen). Doing both syncronously
    /// fenced on iPad; too-short a delay left it blank — so we defer ~one frame and
    /// flip without an animation block.
    private func completeOnboarding() {
        guard !isCompleting else { return }
        isCompleting = true
        // The close/skip affordance uses this path too, so persist every answer made so
        // far. Previously skipping discarded the quiz while marking it complete.
        persistCurrentProfile()
        let name = session.displayName.trimmingCharacters(in: .whitespaces)
        session.enterKitchen(name: name.isEmpty ? "Chef" : name)
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 250_000_000)   // ~a few frames; reliable on device
            var tx = Transaction(); tx.disablesAnimations = true
            withTransaction(tx) { session.guestStore.quizCompleted = true }
        }
    }
}

#Preview { OnboardingQuiz().environment(AppSession()) }
