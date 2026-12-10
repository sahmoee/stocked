// PlanWeekSuggester.swift — deterministic, seedable "plan my week" selector (pure; no app types).
//
// Inputs are already filtered by the caller for dietary exclusions and reserved ingredients, so this
// file can never relax them. It writes nothing: the result is a proposal that the UI shows and,
// on confirmation, hands to PlanAheadStore as dated meals (the existing reviewed handoff).
import Foundation

nonisolated struct WeekCandidate: Sendable, Equatable {
    var recipeID: UUID
    var title: String
    var mainKey: String            // main-ingredient identity used for variety
    var unresolvedCount: Int       // missing/unsure required ingredients (0 = all in stock)
    var useUpScore: Double         // 0…1 (UseUpScore)
    var minutes: Int?              // nil = unknown (never excluded for being unknown)
}

nonisolated struct WeekSuggestion: Sendable, Equatable, Identifiable {
    var id: String { civilDate + recipeID.uuidString }
    var civilDate: String
    var recipeID: UUID
    var title: String
}

nonisolated enum PlanWeekSuggester {
    /// No repeat recipe in the week; the same main ingredient is not repeated within this many days.
    static let mainIngredientGapDays = 2
    static let maxDays = 7

    static func suggest(candidates: [WeekCandidate], dates: [String], seed: UInt64,
                        maxMinutes: Int?) -> [WeekSuggestion] {
        guard !candidates.isEmpty, !dates.isEmpty else { return [] }
        let days = Array(dates.prefix(maxDays))
        // Total order: readiness, then use-up bucket, then seeded key, then id. Same input + seed
        // always gives the same list; a different seed reshuffles only otherwise-equal recipes.
        let pool = candidates.filter { c in maxMinutes.map { m in c.minutes.map { $0 <= m } ?? true } ?? true }
        let ranked = pool.sorted { a, b in
            if a.unresolvedCount != b.unresolvedCount { return a.unresolvedCount < b.unresolvedCount }
            let ba = bucket(a.useUpScore), bb = bucket(b.useUpScore)
            if ba != bb { return ba > bb }
            let ka = key(seed, a.recipeID), kb = key(seed, b.recipeID)
            if ka != kb { return ka < kb }
            return a.recipeID.uuidString < b.recipeID.uuidString
        }
        var used = Set<UUID>()
        var recentKeys: [String] = []
        var out: [WeekSuggestion] = []
        for day in days {
            let recent = Set(recentKeys.suffix(mainIngredientGapDays))
            let pick = ranked.first { !used.contains($0.recipeID) && !recent.contains($0.mainKey) }
                ?? ranked.first { !used.contains($0.recipeID) }     // variety is a preference, not a blocker
            guard let chosen = pick else { break }
            used.insert(chosen.recipeID)
            recentKeys.append(chosen.mainKey)
            out.append(WeekSuggestion(civilDate: day, recipeID: chosen.recipeID, title: chosen.title))
        }
        return out
    }

    private static func bucket(_ score: Double) -> Int { Int((max(0, min(1, score)) * 4).rounded(.down)) }

    /// SplitMix64 over (seed, id bytes): stable across launches, unlike Swift's Hasher.
    private static func key(_ seed: UInt64, _ id: UUID) -> UInt64 {
        var x = seed
        withUnsafeBytes(of: id.uuid) { raw in
            for b in raw { x = (x ^ UInt64(b)) &* 0x100000001b3 }
        }
        x &+= 0x9E3779B97F4A7C15
        x = (x ^ (x >> 30)) &* 0xBF58476D1CE4E5B9
        x = (x ^ (x >> 27)) &* 0x94D049BB133111EB
        return x ^ (x >> 31)
    }

    private static let staples: Set<String> = ["salt", "pepper", "water", "oil", "olive oil", "sugar", "flour", "butter",
                                               "black pepper", "vegetable oil", "garlic"]

    /// Main ingredient = first required ingredient that is not a pantry staple.
    static func mainKey(requiredNames: [String]) -> String {
        let cleaned = requiredNames.map { $0.lowercased().trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        return cleaned.first { !staples.contains($0) } ?? cleaned.first ?? ""
    }

    /// "1 hr 20 min" / "45 minutes" / "90" → minutes; nil when no number is present.
    static func minutes(from text: String) -> Int? {
        let t = text.lowercased()
        var total = 0, found = false
        var number = ""
        var pending: Int?
        func flush(unit: String) {
            if let n = pending {
                total += unit.hasPrefix("h") ? n * 60 : n; found = true; pending = nil
            }
        }
        var word = ""
        for ch in t + " " {
            if ch.isNumber { if !word.isEmpty { flush(unit: word); word = "" }; number.append(ch) }
            else {
                if !number.isEmpty { pending = Int(number.prefix(4)); number = "" }
                if ch.isLetter { word.append(ch) } else if !word.isEmpty { flush(unit: word); word = "" }
            }
        }
        if let n = pending { total += n; found = true }          // bare number = minutes
        return found ? min(total, 24 * 60) : nil
    }

    /// The single eligibility rule for a saved recipe, used by the sheet at preview AND again at confirm.
    static func isEligible(isSaved: Bool, excludedByDiet: Bool, usesReservedIngredients: Bool, hasIngredients: Bool) -> Bool {
        isSaved && !excludedByDiet && !usesReservedIngredients && hasIngredients
    }

    /// Default seed for a given week + data, so reopening the same unchanged week shows the same
    /// proposal; only an explicit Shuffle (`shuffles` > 0) changes it. FNV-1a, stable across launches.
    static func defaultSeed(dates: [String], recipeFingerprints: [String], shuffles: Int) -> UInt64 {
        var x: UInt64 = 0xcbf29ce484222325
        for part in dates + recipeFingerprints.sorted() {
            for b in part.utf8 { x = (x ^ UInt64(b)) &* 0x100000001b3 }
            x = (x ^ 0xff) &* 0x100000001b3
        }
        return x &+ UInt64(max(0, shuffles)) &* 0x9E3779B97F4A7C15
    }

    /// Confirm-time check against freshly recomputed inputs: every proposed recipe must still be
    /// eligible (diet, reservations, still saved and unchanged) and every proposed date still open.
    static func stillValid(_ proposed: [WeekSuggestion], freshCandidates: [WeekCandidate], freshOpenDates: [String],
                           previewFingerprints: [UUID: String], freshFingerprints: [UUID: String]) -> Bool {
        let eligible = Set(freshCandidates.map(\.recipeID)), open = Set(freshOpenDates)
        return proposed.allSatisfy { p in
            eligible.contains(p.recipeID) && open.contains(p.civilDate)
                && previewFingerprints[p.recipeID] != nil && previewFingerprints[p.recipeID] == freshFingerprints[p.recipeID]
        }
    }
}
