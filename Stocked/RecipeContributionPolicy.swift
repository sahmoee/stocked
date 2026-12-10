import Foundation

/// Contributions remain disabled for shipping until the reviewed backend is enabled.
nonisolated enum RecipeContributionPolicy {
    struct Payload: Encodable, Sendable {
        struct Consent: Encodable, Sendable {
            let shareWithEveryone = true
            let rightsConfirmed = true
        }
        struct Recipe: Encodable, Sendable {
            let title: String
            let ingredients: [String]
            let instructions: [String]
            let servings: Int?
        }
        let schemaVersion = 1
        let consent = Consent()
        let recipe: Recipe
    }

    static func makeDraft(title: String, ingredients: [String], steps: [String], servings: Int?,
                          explicitIntent: Bool, recipeRights: Bool, agreementAccepted: Bool,
                          featureEnabled: Bool) -> Payload? {
        guard canPrepareDraft(title: title, ingredients: ingredients, steps: steps,
            explicitIntent: explicitIntent, recipeRights: recipeRights,
            agreementAccepted: agreementAccepted, featureEnabled: featureEnabled) else { return nil }
        func trimmed(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
        let lines = ingredients.map(trimmed).filter { !$0.isEmpty }
        let instructions = steps.map(trimmed).filter { !$0.isEmpty }
        let cleanTitle = trimmed(title)
        func valid(_ value: String, max: Int) -> Bool {
            value.utf16.count <= max && !value.unicodeScalars.contains {
                $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
            }
        }
        guard valid(cleanTitle, max: 140), lines.count <= 80, lines.allSatisfy({ valid($0, max: 240) }),
              instructions.count <= 60, instructions.allSatisfy({ valid($0, max: 1200) }),
              servings.map({ (1...100).contains($0) }) ?? true else { return nil }
        return Payload(recipe: .init(title: cleanTitle, ingredients: lines, instructions: instructions, servings: servings))
    }

    struct LinkedPayload: Encodable, Sendable {
        struct Consent: Encodable, Sendable { let shareWithEveryone = true }
        let schemaVersion = 1
        let contentMode = "linked"
        let consent = Consent()
        let sourceURL: String
    }

    static func makeLinkedDraft(sourceURL: String, agreementAccepted: Bool, featureEnabled: Bool) -> LinkedPayload? {
        guard featureEnabled, agreementAccepted, let page = LinkedSourcePolicy.pageURL(sourceURL),
              !page.url.path.isEmpty, page.url.path != "/" else { return nil }
        return LinkedPayload(sourceURL: page.url.absoluteString)
    }

    // Enabled only once the submission, moderation and publish/withdraw path are verified.
    static let linkedReviewEnabled = false
    static let reviewDraftEnabled = false

    static func canPrepareDraft(title: String, ingredients: [String], steps: [String],
                                explicitIntent: Bool, recipeRights: Bool,
                                agreementAccepted: Bool, featureEnabled: Bool) -> Bool {
        func hasText(_ value: String) -> Bool { !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        return featureEnabled && explicitIntent && recipeRights && agreementAccepted
            && hasText(title) && ingredients.contains(where: hasText) && steps.contains(where: hasText)
    }
}
