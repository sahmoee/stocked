// RestockReviewStore.swift — store glue + persisted dismissals for RestockReview.
import Foundation

extension GuestDataStore {
    private static let restockDismissKey = "stocked.restockDismissed.v1"   // local-only, per device

    private func loadRestockDismissals() -> [UUID: Int] {
        guard let raw = UserDefaults.standard.dictionary(forKey: Self.restockDismissKey) as? [String: Int] else { return [:] }
        return Dictionary(uniqueKeysWithValues: raw.compactMap { k, v in UUID(uuidString: k).map { ($0, v) } })
    }
    private func saveRestockDismissals(_ map: [UUID: Int]) {
        UserDefaults.standard.set(Dictionary(uniqueKeysWithValues: map.map { ($0.key.uuidString, $0.value) }),
                                  forKey: Self.restockDismissKey)
    }

    /// Known plain count already on the list for `name`: unchecked rows without a size note only.
    private func onListKnownCount(for name: String) -> Int {
        RestockReview.sumCounts(groceryItems.filter {
            !$0.isChecked && $0.sizeText.trimmingCharacters(in: .whitespaces).isEmpty && GroceryDedup.isDuplicate(name, in: [$0.name])
        }.map(\.quantity))
    }

    /// Items below their minimum, net of what is already on the list, that the user has not dismissed.
    func restockCandidates() -> [RestockCandidate] {
        let rows = inventoryItems.map {
            RestockReview.Row(id: $0.id, name: $0.name, quantity: $0.quantity, minimum: $0.parQuantity,
                              onListKnownCount: onListKnownCount(for: $0.name))
        }
        let result = RestockReview.evaluate(rows: rows, dismissed: loadRestockDismissals())
        let stored = loadRestockDismissals()
        if stored != result.dismissed { saveRestockDismissals(result.dismissed) }
        return result.candidates
    }

    enum RestockAcceptResult: Equatable { case added(Int), alreadyCovered, denied, rejected, changed }

    /// Recomputes from CURRENT state at accept time (never trusts the shown proposal), is role-protected,
    /// and reports success only when the row is actually present afterwards.
    @discardableResult
    func acceptRestock(_ candidate: RestockCandidate) -> RestockAcceptResult {
        guard HouseholdSync.shared.myCanEdit, HouseholdSync.shared.authorize(.groceryAdd) else {
            ToastCenter.shared.warning("Adding to the grocery list needs household permission.")
            return .denied
        }
        guard let item = inventoryItems.first(where: { $0.id == candidate.id }),
              let minimum = item.parQuantity, minimum > 0, item.quantity < minimum else { return .changed }
        let need = RestockReview.remaining(quantity: item.quantity, minimum: minimum, onListKnownCount: onListKnownCount(for: item.name))
        guard need > 0 else { return .alreadyCovered }
        let row = LocalGroceryItem(quantity: min(need, 9_999), name: item.name, isChecked: false,
                                   isRecommended: true, recipeSource: "Below minimum")
        groceryItems.append(row)
        guard groceryItems.contains(where: { $0.id == row.id }) else { return .rejected }   // store reverted the write
        return .added(row.quantity)
    }

    func dismissRestock(_ candidate: RestockCandidate) {
        var map = loadRestockDismissals()
        map[candidate.id] = candidate.minimum
        saveRestockDismissals(map)
    }
}
