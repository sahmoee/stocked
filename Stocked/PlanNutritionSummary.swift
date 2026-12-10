// PlanNutritionSummary.swift — plan-level nutrition as KNOWN subtotals with explicit coverage.
// Not a diary and not a target: unknown ingredients are never counted as zero and are reported
// as incomplete coverage. Each meal contributes ONE serving (its ingredient totals ÷ its planned
// servings), so a day/week figure reads "one serving of each planned meal".
import Foundation

nonisolated struct MacroTotals: Sendable, Equatable {
    var calories = 0.0, protein = 0.0, carbs = 0.0, fat = 0.0
    static func + (a: MacroTotals, b: MacroTotals) -> MacroTotals {
        MacroTotals(calories: a.calories + b.calories, protein: a.protein + b.protein,
                    carbs: a.carbs + b.carbs, fat: a.fat + b.fat)
    }
}

nonisolated struct PlanNutritionMeal: Sendable, Equatable {
    var dayIndex: Int
    var title: String
    var servings: Int
    var ingredients: [String]
}

nonisolated struct NutritionSubtotal: Sendable, Equatable {
    var known = MacroTotals()          // per-serving known subtotal
    var matchedIngredients = 0
    var totalIngredients = 0
    /// True only when every ingredient line had known nutrition (and there was at least one).
    var isComplete: Bool { totalIngredients > 0 && matchedIngredients == totalIngredients }
    var coverageText: String { "\(matchedIngredients) of \(totalIngredients) ingredients known" }
    static func + (a: NutritionSubtotal, b: NutritionSubtotal) -> NutritionSubtotal {
        NutritionSubtotal(known: a.known + b.known, matchedIngredients: a.matchedIngredients + b.matchedIngredients,
                          totalIngredients: a.totalIngredients + b.totalIngredients)
    }
}

nonisolated struct PlanNutritionResult: Sendable, Equatable {
    var perDay: [Int: NutritionSubtotal] = [:]
    var week = NutritionSubtotal()
}

nonisolated enum PlanNutritionSummary {
    static func summarize(meals: [PlanNutritionMeal], lookup: (String) -> MacroTotals?) -> PlanNutritionResult {
        var result = PlanNutritionResult()
        for meal in meals {
            let lines = meal.ingredients.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !lines.isEmpty else { continue }
            var sub = NutritionSubtotal()
            sub.totalIngredients = lines.count
            let divisor = Double(max(1, meal.servings))
            for line in lines {
                guard let m = lookup(line), m.calories.isFinite, m.protein.isFinite, m.carbs.isFinite, m.fat.isFinite else { continue }
                sub.matchedIngredients += 1
                sub.known = sub.known + MacroTotals(calories: m.calories / divisor, protein: m.protein / divisor,
                                                    carbs: m.carbs / divisor, fat: m.fat / divisor)
            }
            result.perDay[meal.dayIndex] = (result.perDay[meal.dayIndex] ?? NutritionSubtotal()) + sub
            result.week = result.week + sub
        }
        return result
    }
}

/// What a database lookup returns: macros for ONE serving described by `servingSize`
/// (for example "1 cup (240ml)", "2 large eggs (100g)", "100g"). The figures are NOT per ingredient line.
nonisolated struct ServingMacros: Sendable, Equatable {
    var servingSize: String
    var macros: MacroTotals
}

/// Turns one ingredient line ("2 cups milk") into macros for the NEEDED amount. The lookup's serving is
/// only ever a unit of measure to scale from: the needed amount is parsed from the line, converted into the
/// serving's unit when (and only when) they are the same kind of unit, and scaled. No density is guessed:
/// cups never become grams, counts never become grams. Anything unsupported is unknown (nil), never zero
/// and never "one serving".
nonisolated enum IngredientNutrition {
    static func macros(for raw: String, lookup: (String) -> ServingMacros?) -> MacroTotals? {
        let need = MeasureParser.parse(raw)
        guard let amount = need.amount, amount.isFinite, amount > 0, amount < 1_000_000 else { return nil }
        let words = need.name.lowercased().split(separator: " ").map(String.init)
        guard !words.isEmpty else { return nil }
        // Longest name first, then progressively shorter tails ("fresh chopped spinach" → "spinach").
        for start in words.indices {
            let candidate = words[start...].joined(separator: " ")
            if let hit = lookup(candidate), let factor = scale(amount: amount, unit: need.unit, serving: hit.servingSize) {
                let m = hit.macros
                guard factor.isFinite, factor > 0, [m.calories, m.protein, m.carbs, m.fat].allSatisfy({ $0.isFinite }) else { return nil }
                return MacroTotals(calories: m.calories * factor, protein: m.protein * factor,
                                   carbs: m.carbs * factor, fat: m.fat * factor)
            }
        }
        return nil
    }

    /// Multiplier from one serving to the needed amount, or nil when the units are not convertible.
    static func scale(amount: Double, unit: String, serving: String) -> Double? {
        // Prefer the serving measure written in the same unit as the need (no conversion at all).
        let measures = servingMeasures(serving).sorted { ($0.1 == unit ? 0 : 1) < ($1.1 == unit ? 0 : 1) }
        for (sAmount, sUnit) in measures where sAmount > 0 {
            let needFamily = unit.isEmpty ? MeasureFamily.count : MeasureParser.family(of: unit)
            let servFamily = sUnit.isEmpty ? MeasureFamily.count : MeasureParser.family(of: sUnit)
            guard needFamily == servFamily else { continue }
            if needFamily == .count {
                guard unit == sUnit else { continue }                      // same counted thing: "" with "" or clove with clove
                return amount / sAmount
            }
            if let converted = MeasureParser.convert(amount, from: unit, to: sUnit) { return converted / sAmount }
        }
        return nil
    }

    /// "1 cup (240ml)" → [(1, cup), (240, ml)]; "100g" → [(100, g)]; "2 large eggs (100g)" → [(2, ""), (100, g)].
    static func servingMeasures(_ text: String) -> [(Double, String)] {
        var out: [(Double, String)] = []
        let t = text.lowercased()
        let head = t.split(separator: "(", maxSplits: 1).first.map(String.init) ?? t
        let m = MeasureParser.parse(head.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "dry", with: ""))
        if let a = m.amount, a > 0 { out.append((a, m.unit)) }
        else if let g = glued(head) { out.append(g) }
        if let open = t.firstIndex(of: "("), let close = t[open...].firstIndex(of: ")") {
            let inner = String(t[t.index(after: open)..<close])
            if let g = glued(inner) { out.append(g) }
        }
        return out
    }

    /// "113g" / "240 ml" → amount + canonical unit (units must be known to the parser).
    private static func glued(_ s: String) -> (Double, String)? {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        let digits = trimmed.prefix { $0.isNumber || $0 == "." }
        guard !digits.isEmpty, let value = Double(digits) else { return nil }
        let unit = MeasureParser.canonicalUnit(String(trimmed.dropFirst(digits.count)).trimmingCharacters(in: .whitespaces))
        return unit.isEmpty ? nil : (value, unit)
    }
}
