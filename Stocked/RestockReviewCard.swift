// RestockReviewCard.swift — grocery-list card offering items that dropped below their minimum.
import SwiftUI

struct RestockReviewCard: View {
    @Environment(AppSession.self) private var session
    @State private var candidates: [RestockCandidate] = []
    private var store: GuestDataStore { session.guestStore }

    var body: some View {
        Group {
            if !candidates.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Running below your minimum").font(.headline)
                    Text("Review before anything is added. Minimums and dismissals are saved on this device only, so other household devices don't share them. Dismiss keeps an item off this list until it is restocked or its minimum changes. Items that run out completely are still added automatically if that setting is on.")
                        .font(.caption).foregroundStyle(.secondary)
                    ForEach(candidates) { c in
                        HStack {
                            VStack(alignment: .leading) {
                                Text(c.name.capitalized)
                                Text("\(c.quantity) on hand · minimum \(c.minimum)").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Add \(c.suggested)") { accept(c) }
                                .buttonStyle(.borderedProminent)
                                .accessibilityLabel("Add \(c.suggested) \(c.name) to groceries")
                            Button("Dismiss") { act { store.dismissRestock(c); return true } }
                                .buttonStyle(.bordered)
                                .accessibilityLabel("Dismiss restock suggestion for \(c.name)")
                        }
                    }
                }
                .padding(14)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
                .accessibilityElement(children: .contain)
            }
        }
        .onAppear { candidates = store.restockCandidates() }
        .onChange(of: store.inventoryRevision) { _, _ in candidates = store.restockCandidates() }
        .onChange(of: store.groceryRevision) { _, _ in candidates = store.restockCandidates() }
    }

    private func accept(_ c: RestockCandidate) {
        switch store.acceptRestock(c) {
        case .added: HapticManager.select()
        case .alreadyCovered: ToastCenter.shared.info("Your list already covers \(c.name).")
        case .changed: ToastCenter.shared.info("\(c.name.capitalized) changed, so this suggestion was refreshed.")
        case .denied: break                                   // the store already explained
        case .rejected: ToastCenter.shared.warning("Couldn't add \(c.name). Nothing was added.")
        }
        candidates = store.restockCandidates()
    }

    private func act(_ work: () -> Bool) {
        if work() { HapticManager.select() }
        candidates = store.restockCandidates()
    }
}
