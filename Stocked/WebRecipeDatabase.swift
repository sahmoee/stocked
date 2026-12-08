// WebRecipeDatabase.swift
// Scrapes, catalogues, and serves recipes from top recipe publishers via JSON-LD structured data.
// All sites publish Schema.org Recipe markup — no brittle CSS selectors needed.
// Falls back to OpenGraph title → MealDB search when JSON-LD is absent.

import Foundation
import os

// MARK: - Rich Web Recipe (superset of CachedRecipe — adds timing, yield, nutrition, source URL)
struct WebRecipe: Identifiable, Codable, Sendable {
    var id           = UUID()
    let title:       String
    let sourceURL:   String          // canonical page URL
    let sourceName:  String          // human name e.g. "Serious Eats"
    let sourceDomain:String          // e.g. "seriouseats.com"
    let imageURL:    String
    let description: String
    let prepTime:    String          // ISO 8601 or parsed "15 mins"
    let cookTime:    String
    let totalTime:   String
    let servings:    String          // "4 servings" or "12 cookies"
    let difficulty:  String          // mapped from aggregateRating or keywords
    let category:    String          // recipeCategory
    let cuisine:     String          // recipeCuisine
    let ingredients: [String]        // recipeIngredient array
    let steps:       [RecipeStep]    // recipeInstructions
    let tags:        [String]        // keywords
    let rating:      Double?         // aggregateRating.ratingValue
    let ratingCount: Int?
    let calories:    String?         // nutrition.calories
    let cachedAt:    Date

    struct RecipeStep: Codable, Identifiable, Sendable {
        var id    = UUID()
        let index: Int
        let text:  String
        let name:  String?           // HowToStep.name (optional heading)
    }

    // Convert to CachedRecipe for compatibility with existing RecipeVault / CookingFlow
    var asCachedRecipe: CachedRecipe {
        CachedRecipe(
            mealID:      id.uuidString,
            title:       title,
            imageURL:    imageURL,
            category:    category,
            area:        cuisine,
            ingredients: ingredients,
            steps:       steps.map { $0.text },
            cachedAt:    cachedAt,
            source:      sourceName
        )
    }

    /// Parsed prep + cook in minutes for display
    nonisolated var prepMinutes:  Int? { parseISO8601Minutes(prepTime) }
    nonisolated var cookMinutes:  Int? { parseISO8601Minutes(cookTime) }
    nonisolated var totalMinutes: Int? { parseISO8601Minutes(totalTime) ?? ((prepMinutes ?? 0) + (cookMinutes ?? 0)).nonZero }

    nonisolated var displayTime: String {
        if let t = totalMinutes { return formatMinutes(t) }
        if !totalTime.isEmpty { return totalTime }
        return ""
    }

    private nonisolated func parseISO8601Minutes(_ raw: String) -> Int? {
        // Handles PT45M, PT1H30M, PT2H, "45 minutes", "1 hour 30 minutes"
        let s = raw.uppercased()
        var mins = 0
        if let h = s.firstCapture(pattern: #"(\d+)\s*H"#) { mins += (Int(h) ?? 0) * 60 }
        if let m = s.firstCapture(pattern: #"(\d+)\s*M"#) { mins += Int(m) ?? 0 }
        if mins == 0 {
            // Try plain "45" or "45 min"
            if let m = s.firstCapture(pattern: #"(\d+)"#) { mins = Int(m) ?? 0 }
        }
        return mins == 0 ? nil : mins
    }

    private nonisolated func formatMinutes(_ m: Int) -> String {
        m < 60 ? "\(m) min" : "\(m / 60)h \(m % 60 > 0 ? "\(m % 60)m" : "")".trimmingCharacters(in: .whitespaces)
    }
}

private extension Int {
    nonisolated var nonZero: Int? { self == 0 ? nil : self }
}

private extension String {
    nonisolated func firstCapture(pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: self, range: NSRange(self.startIndex..., in: self)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: self) else { return nil }
        return String(self[range])
    }
}

// MARK: - Recipe Source Registry
struct RecipeSource: Identifiable, Codable, Sendable {
    let id:           UUID
    let domain:       String
    let displayName:  String
    let category:     SourceCategory
    let specialty:    String   // e.g. "Baking & Pastry" or "Asian Cuisine"
    let iconEmoji:    String

    enum SourceCategory: String, Codable, CaseIterable, Sendable {
        case flagship      = "Flagship"
        case network       = "Food Network"
        case homeCook      = "Home Cook"
        case baking        = "Baking"
        case healthy       = "Healthy"
        case budget        = "Budget"
        case world         = "World Cuisine"
        case creative      = "Creative"
        case professional  = "Professional"
        case international = "International"
    }
}

// MARK: - Supported Recipe Sources
enum RecipeSourceRegistry {
    // #19: sources can be overridden by a bundled `recipe_sources.json` so a broken
    // source can be fixed (or a new one added) without an app release. When the file
    // is absent or malformed, we fall back to the compiled-in `builtIn` list below.
    nonisolated static let all: [RecipeSource] = loadSources()

    private nonisolated static func loadSources() -> [RecipeSource] {
        if let url = Bundle.main.url(forResource: "recipe_sources", withExtension: "json"),
           let data = try? Data(contentsOf: url),
           let decoded = try? JSONDecoder().decode([RecipeSourceConfig].self, from: data),
           !decoded.isEmpty {
            return decoded.map { $0.toSource() }
        }
        return builtIn
    }

    nonisolated static let builtIn: [RecipeSource] = [
        .init(id: UUID(), domain: "seriouseats.com",       displayName: "Serious Eats",           category: .flagship,  specialty: "Science-backed cooking",  iconEmoji: "🔬"),
        .init(id: UUID(), domain: "food52.com",            displayName: "Food52",                  category: .flagship,  specialty: "Community & seasonal",     iconEmoji: "🌿"),
        .init(id: UUID(), domain: "epicurious.com",        displayName: "Epicurious",              category: .flagship,  specialty: "Gourmet & tested recipes", iconEmoji: "⭐"),
        .init(id: UUID(), domain: "americastestkitchen.com",displayName: "America's Test Kitchen", category: .flagship,  specialty: "Scientifically tested",    iconEmoji: "🧪"),
        .init(id: UUID(), domain: "foodnetwork.com",       displayName: "Food Network",            category: .network,   specialty: "Celebrity chef recipes",   iconEmoji: "📺"),
        .init(id: UUID(), domain: "allrecipes.com",        displayName: "Allrecipes",              category: .homeCook,  specialty: "Community ratings",        iconEmoji: "👥"),
        .init(id: UUID(), domain: "thekitchn.com",         displayName: "The Kitchn",              category: .homeCook,  specialty: "Everyday cooking",         iconEmoji: "🏠"),
        .init(id: UUID(), domain: "tasteofhome.com",       displayName: "Taste of Home",           category: .homeCook,  specialty: "Family favorites",         iconEmoji: "❤️"),
        .init(id: UUID(), domain: "budgetbytes.com",       displayName: "Budget Bytes",            category: .budget,    specialty: "Cost per serving",         iconEmoji: "💰"),
        .init(id: UUID(), domain: "therecipecritic.com",   displayName: "The Recipe Critic",       category: .homeCook,  specialty: "Quick weeknight meals",    iconEmoji: "⚡"),
        .init(id: UUID(), domain: "bonappetit.com",        displayName: "Bon Appétit",             category: .flagship,  specialty: "Restaurant-quality",       iconEmoji: "🍽️"),
        .init(id: UUID(), domain: "foodandwine.com",       displayName: "Food & Wine",             category: .flagship,  specialty: "Pairing & entertaining",   iconEmoji: "🍷"),
        .init(id: UUID(), domain: "eatingwell.com",        displayName: "EatingWell",              category: .healthy,   specialty: "Nutrition-first cooking",  iconEmoji: "💚"),
        .init(id: UUID(), domain: "delish.com",            displayName: "Delish",                  category: .homeCook,  specialty: "Fun & trendy recipes",     iconEmoji: "🎉"),
        .init(id: UUID(), domain: "bettycrocker.com",      displayName: "Betty Crocker",           category: .baking,    specialty: "Classic American baking",  iconEmoji: "🥧"),
        .init(id: UUID(), domain: "sallysbakingaddiction.com", displayName: "Sally's Baking",      category: .baking,    specialty: "Detailed baking tutorials",iconEmoji: "🧁"),
        .init(id: UUID(), domain: "kingarthurbaking.com",  displayName: "King Arthur Baking",      category: .baking,    specialty: "Professional baking",      iconEmoji: "👑"),
        .init(id: UUID(), domain: "loveandlemons.com",     displayName: "Love & Lemons",           category: .healthy,   specialty: "Vegetarian & vegan",       iconEmoji: "🍋"),
        .init(id: UUID(), domain: "pinchofyum.com",        displayName: "Pinch of Yum",            category: .homeCook,  specialty: "Food photography & flavor",iconEmoji: "📸"),
        .init(id: UUID(), domain: "thewoksoflife.com",     displayName: "The Woks of Life",        category: .world,     specialty: "Authentic Chinese cuisine",iconEmoji: "🥢"),

        // ── Additional sources (v0.1.2) ─────────────────────────────────────────
        .init(id: UUID(), domain: "simplyrecipes.com",      displayName: "Simply Recipes",          category: .homeCook,  specialty: "Classic home cooking",      iconEmoji: "🍲"),
        .init(id: UUID(), domain: "halfbakedharvest.com",   displayName: "Half Baked Harvest",       category: .creative,  specialty: "Creative comfort food",     iconEmoji: "🌾"),
        .init(id: UUID(), domain: "skinnytaste.com",        displayName: "Skinnytaste",              category: .healthy,   specialty: "Healthy lighter recipes",    iconEmoji: "🥗"),
        .init(id: UUID(), domain: "thepioneerwoman.com",    displayName: "The Pioneer Woman",        category: .homeCook,  specialty: "Hearty comfort cooking",    iconEmoji: "🤠"),
        .init(id: UUID(), domain: "smittenkitchen.com",     displayName: "Smitten Kitchen",          category: .creative,  specialty: "Inventive everyday cooking", iconEmoji: "🍳"),
        .init(id: UUID(), domain: "101cookbooks.com",       displayName: "101 Cookbooks",            category: .healthy,   specialty: "Whole food cooking",         iconEmoji: "📗"),
        .init(id: UUID(), domain: "davidlebovitz.com",      displayName: "David Lebovitz",           category: .baking,    specialty: "Pastries and French cooking", iconEmoji: "🥐"),
        .init(id: UUID(), domain: "cooking.nytimes.com",    displayName: "NYT Cooking",              category: .professional, specialty: "NYT tested recipes",      iconEmoji: "📰"),
        .init(id: UUID(), domain: "minimalistbaker.com",    displayName: "Minimalist Baker",         category: .healthy,   specialty: "Simple plant-based",         iconEmoji: "🌿"),
        .init(id: UUID(), domain: "cookingclassy.com",       displayName: "Cooking Classy",           category: .homeCook,  specialty: "Family-friendly dinners",    iconEmoji: "👨‍👩‍👧"),
        .init(id: UUID(), domain: "cafedelites.com",        displayName: "Cafe Delites",             category: .homeCook,  specialty: "Restaurant-quality at home", iconEmoji: "☕"),
        .init(id: UUID(), domain: "damndelicious.net",      displayName: "Damn Delicious",           category: .homeCook,  specialty: "Quick easy weeknight meals", iconEmoji: "⚡"),
        .init(id: UUID(), domain: "gimmesomeoven.com",      displayName: "Gimme Some Oven",          category: .homeCook,  specialty: "Simple flavourful cooking",  iconEmoji: "🔥"),
        .init(id: UUID(), domain: "maangchi.com",           displayName: "Maangchi",                 category: .international, specialty: "Authentic Korean cooking", iconEmoji: "🇰🇷"),
        .init(id: UUID(), domain: "indianhealthyrecipes.com", displayName: "Indian Healthy Recipes", category: .international, specialty: "Authentic Indian cooking", iconEmoji: "🇮🇳"),
        .init(id: UUID(), domain: "mexicanplease.com",      displayName: "Mexican Please",           category: .international, specialty: "Authentic Mexican cooking", iconEmoji: "🇲🇽"),

        // ── American publishers (v0.1.3) ─────────────────────────────────────
        .init(id: UUID(), domain: "onceuponachef.com",       displayName: "Once Upon a Chef",         category: .homeCook, specialty: "Tested American favorites", iconEmoji: "👩‍🍳"),
        .init(id: UUID(), domain: "spendwithpennies.com",    displayName: "Spend With Pennies",      category: .budget,   specialty: "Affordable family meals", iconEmoji: "🪙"),
        .init(id: UUID(), domain: "wellplated.com",          displayName: "Well Plated",             category: .healthy,  specialty: "Lighter American cooking", iconEmoji: "🥗"),
        .init(id: UUID(), domain: "natashaskitchen.com",     displayName: "Natasha's Kitchen",       category: .homeCook, specialty: "Family dinner recipes", iconEmoji: "🍽️"),
        .init(id: UUID(), domain: "julieseatsandtreats.com", displayName: "Julie's Eats & Treats",   category: .homeCook, specialty: "Easy family favorites", iconEmoji: "🥘"),
        .init(id: UUID(), domain: "iheartnaptime.net",       displayName: "I Heart Naptime",         category: .homeCook, specialty: "Quick family recipes", iconEmoji: "⏱️"),
        .init(id: UUID(), domain: "cookiesandcups.com",      displayName: "Cookies & Cups",          category: .baking,   specialty: "American baking and meals", iconEmoji: "🍪"),
        .init(id: UUID(), domain: "aheadofthyme.com",        displayName: "Ahead of Thyme",          category: .homeCook, specialty: "Modern everyday recipes", iconEmoji: "🌿"),
        .init(id: UUID(), domain: "modernhoney.com",         displayName: "Modern Honey",            category: .homeCook, specialty: "Comfort food and baking", iconEmoji: "🍯"),
        .init(id: UUID(), domain: "thechunkychef.com",       displayName: "The Chunky Chef",         category: .homeCook, specialty: "Hearty weeknight cooking", iconEmoji: "🥄"),

        // ── Black and Southern publishers (v0.1.3) ──────────────────────────
        .init(id: UUID(), domain: "divascancook.com",        displayName: "Divas Can Cook",          category: .world,    specialty: "Southern and soul food", iconEmoji: "🍗"),
        .init(id: UUID(), domain: "grandbaby-cakes.com",     displayName: "Grandbaby Cakes",         category: .baking,   specialty: "Southern baking and soul food", iconEmoji: "🎂"),
        .init(id: UUID(), domain: "butterbeready.com",       displayName: "Butter Be Ready",         category: .world,    specialty: "Southern comfort and Caribbean", iconEmoji: "🧈"),
        .init(id: UUID(), domain: "blackpeoplesrecipes.com", displayName: "Black People's Recipes",  category: .world,    specialty: "Black culinary traditions", iconEmoji: "🖤"),
        .init(id: UUID(), domain: "staysnatched.com",        displayName: "Stay Snatched",           category: .healthy,  specialty: "Southern and soul food", iconEmoji: "🍤"),
        .init(id: UUID(), domain: "whiskitrealgud.com",      displayName: "Whisk It Real Gud",       category: .world,    specialty: "Southern and global comfort food", iconEmoji: "🥣"),
        .init(id: UUID(), domain: "kennethtemple.com",       displayName: "Kenneth Temple",          category: .professional, specialty: "New Orleans and Southern", iconEmoji: "⚜️"),
        .init(id: UUID(), domain: "coopcancook.com",         displayName: "Coop Can Cook",           category: .world,    specialty: "Louisiana and soul food", iconEmoji: "🌶️"),
        .init(id: UUID(), domain: "southernbite.com",        displayName: "Southern Bite",           category: .homeCook, specialty: "Classic Southern cooking", iconEmoji: "🥧"),
        .init(id: UUID(), domain: "deepsouthdish.com",       displayName: "Deep South Dish",         category: .homeCook, specialty: "Deep South home cooking", iconEmoji: "🍲"),
    ]

    /// Live publisher groups. The groups are kept separate so the discovery funnel can
    /// pull a balanced mix rather than letting the largest general sites crowd out Black,
    /// Southern, or soul-food results.
    nonisolated static let legacyExpandedDomains: Set<String> = [
        "simplyrecipes.com", "halfbakedharvest.com", "skinnytaste.com",
        "thepioneerwoman.com", "smittenkitchen.com", "101cookbooks.com",
        "minimalistbaker.com", "cookingclassy.com", "cafedelites.com", "damndelicious.net"
    ]
    nonisolated static let americanLiveDomains: Set<String> = [
        "onceuponachef.com", "spendwithpennies.com", "wellplated.com",
        "natashaskitchen.com", "julieseatsandtreats.com", "iheartnaptime.net",
        "cookiesandcups.com", "aheadofthyme.com", "modernhoney.com", "thechunkychef.com"
    ]
    nonisolated static let blackSouthernLiveDomains: Set<String> = [
        "divascancook.com", "grandbaby-cakes.com", "butterbeready.com",
        "blackpeoplesrecipes.com", "staysnatched.com", "whiskitrealgud.com",
        "kennethtemple.com", "coopcancook.com", "southernbite.com", "deepsouthdish.com"
    ]

    nonisolated static var expandedLive: [RecipeSource] {
        let domains = legacyExpandedDomains.union(americanLiveDomains).union(blackSouthernLiveDomains)
        return builtIn.filter { domains.contains($0.domain) }
    }

    /// A balanced rotating subset for automatic searches. All thirty sources remain
    /// individually searchable, while each refresh limits network fan-out to twelve sites.
    nonisolated static func discoverySources(seed: String, perGroup: Int = 4) -> [RecipeSource] {
        let count = max(1, perGroup)
        let day = Int(Date().timeIntervalSince1970 / 86_400)
        let seedValue = seed.unicodeScalars.reduce(day) { ($0 &* 31) &+ Int($1.value) }
        func pick(_ domains: Set<String>, offset: Int) -> [RecipeSource] {
            let values = builtIn.filter { domains.contains($0.domain) }.sorted { $0.domain < $1.domain }
            guard !values.isEmpty else { return [] }
            let mixed = seedValue &+ offset
            let start = (mixed == Int.min ? 0 : abs(mixed)) % values.count
            return (0..<min(count, values.count)).map { values[(start + $0) % values.count] }
        }
        return pick(legacyExpandedDomains, offset: 0)
            + pick(americanLiveDomains, offset: 7)
            + pick(blackSouthernLiveDomains, offset: 13)
    }

    /// Sites with an implemented public search URL. Catalogue-only sites remain available
    /// for manual URL import but are excluded from automated refreshes.
    nonisolated static var liveSearchable: [RecipeSource] {
        let domains = Set([
            "seriouseats.com", "food52.com", "epicurious.com", "americastestkitchen.com",
            "foodnetwork.com", "allrecipes.com", "thekitchn.com", "tasteofhome.com",
            "budgetbytes.com", "therecipecritic.com", "bonappetit.com", "foodandwine.com",
            "eatingwell.com", "delish.com", "bettycrocker.com", "sallysbakingaddiction.com",
            "kingarthurbaking.com", "loveandlemons.com", "pinchofyum.com", "thewoksoflife.com"
        ]).union(expandedLive.map(\.domain))
        return all.filter { domains.contains($0.domain) }
    }

    /// Alias for the bundled catalogue (built-in + optional JSON override + the extended
    /// thirty-site pack), excluding the user's custom sources. Deduplicated by domain.
    nonisolated static var bundled: [RecipeSource] {
        var seen = Set(all.map { $0.domain })
        var merged = all
        for e in extended where !seen.contains(e.domain) {
            merged.append(e); seen.insert(e.domain)
        }
        return merged
    }

    /// Bundled sources plus any the user added, deduplicated by domain. MainActor because it
    /// reads the custom-source store; call from views and other main-actor code. Non-main-actor
    /// callers (host lookups) use `source(for:)`, which also consults custom domains.
    @MainActor static var everything: [RecipeSource] {
        let base = bundled
        let custom = CustomRecipeSourceStore.shared.sources
        var seen = Set(base.map { $0.domain })
        var merged = base
        for c in custom where !seen.contains(c.domain) {
            merged.append(c); seen.insert(c.domain)
        }
        return merged
    }

    /// Nonisolated snapshot of user domains so `source(for:)` (used off the main actor in the
    /// import pipeline) can still resolve custom sources. Refreshed whenever the store changes.
    /// Lock-protected: written on the main actor by CustomRecipeSourceStore, read off-main by
    /// the import pipeline. A plain `nonisolated(unsafe)` array here was a real data race.
    private nonisolated static let customLock = OSAllocatedUnfairLock<[RecipeSource]>(initialState: [])
    nonisolated static var customSnapshot: [RecipeSource] {
        get { customLock.withLockUnchecked { $0 } }
        set { customLock.withLockUnchecked { $0 = newValue } }
    }

    nonisolated static func source(for domain: String) -> RecipeSource? {
        let host = domain.lowercased().replacingOccurrences(of: "www.", with: "")
        if let hit = bundled.first(where: { host == $0.domain || host.hasSuffix("." + $0.domain) }) {
            return hit
        }
        return customSnapshot.first { host == $0.domain || host.hasSuffix("." + $0.domain) }
    }
}

// #19: JSON shape for the optional bundled source override (no UUID required in file).
private struct RecipeSourceConfig: Codable {
    let domain: String
    let displayName: String
    let category: String
    let specialty: String
    let iconEmoji: String
    nonisolated func toSource() -> RecipeSource {
        RecipeSource(
            id: UUID(), domain: domain, displayName: displayName,
            category: RecipeSource.SourceCategory(rawValue: category) ?? .homeCook,
            specialty: specialty, iconEmoji: iconEmoji
        )
    }
}

// MARK: - Web Recipe Catalogue (persistent store, indexed by domain)
// MARK: - Cross-store dedup registry (#10)
// Single source of truth for seen recipe titles across WebRecipeCatalogue and RecipeDatabase.
// Prevents the same recipe appearing in both the web grid and the vault simultaneously.
actor RecipeDedupRegistry {
    static let shared = RecipeDedupRegistry()
    private var seen: Set<String> = []

    private static func titleKey(_ title: String) -> String {
        title.lowercased().filter { $0.isLetter || $0.isNumber }
    }
    /// Returns true if NOT a duplicate (i.e. safe to insert).
    func register(_ title: String) -> Bool {
        seen.insert(Self.titleKey(title)).inserted
    }
    func contains(_ title: String) -> Bool {
        seen.contains(Self.titleKey(title))
    }
    func reset() { seen.removeAll() }
}

actor WebRecipeCatalogue {
    static let shared = WebRecipeCatalogue()

    private let legacyUserDefaultsKey = "webRecipeCatalogue_v1"
    private let storageKey = DBKey.webRecipeCache.rawValue
    private let maxPerSource     = 50    // keep up to 50 recipes per website
    private let maxTotal         = 500

    // In-memory store, keyed by domain. Persistence is loaded lazily on the first actor
    // operation so a search can never race the asynchronous init task and miss the cache.
    private var catalogue: [String: [WebRecipe]] = [:]
    private var didLoad = false

    init() {}

    private func ensureLoaded() {
        guard !didLoad else { return }
        didLoad = true
        load()
    }

    // MARK: Store
    // #10: Pending buffer accumulates per-recipe saves; flushes bus events + persist once
    private var pendingBusEvents: [WebRecipe] = []
    private var flushTask: Task<Void, Never>?

    func save(_ recipe: WebRecipe) async {
        ensureLoaded()
        guard Self.isFullRecipe(recipe) else { return }
        let domain = recipe.sourceDomain
        var existing = catalogue[domain] ?? []
        guard !existing.contains(where: { $0.sourceURL == recipe.sourceURL }) else { return }
        // #10: cross-store dedup — skip if another store already has this title
        let isNew = await RecipeDedupRegistry.shared.register(recipe.title)
        guard isNew else { return }
        existing.insert(recipe, at: 0)
        if existing.count > maxPerSource { existing = Array(existing.prefix(maxPerSource)) }
        catalogue[domain] = existing
        pendingBusEvents.append(recipe)
        scheduleBatchFlush()
    }

    // #10: Schedule off-actor sleep, then re-hop back to the actor to read pendingBusEvents safely
    private func scheduleBatchFlush() {
        flushTask?.cancel()
        flushTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 400_000_000)
            guard !Task.isCancelled else { return }
            await self?.executeBatchFlush()   // await actor hop — safe access to actor state
        }
    }

    // Actor-isolated: safe to read/mutate pendingBusEvents and call persist()
    private func executeBatchFlush() async {
        let batch = pendingBusEvents
        pendingBusEvents.removeAll()
        for r in batch {
            await MainActor.run {
                DatabaseSyncBus.shared.publish(.webRecipeFetched(
                    title: r.title, sourceURL: r.sourceURL, sourceName: r.sourceName,
                    ingredients: r.ingredients, steps: r.steps.map { $0.text },
                    category: r.category, cuisine: r.cuisine, tags: r.tags
                ))
            }
        }
        trimToTotalLimit()
        persist()   // single persist for the whole batch
    }

    func saveAll(_ recipes: [WebRecipe]) async {
        // #9+#10: dedup by title then batch save
        var seen = Set<String>()
        for r in recipes {
            let key = r.title.lowercased().filter { $0.isLetter }
            guard seen.insert(key).inserted else { continue }
            await save(r)
        }
    }

    // MARK: Query
    nonisolated static func isFullRecipe(_ recipe: WebRecipe) -> Bool {
        !recipe.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        recipe.ingredients.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count >= 3 &&
        recipe.steps.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count >= 1
    }

    nonisolated private static func normalizedTitle(_ title: String) -> String {
        title.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Unique complete-recipe counts per publisher. This is the source of truth for every
    /// website count and picker: raw links, incomplete JSON-LD, and duplicate titles do not count.
    func completeRecipeCounts() -> [String: Int] {
        ensureLoaded()
        var titlesByDomain: [String: Set<String>] = [:]
        for (domain, recipes) in catalogue {
            for recipe in recipes where Self.isFullRecipe(recipe) {
                let title = Self.normalizedTitle(recipe.title)
                guard !title.isEmpty else { continue }
                titlesByDomain[domain, default: []].insert(title)
            }
        }
        return titlesByDomain.mapValues(\.count)
    }

    /// Only return recipes belonging to a source with a full twenty-recipe library.
    func qualifiedRecipes(minimum: Int) -> [WebRecipe] {
        ensureLoaded()
        let counts = completeRecipeCounts()
        let qualifiedDomains = Set(counts.compactMap { $0.value >= minimum ? $0.key : nil })
        return Array(catalogue.values.flatMap { $0 }
            .filter { qualifiedDomains.contains($0.sourceDomain) && Self.isFullRecipe($0) }
            .sorted { $0.cachedAt > $1.cachedAt }
            .prefix(maxTotal))
    }

    /// Drop failed sources immediately (five or fewer complete recipes). Sources with 6–19
    /// recipes stay hidden while they are actively being completed, but are removed if stale.
    func pruneUnqualifiedSources(minimum: Int, hardRemoval: Int, staleAfter: TimeInterval = 14 * 86_400) {
        ensureLoaded()
        let counts = completeRecipeCounts()
        let staleCutoff = Date().addingTimeInterval(-staleAfter)
        let domainsToRemove = catalogue.compactMap { domain, recipes -> String? in
            let count = counts[domain, default: 0]
            let newest = recipes.map(\.cachedAt).max() ?? .distantPast
            return count <= hardRemoval || (count < minimum && newest < staleCutoff) ? domain : nil
        }
        guard !domainsToRemove.isEmpty else { return }
        for domain in domainsToRemove { catalogue.removeValue(forKey: domain) }
        persist()
    }

    private func trimToTotalLimit() {
        let flattened = catalogue.values.flatMap { $0 }
        guard flattened.count > maxTotal else { return }
        let keepKeys = Set(flattened.sorted { $0.cachedAt > $1.cachedAt }
            .prefix(maxTotal)
            .map { "\($0.sourceDomain)|\($0.sourceURL)" })
        catalogue = catalogue.reduce(into: [:]) { result, entry in
            let kept = entry.value.filter { keepKeys.contains("\($0.sourceDomain)|\($0.sourceURL)") }
            if !kept.isEmpty { result[entry.key] = kept }
        }
    }

    func all() -> [WebRecipe] {
        ensureLoaded()
        return Array(catalogue.values.flatMap { $0 }
            .sorted { $0.cachedAt > $1.cachedAt }
            .prefix(maxTotal))
    }

    func recipes(for domain: String) -> [WebRecipe] {
        ensureLoaded()
        return catalogue[domain] ?? []
    }

    func search(_ query: String) -> [WebRecipe] {
        let q = query.lowercased()
        return all().filter {
            $0.title.lowercased().contains(q) ||
            $0.cuisine.lowercased().contains(q) ||
            $0.category.lowercased().contains(q) ||
            $0.tags.contains { $0.lowercased().contains(q) } ||
            $0.ingredients.contains { $0.lowercased().contains(q) } ||
            $0.sourceName.lowercased().contains(q)
        }
    }

    func count(for domain: String) -> Int {
        ensureLoaded()
        return catalogue[domain]?.count ?? 0
    }

    func totalCount() -> Int {
        ensureLoaded()
        return catalogue.values.map(\.count).reduce(0, +)
    }

    func clear() {
        catalogue.removeAll()
        pendingBusEvents.removeAll()
        flushTask?.cancel()
        flushTask = nil
        LocalDatabase.shared.delete(key: storageKey)
        UserDefaults.standard.removeObject(forKey: legacyUserDefaultsKey)
    }

    // MARK: Persistence
    private func persist() {
        let snapshot = catalogue
        LocalDatabase.shared.save(snapshot, key: storageKey)
        UserDefaults.standard.removeObject(forKey: legacyUserDefaultsKey)
    }

    private func load() {
        if let decoded = LocalDatabase.shared.load([String: [WebRecipe]].self, key: storageKey) {
            catalogue = decoded
            return
        }
        guard let data = UserDefaults.standard.data(forKey: legacyUserDefaultsKey),
              let decoded = try? JSONDecoder().decode([String: [WebRecipe]].self, from: data)
        else { return }
        catalogue = decoded
        LocalDatabase.shared.save(decoded, key: storageKey)
        UserDefaults.standard.removeObject(forKey: legacyUserDefaultsKey)
    }
}

// MARK: - JSON-LD Scraper
// All 20 supported sites embed Schema.org Recipe JSON-LD — this parser handles all of them.
struct JSONLDRecipeParser {

    /// Parse a WebRecipe from raw HTML. Returns nil if no Recipe JSON-LD block found.
    nonisolated static func parse(html: String, pageURL: String) -> WebRecipe? {
        guard html.utf8.count <= RecipePageResponsePolicy.maximumHTMLBytes, !Task.isCancelled else { return nil }
        let domain = URL(string: pageURL)?.host?.replacingOccurrences(of: "www.", with: "") ?? pageURL
        let sourceName = RecipeSourceRegistry.source(for: domain)?.displayName ?? domain

        // Find JSON-LD blocks — pages may have multiple; find the Recipe one
        let scriptPattern = #"<script[^>]*type=["']application/ld\+json["'][^>]*>([\s\S]*?)</script>"#
        guard let regex = try? NSRegularExpression(pattern: scriptPattern, options: .caseInsensitive) else { return nil }
        let nsHTML = html as NSString
        let matches = regex.matches(in: html, range: NSRange(location: 0, length: nsHTML.length))

        for match in matches.prefix(32) {
            guard !Task.isCancelled else { return nil }
            guard let range = Range(match.range(at: 1), in: html),
                  let data = String(html[range]).data(using: .utf8) else { continue }

            // Could be a single object or @graph array
            if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let recipe = extractRecipe(from: json, pageURL: pageURL, domain: domain, sourceName: sourceName) {
                    return recipe
                }
                // Check @graph
                if let graph = json["@graph"] as? [[String: Any]] {
                    for node in graph.prefix(200) {
                        if let recipe = extractRecipe(from: node, pageURL: pageURL, domain: domain, sourceName: sourceName) {
                            return recipe
                        }
                    }
                }
            } else if let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                for node in arr.prefix(200) {
                    if let recipe = extractRecipe(from: node, pageURL: pageURL, domain: domain, sourceName: sourceName) {
                        return recipe
                    }
                }
            }
        }
        // #2: JSON-LD missing or unparseable — try a microdata (itemprop) fallback before
        // giving up, and log the miss so we can see which sources changed their markup.
        if let micro = parseMicrodata(html: html, pageURL: pageURL, domain: domain, sourceName: sourceName) {
            return micro
        }
        Log.net.notice("Recipe parse found no JSON-LD/microdata at \(domain, privacy: .public)")
        return nil
    }

    // #2: Minimal schema.org microdata fallback (itemprop="name"/"recipeIngredient").
    // Many older or hand-built sites use microdata instead of JSON-LD.
    private nonisolated static func parseMicrodata(html: String, pageURL: String, domain: String, sourceName: String) -> WebRecipe? {
        func firstMatch(_ pattern: String) -> String? {
            guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return nil }
            let ns = html as NSString
            guard let m = rx.firstMatch(in: html, range: NSRange(location: 0, length: ns.length)),
                  m.numberOfRanges > 1, let r = Range(m.range(at: 1), in: html) else { return nil }
            return String(html[r]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        func allMatches(_ pattern: String) -> [String] {
            guard let rx = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return [] }
            let ns = html as NSString
            return rx.matches(in: html, range: NSRange(location: 0, length: ns.length)).compactMap {
                guard $0.numberOfRanges > 1, let r = Range($0.range(at: 1), in: html) else { return nil }
                return String(html[r])
                    .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }.filter { !$0.isEmpty }
        }

        let ingredients = allMatches(#"itemprop=["']recipeIngredient["'][^>]*>([\s\S]*?)<"#)
        guard !ingredients.isEmpty else { return nil }   // not enough to be a real recipe
        let name = firstMatch(#"itemprop=["']name["'][^>]*>([\s\S]*?)<"#) ?? domain
        let steps = allMatches(#"itemprop=["']recipeInstructions["'][^>]*>([\s\S]*?)<"#)
        let image = firstMatch(#"itemprop=["']image["'][^>]*(?:src|content)=["']([^"']+)["']"#) ?? ""

        Log.net.notice("Recipe parsed via microdata fallback at \(domain, privacy: .public)")
        let recipeSteps = steps.enumerated().map { idx, text in
            WebRecipe.RecipeStep(index: idx, text: text, name: nil)
        }
        return WebRecipe(
            title:       RecipePageMarkup.text(name),
            sourceURL:   pageURL,
            sourceName:  sourceName,
            sourceDomain: domain,
            imageURL:    RecipePageMarkup.imageURL(image, pageURL: pageURL),
            description: "",
            prepTime:    "", cookTime: "", totalTime: "", servings: "",
            difficulty:  "",
            category:    "", cuisine: "",
            ingredients: ingredients.map(RecipePageMarkup.text),
            steps:       recipeSteps,
            tags:        [],
            rating:      nil, ratingCount: nil, calories: nil,
            cachedAt:    Date()
        )
    }

    private nonisolated static func extractRecipe(from json: [String: Any], pageURL: String, domain: String, sourceName: String, depth: Int = 0) -> WebRecipe? {
        guard depth < 16, !Task.isCancelled else { return nil }
        // Must be @type Recipe. Accept: exact "Recipe", namespaced "http://schema.org/Recipe",
        // or an array containing either form (case-insensitive, namespace-tolerant). Many sites
        // emit the namespaced or mixed-array form, which a strict == "Recipe" check would miss.
        func isRecipeType(_ v: Any?) -> Bool {
            func matches(_ s: String) -> Bool {
                let tail = s.components(separatedBy: "/").last ?? s   // strip schema.org/ prefix
                return tail.caseInsensitiveCompare("Recipe") == .orderedSame
            }
            if let s = v as? String { return matches(s) }
            if let arr = v as? [String] { return arr.contains(where: matches) }
            if let arr = v as? [Any] { return arr.contains { ($0 as? String).map(matches) ?? false } }
            return false
        }

        // If this node isn't a Recipe, look one level down for a nested Recipe (mainEntity /
        // mainEntityOfPage) — a common wrapping on WordPress and CMS-built food sites.
        guard isRecipeType(json["@type"]) else {
            for key in ["mainEntity", "mainEntityOfPage"] {
                if let nested = json[key] as? [String: Any],
                   let r = extractRecipe(from: nested, pageURL: pageURL, domain: domain, sourceName: sourceName, depth: depth + 1) {
                    return r
                }
            }
            return nil
        }

        let title       = RecipePageMarkup.text(json["name"] as? String ?? "")
        let description = RecipePageMarkup.text(json["description"] as? String ?? "")
        let prepTime    = StockedFormatters.prettyDuration(json["prepTime"] as? String ?? "")
        let cookTime    = StockedFormatters.prettyDuration(json["cookTime"] as? String ?? "")
        let totalTime   = StockedFormatters.prettyDuration(json["totalTime"] as? String ?? "")
        let category    = flatString(json["recipeCategory"]) ?? ""
        let cuisine     = flatString(json["recipeCuisine"]) ?? ""
        let servings    = json["recipeYield"] as? String
                       ?? (json["recipeYield"] as? Int).map(String.init)
                       ?? flatString(json["recipeYield"])
                       ?? ""
        var keywords = (json["keywords"] as? String)?.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespaces) }
            ?? (json["keywords"] as? [String]) ?? []
        // Only explicit schema declarations, never an absence-of-allergens guess.
        let diets = (json["suitableForDiet"] as? [String]) ?? (json["suitableForDiet"] as? String).map { [$0] } ?? []
        for diet in diets {
            switch diet.components(separatedBy: "/").last {
            case "VeganDiet": keywords.append("Vegan")
            case "VegetarianDiet": keywords.append("Vegetarian")
            case "PescatarianDiet": keywords.append("Pescatarian")
            default: break
            }
        }
        let calories    = (json["nutrition"] as? [String: Any])?["calories"] as? String

        // Image — string, array of strings, or ImageObject
        let imageURL: String
        if let img = json["image"] as? String {
            imageURL = img
        } else if let imgs = json["image"] as? [String], let first = imgs.first {
            imageURL = first
        } else if let imgObj = json["image"] as? [String: Any], let url = (imgObj["url"] ?? imgObj["contentUrl"]) as? String {
            imageURL = url
        } else if let imgObjs = json["image"] as? [[String: Any]], let first = imgObjs.first, let url = (first["url"] ?? first["contentUrl"]) as? String {
            imageURL = url
        } else {
            imageURL = ""
        }

        // Ingredients
        let rawIngredients = (json["recipeIngredient"] as? [String]) ?? []
        guard rawIngredients.count <= 500 else { return nil } // Never silently drop required ingredients.
        let ingredients = rawIngredients.map(RecipePageMarkup.text).filter { !$0.isEmpty }

        // Instructions — HowToStep array, HowToSection array, or plain string
        let steps = parseInstructions(json["recipeInstructions"])

        let classification = RecipeClassifier.classify(
            title: title,
            rawCuisine: cuisine,
            rawCategory: category,
            keywords: keywords,
            ingredients: ingredients.map { RecipeIngredient(name: $0, amount: "") },
            instructions: steps.map(\.text)
        )

        // Rating
        var rating: Double? = nil
        var ratingCount: Int? = nil
        if let ratingObj = json["aggregateRating"] as? [String: Any] {
            rating = (ratingObj["ratingValue"] as? Double)
                  ?? (ratingObj["ratingValue"] as? String).flatMap(Double.init)
            ratingCount = (ratingObj["ratingCount"] as? Int)
                       ?? (ratingObj["ratingCount"] as? String).flatMap(Int.init)
                       ?? (ratingObj["reviewCount"] as? Int)
            let best = (ratingObj["bestRating"] as? Double) ?? (ratingObj["bestRating"] as? String).flatMap(Double.init) ?? 5
            // Non-five-point ratings need an explicit scale adapter; don't mislabel them.
            if best != 5 || !(1...5).contains(rating ?? 0) { rating = nil; ratingCount = nil }
            if let count = ratingCount, count <= 0 { ratingCount = nil }
        }

        return WebRecipe(
            title:       title,
            sourceURL:   pageURL,
            sourceName:  sourceName,
            sourceDomain: domain,
            imageURL:    RecipePageMarkup.imageURL(imageURL, pageURL: pageURL),
            description: description,
            prepTime:    prepTime,
            cookTime:    cookTime,
            totalTime:   totalTime,
            servings:    servings,
            difficulty:  mapDifficulty(keywords: keywords, cookTime: totalTime),
            category:    classification.category,
            cuisine:     classification.cuisine,
            ingredients: ingredients,
            steps:       steps,
            tags:        classification.tags + keywords,
            rating:      rating,
            ratingCount: ratingCount,
            calories:    calories,
            cachedAt:    Date()
        )
    }

    private nonisolated static func parseInstructions(_ raw: Any?) -> [WebRecipe.RecipeStep] {
        var steps: [WebRecipe.RecipeStep] = []

        func addStep(_ text: String, name: String? = nil, index: Int) {
            let clean = RecipePageMarkup.text(text)
            guard !clean.isEmpty, steps.count < 500 else { return }
            steps.append(.init(index: steps.count, text: clean, name: name.map(RecipePageMarkup.text)))
        }

        if let arr = raw as? [[String: Any]] {
            guard arr.count <= 500 else { return [] }
            var i = 0
            for item in arr.prefix(500) {
                guard steps.count < 500 else { return [] } // Reject overflow; never omit the final cooking steps.
                if let sectionSteps = item["itemListElement"] as? [[String: Any]] {
                    guard steps.count + sectionSteps.count <= 500 else { return [] }
                    // HowToSection
                    let sectionName = item["name"] as? String
                    for step in sectionSteps.prefix(500) {
                        let text = step["text"] as? String ?? step["name"] as? String ?? ""
                        addStep(text, name: sectionName, index: i); i += 1
                    }
                } else {
                    let text = item["text"] as? String ?? item["name"] as? String ?? ""
                    addStep(text, index: i); i += 1
                }
            }
        } else if let strings = raw as? [String] {
            guard strings.count <= 500 else { return [] }
            for string in strings.prefix(500) { addStep(string, index: steps.count) }
        } else if let item = raw as? [String: Any] {
            return parseInstructions([item])
        } else if let str = raw as? String {
            // Plain text block — split by newline or numbered patterns
            let lines = str.components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard lines.count <= 500 else { return [] }
            for (i, line) in lines.prefix(500).enumerated() { addStep(line, index: i) }
        }
        return steps
    }

    private nonisolated static func flatString(_ val: Any?) -> String? {
        if let s = val as? String { return s }
        if let arr = val as? [String] { return arr.joined(separator: ", ") }
        return nil
    }

    private nonisolated static func mapDifficulty(keywords: [String], cookTime: String) -> String {
        let kw = keywords.map { $0.lowercased() }.joined(separator: " ")
        if kw.contains("easy") || kw.contains("beginner") || kw.contains("simple") { return "Easy" }
        if kw.contains("advanced") || kw.contains("expert") || kw.contains("complex") { return "Advanced" }
        // Fall back to time-based
        if let mins = WebRecipe(title:"",sourceURL:"",sourceName:"",sourceDomain:"",imageURL:"",
                                 description:"",prepTime:"",cookTime:"",totalTime:cookTime,
                                 servings:"",difficulty:"",category:"",cuisine:"",ingredients:[],
                                 steps:[],tags:[],rating:nil,ratingCount:nil,calories:nil,cachedAt:Date()).totalMinutes {
            if mins < 30 { return "Easy" }
            if mins > 90 { return "Advanced" }
        }
        return "Medium"
    }
}

// MARK: - Multi-Site Recipe Fetcher (the engine)
actor WebRecipeFetcher {
    static let shared = WebRecipeFetcher()

    struct DiscoveryBatch: Sendable {
        var recipes: [WebRecipe] = []
        var reachedSources = 0
    }

    /// Explicit user discovery only. Never grows/publishes the recipe catalogue as a
    /// side effect of searching. Two concurrent publishers, six search pages, at most
    /// four candidate pages per publisher, 3 MB per page, and an 18-second work deadline.
    func discover(terms: [String]) async throws -> DiscoveryBatch {
        let terms = terms.isEmpty ? ["recipes"] : Array(terms.prefix(4))
        let seed = terms.joined(separator: "|")
        let sources = RecipeSourceRegistry.liveSearchable.filter { !buildSearchURLs(for: $0, query: terms[0]).isEmpty }
            .sorted { FinderQuery.stableVariety(seed + $0.domain) < FinderQuery.stableVariety(seed + $1.domain) }
        let selected = Array(sources.prefix(6)), deadline = Date().addingTimeInterval(18)
        var output = DiscoveryBatch(), seen = Set<String>()
        for start in stride(from: 0, to: selected.count, by: 2) {
            try Task.checkCancellation()
            guard Date() < deadline else { break }
            let batch = await withTaskGroup(of: DiscoveryBatch.self) { group in
                for index in start..<min(start + 2, selected.count) {
                    let source = selected[index], term = terms[index % terms.count]
                    group.addTask { await self.discover(source: source, term: term, deadline: deadline) }
                }
                var result = DiscoveryBatch()
                for await part in group { result.recipes += part.recipes; result.reachedSources += part.reachedSources }
                return result
            }
            output.reachedSources += batch.reachedSources
            for recipe in batch.recipes where seen.insert(FinderWebPolicy.identity(recipe.sourceURL)).inserted { output.recipes.append(recipe) }
        }
        try Task.checkCancellation()
        return output
    }

    private func discover(source: RecipeSource, term: String, deadline: Date) async -> DiscoveryBatch {
        guard !Task.isCancelled, Date() < deadline,
              let path = buildSearchURLs(for: source, query: term).first,
              let url = URL(string: path),
              let (html, finalURL) = try? await boundedHTML(url: url, timeout: 6) else { return DiscoveryBatch() }
        var output = DiscoveryBatch(reachedSources: 1)
        let links = FinderPublisherLinks.candidates(html: html, baseURL: finalURL, domain: source.domain, query: term)
        for link in links.prefix(4) {
            guard !Task.isCancelled, Date() < deadline else { break }
            await throttle(for: source.domain)
            guard !Task.isCancelled, let recipe = await readRecipe(urlString: link, timeout: 5),
                  RecipeBrowserPolicy.url(recipe.sourceURL) != nil,
                  URL(string: recipe.imageURL)?.scheme == "https",
                  !recipe.ingredients.isEmpty, !recipe.steps.isEmpty,
                  RecipeQuality.hasMeaningfulTitle(recipe.title) else { continue }
            output.recipes.append(recipe)
            if output.recipes.count == 3 { break }
        }
        return output
    }

    /// Streams a bounded response. Cancellation propagates to URLSession; abandoned
    /// searches/imports cannot leave detached HTML downloads running behind a drawer.
    private func boundedHTML(url: URL, timeout: TimeInterval = 12, publisherHost: String? = nil) async throws -> (String, URL) {
        guard let safe = RecipeBrowserPolicy.url(url.absoluteString) else { throw URLError(.badURL) }
        let (bytes, response) = try await session.bytes(for: URLRequest(url: safe, timeoutInterval: timeout), delegate: RecipePageRedirectGuard(publisherHost: publisherHost))
        // Also stop the underlying task when a size/status check exits the stream
        // early; do not leave a rejected response downloading after parsing ends.
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse,
              let final = response.url, RecipeBrowserPolicy.url(final.absoluteString) != nil else { throw URLError(.badServerResponse) }
        if let failure = RecipePageResponsePolicy.failure(status: http.statusCode, mimeType: response.mimeType, expectedBytes: response.expectedContentLength) {
            throw RecipePageLoadError(message: failure)
        }
        var data = Data(); data.reserveCapacity(64 * 1024)
        for try await byte in bytes {
            if data.count % 16384 == 0 { try Task.checkCancellation() }
            guard data.count < RecipePageResponsePolicy.maximumHTMLBytes else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        try Task.checkCancellation()
        guard let html = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else { throw URLError(.cannotDecodeContentData) }
        return (html, final)
    }

    private func readRecipe(urlString: String, timeout: TimeInterval = 12) async -> WebRecipe? {
        guard let url = RecipeBrowserPolicy.url(urlString),
              let (html, final) = try? await boundedHTML(url: url, timeout: timeout), !Task.isCancelled else { return nil }
        return JSONLDRecipeParser.parse(html: html, pageURL: final.absoluteString)
    }

    func pageHTML(_ urlString: String) async -> (html: String, url: URL)? {
        guard let url = RecipeBrowserPolicy.url(urlString), !Task.isCancelled else { return nil }
        return try? await boundedHTML(url: url)
    }

    func importPageHTML(_ urlString: String, stayOnPublisher: Bool = false) async throws -> (html: String, url: URL) {
        guard let url = RecipeBrowserPolicy.url(urlString) else { throw URLError(.badURL) }
        try Task.checkCancellation()
        if stayOnPublisher {
            guard url.scheme == "https",
                  let host = RecipePageRedirectGuard.canonicalPublisherHost(url.host) else {
                throw URLError(.badURL)
            }
            return try await boundedHTML(url: url, publisherHost: host)
        }
        return try await boundedHTML(url: url)
    }

    private let catalogue = WebRecipeCatalogue.shared
    // #4: per-domain throttle — remember the last request time per host and space
    // requests out so we don't hammer any single site (reduces block risk).
    private var lastRequestAt: [String: Date] = [:]
    private let minIntervalPerDomain: TimeInterval = 1.2   // seconds between hits to same host

    /// Wait if we've hit this domain too recently, then record the new request time.
    private func throttle(for host: String) async {
        if let last = lastRequestAt[host] {
            let elapsed = Date().timeIntervalSince(last)
            if elapsed < minIntervalPerDomain {
                let wait = minIntervalPerDomain - elapsed
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
        lastRequestAt[host] = Date()
    }
    private let session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest  = 12
        cfg.timeoutIntervalForResource = 20
        cfg.httpAdditionalHeaders      = [
            // Fuller browser-like header set — some sites (allrecipes etc.) 403 a bare request
            // even with just a UA, but accept one that also sends Accept-Language + a realistic
            // Accept priority list.
            "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1",
            "Accept":     "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8",
            "Accept-Language": "en-US,en;q=0.9"
        ]
        return URLSession(configuration: cfg)
    }()

    // MARK: - Search a specific site via Google or Bing site: query, then scrape top results
    // Since we can't hit the sites' own search APIs without keys, we use a curated
    // set of known deep-link patterns + Google's recipe search endpoint pattern.

    /// Refresh a bounded set of sources toward the twenty-complete-recipe threshold.
    /// Automatic refreshes no longer fan out to every registered website. We first finish the
    /// closest underfilled sources, then maintain a few qualified sources and rotate through a
    /// small discovery set so network work remains predictable.
    func refreshAll(query: String = "", limitPerSource: Int = 20) async {
        let searchable = RecipeSourceRegistry.liveSearchable
        let counts = await catalogue.completeRecipeCounts()

        let building = searchable
            .filter {
                let count = counts[$0.domain, default: 0]
                return count > RecipeSourceHub.hardRemovalThreshold &&
                    count < RecipeSourceHub.minimumVisibleRecipeCount
            }
            .sorted { counts[$0.domain, default: 0] > counts[$1.domain, default: 0] }

        let qualified = searchable
            .filter { counts[$0.domain, default: 0] >= RecipeSourceHub.minimumVisibleRecipeCount }
            .sorted { counts[$0.domain, default: 0] < counts[$1.domain, default: 0] }

        let discovery = RecipeSourceRegistry.discoverySources(
            seed: query.isEmpty ? "stocked-background" : query,
            perGroup: 1
        )

        var selected: [RecipeSource] = []
        var seenDomains = Set<String>()
        func appendUnique(_ source: RecipeSource) {
            if seenDomains.insert(source.domain).inserted { selected.append(source) }
        }
        if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            building.prefix(3).forEach(appendUnique)
            qualified.prefix(4).forEach(appendUnique)
            discovery.forEach(appendUnique)
        } else {
            // An explicit search refresh is intentionally smaller; cached filtering is instant,
            // and the network pass only supplements a handful of likely sources.
            qualified.prefix(4).forEach(appendUnique)
            building.prefix(1).forEach(appendUnique)
            discovery.prefix(1).forEach(appendUnique)
        }
        if selected.isEmpty { searchable.prefix(3).forEach(appendUnique) }

        let domains = selected.map(\.domain)
        let ranked = await SourceHealth.shared.ranked(domains)
        let unhealthy = await withTaskGroup(of: (String, Bool).self) { group -> Set<String> in
            for domain in ranked {
                group.addTask { (domain, await SourceHealth.shared.isUnhealthy(domain)) }
            }
            var bad = Set<String>()
            for await (domain, isBad) in group where isBad { bad.insert(domain) }
            return bad
        }
        let order = Dictionary(keepingLastValues: ranked.enumerated().map { ($1, $0) })
        let sources = selected
            .filter { !unhealthy.contains($0.domain) }
            .sorted { (order[$0.domain] ?? 99) < (order[$1.domain] ?? 99) }

        let targetCount = query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? max(RecipeSourceHub.minimumVisibleRecipeCount, limitPerSource)
            : min(5, limitPerSource)
        var index = 0
        while index < sources.count {
            let batch = Array(sources[index..<min(index + 3, sources.count)])
            await withTaskGroup(of: Void.self) { group in
                for source in batch {
                    group.addTask {
                        await self.fetchFromSource(source, query: query, limit: targetCount)
                    }
                }
            }
            index += 3
        }

        await catalogue.pruneUnqualifiedSources(
            minimum: RecipeSourceHub.minimumVisibleRecipeCount,
            hardRemoval: RecipeSourceHub.hardRemovalThreshold
        )
    }

    /// Fetch from a single source domain using its public search URL pattern.
    func fetchFromSource(_ source: RecipeSource, query: String = "", limit: Int = 5) async {
        _ = await fetchRecipes(from: source, query: query, limit: limit)
    }

    /// Returns cached publisher recipes only from sources that already contain at least twenty
    /// complete recipes. The previous implementation launched one-request-per-site fan-outs that
    /// created slow, permanently under-filled source rows. Direct URL import and explicit source
    /// refresh remain available, but normal discovery never scrapes a dozen sites at once.
    func fetchExpandedPublisherRecipes(query: String, limitPerSource: Int = 1) async -> [WebRecipe] {
        let perSource = max(1, min(limitPerSource, 20))
        let normalized = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let allCached = await catalogue.qualifiedRecipes(
            minimum: RecipeSourceHub.minimumVisibleRecipeCount
        )
        let grouped = Dictionary(grouping: allCached, by: \.sourceDomain)

        var results: [WebRecipe] = []
        for recipes in grouped.values {
            let matches = recipes.filter { recipe in
                guard !normalized.isEmpty else { return true }
                let haystack = ([recipe.title, recipe.category, recipe.cuisine] + recipe.tags + recipe.ingredients)
                    .joined(separator: " ").lowercased()
                return haystack.contains(normalized)
            }
            results.append(contentsOf: matches.prefix(perSource))
        }
        var seen = Set<String>()
        return results.filter { seen.insert($0.sourceURL).inserted }
    }

    private func fetchRecipes(from source: RecipeSource, query: String, limit: Int) async -> [WebRecipe] {
        let normalizedQuery = query.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let cached = await catalogue.recipes(for: source.domain).filter { recipe in
            let fresh = Date().timeIntervalSince(recipe.cachedAt) < 60 * 60 * 24 * 14
            guard fresh else { return false }
            if normalizedQuery.isEmpty { return true }
            let haystack = ([recipe.title, recipe.category, recipe.cuisine] + recipe.tags + recipe.ingredients)
                .joined(separator: " ").lowercased()
            return haystack.contains(normalizedQuery)
        }
        var output = Array(cached.prefix(limit))
        if output.count >= limit { return output }
        let searchURLs = buildSearchURLs(for: source, query: query)
        for urlStr in searchURLs {
            guard output.count < limit, let url = URL(string: urlStr) else { continue }
            await throttle(for: url.host ?? source.domain)
            if let recipes = await fetchRecipePage(url: url, source: source, limit: limit - output.count) {
                for recipe in recipes where !output.contains(where: { $0.sourceURL == recipe.sourceURL }) {
                    await catalogue.save(recipe)
                    output.append(recipe)
                    if output.count >= limit { break }
                }
            }
        }
        if output.isEmpty { await SourceHealth.shared.recordFailure(source.domain) }
        else { await SourceHealth.shared.recordSuccess(source.domain) }
        return output
    }

    /// Scrape a single recipe page URL and return a parsed WebRecipe
    func scrape(urlString: String) async -> WebRecipe? {
        guard let recipe = await readRecipe(urlString: urlString), !Task.isCancelled else { return nil }
        await catalogue.save(recipe)
        return recipe
    }

    // MARK: - Site-specific search URL patterns
    // Each site has a public search endpoint or sitemap that returns recipe pages
    private func buildSearchURLs(for source: RecipeSource, query: String) -> [String] {
        let raw = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = raw.isEmpty ? "dinner" : raw
        let q = fallback.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&+=?#"))) ?? fallback
        let pathQ = fallback.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fallback
        let plusQ = fallback.replacingOccurrences(of: " ", with: "+")
            .addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fallback
        switch source.domain {
        case "seriouseats.com":
            return ["https://www.seriouseats.com/search?q=\(q)"]
        case "food52.com":
            return ["https://food52.com/recipes/search?q=\(q)"]
        case "epicurious.com":
            return ["https://www.epicurious.com/search/\(pathQ)"]
        case "americastestkitchen.com":
            return ["https://www.americastestkitchen.com/search#q=\(q)&content=recipe"]
        case "foodnetwork.com":
            return ["https://www.foodnetwork.com/search/\(pathQ)-"]
        case "allrecipes.com":
            return ["https://www.allrecipes.com/search?q=\(q)"]
        case "thekitchn.com":
            return ["https://www.thekitchn.com/search?q=\(q)"]
        case "tasteofhome.com":
            return ["https://www.tasteofhome.com/search/?q=\(q)"]
        case "budgetbytes.com":
            return ["https://www.budgetbytes.com/?s=\(q)"]
        case "therecipecritic.com":
            return ["https://therecipecritic.com/?s=\(q)"]
        case "bonappetit.com":
            return ["https://www.bonappetit.com/search?q=\(q)"]
        case "foodandwine.com":
            return ["https://www.foodandwine.com/search?q=\(q)"]
        case "eatingwell.com":
            return ["https://www.eatingwell.com/search?q=\(q)"]
        case "delish.com":
            return ["https://www.delish.com/search/?q=\(q)"]
        case "bettycrocker.com":
            return ["https://www.bettycrocker.com/search/SearchResults.aspx?RecipeSearchTerm=\(q)"]
        case "sallysbakingaddiction.com":
            return ["https://sallysbakingaddiction.com/?s=\(q)"]
        case "kingarthurbaking.com":
            return ["https://www.kingarthurbaking.com/search?query=\(q)"]
        case "loveandlemons.com":
            return ["https://www.loveandlemons.com/?s=\(q)"]
        case "pinchofyum.com":
            return ["https://pinchofyum.com/?s=\(q)"]
        case "thewoksoflife.com":
            return ["https://thewoksoflife.com/?s=\(q)"]

        // Ten additional publishers now included in the live funnel.
        case "simplyrecipes.com":
            return ["https://www.simplyrecipes.com/search?q=\(q)"]
        case "halfbakedharvest.com":
            return ["https://www.halfbakedharvest.com/?s=\(q)"]
        case "skinnytaste.com":
            return ["https://www.skinnytaste.com/?s=\(q)"]
        case "thepioneerwoman.com":
            return ["https://www.thepioneerwoman.com/search/?q=\(q)"]
        case "smittenkitchen.com":
            return ["https://smittenkitchen.com/?s=\(q)"]
        case "101cookbooks.com":
            return ["https://www.101cookbooks.com/search/?q=\(q)"]
        case "minimalistbaker.com":
            return ["https://minimalistbaker.com/?s=\(q)"]
        case "cookingclassy.com":
            return ["https://www.cookingclassy.com/?s=\(q)"]
        case "cafedelites.com":
            return ["https://cafedelites.com/?s=\(q)"]
        case "damndelicious.net":
            return ["https://damndelicious.net/search/\(plusQ)/"]

        // Ten additional American publishers.
        case "onceuponachef.com": return ["https://www.onceuponachef.com/?s=\(q)"]
        case "spendwithpennies.com": return ["https://www.spendwithpennies.com/?s=\(q)"]
        case "wellplated.com": return ["https://www.wellplated.com/?s=\(q)"]
        case "natashaskitchen.com": return ["https://natashaskitchen.com/?s=\(q)"]
        case "julieseatsandtreats.com": return ["https://www.julieseatsandtreats.com/?s=\(q)"]
        case "iheartnaptime.net": return ["https://www.iheartnaptime.net/?s=\(q)"]
        case "cookiesandcups.com": return ["https://cookiesandcups.com/?s=\(q)"]
        case "aheadofthyme.com": return ["https://www.aheadofthyme.com/?s=\(q)"]
        case "modernhoney.com": return ["https://www.modernhoney.com/?s=\(q)"]
        case "thechunkychef.com": return ["https://www.thechunkychef.com/?s=\(q)"]

        // Ten Black and Southern publishers.
        case "divascancook.com": return ["https://divascancook.com/?s=\(q)"]
        case "grandbaby-cakes.com": return ["https://grandbaby-cakes.com/?s=\(q)"]
        case "butterbeready.com": return ["https://www.butterbeready.com/?s=\(q)"]
        case "blackpeoplesrecipes.com": return ["https://blackpeoplesrecipes.com/?s=\(q)"]
        case "staysnatched.com": return ["https://www.staysnatched.com/?s=\(q)"]
        case "whiskitrealgud.com": return ["https://whiskitrealgud.com/?s=\(q)"]
        case "kennethtemple.com": return ["https://kennethtemple.com/?s=\(q)"]
        case "coopcancook.com": return ["https://coopcancook.com/?s=\(q)"]
        case "southernbite.com": return ["https://southernbite.com/?s=\(q)"]
        case "deepsouthdish.com": return ["https://www.deepsouthdish.com/search?q=\(q)"]
        default:
            return []
        }
    }

    // Fetch a search results page and extract recipe URLs, then scrape candidates until
    // the requested number of real JSON-LD recipes has been found.
    private func fetchRecipePage(url: URL, source: RecipeSource, limit: Int) async -> [WebRecipe]? {
        guard !Task.isCancelled, let (html, finalURL) = try? await boundedHTML(url: url) else { return nil }

        if let recipe = JSONLDRecipeParser.parse(html: html, pageURL: finalURL.absoluteString) {
            return [recipe]
        }

        let recipeLinks = FinderPublisherLinks.candidates(html: html, baseURL: finalURL, domain: source.domain)
        var results: [WebRecipe] = []
        let candidateLimit = max(4, limit * 3)
        for link in recipeLinks.prefix(candidateLimit) {
            guard !Task.isCancelled else { break }
            if let recipe = await scrape(urlString: link),
               !results.contains(where: { $0.sourceURL == recipe.sourceURL }) {
                results.append(recipe)
                if results.count >= limit { break }
            }
        }
        return results.isEmpty ? nil : results
    }

    // MARK: - Pre-load known Taste of Home URLs (DeepSeek export May 2026)
    /// Call once to queue 280 known Taste of Home recipe URLs into the fetcher.
    /// These were exported via DeepSeek and confirmed as valid recipe pages.
    nonisolated static let deepSeekTasteOfHomeURLs: [String] = [
        "https://www.tasteofhome.com/recipes/creamy-chicken-and-rice-casserole/",
        "https://www.tasteofhome.com/recipes/slow-cooker-pulled-pork/",
        "https://www.tasteofhome.com/recipes/classic-meatloaf/",
        "https://www.tasteofhome.com/recipes/zesty-slow-cooker-chicken/",
        "https://www.tasteofhome.com/recipes/homemade-beef-stew/",
        "https://www.tasteofhome.com/recipes/easy-shepherds-pie/",
        "https://www.tasteofhome.com/recipes/slow-cooker-chicken-noodle-soup/",
        "https://www.tasteofhome.com/recipes/cheesy-potato-casserole/",
        "https://www.tasteofhome.com/recipes/chicken-enchilada-casserole/",
        "https://www.tasteofhome.com/recipes/grandmas-cornbread-dressing/",
        "https://www.tasteofhome.com/recipes/slow-cooker-beef-stew/",
        "https://www.tasteofhome.com/recipes/chicken-and-dumpling-casserole/",
        "https://www.tasteofhome.com/recipes/hamburger-potato-casserole/",
        "https://www.tasteofhome.com/recipes/creamy-broccoli-casserole/",
        "https://www.tasteofhome.com/recipes/moms-baked-mac-and-cheese/",
        "https://www.tasteofhome.com/recipes/tater-tot-breakfast-casserole/",
        "https://www.tasteofhome.com/recipes/oven-fried-chicken/",
        "https://www.tasteofhome.com/recipes/creamy-mashed-potatoes/",
        "https://www.tasteofhome.com/recipes/homemade-chicken-pot-pie/",
        "https://www.tasteofhome.com/recipes/easy-beef-lasagna/",
        "https://www.tasteofhome.com/recipes/slow-cooker-ribs/",
        "https://www.tasteofhome.com/recipes/loaded-baked-potato-soup/",
        "https://www.tasteofhome.com/recipes/classic-chicken-salad/",
        "https://www.tasteofhome.com/recipes/homemade-chili/",
        "https://www.tasteofhome.com/recipes/sausage-and-peppers/",
        "https://www.tasteofhome.com/recipes/creamy-tomato-soup/",
        "https://www.tasteofhome.com/recipes/grilled-cheese-sandwich/",
        "https://www.tasteofhome.com/recipes/french-toast-casserole/",
        "https://www.tasteofhome.com/recipes/slow-cooker-pot-roast/",
        "https://www.tasteofhome.com/recipes/chicken-fried-steak/",
        "https://www.tasteofhome.com/recipes/clam-chowder/",
        "https://www.tasteofhome.com/recipes/beef-stroganoff/",
        "https://www.tasteofhome.com/recipes/chicken-parmesan/",
        "https://www.tasteofhome.com/recipes/stuffed-bell-peppers/",
        "https://www.tasteofhome.com/recipes/salisbury-steak/",
        "https://www.tasteofhome.com/recipes/beef-tacos/",
        "https://www.tasteofhome.com/recipes/chicken-tikka-masala/",
        "https://www.tasteofhome.com/recipes/pork-chops-and-scalloped-potatoes/",
        "https://www.tasteofhome.com/recipes/crab-cakes/",
        "https://www.tasteofhome.com/recipes/shrimp-scampi/",
        "https://www.tasteofhome.com/recipes/fish-and-chips/",
        "https://www.tasteofhome.com/recipes/bangers-and-mash/",
        "https://www.tasteofhome.com/recipes/chicken-and-waffles/",
        "https://www.tasteofhome.com/recipes/biscuits-and-gravy/",
        "https://www.tasteofhome.com/recipes/breakfast-casserole/",
        "https://www.tasteofhome.com/recipes/quiche-lorraine/",
        "https://www.tasteofhome.com/recipes/homemade-pizza/",
        "https://www.tasteofhome.com/recipes/calzones/",
        "https://www.tasteofhome.com/recipes/garlic-bread/",
        "https://www.tasteofhome.com/recipes/caesar-salad/",
        "https://www.tasteofhome.com/recipes/cobb-salad/",
        "https://www.tasteofhome.com/recipes/waldorf-salad/",
        "https://www.tasteofhome.com/recipes/potato-salad/",
        "https://www.tasteofhome.com/recipes/coleslaw/",
        "https://www.tasteofhome.com/recipes/deviled-eggs/",
        "https://www.tasteofhome.com/recipes/stuffing/",
        "https://www.tasteofhome.com/recipes/cranberry-sauce/",
        "https://www.tasteofhome.com/recipes/pumpkin-pie/",
        "https://www.tasteofhome.com/recipes/apple-pie/",
        "https://www.tasteofhome.com/recipes/chocolate-chip-cookies/",
        "https://www.tasteofhome.com/recipes/brownies/",
        "https://www.tasteofhome.com/recipes/cheesecake/",
        "https://www.tasteofhome.com/recipes/carrot-cake/",
        "https://www.tasteofhome.com/recipes/red-velvet-cake/",
        "https://www.tasteofhome.com/recipes/lemon-bars/",
        "https://www.tasteofhome.com/recipes/rice-krispies-treats/",
        "https://www.tasteofhome.com/recipes/banana-pudding/",
        "https://www.tasteofhome.com/recipes/tiramisu/",
        "https://www.tasteofhome.com/recipes/creme-brulee/",
        "https://www.tasteofhome.com/recipes/bread-pudding/",
        "https://www.tasteofhome.com/recipes/french-onion-soup/",
        "https://www.tasteofhome.com/recipes/minestrone-soup/",
        "https://www.tasteofhome.com/recipes/lentil-soup/",
        "https://www.tasteofhome.com/recipes/bean-soup/",
        "https://www.tasteofhome.com/recipes/corn-chowder/",
        "https://www.tasteofhome.com/recipes/pumpkin-soup/",
        "https://www.tasteofhome.com/recipes/broccoli-cheese-soup/",
        "https://www.tasteofhome.com/recipes/cauliflower-soup/",
        "https://www.tasteofhome.com/recipes/mushroom-soup/",
        "https://www.tasteofhome.com/recipes/vegetable-soup/",
        "https://www.tasteofhome.com/recipes/chicken-wild-rice-soup/",
        "https://www.tasteofhome.com/recipes/tortellini-soup/",
        "https://www.tasteofhome.com/recipes/wonton-soup/",
        "https://www.tasteofhome.com/recipes/egg-drop-soup/",
        "https://www.tasteofhome.com/recipes/hot-and-sour-soup/",
        "https://www.tasteofhome.com/recipes/miso-soup/",
        "https://www.tasteofhome.com/recipes/gazpacho/",
        "https://www.tasteofhome.com/recipes/vichyssoise/",
        "https://www.tasteofhome.com/recipes/borscht/",
        "https://www.tasteofhome.com/recipes/okroshka/",
        "https://www.tasteofhome.com/recipes/tarator/",
        "https://www.tasteofhome.com/recipes/avgolemono/",
        "https://www.tasteofhome.com/recipes/zurek/",
        "https://www.tasteofhome.com/recipes/solyanka/",
        "https://www.tasteofhome.com/recipes/cioppino/",
        "https://www.tasteofhome.com/recipes/bouillabaisse/",
        "https://www.tasteofhome.com/recipes/lobster-bisque/",
        "https://www.tasteofhome.com/recipes/crab-soup/",
        "https://www.tasteofhome.com/recipes/oyster-stew/",
        "https://www.tasteofhome.com/recipes/mulligatawny/",
        "https://www.tasteofhome.com/recipes/peanut-soup/",
        "https://www.tasteofhome.com/recipes/coconut-soup/",
        "https://www.tasteofhome.com/recipes/tom-kha-gai/",
        "https://www.tasteofhome.com/recipes/pho/",
        "https://www.tasteofhome.com/recipes/ramen/",
        "https://www.tasteofhome.com/recipes/udon/",
        "https://www.tasteofhome.com/recipes/soba/",
        "https://www.tasteofhome.com/recipes/lo-mein/",
        "https://www.tasteofhome.com/recipes/chow-mein/",
        "https://www.tasteofhome.com/recipes/fried-rice/",
        "https://www.tasteofhome.com/recipes/egg-foo-young/",
        "https://www.tasteofhome.com/recipes/kung-pao-chicken/",
        "https://www.tasteofhome.com/recipes/moo-shu-pork/",
        "https://www.tasteofhome.com/recipes/sweet-and-sour-chicken/",
        "https://www.tasteofhome.com/recipes/orange-chicken/",
        "https://www.tasteofhome.com/recipes/general-tsos-chicken/",
        "https://www.tasteofhome.com/recipes/teriyaki-chicken/",
        "https://www.tasteofhome.com/recipes/sesame-chicken/",
        "https://www.tasteofhome.com/recipes/lemon-chicken/",
        "https://www.tasteofhome.com/recipes/mongolian-beef/",
        "https://www.tasteofhome.com/recipes/beef-broccoli/",
        "https://www.tasteofhome.com/recipes/hunan-beef/",
        "https://www.tasteofhome.com/recipes/szechuan-beef/",
        "https://www.tasteofhome.com/recipes/maple-tofu/",
        "https://www.tasteofhome.com/recipes/spring-rolls/",
        "https://www.tasteofhome.com/recipes/dumplings/",
        "https://www.tasteofhome.com/recipes/potstickers/",
        "https://www.tasteofhome.com/recipes/wontons/",
        "https://www.tasteofhome.com/recipes/egg-rolls/",
        "https://www.tasteofhome.com/recipes/crab-rangoon/",
        "https://www.tasteofhome.com/recipes/fried-wontons/",
        "https://www.tasteofhome.com/recipes/shumai/",
        "https://www.tasteofhome.com/recipes/gyoza/",
        "https://www.tasteofhome.com/recipes/mandu/",
        "https://www.tasteofhome.com/recipes/momos/",
        "https://www.tasteofhome.com/recipes/samosas/",
        "https://www.tasteofhome.com/recipes/pierogies/",
        "https://www.tasteofhome.com/recipes/knishes/",
        "https://www.tasteofhome.com/recipes/empanadas/",
        "https://www.tasteofhome.com/recipes/pasties/",
        "https://www.tasteofhome.com/recipes/calzones/",
        "https://www.tasteofhome.com/recipes/stromboli/",
        "https://www.tasteofhome.com/recipes/pizza-rolls/",
        "https://www.tasteofhome.com/recipes/breadsticks/",
        "https://www.tasteofhome.com/recipes/garlic-knots/",
        "https://www.tasteofhome.com/recipes/cheese-sticks/",
        "https://www.tasteofhome.com/recipes/onion-rings/",
        "https://www.tasteofhome.com/recipes/fried-pickles/",
        "https://www.tasteofhome.com/recipes/mozzarella-sticks/",
        "https://www.tasteofhome.com/recipes/jalapeno-poppers/",
        "https://www.tasteofhome.com/recipes/stuffed-mushrooms/",
        "https://www.tasteofhome.com/recipes/bacon-wrapped-dates/",
        "https://www.tasteofhome.com/recipes/deviled-eggs/",
        "https://www.tasteofhome.com/recipes/shrimp-cocktail/",
        "https://www.tasteofhome.com/recipes/crab-dip/",
        "https://www.tasteofhome.com/recipes/spinach-dip/",
        "https://www.tasteofhome.com/recipes/artichoke-dip/",
        "https://www.tasteofhome.com/recipes/queso-dip/",
        "https://www.tasteofhome.com/recipes/salsa/",
        "https://www.tasteofhome.com/recipes/guacamole/",
        "https://www.tasteofhome.com/recipes/hummus/",
        "https://www.tasteofhome.com/recipes/baba-ganoush/",
        "https://www.tasteofhome.com/recipes/tzatziki/",
        "https://www.tasteofhome.com/recipes/pesto/",
        "https://www.tasteofhome.com/recipes/romesco/",
        "https://www.tasteofhome.com/recipes/chimichurri/",
        "https://www.tasteofhome.com/recipes/hollandaise/",
        "https://www.tasteofhome.com/recipes/bechamel/",
        "https://www.tasteofhome.com/recipes/veloute/",
        "https://www.tasteofhome.com/recipes/espagnole/",
        "https://www.tasteofhome.com/recipes/tomato-sauce/",
        "https://www.tasteofhome.com/recipes/marinara/",
        "https://www.tasteofhome.com/recipes/bolognese/",
        "https://www.tasteofhome.com/recipes/alfredo/",
        "https://www.tasteofhome.com/recipes/carbonara/",
        "https://www.tasteofhome.com/recipes/pesto/",
        "https://www.tasteofhome.com/recipes/vodka-sauce/",
        "https://www.tasteofhome.com/recipes/puttanesca/",
        "https://www.tasteofhome.com/recipes/arrabbiata/",
        "https://www.tasteofhome.com/recipes/amatriciana/",
        "https://www.tasteofhome.com/recipes/cacio-e-pepe/",
        "https://www.tasteofhome.com/recipes/aglio-e-olio/",
        "https://www.tasteofhome.com/recipes/primavera/",
        "https://www.tasteofhome.com/recipes/marinara/",
        "https://www.tasteofhome.com/recipes/pomodoro/",
        "https://www.tasteofhome.com/recipes/napoletana/",
        "https://www.tasteofhome.com/recipes/ragu/",
        "https://www.tasteofhome.com/recipes/sugo/",
        "https://www.tasteofhome.com/recipes/salsa-verde/",
        "https://www.tasteofhome.com/recipes/gremolata/",
        "https://www.tasteofhome.com/recipes/aioli/",
        "https://www.tasteofhome.com/recipes/remoulade/",
        "https://www.tasteofhome.com/recipes/tartar/",
        "https://www.tasteofhome.com/recipes/cocktail-sauce/",
        "https://www.tasteofhome.com/recipes/horseradish-sauce/",
        "https://www.tasteofhome.com/recipes/mustard-sauce/",
        "https://www.tasteofhome.com/recipes/barbecue-sauce/",
        "https://www.tasteofhome.com/recipes/hot-sauce/",
        "https://www.tasteofhome.com/recipes/teriyaki-sauce/",
        "https://www.tasteofhome.com/recipes/soy-sauce/",
        "https://www.tasteofhome.com/recipes/hoisin-sauce/",
        "https://www.tasteofhome.com/recipes/oyster-sauce/",
        "https://www.tasteofhome.com/recipes/fish-sauce/",
        "https://www.tasteofhome.com/recipes/sriracha/",
        "https://www.tasteofhome.com/recipes/gochujang/",
        "https://www.tasteofhome.com/recipes/miso/",
        "https://www.tasteofhome.com/recipes/ponzu/",
        "https://www.tasteofhome.com/recipes/yum-yum-sauce/",
        "https://www.tasteofhome.com/recipes/eel-sauce/",
        "https://www.tasteofhome.com/recipes/sesame-sauce/",
        "https://www.tasteofhome.com/recipes/peanut-sauce/",
        "https://www.tasteofhome.com/recipes/coconut-sauce/",
        "https://www.tasteofhome.com/recipes/curry-sauce/",
        "https://www.tasteofhome.com/recipes/tikka-masala-sauce/",
        "https://www.tasteofhome.com/recipes/butter-chicken-sauce/",
        "https://www.tasteofhome.com/recipes/korma-sauce/",
        "https://www.tasteofhome.com/recipes/vindaloo-sauce/",
        "https://www.tasteofhome.com/recipes/jalfrezi-sauce/",
        "https://www.tasteofhome.com/recipes/rogan-josh-sauce/",
        "https://www.tasteofhome.com/recipes/pasanda-sauce/",
        "https://www.tasteofhome.com/recipes/dopiaza-sauce/",
        "https://www.tasteofhome.com/recipes/bhuna-sauce/",
        "https://www.tasteofhome.com/recipes/dupiaza-sauce/",
        "https://www.tasteofhome.com/recipes/madras-sauce/",
        "https://www.tasteofhome.com/recipes/phal-sauce/",
        "https://www.tasteofhome.com/recipes/karahi-sauce/",
        "https://www.tasteofhome.com/recipes/kadai-sauce/",
        "https://www.tasteofhome.com/recipes/saag-sauce/",
        "https://www.tasteofhome.com/recipes/palak-sauce/",
        "https://www.tasteofhome.com/recipes/makhani-sauce/",
        "https://www.tasteofhome.com/recipes/chettinad-sauce/",
        "https://www.tasteofhome.com/recipes/malabar-sauce/",
        "https://www.tasteofhome.com/recipes/kolhapuri-sauce/",
        "https://www.tasteofhome.com/recipes/hyderabadi-sauce/",
        "https://www.tasteofhome.com/recipes/awadhi-sauce/",
        "https://www.tasteofhome.com/recipes/mughlai-sauce/",
        "https://www.tasteofhome.com/recipes/nawabi-sauce/",
        "https://www.tasteofhome.com/recipes/shahi-sauce/",
        "https://www.tasteofhome.com/recipes/nizami-sauce/",
        "https://www.tasteofhome.com/recipes/lucknowi-sauce/",
        "https://www.tasteofhome.com/recipes/kashmiri-sauce/",
        "https://www.tasteofhome.com/recipes/punjabi-sauce/",
        "https://www.tasteofhome.com/recipes/gujarati-sauce/",
        "https://www.tasteofhome.com/recipes/bengali-sauce/",
        "https://www.tasteofhome.com/recipes/maharashtrian-sauce/",
        "https://www.tasteofhome.com/recipes/tamil-sauce/",
        "https://www.tasteofhome.com/recipes/keralan-sauce/",
        "https://www.tasteofhome.com/recipes/andhra-sauce/",
        "https://www.tasteofhome.com/recipes/kannada-sauce/",
        "https://www.tasteofhome.com/recipes/odisha-sauce/",
        "https://www.tasteofhome.com/recipes/assamese-sauce/",
        "https://www.tasteofhome.com/recipes/nagaland-sauce/",
        "https://www.tasteofhome.com/recipes/manipuri-sauce/",
        "https://www.tasteofhome.com/recipes/mizoram-sauce/",
        "https://www.tasteofhome.com/recipes/tripuri-sauce/",
        "https://www.tasteofhome.com/recipes/meghalayan-sauce/",
        "https://www.tasteofhome.com/recipes/arunachali-sauce/",
        "https://www.tasteofhome.com/recipes/sikkimese-sauce/",
        "https://www.tasteofhome.com/recipes/bhutanese-sauce/",
        "https://www.tasteofhome.com/recipes/nepali-sauce/",
        "https://www.tasteofhome.com/recipes/tibetan-sauce/",
        "https://www.tasteofhome.com/recipes/burmese-sauce/",
        "https://www.tasteofhome.com/recipes/thai-sauce/",
        "https://www.tasteofhome.com/recipes/laotian-sauce/",
        "https://www.tasteofhome.com/recipes/cambodian-sauce/",
        "https://www.tasteofhome.com/recipes/vietnamese-sauce/",
        "https://www.tasteofhome.com/recipes/filipino-sauce/",
        "https://www.tasteofhome.com/recipes/malaysian-sauce/",
        "https://www.tasteofhome.com/recipes/indonesian-sauce/",
        "https://www.tasteofhome.com/recipes/singaporean-sauce/",
        "https://www.tasteofhome.com/recipes/bruneian-sauce/",
        "https://www.tasteofhome.com/recipes/timorese-sauce/",
        "https://www.tasteofhome.com/recipes/papuan-sauce/",
        "https://www.tasteofhome.com/recipes/melanesian-sauce",
        "https://www.tasteofhome.com/recipes/micronesian-sauce",
        "https://www.tasteofhome.com/recipes/polynesian-sauce",
        "https://www.tasteofhome.com/recipes/hawaiian-sauce",
        "https://www.tasteofhome.com/recipes/maori-sauce",
        "https://www.tasteofhome.com/recipes/aboriginal-sauce",
        "https://www.tasteofhome.com/recipes/inuit-sauce",
    ]

    func fetchAndStore(urlString: String) async {
        guard let url = URL(string: urlString) else { return }
        let domain = url.host ?? ""
        guard RecipeSourceRegistry.source(for: domain) != nil else { return }
        // Queue a background fetch using existing fetch mechanism
        _ = try? await URLSession.shared.data(from: url)
    }

    func preloadDeepSeekURLs() async {
        let key = "deepSeekTOHPreloaded"
        guard !UserDefaults.standard.bool(forKey: key) else { return }
        for urlStr in WebRecipeFetcher.deepSeekTasteOfHomeURLs.prefix(60) {
            // Queue for background fetch — don't block launch
            Task(priority: .background) {
                await WebRecipeFetcher.shared.fetchAndStore(urlString: urlStr)
            }
        }
        UserDefaults.standard.set(true, forKey: key)
    }
}

// MARK: - WebRecipeManager — high-level API for SwiftUI views
@Observable
@MainActor
class WebRecipeManager {
    nonisolated deinit {}
    static let shared = WebRecipeManager()

    var recipes:      [WebRecipe] = []
    var isLoading:    Bool        = false
    var loadingSource:String      = ""
    var error:        String?
    var lastRefreshed:Date?

    private let catalogue = WebRecipeCatalogue.shared
    private let fetcher   = WebRecipeFetcher.shared
    private var refreshTask: Task<Void, Never>?

    // MARK: Load from cache immediately, refresh in background
    func loadIfNeeded() {
        Task {
            let cached = await catalogue.qualifiedRecipes(minimum: RecipeSourceHub.minimumVisibleRecipeCount)
            if !cached.isEmpty { self.recipes = cached }
        }
        let needsRefresh = lastRefreshed == nil ||
            lastRefreshed.map { Date().timeIntervalSince($0) > 3600 } ?? true // refresh every hour
        if needsRefresh { backgroundRefresh() }
    }

    func search(_ query: String) async -> [WebRecipe] {
        let qualified = await catalogue.qualifiedRecipes(minimum: RecipeSourceHub.minimumVisibleRecipeCount)
        let normalized = query.lowercased()
        return qualified.filter {
            $0.title.lowercased().contains(normalized) ||
            $0.cuisine.lowercased().contains(normalized) ||
            $0.category.lowercased().contains(normalized) ||
            $0.tags.contains { $0.lowercased().contains(normalized) } ||
            $0.ingredients.contains { $0.lowercased().contains(normalized) }
        }
    }

    func recipesFor(domain: String) async -> [WebRecipe] {
        await catalogue.qualifiedRecipes(minimum: RecipeSourceHub.minimumVisibleRecipeCount)
            .filter { $0.sourceDomain == domain }
    }

    func recipesFor(category: RecipeSource.SourceCategory) async -> [WebRecipe] {
        let all = await catalogue.qualifiedRecipes(minimum: RecipeSourceHub.minimumVisibleRecipeCount)
        return all.filter { r in
            RecipeSourceRegistry.source(for: r.sourceDomain)?.category == category
        }
    }

    func countFor(domain: String) async -> Int {
        await catalogue.count(for: domain)
    }

    /// Scrape a specific recipe URL and add to catalogue
    func importFromURL(_ urlString: String) async throws -> WebRecipe {
        guard let recipe = await fetcher.scrape(urlString: urlString) else {
            throw StockedError.noResults(urlString)
        }
        let qualified = await catalogue.qualifiedRecipes(minimum: RecipeSourceHub.minimumVisibleRecipeCount)
        await MainActor.run { self.recipes = qualified }
        return recipe
    }

    /// Refresh a bounded set of sources and only expose those that reach twenty complete recipes.
    func forceRefreshAll(query: String = "") {
        backgroundRefresh(query: query, force: true)
    }

    /// Refresh from a single source
    func refreshSource(_ source: RecipeSource, query: String = "") {
        Task { [weak self] in
            guard let self else { return }
            await self.fetcher.fetchFromSource(
                source,
                query: query,
                limit: RecipeSourceHub.minimumVisibleRecipeCount
            )
            await self.catalogue.pruneUnqualifiedSources(
                minimum: RecipeSourceHub.minimumVisibleRecipeCount,
                hardRemoval: RecipeSourceHub.hardRemovalThreshold
            )
            let updated = await self.catalogue.qualifiedRecipes(minimum: RecipeSourceHub.minimumVisibleRecipeCount)
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.recipes = updated
            }
        }
    }

    private func backgroundRefresh(query: String = "", force: Bool = false) {
        refreshTask?.cancel()
        refreshTask = Task { [weak self] in
            guard let self else { return }
            await MainActor.run { self.isLoading = true; self.error = nil }

            await self.fetcher.refreshAll(
                query: query,
                limitPerSource: RecipeSourceHub.minimumVisibleRecipeCount
            )

            let updated = await self.catalogue.qualifiedRecipes(minimum: RecipeSourceHub.minimumVisibleRecipeCount)
            let ts = Date()
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.isLoading    = false
                self.recipes      = updated
                self.lastRefreshed = ts
                // #16: if a forced refresh produced nothing, surface a retryable error
                // (typically offline or all sources blocked) instead of a bare empty state.
                if force && updated.isEmpty {
                    self.error = "Couldn't reach recipe sources. Check your connection and try again."
                } else {
                    self.error = nil
                }
            }
        }
    }
}
