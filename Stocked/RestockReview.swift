// RestockReview.swift — reviewed restock proposals from the existing per-item minimum
// (`LocalInventoryItem.parQuantity`). Pure rules; the store/UI own the writes.
//
// Never a silent add: an item below its minimum is *offered* once. Dismissal is stored per item
// and per threshold, so it stays dismissed until the item recovers to its minimum or the user
// changes the minimum. Zero stock is a valid quantity (it is below any minimum above zero).
import Foundation

nonisolated struct RestockCandidate: Equatable, Identifiable, Sendable {
    var id: UUID                 // inventory item id
    var name: String
    var quantity: Int
    var minimum: Int
    /// How many more to buy to reach the minimum (≥ 1).
    var suggested: Int
}

nonisolated enum RestockReview {
    struct Row: Sendable {
        var id: UUID
        var name: String
        var quantity: Int
        var minimum: Int?
        /// Count already covered by UNCHECKED same-name list rows with a KNOWN plain count. Checked rows,
        /// measured portions ("500 g") and unknown packages ("a bottle") are not counted.
        var onListKnownCount: Int = 0
    }

    /// How many more are needed to reach the minimum after what is on hand and already on the list.
    /// Pure, overflow-safe; ≤ 0 means nothing is needed.
    static func remaining(quantity: Int, minimum: Int, onListKnownCount: Int) -> Int {
        let have = max(0, quantity)
        let (covered, overflow) = have.addingReportingOverflow(max(0, onListKnownCount))
        return minimum - (overflow ? Int.max : covered)
    }

    /// Saturating sum for list counts.
    static func sumCounts(_ counts: [Int]) -> Int {
        counts.reduce(0) { acc, n in let (s, o) = acc.addingReportingOverflow(max(0, n)); return o ? Int.max : s }
    }

    /// Returns proposals plus the dismissal map with stale entries pruned (item recovered, minimum
    /// changed or removed, or item gone), so the caller persists a map that cannot grow forever.
    static func evaluate(rows: [Row],
                         dismissed: [UUID: Int]) -> (candidates: [RestockCandidate], dismissed: [UUID: Int]) {
        var out: [RestockCandidate] = []
        var keep: [UUID: Int] = [:]
        for row in rows {
            guard let minimum = row.minimum, minimum > 0 else { continue }
            let qty = max(0, row.quantity)
            guard qty < minimum else { continue }                      // recovered: dismissal resets
            if let threshold = dismissed[row.id], threshold == minimum { keep[row.id] = threshold; continue }
            let need = remaining(quantity: qty, minimum: minimum, onListKnownCount: row.onListKnownCount)
            guard need > 0 else { continue }                           // the list already covers the shortfall
            out.append(RestockCandidate(id: row.id, name: row.name, quantity: qty,
                                        minimum: minimum, suggested: min(need, 9_999)))
        }
        out.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return (out, keep)
    }
}
