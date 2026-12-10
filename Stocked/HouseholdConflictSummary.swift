import Foundation

/// Display-only summaries. The sync winner and household permissions are unchanged.
nonisolated enum HouseholdConflictSummary {
    static func grocery(_ item: LocalGroceryItem) -> String {
        var parts = ["\(item.quantity)× \(item.name)"]
        let size = item.sizeText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !size.isEmpty { parts.append(size) }
        parts.append(item.isChecked ? "Checked" : "Not checked")
        return parts.joined(separator: " · ")
    }

    static func writerName(id: String, localID: String, currentRoster: [(id: String, name: String)]) -> String {
        guard !id.isEmpty, id != localID,
              let match = currentRoster.first(where: { $0.id == id }) else { return "" }
        return match.name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
