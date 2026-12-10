import XCTest
import SwiftUI
import UIKit
@testable import Stocked

/// Simulator screenshots of actual app views. The attachments are evidence for a
/// human layout review, not an automatic claim that every control is usable.
@MainActor
final class LayoutVisualAuditTests: XCTestCase {
    func testCaptureRecipeDetailForVisualReview() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Recipe detail screenshots run only in a disposable simulator.")
        #else
        let session = AppSession()
        guard session.accountType == .guest, session.appleUserID.isEmpty, session.householdCode.isEmpty else {
            throw XCTSkip("Use an unsigned-in simulator without a linked household.")
        }
        session.isDarkMode = false
        session.lightTheme = .pastel
        var detailFixture = UserRecipe(title: "Roasted Tomato and White Bean Stew")
        detailFixture.author = "Stocked Test Kitchen"
        detailFixture.servings = 4
        detailFixture.ingredients = [
            .init(name: "Cannellini beans", amount: "2 cups"),
            .init(name: "Cherry tomatoes", amount: "1 cup"),
            .init(name: "Olive oil", amount: "1 tbsp")
        ]
        detailFixture.instructions = ["Roast the tomatoes until blistered.", "Stir in beans and simmer."]
        detailFixture.imageData = UIGraphicsImageRenderer(size: CGSize(width: 800, height: 480)).jpegData(withCompressionQuality: 0.8) { context in
            UIColor(red: 0.27, green: 0.17, blue: 0.13, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 800, height: 480))
            UIColor(red: 0.78, green: 0.35, blue: 0.20, alpha: 1).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 150, y: 50, width: 500, height: 380))
        }

        for (label, typeSize) in [("standard", DynamicTypeSize.large), ("accessibility3", .accessibility3)] {
            try await capture("recipe-detail-\(label)", session: session, typeSize: typeSize,
                              selectedTab: .recipes, scroll: true, requireRenderedBody: true,
                              view: AnyView(NavigationStack { UserRecipeDetailView(recipe: detailFixture) }))
        }
        #endif
    }

    /// Redesign review: one native detail for every origin (manual, AI, imported, shared catalogue).
    func testCaptureRecipeOriginsForRedesignReview() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Recipe detail screenshots run only in a disposable simulator.")
        #else
        let session = AppSession()
        guard session.accountType == .guest, session.appleUserID.isEmpty, session.householdCode.isEmpty else {
            throw XCTSkip("Use an unsigned-in simulator without a linked household.")
        }
        session.isDarkMode = true
        let photo = UIGraphicsImageRenderer(size: CGSize(width: 900, height: 600)).jpegData(withCompressionQuality: 0.8) { context in
            UIColor(red: 0.85, green: 0.62, blue: 0.38, alpha: 1).setFill()
            context.fill(CGRect(x: 0, y: 0, width: 900, height: 600))
            UIColor(red: 0.95, green: 0.42, blue: 0.30, alpha: 1).setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 180, y: 90, width: 540, height: 400))
        }
        func fixture(_ title: String, source: String, prep: String, cook: String) -> UserRecipe {
            var r = UserRecipe(title: title)
            r.sourceName = source
            r.servings = 4
            r.prepTime = prep
            r.cookTime = cook
            r.cuisine = "American"
            r.imageData = photo
            r.ingredients = [.init(name: "lobster meat, cooked", amount: "1 lb"), .init(name: "mayonnaise", amount: "1/4 cup"),
                             .init(name: "split-top rolls", amount: "4"), .init(name: "butter, melted", amount: "2 tbsp")]
            r.instructions = ["Toss the lobster with mayonnaise and lemon.", "Toast the buttered rolls until golden.", "Fill the rolls and serve."]
            return r
        }
        var linked = fixture("Lobster Rolls", source: "Food Network", prep: "15 min", cook: "5 min")
        linked.sourceURL = "https://www.foodnetwork.com/recipes/fixture-lobster-rolls"
        linked.imageAttribution = "Food Network"
        var stew = fixture("Grandma's Stew", source: "", prep: "", cook: "")
        stew.ingredients = [.init(name: "beef chuck, cubed", amount: "2 lb"), .init(name: "carrots, sliced", amount: "3"),
                            .init(name: "beef stock", amount: "4 cups"), .init(name: "potatoes, diced", amount: "2")]
        stew.instructions = ["Brown the beef in batches.", "Add the vegetables and stock.", "Simmer until tender."]
        let origins: [(String, UserRecipe)] = [
            ("shared-catalogue", linked),
            ("ai-created", fixture("Fried Chicken", source: "Created with AI", prep: "", cook: "30 minutes")),
            ("imported", fixture("Weeknight Tacos", source: "Imported recipe", prep: "10 min", cook: "20 min")),
            ("manual", stew),
        ]
        for (label, recipe) in origins {
            for scrolled in [false, true] {
                try await capture("redesign-\(label)-\(scrolled ? "scrolled" : "overview")", session: session,
                                  typeSize: .large, selectedTab: .recipes, scroll: scrolled, requireRenderedBody: true,
                                  view: AnyView(NavigationStack { UserRecipeDetailView(recipe: recipe) }))
            }
            for section in [RecipeEditorialSection.directions, .moreInfo] {
                try await capture("redesign-\(label)-\(section == .directions ? "directions" : "moreinfo")", session: session,
                                  typeSize: .large, selectedTab: .recipes, scroll: true, scrollFraction: 0.85, requireRenderedBody: true,
                                  view: AnyView(NavigationStack { UserRecipeDetailView(recipe: recipe, initialSection: section) }))
            }
        }
        #endif
    }

    func testCapturePagesAndSheetsForVisualReview() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Visual audit fixtures run only in a disposable simulator.")
        #else
        let session = AppSession()
        guard session.accountType == .guest, session.appleUserID.isEmpty,
              session.householdCode.isEmpty else {
            throw XCTSkip("Use an unsigned-in simulator without a linked household.")
        }
        let store = session.guestStore
        let hydrationDeadline = Date().addingTimeInterval(10)
        while !store.hasCompletedInitialHydration && Date() < hydrationDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(store.hasCompletedInitialHydration, "Fixture setup requires completed local hydration")
        guard store.hasCompletedInitialHydration else { return }
        let previousInventory = store.inventoryItems
        let previousAppearance = session.isDarkMode
        let previousLightTheme = session.lightTheme
        let previousRemoteFlag = store.isApplyingHouseholdRemote
        let previousAppTextSize = UserDefaults.standard.object(forKey: "stocked.appTextSize")
        let previousCoachmarks = Dictionary(uniqueKeysWithValues: CoachmarkPage.allCases.compactMap { page in
            UserDefaults.standard.object(forKey: page.seenKey).map { (page.seenKey, $0) }
        })
        defer {
            store.isApplyingHouseholdRemote = true
            store.inventoryItems = previousInventory
            store.flushPendingSaves()
            store.isApplyingHouseholdRemote = previousRemoteFlag
            session.isDarkMode = previousAppearance
            session.lightTheme = previousLightTheme
            if let previousAppTextSize {
                UserDefaults.standard.set(previousAppTextSize, forKey: "stocked.appTextSize")
            } else {
                UserDefaults.standard.removeObject(forKey: "stocked.appTextSize")
            }
            for page in CoachmarkPage.allCases {
                if let previous = previousCoachmarks[page.seenKey] {
                    UserDefaults.standard.set(previous, forKey: page.seenKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: page.seenKey)
                }
            }
        }
        UserDefaults.standard.set(AppTextSize.standard.rawValue, forKey: "stocked.appTextSize")
        // Screenshots must show the actual interface rather than first-visit tour overlays.
        for page in CoachmarkPage.allCases { CoachmarkStore.markSeen(page) }
        store.isApplyingHouseholdRemote = true
        store.inventoryItems = inventoryFixture
        store.isApplyingHouseholdRemote = previousRemoteFlag
        session.isDarkMode = false
        session.lightTheme = .pastel
        // Finder can use its existing local corpus. Do not start a full catalogue
        // download merely to take a layout screenshot in the simulator.
        HarvestRecipeSync.shared.stopCatalogueRefresh()

        for (label, typeSize) in [("standard", DynamicTypeSize.large), ("accessibility3", .accessibility3)] {
            let finder = RecipeFinderSession()
            let cooking = CookNowSession(householdSize: 2)
            try await capture("pastel-home-\(label)", session: session, typeSize: typeSize,
                              selectedTab: .home, view: AnyView(NavigationStack { HomeView() }))
            try await capture("pastel-inventory-\(label)", session: session, typeSize: typeSize,
                              selectedTab: .inventory, view: AnyView(NavigationStack { InventoryHubView() }))
            try await capture("pastel-recipes-\(label)", session: session, typeSize: typeSize,
                              selectedTab: .recipes, view: AnyView(NavigationStack { RecipeVaultView(finder: finder) }))
            try await capture("pastel-grocery-\(label)", session: session, typeSize: typeSize,
                              selectedTab: .grocery, view: AnyView(NavigationStack { GroceryListView() }))
            try await capture("start-with-something-\(label)", session: session, typeSize: typeSize,
                              selectedTab: .cook, scroll: true,
                              view: AnyView(NavigationStack { StartWithSomethingView().environment(cooking) }))
            try await capture("cook-hub-\(label)", session: session, typeSize: typeSize,
                              selectedTab: .cook, scroll: true, view: AnyView(NavigationStack { CookHubView() }))
            try await capture("expiry-\(label)", session: session, typeSize: typeSize,
                              selectedTab: .cook, scroll: true,
                              view: AnyView(NavigationStack {
                                  FoodsSubOptionView(category: "Expiring Soon", icon: "calendar", servings: 2)
                              }))
            try await capture("expiry-card-and-empty-\(label)", session: session, typeSize: typeSize,
                              view: AnyView(VStack(spacing: 16) {
                                  StockedPhotoCard(title: "Flexible Meals", detail: "Bowls, pastas, skillets, and stir-fries.",
                                                   assetName: "cook_photo_finish", prominent: true)
                                  CookEmptyState(icon: "checkmark.seal", title: "Nothing Expiring Soon",
                                                 message: "There’s nothing to use first this week.")
                                  Spacer(minLength: 0)
                              }.padding(20).stockedPresentationSurface()))
            try await capture("finder-quiz-\(label)", session: session, typeSize: typeSize,
                              selectedTab: .recipes, scroll: true,
                              view: AnyView(NavigationStack { RecipeFinderView(model: finder) }))
            finder.cancel()
            try await capture("cooking-methods-\(label)", session: session, typeSize: typeSize,
                              selectedTab: .cook, scroll: true,
                              view: AnyView(NavigationStack { CookingMethodComparisonView().environment(cooking) }))
            try await capture("add-item-sheet-\(label)", session: session, typeSize: typeSize,
                              view: AnyView(AddItemSheet().stockedPresentationSurface()))
            try await capture("edit-item-sheet-\(label)", session: session, typeSize: typeSize,
                              scroll: true, view: AnyView(EditItemSheet(item: inventoryFixture[2]).stockedPresentationSurface()))
            try await capture("edit-profile-sheet-\(label)", session: session, typeSize: typeSize,
                              scroll: true, view: AnyView(EditProfileView().stockedPresentationSurface()))
            try await capture("dietary-profile-sheet-\(label)", session: session, typeSize: typeSize,
                              scroll: true, view: AnyView(NavigationStack { DietaryProfileView() }.stockedPresentationSurface()))
            try await capture("kitchen-transfer-\(label)", session: session, typeSize: typeSize,
                              scroll: true, view: AnyView(NavigationStack { KitchenTransferView() }))
            try await capture("import-kitchen-sheet-\(label)", session: session, typeSize: typeSize,
                              view: AnyView(ImportModeSheet(onImportFile: {}, onMergeFile: {},
                                                           onICloud: {}, onMergeICloud: {}).stockedPresentationSurface()))
            try await capture("deduct-ingredients-sheet-\(label)", session: session, typeSize: typeSize,
                              view: AnyView(CookingFlashcardView.IngredientDeductSheet(
                                ingredients: inventoryFixture.prefix(5).map(\.name),
                                onConfirmWeighted: { _, _ in true }, onSkip: {}).stockedPresentationSurface()))
            try await capture("toolbox-\(label)", session: session, typeSize: typeSize,
                              scroll: true, view: AnyView(NavigationStack { KitchenToolboxView() }))
            try await capture("settings-\(label)", session: session, typeSize: typeSize,
                              scroll: true, view: AnyView(NavigationStack { SettingsPageView() }))
            try await capture("statistics-\(label)", session: session, typeSize: typeSize,
                              view: AnyView(NavigationStack { StatsView() }))
            try await capture("fullscreen-long-step-\(label)", session: session, typeSize: typeSize,
                              view: AnyView(FullScreenCookView(
                                recipeTitle: "Roasted chicken with lemon, fresh herbs and garden vegetables",
                                steps: [String(repeating: "Stir the vegetables gently, then spread them in an even layer so that every piece has room to roast. ", count: 8)],
                                currentCard: .constant(0), completedSteps: .constant([]), onFinish: {})))
        }
        for (theme, label) in [(StockedLightTheme.tan, "tan"), (.pastel, "pastel")] {
            session.lightTheme = theme
            for dark in [false, true] where dark || theme == .tan {
                session.isDarkMode = dark
                let tone = "\(label)-\(dark ? "dark" : "light")"
                try await capture("home-\(tone)", session: session, typeSize: .large,
                                  selectedTab: .home, scroll: true,
                                  view: AnyView(NavigationStack { HomeView() }))
                try await capture("expiry-\(tone)", session: session, typeSize: .large,
                                  selectedTab: .cook, scroll: true,
                                  view: AnyView(NavigationStack {
                                      FoodsSubOptionView(category: "Expiring Soon", icon: "calendar", servings: 2)
                                  }))
            }
        }
        session.isDarkMode = true
        try await capture("start-with-something-dark", session: session, typeSize: .large,
                          selectedTab: .cook, scroll: true,
                          view: AnyView(NavigationStack { StartWithSomethingView() }))
        #endif
    }

    /// Settings visual coverage uses the same adaptive content as the compact sheet.
    /// This does not replace interaction testing of presentation and nested sheets.
    func testCaptureSettingsAtStandardAndLargestAccessibilitySize() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Use a disposable simulator.")
        #else
        let session = AppSession()
        guard session.accountType == .guest, session.appleUserID.isEmpty,
              session.householdCode.isEmpty else {
            throw XCTSkip("Use an unsigned-in simulator without a linked household.")
        }
        let oldDark = session.isDarkMode
        let oldTheme = session.lightTheme
        defer {
            session.isDarkMode = oldDark
            session.lightTheme = oldTheme
        }
        for (name, dark, size) in [
            ("stocked-settings-light-standard", false, DynamicTypeSize.large),
            ("stocked-settings-light-ax5", false, .accessibility5),
            ("stocked-settings-dark-standard", true, .large),
            ("stocked-settings-dark-ax5", true, .accessibility5)
        ] {
            session.isDarkMode = dark
            try await capture(name, session: session, typeSize: size, scroll: true,
                              requireRenderedBody: true,
                              view: AnyView(NavigationStack { SettingsPageView() }))
        }
        #endif
    }

    private var presentedThemeMatrix: [(name: String, light: StockedLightTheme,
                                        dark: Bool, size: DynamicTypeSize)] {
        let palettes: [(String, StockedLightTheme, Bool)] = [
            ("pastel", .pastel, false), ("tan", .tan, false), ("dark", .tan, true)
        ]
        return palettes.flatMap { name, light, dark in
            [(name, light, dark, .large), (name + "-ax5", light, dark, .accessibility5)]
        }
    }

    // The offline runner tests a wide proposed viewport, not device rotation.
    // Keep the real orientation acceptance gate separate from this rendering check.
    func testWideIPadViewportHomeAndSettingsAtStandardAndLargestText() async throws {
        #if targetEnvironment(simulator)
        guard StockedOfflineFixtureMode.enabled, UIDevice.current.userInterfaceIdiom == .pad else {
            throw XCTSkip("Use the offline iPad simulator fixture.")
        }
        let session = AppSession()
        guard session.accountType == .guest, session.appleUserID.isEmpty, session.householdCode.isEmpty else {
            throw XCTSkip("Use a signed-out simulator without a linked household.")
        }
        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }.first(where: { $0.activationState == .foregroundActive }))
        let previousLight = session.lightTheme
        let previousDark = session.isDarkMode
        let defaults = UserDefaults.standard
        let previousAppText = defaults.object(forKey: StockedType.appTextSizePreferenceKey)
        let previousHint = defaults.object(forKey: CoachmarkPage.home.seenKey)
        defer {
            session.lightTheme = previousLight
            session.isDarkMode = previousDark
            defaults.set(previousAppText, forKey: StockedType.appTextSizePreferenceKey)
            defaults.set(previousHint, forKey: CoachmarkPage.home.seenKey)
        }
        defaults.set(AppTextSize.standard.rawValue, forKey: StockedType.appTextSizePreferenceKey)
        CoachmarkStore.markSeen(.home)
        let size = CGSize(width: 1_024, height: 744)
        for (label, typeSize, dark) in [("standard", DynamicTypeSize.large, false), ("ax5", .accessibility5, true)] {
            session.lightTheme = .pastel
            session.isDarkMode = dark
            try await capture("ipad-wide-viewport-home-\(label)", session: session, typeSize: typeSize,
                              selectedTab: .home, scroll: true, requireRenderedBody: true,
                              sceneOverride: scene, viewport: size, view: AnyView(NavigationStack { HomeView() }))
            try await capture("ipad-wide-viewport-settings-\(label)", session: session, typeSize: typeSize,
                              scroll: true, requireRenderedBody: true,
                              sceneOverride: scene, viewport: size,
                              view: AnyView(NavigationStack { SettingsPageView() }))
        }
        #else
        throw XCTSkip("Use the offline iPad simulator fixture.")
        #endif
    }

    func testSettingsPresentsWithoutCoveringTheSourceScreen() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Use a disposable simulator.")
        #else
        let session = AppSession()
        guard session.accountType == .guest, session.appleUserID.isEmpty,
              session.householdCode.isEmpty else {
            throw XCTSkip("Use an unsigned-in simulator without a linked household.")
        }
        let previousLight = session.lightTheme
        let previousDark = session.isDarkMode
        defer { session.lightTheme = previousLight; session.isDarkMode = previousDark }
        for (name, light, dark, size) in presentedThemeMatrix {
            session.lightTheme = light
            session.isDarkMode = dark
            let source = NavigationStack { HomeView() }
                .sheet(isPresented: .constant(true)) { StockedSettingsSheet() }
            try await capture("settings-over-home-\(name)", session: session, typeSize: size,
                              requireRenderedBody: true, expectPartialSheet: !size.isAccessibilitySize,
                              waitForSheet: true, view: AnyView(source))
        }
        #endif
    }

    func testAddWidgetsGalleryUsesTheActualHomePresentation() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Use a disposable simulator.")
        #else
        let session = AppSession()
        guard session.accountType == .guest, session.appleUserID.isEmpty,
              session.householdCode.isEmpty else {
            throw XCTSkip("Use an unsigned-in simulator without a linked household.")
        }
        let previous = session.isDarkMode
        let previousLight = session.lightTheme
        defer { session.isDarkMode = previous; session.lightTheme = previousLight }
        for (name, light, dark, size) in presentedThemeMatrix {
            session.lightTheme = light
            session.isDarkMode = dark
            try await capture("photo-add-widgets-\(name)", session: session, typeSize: size,
                              requireRenderedBody: true, waitForSheet: true, afterMount: {
                NotificationCenter.default.post(name: .stockedOpenHomeWidgets, object: nil)
            }, view: AnyView(NavigationStack { HomeView() }))
        }
        #endif
    }

    func testPhotographedStockedFormsRenderOnCompactAndLargeType() async throws {
        #if !targetEnvironment(simulator)
        throw XCTSkip("Use a disposable simulator.")
        #else
        let session = AppSession()
        guard session.accountType == .guest, session.appleUserID.isEmpty,
              session.householdCode.isEmpty else {
            throw XCTSkip("Use an unsigned-in simulator without a linked household.")
        }
        let previous = session.isDarkMode
        let previousLight = session.lightTheme
        defer { session.isDarkMode = previous; session.lightTheme = previousLight }
        for (name, light, dark, size) in presentedThemeMatrix {
            session.lightTheme = light
            session.isDarkMode = dark
            try await capture("photo-add-item-\(name)", session: session, typeSize: size,
                              requireRenderedBody: true, view: AnyView(AddItemSheet(defaultZone: "Pantry")))
            try await capture("photo-quick-update-\(name)", session: session, typeSize: size,
                              requireRenderedBody: true, view: AnyView(QuickUpdateSheet()))
            try await capture("photo-import-url-\(name)", session: session, typeSize: size,
                              requireRenderedBody: true, view: AnyView(RecipeURLImportSheet { _, _ in }))
            try await capture("photo-toolbox-\(name)", session: session, typeSize: size,
                              requireRenderedBody: true, view: AnyView(NavigationStack { KitchenToolboxView() }))
        }
        #endif
    }

    func testFirstRunScreensAndUndoToast() async throws {
        #if targetEnvironment(simulator)
        let session = AppSession()
        guard session.accountType == .guest, session.appleUserID.isEmpty,
              session.householdCode.isEmpty else {
            throw XCTSkip("Use an unsigned-in simulator without a linked household.")
        }
        let store = session.guestStore
        let deadline = Date().addingTimeInterval(10)
        while !store.hasCompletedInitialHydration && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(store.hasCompletedInitialHydration)
        guard store.hasCompletedInitialHydration else { return }

        let inventory = store.inventoryItems
        let remote = store.isApplyingHouseholdRemote
        let homeTips = UserDefaults.standard.object(forKey: CoachmarkPage.home.seenKey)
        let dark = session.isDarkMode
        let light = session.lightTheme
        let center = ToastCenter.shared
        defer {
            store.isApplyingHouseholdRemote = true
            store.inventoryItems = inventory
            store.flushPendingSaves()
            store.isApplyingHouseholdRemote = remote
            session.isDarkMode = dark
            session.lightTheme = light
            if let homeTips {
                UserDefaults.standard.set(homeTips, forKey: CoachmarkPage.home.seenKey)
            } else {
                UserDefaults.standard.removeObject(forKey: CoachmarkPage.home.seenKey)
            }
            center.dismiss()
        }
        store.isApplyingHouseholdRemote = true
        store.inventoryItems = []
        UserDefaults.standard.removeObject(forKey: CoachmarkPage.home.seenKey)
        session.isDarkMode = false
        session.lightTheme = .pastel
        try await capture("first-run-login", session: session, typeSize: .large,
                          view: AnyView(LoginView()))
        try await capture("first-run-welcome", session: session, typeSize: .large,
                          view: AnyView(OnboardingQuiz()))
        try await capture("first-run-empty-kitchen", session: session, typeSize: .large,
                          selectedTab: .home, view: AnyView(NavigationStack { HomeView() }))

        session.isDarkMode = true
        try await capture("first-run-login-dark-large-text", session: session,
                          typeSize: .accessibility3, view: AnyView(LoginView()))
        try await capture("first-run-welcome-dark-large-text", session: session,
                          typeSize: .accessibility3, view: AnyView(OnboardingQuiz()))
        var undoRan = false
        center.undo("Removed 1 ingredient") { undoRan = true }
        XCTAssertEqual(center.current?.message, "Removed 1 ingredient")
        XCTAssertEqual(center.current?.undoTitle, "Undo")
        try await capture("first-run-undo-dark-large-text", session: session,
                          typeSize: .accessibility3,
                          view: AnyView(Color.clear.stockedToasts(bottomInset: 25)))
        XCTAssertFalse(undoRan, "Rendering a toast must never perform Undo")
        center.dismiss()
        XCTAssertNil(center.current)

        // The live "Use one" action must leave enough time to restore the real quantity.
        let pantryItem = LocalInventoryItem(name: "Test canned tomatoes", zone: "Pantry", quantity: 3)
        store.inventoryItems = [pantryItem]
        performInventoryConsumption(store: store, id: pantryItem.id, finishAll: false)
        XCTAssertEqual(store.inventoryItems.first(where: { $0.id == pantryItem.id })?.quantity, 2)
        let undoToastID = try XCTUnwrap(center.current?.id)
        try await Task.sleep(for: .milliseconds(5800))
        XCTAssertEqual(center.current?.id, undoToastID, "Pantry Undo must last beyond the old four-second timeout")
        center.performUndo()
        XCTAssertEqual(store.inventoryItems.first(where: { $0.id == pantryItem.id })?.quantity, 3)
        XCTAssertNil(center.current)
        #else
        throw XCTSkip("Visual audit fixtures run only in a disposable simulator.")
        #endif
    }

    func testShortcutBoardAndPresentedSheetPalettes() async throws {
        #if targetEnvironment(simulator)
        let session = AppSession()
        guard session.accountType == .guest, session.appleUserID.isEmpty,
              session.householdCode.isEmpty else {
            throw XCTSkip("Use an unsigned-in simulator without a linked household.")
        }
        let originalTheme = session.lightTheme
        let originalDark = session.isDarkMode
        let previousCoachmarks = Dictionary(uniqueKeysWithValues: CoachmarkPage.allCases.compactMap { page in
            UserDefaults.standard.object(forKey: page.seenKey).map { (page.seenKey, $0) }
        })
        let store = session.guestStore
        let hydrationDeadline = Date().addingTimeInterval(10)
        while !store.hasCompletedInitialHydration && Date() < hydrationDeadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertTrue(store.hasCompletedInitialHydration)
        guard store.hasCompletedInitialHydration else { return }
        let savedItems = store.inventoryItems
        let originalRemoteFlag = store.isApplyingHouseholdRemote
        defer {
            session.lightTheme = originalTheme
            session.isDarkMode = originalDark
            store.isApplyingHouseholdRemote = true
            store.inventoryItems = savedItems
            store.flushPendingSaves()
            store.isApplyingHouseholdRemote = originalRemoteFlag
            for page in CoachmarkPage.allCases {
                if let value = previousCoachmarks[page.seenKey] {
                    UserDefaults.standard.set(value, forKey: page.seenKey)
                } else {
                    UserDefaults.standard.removeObject(forKey: page.seenKey)
                }
            }
        }
        for page in CoachmarkPage.allCases { CoachmarkStore.markSeen(page) }
        store.isApplyingHouseholdRemote = true
        store.inventoryItems = inventoryFixture
        store.isApplyingHouseholdRemote = originalRemoteFlag
        for (light, dark, name) in [(StockedLightTheme.pastel, false, "pastel"), (.tan, false, "tan"), (.tan, true, "dark")] {
            session.lightTheme = light
            session.isDarkMode = dark
            try await capture("shortcuts-\(name)", session: session, typeSize: .large,
                              selectedTab: .home, scroll: true,
                              view: AnyView(NavigationStack { HomeView() }))
            let themedSheets = AnyView(Color.clear
                .stockedSheet(isPresented: .constant(true)) {
                    NavigationStack {
                        Form {
                            Section("Title and controls") {
                                Label("Selected palette", systemImage: "paintpalette")
                            }
                        }
                        .stockedInlineTitle("Palette check")
                    }
                    .presentationDetents([.medium])
                    .presentationDragIndicator(.visible)
                })
            let expected: [UInt8] = dark ? [22, 20, 16] : (light == .tan ? [240, 228, 211] : [253, 247, 239])
            try await capture("actual-sheet-\(name)", session: session, typeSize: .large,
                              expectedSheetRGB: expected, requireRenderedBody: true,
                              waitForSheet: true, view: themedSheets)
        }
        #else
        throw XCTSkip("Visual audit fixtures run only in a disposable simulator.")
        #endif
    }

    private var inventoryFixture: [LocalInventoryItem] {
        [
            LocalInventoryItem(name: "Chicken wings", zone: "Freezer"),
            LocalInventoryItem(name: "HEB Hot & Spicy Premium Sausage", zone: "Freezer"),
            LocalInventoryItem(name: "HEB Naturally Hickory and Mesquite smoke original thick cut bacon", zone: "Fridge"),
            LocalInventoryItem(name: "4th & Heart GHEE Clarified Butter Himalayan Pink Salt", zone: "Staples"),
            LocalInventoryItem(name: "Act Ii Xtreme Butter Popcorn", zone: "Pantry"),
            LocalInventoryItem(name: "Butter and garlic croutons", zone: "Fridge"),
            LocalInventoryItem(name: "Cafe Olé Texas Pecan", zone: "Pantry"),
            LocalInventoryItem(name: "Cayenne pepper", zone: "Staples"),
            LocalInventoryItem(name: "Cheez-it Original", zone: "Pantry"),
            LocalInventoryItem(name: "HEB Beef Broth", zone: "Fridge", quantity: 2),
            LocalInventoryItem(name: "McCormick Ground Black Pepper", zone: "Staples"),
            LocalInventoryItem(name: "Wyler's Instant chicken bouillon cubes", zone: "Staples")
        ]
    }

    private func capture(_ name: String, session: AppSession, typeSize: DynamicTypeSize,
                         selectedTab: StockedTab? = nil, scroll: Bool = false, scrollFraction: CGFloat = 0.65,
                         expectedSheetRGB: [UInt8]? = nil, requireRenderedBody: Bool = false,
                         expectPartialSheet: Bool = false, waitForSheet: Bool = false,
                         sceneOverride: UIWindowScene? = nil, viewport: CGSize? = nil,
                         afterMount: (() -> Void)? = nil, view: AnyView) async throws {
        guard let scene = sceneOverride ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first else {
            XCTFail("A simulator window scene is required for actual-width screenshots")
            return
        }
        let previousKeyWindow = scene.windows.first(where: \.isKeyWindow)
        let root = DeviceAdaptiveRoot {
            view.safeAreaInset(edge: .bottom, spacing: 0) {
                if let selectedTab { StockedTabBar(selected: .constant(selectedTab)) }
            }
        }
        .stockedThemeEnvironment()
        .environment(session)
        .environment(\.stockedLightTheme, session.lightTheme)
        .environment(\.dynamicTypeSize, typeSize)
        .preferredColorScheme(session.isDarkMode ? .dark : .light)
        let hosting = UIHostingController(rootView: root)
        hosting.traitOverrides.preferredContentSizeCategory =
            typeSize == .accessibility5 ? .accessibilityExtraExtraExtraLarge :
            (typeSize.isAccessibilitySize ? .accessibilityExtraLarge : .large)
        let window = UIWindow(windowScene: scene)
        window.frame = viewport.map { CGRect(origin: .zero, size: $0) } ?? scene.coordinateSpace.bounds
        window.rootViewController = hosting
        window.windowLevel = .normal + 1
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
            previousKeyWindow?.makeKey()
        }
        hosting.view.setNeedsLayout()
        hosting.view.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(650))
        hosting.view.layoutIfNeeded()
        if let viewport {
            XCTAssertEqual(hosting.view.bounds.width, viewport.width, accuracy: 1)
            XCTAssertEqual(hosting.view.bounds.height, viewport.height, accuracy: 1)
            XCTAssertEqual(window.bounds.width, viewport.width, accuracy: 1)
            XCTAssertEqual(window.bounds.height, viewport.height, accuracy: 1)
        }
        afterMount?()
        var sheetSamplePoint: CGPoint?
        if expectPartialSheet || waitForSheet || expectedSheetRGB != nil {
            let presentationDeadline = Date().addingTimeInterval(6)
            while hosting.presentedViewController?.presentationController == nil
                      && Date() < presentationDeadline {
                try await Task.sleep(for: .milliseconds(100))
            }
            let controller = try XCTUnwrap(hosting.presentedViewController?.presentationController)
            let frame = controller.frameOfPresentedViewInContainerView
            let container = try XCTUnwrap(controller.containerView)
            let presented = try XCTUnwrap(controller.presentedView)
            let bounds = container.bounds
            // The final detent can be configured before its slide-in finishes.
            // Wait for the visible sheet, not only for the destination geometry.
            let deadline = Date().addingTimeInterval(6)
            var visible = CGRect.null
            repeat {
                try await Task.sleep(for: .milliseconds(100))
                let sheetLayer = presented.layer.presentation() ?? presented.layer
                let containerLayer = container.layer.presentation() ?? container.layer
                visible = sheetLayer.convert(sheetLayer.bounds, to: containerLayer).intersection(bounds)
            } while (visible.isNull || visible.height < frame.height * 0.90
                        || visible.width < frame.width * 0.90) && Date() < deadline
            XCTAssertFalse(visible.isNull, "Sheet must be visible")
            XCTAssertGreaterThan(visible.width, 200, "Sheet must have rendered")
            XCTAssertGreaterThan(visible.height, 200, "Sheet must have rendered")
            XCTAssertGreaterThanOrEqual(visible.height, frame.height * 0.90,
                                        "Sheet must finish sliding into view")
            if expectPartialSheet {
                XCTAssertTrue(frame.height + 20 < bounds.height || frame.width + 20 < bounds.width,
                              "The Settings sheet must leave the source screen visible")
            }
            if expectedSheetRGB != nil {
                // The iPad sheet is centered; a fixed screen fraction can land on its dimming backdrop.
                sheetSamplePoint = container.convert(CGPoint(x: visible.midX,
                    y: visible.minY + visible.height * 0.82), to: window)
            }
        }
        try attach(name, window: window, expectedSheetRGB: expectedSheetRGB,
                   sheetSamplePoint: sheetSamplePoint, requireRenderedBody: requireRenderedBody)
        if scroll, let scroller = verticalScrollViews(in: hosting.view)
            .max(by: { $0.bounds.height < $1.bounds.height }) {
            let maximum = max(0, scroller.contentSize.height - scroller.bounds.height + scroller.adjustedContentInset.bottom)
            scroller.setContentOffset(CGPoint(x: scroller.contentOffset.x,
                y: min(maximum, scroller.contentOffset.y + scroller.bounds.height * scrollFraction)), animated: false)
            try await Task.sleep(for: .milliseconds(200))
            hosting.view.layoutIfNeeded()
            try attach(name + "-scrolled", window: window, requireRenderedBody: requireRenderedBody)
        }
    }

    private func verticalScrollViews(in view: UIView) -> [UIScrollView] {
        let current = (view as? UIScrollView).map { scroll in
            scroll.bounds.height > 100 && scroll.contentSize.height > scroll.bounds.height + 10
                && scroll.contentSize.width <= scroll.bounds.width + 2 ? [scroll] : []
        } ?? []
        return current + view.subviews.flatMap { verticalScrollViews(in: $0) }
    }

    private func attach(_ name: String, window: UIWindow, expectedSheetRGB: [UInt8]? = nil,
                        sheetSamplePoint: CGPoint? = nil, requireRenderedBody: Bool = false) throws {
        XCTAssertGreaterThan(window.bounds.width, 250)
        XCTAssertGreaterThan(window.bounds.height, 300)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(bounds: window.bounds, format: format)
        var didDraw = true
        let image = renderer.image { context in
            if requireRenderedBody {
                didDraw = window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
            } else {
                window.layer.render(in: context.cgContext)
            }
        }
        if requireRenderedBody {
            XCTAssertTrue(didDraw, "\(name) did not finish rendering the complete view")
            let rendered = try XCTUnwrap(image.cgImage)
            // Exclude the visible toolbar so a black or transparent Settings body
            // cannot pass simply because the title and Done were drawn.
            let body = CGRect(x: rendered.width / 16, y: rendered.height / 6,
                              width: rendered.width * 7 / 8, height: rendered.height * 3 / 4)
            let cropped = try XCTUnwrap(rendered.cropping(to: body))
            let width = 48
            let height = 64
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let nonblank = pixels.withUnsafeMutableBytes { bytes -> Bool in
                guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                    bitsPerComponent: 8, bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
                context.draw(cropped, in: CGRect(x: 0, y: 0, width: width, height: height))
                let raw = bytes.bindMemory(to: UInt8.self)
                var low = 255
                var high = 0
                var visible = 0
                for i in stride(from: 0, to: raw.count, by: 4) where raw[i + 3] >= 240 {
                    let lightness = (Int(raw[i]) + Int(raw[i + 1]) + Int(raw[i + 2])) / 3
                    low = min(low, lightness)
                    high = max(high, lightness)
                    visible += 1
                }
                return visible * 2 >= width * height && high - low >= 12
            }
            XCTAssertTrue(nonblank, "\(name) captured no visible page or sheet body")
        }
        if let expectedSheetRGB {
            let rendered = try XCTUnwrap(image.cgImage)
            let point = try XCTUnwrap(sheetSamplePoint, "Expected a sample inside the actual native sheet")
            XCTAssertTrue(window.bounds.contains(point))
            let pixel = try XCTUnwrap(rendered.cropping(to: CGRect(
                x: floor(point.x), y: floor(point.y), width: 1, height: 1)))
            var rgba = [UInt8](repeating: 0, count: 4)
            rgba.withUnsafeMutableBytes { bytes in
                guard let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                              bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return }
                context.draw(pixel, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            }
            for (actual, expected) in zip(rgba.prefix(3), expectedSheetRGB) {
                XCTAssertLessThanOrEqual(abs(Int(actual) - Int(expected)), 12,
                                         "\(name) rendered \(rgba), expected \(expectedSheetRGB)")
            }
        }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
        let family = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("StockedLayoutAudit/\(family)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try XCTUnwrap(image.pngData()).write(to: directory.appendingPathComponent(name + ".png"))
    }
}
