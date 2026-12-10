// GuestDataStore.swift — extracted from AppSession.swift (#8/#9 split).
// The @Observable @MainActor data store (inventory, grocery, recipes, persistence, sync).
import SwiftUI
import Combine
import os
@preconcurrency import UserNotifications

/// Immutable launch snapshot decoded on a utility executor. The model types are persisted value
/// types; the snapshot never mutates after construction and crosses to MainActor exactly once.
nonisolated private struct GuestDataDiskSnapshot: @unchecked Sendable {
    let inventory: [LocalInventoryItem]
    let grocery: [LocalGroceryItem]
    let preferences: [String: ItemPreference]
    let pastMeals: [LocalPastMeal]
    let plannedMeals: [PlannedMeal]
    let generatedRecipes: [GeneratedRecipe]
    let userRecipes: [UserRecipe]
    let substitutions: [UserSubstitutionEntry]
    let prices: [PriceRecord]
    let storeHistory: [String: String]
    let consumption: [ConsumptionRecord]
    let staples: [String]

    static func read() -> Self {
        let db = LocalDatabase.shared
        return Self(
            inventory: db.loadArray(LocalInventoryItem.self, key: DBKey.inventoryItems.rawValue) ?? [],
            grocery: db.loadArray(LocalGroceryItem.self, key: DBKey.groceryItems.rawValue) ?? [],
            preferences: db.load([String: ItemPreference].self, key: "itemPrefs_v1") ?? [:],
            pastMeals: db.loadArray(LocalPastMeal.self, key: DBKey.pastMeals.rawValue) ?? [],
            plannedMeals: db.loadArray(PlannedMeal.self, key: DBKey.plannedMeals.rawValue) ?? [],
            generatedRecipes: db.loadArray(GeneratedRecipe.self, key: DBKey.savedGeneratedRecipes.rawValue) ?? [],
            userRecipes: db.loadArray(UserRecipe.self, key: DBKey.userRecipes.rawValue) ?? [],
            substitutions: db.loadArray(UserSubstitutionEntry.self, key: "userSubstitutions_v1") ?? [],
            prices: GrowthDatabase.shared.load(PriceRecord.self, collection: .priceHistory)
                ?? db.loadArray(PriceRecord.self, key: DBKey.priceHistory.rawValue) ?? [],
            storeHistory: db.load([String: String].self, key: "itemStoreHistory_v1") ?? [:],
            consumption: GrowthDatabase.shared.load(ConsumptionRecord.self, collection: .consumptionLog)
                ?? db.loadArray(ConsumptionRecord.self, key: DBKey.consumptionLog.rawValue) ?? [],
            staples: db.loadArray(String.self, key: "stockStaples_v1") ?? []
        )
    }
}

// MARK: - GuestDataStore
@Observable
@MainActor
class GuestDataStore {
    // Synchronous XCTest/SwiftUI destruction can hit the older isolated-deinit
    // runtime bug. No actor-isolated cleanup is performed here.
    nonisolated deinit {}

    private let ud = UserDefaults.standard

    @ObservationIgnored private var isSyncingLowStock = false   // re-entrancy guard (#1) — internal, not observed
    // LAG FIX (launch): true while load() hydrates the store from disk. Property didSets
    // fire for those assignments (load() runs after init completes), which previously ran the
    // full mutation pipeline — stamping, tombstone diffs, household enqueue+activity, iCloud
    // push, debounced re-save of data just read, widget refresh, low-stock→grocery sync and a
    // "lowStock" notification 2s after launch — all on the main actor during first frame.
    // Each heavy didSet now early-returns (after cache invalidation) while this is set.
    @ObservationIgnored private var isLoadingFromDisk = false
    @ObservationIgnored private let mutationScheduler = StoreMutationScheduler()
    @ObservationIgnored private let persistenceScheduler = StorePersistenceScheduler()
    private(set) var hasCompletedInitialHydration = false
    /// Siri/widget queue drains requested before hydration run once hydration finishes, so
    /// they mutate the loaded collections instead of the empty launch placeholders.
    @ObservationIgnored private var drainAfterHydration = false

    /// Coalesce rapid mutations into one widget reload without escaping actor-isolated store
    /// state into a DispatchWorkItem closure.
    private func refreshWidgetsDebounced() {
        mutationScheduler.schedule(.widgetRefresh, delay: .milliseconds(500)) { [weak self] in
            guard let self else { return }
            WidgetBridge.refresh(store: self)
        }
    }

    // Debounced push to the shared HOUSEHOLD (worker-backed, cross-user). Separate from
    // SharedPantrySync (iCloud KV, same Apple ID only, gated off for guests). Without this, a
    // member adding an item never propagated to the household — it just sat locally. Debounced so
    // a burst of edits results in one push after it settles; only pushes when in a household.
    // Set true while HouseholdSync.applyHousehold writes remote data into the store, so the
    // resulting didSets don't echo back out as another push (an infinite sync loop).
    var isApplyingHouseholdRemote = false
    // True only during the in-place updatedAt stamping below, so the re-entrant didSet it causes
    // returns immediately instead of doing all the save/push work a second time.
    private var isStamping = false
    private func pushHouseholdDebounced() {
        guard !isApplyingHouseholdRemote else { return }
        mutationScheduler.schedule(.householdPush, delay: .milliseconds(1_200)) { [weak self] in
            guard let self else { return }
            // Never publish the deliberately empty launch placeholders while the real local
            // snapshot is still decoding. A slow restore must not look like a household wipe.
            guard self.hasCompletedInitialHydration else { return }
            let household = HouseholdSync.shared
            guard household.state == .owner || household.state == .member else { return }
            await household.syncNow(store: self)
        }
    }

    // Deletion tombstones for household sync: ids removed locally, sent on the next push so the
    // delete propagates to other devices. Persisted locally so an offline delete survives relaunch;
    // only the exact tombstones captured by a confirmed push are removed.
    var pendingInvTombstones: Set<String> = []
    var pendingGroTombstones: Set<String> = []
    /// Rows created by the last confirmed plan → grocery preview (exact-ID guarded Undo). Not persisted.
    @ObservationIgnored var lastPlanGroceryUndo: PlanGroceryUndoToken?
    var pendingUserRecipeTombstones: Set<String> = []
    var pendingGenRecipeTombstones: Set<String> = []
    var pendingMealTombstones: Set<String> = []
    private var householdTombstoneRevision: UInt64 = 0
    private var householdTombstoneDeletedAt: [String: Date] = [:]

    // Scalar revisions are safe SwiftUI dependencies even though several model arrays contain Data.
    // They advance for local edits and remote household merges, preventing derived UI/cache staleness.
    private(set) var inventoryRevision: Int = 0
    private(set) var groceryRevision: Int = 0
    private(set) var recipeRevision: Int = 0
    private(set) var pastMealsRevision: Int = 0
    private(set) var planRevision: Int = 0

    /// Derived headline counts are requested by several screens during one render
    /// transaction. Keep one immutable snapshot per revision tuple so those reads
    /// do not repeatedly rescan a large restored household on the main actor.
    @ObservationIgnored private var lightweightMetricsCache: MetricsCache?
    @ObservationIgnored private var completeMetricsCache: MetricsCache?

    private struct MetricsCache {
        let inventoryRevision: Int
        let groceryRevision: Int
        let recipeRevision: Int
        let planRevision: Int
        let calendarDay: Date
        let value: KitchenMetrics

        func matches(inventory: Int, grocery: Int, recipes: Int, plans: Int, day: Date) -> Bool {
            inventoryRevision == inventory &&
                groceryRevision == grocery &&
                recipeRevision == recipes &&
                planRevision == plans &&
                calendarDay == day
        }
    }

    func householdTombstoneSnapshot() -> HouseholdTombstoneState {
        HouseholdTombstoneState(inventory: pendingInvTombstones,
                                grocery: pendingGroTombstones,
                                userRecipes: pendingUserRecipeTombstones,
                                generatedRecipes: pendingGenRecipeTombstones,
                                plannedMeals: pendingMealTombstones,
                                revision: householdTombstoneRevision,
                                deletedAt: householdTombstoneDeletedAt)
    }

    private func recordHouseholdTombstones(_ ids: Set<UUID>) {
        guard !ids.isEmpty else { return }
        householdTombstoneRevision &+= UInt64(ids.count)
        let now = Date()
        for id in ids { householdTombstoneDeletedAt[id.uuidString] = now }
    }

    /// Undo, backup restore and replayed commands put a record back with its original id.
    /// That id is no longer a pending delete; leaving it would let the next pull or push
    /// delete the record again.
    private func clearPendingTombstones(_ readded: Set<UUID>,
                                        _ pending: ReferenceWritableKeyPath<GuestDataStore, Set<String>>) {
        let ids = readded.map(\.uuidString).filter { self[keyPath: pending].contains($0) }
        guard !ids.isEmpty else { return }
        self[keyPath: pending].subtract(ids)
        for id in ids { householdTombstoneDeletedAt[id] = nil }
        householdTombstoneRevision &+= 1
        persistHouseholdTombstones()
    }

    func acknowledgeHouseholdTombstones(_ captured: HouseholdTombstoneState) {
        pendingInvTombstones.subtract(captured.inventory)
        pendingGroTombstones.subtract(captured.grocery)
        pendingUserRecipeTombstones.subtract(captured.userRecipes)
        pendingGenRecipeTombstones.subtract(captured.generatedRecipes)
        pendingMealTombstones.subtract(captured.plannedMeals)
        let stillPending = pendingInvTombstones.union(pendingGroTombstones)
            .union(pendingUserRecipeTombstones).union(pendingGenRecipeTombstones)
            .union(pendingMealTombstones)
        householdTombstoneDeletedAt = householdTombstoneDeletedAt.filter {
            stillPending.contains($0.key)
        }
        persistHouseholdTombstones()
    }

    private func persistHouseholdTombstones() {
        LocalDatabase.shared.save(householdTombstoneSnapshot(), key: DBKey.householdTombstones.rawValue)
    }

    /// Authorize the complete array delta before it is persisted or journaled. This is the lowest
    /// shared boundary for legacy callers that still mutate observable arrays directly, while
    /// loading, household pulls, and approved backup restores bypass it through their existing
    /// local-first guards.
    private func authorizeHouseholdMutation(
        _ operations: [(id: UUID, type: HouseholdEntityType, op: HouseholdOperationType)]
    ) -> Bool {
        let permissions = Set(operations.compactMap {
            HouseholdMutationAuthorization.requiredPermission(
                entityType: $0.type, operationType: $0.op)
        })
        for permission in permissions.sorted(by: { $0.rawValue < $1.rawValue }) {
            guard HouseholdSync.shared.authorize(permission) else {
                ToastCenter.shared.warning("You don't have permission to make that household change")
                return false
            }
        }
        return true
    }

    var inventoryItems: [LocalInventoryItem] = [] {
        didSet {
            invalidateStockMatches()   // perf: recipe-match cache follows the inventory
            if isLoadingFromDisk { _pantrySet = nil; _inventoryPositions = nil; return }
            if isStamping { return }   // re-entrant pass from stampChanged: nothing more to do
            inventoryRevision &+= 1
            // Stamp updatedAt on locally-changed items (skip while applying remote data, which
            // already carries authoritative timestamps). Record tombstones for removed ids.
            if !isApplyingHouseholdRemote {
                isStamping = true
                let changedIDs = stampChanged(&inventoryItems, against: oldValue)
                isStamping = false
                let mutation = StoreMutationRecorder.delta(
                    oldIDs: Set(oldValue.map(\.id)), currentIDs: Set(inventoryItems.map(\.id)),
                    changedIDs: changedIDs, entityType: .inventoryItem)
                guard authorizeHouseholdMutation(mutation.operations) else {
                    isStamping = true
                    inventoryItems = oldValue
                    isStamping = false
                    return
                }
                let oldIDs = mutation.oldIDs
                let goneIDs = mutation.removedIDs
                for id in goneIDs { pendingInvTombstones.insert(id.uuidString) }
                clearPendingTombstones(Set(inventoryItems.map(\.id)).subtracting(mutation.oldIDs), \.pendingInvTombstones)
                recordHouseholdTombstones(goneIDs)
                if !goneIDs.isEmpty { persistHouseholdTombstones() }
                HouseholdSync.shared.enqueueBatch(mutation.operations)
                let quantityBefore = Dictionary(keepingLastValues: oldValue.map { ($0.id, $0.quantity) })
                let quantityAfter = Dictionary(keepingLastValues: inventoryItems.map { ($0.id, $0.quantity) })
                for id in changedIDs {
                    guard let before = quantityBefore[id], let after = quantityAfter[id], before != after else { continue }
                    HouseholdSync.shared.enqueueQuantityDelta(
                        entityID: id, entityType: .inventoryItem,
                        delta: after - before, baseValue: before)
                }
                // #3 Household activity feed: announce item changes to the household.
                let newByID = Dictionary(keepingLastValues: inventoryItems.map { ($0.id, $0) })
                let oldByID = Dictionary(keepingLastValues: oldValue.map { ($0.id, $0) })
                for id in changedIDs {
                    if let it = newByID[id] {
                        HouseholdSync.shared.emitActivity(oldIDs.contains(id) ? .inventoryUpdated : .inventoryAdded, itemName: it.name)
                    }
                }
                for id in goneIDs { if let it = oldByID[id] { HouseholdSync.shared.emitActivity(.inventoryRemoved, itemName: it.name) } }
            }
            saveDebounced(DBKey.inventoryItems.rawValue, inventoryItems)
            _pantrySet = nil
            _inventoryPositions = nil
            if !isSyncingLowStock && lowStockSignature(inventoryItems) != lowStockSignature(oldValue) {
                isSyncingLowStock = true
                syncLowStockToGrocery()
                isSyncingLowStock = false
            }
            SharedPantrySync.shared.push(store: self)
            pushHouseholdDebounced()    // propagate to shared household (worker-backed)
            refreshWidgetsDebounced()   // #19 — keep home/lock-screen widgets fresh on any change
        }
    }

    // Bump updatedAt (ms) on any item whose content changed vs the previous value, so
    // household last-write-wins can tell whose edit is newer. Compares by id; a brand-new item
    // (no prior) is stamped too. Mutates in place; called only for local edits.
    @discardableResult
    private func stampChanged(_ items: inout [LocalInventoryItem], against old: [LocalInventoryItem]) -> [UUID] {
        let now = Date().timeIntervalSince1970 * 1000
        let writerID = HouseholdSync.shared.memberId
        let oldByID = Dictionary(keepingLastValues: old.map { ($0.id, $0) })
        var changed: [UUID] = []
        for i in items.indices {
            if let prev = oldByID[items[i].id] {
                // Compare ignoring updatedAt itself so a re-stamp doesn't loop.
                var a = items[i]; a.updatedAt = 0; a.lastWriterID = ""
                var b = prev;      b.updatedAt = 0; b.lastWriterID = ""
                if a != b { items[i].updatedAt = now; items[i].lastWriterID = writerID; changed.append(items[i].id) }
            } else {
                items[i].updatedAt = now; items[i].lastWriterID = writerID   // new item
                changed.append(items[i].id)
            }
        }
        return changed
    }
    @discardableResult
    private func stampChanged(_ items: inout [LocalGroceryItem], against old: [LocalGroceryItem]) -> [UUID] {
        let now = Date().timeIntervalSince1970 * 1000
        let writerID = HouseholdSync.shared.memberId
        let oldByID = Dictionary(keepingLastValues: old.map { ($0.id, $0) })
        var changed: [UUID] = []
        for i in items.indices {
            if let prev = oldByID[items[i].id] {
                var a = items[i]; a.updatedAt = 0; a.lastWriterID = ""
                var b = prev;      b.updatedAt = 0; b.lastWriterID = ""
                if a != b { items[i].updatedAt = now; items[i].lastWriterID = writerID; changed.append(items[i].id) }
            } else {
                items[i].updatedAt = now; items[i].lastWriterID = writerID
                changed.append(items[i].id)
            }
        }
        return changed
    }

    // Recipe stamping. UserRecipe/GeneratedRecipe are Equatable; a real change is detected by
    // comparing copies with the stamp fields blanked. imageData is part of the
    // struct but is NOT sent to the household (see HouseholdSync recipe dicts); a local-only
    // image change still stamps, which is harmless.
    private func stampChanged(_ items: inout [UserRecipe], against old: [UserRecipe]) -> [UUID] {
        let now = Date().timeIntervalSince1970 * 1000
        let writerID = HouseholdSync.shared.memberId
        let oldByID = Dictionary(keepingLastValues: old.map { ($0.id, $0) })
        // PERF: compare with the synthesized Equatable (stamp fields blanked) instead of JSON-
        // encoding every recipe — including its inline photo — twice on each change.
        func unstamped(_ r: UserRecipe) -> UserRecipe { var x = r; x.updatedAt = 0; x.lastWriterID = ""; return x }
        var changed: [UUID] = []
        for i in items.indices {
            if let prev = oldByID[items[i].id] {
                if unstamped(items[i]) != unstamped(prev) { items[i].updatedAt = now; items[i].lastWriterID = writerID; changed.append(items[i].id) }
            } else {
                items[i].updatedAt = now; items[i].lastWriterID = writerID
                changed.append(items[i].id)
            }
        }
        return changed
    }
    private func stampChanged(_ items: inout [GeneratedRecipe], against old: [GeneratedRecipe]) -> [UUID] {
        let now = Date().timeIntervalSince1970 * 1000
        let writerID = HouseholdSync.shared.memberId
        let oldByID = Dictionary(keepingLastValues: old.map { ($0.id, $0) })
        // PERF: compare with the synthesized Equatable (stamp fields blanked) instead of JSON-
        // encoding every recipe — including its inline photo — twice on each change.
        func unstamped(_ r: GeneratedRecipe) -> GeneratedRecipe { var x = r; x.updatedAt = 0; x.lastWriterID = ""; return x }
        var changed: [UUID] = []
        for i in items.indices {
            if let prev = oldByID[items[i].id] {
                if unstamped(items[i]) != unstamped(prev) { items[i].updatedAt = now; items[i].lastWriterID = writerID; changed.append(items[i].id) }
            } else {
                items[i].updatedAt = now; items[i].lastWriterID = writerID
                changed.append(items[i].id)
            }
        }
        return changed
    }
    private func stampChanged(_ items: inout [PlannedMeal], against old: [PlannedMeal]) -> [UUID] {
        let now = Date().timeIntervalSince1970 * 1000
        let writerID = HouseholdSync.shared.memberId
        let oldByID = Dictionary(keepingLastValues: old.map { ($0.id, $0) })
        var changed: [UUID] = []
        for i in items.indices {
            if let prev = oldByID[items[i].id] {
                var a = items[i]; a.updatedAt = 0; a.lastWriterID = ""
                var b = prev;      b.updatedAt = 0; b.lastWriterID = ""
                if a != b { items[i].updatedAt = now; items[i].lastWriterID = writerID; changed.append(items[i].id) }
            } else {
                items[i].updatedAt = now; items[i].lastWriterID = writerID
                changed.append(items[i].id)
            }
        }
        return changed
    }
    // is in the low band. Changes only when stock state meaningfully changes.
    private func lowStockSignature(_ items: [LocalInventoryItem]) -> [String] {
        items.compactMap { item in
            let lvl = item.effectiveLevel
            return (lvl > 0 && lvl < 0.25) ? item.name.lowercased() : nil
        }.sorted()
    }

    // Pre-computed pantry set — rebuilt lazily on inventory change (#20).
    // @ObservationIgnored is REQUIRED: this cache is written inside the pantrySet getter
    // (a read), and AppSession/GuestDataStore is @Observable. Without this, writing the
    // cache during a view's body evaluation registers as a tracked mutation, so SwiftUI
    // schedules another body pass, which reads pantrySet again… an infinite render loop
    // that allocated unbounded memory (7GB+) on every screen that reads pantrySet. This
    // is the shared root cause behind the Home/Ready-to-Cook/Grocery crashes.
    @ObservationIgnored private var _pantrySet: Set<String>?
    var pantrySet: Set<String> {
        if let cached = _pantrySet { return cached }
        let built = IngredientMatcher.buildPantrySet(from: inventoryItems)
        _pantrySet = built
        return built
    }
    func refreshInventory() async {
        _pantrySet = nil
    }
    // #5 — O(1) by-id lookup cache for inventory, rebuilt lazily on change.
    // @ObservationIgnored REQUIRED — same reason as _pantrySet: inventoryIndex(of:) writes
    // this cache during a read, and a tracked write-on-read causes infinite SwiftUI renders.
    @ObservationIgnored private var _inventoryPositions: PositionIndex?
    /// Index of the inventory item with `id`, or nil. O(1) vs firstIndex's O(n).
    func inventoryIndex(of id: UUID) -> Int? {
        if _inventoryPositions == nil {
            _inventoryPositions = PositionIndex(inventoryItems.map(\.id))
        }
        // Validate the cached index still points at the right id (guards against a stale
        // cache after an external mutation that didn't reset it).
        if let i = _inventoryPositions?.index(of: id), inventoryItems.indices.contains(i),
           inventoryItems[i].id == id { return i }
        _inventoryPositions = PositionIndex(inventoryItems.map(\.id))
        return _inventoryPositions?.index(of: id)
    }
    var groceryItems:          [LocalGroceryItem]   = [] { didSet {
        if isLoadingFromDisk { return }
        if isStamping { return }
        groceryRevision &+= 1
        if !isApplyingHouseholdRemote {
            isStamping = true
            let changedIDs = stampChanged(&groceryItems, against: oldValue)
            isStamping = false
            let mutation = StoreMutationRecorder.delta(
                oldIDs: Set(oldValue.map(\.id)), currentIDs: Set(groceryItems.map(\.id)),
                changedIDs: changedIDs, entityType: .groceryItem)
            guard authorizeHouseholdMutation(mutation.operations) else {
                isStamping = true
                groceryItems = oldValue
                isStamping = false
                return
            }
            let oldIDs = mutation.oldIDs
            let goneIDs = mutation.removedIDs
            for id in goneIDs { pendingGroTombstones.insert(id.uuidString) }
            clearPendingTombstones(Set(groceryItems.map(\.id)).subtracting(mutation.oldIDs), \.pendingGroTombstones)
            recordHouseholdTombstones(goneIDs)
            if !goneIDs.isEmpty { persistHouseholdTombstones() }
            HouseholdSync.shared.enqueueBatch(mutation.operations)
            let quantityBefore = Dictionary(keepingLastValues: oldValue.map { ($0.id, $0.quantity) })
            let quantityAfter = Dictionary(keepingLastValues: groceryItems.map { ($0.id, $0.quantity) })
            for id in changedIDs {
                guard let before = quantityBefore[id], let after = quantityAfter[id], before != after else { continue }
                HouseholdSync.shared.enqueueQuantityDelta(
                    entityID: id, entityType: .groceryItem,
                    delta: after - before, baseValue: before)
            }
            let gNew = Dictionary(keepingLastValues: groceryItems.map { ($0.id, $0) })
            let gOld = Dictionary(keepingLastValues: oldValue.map { ($0.id, $0) })
            for id in changedIDs { if let it = gNew[id] { HouseholdSync.shared.emitActivity(oldIDs.contains(id) ? .groceryChecked : .groceryAdded, itemName: it.name) } }
            for id in goneIDs { if let it = gOld[id] { HouseholdSync.shared.emitActivity(.groceryRemoved, itemName: it.name) } }
        }
        saveDebounced(DBKey.groceryItems.rawValue, groceryItems); SharedPantrySync.shared.push(store: self); pushHouseholdDebounced(); refreshWidgetsDebounced() } }
    var itemPreferences:       [String: ItemPreference] = [:] { didSet { saveDebounced("itemPrefs_v1", itemPreferences) } }
    var pastMeals:             [LocalPastMeal]      = [] { didSet { pastMealsRevision &+= 1; saveDebounced(DBKey.pastMeals.rawValue, pastMeals) } }
    var plannedMeals: [PlannedMeal] = [] {
        didSet {
            invalidateReservedKeys()   // perf: reserved-ingredient cache follows the planner
            if isLoadingFromDisk { return }
            if isStamping { return }
            planRevision &+= 1
            if !isApplyingHouseholdRemote {
                isStamping = true
                let changedIDs = stampChanged(&plannedMeals, against: oldValue)
                isStamping = false
                let mutation = StoreMutationRecorder.delta(
                    oldIDs: Set(oldValue.map(\.id)), currentIDs: Set(plannedMeals.map(\.id)),
                    changedIDs: changedIDs, entityType: .plannedMeal)
                guard authorizeHouseholdMutation(mutation.operations) else {
                    isStamping = true
                    plannedMeals = oldValue
                    isStamping = false
                    return
                }
                let goneIDs = mutation.removedIDs
                for id in goneIDs { pendingMealTombstones.insert(id.uuidString) }
                clearPendingTombstones(Set(plannedMeals.map(\.id)).subtracting(mutation.oldIDs), \.pendingMealTombstones)
                recordHouseholdTombstones(goneIDs)
                if !goneIDs.isEmpty { persistHouseholdTombstones() }
                HouseholdSync.shared.enqueueBatch(mutation.operations)
            }
            saveDebounced(DBKey.plannedMeals.rawValue, plannedMeals)
            pushHouseholdDebounced()
        }
    }
    var savedGeneratedRecipes: [GeneratedRecipe] = [] {
        didSet {
            if isLoadingFromDisk { return }
            if isStamping { return }
            recipeRevision &+= 1
            if !isApplyingHouseholdRemote {
                isStamping = true
                let changedIDs = stampChanged(&savedGeneratedRecipes, against: oldValue)
                isStamping = false
                let mutation = StoreMutationRecorder.delta(
                    oldIDs: Set(oldValue.map(\.id)), currentIDs: Set(savedGeneratedRecipes.map(\.id)),
                    changedIDs: changedIDs, entityType: .generatedRecipe)
                guard authorizeHouseholdMutation(mutation.operations) else {
                    isStamping = true
                    savedGeneratedRecipes = oldValue
                    isStamping = false
                    return
                }
                let oldIDs = mutation.oldIDs
                let goneIDs = mutation.removedIDs
                for id in goneIDs { pendingGenRecipeTombstones.insert(id.uuidString) }
                clearPendingTombstones(Set(savedGeneratedRecipes.map(\.id)).subtracting(mutation.oldIDs), \.pendingGenRecipeTombstones)
                recordHouseholdTombstones(goneIDs)
                if !goneIDs.isEmpty { persistHouseholdTombstones() }
                HouseholdSync.shared.enqueueBatch(mutation.operations)
                let rNew = Dictionary(keepingLastValues: savedGeneratedRecipes.map { ($0.id, $0) })
                for id in changedIDs { if let it = rNew[id] { HouseholdSync.shared.emitActivity(oldIDs.contains(id) ? .recipeUpdated : .recipeAdded, itemName: it.title) } }
            }
            saveDebounced(DBKey.savedGeneratedRecipes.rawValue, savedGeneratedRecipes)
            pushHouseholdDebounced()
        }
    }
    var priceHistory:          [PriceRecord]        = [] {
        didSet {
            guard !isLoadingFromDisk else { return }
            GrowthDatabase.shared.applyDelta(current: priceHistory, previous: oldValue,
                                             collection: .priceHistory)
        }
    }
    var itemStoreHistory:      [String: String]     = [:] { didSet { saveDebounced("itemStoreHistory_v1", itemStoreHistory) } }
    var consumptionLog:        [ConsumptionRecord]  = [] {
        didSet {
            guard !isLoadingFromDisk else { return }
            GrowthDatabase.shared.applyDelta(current: consumptionLog, previous: oldValue,
                                             collection: .consumptionLog)
        }
    }   // close-the-loop #1
    var displayName: String = "" { didSet { ud.set(displayName, forKey: "guestName") } }
    var groceryDayOfWeek: Int = 6 { didSet { ud.set(groceryDayOfWeek, forKey: DBKey.groceryDay.rawValue) } }
    var quizCompleted: Bool = false { didSet { ud.set(quizCompleted, forKey: "quizCompleted") } }
    // Kitchen Goals — the user's chosen staples drive a meaningful stock % (see stockPercent).
    var stockGoalsConfigured: Bool = false { didSet { ud.set(stockGoalsConfigured, forKey: "stockGoalsConfigured") } }
    var stockStaples: [String] = [] { didSet { saveDebounced("stockStaples_v1", stockStaples) } }

    init() {
        if let tombstones = LocalDatabase.shared.load(HouseholdTombstoneState.self,
                                                       key: DBKey.householdTombstones.rawValue) {
            pendingInvTombstones = tombstones.inventory
            pendingGroTombstones = tombstones.grocery
            pendingUserRecipeTombstones = tombstones.userRecipes
            pendingGenRecipeTombstones = tombstones.generatedRecipes
            pendingMealTombstones = tombstones.plannedMeals
            householdTombstoneRevision = tombstones.revision
            householdTombstoneDeletedAt = tombstones.deletedAt
        }
        load()
    }

    // #2: encode ONCE and reuse the same Data for both the disk write and the
    //     same-session UserDefaults mirror (was encoding the whole array twice).
    // #3: UserDefaults isn't meant for large blobs (degrades/refuses past ~1MB), so
    //     skip the UD mirror above a threshold — disk is the source of truth, and
    //     loadDecoded() falls back to disk when the mirror is absent.
    private static let udMirrorMaxBytes = 256 * 1024   // 256KB
    // #4 — Debounced batched save. didSet handlers mark a key dirty and schedule a flush
    // instead of re-encoding the whole array on every single mutation. A 30-item receipt
    // Collection writes are coalesced by a dedicated collaborator so GuestDataStore owns
    // business state, not debounce-task bookkeeping. The final value for each key wins.
    /// Force any pending debounced saves to disk immediately (called on background/terminate).
    func flushPendingSaves() { persistenceScheduler.flush() }
    private func save<T: Encodable>(_ key: String, value: T) {
        // Encoding is deliberately owned by LocalDatabase's utility queue. Encoding here
        // ran on MainActor after the debounce and still froze large receipt/recipe batches.
        LocalDatabase.shared.save(value, key: key)
        // Collection files are authoritative. Removing a stale preferences mirror also keeps
        // cfprefsd out of the large-value path and makes future launches use background hydration.
        ud.removeObject(forKey: key)
    }
    /// Debounced variant of `save` for hot, frequently-mutated collections (#4).
    /// Takes the value directly (NOT an autoclosure): in a didSet the property is already in
    /// scope, so the value is evaluated at the call site and captured as a plain constant —
    /// the registration closure then only touches `self` via [weak self], which avoids the
    /// "reference to property … requires explicit 'self'" escaping-closure error.
    private func saveDebounced<T: Encodable>(_ key: String, _ value: T) {
        // LAG FIX: while load() hydrates from disk there is nothing new to persist —
        // scheduling a save here would re-encode every collection we just decoded.
        // DATA-LOSS FIX: before the first hydration completes the in-memory collections are
        // empty placeholders. Persisting them would overwrite the saved file with a partial array.
        if isLoadingFromDisk || !hasCompletedInitialHydration { return }
        persistenceScheduler.schedule(key: key) { [weak self] in self?.save(key, value: value) }
    }
    private func loadDecoded<T: Decodable>(_ key: String, as type: T.Type) -> T? {
        // Prefer the UD mirror (fast); fall back to the disk file for large values
        // that intentionally skip the mirror (#3).
        if let data = ud.data(forKey: key),
           let decoded = try? JSONDecoder().decode(type, from: data) {
            return decoded
        }
        return LocalDatabase.shared.load(type, key: key)
    }
    /// Corruption-tolerant array load (#6): decodes each element independently so a single
    /// malformed record is skipped instead of discarding the entire collection. Falls back
    /// to the disk file (also element-skipping) when the fast UD mirror is absent.
    private func loadDecodedArray<Element: Decodable>(_ key: String, of type: Element.Type) -> [Element] {
        if let data = ud.data(forKey: key), let arr = SafeDecode.array(Element.self, from: data) {
            return arr
        }
        return LocalDatabase.shared.loadArray(Element.self, key: key) ?? []
    }
    private func load() {
        // Small preference scalars are safe to make available immediately. Growth-heavy arrays
        // are decoded from their files away from MainActor, allowing the first frame to render.
        displayName           = ud.string(forKey: "guestName") ?? ""
        quizCompleted         = ud.bool(forKey: "quizCompleted")
        cookingProfile        = (ud.data(forKey: DBKey.cookingProfile.rawValue).flatMap { try? JSONDecoder().decode(UserCookingProfile.self, from: $0) }) ?? UserCookingProfile()
        groceryDayOfWeek      = ud.integer(forKey: DBKey.groceryDay.rawValue) == 0 ? 6 : ud.integer(forKey: DBKey.groceryDay.rawValue)
        stockGoalsConfigured  = ud.bool(forKey: "stockGoalsConfigured")
        Task { [weak self] in
            let snapshot = await Task.detached(priority: .userInitiated) {
                GuestDataDiskSnapshot.read()
            }.value
            self?.applyInitialSnapshot(snapshot)
        }
    }

    private func applyInitialSnapshot(_ snapshot: GuestDataDiskSnapshot) {
        // Drop anything scheduled against the empty launch placeholders.
        persistenceScheduler.cancel()
        isLoadingFromDisk = true
        defer {
            isLoadingFromDisk = false
            hasCompletedInitialHydration = true
            inventoryRevision &+= 1
            groceryRevision &+= 1
            recipeRevision &+= 1
            planRevision &+= 1
            if drainAfterHydration {
                drainAfterHydration = false
                drainPendingUsedItems()
            }
        }
        let migratedInventory = DBMigrations.migrateInventory(snapshot.inventory.filter {
            !$0.name.trimmingCharacters(in: .whitespaces).isEmpty
        })
        let consolidatedInventory = Self.consolidatedInventory(migratedInventory)
        inventoryItems = consolidatedInventory
        // Repair historical duplicate rows once and propagate the removed identities as
        // tombstones. The retained row already contains their combined quantity, so a stale
        // household snapshot cannot restore the duplicate and count it twice.
        let retainedInventoryIDs = Set(consolidatedInventory.map(\.id))
        let consolidatedAwayIDs = Set(migratedInventory.lazy.map(\.id).filter {
            !retainedInventoryIDs.contains($0)
        })
        if !consolidatedAwayIDs.isEmpty {
            pendingInvTombstones.formUnion(consolidatedAwayIDs.map(\.uuidString))
            recordHouseholdTombstones(consolidatedAwayIDs)
            persistHouseholdTombstones()
            LocalDatabase.shared.save(consolidatedInventory, key: DBKey.inventoryItems.rawValue)
        }
        groceryItems = DBMigrations.migrateGrocery(snapshot.grocery.filter {
            !$0.name.trimmingCharacters(in: .whitespaces).isEmpty
        })
        itemPreferences = snapshot.preferences
        pastMeals = DBMigrations.migratePastMeals(snapshot.pastMeals)
        plannedMeals = snapshot.plannedMeals
        savedGeneratedRecipes = snapshot.generatedRecipes
        userRecipes = DBMigrations.migrateRecipes(snapshot.userRecipes)
        userSubstitutions = snapshot.substitutions
        priceHistory = snapshot.prices
        itemStoreHistory = snapshot.storeHistory
        consumptionLog = snapshot.consumption
        stockStaples = snapshot.staples
        pruneRetainedData()
        // One-time migration from the legacy whole-array JSON files. Future mutations update
        // independent SQLite rows and no longer rewrite an ever-growing history document.
        GrowthDatabase.shared.reconcile(priceHistory, collection: .priceHistory)
        GrowthDatabase.shared.reconcile(consumptionLog, collection: .consumptionLog)
        shrinkOversizedPhotosIfNeeded()
    }

    /// One-time (and self-limiting) pass that downscales camera-original photos saved by
    /// older builds. Encoding happens off-main; only changed rows are swapped back in. Photos
    /// are local-only, so the swap is applied without stamping household changes.
    private func shrinkOversizedPhotosIfNeeded() {
        let threshold = StoredPhoto.migrationThresholdBytes
        let recipePhotos = userRecipes.compactMap { r -> (UUID, Data)? in
            guard let d = r.imageData, d.count > threshold else { return nil }; return (r.id, d)
        }
        let itemPhotos = inventoryItems.compactMap { i -> (UUID, Data)? in
            guard let d = i.imageData, d.count > threshold else { return nil }; return (i.id, d)
        }
        guard !recipePhotos.isEmpty || !itemPhotos.isEmpty else { return }
        Task { [weak self] in
            let (recipes, items) = await Task.detached(priority: .utility) {
                (Dictionary(recipePhotos.map { ($0.0, StoredPhoto.prepared($0.1)) }, uniquingKeysWith: { a, _ in a }),
                 Dictionary(itemPhotos.map { ($0.0, StoredPhoto.prepared($0.1)) }, uniquingKeysWith: { a, _ in a }))
            }.value
            guard let self else { return }
            let wasRemote = self.isApplyingHouseholdRemote
            self.isApplyingHouseholdRemote = true
            defer { self.isApplyingHouseholdRemote = wasRemote }
            if !recipes.isEmpty {
                self.userRecipes = self.userRecipes.map { r in
                    guard let small = recipes[r.id] else { return r }
                    var copy = r; copy.imageData = small; return copy
                }
            }
            if !items.isEmpty {
                self.inventoryItems = self.inventoryItems.map { i in
                    guard let small = items[i.id] else { return i }
                    var copy = i; copy.imageData = small; return copy
                }
            }
        }
    }

    // MARK: - Retention (#8)
    // Keep storage and per-write cost bounded. consumptionLog was already capped to 1000;
    // this also trims price history to the most recent 365 days, and the per-item store
    // history map to its most recent entries.
    private func pruneRetainedData() {
        let now = Date()
        let yearAgo = now.addingTimeInterval(-365 * 86400)
        let trimmedPrices = priceHistory.filter { $0.date >= yearAgo }
        if trimmedPrices.count != priceHistory.count { priceHistory = trimmedPrices }
        if consumptionLog.count > 1000 { consumptionLog = Array(consumptionLog.suffix(1000)) }
    }

    // Auto-sync low inventory items to grocery list
    func syncLowStockToGrocery() {
        let low = inventoryItems.filter { $0.isLow }
        var addedCount = 0
        // Build the set of existing grocery names ONCE (normalized) instead of re-scanning +
        // re-lowercasing the whole grocery list for every low item (#2).
        var existing = Set(groceryItems.map { DBNormalize.key($0.name) })
        for item in low {
            let key = DBNormalize.key(item.name)
            if !existing.contains(key) {
                groceryItems.append(LocalGroceryItem(name: item.name, isChecked: false, isRecommended: true))
                existing.insert(key)
                addedCount += 1
            }
        }
        // #1 — also pull in items predicted to run out within 3 days from learned usage.
        for item in itemsRunningOutSoon(within: 3) {
            let key = DBNormalize.key(item.name)
            if !existing.contains(key) {
                groceryItems.append(LocalGroceryItem(name: item.name, isChecked: false, isRecommended: true))
                existing.insert(key)
                addedCount += 1
            }
        }
        // Confirm the silent action so it doesn't feel like unexplained magic (#13).
        if addedCount > 0 {
            let n = addedCount
            Task { @MainActor in
                ToastCenter.shared.info(n == 1 ? "Added a running-low item to your list"
                                                : "Added \(n) running-low items to your list")
            }
        }
        scheduleNotificationsIfNeeded()
    }

    // Push notifications for low/out-of-stock items.
    // #4: Debounced — bulk edits (e.g. a 30-item receipt import) would otherwise call
    // removeAllPendingNotificationRequests + reschedule once per item. Coalesce to one
    // pass ~0.6s after the last change.
    private var notifyDebounce: Task<Void, Never>? = nil
    func scheduleNotificationsIfNeeded() {
        notifyDebounce?.cancel()
        notifyDebounce = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 600_000_000)
            guard !Task.isCancelled else { return }
            performNotificationScheduling()
        }
    }

    private func performNotificationScheduling() {
        let center   = UNUserNotificationCenter.current()
        let snapshot = inventoryItems   // capture on @MainActor before entering non-isolated closure
        center.getNotificationSettings { settings in
            guard settings.authorizationStatus == .authorized else { return }
            // Only clear THIS scheduler's own request. Using removeAllPendingNotificationRequests()
            // here wiped every reminder the DailyBriefNotificationManager had scheduled (expiry,
            // cook suggestion, staples, prep, daily brief) every time inventory changed — so those
            // reminders never survived to fire outside the app. Scope the removal to "lowStock".
            center.removePendingNotificationRequests(withIdentifiers: ["lowStock"])
            let outOfStock  = snapshot.filter { $0.effectiveLevel == 0 }
            let low         = snapshot.filter { $0.isLow }
            var messages: [String] = []
            if !outOfStock.isEmpty {
                messages.append("\(outOfStock.map(\.name).joined(separator: ", ")) – out of stock")
            }
            if !low.isEmpty {
                messages.append("\(low.map(\.name).joined(separator: ", ")) – running low")
            }
            guard !messages.isEmpty else { return }

            let content = UNMutableNotificationContent()
            content.title = "Stocked. Kitchen Alert"
            content.body  = messages.joined(separator: "\n")
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 2, repeats: false)
            let req = UNNotificationRequest(identifier: "lowStock", content: content, trigger: trigger)
            center.add(req, withCompletionHandler: nil)
        }
    }

    func requestNotificationPermission() {
        // Permission UI is coordinated centrally so it is never requested before an active,
        // visible scene exists. This method remains for older call sites, but behaves like an
        // explicit user action rather than a launch-time side effect.
        NotificationPermissionCoordinator.promptFromUserAction()
    }

    // MARK: - Nuclear clear — wipes every byte of stored data
    @discardableResult func clearAll() -> Bool {
        do { try StockedPhoneWatchBridge.shared.invalidateKitchen() }
        catch { ToastCenter.shared.warning(error.localizedDescription, duration: 6); return false }
        mutationScheduler.cancelAll()
        WidgetBridge.invalidateForErase()
        HouseholdSync.shared.resetForLocalErase()
        HouseholdCloudKit.shared.leaveHousehold()
        // ── 0. Stop any in-flight debounced save FIRST ───────────────
        // A save queued moments before this call (e.g. from a recent edit) would otherwise
        // fire its flush AFTER we wipe disk below and write the old data straight back — a
        // silent resurrection. Cancel the pending flush and drop the dirty queue so nothing we
        // are about to clear gets persisted again.
        persistenceScheduler.cancel()

        // ── 1. In-memory state ───────────────────────────────────────
        inventoryItems        = []
        groceryItems          = []
        pastMeals             = []
        plannedMeals          = []
        savedGeneratedRecipes = []
        userRecipes           = []
        userSubstitutions     = []
        itemPreferences       = [:]
        priceHistory          = []
        itemStoreHistory      = [:]
        displayName           = ""
        groceryDayOfWeek      = 6
        cookingProfile        = UserCookingProfile()
        quizCompleted         = false

        // Resetting the observable collections above intentionally fires their didSet hooks.
        // Cancel those newly queued empty-state writes before deleting the backing stores so
        // Clear All leaves no delayed persistence work behind.
        persistenceScheduler.cancel()

        // ── 2. Wipe entire UserDefaults domain — catches every key ───
        if let bundleID = Bundle.main.bundleIdentifier {
            ud.removePersistentDomain(forName: bundleID)
            ud.synchronize()
        }

        // ── 3. Recipe suggestion cache ───────────────────────────────
        UserDefaults.standard.removeObject(forKey: "onlineRecipesCache_v2")
        UserDefaults.standard.removeObject(forKey: "onlineRecipesOpenCount")

        // ── 4. Rating/preference weights (SurpriseRecipeEngine) ──────
        UserDefaults.standard.removeObject(forKey: "ratingWeights_v1")

        // ── 4b. On-disk JSON store (THE missing wipe) ────────────────
        // Large collections (inventory past the UserDefaults mirror cap) live ONLY as JSON
        // files in the app's Documents directory via LocalDatabase — the UserDefaults domain
        // wipe above never touches them. Without this, clearing empties the arrays in memory
        // but the next load() re-reads the on-disk blobs and everything comes back. Wiping the
        // file store here is what makes "Clear All Data" and "Erase and Exit" actually stick.
        LocalDatabase.shared.deleteAll()

        // ── 5. iCloud Key-Value Store ─────────────────────────────────
        let kvStore = NSUbiquitousKeyValueStore.default
        for key in kvStore.dictionaryRepresentation.keys {
            kvStore.removeObject(forKey: key)
        }
        kvStore.synchronize()

        // ── 6. iCloud Document backup ─────────────────────────────────
        let fm = FileManager.default
        if let iCloudURL = fm.url(forUbiquityContainerIdentifier: nil)?
            .appendingPathComponent("Documents/stocked_backup.json") {
            try? fm.removeItem(at: iCloudURL)
        }

        // ── 7. Temp files ─────────────────────────────────────────────
        let tmpDir = fm.temporaryDirectory
        if let tmpFiles = try? fm.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil) {
            tmpFiles.filter { $0.lastPathComponent.hasPrefix("stocked") }
                    .forEach { try? fm.removeItem(at: $0) }
        }

        // ── 8. Feature stores (FR-01 fix, point 5) ────────────────────
        // The 8 feature collections (leftovers, family, events, shared costs, store layouts,
        // harvests, labels, takeout) live as their own singletons. Their FILES were wiped by
        // deleteAll() above, but the in-memory arrays weren't — and the next mutation/flush would
        // re-persist them. Reset the live singletons so a cleared kitchen can't come back.
        FeatureSync.shared.wipeAll()
        CommunityPriceWatchStore.shared.clear()
        do {
            try FreeKitchenLocalReset.clearAllConnections()
            UserDefaults.standard.removeObject(forKey: "stocked.freeConnections.resetWarning.v1")
        } catch {
            UserDefaults.standard.set("Some saved connection keys could not be removed. Unlock this device and retry removal in Free Kitchen Connections.", forKey: "stocked.freeConnections.resetWarning.v1")
        }
        SyncConflictLog.shared.clear()
        InventoryOpenedHistory.shared.clear()
        return true
    }

    func addGroceryItem(name rawName: String) {
        guard HouseholdSync.shared.myCanEdit else { return }
        guard let draft = GroceryEntryPolicy.draft(rawName) else {
            ToastCenter.shared.warning("Enter an item with a valid quantity.")
            return
        }
        let name = draft.name
        let key = GroceryConsolidator.normalizeKey(name)
        if let index = groceryItems.firstIndex(where: {
            GroceryConsolidator.normalizeKey($0.name) == key &&
                GroceryEntryPolicy.compatibleSize($0.sizeText, draft.sizeText)
        }) {
            guard HouseholdSync.shared.authorize(.groceryEdit) else { return }
            guard let quantity = GroceryEntryPolicy.adding(draft.quantity, to: groceryItems[index].quantity) else {
                ToastCenter.shared.warning("That quantity is too large.")
                return
            }
            var updated = groceryItems[index]
            updated.quantity = quantity
            updated.isChecked = false
            groceryItems[index] = updated
            return
        }
        guard HouseholdSync.shared.authorize(.groceryAdd) else { return }
        let inventoryKey = Self.mergeKey(name)
        if !inventoryKey.isEmpty,
           let have = inventoryItems.first(where: { Self.mergeKey($0.name) == inventoryKey && $0.level > 0.15 }) {
            let count = have.quantity
            ToastCenter.shared.success(count > 1
                ? "Heads up — you already have \(count) \(have.name.displayNormalized) in stock"
                : "Heads up — \(have.name.displayNormalized) is already in stock")
        }
        AppAnalytics.shared.log(.groceryItemAdded)
        groceryItems.append(LocalGroceryItem(quantity: draft.quantity, name: name,
            isChecked: false, sizeText: draft.sizeText))
    }
    func renameInventoryItem(id: UUID, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        var l = inventoryItems
        if let i = l.firstIndex(where: { $0.id == id }) { l[i].name = trimmed }
        inventoryItems = l
        Task { @MainActor in DatabaseSyncBus.shared.publish(.inventoryItemUpdated(name: trimmed)) }
    }
    func renameGroceryItem(id: UUID, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        var l = groceryItems
        if let i = l.firstIndex(where: { $0.id == id }) { l[i].name = trimmed }
        groceryItems = l
    }
    func updateGroceryQty(id: UUID, qty: Int) {
        var l = groceryItems
        if let i = l.firstIndex(where: { $0.id == id }) { l[i].quantity = max(1, qty) }
        groceryItems = l
    }
    func toggleGrocery(id: UUID) {
        if let i = groceryItems.firstIndex(where: { $0.id == id }) {
            groceryItems[i].isChecked.toggle()
            if groceryItems[i].isChecked { AppAnalytics.shared.log(.groceryItemChecked) }
        }
    }
    func removeGrocery(id: UUID) {
        groceryItems.removeAll { $0.id == id }
    }

    /// #4 — canonical set of lowercased names currently in stock (level > 0). One place
    /// for "do I already have this?" so callers don't rebuild it inconsistently.
    var inStockNameSet: Set<String> {
        // Memoized: rebuilt only after the inventory changes (see invalidateStockMatches).
        // The Discover rails and recipe badges read this repeatedly per render.
        if let hit = inStockNamesCache { return hit }
        // WAS: `$0.level > 0` — the RAW level, which ignores the expiry-decay
        // adjustment in `effectiveLevel`. That is why the Daily Brief and the
        // Discover badges disagreed with Inventory about what was on hand.
        // NOW: the shared available-item rule (effectiveLevel above the floor).
        let set = KitchenAvailability.availableNames(in: inventoryItems)
        inStockNamesCache = set
        return set
    }

    /// #5 — push a recipe's ingredients to the grocery list: skip anything already in
    /// stock, consolidate duplicates (bump quantity + append the recipe as a source),
    /// and tag new lines with the recipe. Skips ingredients marked optional. Returns the
    /// number of NEW lines added (0 = everything was already on the list or in stock).
    @discardableResult
    /// #C4/#GQ — scale-aware AND quantity-aware: each ingredient contributes its own count
    /// ("4 onions" adds 4, not 1), multiplied by the serving scale. Measured ingredients
    /// ("2 cups flour", "14 oz sauce") add as ONE unit to buy but carry their size for
    /// display. Merging into an existing row sums counts, so Recipe A's 4 onions plus
    /// Recipe B's 3 plus a manual 1 shows 8.
    func addRecipeIngredientsToGrocery(_ ingredients: [RecipeIngredient], recipeName: String, scale: Double = 1) -> Int {
        let recipe = recipeName.trimmingCharacters(in: .whitespaces)
        let rid = userRecipes.first(where: { $0.title == recipe })?.id.uuidString ?? ""   // #9
        let inStock = inStockNameSet
        var added = 0
        for ing in ingredients where !ing.isOptional {
                let n = ing.name.trimmingCharacters(in: .whitespaces)
                guard !n.isEmpty else { continue }
                let low = n.lowercased()
                if KitchenAvailability.isPresent(low, inNames: inStock) { continue }
                var contribution = Self.groceryContribution(for: ing, scale: scale)
                // Amounts baked into the ingredient NAME ("6 corn tortillas", "14 oz jar
                // Enchilada sauce") split apart here so the stored name is clean and the
                // count/size land in their proper fields.
                var cleanName = n
                let parsed = GroceryNameParser.parse(n)
                if parsed.name != n {
                    cleanName = parsed.name
                    if let c = parsed.count, contribution.count <= Int(scale.rounded(.up)) {
                        contribution.count = max(1, Int((Double(c) * scale).rounded(.up)))
                    }
                    if contribution.sizeText.isEmpty { contribution.sizeText = parsed.sizeText }
                }
                let key = GroceryConsolidator.normalizeKey(cleanName)
                if let idx = groceryItems.firstIndex(where: { GroceryConsolidator.normalizeKey($0.name) == key }) {
                    groceryItems[idx].quantity += contribution.count
                    if groceryItems[idx].sizeText.isEmpty, !contribution.sizeText.isEmpty {
                        groceryItems[idx].sizeText = contribution.sizeText
                    }
                    if !recipe.isEmpty, !groceryItems[idx].recipeSource.contains(recipe) {
                        groceryItems[idx].recipeSource += groceryItems[idx].recipeSource.isEmpty ? recipe : ", \(recipe)"
                    }
                    if groceryItems[idx].recipeId.isEmpty { groceryItems[idx].recipeId = rid }   // #9
                } else {
                    var item = LocalGroceryItem(name: cleanName, isChecked: false, recipeSource: recipe, recipeId: rid)
                    item.quantity = contribution.count
                    item.sizeText = contribution.sizeText
                    groceryItems.append(item)
                    added += 1
                }
        }
        return added
    }

    /// How an ingredient lands on the grocery list: a whole-unit count plus an optional
    /// measured size string. "4 onions" → (4, ""). "2 large eggs" → (2, ""). "14 oz
    /// enchilada sauce" → (1, "14 oz"): you buy one can, sized 14 oz. Counts multiply by
    /// the serving scale and round up; everything defaults to (1, "").
    nonisolated static func groceryContribution(for ing: RecipeIngredient, scale: Double)
        -> (count: Int, sizeText: String) {
        let measuredUnits: Set<String> = ["g","kg","oz","lb","lbs","ml","l","cup","cups","tbsp","tsp",
                                          "quart","quarts","pint","pints","gallon","gallons","fl oz",
                                          "gram","grams","ounce","ounces","pound","pounds","liter","liters"]
        let unit = (ing.unit ?? "").lowercased().trimmingCharacters(in: .whitespaces)
        // Numeric amount: structured quantity first, else leading number in the amount string.
        var qty = ing.quantity
        if qty == nil {
            let amt = ing.amount.trimmingCharacters(in: .whitespaces)
            if let match = amt.split(separator: " ").first, let d = Double(match) { qty = d }
        }
        if !unit.isEmpty, measuredUnits.contains(unit) {
            // Measured → one unit to buy; the size travels for display.
            let size = ing.amount.trimmingCharacters(in: .whitespaces)
            return (max(1, Int(scale.rounded(.up))), size)
        }
        if let q = qty, q > 0, q <= 50 {   // sanity cap: "500 g" mis-parsed as count stays 1
            return (max(1, Int((q * scale).rounded(.up))), "")
        }
        return (max(1, Int(scale.rounded(.up))), "")
    }
    /// Normalized titles of saved recipes — for de-duping online results (#4).
    var savedRecipeTitles: Set<String> {
        Set(userRecipes.filter(\.belongsToMyCollection).map { OnlineRecipeFacts.normalizedTitle($0.title) })
    }

    /// Import an online recipe into My Collection with STRUCTURED ingredient fields (#5):
    /// each free-text measure ("1 cup, chopped") is parsed into amount/unit/name so scaling
    /// and grocery consolidation work on imported recipes just like hand-entered ones.
    /// Save an AI-generated recipe into the user's collection (the same list that powers Saved,
    /// Favorites, Cooked, and Collections). Converts the GeneratedRecipe into a UserRecipe so it
    /// shows up everywhere user recipes do, rather than living in a separate generated-only list.
    /// Returns the new recipe's id, or the existing one if a recipe with the same title is saved.
    @discardableResult
    func saveGeneratedRecipe(_ r: GeneratedRecipe) -> UUID {
        if let existing = userRecipes.first(where: {
            OnlineRecipeFacts.normalizedTitle($0.title) == OnlineRecipeFacts.normalizedTitle(r.title)
        }) {
            if !existing.belongsToMyCollection { var saved = existing; saved.collectionSavedByUser = true; updateUserRecipe(saved) }
            return existing.id
        }

        // Conversion moved to RecipeAdapter — it was duplicated here and in
        // importOnlineRecipe, and the classifier needs the same shape.
        let saved = RecipeAdapter.userRecipe(from: r, persistentID: UUID())
        addUserRecipe(saved)
        RecipeInterest.shared.record(category: "generated", area: saved.cuisine,
                                     ingredients: saved.ingredients.map(\.name), event: .saved)
        return saved.id
    }

    /// Returns the new recipe's id (or the existing one if already saved by title).
    @discardableResult
    func importOnlineRecipe(_ recipe: OnlineRecipe) -> UUID {
        if let existing = userRecipes.first(where: {
            OnlineRecipeFacts.normalizedTitle($0.title) == OnlineRecipeFacts.normalizedTitle(recipe.title)
        }) {
            if !existing.belongsToMyCollection { var saved = existing; saved.collectionSavedByUser = true; updateUserRecipe(saved) }
            return existing.id
        }

        // Conversion moved to RecipeAdapter (shared with the classification pool
        // and with saveGeneratedRecipe).
        let saved = RecipeAdapter.userRecipe(from: recipe, persistentID: UUID())
        addUserRecipe(saved)
        RecipeInterest.shared.record(category: recipe.category, area: recipe.area,
                                     ingredients: saved.ingredients.map(\.name), event: .saved)
        return saved.id
    }

    /// Seed a starter set of pantry/fridge staples (App #3 onboarding). Skips anything the
    /// user already has, so it's safe to call more than once. Returns how many were added.
    @discardableResult
    func seedStarterStaples() -> Int {
        var added = 0
        for seed in StarterStaples.all {
            let low = seed.name.lowercased()
            let exists = inventoryItems.contains { $0.name.lowercased() == low }
            if exists { continue }
            var item = LocalInventoryItem(name: seed.name, level: 1.0, zone: seed.zone)
            item.quantity = 1
            addInventoryItem(item)
            added += 1
        }
        return added
    }

    /// Re-insert exact deleted records for undo (#251) — no merge, no level reset, so the
    /// restored item is byte-for-byte what the user had. Skips any id already present.
    func restoreInventoryItems(_ items: [LocalInventoryItem]) {
        let existing = Set(inventoryItems.map(\.id))
        let toAdd = items.filter { !existing.contains($0.id) }
        guard !toAdd.isEmpty else { return }
        inventoryItems.append(contentsOf: toAdd)
    }

    func addInventoryItem(_ item: LocalInventoryItem) {
        AppAnalytics.shared.log(.itemAdded)
        // One automatic Meals Ready Now generation after this addition batch settles.
        // Receipt/grocery imports call this method repeatedly, so the coordinator
        // debounces those calls into one AI request and stores the successful recipe.
        MealsReadyNowGenerator.shared.inventoryDidChange(store: self)
        Task { @MainActor in
            DatabaseSyncBus.shared.publish(.inventoryItemAdded(name: item.name))
            StockedKnowledgeBase.shared.learnFromInventoryItem(name: item.name)
        }
        // #2/#18/#20 — Smart merge: if an equivalent item already exists (same
        // normalized name AND compatible unit), bump its quantity and refresh
        // metadata rather than creating a duplicate row.
        if let idx = inventoryItems.firstIndex(where: { Self.isSameItem($0, item) }) {
            inventoryItems[idx] = Self.mergingInventoryRows(inventoryItems[idx], item)
            inventoryItems[idx].lastConfirmedAt = Date()
            RetailEnrichmentMaintenance.enqueueInventoryItem(id: inventoryItems[idx].id, store: self)
            return
        }
        var stamped = item
        stamped.lastConfirmedAt = Date()   // freshly added = freshly confirmed
        inventoryItems.append(stamped)
        RetailEnrichmentMaintenance.enqueueInventoryItem(id: stamped.id, store: self)
        // #B4 crowd shelf-life defaults — when the item arrives with no expiry, ask the
        // anonymized crowd DB how long this item typically lasts and fill a sensible
        // default. Applies only if the user still hasn't set a date by the time the
        // suggestion returns; any failure is silent.
        if stamped.expirationDate == nil {
            let newID = stamped.id
            Task { @MainActor [weak self] in
                guard let self,
                      let i = self.inventoryIndex(of: newID),
                      self.inventoryItems[i].expirationDate == nil else { return }
                let suggestion = await CrowdDB.suggest(name: stamped.name)
                let estimate = ShelfLifeEstimator.estimate(
                    name: stamped.name,
                    zone: stamped.storageCategory,
                    from: stamped.purchaseDate ?? Date(),
                    crowdDays: suggestion?.avgShelfLifeDays
                )
                if let date = estimate.date,
                   let currentIndex = self.inventoryIndex(of: newID),
                   self.inventoryItems[currentIndex].expirationDate == nil {
                    var estimated = self.inventoryItems[currentIndex]
                    estimated.expirationDate = date
                    var provenance = estimated.fieldProvenance ?? [:]
                    provenance["expiry"] = FieldProvenance(sourceID: "shelf-life-estimate",
                        sourceName: "Shelf-life estimate", badge: .estimated)
                    estimated.fieldProvenance = provenance
                    self.inventoryItems[currentIndex] = estimated
                }
            }
        } else if let exp = stamped.expirationDate {
            // Contribute this item's real shelf window back to the crowd (opt-out honored
            // inside reportShelfLife). Purchase date defaults to today for a fresh add.
            let bought = stamped.purchaseDate ?? Date()
            let days = exp.timeIntervalSince(bought) / 86400
            let name = stamped.name
            Task { await CrowdDB.reportShelfLife(name: name, days: days) }
        }
    }

    /// #B1 — conservative canonical merge key: case/whitespace/punctuation-insensitive
    /// with a trailing-plural fold, so "Chicken Breasts" merges with "chicken breast".
    /// Deliberately NOT IngredientMatcher.canonical (that maps cheddar→cheese, which is
    /// right for recipe matching but would wrongly merge distinct products in inventory).
    nonisolated static func mergeKey(_ raw: String) -> String {
        var s = raw.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        // Plural fold: drop "es" only after sibilant endings (boxes, dishes, tomatoes
        // stay linguistically wrong but symmetric); otherwise drop a single trailing
        // "s" (pancakes→pancake) while leaving "ss" words (glass) alone.
        if s.count > 4, ["ses", "xes", "zes", "ches", "shes", "oes"].contains(where: { s.hasSuffix($0) }) {
            s = String(s.dropLast(2))
        } else if s.hasSuffix("s"), !s.hasSuffix("ss"), s.count > 3 {
            s = String(s.dropLast(1))
        }
        return s
    }

    /// Inventory identity is conservative but tolerant of incomplete imports. Matching
    /// names merge when their brand, storage, container and known package sizes agree.
    /// A missing fact is enriched by the known row instead of creating a duplicate.
    nonisolated static func isSameItem(_ a: LocalInventoryItem, _ b: LocalInventoryItem) -> Bool {
        guard mergeKey(a.name) == mergeKey(b.name), !mergeKey(a.name).isEmpty else { return false }
        guard a.storageCategory == b.storageCategory, a.isLeftover == b.isLeftover else { return false }
        if a.isLeftover,
           let lhs = a.leftoverMeal?.trimmingCharacters(in: .whitespacesAndNewlines), !lhs.isEmpty,
           let rhs = b.leftoverMeal?.trimmingCharacters(in: .whitespacesAndNewlines), !rhs.isEmpty,
           lhs.caseInsensitiveCompare(rhs) != .orderedSame { return false }
        if let lhs = normalizedInventoryFact(a.brand), let rhs = normalizedInventoryFact(b.brand), lhs != rhs { return false }
        let genericContainers: Set<String> = ["", "item", "items", "unit", "units", "package"]
        let ca = a.containerType.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let cb = b.containerType.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if !genericContainers.contains(ca), !genericContainers.contains(cb), ca != cb { return false }
        let ua = a.sizeUnit?.lowercased() ?? ""
        let ub = b.sizeUnit?.lowercased() ?? ""
        guard !ua.isEmpty, !ub.isEmpty else { return true }
        guard UnitMath.convertible(ua, ub) else { return false }
        guard let aa = a.sizeAmount, let ab = b.sizeAmount,
              let converted = UnitMath.convert(ab, from: ub, to: ua) else { return true }
        return abs(aa - converted) <= max(0.01, aa * 0.01)
    }

    private nonisolated static func normalizedInventoryFact(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = mergeKey(value)
        return normalized.isEmpty ? nil : normalized
    }

    /// Combines equivalent rows while keeping the older stable identity. Package size
    /// describes each container, so it must never be summed alongside container quantity.
    nonisolated static func mergingInventoryRows(_ existing: LocalInventoryItem,
                                                  _ incoming: LocalInventoryItem) -> LocalInventoryItem {
        var merged = existing
        let existingCount = existing.level > 0 ? max(0, existing.quantity) : 0
        let incomingCount = incoming.level > 0 ? max(0, incoming.quantity) : 0
        let (combined, overflow) = existingCount.addingReportingOverflow(incomingCount)
        merged.quantity = overflow ? Int.max : combined
        merged.level = max(existing.level, incoming.level)
        merged.lastConfirmedAt = max(existing.lastConfirmedAt ?? .distantPast,
                                     incoming.lastConfirmedAt ?? .distantPast)
        if merged.lastConfirmedAt == .distantPast { merged.lastConfirmedAt = nil }
        if merged.sizeAmount == nil { merged.sizeAmount = incoming.sizeAmount }
        if merged.sizeUnit == nil { merged.sizeUnit = incoming.sizeUnit }
        if ["", "item", "items", "unit", "units", "package"].contains(merged.containerType.lowercased()),
           !incoming.containerType.isEmpty { merged.containerType = incoming.containerType }
        let manualBrand = InventoryFormPolicy.manualBrandSourceID
        let keepsManualBrand = existing.fieldProvenance?["brand"]?.sourceID == manualBrand
        let takesIncomingManualBrand = !keepsManualBrand && incoming.fieldProvenance?["brand"]?.sourceID == manualBrand
        let takesBrand = !keepsManualBrand && (merged.brand == nil || takesIncomingManualBrand)
        if takesBrand { merged.brand = incoming.brand }
        if let value = incoming.price { merged.price = value }
        if let value = incoming.purchaseDate { merged.purchaseDate = max(merged.purchaseDate ?? .distantPast, value) }
        if let value = incoming.storePurchasedAt { merged.storePurchasedAt = value }
        if let value = incoming.addedBy { merged.addedBy = value }
        if merged.barcode == nil { merged.barcode = incoming.barcode }
        if merged.imageData == nil { merged.imageData = incoming.imageData }
        if let value = incoming.expirationDate { merged.expirationDate = max(merged.expirationDate ?? .distantPast, value) }
        if let badge = incoming.sourceBadge,
           merged.sourceBadge == nil || badge.confidence >= (merged.sourceBadge?.confidence ?? 0) {
            merged.sourceBadge = badge
        }
        if let incomingProvenance = incoming.fieldProvenance {
            var provenance = merged.fieldProvenance ?? [:]
            for (field, candidate) in incomingProvenance {
                if field == "expiry" { continue } // expiry provenance follows the chosen date below
                if field == "brand", !takesBrand { continue }
                if let current = provenance[field],
                   current.badge.confidence > candidate.badge.confidence,
                   current.observedAt >= candidate.observedAt { continue }
                provenance[field] = candidate
            }
            merged.fieldProvenance = provenance
        }
        // Date and provenance must have the same winner; legacy unknown dates stay unknown.
        if let incomingDate = incoming.expirationDate,
           incomingDate > (existing.expirationDate ?? .distantPast) {
            var provenance = merged.fieldProvenance ?? [:]
            provenance["expiry"] = incoming.fieldProvenance?["expiry"]
            merged.fieldProvenance = provenance
        }
        merged.updatedAt = max(existing.updatedAt, incoming.updatedAt)
        return merged
    }

    /// Bounded, stable-order repair used at disk and household boundaries. This fixes
    /// historical duplicates without changing the identity of the first retained row.
    nonisolated static func consolidatedInventory(_ items: [LocalInventoryItem]) -> [LocalInventoryItem] {
        var result: [LocalInventoryItem] = []
        result.reserveCapacity(items.count)
        for item in items {
            if let index = result.firstIndex(where: { isSameItem($0, item) }) {
                result[index] = mergingInventoryRows(result[index], item)
            } else {
                result.append(item)
            }
        }
        return result
    }
    struct InventoryConsumptionUndo {
        let before: LocalInventoryItem
        let after: LocalInventoryItem
        let consumptionID: UUID?
        let openedBefore: Date?
        let openedAfter: Date?
        let groceryBefore: [LocalGroceryItem]
        let groceryAfter: [LocalGroceryItem]
    }

    /// Read the latest row at action time, rather than consuming an outdated row snapshot.
    func consumeInventory(id: UUID, finishAll: Bool) -> InventoryConsumptionUndo? {
        guard HouseholdSync.shared.authorize(.inventoryEdit), let index = inventoryIndex(of: id) else { return nil }
        let before = inventoryItems[index]
        guard let result = InventoryFormPolicy.consumption(quantity: before.quantity,
                level: before.level, finishAll: finishAll) else { return nil }
        // Depletion and low-stock automation can add a recommendation; preflight both domains.
        if (result.level == 0 || result.quantity < (before.parQuantity ?? 0)),
           !GroceryDedup.isDuplicate(before.name, in: groceryItems.map(\.name)),
           !HouseholdSync.shared.authorize(.groceryAdd) {
            ToastCenter.shared.warning("You can edit stock, but adding its shopping reminder needs household permission.")
            return nil
        }
        let groceryBefore = groceryItems
        let openedBefore = InventoryOpenedHistory.shared.openedDate(for: id)
        let previousRecords = Set(consumptionLog.map(\.id))
        var changed = before
        changed.quantity = result.quantity
        changed.level = result.level
        changed.quantityUsed = nil
        changed.lastConfirmedAt = Date()
        inventoryItems[index] = changed
        guard let applied = inventoryIndex(of: id),
              inventoryItems[applied].quantity == changed.quantity,
              inventoryItems[applied].level == changed.level,
              inventoryItems[applied].lastConfirmedAt == changed.lastConfirmedAt else { return nil }
        if result.level == 0 {
            handleDepleted(inventoryItems[index])
            if let openedBefore { InventoryOpenedHistory.shared.undoOpened(id: id, expected: openedBefore) }
        }
        guard let current = inventoryIndex(of: id) else { return nil }
        return InventoryConsumptionUndo(before: before, after: inventoryItems[current],
            consumptionID: consumptionLog.last(where: { !previousRecords.contains($0.id) })?.id,
            openedBefore: openedBefore, openedAfter: InventoryOpenedHistory.shared.openedDate(for: id),
            groceryBefore: groceryBefore, groceryAfter: groceryItems)
    }

    @discardableResult
    func undoInventoryConsumption(_ undo: InventoryConsumptionUndo) -> Bool {
        guard HouseholdSync.shared.authorize(.inventoryEdit), let index = inventoryIndex(of: undo.after.id),
              InventoryFormPolicy.permitsUndo(live: inventoryItems[index], expected: undo.after),
              InventoryFormPolicy.permitsUndo(live: groceryItems, expected: undo.groceryAfter),
              InventoryOpenedHistory.shared.openedDate(for: undo.after.id) == undo.openedAfter else { return false }
        let beforeIDs = Set(undo.groceryBefore.map(\.id))
        let afterIDs = Set(undo.groceryAfter.map(\.id))
        if !afterIDs.subtracting(beforeIDs).isEmpty,
           !HouseholdSync.shared.authorize(.groceryRemove) { return false }
        if !beforeIDs.subtracting(afterIDs).isEmpty,
           !HouseholdSync.shared.authorize(.groceryAdd) { return false }
        if undo.groceryBefore.contains(where: { previous in
            undo.groceryAfter.contains(where: { $0.id == previous.id && $0 != previous })
        }), !HouseholdSync.shared.authorize(.groceryEdit) { return false }
        inventoryItems[index] = undo.before
        guard let applied = inventoryIndex(of: undo.before.id),
              inventoryItems[applied].quantity == undo.before.quantity,
              inventoryItems[applied].level == undo.before.level else { return false }
        if let id = undo.consumptionID { consumptionLog.removeAll { $0.id == id } }
        if groceryItems != undo.groceryBefore { groceryItems = undo.groceryBefore }
        if let date = undo.openedBefore, undo.openedAfter == nil {
            InventoryOpenedHistory.shared.markOpened(id: undo.before.id, at: date,
                activeIDs: Set(inventoryItems.map(\.id)))
        }
        return true
    }

    struct InventoryMoveUndo {
        let source: LocalInventoryItem
        let groceryBefore: [LocalGroceryItem]
        let groceryAfter: [LocalGroceryItem]
        let tombstoneRevision: UInt64
    }

    /// One actor-bound transaction: verify the displayed source and destination before removing stock.
    func moveInventoryToGrocery(expected: LocalInventoryItem) -> InventoryMoveUndo? {
        guard let index = inventoryIndex(of: expected.id), inventoryItems[index] == expected else {
            ToastCenter.shared.warning("This item changed. Open it again before moving it.")
            return nil
        }
        guard canDeleteInventory, HouseholdSync.shared.authorize(.inventoryRemove) else {
            ToastCenter.shared.warning("You don't have permission to remove this household item.")
            return nil
        }
        let groceryBefore = groceryItems
        let exists = GroceryDedup.isDuplicate(expected.name, in: groceryItems.map(\.name))
        if !exists, !HouseholdSync.shared.authorize(.groceryAdd) {
            ToastCenter.shared.warning("Moving this item needs permission to add to the shopping list.")
            return nil
        }
        if !exists { addToGroceryIfMissing(expected.name, recommended: true) }
        guard GroceryDedup.isDuplicate(expected.name, in: groceryItems.map(\.name)) else { return nil }
        inventoryItems.removeAll { $0.id == expected.id }
        guard inventoryIndex(of: expected.id) == nil else { return nil }
        return InventoryMoveUndo(source: expected, groceryBefore: groceryBefore,
            groceryAfter: groceryItems, tombstoneRevision: householdTombstoneRevision)
    }

    @discardableResult
    func undoInventoryMove(_ undo: InventoryMoveUndo) -> Bool {
        guard inventoryIndex(of: undo.source.id) == nil,
              householdTombstoneRevision == undo.tombstoneRevision,
              groceryItems == undo.groceryAfter,
              HouseholdSync.shared.authorize(.inventoryAdd) else { return false }
        let previousIDs = Set(undo.groceryBefore.map(\.id))
        if undo.groceryAfter.contains(where: { !previousIDs.contains($0.id) }),
           !HouseholdSync.shared.authorize(.groceryRemove) { return false }
        inventoryItems.append(undo.source)
        guard inventoryIndex(of: undo.source.id) != nil else { return false }
        if groceryItems != undo.groceryBefore { groceryItems = undo.groceryBefore }
        return true
    }

    func updateInventoryLevel(id: UUID, level: Double) {
        if let i = inventoryIndex(of: id) {   // #5 — O(1) lookup instead of firstIndex scan
            let was = inventoryItems[i].level
            inventoryItems[i].level = level
            inventoryItems[i].lastConfirmedAt = Date()   // #A3 — touching the level confirms it's real
            // Close-the-loop #1/#2 — if it just hit empty, log consumption + restock grocery.
            if was > 0 && level <= 0 { handleDepleted(inventoryItems[i]) }
        }
    }

    /// Freeze an item from the Daily Brief: move it to the Freezer zone and push its expiry out,
    /// since freezing genuinely extends shelf life. Default +60 days; if the item has no expiry
    /// we set one 60 days out so it stops nagging as "expiring". This is a real inventory change,
    /// not a UI-only dismissal.
    func freezeItem(id: UUID, extendDays: Int = 60) {
        guard let i = inventoryIndex(of: id) else { return }
        inventoryItems[i].storageCategory = .freezer
        let base = inventoryItems[i].expirationDate ?? Date()
        inventoryItems[i].expirationDate = base.addingTimeInterval(Double(extendDays) * 86400)
    }

    // MARK: - Daily Brief snooze
    // Lets the user quiet an expiring-soon item for a while without changing the item itself.
    // Stored as id → snooze-until timestamps in UserDefaults so it survives relaunch, and is
    // pruned lazily. The Brief filters items whose snooze is still in the future.
    private var snoozeKey: String { "expiringSnooze_v1" }
    private func snoozeMap() -> [String: Double] {
        (ud.dictionary(forKey: snoozeKey) as? [String: Double]) ?? [:]
    }
    /// Snooze an item from the expiring list for `days` (default 3).
    func snoozeExpiring(id: UUID, days: Int = 3) {
        var map = snoozeMap()
        map[id.uuidString] = Date().addingTimeInterval(Double(days) * 86400).timeIntervalSince1970
        ud.set(map, forKey: snoozeKey)
    }
    /// True while an item is still within its snooze window.
    func isSnoozed(_ id: UUID) -> Bool {
        guard let until = snoozeMap()[id.uuidString] else { return false }
        if until <= Date().timeIntervalSince1970 {
            // Expired snooze — clean it up so the map doesn't grow unbounded.
            var map = snoozeMap(); map[id.uuidString] = nil; ud.set(map, forKey: snoozeKey)
            return false
        }
        return true
    }

    // MARK: - Reserved for planned meals (#B3)

    /// Merge keys of ingredients committed to uncooked planned meals, so surfaces can
    /// show "planned" on items that look free but are spoken for.
    /// Merge keys of ingredients committed to uncooked planned meals. CACHED: the set is
    /// rebuilt lazily after any plannedMeals change instead of per call — inventory rows
    /// ask about it once per row per render, which made the computed version O(rows ×
    /// meals × ingredients) every frame.
    /// @ObservationIgnored REQUIRED — same reason as _pantrySet: this cache is written
    /// inside the reservedIngredientKeys getter (a read). On an @Observable store a
    /// tracked write-on-read during a view's body evaluation schedules another render,
    /// which reads again and rewrites — an unbounded-memory infinite render loop.
    @ObservationIgnored private var reservedKeysCache: Set<String>? = nil
    var reservedIngredientKeys: Set<String> {
        if let cached = reservedKeysCache { return cached }
        var keys = Set<String>()
        for meal in plannedMeals where !meal.isCooked {
            for ing in meal.ingredients {
                let k = Self.mergeKey(ing)
                if !k.isEmpty { keys.insert(k) }
            }
        }
        reservedKeysCache = keys
        return keys
    }
    /// Call whenever plannedMeals changes (didSet) so the next read rebuilds.
    func invalidateReservedKeys() { reservedKeysCache = nil }

    /// Whether this inventory item is an ingredient of an upcoming planned meal.
    func isReservedForMeal(_ item: LocalInventoryItem) -> Bool {
        let key = Self.mergeKey(item.name)
        guard !key.isEmpty else { return false }
        // Loose containment both ways so "chicken" reserves "chicken breast" and vice versa.
        return reservedIngredientKeys.contains(where: { $0.contains(key) || key.contains($0) })
    }

    // MARK: - Waste post-mortem (#D3)

    /// Most recent wasted item this week with no reason recorded — the Daily Brief asks
    /// one short "what happened?" so par levels and coaching can learn from the answer.
    var unexplainedWaste: ConsumptionRecord? {
        let cutoff = Calendar.current.date(byAdding: .day, value: -7, to: Date()) ?? Date()
        return consumptionLog.last(where: { $0.wasted && $0.wasteReason == nil && $0.depletedAt > cutoff })
    }

    func setWasteReason(recordID: UUID, reason: String) {
        if let i = consumptionLog.firstIndex(where: { $0.id == recordID }) {
            consumptionLog[i].wasteReason = reason
        }
    }

    // MARK: - Household role gating (#E3)

    /// Preserve the existing early delete nudge while consuming the same fine-grained policy as
    /// the array mutation boundary. Solo kitchens remain unrestricted through `can`.
    private var canDeleteInventory: Bool {
        HouseholdSync.shared.can(.inventoryRemove)
    }

    // MARK: - Siri "I used X" handoff (#drift)

    /// Names queued by the MarkItemUsedIntent (which runs outside the app's data layer).
    /// Drained on foreground: matching items are marked used (level 0, consumption logged).
    static let pendingUsedKey = "stocked.pendingUsedItems"
    static let pendingAddKey  = "stocked.pendingAddItems"

    func drainPendingUsedItems() {
        // The Siri queue must apply to hydrated data; otherwise the loaded inventory
        // would replace these additions a moment later.
        guard hasCompletedInitialHydration else { drainAfterHydration = true; return }
        drainPendingGroceryAdds()
        let ud = UserDefaults.standard
        // Adds first, then depletions — "add milk, used the old milk" resolves sanely.
        if let adds = ud.stringArray(forKey: Self.pendingAddKey), !adds.isEmpty {
            ud.removeObject(forKey: Self.pendingAddKey)
            var addedNames: [String] = []
            for raw in adds {
                let name = raw.trimmingCharacters(in: .whitespaces)
                guard !name.isEmpty else { continue }
                // Put Siri adds where they belong (milk → Fridge, peas → Freezer) instead of the default zone.
                addInventoryItem(LocalInventoryItem(name: name.displayNormalized,
                                                    zone: ReceiptDatabase.shared.guessZone(for: name)))
                addedNames.append(name.displayNormalized)
            }
            if !addedNames.isEmpty {
                ToastCenter.shared.success(addedNames.count == 1
                    ? "Added \(addedNames[0]) (from Siri)"
                    : "Added \(addedNames.count) items (from Siri)")
            }
        }
        guard let names = ud.stringArray(forKey: Self.pendingUsedKey), !names.isEmpty else { return }
        ud.removeObject(forKey: Self.pendingUsedKey)
        var marked: [String] = []
        for raw in names {
            let key = Self.mergeKey(raw)
            guard !key.isEmpty,
                  let item = inventoryItems.first(where: { Self.mergeKey($0.name) == key && $0.level > 0 })
            else { continue }
            updateInventoryLevel(id: item.id, level: 0)
            marked.append(item.name.displayNormalized)
        }
        if !marked.isEmpty {
            ToastCenter.shared.success(marked.count == 1
                ? "Marked \(marked[0]) as used (from Siri)"
                : "Marked \(marked.count) items as used (from Siri)")
        }
    }

    // MARK: - Staleness / Pantry Check (#A2/#A3 drift-proofing)

    /// Days after which an unconfirmed item is considered stale (the app is no longer
    /// sure it's really in the kitchen). Perishables go stale faster than pantry goods.
    nonisolated static func staleWindowDays(for item: LocalInventoryItem) -> Int {
        switch item.storageCategory {
        case .fridge:  return 10
        case .freezer: return 45
        default:       return 30
        }
    }

    /// The reference date for staleness: last explicit confirmation, else purchase date.
    /// Items with neither are treated as fresh (legacy data shouldn't all flag at once).
    nonisolated static func staleness(of item: LocalInventoryItem) -> Int? {
        guard let anchor = item.lastConfirmedAt ?? item.purchaseDate else { return nil }
        return Calendar.current.dateComponents([.day], from: anchor, to: Date()).day
    }

    /// Whether the app should ask about this item ("Still have this?").
    nonisolated static func isStale(_ item: LocalInventoryItem) -> Bool {
        guard item.level > 0, let days = staleness(of: item) else { return false }
        return days >= staleWindowDays(for: item)
    }

    /// Up to `limit` stale items, most-overdue first — feeds the Daily Brief Pantry Check.
    func staleItems(limit: Int = 3) -> [LocalInventoryItem] {
        inventoryItems
            .filter { Self.isStale($0) && !isSnoozed($0.id) }
            .sorted { (Self.staleness(of: $0) ?? 0) > (Self.staleness(of: $1) ?? 0) }
            .prefix(limit).map { $0 }
    }

    /// Pantry Check "Yes, still have it" — refreshes the confirmation stamp.
    func confirmInventoryItem(id: UUID) {
        if let i = inventoryIndex(of: id) {
            inventoryItems[i].lastConfirmedAt = Date()
        }
    }

    // MARK: - Cook-ahead lifecycle (Cook Now workspace)

    /// Move a planned meal along the cook-ahead lifecycle WITHOUT changing its
    /// planned day or marking it eaten. Cooking early only changes the cook
    /// time; the meal stays on its slot until served.
    func setCookAheadStatus(_ status: CookAheadStatus, for mealID: UUID) {
        guard let i = plannedMeals.firstIndex(where: { $0.id == mealID }) else { return }
        var meal = plannedMeals[i]
        meal.cookAheadStatus = status
        if status == .served { meal.isCooked = true }
        plannedMeals[i] = meal   // didSet handles stamping + sync
    }

    /// Planned meals currently cooked ahead and awaiting a finish-and-serve.
    var cookedAheadMeals: [PlannedMeal] {
        plannedMeals.filter { $0.cookAheadStatus.isCookedAhead }
    }

    func removeInventoryItem(id: UUID) {
        // #E3 — kid household members can't delete inventory; they can still mark items
        // used or add to the grocery list. Silent data loss is worse than a nudge.
        guard canDeleteInventory else {
            ToastCenter.shared.warning("Ask a household adult to delete items")
            return
        }
        // thrown out, not used up. Log it as waste (with its known price) for the Stats view.
        if let item = inventoryItems.first(where: { $0.id == id }),
           item.level > 0, let exp = item.expirationDate, exp < Date() {
            consumptionLog.append(ConsumptionRecord(
                itemName: item.name.lowercased().trimmingCharacters(in: .whitespaces),
                purchasedAt: item.purchaseDate, depletedAt: Date(),
                wasted: true, estimatedValue: item.price))
            if consumptionLog.count > 1000 { consumptionLog = Array(consumptionLog.suffix(1000)) }
        }
        inventoryItems.removeAll { $0.id == id }
    }
    /// #16 Remove several inventory items with an Undo toast. Captures the removed items and
    /// restores them (with their original ids) if the user taps Undo before the toast expires.
    func removeInventoryItems(ids: [UUID], label: String? = nil) {
        // #E3 — same kid-role guard as single deletion.
        guard canDeleteInventory else {
            ToastCenter.shared.warning("Ask a household adult to delete items")
            return
        }
        let removed = inventoryItems.filter { ids.contains($0.id) }
        guard !removed.isEmpty else { return }
        inventoryItems.removeAll { ids.contains($0.id) }
        let msg = label ?? "Removed \(removed.count) item\(removed.count == 1 ? "" : "s")"
        ToastCenter.shared.undo(msg) { [weak self] in
            guard let self else { return }
            self.inventoryItems.append(contentsOf: removed)
        }
    }
    /// #12 Score a set of recipe ingredient names by how many are currently in inventory (0…1).
    /// Uses canonical matching so "roma tomatoes" counts against "tomato". Returns the fraction of
    /// the recipe's ingredients you already have, so callers can rank "cook from what I have".
    func inventoryMatchScore(ingredientNames: [String]) -> Double {
        guard !ingredientNames.isEmpty else { return 0 }
        let have = Set(inventoryItems.filter { $0.level > 0 }.map { IngredientMatcher.canonical($0.name) })
        let haveWords = Set(inventoryItems.filter { $0.level > 0 }
            .flatMap { $0.name.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init) })
        var matched = 0
        for raw in ingredientNames {
            let canon = IngredientMatcher.canonical(raw)
            let words = Set(raw.lowercased().split(whereSeparator: { !$0.isLetter }).map(String.init))
            if have.contains(canon) || !words.isDisjoint(with: haveWords) { matched += 1 }
        }
        return Double(matched) / Double(ingredientNames.count)
    }
    /// Convenience: user recipes ranked best-match first, with their score.
    func userRecipesByAvailability() -> [(recipe: UserRecipe, score: Double)] {
        userRecipes.map { ($0, inventoryMatchScore(ingredientNames: $0.ingredients.map(\.name))) }
            .sorted { $0.1 > $1.1 }
    }

    /// #10 Predict which staples are due to run out soon, from consumption history. For each item
    /// name, estimate the average days between depletions; if it's been longer than that since the
    /// last depletion and it isn't currently stocked, it's a candidate to pre-add to grocery.
    /// Returns item names sorted by how overdue they are. Read-only; callers decide what to add.
    /// #9 Estimate a use-by date for an item that was added without one, from a shelf-life table
    /// keyed by name keyword then storage zone. Returns nil for shelf-stable staples so we don't
    /// invent expiry where none applies. Callers apply it only when the user left the field empty.
    func estimatedUseBy(forName name: String, zone: String, from date: Date = Date()) -> Date? {
        let canonical = IngredientMatcher.canonical(name)
        let learned = consumptionLog.compactMap { record -> Double? in
            guard !record.wasted,
                  FoodNameMatcher.matches(canonical, record.itemName).score >= 0.78 else { return nil }
            return record.daysLasted
        }
        let learnedDays: Double? = {
            guard learned.count >= 2 else { return nil }
            let sorted = learned.sorted()
            return sorted[sorted.count / 2]   // median resists one unusually short/long cycle
        }()
        return ShelfLifeEstimator.estimate(
            name: name,
            zone: StorageCategory(rawValue: zone) ?? .pantry,
            from: date,
            learnedDays: learnedDays
        ).date
    }

    /// #14 Turn a cooked recipe's output into a tracked leftover in the Fridge, with a short
    /// use-by so it shows up in expiring-soon. Call after cooking to close the Cook→Inventory loop.
    func addLeftover(named title: String, servings: Int = 1) {
        var item = LocalInventoryItem(name: "Leftover: \(title)", level: 1.0, zone: "Fridge",
                                      quantity: max(1, servings))
        item.storageCategory = .fridge
        item.expirationDate = Calendar.current.date(byAdding: .day, value: 4, to: Date())
        item.purchaseDate = Date()
        addInventoryItem(item)
        ToastCenter.shared.success("Saved leftovers to your Fridge")
    }

    func predictedRunningLow(limit: Int = 10) -> [String] {
        // Group depletion dates by item.
        var byItem: [String: [Date]] = [:]
        for rec in consumptionLog where !rec.wasted {
            byItem[rec.itemName, default: []].append(rec.depletedAt)
        }
        let stockedNames = Set(inventoryItems.filter { $0.level > 0 }.map { IngredientMatcher.canonical($0.name) })
        let now = Date()
        var scored: [(name: String, overdueDays: Double)] = []
        for (name, datesRaw) in byItem {
            let dates = datesRaw.sorted()
            guard dates.count >= 2 else { continue }              // need a couple of cycles
            if stockedNames.contains(IngredientMatcher.canonical(name)) { continue }  // already have it
            // Average interval between depletions.
            var gaps: [Double] = []
            for i in 1..<dates.count { gaps.append(dates[i].timeIntervalSince(dates[i-1]) / 86400) }
            let avg = gaps.reduce(0, +) / Double(gaps.count)
            guard avg > 0, let last = dates.last else { continue }
            let sinceLast = now.timeIntervalSince(last) / 86400
            if sinceLast >= avg * 0.9 {                           // due (within 10%) or overdue
                scored.append((name, sinceLast - avg))
            }
        }
        return scored.sorted { $0.overdueDays > $1.overdueDays }.prefix(limit).map { $0.name }
    }

    func deductIngredients(_ ingredients: [String]) {        for ingredient in ingredients {
            let lower = ingredient.lowercased()
            if let i = inventoryItems.firstIndex(where: {
                lower.contains($0.name.lowercased()) || $0.name.lowercased().contains(lower)
            }) {
                let was = inventoryItems[i].level
                inventoryItems[i].level = max(0, inventoryItems[i].level - 0.25)
                if was > 0 && inventoryItems[i].level <= 0 { handleDepleted(inventoryItems[i]) }
            }
        }
    }

    // MARK: - Close-the-loop engine

    /// Called when an item reaches empty: records how long it lasted (#1) and, if
    /// auto-add is on, drops it onto the grocery list (#2).
    private func handleDepleted(_ item: LocalInventoryItem) {
        let name = item.name.lowercased().trimmingCharacters(in: .whitespaces)
        consumptionLog.append(ConsumptionRecord(itemName: name,
                                                purchasedAt: item.purchaseDate,
                                                depletedAt: Date()))
        if consumptionLog.count > 1000 { consumptionLog = Array(consumptionLog.suffix(1000)) }
        // #2 — auto-add to grocery when depleted (respects the autoAddMissing toggle).
        if ud.bool(forKey: DBKey.autoAddMissing.rawValue) {
            addToGroceryIfMissing(item.name, recommended: true)
        }
    }

    /// #1 — average days this item has historically lasted (nil if not enough data).
    func averageDaysToDeplete(for name: String) -> Double? {
        let key = name.lowercased().trimmingCharacters(in: .whitespaces)
        let spans = consumptionLog.filter { $0.itemName == key }.compactMap { $0.daysLasted }
        guard spans.count >= 1 else { return nil }
        return spans.reduce(0, +) / Double(spans.count)
    }

    /// #1 — predicted run-out date for an item currently in stock, from its purchase
    /// date + learned average lifespan. nil if we can't predict yet.
    func predictedRunOut(for item: LocalInventoryItem) -> Date? {
        guard let avg = averageDaysToDeplete(for: item.name) else { return nil }
        let start = item.purchaseDate ?? Date()
        // Scale remaining by current level so a half-used item runs out sooner.
        let remaining = max(0.0, item.level) * avg
        return Calendar.current.date(byAdding: .day, value: Int(remaining.rounded()), to: start)
    }

    /// Items predicted to run out within `days` (default 3) and not already on the list.
    func itemsRunningOutSoon(within days: Int = 3) -> [LocalInventoryItem] {
        let cutoff = Calendar.current.date(byAdding: .day, value: days, to: Date())!
        return inventoryItems.filter { item in
            guard item.level > 0, let ro = predictedRunOut(for: item) else { return false }
            let onList = groceryItems.contains { $0.name.lowercased() == item.name.lowercased() }
            return ro <= cutoff && !onList
        }
    }

    // MARK: - Stock matching + profile ranking (#1, #2, #6)
    /// Loose two-way name match: "chicken breast" ↔ "Chicken", "eggs" ↔ "Egg (dozen)".
    /// WAS: two-way substring containment with a `count > 2` guard, copied
    /// byte-for-byte into CookNowEngine and RecipeVaultViews. The three copies
    /// drifted from the stricter FoodNameMatcher rule the Discover badges used,
    /// which is why the Cook tab and the Recipes tab reported different
    /// availability for comparable recipes. NOW: one shared rule.
    nonisolated private static func looseMatch(_ a: String, _ b: String) -> Bool {
        KitchenAvailability.nameMatches(a, b)
    }

    /// Is this ingredient on hand (any in-stock inventory item that name-matches)?
    func ingredientInStock(_ ingredient: String) -> Bool {
        KitchenAvailability.isPresent(ingredient, in: inventoryItems)
    }

    /// How much of a recipe you can make right now: (have, total) over non-optional
    /// ingredients. MEMOIZED: this is ingredients x inventory string matching, and it
    /// gets called from sort comparators and per-row in the recipe grids — uncached it
    /// was the app's single biggest scroll/freeze cost. The cache clears whenever the
    /// inventory or the recipes change.
    /// @ObservationIgnored REQUIRED — same reason as _pantrySet: stockMatch(for:) and
    /// inStockNameSet WRITE these caches inside their getters (a read). Views (Home,
    /// Grocery, Ready-to-Cook, and recipe badges) read inStockNameSet / stockMatch in
    /// `body`; on an @Observable store a tracked write-on-read during body scheduled
    /// another render, which re-read and re-wrote — the 7GB+ infinite render loop that
    /// froze/crashed those tabs. Ignoring these from observation breaks the loop.
    /// (The Discover snapshot refactor removed RecipeVaultView's per-card reads, but
    /// these caches are still read by other screens, so the guard stays required.)
    @ObservationIgnored private var stockMatchCache: [UUID: (have: Int, total: Int)] = [:]
    @ObservationIgnored private var inStockNamesCache: Set<String>? = nil
    func invalidateStockMatches() {
        stockMatchCache.removeAll(keepingCapacity: true)
        inStockNamesCache = nil
    }

    func stockMatch(for recipe: UserRecipe) -> (have: Int, total: Int) {
        if let hit = stockMatchCache[recipe.id] { return hit }
        // Routed through the shared coverage rule so this number, the Cook tab's
        // readiness tiers, the Recipes tab badge, and the match ring are all
        // computed by ONE matcher with ONE optional-ingredient rule.
        let coverage = KitchenAvailability.coverage(
            lines: recipe.ingredients.map(\.name),
            optionalFlags: recipe.ingredients.map(\.isOptional),
            availableNames: inStockNameSet
        )
        let result = (coverage.have, coverage.total)
        stockMatchCache[recipe.id] = result
        return result
    }

    /// What the Cook tab matches against: the user's saved recipes plus the built-in
    /// starter catalog (#247). Starters fill the rail/list before any recipes are saved;
    /// a saved recipe with the same title replaces its starter (saved always wins).
    var cookCatalog: [UserRecipe] {
        let savedTitles = Set(userRecipes.map { $0.title.lowercased().trimmingCharacters(in: .whitespaces) })
        let starters = StarterMeals.all.filter {
            !savedTitles.contains($0.title.lowercased().trimmingCharacters(in: .whitespaces))
        }
        return userRecipes + starters
    }

    /// Everything the readiness classifier should score: the user's collection,
    /// the starter meals, their saved AI-generated recipes, and the Discover pool.
    ///
    /// WAS: only `cookCatalog`, i.e. saved recipes plus starter meals. Discover
    /// recipes had no path into the classifier at all, so Cook Now ranked a
    /// handful of authored starter meals while the real recipe library sat behind
    /// a naive missing-count badge. Generated recipes were counted separately off
    /// a `missingIngredients` list frozen at generation time.
    ///
    /// The Discover pool is PASSED IN rather than stored. An earlier attempt kept
    /// it as a store property mirrored from the Recipes tab; that was wrong twice
    /// over. It was marked `@ObservationIgnored`, so writing it notified nobody
    /// and Cook Now kept serving a stale catalog, and it made the store depend on
    /// a view-layer load having already happened. Passing it keeps one source of
    /// truth (the loader's own cache) and no hidden ordering requirement.
    /// Ensure a classified recipe exists in the user's own collection, returning
    /// the persisted copy.
    ///
    /// Recipes adapted from Discover or from a generated recipe carry a DERIVED
    /// id and are not in `userRecipes`. Opening one from Cook Now used to hand
    /// `UserRecipeDetailView` a recipe the store had never seen, so rename,
    /// delete, favourite, and cook-history all looked available and silently did
    /// nothing (they resolve by id against `userRecipes`). Cook Now is an
    /// intent-to-cook surface, so keep a working copy for downstream cooking
    /// actions without treating opening a recipe as an explicit collection save.
    ///
    /// Idempotent by id and by normalized title, so repeated opens do not
    /// duplicate.
    @discardableResult
    func ensureSavedForCooking(_ recipe: UserRecipe) -> UserRecipe {
        if let existing = userRecipes.first(where: { $0.id == recipe.id }) { return existing }
        let key = OnlineRecipeFacts.normalizedTitle(recipe.title)
        if let existing = userRecipes.first(where: {
            OnlineRecipeFacts.normalizedTitle($0.title) == key
        }) { return existing }

        var saved = recipe

        // STK-69-0001 — never persist a recipe with no method.
        //
        // What made that ticket permanent rather than merely annoying is this
        // line. Opening a hollow Discover recipe from Cook Now minted a fresh
        // UUID for it and wrote it into the user's own collection, where no
        // later fix to the Discover pipeline can ever reach it: it is theirs
        // now, it has no steps, and it will still have none in a year.
        //
        // The upstream leaks are closed in this build, so this should be
        // unreachable. It is here because "should be unreachable" is exactly the
        // claim that was true of every other path into this function.
        //
        // If the live Discover pool holds a full version of the same title,
        // adopt its steps and save that. Otherwise hand back the caller's copy
        // unsaved — the detail screen shows its own honest empty state, and the
        // collection does not grow a permanent stub.
        let hasMethod = saved.instructions.contains {
            !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        if !hasMethod {
            guard let full = OnlineRecipesLoader.shared.recipes.first(where: {
                OnlineRecipeFacts.normalizedTitle($0.title) == key
                    && OnlineRecipeFacts.hasRealInstructions($0.instructions)
            }) else { return recipe }
            saved.instructions = full.instructions
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
        }

        saved.id = UUID()          // a real, store-owned identity
        saved.dateCreated = Date()
        addUserRecipe(saved, saveToCollection: false)
        return saved
    }

    func classifiableCatalog(discover: [OnlineRecipe] = []) -> [UserRecipe] {
        RecipeAdapter.classifiableCatalog(
            saved: cookCatalog, generated: savedGeneratedRecipes, discover: discover,
            availableTokens: RecipeAdapter.availableTokens(in: inventoryItems))
    }

    /// Saved recipes that use at least one item expiring within `days` — "use it up" picks.
    /// Ranked by how many expiring items they consume, so the most wasteful-to-skip come first.
    func recipesUsingExpiringItems(within days: Int = 3, limit: Int = 3) -> [UserRecipe] {
        let cutoff = Date().addingTimeInterval(Double(days) * 86_400)
        let expiring = inventoryItems.filter {
            guard $0.effectiveLevel > 0, let exp = $0.expirationDate else { return false }
            return exp <= cutoff
        }
        guard !expiring.isEmpty else { return [] }
        let scored: [(UserRecipe, Int)] = userRecipes.compactMap { recipe in
            let uses = expiring.filter { item in
                recipe.ingredients.contains { Self.looseMatch($0.name, item.name) }
            }.count
            return uses > 0 ? (recipe, uses) : nil
        }
        return scored.sorted { $0.1 > $1.1 }.prefix(limit).map { $0.0 }
    }

    /// #14 — Cook Right Now: every meal you can make *now* (fully stocked), ranked so the
    /// ones using the most soon-to-expire ingredients come first. Returns the recipe plus the
    /// names of expiring items it would use up, so the UI can show "uses: spinach, cream".
    func cookableRankedByExpiry(within days: Int = KitchenThresholds.expiringSoonDays)
        -> [(recipe: UserRecipe, expiringUsed: [String])] {
        Self.cookableRankedByExpiry(recipes: cookCatalog, inventory: inventoryItems, within: days)
    }

    /// The presentation path captures arrays once and performs matching off-main.
    nonisolated static func cookableRankedByExpiry(recipes: [UserRecipe], inventory: [LocalInventoryItem],
                                                  within days: Int = KitchenThresholds.expiringSoonDays)
        -> [(recipe: UserRecipe, expiringUsed: [String])] {
        let cutoff = Date().addingTimeInterval(Double(days) * 86_400)
        let expiring = inventory.filter {
            guard $0.effectiveLevel > 0, let exp = $0.expirationDate else { return false }
            return exp <= cutoff
        }
        let names = KitchenAvailability.availableNames(in: inventory)
        var scored: [(UserRecipe, [String])] = []
        for recipe in recipes {
            guard !Task.isCancelled else { return [] }
            let match = KitchenAvailability.coverage(lines: recipe.ingredients.map(\.name),
                optionalFlags: recipe.ingredients.map(\.isOptional), availableNames: names)
            guard match.isComplete else { continue }
            let used = expiring
                .filter { item in recipe.ingredients.contains { Self.looseMatch($0.name, item.name) } }
                .map { $0.name.displayNormalized }
            scored.append((recipe, used))
        }
        // Most expiring-items-used first; ties broken by most-cooked (familiar wins).
        return scored.sorted {
            if $0.1.count != $1.1.count { return $0.1.count > $1.1.count }
            if $0.0.cookCount != $1.0.cookCount { return $0.0.cookCount > $1.0.cookCount }
            return $0.0.id.uuidString < $1.0.id.uuidString
        }
    }

    /// Ingredients in this recipe that conflict with the user's saved allergens.
    /// Used to WARN on saved recipes (never hard-hide the user's own collection).
    func allergenConflicts(in recipe: UserRecipe) -> [String] {
        let allergens = cookingProfile.allergens.filter { !$0.isEmpty }
        guard !allergens.isEmpty else { return [] }
        var hits: Set<String> = []
        for ing in recipe.ingredients {
            for allergen in allergens where Self.looseMatch(ing.name, allergen) {
                hits.insert(allergen)
            }
        }
        return Array(hits).sorted()
    }

    /// Small additive score from the cooking profile: preferred-cuisine matches float up.
    func profileBoost(for recipe: UserRecipe) -> Int {
        var score = 0
        let prefs = cookingProfile.cuisinePrefs.map { $0.lowercased() }
        if !recipe.cuisine.isEmpty, prefs.contains(recipe.cuisine.lowercased()) { score += 2 }
        let title = recipe.title.lowercased()
        if prefs.contains(where: { !$0.isEmpty && title.contains($0) }) { score += 1 }
        return score
    }

    /// Cheapest recorded price for an item across stores (#7) — recent 6 months only,
    /// so a stale 2-year-old deal doesn't masquerade as today's best option.
    func bestPrice(for name: String) -> PriceRecord? {
        let cutoff = Date().addingTimeInterval(-86_400 * 182)
        return priceHistory
            .filter { $0.date > cutoff && Self.looseMatch($0.itemName, name) }
            .min { $0.price < $1.price }
    }

    // MARK: - Drift correction (Source 2)
    // Inventory data quietly goes stale: the app thinks you still have things you've
    // actually used. Surface the most-likely-stale items so the user can reconcile in two
    // taps. "Stale" = expired (past expiry) OR past its learned predicted run-out date.
    // We propose REMOVE (pre-checked) so the common case is one tap → apply.
    func driftProposals(limit: Int = 8) -> [ProposedChange] {
        let now = Date()
        var out: [ProposedChange] = []
        for item in inventoryItems where item.level > 0 {
            var reason: String?
            if let exp = item.expirationDate, exp < now {
                let days = Calendar.current.dateComponents([.day], from: exp, to: now).day ?? 0
                reason = days <= 1 ? "Expired" : "Expired \(days) days ago"
            } else if let ro = predictedRunOut(for: item), ro < now {
                reason = "Usually gone by now"
            }
            if let reason {
                out.append(ProposedChange(itemID: item.id, displayName: item.name,
                                          action: .remove, reason: reason,
                                          isConfirmed: false))   // not pre-checked: it's a guess
            }
            if out.count >= limit { break }
        }
        return out
    }

    func addToGroceryIfMissing(_ name: String, recommended: Bool) {
        // #17 — accent/case-insensitive dedup.
        let exists = GroceryDedup.isDuplicate(name, in: groceryItems.map { $0.name })
        guard !exists else { return }
        groceryItems.append(LocalGroceryItem(name: name, isChecked: false, isRecommended: recommended))
    }
    /// Same as above but records which recipe the item came from. Used by the recipe and
    /// meal-plan screens so the "added from <recipe>" provenance is preserved while the dedup
    /// rule stays centralized here instead of being re-spelled at each call site.
    func addToGroceryIfMissing(_ name: String, recommended: Bool, recipeSource: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        guard !GroceryDedup.isDuplicate(trimmed, in: groceryItems.map { $0.name }) else { return }
        groceryItems.append(LocalGroceryItem(name: trimmed, isChecked: false,
                                             isRecommended: recommended, recipeSource: recipeSource))
    }

    /// Meal-plan shortage repair: "buy the missing amount". A counted shortfall sets the
    /// row quantity; a measured one ("500 g") is recorded as the row's size. An existing
    /// unchecked row for the same ingredient is raised to cover it rather than duplicated;
    /// a row that already carries a different size is left for the user to adjust.
    func addShortageToGrocery(_ conflict: MealConflict) {
        let name = conflict.ingredient.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        let measured = !conflict.unit.isEmpty && conflict.missingAmount > 0
        let count = !measured && conflict.missingAmount > 0 ? Int(conflict.missingAmount.rounded(.up)) : 1
        let size = measured ? "\(conflict.missingAmount.rounded(toPlaces: 2).clean) \(conflict.unit)" : ""
        if let index = groceryItems.firstIndex(where: { GroceryDedup.isDuplicate(name, in: [$0.name]) }) {
            guard !groceryItems[index].isChecked else { return }
            var row = groceryItems[index]
            row.quantity = max(row.quantity, count)
            if row.sizeText.isEmpty { row.sizeText = size }
            if row != groceryItems[index] { groceryItems[index] = row }
            return
        }
        groceryItems.append(LocalGroceryItem(quantity: count, name: name, isChecked: false, isRecommended: true,
                                             recipeSource: conflict.mealTitle, sizeText: size))
    }

    /// #3 — build the grocery list from the week's planned meals: gather every planned
    /// ingredient, skip anything already in stock, add the rest (tagged by recipe).
    /// Returns the number of items added.
    @discardableResult
    func generateGroceryFromMealPlan() -> Int {
        let inStock = KitchenAvailability.availableNames(in: inventoryItems)
        var added = 0
        for meal in plannedMeals where !meal.isCooked {
            for ing in meal.ingredients {
                let n = ing.trimmingCharacters(in: .whitespaces)
                guard !n.isEmpty else { continue }
                let low = n.lowercased()
                let haveInStock = KitchenAvailability.isPresent(low, inNames: inStock)
                let onList = groceryItems.contains { $0.name.lowercased() == low }
                if !haveInStock && !onList {
                    groceryItems.append(LocalGroceryItem(name: n, isChecked: false,
                                                         isRecommended: true,
                                                         recipeSource: meal.title))
                    added += 1
                }
            }
        }
        return added
    }

    /// #5 — move every checked grocery item into inventory (merging via addInventoryItem),
    /// then remove them from the list. Returns the number moved.
    @discardableResult
    func moveCheckedGroceryToInventory() -> Int {
        let checked = groceryItems.filter { $0.isChecked }
        guard !checked.isEmpty else { return 0 }
        let who = UserDefaults.standard.string(forKey: DBKey.householdMemberName.rawValue) ?? ""
        for g in checked {
            var inv = LocalInventoryItem(name: g.name, level: 1.0, zone: ReceiptDatabase.shared.guessZone(for: g.name),
                                         quantity: max(1, g.quantity))
            inv.purchaseDate = Date()
            inv.addedBy = who
            addInventoryItem(inv)             // merges if it already exists (#2/#18)
        }
        groceryItems.removeAll { $0.isChecked }
        return checked.count
    }

    /// #9 — deduct (or finish) an item by a scanned/typed name. Lowers one container's
    /// worth; if it empties the last container, marks it depleted. Returns the matched name.
    @discardableResult
    func findAndDeductByName(_ scannedName: String, finish: Bool = false) -> String? {
        let q = scannedName.lowercased().trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty,
              let idx = inventoryItems.firstIndex(where: {
                  let n = $0.name.lowercased()
                  return n == q || n.contains(q) || q.contains(n)
              }) else { return nil }
        let id = inventoryItems[idx].id
        if finish {
            updateInventoryLevel(id: id, level: 0)        // triggers depletion logging + auto-grocery
        } else if inventoryItems[idx].quantity > 1 {
            inventoryItems[idx].quantity -= 1
        } else {
            updateInventoryLevel(id: id, level: 0)
        }
        return inventoryItems.first(where: { $0.id == id })?.name
    }

    /// #4 — toggle a saved generated recipe as a favorite.
    func toggleRecipeFavorite(id: UUID) {
        if let i = savedGeneratedRecipes.firstIndex(where: { $0.id == id }) {
            savedGeneratedRecipes[i].isFavorited.toggle()
        }
    }
    var favoriteRecipes: [GeneratedRecipe] { savedGeneratedRecipes.filter { $0.isFavorited } }

    /// #9 — for a missing ingredient, return substitutes the user ACTUALLY has in stock.
    /// Combines the built-in substitution DB with the user's own substitution entries.
    func inStockSubstitutes(for ingredient: String) -> [String] {
        let inStock = inventoryItems.filter { $0.level > 0 }.map { $0.name }
        // Improvement #1 — one source of truth. This used to combine only StockedDatabase with an
        // EXACT-match filter over userSubstitutions, so a swap saved as "oat milk" never applied to
        // a recipe line reading "milk". The engine matches loosely in both directions and also
        // folds in IngredientIntel's ratio table.
        let subs = SubstitutionEngine
            .local(for: ingredient, userEntries: userSubstitutions)
            .map(\.substitute)
        // Keep only substitutes that match something currently in stock.
        let matches = subs.filter { sub in
            inStock.contains(where: { $0.lowercased().contains(sub.lowercased()) || sub.lowercased().contains($0.lowercased()) })
        }
        // De-dupe, preserve order.
        var seen = Set<String>(); var out: [String] = []
        for m in matches where seen.insert(m.lowercased()).inserted { out.append(m) }
        return out
    }

    /// #20 — "Surprise me" tuned to preferences + what's in stock. Scores known recipes
    /// by how many ingredients you already have, lightly biased to preferred cuisines.
    func surpriseRecipeTuned() -> GeneratedRecipe? {
        let inStock = KitchenAvailability.availableNames(in: inventoryItems)
        // Cuisine preferences live on the cooking profile (owned by AppSession); read them
        // straight from storage so this works from within GuestDataStore.
        let profileCuisines: [String] = {
            guard let data = ud.data(forKey: DBKey.cookingProfile.rawValue),
                  let p = try? JSONDecoder().decode(UserCookingProfile.self, from: data)
            else { return [] }
            return p.cuisinePrefs
        }()
        let prefs = Set(profileCuisines.map { RecipeTaxonomy.canonicalCuisine($0) }.filter { $0 != "Other" })
        // G1 (QA gap): exclude any saved recipe containing a profile allergen, so "Surprise me"
        // can never hand back an allergen dish — mirrors CookNowEngine.isExcluded.
        let allergens: [String] = {
            guard let data = ud.data(forKey: DBKey.cookingProfile.rawValue),
                  let p = try? JSONDecoder().decode(UserCookingProfile.self, from: data)
            else { return [] }
            return p.allergens.map { $0.lowercased().trimmingCharacters(in: .whitespaces) }.filter { $0.count > 1 }
        }()
        // Routed through DietaryGuard — this was a FOURTH allergen rule, on top
        // of CookNowEngine, Discover, and Surprise Me. All four agree now.
        let dietaryRules = DietaryGuard.Rules(allergens: allergens)
        func hasAllergen(_ r: GeneratedRecipe) -> Bool {
            !DietaryGuard.allergenHits(ingredientLines: r.ingredients.map(\.name),
                                       title: r.title,
                                       rules: dietaryRules).isEmpty
        }
        let starItems = KitchenAvailability.availableItems(in: inventoryItems).filter { item in
            let expiringSoon = (item.daysUntilExpiry ?? Int.max) <= 3
            return expiringSoon || item.quantity >= 3 || item.effectiveLevel >= 0.75
        }
        let starNames = Set(starItems.map { $0.name.lowercased() })

        /// How close this recipe is to cookable, not how many pantry staples it happens to
        /// name. Coverage is a fraction so a short recipe you can finish beats a long one you
        /// can't start.
        func score(_ r: GeneratedRecipe) -> Double {
            let lines = r.ingredients.map { line in
                line.amount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? line.name : "\(line.amount) \(line.name)"
            }
            let coverage = KitchenAvailability.coverage(lines: lines, availableNames: inStock)
            guard coverage.total > 0 else { return -100 }

            var value = coverage.fraction * 100
            if coverage.isComplete { value += 45 }
            value -= Double(coverage.missingCount) * 12

            let starHits = lines.filter { KitchenAvailability.isPresent($0, inNames: starNames) }.count
            value += min(20, Double(starHits) * 5)

            let cuisine = RecipeTaxonomy.canonicalCuisine(r.cuisine)
            if cuisine != "Other", prefs.contains(cuisine) { value += 10 }

            let requiredCount = lines.filter { !KitchenAvailability.isOptionalLine($0) }.count
            if requiredCount < 4 { value -= 18 }
            if r.steps.count < 3 || !OnlineRecipeFacts.hasRealInstructions(r.steps.joined(separator: "\n")) { value -= 18 }
            let titleTokens = SearchNormalization.fold(r.title)
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
            if titleTokens.count <= 2, KitchenAvailability.isPresent(r.title, inNames: inStock) { value -= 15 }
            return value
        }
        let pool = savedGeneratedRecipes.filter { !$0.isHidden && !hasAllergen($0) }
        guard !pool.isEmpty else { return nil }
        let sorted = pool.sorted { score($0) > score($1) }
        let complete = sorted.filter { r in
            let lines = r.ingredients.map { $0.amount.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? $0.name : "\($0.amount) \($0.name)" }
            return KitchenAvailability.coverage(lines: lines, availableNames: inStock).isComplete
        }
        let varietyPool = complete.isEmpty ? sorted.prefix(min(8, sorted.count)) : complete.prefix(min(8, complete.count))
        return varietyPool.randomElement()
    }

    func inventoryCSV() -> String {
        var rows = ["Name,Quantity,Zone,SubZone,Category,Level%,Brand,Price,Expiry,PurchaseDate,AddedBy"]
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
        // Quotes CR/LF too (a newline in a name used to split the row) and neutralises
        // spreadsheet formula leads such as "=HYPERLINK(…)" in user-entered names.
        func esc(_ s: String) -> String { CSVInterchange.escape(s) }
        for it in inventoryItems {
            let cols = [
                esc(it.name),
                String(it.quantity),
                esc(it.zone),
                esc(it.subZone ?? ""),
                esc(it.customCategory ?? ""),
                String(Int(it.level * 100)),
                esc(it.brand ?? ""),
                it.price.map { String(format: "%.2f", $0) } ?? "",
                it.expirationDate.map { df.string(from: $0) } ?? "",
                it.purchaseDate.map { df.string(from: $0) } ?? "",
                esc(it.addedBy ?? "")
            ]
            rows.append(cols.joined(separator: ","))
        }
        return rows.joined(separator: "\n")
    }
    func saveRecipe(_ r: GeneratedRecipe) {
        guard !savedGeneratedRecipes.contains(where: { $0.id == r.id }) else { return }
        AppAnalytics.shared.log(.recipeSaved)
        savedGeneratedRecipes.append(r)
        addMissingIngredientsToGrocery(from: r)
    }
    func addMissingIngredientsToGrocery(from r: GeneratedRecipe) {
        for name in r.missingIngredients {
            guard !groceryItems.contains(where: { $0.name.lowercased() == name.lowercased() }) else { continue }
            groceryItems.append(LocalGroceryItem(name: name, isChecked: false, isRecommended: true))
        }
    }

    // OCR translation dictionary
    var ocrDictionary: [OCRTranslation] {
        get {
            guard let data = ud.data(forKey: "ocrDict_v1") else { return [] }
            return (try? JSONDecoder().decode([OCRTranslation].self, from: data)) ?? []
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) { ud.set(data, forKey: "ocrDict_v1") }
        }
    }
    /// Translate raw OCR text using the learned dictionary. Returns nil if unknown.
    ///
    /// Improvement #13 — routes through `ReceiptLearningIndex`, which adds three things the old
    /// exact-match version lacked: per-store scoping (two chains can use "GV" differently), fuzzy
    /// token matching (a line learned as "ORG CHKN BRST" still fires for "ORG CHKN BRST 2LB"), and
    /// a single build per scan instead of re-decoding the whole dictionary from UserDefaults on
    /// every line.
    func translateOCR(_ raw: String, store: String = "") -> String? {
        ReceiptLearningIndex.shared.rebuildIfNeeded(from: ocrDictionary)
        return ReceiptLearningIndex.shared.resolve(raw, store: store)
    }

    /// Learn a new correction (raw → resolved), globally and — when we know which store the
    /// receipt came from — scoped to that store as well.
    func learnOCRCorrection(raw: String, resolved: String, store: String = "") {
        guard raw.lowercased() != resolved.lowercased() else { return }
        var dict = ocrDictionary
        if let i = dict.firstIndex(where: { $0.rawText.lowercased() == raw.lowercased() }) {
            dict[i].resolved = resolved
            dict[i].useCount += 1
        } else {
            dict.append(OCRTranslation(rawText: raw, resolved: resolved))
        }
        ocrDictionary = dict
        ReceiptLearningIndex.shared.learn(raw: raw, resolved: resolved, store: store)
        ReceiptLearningIndex.shared.rebuild(from: dict)
    }

    // Cooking profile — stored var so @Observable tracks it for RootView routing
    var cookingProfile: UserCookingProfile = UserCookingProfile() {
        didSet {
            if let data = try? JSONEncoder().encode(cookingProfile) {
                ud.set(data, forKey: DBKey.cookingProfile.rawValue)
            }
        }
    }

    // UserRecipes stored in UserDefaults
    var userRecipes: [UserRecipe] = [] {
        didSet {
            invalidateStockMatches()   // perf: recipe edits change their own match
            if isLoadingFromDisk { return }
            if isStamping { return }
            recipeRevision &+= 1
            if !isApplyingHouseholdRemote {
                isStamping = true
                let changedIDs = stampChanged(&userRecipes, against: oldValue)
                isStamping = false
                let mutation = StoreMutationRecorder.delta(
                    oldIDs: Set(oldValue.map(\.id)), currentIDs: Set(userRecipes.map(\.id)),
                    changedIDs: changedIDs, entityType: .userRecipe)
                guard authorizeHouseholdMutation(mutation.operations) else {
                    isStamping = true
                    userRecipes = oldValue
                    isStamping = false
                    return
                }
                let oldIDs = mutation.oldIDs
                let goneIDs = mutation.removedIDs
                for id in goneIDs { pendingUserRecipeTombstones.insert(id.uuidString) }
                clearPendingTombstones(Set(userRecipes.map(\.id)).subtracting(mutation.oldIDs), \.pendingUserRecipeTombstones)
                recordHouseholdTombstones(goneIDs)
                if !goneIDs.isEmpty { persistHouseholdTombstones() }
                HouseholdSync.shared.enqueueBatch(mutation.operations)
                let urNew = Dictionary(keepingLastValues: userRecipes.map { ($0.id, $0) })
                for id in changedIDs { if let it = urNew[id] { HouseholdSync.shared.emitActivity(oldIDs.contains(id) ? .recipeUpdated : .recipeAdded, itemName: it.title) } }
            }
            saveDebounced(DBKey.userRecipes.rawValue, userRecipes)
            pushHouseholdDebounced()
        }
    }
    var userSubstitutions: [UserSubstitutionEntry] = [] {
        didSet { saveDebounced("userSubstitutions_v1", userSubstitutions) }
    }
    func addUserRecipe(_ recipeIn: UserRecipe, saveToCollection: Bool = true) {
        // Every save funnel (create form, web import, share extension, AI generator)
        // passes through here, so blank/whitespace steps are dropped once, centrally —
        // no recipe can render an empty numbered instruction row.
        var r = recipeIn
        r.collectionSavedByUser = saveToCollection
        guard (r.portableSource != nil && r.instructions.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                || r.imageData != nil
                || r.imageURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { return }
        r.instructions = r.instructions
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        // #C2 — auto-route broken imports through the AI cleanup pipeline. Heuristic:
        // no usable steps despite real content, or one giant unsplit blob. Runs in the
        // background and only applies if the recipe still exists and the fix is usable —
        // the user sees the raw version instantly and it quietly improves moments later.
        let looksBroken = (r.instructions.isEmpty && !r.description.isEmpty)
            || (r.instructions.count == 1 && (r.instructions.first?.count ?? 0) > 350)
        if looksBroken, r.portableSource == nil, RecipeImportAI.isAvailable {
            let recipeID = r.id
            let raw = RecipeImportAI.composeRawText(
                title: r.title, description: r.description,
                ingredients: r.ingredients.map { $0.amount.isEmpty ? $0.name : "\($0.amount) \($0.name)" },
                steps: r.instructions)
            Task { @MainActor [weak self] in
                guard let ai = await RecipeImportAI.structure(rawText: raw), ai.isUsable else { return }
                let cleaned = ai.steps
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                guard cleaned.count >= 2, let self,
                      var current = self.userRecipes.first(where: { $0.id == recipeID }) else { return }
                current.instructions = cleaned
                self.updateUserRecipe(current)
            }
        }
        AppAnalytics.shared.log(.recipeSaved)
        var l = userRecipes; l.append(r); userRecipes = l
        Task { @MainActor in
            StockedKnowledgeBase.shared.learnFromRecipe(r)
            DatabaseSyncBus.shared.publish(.userRecipeChanged(r))
        }
    }
    func renameUserRecipe(id: UUID, name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        var l = userRecipes
        let oldName = l.first(where: { $0.id == id })?.title ?? ""
        if let i = l.firstIndex(where: { $0.id == id }) { l[i].title = trimmed }
        userRecipes = l
        // #9 — follow the rename into the grocery list: any item tagged to this recipe
        // (by stable id, or by the old name for legacy items) gets relabelled.
        if oldName != trimmed {
            let rid = id.uuidString
            var g = groceryItems
            var changed = false
            for idx in g.indices {
                let byId   = !g[idx].recipeId.isEmpty && g[idx].recipeId == rid
                let byName = !oldName.isEmpty && g[idx].recipeSource.contains(oldName)
                guard byId || byName else { continue }
                if !oldName.isEmpty {
                    g[idx].recipeSource = g[idx].recipeSource.replacingOccurrences(of: oldName, with: trimmed)
                }
                if g[idx].recipeId.isEmpty { g[idx].recipeId = rid }
                changed = true
            }
            if changed { groceryItems = g }
        }
        if let renamed = userRecipes.first(where: { $0.id == id }) {
            Task { @MainActor in DatabaseSyncBus.shared.publish(.userRecipeChanged(renamed)) }
        }
    }
    func deleteUserRecipe(id: UUID) {
        var l = userRecipes; l.removeAll { $0.id == id }; userRecipes = l
        Task { @MainActor in DatabaseSyncBus.shared.publish(.userRecipeDeleted(id: id)) }
    }
    func updateUserRecipe(_ recipeIn: UserRecipe) {
        var r = recipeIn
        guard (r.portableSource != nil && r.instructions.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
                || r.imageData != nil
                || r.imageURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else { return }
        r.instructions = r.instructions
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard let idx = userRecipes.firstIndex(where: { $0.id == r.id }) else { return }
        var l = userRecipes; l[idx] = r; userRecipes = l
        Task { @MainActor in DatabaseSyncBus.shared.publish(.userRecipeChanged(r)) }
    }
    /// #5 — when a meal is logged, bump the matching saved recipe's cook count + last-cooked
    /// and hand back its id so the LocalPastMeal can be linked for per-recipe ratings.
    /// Matches on title (case/space-insensitive); returns nil for online/ad-hoc cooks.
    @discardableResult
    func markRecipeCooked(title: String) -> UUID? {
        let key = title.lowercased().trimmingCharacters(in: .whitespaces)
        guard let idx = userRecipes.firstIndex(where: {
            $0.title.lowercased().trimmingCharacters(in: .whitespaces) == key
        }) else { return nil }
        var l = userRecipes
        l[idx].cookCount += 1
        l[idx].lastCooked = Date()
        userRecipes = l
        RecipeInterest.shared.record(category: "saved", area: l[idx].cuisine,
                                     ingredients: l[idx].ingredients.map(\.name), event: .completed)
        return l[idx].id
    }
    /// Audit fix — when a meal is cooked, mark the soonest matching *uncooked* planned meal as
    /// cooked, so generateGroceryFromMealPlan() stops counting meals you've already made.
    func markPlannedMealCooked(title: String) {
        let key = title.lowercased().trimmingCharacters(in: .whitespaces)
        let matches = plannedMeals.enumerated().filter {
            !$0.element.isCooked &&
            $0.element.title.lowercased().trimmingCharacters(in: .whitespaces) == key
        }
        guard let target = matches.min(by: { $0.element.dayIndex < $1.element.dayIndex }) else { return }
        var l = plannedMeals
        l[target.offset].isCooked = true
        plannedMeals = l
    }

    // Stats (expiry-aware)
    var stockPercent: Int {
        // Kitchen Goals: once the user defines their staples, report the meaningful ratio of
        // staples-in-stock. Otherwise fall back to average fill level across all items.
        if stockGoalsConfigured && !stockStaples.isEmpty {
            return KitchenStock.percent(staples: stockStaples, inStock: inStockNameSet)
        }
        guard !inventoryItems.isEmpty else { return 0 }
        return Int(finite: safeDivide(inventoryItems.map(\.effectiveLevel).reduce(0,+), by: Double(inventoryItems.count)) * 100)
    }
    /// Staples the user tracks but isn't currently holding (Kitchen Goals) — the natural shop list.
    var stockStaplesLow: [String] {
        guard stockGoalsConfigured else { return [] }
        return KitchenStock.lowStaples(staples: stockStaples, inStock: inStockNameSet)
    }
    /// Per-category Kitchen Goals breakdown (only categories with selected staples).
    var stockByCategory: [KitchenStock.CategoryStatus] {
        KitchenStock.byCategory(staples: stockStaples, inStock: inStockNameSet)
    }
    var availableMeals: Int {
        // A completed Cook Now snapshot is authoritative. Reusing it is O(1)
        // and avoids a second main-thread classification on Home or in QA.
        if let snapshot = CookNowCompute.cached(store: self, session: nil) {
            return snapshot.readyNow.filter { $0.readiness == .exact }.count
        }
        // #247 — must agree with the Cook Now rail.
        //
        // IT DID NOT. This count used `stockMatch` (loose substring matcher, no
        // dietary exclusion) while the Cook tab used CookNowEngine (stricter
        // matcher, substitutions, allergen exclusion, reservation demotion), so
        // Home and Cook printed different numbers from the same inventory.
        //
        // Both now share the matcher and the optional rule, and this count now
        // applies the same dietary exclusion. It is defined to equal
        // CookNowEngine's `.exact` tier — the "N exact" figure the Cook tab
        // shows under "Ready now". It deliberately does NOT include
        // `.readyWithSwap`: substitution readiness depends on session-confirmed
        // swaps, which are Cook-session state and cannot be read from a
        // store-level computed property without running the full classifier in
        // a view body (the render-loop hazard documented on stockMatchCache).
        let rules = DietaryGuard.Rules(allergens: cookingProfile.allergens)
        let catalogReady = cookCatalog.filter { r in
            let m = stockMatch(for: r)
            guard m.total > 0, m.have == m.total else { return false }
            return !DietaryGuard.isExcluded(ingredientLines: r.ingredients.map(\.name),
                                            title: r.title,
                                            rules: rules)
        }.count
        // WAS: `savedGeneratedRecipes.filter { $0.missingIngredients.isEmpty }` —
        // reading a list frozen at the moment the recipe was generated, so a
        // generated recipe's readiness never responded to the kitchen changing.
        // Now classified live against inventory like every other recipe.
        let generatedReady = savedGeneratedRecipes.filter { g in
            guard !g.isHidden else { return false }
            let adapted = RecipeAdapter.userRecipe(from: g)
            let m = stockMatch(for: adapted)
            guard m.total > 0, m.have == m.total else { return false }
            return !DietaryGuard.isExcluded(ingredientLines: adapted.ingredients.map(\.name),
                                            title: adapted.title,
                                            rules: rules)
        }.count
        return catalogReady + generatedReady
    }
    var urgentItems: [LocalInventoryItem] {
        // effectiveLevel involves a Calendar lookup; compute it once per item, not per comparison.
        inventoryItems.compactMap { item -> (LocalInventoryItem, Double)? in
            let level = item.effectiveLevel
            let urgent = (level < KitchenThresholds.lowFillLevel && (item.zone == "Fridge" || item.zone == "Freezer")) || item.isExpiringSoon
            return urgent ? (item, level) : nil
        }
        .sorted { $0.1 < $1.1 }.prefix(5).map(\.0)
    }

    /// The single item expiring soonest (for "Use tonight: …") — one pass, no full sort.
    var soonestExpiringItem: LocalInventoryItem? {
        inventoryItems.lazy
            .filter { $0.isExpiringSoon() }
            .map { ($0, $0.daysUntilExpiry ?? 999) }
            .min { $0.1 < $1.1 }?.0
    }

    // MARK: - #3 Single source of truth for counts

    /// Canonical "expiring soon" list — every screen's expiring count/preview comes from here.
    var expiringSoonItems: [LocalInventoryItem] {
        // Days-to-expiry (a Calendar lookup) computed once per item, not per comparison.
        inventoryItems
            .filter { $0.isExpiringSoon() }
            .map { ($0, $0.daysUntilExpiry ?? 999) }
            .sorted { $0.1 < $1.1 }
            .map(\.0)
    }
    /// Canonical "running low" list (fill-level lows + below-par), deduped.
    var lowStockItems: [LocalInventoryItem] {
        inventoryItems.filter { $0.isLow }
            .sorted { $0.effectiveLevel < $1.effectiveLevel }
    }
    /// Canonical expired list.
    var expiredItems: [LocalInventoryItem] { inventoryItems.filter(\.isExpired) }

    /// The one metrics snapshot every screen reads.
    ///
    /// Recipe readiness is intentionally optional: matching every recipe against a large
    /// restored inventory is substantially more expensive than the inventory-only metrics.
    /// Screens that do not display `mealsReady` must use `lightweightMetrics` so navigation
    /// and the first frame never wait for the recipe classifier.
    var lightweightMetrics: KitchenMetrics { cachedMetrics(includeMealsReady: false) }
    var metrics: KitchenMetrics { cachedMetrics(includeMealsReady: true) }

    private func cachedMetrics(includeMealsReady: Bool) -> KitchenMetrics {
        let today = Calendar.current.startOfDay(for: Date())
        let cached = includeMealsReady ? completeMetricsCache : lightweightMetricsCache
        if let cached,
           cached.matches(inventory: inventoryRevision,
                          grocery: groceryRevision,
                          recipes: recipeRevision,
                          plans: planRevision,
                          day: today) {
            if includeMealsReady,
               let snapshot = CookNowCompute.cached(store: self, session: nil) {
                let exact = snapshot.readyNow.filter { $0.readiness == .exact }.count
                if cached.value.mealsReady != exact {
                    var refreshed = cached.value
                    refreshed.mealsReady = exact
                    completeMetricsCache = MetricsCache(inventoryRevision: inventoryRevision,
                        groceryRevision: groceryRevision, recipeRevision: recipeRevision,
                        planRevision: planRevision, calendarDay: today, value: refreshed)
                    return refreshed
                }
            }
            return cached.value
        }

        let value = makeMetrics(includeMealsReady: includeMealsReady)
        let snapshot = MetricsCache(inventoryRevision: inventoryRevision,
                                    groceryRevision: groceryRevision,
                                    recipeRevision: recipeRevision,
                                    planRevision: planRevision,
                                    calendarDay: today,
                                    value: value)
        if includeMealsReady {
            completeMetricsCache = snapshot
        } else {
            lightweightMetricsCache = snapshot
        }
        return value
    }

    private func makeMetrics(includeMealsReady: Bool) -> KitchenMetrics {
        var m = KitchenMetrics()
        m.totalItems        = inventoryItems.count
        m.stockPercent      = stockPercent
        if includeMealsReady { m.mealsReady = availableMeals }
        // Home reads this snapshot often. Keep all inventory aggregates in one pass so a
        // large household does not trigger four full collection scans per render.
        for item in inventoryItems {
            if item.isExpiringSoon() { m.expiringSoonCount += 1 }
            if item.isExpired { m.expiredCount += 1 }
            if item.isLow { m.lowStockCount += 1 }
            if let days = item.daysUntilExpiry {
                if days > KitchenThresholds.expiringSoonDays { m.freshCount += 1 }
            } else if item.effectiveLevel > 0 {
                m.freshCount += 1
            }
        }
        m.groceryToBuy      = groceryItems.reduce(0) { $0 + ($1.isChecked ? 0 : 1) }
        m.groceryRunDays    = groceryRunDays
        m.favoriteRecipeCount = userRecipes.reduce(favoriteRecipes.count) {
            $0 + ($1.isFavorited ? 1 : 0)
        }
        m.plannedMealCount = plannedMeals.reduce(0) { $0 + ($1.isCooked ? 0 : 1) }
        return m
    }
    var groceryRunLabel: String {
        let cal = Calendar.current
        let todayWeekday = cal.component(.weekday, from: Date()) - 1
        var daysUntil = (groceryDayOfWeek - todayWeekday + 7) % 7
        if daysUntil == 0 { daysUntil = 7 }
        let daysOut: Int
        switch stockPercent {
        case ..<30: daysOut = 0
        case ..<50: daysOut = min(2, daysUntil)
        case ..<70: daysOut = min(4, daysUntil)
        default:    daysOut = daysUntil
        }
        if daysOut == 0 { return "Recommended Today" }
        guard let date = cal.date(byAdding: .day, value: daysOut, to: Date()) else { return "Recommended soon" }
        let f = StockedFormatters.weekday
        return daysOut == 1 ? "Recommended Tomorrow (\(f.string(from: date)))"
                            : "Recommended in \(daysOut) Days (\(f.string(from: date)))"
    }
    // #245 — split pieces for the brief's "Grocery run in N days / Saturday, May 24" row.
    var groceryRunDays: Int {
        let cal = Calendar.current
        let todayWeekday = cal.component(.weekday, from: Date()) - 1
        var daysUntil = (groceryDayOfWeek - todayWeekday + 7) % 7
        if daysUntil == 0 { daysUntil = 7 }
        switch stockPercent {
        case ..<30: return 0
        case ..<50: return min(2, daysUntil)
        case ..<70: return min(4, daysUntil)
        default:    return daysUntil
        }
    }
    var groceryRunDateText: String {
        guard let date = Calendar.current.date(byAdding: .day, value: groceryRunDays, to: Date()) else { return "Soon" }
        return StockedFormatters.weekdayMonthDay.string(from: date)
    }

    func readyToCoookRecipes(onlineRecipes: [String] = []) -> [String] {
        // Recipes where every ingredient is in stock (level > 0)
        let stockedNames = Set(inventoryItems.filter { $0.effectiveLevel > 0 }.map { $0.name.lowercased() })
        let fromSaved = savedGeneratedRecipes.filter { recipe in
            recipe.missingIngredients.isEmpty &&
            recipe.ingredients.allSatisfy { ing in stockedNames.contains(ing.name.lowercased()) }
        }.map(\.title)
        let all = Array(Set(fromSaved + onlineRecipes))
        return all.sorted()
    }

    // MARK: - Smart defaults helpers
    func preference(for name: String) -> ItemPreference? {
        itemPreferences[name.lowercased()]
    }
    func recordItemAdded(name: String, zone: String, unit: String, brand: String) {
        let key = name.lowercased()
        var pref = itemPreferences[key] ?? ItemPreference()
        pref.zone  = zone
        pref.unit  = unit.isEmpty ? pref.unit : unit
        pref.brand = brand.isEmpty ? pref.brand : brand
        pref.addCount += 1
        itemPreferences[key] = pref
    }
}
