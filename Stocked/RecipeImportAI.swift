// RecipeImportAI.swift — Claude-assisted recipe import.
// ─────────────────────────────────────────────────────────────────────────────
// Sends raw imported recipe text to the Stocked. Worker's recipe branch (Haiku),
// which returns a clean structured recipe: properly-cased name, split
// name/amount ingredients, ordered steps, and friendly times.
//
// This is an ENHANCEMENT layer, never a hard dependency: every caller falls back
// to the existing on-device parser (JSON-LD scrape / RecipeTextParser / OCR) when
// the Worker isn't configured, the device is offline, or the response is unusable.
// The key lives only in the Worker (same one the receipt scanner uses) — never here.
// ─────────────────────────────────────────────────────────────────────────────

import Foundation
import CryptoKit
import os

/// A structured recipe returned by the Worker's Haiku recipe branch.
nonisolated struct AIRecipe: Codable, Sendable {
    nonisolated struct Ingredient: Codable, Sendable {
        let name: String
        let amount: String
        var quantity: Double? = nil
        var unit: String? = nil
        var prep: String? = nil
        var needsReview: Bool = false
    }
    var title:       String = ""
    var description: String = ""
    var cuisine:     String = ""
    var prepTime:    String = ""
    var cookTime:    String = ""
    var totalTime:   String = ""
    var servings:    String = ""
    var ingredients: [Ingredient] = []
    var steps:       [String] = []

    /// Did we get anything worth showing? Guards against an empty/garbage response.
    var isUsable: Bool { !title.isEmpty || !ingredients.isEmpty || steps.count >= 1 }
}

nonisolated enum RecipeImportAI {

    /// Whether the Worker is configured (shares the receipt Worker endpoint).
    nonisolated static var isAvailable: Bool { StockedAIPrivacy.allows(.kitchen) && StockedWorkerClient.isConfigured }

    /// Compose a raw-text blob from already-parsed form fields, for when we don't have
    /// the original page text but still want the model to clean up / re-split.
    static func composeRawText(title: String, description: String,
                               ingredients: [String], steps: [String]) -> String {
        var lines: [String] = []
        if !title.isEmpty { lines.append(title) }
        if !description.isEmpty { lines.append(description) }
        if !ingredients.isEmpty {
            lines.append("Ingredients:")
            lines.append(contentsOf: ingredients)
        }
        if !steps.isEmpty {
            lines.append("Instructions:")
            lines.append(contentsOf: steps.enumerated().map { "\($0.offset + 1). \($0.element)" })
        }
        return lines.joined(separator: "\n")
    }

    /// Send recipe text to the Worker and decode a structured recipe. Returns nil on any
    /// failure so the caller can fall back to its on-device parse.
    static func structure(rawText: String) async -> AIRecipe? {
        await productionSession.structure(rawText: rawText)
    }

    private static let productionSession = StructuringSession(suiteName: nil) { text in
        guard StockedAIPrivacy.allows(.kitchen), StockedWorkerClient.isConfigured else { return nil }
        return await callWorker(text: text)
    }

    /// Each session owns one provider and one cache domain. Separate injected
    /// contexts cannot accidentally join production work merely by matching text.
    actor StructuringSession {
        private let defaults: UserDefaults?
        private let hosted: @Sendable (String) async -> AIRecipe?
        private var requests: [String: Task<AIRecipe?, Never>] = [:]

        init(suiteName: String?, hosted: @escaping @Sendable (String) async -> AIRecipe?) {
            if let suiteName {
                defaults = UserDefaults(suiteName: suiteName)
            } else {
                defaults = .standard
            }
            self.hosted = hosted
        }

        func structure(rawText: String) async -> AIRecipe? {
            let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let defaults, trimmed.count >= 12, !Task.isCancelled else { return nil }

            // A recipe can change quantities or directions without changing the URL.
            let key = RecipeImportAI.cacheKey(for: trimmed)
            if let hit = RecipeImportAI.loadCached(key, defaults: defaults) { return hit }

            let request: Task<AIRecipe?, Never>
            if let pending = requests[key] {
                request = pending
            } else {
                // The session owns the bounded request. A viewer leaving the
                // screen does not cancel a request another viewer is awaiting.
                request = Task { await fetch(trimmed, key: key) }
                requests[key] = request
            }
            let result = await request.value
            return Task.isCancelled ? nil : result
        }

        private func fetch(_ text: String, key: String) async -> AIRecipe? {
            defer { requests[key] = nil }
            // The Worker already handles schema repair; don't retry paid work
            // here or cache a failed/malformed result.
            guard let recipe = await hosted(text), recipe.isUsable else { return nil }
            if let defaults { RecipeImportAI.saveCached(key, recipe, defaults: defaults) }
            return recipe
        }
    }

    private static func callWorker(text: String) async -> AIRecipe? {
        let responseText: String
        do {
            responseText = try await StockedWorkerClient.completionResponse(
                route: .recipeImport, payload: ["recipeText": text]
            ).text
        } catch {
            Log.app.error("RecipeImportAI: worker failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
        guard let parsed = recipe(fromText: responseText) else {
            Log.app.error("RecipeImportAI: worker returned text but it didn't parse as a recipe.")
            return nil
        }
        return parsed
    }

    // MARK: - Result cache (content and route version, bounded TTL)
    private static let cacheIndexKey = DefaultsKey.recipeImportCacheIndex
    private static let cacheCap = 80
    private static let cacheTTL: TimeInterval = 60 * 60 * 24 * 30   // 30 days

    nonisolated private struct Cached: Codable, Sendable { let recipe: AIRecipe; let savedAt: Date }

    static func cacheKey(for rawText: String) -> String {
        let route = StockedWorkerRoute.recipeImport
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        return DefaultsKey.recipeImportCacheTextPrefix + "s\(route.schemaVersion).r\(route.cacheRevision)."
            + sha(trimmed)
    }
    private static func sha(_ s: String) -> String {
        let digest = SHA256.hash(data: Data(s.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(40))
    }

    private static func loadCached(_ key: String, defaults: UserDefaults) -> AIRecipe? {
        guard let data = defaults.data(forKey: key),
              let entry = try? JSONDecoder().decode(Cached.self, from: data) else { return nil }
        guard Date().timeIntervalSince(entry.savedAt) < cacheTTL else {
            defaults.removeObject(forKey: key); return nil
        }
        return entry.recipe
    }

    private static func saveCached(_ key: String, _ recipe: AIRecipe, defaults ud: UserDefaults) {
        guard let data = try? JSONEncoder().encode(Cached(recipe: recipe, savedAt: Date())) else { return }
        ud.set(data, forKey: key)
        var index = ud.stringArray(forKey: cacheIndexKey) ?? []
        index.removeAll { $0 == key }
        index.insert(key, at: 0)
        while index.count > cacheCap { if let evict = index.popLast() { ud.removeObject(forKey: evict) } }
        ud.set(index, forKey: cacheIndexKey)
    }

    /// Worker text → AIRecipe. Parses leniently and reads the structured ingredient
    /// fields (#1/#6). The Anthropic envelope was already unwrapped by the client.
    private static func recipe(fromText text: String) -> AIRecipe? {
        guard let obj = parseLenient(text) else { return nil }

        func str(_ key: String) -> String {
            if let s = obj[key] as? String { return s.trimmingCharacters(in: .whitespacesAndNewlines) }
            if let n = obj[key] as? Int { return String(n) }
            if let d = obj[key] as? Double { return String(d) }
            return ""
        }

        var recipe = AIRecipe()
        recipe.title       = str("title")
        recipe.description = str("description")
        recipe.cuisine     = str("cuisine")
        recipe.prepTime    = str("prepTime")
        recipe.cookTime    = str("cookTime")
        recipe.totalTime   = str("totalTime")
        recipe.servings    = str("servings")

        if let ing = obj["ingredients"] as? [[String: Any]] {
            recipe.ingredients = ing.compactMap { o in
                let name = (o["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { return nil }
                let amount = (o["amount"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let qty: Double? = (o["quantity"] as? Double) ?? (o["quantity"] as? Int).map(Double.init)
                let unitRaw = (o["unit"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let unit = (unitRaw == nil || unitRaw!.isEmpty || unitRaw == "null") ? nil : unitRaw
                let prepRaw = (o["prep"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let prep = (prepRaw?.isEmpty == false && prepRaw?.lowercased() != "null") ? prepRaw : nil
                let needs = (o["needsReview"] as? Bool) ?? false
                return AIRecipe.Ingredient(name: name, amount: amount, quantity: qty,
                                           unit: unit, prep: prep, needsReview: needs)
            }
        } else if let ingStrings = obj["ingredients"] as? [String] {
            recipe.ingredients = ingStrings
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .map { AIRecipe.Ingredient(name: $0, amount: "") }
        }

        let decodedSteps = (obj["steps"] as? [String]) ?? (obj["instructions"] as? [String])
        if let decodedSteps {
            recipe.steps = decodedSteps.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        }
        return recipe.isUsable ? recipe : nil
    }

    /// Tolerant JSON parse (#4): strip code fences, then if needed isolate the outermost
    /// {…} object and drop trailing commas before a repair attempt.
    private static func parseLenient(_ text: String) -> [String: Any]? {
        try? AIResponseDecoder.jsonObject(from: text)
    }
}

// MARK: - Persistent AI ingredient repairs

/// Stores cleaned ingredient lists independently from the recipe feed. This lets an
/// imported/web recipe reopen with the repaired list immediately, even offline, without
/// calling the Worker again. Entries are capped and expire after 90 days.
actor RecipeIngredientRepairCache {
    static let shared = RecipeIngredientRepairCache()

    nonisolated private struct Entry: Codable, Sendable {
        let ingredients: [AIRecipe.Ingredient]
        let savedAt: Date
    }

    private let prefix = "stocked.recipeIngredientRepair.v1."
    private let indexKey = "stocked.recipeIngredientRepair.index.v1"
    private let ttl: TimeInterval = 60 * 60 * 24 * 90
    private let cap = 160
    private var memory: [String: Entry] = [:]

    func load(for rawKey: String) -> [AIRecipe.Ingredient]? {
        let key = storageKey(rawKey)
        if let entry = memory[key] {
            guard Date().timeIntervalSince(entry.savedAt) < ttl else {
                memory.removeValue(forKey: key)
                UserDefaults.standard.removeObject(forKey: key)
                return nil
            }
            return entry.ingredients
        }
        guard let data = UserDefaults.standard.data(forKey: key),
              let entry = try? JSONDecoder().decode(Entry.self, from: data) else { return nil }
        guard Date().timeIntervalSince(entry.savedAt) < ttl else {
            UserDefaults.standard.removeObject(forKey: key)
            return nil
        }
        memory[key] = entry
        return entry.ingredients
    }

    func store(_ ingredients: [AIRecipe.Ingredient], for rawKey: String) {
        guard !ingredients.isEmpty else { return }
        let key = storageKey(rawKey)
        let entry = Entry(ingredients: ingredients, savedAt: Date())
        memory[key] = entry
        guard let data = try? JSONEncoder().encode(entry) else { return }
        let defaults = UserDefaults.standard
        defaults.set(data, forKey: key)
        var index = defaults.stringArray(forKey: indexKey) ?? []
        index.removeAll { $0 == key }
        index.insert(key, at: 0)
        while index.count > cap {
            if let old = index.popLast() {
                memory.removeValue(forKey: old)
                defaults.removeObject(forKey: old)
            }
        }
        defaults.set(index, forKey: indexKey)
    }

    private func storageKey(_ raw: String) -> String {
        let digest = SHA256.hash(data: Data(raw.lowercased().utf8))
        let hash = digest.map { String(format: "%02x", $0) }.joined().prefix(40)
        return prefix + hash
    }
}

nonisolated extension AIRecipe.Ingredient {
    /// Clean display line used by recipe detail, grocery, and cook views.
    nonisolated var displayLine: String {
        let amountText = amount.trimmingCharacters(in: .whitespacesAndNewlines)
        let prepText = (prep ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return [amountText, name, prepText.isEmpty ? "" : prepText]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .replacingOccurrences(of: "  ", with: " ")
    }
}
