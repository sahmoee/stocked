import Foundation

// A post-cook preview only. The presenter must confirm and revalidate
// the snapshot before attempting any pantry or grocery write.
nonisolated enum CookDeductionPlan {
    struct Change: Equatable, Sendable {
        let item: LocalInventoryItem
        let newLevel: Double
    }

    struct Preview: Equatable, Sendable {
        var changes: [Change] = []
        var unresolvedIngredients: [String] = []
    }

    static func preview(
        selected: [(name: String, portion: Double)],
        inventory: [LocalInventoryItem],
        matches: (String, String) -> Bool
    ) -> Preview {
        var result = Preview()
        var indexByID: [UUID: Int] = [:]
        // Resolve only uniquely matched, active and numerically valid rows. A
        // repeated ingredient line does not create another stock deduction.
        let available = inventory.filter {
            $0.level.isFinite && $0.level > 0 && $0.level <= 1 && $0.effectiveLevel > 0
        }
        for entry in selected {
            let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, entry.portion.isFinite, entry.portion > 0 else { continue }
            let candidates = available.filter { matches(name, $0.name) }
            guard candidates.count == 1, let item = candidates.first else {
                if !result.unresolvedIngredients.contains(name) { result.unresolvedIngredients.append(name) }
                continue
            }
            let resultLevel = max(0, item.level - 0.25 * min(1, entry.portion))
            if let index = indexByID[item.id] {
                if resultLevel < result.changes[index].newLevel {
                    result.changes[index] = .init(item: item, newLevel: resultLevel)
                }
            } else {
                indexByID[item.id] = result.changes.count
                result.changes.append(.init(item: item, newLevel: resultLevel))
            }
        }
        return result
    }
}
