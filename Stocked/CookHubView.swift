// CookHubView.swift — the Cook tab entry (Cook Hub) and Cook Now Home.
//
// Checkpoint 1 of the Cook experience translation. Cook Hub is the top of the Cook tab: choose
// Cook Now (dinner tonight) or Cook Later (plan the week). Cook Now Home offers Build Around Food,
// Match My Mood, Surprise Me, plus an inventory-insight stack. Built from CookComponents and the
// package's navigation map. Cook Later and the deeper screens arrive in later checkpoints; their
// destinations are wired to existing flows where they already exist.

import SwiftUI

// MARK: - Cook Hub (Cook tab entry)

struct CookHubView: View {
    @Environment(AppSession.self) private var session
    @Environment(\.stockedLayout) private var layoutMetrics

    @State private var goCookNow = false
    @State private var goCookLater = false

    // RL-001 — paused/interrupted cooking session resume + RL-002 discard.
    private var cookRecord: ActiveCookSessionStore { .shared }
    @State private var resumeTarget: ActiveCookSessionSnapshot? = nil
    @State private var goResume = false
    @State private var showDiscardConfirm = false

    var body: some View {
        StockedShell(titleText: "Cook") {
            VStack(alignment: .leading, spacing: 18) {
                StockedEditorialHero(eyebrow: "\(StockedFormatters.timeOfDayGreeting), \(session.effectiveName)",
                    title: "What’s on the menu?",
                    subtitle: "Good food starts with what you have. Cook something now, or plan the week ahead.",
                    artwork: "pastel_ready_meal")
                    .padding(.horizontal, layoutMetrics.horizontalPadding)
                    .coachmarkAnchor("cook.header")

                // RL-001 — a paused (or force-closed) cooking session surfaces
                // here for one-tap resume straight to the exact saved step.
                if let paused = cookRecord.resumable {
                    CookSessionResumeCard(
                        snapshot: paused,
                        onResume: { resumeTarget = paused; goResume = true },
                        onDiscard: { showDiscardConfirm = true }
                    )
                    .padding(.horizontal, CookStyle.screenHPad)
                    .padding(.top, 12)
                }

                ForEach(HouseholdCookStore.shared.visibleEntries.filter {
                    $0.memberID != HouseholdSync.shared.memberId
                }) { presence in
                    HouseholdCookingCard(presence: presence)
                        .padding(.horizontal, CookStyle.screenHPad)
                }

                let choices = layoutMetrics.cookPathwayColumns > 1
                    ? AnyLayout(HStackLayout(alignment: .top, spacing: 16))
                    : AnyLayout(VStackLayout(spacing: 14))
                choices {
                    CookPhotoButton(
                        title: "Cook Now",
                        detail: "Solve tonight with what you already have.",
                        secondaryDetail: "See what’s makeable, almost-ready, and worth using up.",
                        assetName: "cook_photo_now", prominent: true
                    ) { goCookNow = true }
                    .coachmarkAnchor("cook.now")

                    CookPhotoButton(
                        title: "Cook Later",
                        detail: "Plan it. Shop for it. Prep it. Cook it.",
                        secondaryDetail: "Build the week, create the list, and stay ahead.",
                        assetName: "cook_photo_later", prominent: true
                    ) { goCookLater = true }
                    .coachmarkAnchor("cook.later")
                }
                .padding(.horizontal, CookStyle.screenHPad)
                .frame(maxWidth: .infinity)
            }
            .stockedSnapTargetLayout()
            .frame(maxWidth: layoutMetrics.readableContentWidth)
            .frame(maxWidth: .infinity)
        }
        .navigationDestination(isPresented: $goCookNow) { CookNowHomeView() }
        .navigationDestination(isPresented: $goCookLater) { CookLaterHomeView() }
        // RL-001 — resume goes DIRECTLY to the cooking screen at the saved
        // step, never through the recipe detail page.
        .navigationDestination(isPresented: $goResume) {
            if let resumeTarget {
                CookingFlashcardView(recipeTitle: resumeTarget.recipeTitle,
                                     ingredients: resumeTarget.ingredients,
                                     steps: resumeTarget.steps,
                                     baseServings: resumeTarget.servings,
                                     sessionSubs: resumeTarget.substitutions,
                                     resume: resumeTarget)
            }
        }
        // RL-002 — deliberate cancel with an explicit consequences explainer.
        .alert("Cancel this meal?", isPresented: $showDiscardConfirm) {
            Button("Keep It", role: .cancel) {}
            Button("Discard Progress", role: .destructive) {
                cookRecord.cancel()
                session.activeCook = nil
                HapticManager.select()
            }
        } message: {
            Text("Your saved progress and timers will be discarded, and this meal won't be recorded as cooked. Nothing is deducted from inventory. If it came from your plan, the planned meal stays.")
        }
        // Terminal/stale records never reappear as resumable.
        .task {
            cookRecord.clearIfStale()
            HouseholdCookStore.shared.pruneStale()
        }
        .onReceive(NotificationCenter.default.publisher(for: .stockedOpenCookLater)) { _ in
            goCookNow = false
            goCookLater = true
        }
        .onReceive(NotificationCenter.default.publisher(for: .stockedPopToRoot)) { _ in
            goResume = false   // collapse a resumed cook (e.g. after Cancel Meal)
        }
        .coachmarks(page: .cook, steps: CookCoachmarks.steps)
    }
}

// MARK: - Cook Now Home

// ═══════════════════════════════════════════════════════════════════
// Cook Now — Direction B inventory-first dashboard.
//
// Replaces the previous three-photography-card landing. The screen leads
// with what the kitchen can actually produce (classified by CookNowEngine),
// adapts its hierarchy when counts are zero, keeps the three pathways as
// compact secondary cards, and surfaces a focused Refresh Kitchen action.
// All counts come from real classification — nothing is hardcoded.
// ═══════════════════════════════════════════════════════════════════

struct CookNowHomeView: View {
    @Environment(AppSession.self) var session
    @Environment(\.stockedLayout) private var layoutMetrics
    @Environment(\.quickMenuCallbacks) private var quickMenu
    @Environment(\.stockedMotion) private var motion
    private var store: GuestDataStore { session.guestStore }
    private var dark: Bool { session.isDarkMode }

    // One Cook Now session per visit — rehydrated from a persisted snapshot when
    // its context hasn't expired, otherwise fresh with the household default.
    // Non-optional so it can be injected into every downstream destination's
    // environment; bootstrap() swaps in the rehydrated/household-seeded session.
    @State private var cookSession = CookNowSession(householdSize: 2)
    @State private var sessionReady = false

    // Classified snapshot — computed off the render path, never in body.
    @State private var snapshot = CookNowCompute.Output.empty
    /// False until the first classification finishes, so the screen shows "Checking your
    /// kitchen…" instead of flashing "We couldn't find a match yet." on every visit.
    @State private var hasComputed = false
    /// A classification pass is running. While it is, an empty result is not trusted.
    @State private var isClassifying = false
    /// The Discover catalog has been warmed from cache. Before that only starter meals are
    /// scored, so a "no matches" result on a stocked kitchen would be a false negative.
    @State private var catalogWarm = false

    private enum ContextDestination: String, Identifiable {
        case expiry, ready, almost, more
        var id: String { rawValue }
    }
    @State private var contextDestination: ContextDestination?

    // Navigation
    @State private var goBuildFood  = false
    @State private var goMood       = false
    @State private var goRefresh    = false
    @State private var goSurpriseDetail = false
    @State private var chipIngredient: String? = nil
    @State private var goChip = false
    // Adaptive workspace entry points
    @State private var goStartWith    = false
    @State private var goMakeableNow  = false
    @State private var goUseItUp      = false
    @State private var goFinishServe  = false
    // Two Cook Now pathways that drop straight into the illustrated sub-option screen rather
    // than introducing a second planning surface.
    @State private var goLeftovers    = false

    // RL-001 — paused/interrupted cooking session resume + RL-002 discard.
    private var cookRecord: ActiveCookSessionStore { .shared }
    @State private var resumeTarget: ActiveCookSessionSnapshot? = nil
    @State private var goResumeCook = false
    @State private var showDiscardConfirm = false

    var body: some View {
        StockedShell(showBack: true, titleText: "Cook Now") {
            VStack(alignment: .leading, spacing: 18) {

                header

                // RL-001 — the paused-session banner: distinguishes a paused
                // cook from planned/completed meals and resumes at the exact step.
                if let paused = cookRecord.resumable {
                    CookSessionResumeCard(
                        snapshot: paused,
                        onResume: { resumeTarget = paused; goResumeCook = true },
                        onDiscard: { showDiscardConfirm = true }
                    )
                    .padding(.horizontal, CookStyle.screenHPad)
                }

                if !hasComputed || (snapshot.emphasis == .noMatches && isClassifying) {
                    checkingKitchenState
                } else {
                switch snapshot.emphasis {
                case .emptyInventory:      emptyInventoryState
                case .readyAndAlmost:      readinessDashboard(lead: .ready)
                case .almostOnly:          readinessDashboard(lead: .almost)
                case .morePossibilitiesOnly: buildTowardState
                case .noMatches:
                    if snapshot.needsReview.isEmpty { noMatchesState }
                    else { substitutionsToReviewState }
                }
                }

                if snapshot.emphasis == .readyAndAlmost || snapshot.emphasis == .almostOnly {
                    ingredientChips
                    refreshKitchenCard
                }

                pathwaySection

                workspaceHubSection
            }
            .navigationDestination(isPresented: $goStartWith) { StartWithSomethingView().environment(cookSession) }
            .navigationDestination(isPresented: $goMakeableNow) { MakeableNowView().environment(cookSession) }
            .navigationDestination(isPresented: $goUseItUp) { UseSomethingUpView().environment(cookSession) }
            .navigationDestination(isPresented: $goFinishServe) { FinishAndServeView() }
            .navigationDestination(isPresented: $goBuildFood) { BuildAroundFoodView(servings: cookSession.servings).environment(cookSession) }
            .navigationDestination(isPresented: $goLeftovers) {
                FoodsSubOptionView(category: "Leftovers", icon: "🥡", servings: cookSession.servings)
            }
            .navigationDestination(isPresented: $goMood) { MatchMyMoodFlowView().environment(cookSession) }
            .navigationDestination(isPresented: $goRefresh) { RefreshKitchenView().environment(cookSession) }
            .stockedSheet(item: $contextDestination) { destination in
                StockedContextSheet {
                    switch destination {
                    case .expiry: FoodsSubOptionView(category: "Expiring Soon", icon: "📅", servings: cookSession.servings)
                        .environment(cookSession)
                    case .ready: CookNowResultsView(focus: .readyFirst).environment(cookSession)
                    case .almost: CookNowResultsView(focus: .almostFirst).environment(cookSession)
                    case .more: CookNowResultsView(focus: .morePossibilities).environment(cookSession)
                    }
                }
            }
            .navigationDestination(isPresented: $goSurpriseDetail) {
                SmartRecommendationView(mode: .surprise).environment(cookSession)
            }
            .navigationDestination(isPresented: $goChip) {
                if let chipIngredient {
                    SmartRecommendationView(mode: .ingredient(chipIngredient)).environment(cookSession)
                }
            }
            // RL-001 — resume goes DIRECTLY to the cooking screen at the saved step.
            .navigationDestination(isPresented: $goResumeCook) {
                if let resumeTarget {
                    CookingFlashcardView(recipeTitle: resumeTarget.recipeTitle,
                                         ingredients: resumeTarget.ingredients,
                                         steps: resumeTarget.steps,
                                         baseServings: resumeTarget.servings,
                                         sessionSubs: resumeTarget.substitutions,
                                         resume: resumeTarget)
                        .environment(cookSession)
                }
            }
        }
        // RL-002 — deliberate cancel with an explicit consequences explainer.
        .alert("Cancel this meal?", isPresented: $showDiscardConfirm) {
            Button("Keep It", role: .cancel) {}
            Button("Discard Progress", role: .destructive) {
                cookRecord.cancel()
                session.activeCook = nil
                HapticManager.select()
            }
        } message: {
            Text("Your saved progress and timers will be discarded, and this meal won't be recorded as cooked. Nothing is deducted from inventory. If it came from your plan, the planned meal stays.")
        }
        .task { bootstrap() }
        .onChange(of: store.inventoryRevision) { _, _ in recompute() }
        .onChange(of: store.planRevision) { _, _ in recompute() }
        .onChange(of: OnlineRecipesLoader.shared.revision) { _, _ in recompute() }
        .onDisappear { classificationTask?.cancel() }
        .onChange(of: store.recipeRevision) { _, _ in recompute() }
        .onReceive(NotificationCenter.default.publisher(for: .stockedPopToRoot)) { _ in
            goStartWith = false; goMakeableNow = false; goUseItUp = false; goFinishServe = false
            goBuildFood = false; goMood = false; goRefresh = false
            contextDestination = nil
            goSurpriseDetail = false; goChip = false; goResumeCook = false
            goLeftovers = false
        }
    }

    // MARK: Bootstrap / recompute

    private func bootstrap() {
        // Hydrate the Discover pool from its own persisted cache so Cook scores
        // the real recipe library, not just starter meals, even when the user
        // has not opened Recipes this session. Off-main decode; recomputes when
        // it lands.
        Task {
            await OnlineRecipesLoader.shared.warmFromCacheIfNeeded()
            catalogWarm = true
            recompute()
            // QA mode: re-check invariants once the real catalog is loaded.
            QABackgroundRunner.shared.runSoon()
        }
        if !sessionReady {
            if let snap = CookNowSession.loadPersisted() {
                cookSession = CookNowSession(snapshot: snap)
            } else {
                cookSession = CookNowSession(householdSize: store.cookingProfile.householdSize)
            }
            sessionReady = true
        }
        recompute()
    }

    private func recompute() {
        classificationTask?.cancel()
        isClassifying = true
        classificationTask = Task {
            if let result = await CookNowCompute.runYielding(store: store, session: cookSession),
               !Task.isCancelled { snapshot = result; hasComputed = true }
            if !Task.isCancelled { isClassifying = false }
        }
    }

    @State private var classificationTask: Task<Void, Never>?

    // MARK: Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Dinner is closer than you think.")
                        .scaledFont(24, weight: .bold, design: .serif)
                        .foregroundStyle(session.themeTextColor)
                    Text("Here's what your kitchen is telling us.")
                        .scaledFont(14)
                        .foregroundStyle(session.themeSecondaryText)
                }
                Spacer(minLength: 8)
            }
            servingPill
        }
        .padding(.horizontal, CookStyle.screenHPad).padding(.top, 4)
        .coachmarkAnchor("cook.header")
    }

    /// Compact "Cooking for N" control. Session-scoped: adjusting it never
    /// silently rewrites the saved household profile.
    private var servingPill: some View {
        HStack(spacing: 10) {
            Image(systemName: "person.2.fill")
                .scaledFont(11, weight: .semibold)
            Text("Cooking for \(cookSession.servings)")
                .scaledFont(13, weight: .semibold)
                .fixedSize(horizontal: false, vertical: true)
                .contentTransition(.numericText())
            HStack(spacing: 2) {
                stepButton("minus") { adjustServings(-1) }
                stepButton("plus") { adjustServings(+1) }
            }
        }
        .foregroundStyle(session.themeTextColor)
        .padding(.horizontal, 12).padding(.vertical, 7)
        .stockedGlassSurface(.control, cornerRadius: StockedRadius.md, interactive: false)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Servings for this cooking session")
    }

    private func stepButton(_ icon: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            HapticManager.select()
        } label: {
            Image(systemName: icon)
                .scaledFont(11, weight: .bold)
                .foregroundStyle(session.accentColor)
                .frame(minWidth: 44, minHeight: 44)
                .background(session.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: StockedRadius.sm))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(icon == "minus" ? "Decrease servings" : "Increase servings")
    }

    private func adjustServings(_ delta: Int) {
        motion.animate(.selection, intent: .spatial) {
            cookSession.setServings(cookSession.servings + delta)
        }
    }

    // MARK: Readiness dashboard (normal + almost-first)

    private enum DashboardLead { case ready, almost }

    private func readinessDashboard(lead: DashboardLead) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if lead == .almost {
                Text("You're close to dinner.")
                    .scaledFont(17, weight: .bold, design: .serif)
                    .foregroundStyle(session.themeTextColor)
            }
            VStack(alignment: .leading, spacing: 14) {
                Text("WHAT YOU CAN MAKE")
                    .scaledFont(11, weight: .bold)
                    .kerning(1.1)
                    .foregroundStyle(Color.stockedGoldDark)

                let metricsLayout = layoutMetrics.isAccessibilityText || layoutMetrics.prefersVerticalControls
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 16))
                    : AnyLayout(StockedEqualHeightRow(spacing: 16))
                metricsLayout {
                    if lead == .ready {
                        metricColumn(count: snapshot.metrics.readyNowTotal,
                                     title: "meals within reach",
                                     sub: snapshot.metrics.readyBreakdown,
                                     cta: "See meals",
                                     enabled: snapshot.metrics.readyNowTotal > 0) { contextDestination = .ready }
                        metricColumn(count: snapshot.metrics.almostReady,
                                     title: "closest matches",
                                     sub: snapshot.metrics.almostReady > 0 ? "Check what’s still needed" : "",
                                     cta: "See meals",
                                     enabled: snapshot.metrics.almostReady > 0) { contextDestination = .almost }
                    } else {
                        metricColumn(count: snapshot.metrics.almostReady,
                                     title: "closest matches",
                                     sub: "Check what’s still needed",
                                     cta: "See meals",
                                     enabled: true) { contextDestination = .almost }
                        metricColumn(count: snapshot.metrics.readyNowTotal,
                                     title: "meals within reach",
                                     sub: "",
                                     cta: "See meals",
                                     enabled: false) { }
                    }
                }

                if snapshot.needsReview.count > 0 {
                    Text("\(snapshot.needsReview.count) more possible with swaps to review")
                        .scaledFont(12)
                        .foregroundStyle(Color.appSecondary(true))
                }

                Text("Based on what's currently logged")
                    .scaledFont(11)
                    .foregroundStyle(Color.appSecondary(true))
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.stockedCharcoal)
            .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusLg))
        }
        .padding(.horizontal, CookStyle.screenHPad)
    }

    private func metricColumn(count: Int, title: String, sub: String, cta: String,
                              enabled: Bool, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("\(count)")
                .scaledFont(34, weight: .bold, design: .serif)
                .foregroundStyle(enabled ? Color.stockedGoldDark : Color.appSecondary(true))
                .contentTransition(.numericText())
            Text(title)
                .scaledFont(12.5, weight: .semibold)
                .foregroundStyle(Color.stockedWhite)
                .fixedSize(horizontal: false, vertical: true)
            if !sub.isEmpty {
                Text(sub)
                    .scaledFont(11)
                    .foregroundStyle(Color.stockedGoldDark)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if enabled {
                Button(action: action) {
                    Text(cta)
                        .scaledFont(12, weight: .semibold)
                        .foregroundStyle(Color.stockedCharcoal)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 14).padding(.vertical, 6)
                        .frame(minHeight: 44)
                        .background(Color.stockedWhite.opacity(0.9))
                        .clipShape(Capsule())
                }
                .buttonStyle(.plain)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("\(title): \(count). \(sub)")
    }

    // MARK: Adaptive alternate states

    private var emptyInventoryState: some View {
        VStack(spacing: 14) {
            Text("🧺").scaledFont(52)
            Text("Your kitchen is waiting to be stocked.")
                .scaledFont(19, weight: .bold, design: .serif)
                .foregroundStyle(session.themeTextColor)
                .multilineTextAlignment(.center)
            Text("Add items to get personalized meal ideas based on what you actually have.")
                .scaledFont(13.5)
                .foregroundStyle(session.themeSecondaryText)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 24)
            VStack(spacing: 8) {
                primaryStateButton("Add Items") { quickMenu.onAddItems() }
                secondaryStateButton("Scan Receipt") { quickMenu.onScanReceipt() }
                secondaryStateButton("Browse Recipes") {
                    NotificationCenter.default.post(name: .stockedSwitchTab, object: StockedTab.recipes)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .padding(.horizontal, CookStyle.screenHPad)
    }

    private var substitutionsToReviewState: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("A few swaps to check")
                .scaledFont(19, weight: .bold, design: .serif)
                .foregroundStyle(session.themeTextColor)
            Text("These recipes need a substitution confirmed before they’re ready.")
                .scaledFont(13.5)
                .foregroundStyle(session.themeSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
            primaryStateButton("Review Substitutions") { contextDestination = .ready }
        }
        .padding(.horizontal, CookStyle.screenHPad)
    }

    private var buildTowardState: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Let's build toward dinner.")
                    .scaledFont(19, weight: .bold, design: .serif)
                    .foregroundStyle(session.themeTextColor)
                Text("Your closest matches need a few more ingredients, but you still have options.")
                    .scaledFont(13.5)
                    .foregroundStyle(session.themeSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            primaryStateButton("See Closest Matches") { contextDestination = .more }
            secondaryStateButton("Refresh Kitchen") { goRefresh = true }
        }
        .padding(.horizontal, CookStyle.screenHPad)
    }

    private var checkingKitchenState: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                ProgressView()
                Text("Checking your kitchen…")
                    .scaledFont(15, weight: .semibold, design: .serif)
                    .foregroundStyle(session.themeTextColor)
            }
            ForEach(0..<2, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(session.themeTextColor.opacity(0.06))
                    .frame(height: 86)
            }
        }
        .padding(.horizontal, CookStyle.screenHPad)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Checking your kitchen for recipes you can make")
        // Safety net: never spin forever if a classification pass was superseded, but do not
        // show "We couldn't find a match yet." while the first real pass is still running
        // (a large library takes longer than a few seconds on a cold launch).
        .task {
            for _ in 0..<20 {
                try? await Task.sleep(for: .seconds(1))
                if Task.isCancelled { return }
                if !isClassifying && catalogWarm { break }
            }
            hasComputed = true
            catalogWarm = true
        }
    }

    private var noMatchesState: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                Text("We couldn't find a match yet.")
                    .scaledFont(19, weight: .bold, design: .serif)
                    .foregroundStyle(session.themeTextColor)
                Text("Recommendations use your saved inventory. Add ingredients or browse recipes to get started.")
                    .scaledFont(13.5)
                    .foregroundStyle(session.themeSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            primaryStateButton("Add Items") { quickMenu.onAddItems() }
            secondaryStateButton("Refresh Kitchen") { goRefresh = true }
            secondaryStateButton("Browse Recipes") {
                NotificationCenter.default.post(name: .stockedSwitchTab, object: StockedTab.recipes)
            }
        }
        .padding(.horizontal, CookStyle.screenHPad)
    }

    private func primaryStateButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).fixedSize(horizontal: false, vertical: true)
        }
        .stockedPrimary(accent: session.themeButtonColor)
    }

    private func secondaryStateButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).fixedSize(horizontal: false, vertical: true)
        }
        .stockedSecondary(accent: session.themeTextColor)
    }

    // MARK: Ingredient chips

    /// Top in-stock ingredients — expiring soonest first so the most urgent items
    /// lead. Labeled honestly: this is a real ranking (expiry), so "top" applies.
    private var chipItems: [LocalInventoryItem] {
        snapshotChipItems
    }
    @State private var snapshotChipItems: [LocalInventoryItem] = []

    private func recomputeChips() {
        let inStock = store.inventoryItems.filter { $0.effectiveLevel > 0 }
        let sorted = inStock.sorted {
            ($0.daysUntilExpiry ?? 999, $0.name) < ($1.daysUntilExpiry ?? 999, $1.name)
        }
        snapshotChipItems = Array(sorted.prefix(7))
    }

    private var ingredientChips: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Top ingredients you can use")
                .scaledFont(15, weight: .bold, design: .serif)
                .foregroundStyle(session.themeTextColor)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(chipItems) { item in
                        Button {
                            chipIngredient = item.name
                            goChip = true
                        } label: {
                            HStack(spacing: 6) {
                                Text(ImageFallbackService.emoji(for: item.name)).scaledFont(13)
                                Text(item.name.displayNormalized)
                                    .scaledFont(13, weight: .semibold)
                                    .fixedSize(horizontal: false, vertical: true)
                                if item.isExpiringSoon {
                                    Image(systemName: "clock.fill")
                                        .scaledFont(9)
                                        .foregroundStyle(session.accentColor)
                                }
                            }
                            .foregroundStyle(session.themeTextColor)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .frame(minHeight: 44)
                            .background(session.themeCardColor)
                            .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                        .a11yButton("Cook with \(item.name)")
                    }
                    if store.inventoryItems.filter({ $0.effectiveLevel > 0 }).count > chipItems.count {
                        Button { goBuildFood = true } label: {
                            Text("+ more")
                                .scaledFont(13, weight: .semibold)
                                .foregroundStyle(session.accentColor)
                                .padding(.horizontal, 12).padding(.vertical, 8)
                                .frame(minHeight: 44)
                                .background(session.accentColor.opacity(0.12))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .stockedScrollTargetLayout()
            }
            .stockedHorizontalSnap()
        }
        .padding(.horizontal, CookStyle.screenHPad)
        .task { recomputeChips() }
        .onChange(of: store.inventoryRevision) { _, _ in recomputeChips() }
    }

    // MARK: Refresh Kitchen card

    private var refreshKitchenCard: some View {
        Button { goRefresh = true } label: {
            HStack(spacing: 12) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .scaledFont(15, weight: .semibold)
                    .foregroundStyle(session.accentColor)
                    .padding(10).frame(minWidth: 38, minHeight: 38)
                    .background(session.accentColor.opacity(0.12), in: Circle())
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Refresh Kitchen")
                        .scaledFont(14.5, weight: .semibold)
                        .foregroundStyle(session.themeTextColor)
                    Text("Confirm a few items to improve tonight's matches.")
                        .scaledFont(12)
                        .foregroundStyle(session.themeSecondaryText)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .scaledFont(12, weight: .semibold)
                    .foregroundStyle(session.themeSecondaryText)
                    .accessibilityHidden(true)
            }
            .padding(14)
            .stockedPastelCard(radius: StockedUI.cornerRadiusLg, elevation: .surface)
        }
        .buttonStyle(StockedTactileButtonStyle())
        .padding(.horizontal, CookStyle.screenHPad)
        .a11yButton("Refresh Kitchen. Confirm a few items to improve tonight's matches.")
    }

    // MARK: Pathways

    private var pathwaySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("How do you want to cook?")
                .scaledFont(15, weight: .bold, design: .serif)
                .foregroundStyle(session.themeTextColor)
                .accessibilityAddTraits(.isHeader)
            if layoutMetrics.cookPathwayColumns > 1 {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 14, alignment: .top),
                                         count: layoutMetrics.cookPathwayColumns), spacing: 14) {
                    pathwayChoices
                }
            } else {
                pathwayChoices
            }
        }
        .padding(.horizontal, CookStyle.screenHPad)
    }

    @ViewBuilder private var pathwayChoices: some View {
        pathwayRow(asset: "cook_photo_ingredient", title: "Start With Something",
                   subtitle: "Pick an ingredient for a snack, side, or full meal.") { goStartWith = true }
        pathwayRow(asset: "cook_photo_expiring", title: "Expiring Soon",
                   subtitle: "Cook around what needs to go first.") { contextDestination = .expiry }
        pathwayRow(asset: "cook_photo_mood", title: "Match My Mood",
                   subtitle: "Find recipes that fit how you feel.") { goMood = true }
        pathwayRow(asset: "cook_photo_surprise", title: "Surprise Me",
                   subtitle: "Get a recipe pick from Stocked.") { rollSurprise() }
        pathwayRow(asset: "cook_photo_leftovers", title: "Leftovers",
                   subtitle: "Start with what's already cooked.") { goLeftovers = true }
    }

    /// Secondary workspace entry points — browse makeable, use-it-up, finish & serve.
    private var workspaceHubSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            // "Makeable Now", "Use Something Up" and "Build Around Food" duplicated the ready
            // list above, Expiring Soon and Start With Something; one route per job.
            Text("Cooked ahead?")
                .scaledFont(15, weight: .bold, design: .serif)
                .foregroundStyle(session.themeTextColor)
            pathwayRow(asset: "cook_photo_finish", title: "Finish & Serve",
                       subtitle: "Reheat and finish anything you cooked ahead.") { goFinishServe = true }
        }
        .padding(.horizontal, CookStyle.screenHPad)
    }

    private func pathwayRow(asset: String, title: String, subtitle: String,
                            action: @escaping () -> Void) -> some View {
        CookPhotoButton(title: title, detail: subtitle, assetName: asset) {
            action()
            HapticManager.light()
        }
    }

    private func rollSurprise() {
        goSurpriseDetail = true   // Surprise converges on the shared Smart Recommendation
    }
}
