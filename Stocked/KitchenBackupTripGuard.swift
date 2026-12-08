// KitchenBackupTripGuard.swift — top-level semantic validation of trip cost data in a kitchen backup.
// Runs at PREVIEW and, again, at the start of APPLY/ROLLBACK, before the rollback journal, any kitchen
// mutation or any success receipt. Invalid trip data refuses the whole restore (it is never swallowed).
import Foundation

nonisolated enum KitchenBackupTripGuard {
    private static func hasTripFields(_ f: KitchenFeatureSnapshot?) -> Bool { f?.splitTrips != nil || f?.splitTripExpenses != nil }

    /// Preview: the restore mode is not chosen yet, so check the strictest case (replace) against current state.
    static func previewCheck(features: KitchenFeatureSnapshot?, existingTrips: [SplitTrip], existingExpenses: [TripExpense]) throws {
        guard hasTripFields(features), let features else { return }
        guard TripSplit.planBackupRestore(incomingTrips: features.splitTrips, incomingExpenses: features.splitTripExpenses,
                                          existingTrips: existingTrips, existingExpenses: existingExpenses, merge: false) != nil
        else { throw KitchenBackupError.invalidTripData }
    }

    /// Apply: returns the checked plan to carry into the restore, or nil when trip data will not be applied
    /// (merge never touches features; section not selected; field omitted ⇒ existing trips stay).
    static func plan(features: KitchenFeatureSnapshot?, selection: KitchenRestoreSelection,
                     existingTrips: [SplitTrip], existingExpenses: [TripExpense]) throws -> TripRestorePlan? {
        guard !selection.merge, selection.sections.contains(.features), hasTripFields(features), let features else { return nil }
        guard let plan = TripSplit.planBackupRestore(incomingTrips: features.splitTrips, incomingExpenses: features.splitTripExpenses,
                                                     existingTrips: existingTrips, existingExpenses: existingExpenses, merge: false)
        else { throw KitchenBackupError.invalidTripData }
        return plan
    }
}
