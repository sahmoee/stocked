// StepIngredientCaptions.swift — "2 cups flour · 1 tsp salt" captions shown UNDER a cooking step.
//
// The step text and anything spoken aloud are never rewritten. A caption is produced only when the
// match is unambiguous: the ingredient's whole name appears as a word-bounded phrase in the step,
// exactly one ingredient line carries that name, it has an amount, and no longer matched name
// contains it ("butter" is dropped when "peanut butter" also matches). Otherwise: no caption.
import Foundation

nonisolated enum StepIngredientCaptions {
    static let maxCaptions = 4

    /// `scaledIngredients` are the display strings already scaled for the chosen servings.
    static func captions(for step: String, scaledIngredients: [String]) -> [String] {
        let text = normalize(step)
        guard !text.isEmpty, !scaledIngredients.isEmpty else { return [] }

        struct Entry { let display: String; let name: String; let hasAmount: Bool }
        let entries: [Entry] = scaledIngredients.compactMap { raw in
            let m = MeasureParser.parse(raw)
            let name = normalize(m.name)
            guard !name.isEmpty else { return nil }
            return Entry(display: raw.trimmingCharacters(in: .whitespacesAndNewlines), name: name, hasAmount: m.hasAmount)
        }
        // Ambiguity: the same ingredient listed more than once (split use) => never caption it.
        var counts: [String: Int] = [:]
        for e in entries { counts[e.name, default: 0] += 1 }

        var matched = entries.filter { counts[$0.name] == 1 && containsPhrase(text, $0.name) }
        // A shorter name wholly inside another matched name loses to the longer one.
        matched = matched.filter { a in
            !matched.contains { b in b.name != a.name && b.name.count > a.name.count && containsPhrase(b.name, a.name) }
        }
        return matched.filter(\.hasAmount).prefix(maxCaptions).map(\.display)
    }

    private static func normalize(_ s: String) -> String {
        s.lowercased().folding(options: .diacriticInsensitive, locale: nil)
            .map { $0.isLetter || $0.isNumber ? $0 : " " }
            .reduce(into: "") { $0.append($1) }
            .split(separator: " ").joined(separator: " ")
    }

    /// Word-bounded phrase test with a tolerated plural "s"/"es" on the last word.
    private static func containsPhrase(_ haystack: String, _ phrase: String) -> Bool {
        let h = " " + haystack + " "
        for suffix in ["", "s", "es"] where h.contains(" " + phrase + suffix + " ") { return true }
        return false
    }
}
