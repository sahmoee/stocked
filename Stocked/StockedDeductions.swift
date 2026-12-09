// A reviewed post-cook inventory estimate. The existing local mutation
// recorder still owns permission checks, journal writes, and household sync.
import SwiftUI

extension GuestDataStore {
    func cookDeductionPreview(_ selected: [(name: String, portion: Double)]) -> CookDeductionPlan.Preview {
        CookDeductionPlan.preview(selected: selected, inventory: inventoryItems) {
            IngredientStockMatch.matches(ingredient: $0, itemName: $1)
        }
    }

    /// Caller must revalidate the reviewed preview and consume that cook's
    /// existing completion token before committing. No awaiting between these steps.
    @discardableResult
    func applyCookDeduction(_ preview: CookDeductionPlan.Preview,
                            onUndo: @escaping () -> Void = {}) -> Int {
        guard !preview.changes.isEmpty, HouseholdSync.shared.myCanEdit,
              HouseholdSync.shared.authorize(.inventoryEdit),
              let updated = CookDeductionPlan.applying(preview, to: inventoryItems) else { return 0 }
        withAnimation { inventoryItems = updated }
        let applied = preview.changes.compactMap { change -> CookDeductionPlan.AppliedChange? in
            guard let after = inventoryItems.first(where: { $0.id == change.item.id }),
                  after.level == change.newLevel else { return nil }
            return .init(before: change.item, after: after)
        }
        let groceriesBefore = Set(groceryItems.map(\.id))
        if UserDefaults.standard.bool(forKey: DBKey.autoAddMissing.rawValue),
           applied.contains(where: { $0.after.level <= 0 }), HouseholdSync.shared.authorize(.groceryAdd) {
            for change in applied where change.after.level <= 0 {
                addToGroceryIfMissing(change.after.name, recommended: true)
            }
        }
        if !applied.isEmpty {
            let receipt = CookDeductionPlan.UndoReceipt(changes: applied,
                addedGroceries: groceryItems.filter { !groceriesBefore.contains($0.id) })
            ToastCenter.shared.undo("Pantry updated after cooking") { [weak self] in
                guard let self else { return }
                if self.undoCookDeduction(receipt) { onUndo() }
            }
        }
        return applied.count
    }

    private func undoCookDeduction(_ receipt: CookDeductionPlan.UndoReceipt) -> Bool {
        guard HouseholdSync.shared.myCanEdit, HouseholdSync.shared.authorize(.inventoryEdit),
              (receipt.addedGroceries.isEmpty || HouseholdSync.shared.authorize(.groceryRemove)),
              let restored = CookDeductionPlan.reversing(receipt, inventory: inventoryItems, groceries: groceryItems)
        else {
            ToastCenter.shared.warning("Pantry or Grocery changed. Undo didn’t overwrite newer edits.")
            return false
        }
        withAnimation {
            inventoryItems = restored.inventory
            if !receipt.addedGroceries.isEmpty { groceryItems = restored.groceries }
        }
        return true
    }
}
