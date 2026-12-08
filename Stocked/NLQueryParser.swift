// NLQueryParser.swift
// ─────────────────────────────────────────────────────────────────────
// Parses natural-language recipe queries into structured filters.
// "Something quick with chicken and no dairy" →
//   ingredients: ["chicken"], maxMinutes: 30, exclude: ["dairy","milk","cream"]
// Used by GlobalSearchView and OnlineRecipesView search.

import Foundation
import NaturalLanguage

nonisolated struct ParsedQuery: Sendable {
    var keywords:    [String] = []
    var ingredients: [String] = []
    var exclude:     [String] = []
    var maxMinutes:  Int?     = nil
    var cuisine:     String?  = nil
    var mealType:    String?  = nil   // breakfast, lunch, dinner, snack, dessert

    // Cleaned display string for the search bar
    var displayQuery: String {
        keywords.joined(separator: " ")
    }

    // Whether any filters were extracted beyond raw keywords
    var hasStructure: Bool {
        !ingredients.isEmpty || !exclude.isEmpty || maxMinutes != nil || cuisine != nil || mealType != nil
    }
}

nonisolated struct NLQueryParser {

    /// Main-actor adapter for the live knowledge base. The actual parser below receives an
    /// immutable string list, so NaturalLanguage work can remain deterministic and testable.
    @MainActor
    static func parse(_ raw: String) -> ParsedQuery {
        parse(raw, knownIngredients: StockedKnowledgeBase.shared.ingredients.map { $0.name.lowercased() })
    }

    nonisolated static func parse(_ raw: String, knownIngredients: [String]) -> ParsedQuery {
        let text = raw.trimmingCharacters(in: .whitespaces).lowercased()
        var q    = ParsedQuery()
        // Words already turned into a structured filter. They must not also become
        // required keywords: "no dairy" would otherwise both require and ban "dairy",
        // and "under 30 min" would require the literal words "under" and "min".
        var consumed = Set<String>()
        func consume(_ phrase: String) {
            phrase.components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }.forEach { consumed.insert($0) }
        }

        // ── Time constraints ────────────────────────────────────────────
        let timePatterns: [(pattern: String, minutes: Int)] = [
            ("under 15 min", 15), ("less than 15 min", 15),
            ("under 20 min", 20), ("less than 20 min", 20),
            ("under 30 min", 30), ("less than 30 min", 30), ("quick", 30), ("fast", 30),
            ("under 45 min", 45), ("under an hour", 60), ("under 1 hour", 60),
        ]
        for (pattern, mins) in timePatterns {
            if text.contains(pattern) { q.maxMinutes = min(q.maxMinutes ?? 999, mins); consume(pattern) }
        }

        // ── Exclusions ──────────────────────────────────────────────────
        let dairyWords  = ["dairy","milk","cream","butter","cheese","lactose"]
        let glutenWords = ["gluten","wheat","flour","bread"]
        let meatWords   = ["meat","chicken","beef","pork","fish","seafood","animal"]
        let nutWords    = ["nut","almond","peanut","walnut","cashew"]

        let exclusionMap: [(triggers: [String], excludes: [String])] = [
            (["no dairy","dairy free","dairy-free","lactose free"]+dairyWords.map {"no \($0)"}, dairyWords),
            (["no gluten","gluten free","gluten-free"]+glutenWords.map {"no \($0)"}, glutenWords),
            (["no meat","vegan","vegetarian","meatless","plant based","plant-based"], meatWords),
            (["no nuts","nut free","nut-free"], nutWords),
        ]
        for (triggers, excludes) in exclusionMap {
            let matched = triggers.filter { text.contains($0) }
            if !matched.isEmpty {
                q.exclude.append(contentsOf: excludes)
                matched.forEach(consume)
            }
        }

        // ── Meal types ──────────────────────────────────────────────────
        let mealTypes = ["breakfast","lunch","dinner","dessert","snack","brunch","appetizer"]
        q.mealType = mealTypes.first { text.contains($0) }
        if let meal = q.mealType { consume(meal) }

        // ── Cuisines ────────────────────────────────────────────────────
        let words = text.components(separatedBy: CharacterSet.alphanumerics.inverted).filter { !$0.isEmpty }
        var cuisineCandidates: [String] = []
        for width in stride(from: min(4, words.count), through: 1, by: -1) {
            guard words.count >= width else { continue }
            for start in 0...(words.count - width) {
                cuisineCandidates.append(words[start..<(start + width)].joined(separator: " "))
            }
        }
        for candidate in cuisineCandidates {
            let canonical = RecipeTaxonomy.canonicalCuisine(candidate)
            guard canonical != "Other" else { continue }
            q.cuisine = canonical
            consume(candidate)
            break
        }

        // ── Ingredient extraction using NaturalLanguage ─────────────────
        let tagger = NLTagger(tagSchemes: [.lexicalClass])
        tagger.string = text
        tagger.enumerateTags(in: text.startIndex..<text.endIndex,
                             unit: .word, scheme: .lexicalClass) { tag, range in
            if tag == .noun || tag == .adjective {
                let word = String(text[range])
                if knownIngredients.contains(where: { $0.contains(word) || word.contains($0) }), word.count > 2 {
                    if !q.ingredients.contains(word) { q.ingredients.append(word) }
                }
            }
            return true
        }

        // An excluded food ("no chicken") is never also a required ingredient.
        q.ingredients.removeAll { consumed.contains($0) || q.exclude.contains($0) }

        // ── Fallback keywords (remove stop words) ───────────────────────
        let stopWords = Set(["something","anything","make","cook","with","and","or","for",
                             "the","a","an","some","any","what","can","i","want","need",
                             "quick","fast","easy","simple","no","not","without","free"])
        q.keywords = text.components(separatedBy: .whitespacesAndNewlines)
            .map { $0.trimmingCharacters(in: CharacterSet.alphanumerics.inverted) }
            .filter { !$0.isEmpty && !stopWords.contains($0) && !consumed.contains($0) && $0.count > 2 }

        return q
    }

    // Apply filters to a recipe entry
    static func matches(_ entry: RecipeDatabaseEntry, query: ParsedQuery) -> Bool {
        // Exclude filter
        let allText = ([entry.title, entry.category, entry.cuisine] + entry.ingredients)
            .joined(separator: " ").lowercased()
        for excl in query.exclude {
            if allText.contains(excl) { return false }
        }
        // Time filter
        if let maxMins = query.maxMinutes {
            let mins = extractMinutes(entry.cookTime) ?? extractMinutes(entry.totalTime) ?? 999
            if mins > maxMins { return false }
        }
        // Cuisine filter
        if let cuisine = query.cuisine?.lowercased() {
            // canonicalCuisine returns display case ("Italian"); compare lowercased.
            if !entry.cuisine.lowercased().contains(cuisine) &&
               !entry.category.lowercased().contains(cuisine) &&
               !entry.tags.contains(where: { $0.lowercased().contains(cuisine) }) { return false }
        }
        // Meal type
        if let meal = query.mealType {
            if !allText.contains(meal) { return false }
        }
        // Keyword match
        for kw in query.keywords {
            if !allText.contains(kw) { return false }
        }
        // Ingredient match
        let matched = query.ingredients.filter { ing in
            entry.ingredients.contains { $0.lowercased().contains(ing) }
        }
        if !query.ingredients.isEmpty && matched.isEmpty { return false }
        return true
    }

    private static func extractMinutes(_ s: String) -> Int? {
        let text = s.lowercased()
        var total = 0
        var found = false
        if let m = text.range(of: #"(\d+)\s*h"#, options: .regularExpression) {
            if let n = Int(text[m].filter(\.isNumber)) { total += n * 60; found = true }
        }
        if let m = text.range(of: #"(\d+)\s*m"#, options: .regularExpression) {
            if let n = Int(text[m].filter(\.isNumber)) { total += n; found = true }
        }
        return found ? total : nil
    }
}
