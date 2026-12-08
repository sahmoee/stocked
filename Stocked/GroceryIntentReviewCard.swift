// GroceryIntentReviewCard.swift — Siri/Shortcuts grocery requests that could not be applied safely.
// They stay here until the user retries or discards them; nothing expires or disappears silently.
import SwiftUI
import Combine

struct GroceryIntentReviewCard: View {
    @Environment(AppSession.self) private var session
    @State private var entries: [PendingGroceryAdd] = []
    private var store: GuestDataStore { session.guestStore }

    var body: some View {
        Group {
            if !entries.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Text("Siri requests need your review").font(.headline)
                    ForEach(entries) { e in
                        VStack(alignment: .leading, spacing: 6) {
                            Text(e.name).font(.body.weight(.semibold))
                            Text(Self.explain(e.reason)).font(.caption).foregroundStyle(.secondary)
                            HStack {
                                Button("Add now") { store.retryGroceryIntent(e.id) }
                                    .buttonStyle(.borderedProminent)
                                    .accessibilityLabel("Add \(e.name) to groceries now")
                                Button("Discard", role: .destructive) { store.discardGroceryIntent(e.id); reload() }
                                    .buttonStyle(.bordered)
                                    .accessibilityLabel("Discard the request for \(e.name)")
                            }
                        }
                    }
                }
                .padding(14)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
                .accessibilityElement(children: .contain)
            }
        }
        .onAppear(perform: reload)
        .onChange(of: store.groceryRevision) { _, _ in reload() }
        .onReceive(NotificationCenter.default.publisher(for: .groceryIntentQueueChanged)
            .receive(on: DispatchQueue.main)) { _ in reload() }
    }

    static func explain(_ reason: GroceryIntentReason?) -> String {
        switch reason {
        case .interrupted?: return "Stocked was interrupted while adding this and can't tell whether it was added. Check your list, then add it or discard it."
        case .roleRefused?: return "Your household role can't add grocery items right now."
        case .expired?: return "This was waiting for over a week. Add it now or discard it."
        case .invalid?: return "Stocked couldn't read this as a grocery item."
        case .writeRejected?: return "The list refused this item. Nothing was added."
        case .flushFailed?: return "It was added but saving to the device failed. Check your list, then add it again or discard it."
        case nil: return "Waiting for your decision."
        }
    }

    private func reload() { entries = GroceryIntentQueue.load().filter { $0.state == .needsReview } }
}
