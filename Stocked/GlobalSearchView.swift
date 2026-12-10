// GlobalSearchView.swift — Unified search: inventory, recipes, grocery, food database, online
import SwiftUI

struct GlobalSearchView: View {
    @Environment(AppSession.self) var session
    @State private var query = ""
    /// Per-device recent searches (up to 8), separated by U+001F. A convenience only:
    /// never synced, never part of backups.
    @AppStorage("globalSearch.recent_v1") private var recentRaw = ""
    @State private var search = GlobalSearchController()
    @Environment(\.stockedLayout) private var layoutMetrics
    @FocusState private var focused: Bool
    @Environment(\.dismiss) var dismiss
    // This view is shown via overlaySheet, where the native dismiss is a no-op; overlaySheet
    // injects stockedDismiss instead. Prefer it, fall back to native dismiss for any sheet use.
    @Environment(\.stockedDismiss) var stockedDismiss
    private func close() { if let stockedDismiss { stockedDismiss() } else { dismiss() } }
    @State private var selectedOnline: OnlineRecipe?
    @State private var selectedUserRecipe: UserRecipe?
    @State private var selectedFood: IngredientEntry?
    @State private var selectedTool: ToolboxTool?
    @State private var selectedInventoryItem: LocalInventoryItem?
    @State private var showMissingInventoryItem = false

    // Drive search and its empty state from the same normalized text.
    private var effectiveQuery: String { GlobalSearchEngine.normalizedQuery(query) }
    private var isSearching: Bool { search.isSearchingLocal || search.isSearchingOnline }
    private var store: GuestDataStore { session.guestStore }
    private var localResults: [SearchResult] { search.localResults }
    private var onlineResults: [OnlineRecipe] { search.onlineResults }

    enum SearchResult: Identifiable {
        case inventoryItem(LocalInventoryItem)
        case groceryItem(LocalGroceryItem)
        case userRecipe(UserRecipe)
        case pastMeal(LocalPastMeal)
        case cachedRecipe(CachedRecipe)
        case foodItem(IngredientEntry)
        case onlineRecipe(OnlineRecipe)
        // Improvement #10 — the app grew four whole data domains that search couldn't see.
        case tool(ToolboxTool)
        case leftover(LeftoverEntry)
        case containerLabel(ContainerLabel)
        case plannedMeal(PlannedMeal)

        var id: String {
            switch self {
            case .inventoryItem(let i):  return "inv_\(i.id)"
            case .groceryItem(let i):    return "groc_\(i.id)"
            case .userRecipe(let r):     return "urec_\(r.id)"
            case .pastMeal(let m):       return "past_\(m.id)"
            case .cachedRecipe(let r):   return "cache_\(r.mealID)"
            case .foodItem(let f):       return "food_\(f.name.lowercased())"
            case .onlineRecipe(let r):   return "online_\(r.id)"
            case .tool(let t):           return "tool_\(t.rawValue)"
            case .leftover(let l):       return "left_\(l.id)"
            case .containerLabel(let c): return "label_\(c.id)"
            case .plannedMeal(let m):    return "meal_\(m.id)"
            }
        }
        var title: String {
            switch self {
            case .inventoryItem(let i):  return i.name
            case .groceryItem(let i):    return i.name
            case .userRecipe(let r):     return r.title
            case .pastMeal(let m):       return m.title
            case .cachedRecipe(let r):   return r.title
            case .foodItem(let f):       return f.name
            case .onlineRecipe(let r):   return r.title
            case .tool(let t):           return t.title
            case .leftover(let l):       return l.title
            case .containerLabel(let c): return c.contents
            case .plannedMeal(let m):    return m.title
            }
        }
        var displayTitle: String {
            switch self {
            case .userRecipe, .pastMeal, .cachedRecipe, .onlineRecipe, .plannedMeal:
                return title.recipeDisplayTitle
            default: return title
            }
        }
        var subtitle: String {
            switch self {
            case .inventoryItem(let i):  return "\(i.zone) · \(Int(i.effectiveLevel * 100))% stocked"
            case .groceryItem(let i):    return i.isChecked ? "Checked off" : "On your list"
            case .userRecipe(let r):     return r.description.isEmpty ? "My Recipe" : r.description
            case .pastMeal(let m):       return "Cooked \(m.date)"
            case .cachedRecipe(let r):   return "\(r.area) · \(r.source)"
            case .foodItem(let f):       return f.category
            case .onlineRecipe(let r):   return "\(r.area) · \(r.category)"
            case .tool(let t):           return t.subtitle
            case .leftover(let l):       return l.isExpired ? "Past date" : "\(l.portions) portion\(l.portions == 1 ? "" : "s") · \(l.daysLeft)d left"
            case .containerLabel(let c): return "\(c.storage) · labelled \(c.filledOn.formatted(date: .abbreviated, time: .omitted))"
            case .plannedMeal(let m):    return m.isCooked ? "Cooked" : "\(m.mealType) · day \(m.dayIndex)"
            }
        }
        var icon: String {
            switch self {
            case .inventoryItem:  return "refrigerator.fill"
            case .groceryItem:    return "cart.fill"
            case .userRecipe:     return "book.fill"
            case .pastMeal:       return "clock.arrow.circlepath"
            case .cachedRecipe:   return "globe"
            case .foodItem:       return "leaf.fill"
            case .onlineRecipe:   return "network"
            case .tool(let t):    return t.icon
            case .leftover:       return "takeoutbag.and.cup.and.straw"
            case .containerLabel: return "qrcode"
            case .plannedMeal:    return "calendar"
            }
        }
        var sourceLabel: String {
            switch self {
            case .inventoryItem:      return "Pantry"
            case .groceryItem:        return "Grocery"
            case .userRecipe:         return "My Recipes"
            case .pastMeal:           return "History"
            case .cachedRecipe(let r): return r.source
            case .foodItem:           return "Food DB"
            case .onlineRecipe:       return "Online"
            case .tool:               return "Toolbox"
            case .leftover:           return "Leftovers"
            case .containerLabel:     return "Labels"
            case .plannedMeal:        return "Meal Plan"
            }
        }
        var sourceTint: Color {
            switch self {
            case .inventoryItem:  return Color.stockedGreen
            case .groceryItem:    return Color.stockedInfo
            case .userRecipe:     return Color.stockedCharcoal
            case .pastMeal:       return Color.orange
            case .cachedRecipe:   return Color.stockedGold
            case .foodItem:       return Color.stockedSuccess
            case .onlineRecipe:   return Color.purple
            case .tool:           return Color.stockedGold
            case .leftover:       return Color.orange
            case .containerLabel: return Color.stockedInfo
            case .plannedMeal:    return Color.stockedGreen
            }
        }
    }

    private var didYouMean: String? {
        guard !search.isSearchingLocal, !search.isSearchingOnline,
              localResults.isEmpty, onlineResults.isEmpty else { return nil }
        return search.suggestion
    }

    // Grouped results by type (#19)
    private var groupedResults: [(String, [SearchResult])] {
        let all = allResults
        let pantry    = all.filter { if case .inventoryItem = $0 { return true }; return false }
        let grocery   = all.filter { if case .groceryItem   = $0 { return true }; return false }
        let recipes   = all.filter {
            if case .userRecipe   = $0 { return true }
            if case .pastMeal     = $0 { return true }
            if case .cachedRecipe = $0 { return true }
            return false
        }
        let online    = all.filter { if case .onlineRecipe = $0 { return true }; return false }
        let foods     = all.filter { if case .foodItem     = $0 { return true }; return false }
        // #10 — the four new domains.
        let leftovers = all.filter { if case .leftover      = $0 { return true }; return false }
        let meals     = all.filter { if case .plannedMeal   = $0 { return true }; return false }
        let tools     = all.filter { if case .tool          = $0 { return true }; return false }
        let labels    = all.filter { if case .containerLabel = $0 { return true }; return false }

        var groups: [(String, [SearchResult])] = []
        if !pantry.isEmpty { groups.append(("In Your Pantry", pantry)) }
        // Leftovers sit directly under the pantry: they're food you have, just in a different form.
        if !leftovers.isEmpty { groups.append(("Leftovers", leftovers)) }
        if !labels.isEmpty { groups.append(("Labelled Containers", labels)) }
        if !grocery.isEmpty { groups.append(("Grocery List", grocery)) }
        if !meals.isEmpty { groups.append(("Planned Meals", meals)) }
        if !recipes.isEmpty { groups.append(("Recipes", recipes)) }
        if !tools.isEmpty { groups.append(("Tools", tools)) }
        if !online.isEmpty { groups.append(("Online", online)) }
        if !foods.isEmpty { groups.append(("Ingredients", foods)) }
        return groups
    }

    private var allResults: [SearchResult] {
        var out = localResults
        out += onlineResults.prefix(6).map { .onlineRecipe($0) }
        return out
    }

    var body: some View {
        ZStack {
            session.themeBgColor.ignoresSafeArea()
            VStack(spacing: 0) {
                // Search bar
                HStack(spacing: 12) {
                    StockedSearchField(text: $query, prompt: "Search your kitchen…", focus: $focused)
                        .onSubmit { recordRecent(query) }
                    if isSearching {
                        ProgressView().tint(session.accentColor)
                            .accessibilityLabel("Searching")
                            .accessibilityHidden(allResults.isEmpty)
                    }
                    Button("Cancel") {
                        focused = false                       // dismiss the keyboard first
                        query = ""
                        search.stop()
                        close()
                    }
                        .font(.stockedBody).foregroundStyle(session.accentColor)
                        .frame(minWidth: 44, minHeight: layoutMetrics.minimumControlHeight)
                }.padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 14)
                    .padding(.top, StockedScreen.safeTopInset)

                if let notice = search.onlineNotice {
                    Text(notice)
                        .font(.stockedCaption)
                        .foregroundStyle(session.themeSecondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, layoutMetrics.horizontalPadding)
                        .padding(.bottom, 8)
                }

                // Section label
                if !effectiveQuery.isEmpty && (!isSearching || !allResults.isEmpty) {
                    HStack {
                        Text("\(allResults.count) shown\(search.hasStructuredQuery ? " · filtered" : "")")
                            .scaledFont(11, weight: .semibold)
                            .foregroundStyle(session.themeSecondaryText)
                        Spacer()
                    }.padding(.horizontal, 20).padding(.bottom, 4)
                }

                if effectiveQuery.isEmpty && !recentSearches.isEmpty {
                    recentSearchesSection
                }

                if allResults.isEmpty && !effectiveQuery.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "magnifyingglass").scaledFont(32)
                            .foregroundStyle(session.themeTextColor.opacity(0.2))
                        Text(emptyResultsTitle)
                            .scaledFont(15, weight: .semibold, design: .serif)
                            .foregroundStyle(session.themeTextColor)
                        if let suggestion = didYouMean {
                            Button { query = suggestion } label: {
                                HStack(spacing: 4) {
                                    Text("Did you mean").scaledFont(13)
                                        .foregroundStyle(session.themeSecondaryText)
                                    Text(suggestion).scaledFont(13, weight: .bold)
                                        .foregroundStyle(session.accentColor)
                                    Text("?").scaledFont(13)
                                        .foregroundStyle(session.themeSecondaryText)
                                }
                            }.buttonStyle(.plain)
                        } else if !isSearching {
                            Text("Try: \"quick chicken\", \"no dairy pasta\", \"Indian breakfast\"")
                                .scaledFont(13).foregroundStyle(session.themeSecondaryText)
                                .multilineTextAlignment(.center)
                        }
                    }.padding(.top, 48)
                } else {
                    ScrollView(showsIndicators: false) {
                        LazyVStack(alignment: .leading, spacing: 0) {
                            ForEach(groupedResults, id: \.0) { section, results in
                                Text(section)
                                    .scaledFont(10, weight: .bold)
                                    .foregroundStyle(session.accentColor)
                                    .padding(.horizontal, 20).padding(.top, 14).padding(.bottom, 4)
                                ForEach(results) { r in rowView(r) }
                            }
                            if search.hasMore {
                                Text("Showing the best matches in each category. Add more detail to narrow your search.")
                                    .font(.stockedCaption)
                                    .foregroundStyle(session.themeSecondaryText)
                                    .padding(.horizontal, layoutMetrics.horizontalPadding)
                                    .padding(.top, 12)
                            }
                            Color.clear.frame(height: 40)
                        }
                    }
                    .scrollDismissesKeyboard(.immediately)
                }
            }
        }
        .onAppear { search.activate(store: store, query: query) }
        .onDisappear { search.stop() }
        .onChange(of: effectiveQuery) { _, _ in search.updateQuery(query) }
        .onChange(of: NetworkMonitor.shared.isOnline) { _, _ in search.connectivityChanged() }
        .presentationDetents([.large])
        .stockedSheet(item: $selectedOnline) { recipe in
            StockedRecipeSheet(recipe: StockedRecipeDetail.recipe(from: recipe)).environment(session)
        }
        .stockedSheet(item: $selectedUserRecipe) { recipe in
            NavigationStack { UserRecipeDetailView(recipe: recipe).environment(session) }
        }
        .stockedSheet(item: $selectedFood) { food in
            IngredientInfoSheet(entry: food).environment(session)
        }
        .stockedSheet(item: $selectedInventoryItem) { item in
            NavigationStack { EditItemSheet(item: item).environment(session) }
                .stockedPresentationSurface()
        }
        .alert("Item No Longer Available", isPresented: $showMissingInventoryItem) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("This item was removed from your kitchen. Refresh your search to see the latest results.")
        }
        .stockedSheet(item: $selectedTool) { tool in
            NavigationStack {
                KitchenToolboxView().destination(for: tool)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Done") { selectedTool = nil }
                        }
                    }
            }.environment(session).stockedPresentationSurface()
        }
    }

    private var emptyResultsTitle: String {
        if search.isSearchingLocal { return "Searching your kitchen…" }
        if search.isSearchingOnline { return "Searching online recipes…" }
        return "No results for \"\(query.trimmingCharacters(in: .whitespacesAndNewlines))\""
    }

    /// Dismiss the search sheet and switch to the given tab (used when a tapped result lives
    /// in one of the main tabs, e.g. a pantry or grocery item).
    private func navigate(to tab: StockedTab) {
        focused = false
        NotificationCenter.default.post(name: .stockedSwitchTab, object: tab)
    }

    private var recentSearches: [String] {
        recentRaw.split(separator: "\u{1F}").map(String.init).filter { !$0.isEmpty }
    }

    private func recordRecent(_ raw: String) {
        let term = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard term.count >= 2 else { return }
        var list = recentSearches.filter { $0.caseInsensitiveCompare(term) != .orderedSame }
        list.insert(String(term.prefix(60)), at: 0)
        recentRaw = list.prefix(8).joined(separator: "\u{1F}")
    }

    private var recentSearchesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("RECENT")
                    .scaledFont(10, weight: .bold)
                    .foregroundStyle(session.accentColor)
                Spacer()
                Button("Clear") { recentRaw = "" }
                    .scaledFont(12, weight: .semibold)
                    .foregroundStyle(session.themeSecondaryText)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityLabel("Clear recent searches")
            }
            StockedFlowLayout(spacing: 8, lineSpacing: 8) {
                ForEach(recentSearches, id: \.self) { term in
                    Button { query = term } label: {
                        Label(term, systemImage: "clock.arrow.circlepath")
                            .scaledFont(13, weight: .medium)
                            .lineLimit(1)
                            .padding(.horizontal, 12).padding(.vertical, 8)
                            .foregroundStyle(session.themeTextColor)
                            .background(session.themeTextColor.opacity(0.06), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Search again for \(term)")
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
    }

    private func handleSelect(_ r: SearchResult) {
        recordRecent(query)
        // Track open for popularity ranking (#19)
        if case .cachedRecipe(let recipe) = r {
            Task { await RecipeDatabaseManager.shared.recordOpen(id: recipe.id) }
        }
    }

    @ViewBuilder
    private func rowView(_ r: SearchResult) -> some View {
        VStack(spacing: 0) {
            Button {
                focused = false
                // Popularity ranking (#19) and recent searches; this was never called before.
                handleSelect(r)
                switch r {
                case .onlineRecipe(let recipe):
                    selectedOnline = recipe
                case .cachedRecipe(let recipe):
                    // Cached recipes carry the same fields as an online recipe — present them
                    // through the same detail view.
                    selectedOnline = OnlineRecipe(
                        id: recipe.mealID,
                        title: recipe.title,
                        category: recipe.category,
                        area: recipe.area,
                        instructions: recipe.steps.joined(separator: "\n"),
                        imageURL: recipe.imageURL,
                        ingredients: recipe.ingredients,
                        measures: Array(repeating: "", count: recipe.ingredients.count),
                        source: recipe.source)
                case .userRecipe(let recipe):
                    selectedUserRecipe = recipe
                case .foodItem(let food):
                    selectedFood = food          // "learn more" about an ingredient
                case .inventoryItem(let result):
                    if let current = store.inventoryItems.first(where: { $0.id == result.id }) {
                        selectedInventoryItem = current
                    } else {
                        search.updateQuery(query)
                        showMissingInventoryItem = true
                    }
                case .groceryItem:
                    close(); navigate(to: .grocery)
                case .pastMeal:
                    close(); navigate(to: .recipes)
                // ── Improvement #10 ─────────────────────────────────────────
                // Leftovers and labels both live under Inventory; planned meals under Cook.
                // Tools deep-link into the Toolbox via the existing tab-switch notification,
                // so no new navigation plumbing is needed.
                case .leftover, .containerLabel:
                    close(); navigate(to: .inventory)
                case .plannedMeal:
                    close(); navigate(to: .cook)
                case .tool(let tool):
                    ToolboxUsageStore.shared.recordOpen(tool)
                    selectedTool = tool
                }
            } label: {
                HStack(spacing: 14) {
                    ZStack {
                        Circle().fill(r.sourceTint.opacity(0.15)).frame(width: 42, height: 42)
                        Image(systemName: r.icon).scaledFont(16).foregroundStyle(r.sourceTint)
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text(r.displayTitle).scaledFont(14, weight: .semibold, design: .serif)
                            .foregroundStyle(session.themeTextColor)
                        Text(r.subtitle).scaledFont(12)
                            .foregroundStyle(session.themeSecondaryText).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Text(r.sourceLabel).scaledFont(9, weight: .bold)
                        .foregroundStyle(r.sourceTint)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(r.sourceTint.opacity(0.12)).clipShape(Capsule())
                }
                .padding(.horizontal, 20).padding(.vertical, 11).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityElement(children: .combine)
            Divider().padding(.leading, 76)
        }
    }
}

// MARK: - Ingredient info ("learn more" for a food-database item)
// Shown when the user taps a food-database result in Global Search — especially useful for
// an ingredient they've never used and want to learn about.
struct IngredientInfoSheet: View {
    @Environment(AppSession.self) var session
    @Environment(\.dismiss) var dismiss
    let entry: IngredientEntry

    private var shelfText: String {
        if entry.typicalShelfDays >= 365 { return "About a year or more (shelf-stable)" }
        if entry.typicalShelfDays >= 30 { return "About \(entry.typicalShelfDays / 30) month\(entry.typicalShelfDays / 30 == 1 ? "" : "s")" }
        return "About \(entry.typicalShelfDays) day\(entry.typicalShelfDays == 1 ? "" : "s")"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    HStack(spacing: 14) {
                        Text(entry.emoji).scaledFont(44)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.name)
                                .scaledFont(24, weight: .bold, design: .serif)
                                .foregroundStyle(session.themeTextColor)
                            Text(entry.category)
                                .scaledFont(13, weight: .semibold)
                                .foregroundStyle(session.accentColor)
                        }
                    }

                    infoRow(icon: "calendar", title: "Typical shelf life", value: shelfText)
                    infoRow(icon: entry.isPerishable ? "thermometer.snowflake" : "shippingbox",
                            title: "Storage",
                            value: entry.isPerishable ? "Perishable — keep refrigerated or use soon" : "Shelf-stable — store in the pantry")
                    if let g = entry.averageWeightG {
                        infoRow(icon: "scalemass", title: "Average weight", value: "≈ \(Int(g)) g each")
                    }
                    if !entry.synonyms.isEmpty {
                        infoRow(icon: "textformat", title: "Also known as", value: entry.synonyms.joined(separator: ", "))
                    }

                    Button {
                        dismiss()
                        NotificationCenter.default.post(name: .stockedSwitchTab, object: StockedTab.inventory)
                    } label: {
                        HStack {
                            Image(systemName: "plus.circle.fill")
                            Text("Add to my kitchen")
                        }
                        .scaledFont(15, weight: .semibold)
                        .foregroundStyle(Color.stockedWhite)
                        .frame(maxWidth: .infinity).padding(.vertical, 14)
                        .background(session.themeButtonColor)
                        .clipShape(Capsule())
                    }.buttonStyle(.plain).padding(.top, 4)
                }
                .padding(20)
            }
            .background(session.themeBgColor.ignoresSafeArea())
            .navigationTitle("Ingredient")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }.foregroundStyle(session.accentColor)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func infoRow(icon: String, title: String, value: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon).scaledFont(16).foregroundStyle(session.accentColor).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).scaledFont(12, weight: .semibold).foregroundStyle(session.themeSecondaryText)
                Text(value).scaledFont(14).foregroundStyle(session.themeTextColor)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
        }
    }
}
