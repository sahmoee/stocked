// GroceryPlanPreviewSheet.swift — preview-then-confirm for the whole-week grocery build.
import SwiftUI

struct GroceryPlanPreviewSheet: View {
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    @State private var proposal = GroceryPlanProposal()
    @State private var fingerprint = 0
    @State private var message: String?
    /// Rows left out of this confirm. Check-required rows start excluded until the user opts in.
    @State private var excluded: Set<UUID> = []

    private var store: GuestDataStore { session.guestStore }

    var body: some View {
        NavigationStack {
            List {
                if let message {
                    Section { Label(message, systemImage: "exclamationmark.triangle").foregroundStyle(.orange) }
                }
                if proposal.rows.isEmpty && proposal.alreadyOnList.isEmpty && proposal.coveredByPantry.isEmpty {
                    Section {
                        Text(store.plannedMeals.contains { !$0.isCooked }
                             ? "Nothing readable to add from this plan."
                             : "No saved planned meals yet. Save your plan, then build the list.")
                            .foregroundStyle(.secondary)
                    }
                }
                if !proposal.rows.isEmpty {
                    Section("Will be added (\(proposal.rows.count))") {
                        ForEach(proposal.rows) { row in
                            VStack(alignment: .leading, spacing: 2) {
                                if row.needsCheck {
                                    Toggle(isOn: Binding(get: { !excluded.contains(row.id) },
                                                         set: { on in if on { excluded.remove(row.id) } else { excluded.insert(row.id) } })) {
                                        Text("Add anyway — your list already has \(row.name) with no clear amount")
                                            .font(.caption).foregroundStyle(.orange)
                                    }
                                }
                                HStack {
                                    Text(row.name.capitalized)
                                    Spacer()
                                    Text(amountText(row)).foregroundStyle(.secondary)
                                }
                                if row.listHasOtherAmount {
                                    Text("A different or checked amount is already on your list; this is the remaining need").font(.caption).foregroundStyle(.orange)
                                }
                                if row.note == .checkPantry {
                                    Text("Check pantry — you may already have some").font(.caption).foregroundStyle(.orange)
                                } else if row.note == .partlyCovered {
                                    Text("Pantry covers part of this; this is the shortfall").font(.caption).foregroundStyle(.secondary)
                                }
                                Text(row.sources.joined(separator: ", ")).font(.caption2).foregroundStyle(.secondary)
                            }
                            .accessibilityElement(children: .combine)
                        }
                    }
                }
                if !proposal.coveredByPantry.isEmpty {
                    Section("Already covered by your pantry") {
                        ForEach(proposal.coveredByPantry, id: \.self) { Text($0.capitalized) }
                    }
                }
                if !proposal.alreadyOnList.isEmpty {
                    Section("Already on your list (not changed)") {
                        ForEach(proposal.alreadyOnList, id: \.self) { Text($0.capitalized) }
                    }
                }
            }
            .navigationTitle("Build Grocery List")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add \(proposal.selecting(excluding: excluded).rows.count)") { confirm() }
                        .disabled(proposal.selecting(excluding: excluded).rows.isEmpty)
                }
            }
            .onAppear(perform: refresh)
        }
    }

    private func amountText(_ row: GroceryPlanRow) -> String {
        if !row.sizeText.isEmpty { return row.sizeText }
        return row.quantity > 1 ? "× \(row.quantity)" : ""
    }

    private func refresh() {
        fingerprint = store.planGroceryFingerprint()
        proposal = store.planGroceryProposal()
        excluded = proposal.defaultExcluded
    }

    private func confirm() {
        switch store.applyPlanGroceryProposal(proposal.selecting(excluding: excluded), fingerprint: fingerprint) {
        case .applied(let ids):
            HapticManager.select()
            let token = store.lastPlanGroceryUndo
            ToastCenter.shared.undo("Added \(ids.count) item\(ids.count == 1 ? "" : "s") to grocery") {
                if let token { _ = store.undoPlanGrocery(token) }
            }
            dismiss()
        case .stale:
            refresh()
            message = "Your plan, list or pantry changed. Review the updated preview, then confirm."
        case .denied:
            message = "Your household role can't add grocery items, so nothing was added."
        case .rejected:
            refresh()
            message = "Stocked couldn't add these items, so nothing was added. Check your household role and try again."
        case .nothing:
            dismiss()
        }
    }
}
