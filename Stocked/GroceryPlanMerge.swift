// GroceryPlanMerge.swift — quantity-safe plan → grocery proposal (pure, no UI, no store).
//
// Design (PLAN-REVIEW opportunity 1):
//  • Measured amounts are summed only when they convert (same unit family); unknown or
//    incompatible amounts stay on separate rows. Nothing is ever invented.
//  • A measured need is recorded as a ROW with quantity 1 and the amount in `sizeText`;
//    `quantity` keeps meaning "how many items", never a measured total.
//  • Pantry stock is subtracted only when the usable amount is KNOWN (full containers with a
//    declared size in a compatible unit). A fill-level percentage never establishes an amount;
//    an uncertain match is flagged "check pantry" and the need is kept.
//  • Rows already on the list are never modified, so confirming twice cannot double a need and
//    Undo only has to remove the rows this proposal created.
import Foundation

nonisolated struct PlanIngredientLine: Sendable, Equatable {
    var mealTitle: String
    var raw: String
}

/// What the pantry is known to hold for one inventory row. Built by the store from inventory.
nonisolated struct PantryStockInput: Sendable, Equatable {
    var name: String
    /// Whether the item counts as available at all (fill above the floor, not expired).
    var isAvailable: Bool
    /// Known usable amount in `knownUnit` ("" = a plain count). nil = cannot be established.
    var knownAmount: Double?
    var knownUnit: String
}

/// One existing grocery row, structured. A row covers a need only when it is UNCHECKED and its amount
/// is known and comparable; a name match alone never covers anything.
nonisolated struct ListRowInput: Sendable, Equatable {
    var name: String
    var isChecked: Bool
    /// Known amount in `unit` ("" = a plain count of items). nil = amount cannot be established.
    var knownAmount: Double?
    var unit: String
}

nonisolated enum PantryNote: String, Sendable, Equatable {
    case none
    /// Something with this name is in the pantry but its usable amount is unknown.
    case checkPantry
    /// Pantry covers part of the need; the row is the shortfall.
    case partlyCovered
}

nonisolated struct GroceryPlanRow: Sendable, Equatable, Identifiable {
    var id = UUID()
    var name: String
    var quantity: Int
    var sizeText: String
    var sources: [String]
    var note: PantryNote
    /// A same-name row exists on the list (checked, other unit, or unknown amount) and was not counted.
    var listHasOtherAmount = false
    /// An unmeasured need whose only same-name list rows have an UNKNOWN amount ("a bottle"): coverage cannot
    /// be asserted from the name, so the row is shown for an explicit user choice and excluded by default.
    var needsCheck = false
}

nonisolated struct GroceryPlanProposal: Sendable, Equatable {
    var rows: [GroceryPlanRow] = []
    /// Names fully covered by known pantry stock.
    var coveredByPantry: [String] = []
    /// Names already on the list; deliberately left untouched.
    var alreadyOnList: [String] = []
    /// Lines that could not be read at all (blank).
    var skippedBlank = 0
    var isEmpty: Bool { rows.isEmpty }
    /// Rows the user has not yet decided on are left out until they explicitly choose to add them.
    var defaultExcluded: Set<UUID> { Set(rows.filter(\.needsCheck).map(\.id)) }
    func selecting(excluding excluded: Set<UUID>) -> GroceryPlanProposal {
        var copy = self; copy.rows = rows.filter { !excluded.contains($0.id) }; return copy
    }
}

nonisolated enum GroceryPlanMerge {
    private struct Group {
        var displayName: String
        var key: String
        var family: MeasureFamily?     // nil => unmeasured line, or a count unit
        var unit: String               // unit the total is expressed in ("" = plain count)
        var base: Double?              // running total (in `unit`)
        var unmeasured: Bool
        var sources: [String]
    }

    /// `canonicalKey` folds synonyms ("scallion" == "green onion"); `namesMatch` is the looser
    /// pantry/list comparison. Both are injected so this stays a leaf with no app dependencies.
    static func propose(lines: [PlanIngredientLine],
                        list: [ListRowInput],
                        pantry: [PantryStockInput],
                        canonicalKey: (String) -> String,
                        namesMatch: (String, String) -> Bool) -> GroceryPlanProposal {
        var proposal = GroceryPlanProposal()
        var groups: [Group] = []
        var indexByGroupKey: [String: Int] = [:]

        for line in lines {
            let measure = MeasureParser.parse(line.raw)
            let name = measure.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { proposal.skippedBlank += 1; continue }
            let key = canonicalKey(name)
            guard !key.isEmpty else { proposal.skippedBlank += 1; continue }

            let amount = measure.amount.flatMap { $0.isFinite && $0 > 0 && $0 < 1_000_000 ? $0 : nil }
            let groupKey: String
            let family: MeasureFamily?
            let unit: String
            if amount != nil, !measure.unit.isEmpty {
                let fam = MeasureParser.family(of: measure.unit)
                if fam == .count {
                    // Count-like units (clove, can…) only merge with the very same unit.
                    groupKey = "\(key)|u:\(measure.unit)"; family = .count; unit = measure.unit
                } else {
                    groupKey = "\(key)|f:\(fam.rawValue)"; family = fam; unit = measure.unit
                }
            } else if amount != nil {
                groupKey = "\(key)|n"; family = .count; unit = ""
            } else {
                groupKey = "\(key)|?"; family = nil; unit = ""
            }

            if let i = indexByGroupKey[groupKey] {
                if let amount, groups[i].base != nil {
                    // Convert into the group's first unit; a failed conversion cannot happen inside a
                    // family but is guarded so a bad table entry degrades to a separate row.
                    if let converted = MeasureParser.convert(amount, from: unit.isEmpty ? groups[i].unit : unit,
                                                             to: groups[i].unit) ?? (unit == groups[i].unit ? amount : nil) {
                        groups[i].base! += converted
                    } else {
                        let sep = Group(displayName: name, key: key, family: family, unit: unit, base: amount,
                                        unmeasured: false, sources: [line.mealTitle])
                        groups.append(sep)
                        continue
                    }
                }
                if !groups[i].sources.contains(line.mealTitle) { groups[i].sources.append(line.mealTitle) }
            } else {
                indexByGroupKey[groupKey] = groups.count
                groups.append(Group(displayName: name, key: key, family: family, unit: unit, base: amount,
                                    unmeasured: amount == nil, sources: [line.mealTitle]))
            }
        }

        for g in groups {
            var need = g.base
            var note = PantryNote.none
            let matches = pantry.filter { $0.isAvailable && namesMatch($0.name, g.displayName) }
            if !matches.isEmpty {
                if let need0 = need, g.family != nil {
                    // Known amounts from every matching row, converted into the need's unit.
                    var known = 0.0
                    var allKnown = true
                    for m in matches {
                        guard let ka = m.knownAmount else { allKnown = false; continue }
                        if let c = convertKnown(ka, from: m.knownUnit, to: g.unit, family: g.family) { known += c }
                        else { allKnown = false }
                    }
                    if !allKnown {
                        note = .checkPantry          // some stock is unquantified: keep the full need
                    } else if known >= need0 - 1e-9, known > 0 {
                        proposal.coveredByPantry.append(g.displayName)
                        continue
                    } else if known > 0 {
                        need = need0 - known
                        note = .partlyCovered
                    } else {
                        note = .checkPantry
                    }
                } else {
                    note = .checkPantry          // unmeasured need or no comparable amount
                }
            }
            // Existing list rows. Only unchecked, comparable, known amounts cover a need.
            let listMatches = list.filter { namesMatch($0.name, g.displayName) }
            var otherAmount = false
            var needsCheck = false
            if !listMatches.isEmpty {
                if let need0 = need, g.family != nil {
                    var covered = 0.0
                    for r in listMatches {
                        if !r.isChecked, let ka = r.knownAmount,
                           let c = convertKnown(ka, from: r.unit, to: g.unit, family: g.family) { covered += c }
                        else { otherAmount = true }
                    }
                    if covered >= need0 - 1e-9, covered > 0 {
                        if !proposal.alreadyOnList.contains(g.displayName) { proposal.alreadyOnList.append(g.displayName) }
                        continue
                    } else if covered > 0 {
                        need = need0 - covered
                    }
                } else {
                    // Unmeasured need: an unchecked row with a KNOWN amount (or plain count) stands for it.
                    // An unchecked row of unknown amount ("a bottle") does not: keep the need, flag it.
                    let unchecked = listMatches.filter { !$0.isChecked }
                    if unchecked.contains(where: { $0.knownAmount != nil }) {
                        if !proposal.alreadyOnList.contains(g.displayName) { proposal.alreadyOnList.append(g.displayName) }
                        continue
                    }
                    otherAmount = true
                    needsCheck = !unchecked.isEmpty
                }
            }
            var built = row(for: g, need: need, note: note)
            built.listHasOtherAmount = otherAmount
            built.needsCheck = needsCheck
            proposal.rows.append(built)
        }
        return proposal
    }

    private static func convertKnown(_ amount: Double, from: String, to: String, family: MeasureFamily?) -> Double? {
        guard amount.isFinite, amount >= 0 else { return nil }
        if from.isEmpty || to.isEmpty { return from.isEmpty && to.isEmpty ? amount : nil }
        if from.lowercased() == to.lowercased() { return amount }
        guard let family, family != .count, MeasureParser.family(of: from) == family else { return nil }
        return MeasureParser.convert(amount, from: from, to: to)
    }

    private static func row(for g: Group, need: Double?, note: PantryNote) -> GroceryPlanRow {
        guard let need, need > 0 else {
            return GroceryPlanRow(name: g.displayName, quantity: 1, sizeText: "", sources: g.sources, note: note)
        }
        let rounded = (need * 100).rounded() / 100
        if g.unit.isEmpty {
            // Plain count ("3 eggs"): the count is the row quantity.
            let count = max(1, Int(min(need.rounded(.up), 9_999)))
            return GroceryPlanRow(name: g.displayName, quantity: count, sizeText: "", sources: g.sources, note: note)
        }
        return GroceryPlanRow(name: g.displayName, quantity: 1,
                              sizeText: "\(MeasureParser.pretty(rounded)) \(g.unit)",
                              sources: g.sources, note: note)
    }
}
