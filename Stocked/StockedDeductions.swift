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
    func applyCookDeduction(_ preview: CookDeductionPlan.Preview) -> Int {
        guard !preview.changes.isEmpty, HouseholdSync.shared.myCanEdit,
              HouseholdSync.shared.authorize(.inventoryEdit),
              let updated = CookDeductionPlan.applying(preview, to: inventoryItems) else { return 0 }
        withAnimation { inventoryItems = updated }
        let applied = preview.changes.filter { change in
            inventoryItems.first(where: { $0.id == change.item.id })?.level == change.newLevel
        }
        if UserDefaults.standard.bool(forKey: DBKey.autoAddMissing.rawValue),
           applied.contains(where: { $0.newLevel <= 0 }), HouseholdSync.shared.authorize(.groceryAdd) {
            for change in applied where change.newLevel <= 0 {
                addToGroceryIfMissing(change.item.name, recommended: true)
            }
        }
        return applied.count
    }
}
