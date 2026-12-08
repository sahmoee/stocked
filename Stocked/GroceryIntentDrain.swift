// GroceryIntentDrain.swift — applies queued "Add to Stocked groceries" requests to the hydrated list.
// See GroceryIntentQueue for the causality rules. Acknowledgement (removal) happens only after the
// list was flushed to disk successfully; everything else stays visible for the user to resolve.
import Foundation

@MainActor private var groceryDrainInFlight = false

/// Everything the drain needs from the store, so the same code runs against a real store and a fixture.
@MainActor
struct GroceryDrainBoundary {
    var rowIDs: () -> Set<UUID>
    var canAdd: () -> Bool
    var append: (LocalGroceryItem) -> Void
    var rowExists: (UUID) -> Bool
    var flush: () async -> Bool
}

@MainActor
enum GroceryIntentDrain {
    struct Outcome: Equatable { var applied = 0, needsReview = 0, acknowledged = 0 }

    static func run(_ b: GroceryDrainBoundary, defaults: UserDefaults = .standard, now: Date = Date()) async -> Outcome {
        guard !groceryDrainInFlight else { return Outcome() }
        groceryDrainInFlight = true
        defer { groceryDrainInFlight = false }
        var out = Outcome()
        var acknowledge = Set<UUID>()
        var toFlush: [PendingGroceryAdd] = []

        for entry in GroceryIntentQueue.load(defaults) {
            switch entry.state {
            case .needsReview:
                continue                                         // waits for the user; never auto-applied
            case .applying:
                if GroceryIntentQueue.recover(entry, rowIDsOnList: b.rowIDs()) == .applied {
                    toFlush.append(entry)                        // on the list; ack after a confirmed flush
                } else {
                    GroceryIntentQueue.update(id: entry.id, state: .needsReview, reason: .interrupted, defaults: defaults)
                    out.needsReview += 1
                }
            case .pending:
                if GroceryIntentQueue.isExpired(entry, now: now) {
                    GroceryIntentQueue.update(id: entry.id, state: .needsReview, reason: .expired, defaults: defaults)
                    out.needsReview += 1; continue
                }
                // The same causal row is already on the list (an earlier flush failed, then the user retried):
                // never append a second copy, never touch the row (its edits/checked state are the user's).
                if b.rowIDs().contains(entry.rowID) {
                    GroceryIntentQueue.update(id: entry.id, state: .applying, defaults: defaults)
                    toFlush.append(entry); continue
                }
                guard let draft = GroceryEntryPolicy.draft(entry.name) else {
                    GroceryIntentQueue.update(id: entry.id, state: .needsReview, reason: .invalid, defaults: defaults)
                    out.needsReview += 1; continue
                }
                guard b.canAdd() else {
                    GroceryIntentQueue.update(id: entry.id, state: .needsReview, reason: .roleRefused, defaults: defaults)
                    out.needsReview += 1; continue
                }
                // Write-ahead: persist intent to write THIS row id before touching the list.
                guard GroceryIntentQueue.update(id: entry.id, state: .applying, defaults: defaults) else { continue }
                b.append(LocalGroceryItem(quantity: draft.quantity, id: entry.rowID, name: draft.name,
                                          isChecked: false, sizeText: draft.sizeText))
                if b.rowExists(entry.rowID) {
                    toFlush.append(entry)
                } else {
                    GroceryIntentQueue.update(id: entry.id, state: .needsReview, reason: .writeRejected, defaults: defaults)
                    out.needsReview += 1
                }
            }
        }

        if !toFlush.isEmpty {
            if await b.flush() {
                acknowledge = Set(toFlush.map(\.id))
                out.applied = toFlush.count            // "Added" is claimed only now, after the durable write
            } else {
                for e in toFlush { GroceryIntentQueue.update(id: e.id, state: .needsReview, reason: .flushFailed, defaults: defaults) }
                out.needsReview += toFlush.count
            }
        }
        GroceryIntentQueue.remove(ids: acknowledge, defaults: defaults)
        out.acknowledged = acknowledge.count
        return out
    }
}

extension GroceryIntentDrain {
    /// User tapped "Add now". If the request's own row is still on the list, keep its id (the drain then only
    /// flushes and acknowledges it). If it is missing, the old attempt is ambiguous (the id may carry an old
    /// household tombstone), so a fresh row id is used; the REQUEST id stays stable.
    static func prepareRetry(id: UUID, rowIDsOnList: Set<UUID>, now: Date = Date(),
                             defaults: UserDefaults = .standard) {
        GroceryIntentQueue.retry(id: id, rowIDsOnList: rowIDsOnList, now: now, defaults: defaults)
    }
}

extension GuestDataStore {
    var groceryDrainBoundary: GroceryDrainBoundary {
        GroceryDrainBoundary(
            rowIDs: { Set(self.groceryItems.map(\.id)) },
            canAdd: { HouseholdSync.shared.myCanEdit && HouseholdSync.shared.authorize(.groceryAdd) },
            append: { self.groceryItems.append($0) },
            rowExists: { id in self.groceryItems.contains { $0.id == id } },
            flush: {
                self.flushPendingSaves()
                let failed = await LocalDatabase.shared.flush()
                return !failed.contains(DBKey.groceryItems.rawValue)
            })
    }

    /// Called from the shared foreground drain, which already waits for hydration.
    func drainPendingGroceryAdds() {
        guard hasCompletedInitialHydration else { return }
        Task { @MainActor in
            let out = await GroceryIntentDrain.run(groceryDrainBoundary)
            if out.applied > 0 {
                ToastCenter.shared.success(out.applied == 1 ? "Added to your grocery list (from Siri)"
                                                            : "Added \(out.applied) items to your grocery list (from Siri)")
            }
            if out.needsReview > 0 { ToastCenter.shared.warning("Some Siri grocery requests need your review in Grocery.") }
        }
    }

    /// User chose "Add now" on a reviewed request: back to pending, then drain.
    func retryGroceryIntent(_ id: UUID) {
        GroceryIntentDrain.prepareRetry(id: id, rowIDsOnList: Set(groceryItems.map(\.id)))
        drainPendingGroceryAdds()
    }

    func discardGroceryIntent(_ id: UUID) { GroceryIntentQueue.remove(ids: [id]) }
}
