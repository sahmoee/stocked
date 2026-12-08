// GroceryPlanStore.swift — store glue for the quantity-safe plan → grocery preview.
// Pure merge rules live in GroceryPlanMerge.swift; this file only gathers inputs, guards the
// write with a baseline fingerprint, and records an exact-ID Undo.
import Foundation

enum PlanGroceryApplyResult: Equatable {
    case applied(ids: [UUID])
    case stale            // plan, list, pantry or the calendar day changed since the preview — review again
    case denied           // household role cannot add grocery items
    case rejected         // the store refused/reverted the write; nothing was added
    case nothing
}

/// Created rows, as written, so Undo can prove nobody else has edited them since.
struct PlanGroceryUndoToken: Equatable {
    var created: [LocalGroceryItem]
}

extension GuestDataStore {
    private func pantryInputs() -> [PantryStockInput] {
        inventoryItems.map { item in
            let available = item.effectiveLevel > KitchenAvailability.availableFillFloor
            var amount: Double?
            var unit = ""
            // Usable amount is known only from untouched, full containers with a declared size,
            // or a plain item count. A level percentage never establishes an amount.
            if item.level >= 1.0, item.quantityUsed == nil, item.quantity > 0 {
                if let size = item.sizeAmount, size > 0, let sizeUnit = item.sizeUnit,
                   !MeasureParser.canonicalUnit(sizeUnit).isEmpty {
                    amount = size * Double(item.quantity)
                    unit = MeasureParser.canonicalUnit(sizeUnit)
                } else if item.sizeAmount == nil, item.containerType == "item" {
                    amount = Double(item.quantity)
                }
            }
            return PantryStockInput(name: item.name, isAvailable: available, knownAmount: amount, knownUnit: unit)
        }
    }

    /// Existing rows with their checked state and a KNOWN amount only: a measured `sizeText`
    /// ("3 cup"), or the plain count of a row with no size. Anything else is unknown.
    func listInputs() -> [ListRowInput] {
        groceryItems.map { item in
            let size = item.sizeText.trimmingCharacters(in: .whitespaces)
            if size.isEmpty { return ListRowInput(name: item.name, isChecked: item.isChecked,
                                                   knownAmount: Double(max(1, item.quantity)), unit: "") }
            let m = MeasureParser.parse(size)
            if m.hasAmount, !m.unit.isEmpty, m.name.isEmpty, let amount = m.amount {
                return ListRowInput(name: item.name, isChecked: item.isChecked,
                                    knownAmount: amount * Double(max(1, item.quantity)), unit: m.unit)
            }
            return ListRowInput(name: item.name, isChecked: item.isChecked, knownAmount: nil, unit: "")
        }
    }

    /// Everything the preview depends on, including the calendar day and time zone (pantry
    /// availability changes with expiry). A change to any of it makes a confirm stale.
    func planGroceryFingerprint(now: Date = Date(), calendar: Calendar = .current) -> Int {
        var h = Hasher()
        h.combine(UseUpScore.dayStamp(now: now, calendar: calendar))
        for m in plannedMeals { h.combine(m.id); h.combine(m.isCooked); h.combine(m.updatedAt); h.combine(m.ingredients) }
        for g in groceryItems { h.combine(g.id); h.combine(g.name); h.combine(g.isChecked); h.combine(g.updatedAt)
            h.combine(g.quantity); h.combine(g.sizeText) }
        for i in inventoryItems { h.combine(i.id); h.combine(i.quantity); h.combine(i.level); h.combine(i.updatedAt)
            h.combine(i.expirationDate); h.combine(i.quantityUsed); h.combine(i.sizeAmount); h.combine(i.sizeUnit) }
        return h.finalize()
    }

    func planGroceryProposal() -> GroceryPlanProposal {
        let lines = plannedMeals.filter { !$0.isCooked }.flatMap { meal in
            meal.ingredients.map { PlanIngredientLine(mealTitle: meal.title, raw: $0) }
        }
        return GroceryPlanMerge.propose(
            lines: lines, list: listInputs(), pantry: pantryInputs(),
            canonicalKey: { IngredientMatcher.canonical($0) },
            namesMatch: { KitchenAvailability.nameMatches($0, $1) })
    }

    /// Writes the rows the user saw, only if nothing relevant changed since `fingerprint`.
    func applyPlanGroceryProposal(_ proposal: GroceryPlanProposal, fingerprint: Int,
                                  canAdd: (() -> Bool)? = nil) -> PlanGroceryApplyResult {
        guard !proposal.rows.isEmpty else { return .nothing }
        guard planGroceryFingerprint() == fingerprint else { return .stale }
        let allowed = canAdd?() ?? (HouseholdSync.shared.myCanEdit && HouseholdSync.shared.authorize(.groceryAdd))
        guard allowed else { return .denied }
        let rows = proposal.rows.map { r in
            LocalGroceryItem(quantity: r.quantity, name: r.name, isChecked: false, isRecommended: true,
                             recipeSource: r.sources.joined(separator: ", "), sizeText: r.sizeText)
        }
        groceryItems.append(contentsOf: rows)
        // Read back after the write so the token holds the stamped versions.
        let ids = Set(rows.map(\.id))
        let written = groceryItems.filter { ids.contains($0.id) }
        // The store may revert a refused mutation (role change); never report that as applied.
        guard written.count == rows.count else { return .rejected }
        lastPlanGroceryUndo = PlanGroceryUndoToken(created: written)
        return .applied(ids: written.map(\.id))
    }

    /// Removes only rows this proposal created and that are still exactly as written. Rows another
    /// member (or the user) edited or removed are left alone. Returns how many were removed.
    @discardableResult
    func undoPlanGrocery(_ token: PlanGroceryUndoToken) -> Int {
        let untouched = Set(token.created.filter { created in groceryItems.contains(created) }.map(\.id))
        guard !untouched.isEmpty else { return 0 }
        groceryItems.removeAll { untouched.contains($0.id) }
        if lastPlanGroceryUndo == token { lastPlanGroceryUndo = nil }
        return untouched.count
    }
}
