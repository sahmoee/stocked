// HouseholdActivityDigest.swift — pure counting rule for the generic household notice (see HouseholdActivityNotices).
import Foundation

nonisolated enum HouseholdActivityDigest {
    struct Row: Sendable { var id: UUID; var writerID: String; var signature: Int }

    /// Changes a confirmed merge applied that did not originate on this device: rows added or changed by
    /// another writer, plus rows that disappeared (remote tombstones applied by the merge — the actor is
    /// unknown, so they count without attribution). My own writes and unchanged rows never count.
    static func othersChanges(before: [Row], after: [Row], me: String) -> Int {
        let old = Dictionary(before.map { ($0.id, $0.signature) }, uniquingKeysWith: { a, _ in a })
        let now = Set(after.map(\.id))
        let changed = after.filter { row in
            guard !row.writerID.isEmpty, row.writerID != me else { return false }
            return old[row.id] != row.signature      // new row, or an edit/check-off
        }.count
        let removed = before.filter { !now.contains($0.id) }.count
        return changed + removed
    }

    /// Generic on purpose: no person, item, amount or remote-actor claim.
    static func message(changes: Int) -> String {
        changes <= 1 ? "The shared grocery list changed on another device." : "The shared grocery list changed on another device (\(min(changes, 99)) updates)."
    }
}
