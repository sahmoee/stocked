// CookNowEngine.swift
// ─────────────────────────────────────────────────────────────────
// The single readiness-classification and recommendation brain for Cook Now.
//
// Every Cook Now entry point (dashboard metrics, Build Around Food, Match My
// Mood, Surprise Me, See All) routes through this one engine so their answers
// always agree. It is intentionally a pure value-producing service:
//
//   • It never mutates the store or inventory.
//   • It reads a snapshot of recipes + inventory + profile + session overrides
//     and returns a fully classified result.
//   • It is cheap and safe to call off the main actor, and callers cache its
//     output keyed on the store's revision counters × servings × override hash
//     (the same discipline the app already uses for stockMatchCache and the
//     Cook hub insights), so it is NOT recomputed inside SwiftUI view bodies.
//
// Readiness is classified into the seven-tier model from the Cook Now spec.
// Substitutions are considered BEFORE counting missing ingredients: a recipe
// that needs buttermilk but for which the user owns a valid in-stock swap does
// not count that ingredient as missing.
// ─────────────────────────────────────────────────────────────────

import Foundation

// MARK: - Readiness tiers

/// The seven-tier readiness classification. Order matters: `rawValue` ascends
/// from most-ready to least-ready, so tiers sort naturally.
nonisolated enum CookNowReadiness: Int, Codable, Sendable, Comparable, CaseIterable {
    /// All required ingredients are on hand in the inventory.
    case exact = 0
    /// Every gap is covered by a substitute the user already has AND has
    /// confirmed for this session (or that needs no review).
    case readyWithSwap = 1
    /// A valid in-stock substitute exists but the user must review/approve it
    /// before the recipe can be treated as ready.
    case swapNeedsReview = 2
    /// Exactly one required ingredient is unresolved after substitutions.
    case missingOne = 3
    /// Exactly two required ingredients are unresolved after substitutions.
    case missingTwo = 4
    /// Three or more required ingredients are unresolved — "More Possibilities".
    case missingMany = 5
    /// Excluded by an active safety/preference rule (allergen, etc.).
    case excluded = 6

    static func < (lhs: CookNowReadiness, rhs: CookNowReadiness) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// Whether this tier belongs in the dashboard's primary "Ready now" metric.
    /// Swaps-needing-review are surfaced but are deliberately NOT counted as
    /// exact-ready; callers decide whether to fold them into "ready with swaps".
    var isReadyNow: Bool { self == .exact || self == .readyWithSwap }

    /// Whether this tier belongs in the dashboard's "Almost ready" metric
    /// (missing only one or two unresolved items).
    var isAlmostReady: Bool { self == .missingOne || self == .missingTwo }

    /// Whether this tier belongs in "More possibilities" (missing three or more).
    var isMorePossibilities: Bool { self == .missingMany }

    /// Short, non-color status label for chips and VoiceOver.
    var statusLabel: String {
        switch self {
        case .exact:           return "Ready now"
        case .readyWithSwap:   return "Ready with a swap"
        case .swapNeedsReview: return "Review substitutions"
        case .missingOne:      return "Missing 1 item"
        case .missingTwo:      return "Missing 2 items"
        case .missingMany:     return "Needs a few more items"
        case .excluded:        return "Not a fit"
        }
    }
}

// MARK: - Per-ingredient resolution detail

/// How a single required ingredient was resolved during classification. Drives
/// the grouped readiness summary ("9 exact · 1 substitution · 1 missing") and
/// the Kitchen Check / Recipe Detail ingredient rows.
nonisolated struct IngredientResolution: Identifiable, Codable, Sendable, Equatable {
    enum Status: Codable, Sendable, Equatable {
        /// Found in inventory by name.
        case inStock
        /// Not in stock directly, but a valid substitute is in stock and
        /// confirmed for the session (or needs no review).
        case substituted(with: String)
        /// A valid substitute is in stock but the user must review it first.
        case substituteNeedsReview(suggestion: String)
        /// Not resolvable — no stock, no in-stock substitute.
        case missing
        /// The user answered "not sure" in Kitchen Check — visible uncertainty.
        /// Counts against readiness (conservative) and blocks Kitchen Confirmed.
        case unconfirmed
        /// Optional ingredient (or a pantry item the recipe marks optional).
        case optional
    }

    var id: String { name.lowercased() }
    let name: String
    let amount: String          // human-readable display amount (already source-of-truth)
    let status: Status
    var measuredShortfall: String? = nil

    var isUnresolvedRequired: Bool {
        switch status {
        case .missing, .unconfirmed:      return true
        case .substituteNeedsReview:      return false // resolvable, just needs a tap
        case .inStock, .substituted, .optional: return false
        }
    }
}

// MARK: - Classified recipe

/// A recipe plus its full Cook Now classification. Value type, Sendable, so it
/// can be produced off-main and handed to the UI.
nonisolated struct ClassifiedRecipe: Identifiable, Codable, Sendable, Equatable {
    let recipe: UserRecipe
    let readiness: CookNowReadiness
    let resolutions: [IngredientResolution]

    /// RL-004 — required ingredient names that are reserved for planned meals.
    /// Filled after classification by `CookNowEngine.annotatingReservations`;
    /// defaulted so the classifier itself stays reservation-unaware and pure.
    /// A recipe that touches reservations is never presented as fully safe —
    /// it is "ready if plans change", and surfaces label/demote it accordingly.
    var usesReserved: [String] = []
    /// 0…1 use-soon tie-breaker (see UseUpScore). Optional so results persisted before it existed decode.
    var useUpScore: Double? = nil
    var usesReservedIngredients: Bool { !usesReserved.isEmpty }
    /// Keep genuinely ready choices distinct from incomplete and reserved meals.
    var canShowReadyWithoutPlanChanges: Bool {
        readiness.isReadyNow && !usesReservedIngredients &&
            unresolvedCount == 0 && reviewCount == 0 &&
            (exactCount > 0 || substitutionCount > 0)
    }


    var id: UUID { recipe.id }

    /// Count of required ingredients found directly in stock.
    var exactCount: Int { resolutions.filter { if case .inStock = $0.status { return true }; return false }.count }
    /// Count of required ingredients satisfied by a confirmed/needed-no-review substitute.
    var substitutionCount: Int {
        resolutions.filter { if case .substituted = $0.status { return true }; return false }.count
    }
    /// Count of substitutes still awaiting user review.
    var reviewCount: Int {
        resolutions.filter { if case .substituteNeedsReview = $0.status { return true }; return false }.count
    }
    /// Count of unresolved required ingredients (the "missing" number).
    var missingCount: Int { resolutions.filter { if case .missing = $0.status { return true }; return false }.count }
    /// Count of ingredients the user marked "not sure" — visible uncertainty.
    var unconfirmedCount: Int {
        resolutions.filter { if case .unconfirmed = $0.status { return true }; return false }.count
    }
    /// Conservative gap count used for eligibility. "Not sure" is unresolved until
    /// Kitchen Check confirms it, so it belongs in the same two-item ceiling.
    var unresolvedCount: Int { missingCount + unconfirmedCount }
    /// Eligible to appear as a Cook Now choice: ready, one substitution review away,
    /// or no more than two unresolved required ingredients after substitutions.
    var isActionableCookNowOption: Bool {
        readiness != .excluded && (readiness.isReadyNow || readiness == .swapNeedsReview
            || (unresolvedCount > 0 && unresolvedCount <= 2))
    }

    /// A real, diet-eligible candidate which has a gap or uses reserved stock.
    var isClosestCookNowOption: Bool {
        readiness != .excluded && readiness != .swapNeedsReview
            && (unresolvedCount > 0 || usesReservedIngredients)
    }

    /// The unresolved required ingredient names, for grocery + missing-item UI.
    var missingNames: [String] {
        resolutions.compactMap { if case .missing = $0.status { return $0.name }; return nil }
    }

    /// Explain known gaps separately from ingredients whose availability is uncertain.
    /// Do not turn Kitchen Check's “not sure” answer into a claim of missing stock.
    var availabilityGapsSummary: String {
        var parts: [String] = []
        if missingCount > 0 {
            let missing = resolutions.filter { $0.status == .missing }.prefix(2).map { line in
                let name = line.name.displayNormalized
                return line.measuredShortfall.map { "\(name) (\($0))" } ?? name
            }
            parts.append("Missing \(missingCount): \(missing.joined(separator: ", "))")
        }
        let uncertain = resolutions.compactMap { resolution -> String? in
            if case .unconfirmed = resolution.status { return resolution.name.displayNormalized }
            return nil
        }
        if !uncertain.isEmpty {
            parts.append("Check \(uncertain.count): \(uncertain.prefix(2).joined(separator: ", "))")
        }
        return parts.joined(separator: " · ")
    }

    /// Grouped one-line readiness summary, e.g. "9 exact · 1 substitution · 1 missing".
    /// Only non-zero groups are shown, so it stays honest and compact.
    var groupedSummary: String {
        var parts: [String] = []
        if exactCount > 0 { parts.append("\(exactCount) exact") }
        if substitutionCount > 0 { parts.append("\(substitutionCount) substitution\(substitutionCount == 1 ? "" : "s")") }
        if reviewCount > 0 { parts.append("\(reviewCount) to review") }
        if missingCount > 0 { parts.append("\(missingCount) missing") }
        if unconfirmedCount > 0 { parts.append("\(unconfirmedCount) unconfirmed") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Dashboard metrics

/// The aggregate numbers the Direction B dashboard renders. All derived from
/// real classification — never hardcoded.
nonisolated struct CookNowMetrics: Codable, Sendable, Equatable {
    // Backward-compat key keeps disk-cached Outputs readable after the 1-2 threshold tightening.
    enum CodingKeys: String, CodingKey {
        case exactReady, readyWithSwaps, almostReady, morePossibilities
        case readyWithinTwo = "readyWithinFive"
    }
    var exactReady: Int = 0            // recipes at .exact
    var readyWithSwaps: Int = 0        // recipes at .readyWithSwap
    var readyWithinTwo: Int = 0        // recipes with 1–2 unresolved after substitutions
    var almostReady: Int = 0           // diet-eligible closest matches
    var morePossibilities: Int = 0     // retained for compatibility; same 3+ population

    /// Only recipes ready without first buying, checking or unreserving anything.
    var readyNowTotal: Int { exactReady + readyWithSwaps }

    /// Breakdown line, e.g. "8 exact · 4 with substitutions". Empty when there
    /// is nothing to break down.
    var readyBreakdown: String {
        guard readyNowTotal > 0 else { return "" }
        var parts: [String] = []
        if exactReady > 0 { parts.append("\(exactReady) exact") }
        if readyWithSwaps > 0 { parts.append("\(readyWithSwaps) with substitutions") }
        return parts.joined(separator: " · ")
    }

    /// Which adaptive dashboard state to render. The dashboard changes emphasis
    /// rather than showing the same layout with zeros.
    enum Emphasis: Codable, Sendable, Equatable {
        case emptyInventory       // nothing logged at all
        case readyAndAlmost       // normal two-metric dashboard
        case almostOnly           // Ready now is zero; lead with Almost ready
        case morePossibilitiesOnly// both primary categories zero; build-toward
        case noMatches            // nothing at all after all filters
    }
}

// MARK: - Engine

/// Stateless classifier. Construct once per computation with the current
/// snapshot; it holds only precomputed lookup tables for that snapshot.
nonisolated struct CookNowEngine: Sendable {

    // Snapshot inputs
    private let recipes: [UserRecipe]
    private let allergens: [String]                // active, non-empty
    private let dislikes: [String]                 // household member dislikes/allergies, non-empty
    private let quantityInventory: [LocalInventoryItem]?
    private let confirmedSubs: Set<String>         // session-confirmed "ingredient→substitute" keys
    private let overrides: [String: IngredientOverride]  // meal-only Kitchen Check corrections

    /// A precomputed in-stock name index for fast membership.
    ///
    /// PERF (the July 2026 field export): this was an `[String]` of lowercased
    /// names, and `[String]` selects `KitchenAvailability.isPresent`'s LINEAR
    /// overload — a full fuzzy comparison against every inventory name, for
    /// every ingredient of every recipe. `classifyAll` over the Discover catalog
    /// is ~700 distinct ingredients against ~78 names, and this one line was
    /// most of the 1230 ms the process log recorded for 134 recipes.
    ///
    /// It is now a token index, built once in `init` rather than consulted per
    /// call, which skips every comparison that provably scores zero (see
    /// `KitchenAvailability.NameIndex` for why that is exact and not a
    /// heuristic). Membership was the only question ever asked of the old array,
    /// so nothing is lost by not keeping it.
    private let inStockIndex: KitchenAvailability.NameIndex

    /// - Parameters:
    ///   - recipes: the catalog to classify (typically store.cookCatalog).
    ///   - inStockNames: names of inventory items considered available.
    ///   - allergens: active allergen words to exclude on (empty disables).
    ///   - dislikes: household dislike/allergy words to exclude on (empty disables).
    ///   - confirmedSubstitutions: set of "ingredient::substitute" keys the user
    ///     approved for this session (see `substitutionKey`).
    init(recipes: [UserRecipe],
         inStockNames: [String],
         allergens: [String] = [],
         dislikes: [String] = [],
         confirmedSubstitutions: Set<String> = [],
         overrides: [String: IngredientOverride] = [:],
         quantityInventory: [LocalInventoryItem]? = nil) {
        self.recipes = recipes
        let rules = DietaryGuard.Rules(allergens: allergens, dislikes: dislikes)
        func safeStockName(_ name: String) -> Bool {
            !DietaryGuard.isExcluded(ingredientLines: [name], rules: rules)
        }
        let now = Date()
        let safeInventory = quantityInventory.map { inventory in
            KitchenAvailability.availableItems(in: inventory).filter {
                $0.quantity > 0 && ($0.expirationDate.map { $0 >= now } ?? true) && safeStockName($0.name)
            }
        }
        let safeNames = safeInventory?.map(\.name) ?? inStockNames.filter(safeStockName)
        self.inStockIndex = KitchenAvailability.index(for: Set(safeNames.map(Self.ingredientKey)))
        self.allergens = rules.allergens
        self.dislikes = rules.dislikes
        self.quantityInventory = safeInventory
        self.confirmedSubs = confirmedSubstitutions
        self.overrides = overrides
    }

    // MARK: Name matching
    //
    // WAS: a private byte-identical copy of GuestDataStore's `looseMatch` —
    // two-way substring containment with a `count > 2` guard. That is why this
    // engine over-reported readiness ("oil" satisfied "olive oil", "garlic"
    // satisfied "garlic powder") while the Recipes tab, which used the stricter
    // FoodNameMatcher score, under-reported it on comparable recipes.
    //
    // NOW: one shared rule. See KitchenAvailability.

    private static func looseMatch(_ a: String, _ b: String) -> Bool {
        KitchenAvailability.nameMatches(a, b)
    }

    private func nameInStock(_ ingredient: String) -> Bool {
        KitchenAvailability.isPresent(ingredient, in: inStockIndex)
    }

    /// Stable key for a confirmed substitution decision.
    static func substitutionKey(ingredient: String, substitute: String) -> String {
        "\(ingredient.lowercased().trimmingCharacters(in: .whitespaces))::\(substitute.lowercased().trimmingCharacters(in: .whitespaces))"
    }

    private static func ingredientKey(_ name: String) -> String {
        name.lowercased().trimmingCharacters(in: .whitespaces)
    }

    // MARK: Substitute resolution

    /// The engine cannot reach the store's `inStockSubstitutes`, so it accepts a
    /// resolver closure that returns in-stock substitute names for an ingredient.
    /// Callers pass `store.inStockSubstitutes(for:)`. This keeps the substitution
    /// source of truth in the store/database and avoids duplication.
    typealias SubstituteResolver = @Sendable (String) -> [String]

    // MARK: Exclusion

    // WAS: substring matching on ingredient names only, which disagreed with
    // Discover's `allergenHits` (whole-phrase) and with Surprise Me's own
    // hardcoded category list. NOW: one rule for every surface, and the most
    // cautious of the three — see DietaryGuard.
    private func isExcluded(_ recipe: UserRecipe) -> Bool {
        DietaryGuard.isExcluded(
            ingredientLines: recipe.ingredients.map {
                [$0.name, $0.amount, $0.prep, $0.notes].compactMap { $0 }.joined(separator: " ")
            },
            title: recipe.title,
            rules: DietaryGuard.Rules(allergens: allergens, dislikes: dislikes)
        )
    }

    // MARK: Classify one recipe

    /// Classify a single recipe against the snapshot. `resolveSubstitutes`
    /// supplies in-stock substitutes for an ingredient name.
    func classify(_ recipe: UserRecipe, resolveSubstitutes: SubstituteResolver) -> ClassifiedRecipe {
        // Excluded recipes short-circuit — they never appear in readiness metrics.
        if isExcluded(recipe) {
            let res = recipe.ingredients.map { ing in
                IngredientResolution(name: ing.name, amount: ing.amount,
                                     status: ing.isOptional ? .optional : .missing)
            }
            return ClassifiedRecipe(recipe: recipe, readiness: .excluded, resolutions: res)
        }

        let rules = DietaryGuard.Rules(allergens: allergens, dislikes: dislikes)
        var resolutions: [IngredientResolution] = []
        resolutions.reserveCapacity(recipe.ingredients.count)

        for ing in recipe.ingredients {
            if ing.isOptional {
                resolutions.append(.init(name: ing.name, amount: ing.amount, status: .optional))
                continue
            }
            // Meal-only Kitchen Check corrections win over the logged inventory:
            // "I have this" resolves it, "I'm out"/"not enough" removes the direct
            // stock claim (substitutes below may still apply), "not sure" surfaces
            // as visible uncertainty and conservatively counts against readiness.
            let ov = overrides[Self.ingredientKey(ing.name)]
            switch ov {
            case .haveIt, .enough:
                resolutions.append(.init(name: ing.name, amount: ing.amount, status: .inStock))
                continue
            case .notSure:
                resolutions.append(.init(name: ing.name, amount: ing.amount, status: .unconfirmed))
                continue
            case .out, .notEnough, nil:
                break   // fall through — substitutes may still resolve it
            }
            if ov == nil, nameInStock(ing.name) {
                resolutions.append(.init(name: ing.name, amount: ing.amount, status: .inStock))
                continue
            }
            // Not directly in stock — look for an in-stock substitute.
            let subs = resolveSubstitutes(ing.name)
            if let sub = subs.first(where: {
                nameInStock($0) && !DietaryGuard.isExcluded(ingredientLines: [$0], rules: rules)
            }) {
                let key = Self.substitutionKey(ingredient: ing.name, substitute: sub)
                if confirmedSubs.contains(key) {
                    resolutions.append(.init(name: ing.name, amount: ing.amount, status: .substituted(with: sub)))
                } else {
                    resolutions.append(.init(name: ing.name, amount: ing.amount, status: .substituteNeedsReview(suggestion: sub)))
                }
                continue
            }
            resolutions.append(.init(name: ing.name, amount: ing.amount, status: .missing))
        }

        if let inventory = quantityInventory {
            // Reuse Finder's per-recipe pool so repeated lines can't spend the
            // same inventory twice. Explicit meal-only confirmations still win.
            let directIndices = resolutions.indices.filter { index in
                guard resolutions[index].status == .inStock else { return false }
                let key = Self.ingredientKey(resolutions[index].name)
                return overrides[key] == nil
            }
            if !directIndices.isEmpty {
                let lines = FinderData.quantityLines(directIndices.map { recipe.ingredients[$0] }, inventory: inventory)
                for (index, match) in zip(directIndices, lines) {
                    let row = resolutions[index]
                    switch match.line {
                    case .covered:
                        break
                    case .verifyQuantity:
                        resolutions[index] = .init(name: row.name, amount: row.amount, status: .unconfirmed)
                    case .missingUnmeasured:
                        resolutions[index] = .init(name: row.name, amount: row.amount, status: .missing)
                    case let .shortfall(family, amount):
                        let unit = family == "weight" ? "g" : family == "volume" ? "mL" : ""
                        let rounded = (amount * 100).rounded(.up) / 100
                        let display = unit.isEmpty ? rounded.clean : "\(rounded.clean) \(unit)"
                        resolutions[index] = .init(name: row.name, amount: row.amount, status: .missing,
                                                   measuredShortfall: display)
                    }
                }
            }
        }
        let readiness = tier(for: resolutions)
        return ClassifiedRecipe(recipe: recipe, readiness: readiness, resolutions: resolutions)
    }

    private func tier(for resolutions: [IngredientResolution]) -> CookNowReadiness {
        var missing = 0
        var review = 0
        var substituted = 0
        for r in resolutions {
            switch r.status {
            case .missing, .unconfirmed:  missing += 1
            case .substituteNeedsReview:  review += 1
            case .substituted:            substituted += 1
            case .inStock, .optional:     break
            }
        }
        if missing == 0 {
            if review > 0 { return .swapNeedsReview }
            if substituted > 0 { return .readyWithSwap }
            return .exact
        }
        if missing == 1 { return .missingOne }
        if missing == 2 { return .missingTwo }
        return .missingMany
    }

    // MARK: Classify the whole catalog

    /// Classify every recipe in the snapshot. Excluded recipes are included in
    /// the returned array (tier `.excluded`) so callers can filter as needed;
    /// they never contribute to metrics.
    func classifyAll(resolveSubstitutes: SubstituteResolver) -> [ClassifiedRecipe] {
        recipes.map { classify($0, resolveSubstitutes: resolveSubstitutes) }
    }

    // MARK: Reservation annotation (RL-004)

    /// Stamp each classified recipe with the reserved ingredients it uses.
    /// Pure pass over already-classified results: readiness tiers are NOT
    /// changed (a reservation is a planning concern, not a stock concern) —
    /// callers use `usesReservedIngredients` to label cards and route the
    /// Cook Anyway review before cooking.
    static func annotatingReservations(_ classified: [ClassifiedRecipe],
                                       reservedNames: Set<String>) -> [ClassifiedRecipe] {
        guard !reservedNames.isEmpty else { return classified }
        return classified.map { c in
            var copy = c
            copy.usesReserved = ReservationEngine.usesReserved(
                ingredientNames: c.recipe.ingredients.filter { !$0.isOptional }.map(\.name),
                reservedNames: reservedNames)
            return copy
        }
    }

    // MARK: Metrics

    /// Aggregate dashboard metrics from a classified set.
    static func metrics(from classified: [ClassifiedRecipe]) -> CookNowMetrics {
        var m = CookNowMetrics()
        for c in classified {
            if c.canShowReadyWithoutPlanChanges {
                if c.readiness == .exact { m.exactReady += 1 }
                if c.readiness == .readyWithSwap { m.readyWithSwaps += 1 }
            }
            if c.isClosestCookNowOption {
                m.almostReady += 1
                if (1...2).contains(c.unresolvedCount) { m.readyWithinTwo += 1 }
                if c.unresolvedCount >= 3 { m.morePossibilities += 1 }
            }
        }
        return m
    }

    /// Pick the adaptive dashboard emphasis from metrics + whether inventory is empty.
    static func emphasis(for metrics: CookNowMetrics, inventoryEmpty: Bool) -> CookNowMetrics.Emphasis {
        if inventoryEmpty { return .emptyInventory }
        if metrics.readyNowTotal > 0 { return .readyAndAlmost }
        if metrics.almostReady > 0 { return .almostOnly }
        if metrics.morePossibilities > 0 { return .morePossibilitiesOnly }
        return .noMatches
    }

    // MARK: Ranked lists

    /// All recipes in a tier, in the given order. Excludes `.excluded`.
    static func recipes(in classified: [ClassifiedRecipe], tier: CookNowReadiness) -> [ClassifiedRecipe] {
        classified.filter { $0.readiness == tier }
    }

    /// The recipes to surface under "More possibilities": missing three or more,
    /// sorted by fewest unresolved ingredients first.
    static func morePossibilities(in classified: [ClassifiedRecipe]) -> [ClassifiedRecipe] {
        classified.filter { $0.readiness == .missingMany && $0.unresolvedCount > 2 }
            .sorted { $0.unresolvedCount < $1.unresolvedCount }
    }
}
