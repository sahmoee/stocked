// TripSplitView.swift — trip groups for Shared Costs (extends CostSplitting; never edits its ledger).
//
// LOCAL-ONLY: trips and their expenses are saved on this device, not synced and not in backups.
// That is deliberate: the household sync wire for shared expenses has no trip or currency fields, and
// an older client would fold trip rows into the legacy ledger. Legacy shared expenses are never
// moved into a trip here.
import SwiftUI

@MainActor
@Observable
final class TripSplitStore {
    static let shared = TripSplitStore()
    private let tripsKey = "stocked.splitTrips.v1", expensesKey = "stocked.splitTripExpenses.v1"
    var trips: [SplitTrip] = [] { didSet { LocalDatabase.shared.save(trips, key: tripsKey) } }
    var expenses: [TripExpense] = [] { didSet { LocalDatabase.shared.save(expenses, key: expensesKey) } }

    private init() {
        trips = LocalDatabase.shared.loadArray(SplitTrip.self, key: tripsKey) ?? []
        expenses = LocalDatabase.shared.loadArray(TripExpense.self, key: expensesKey) ?? []
    }

    /// Applies an already-validated restore plan (see KitchenBackupTripGuard / TripSplit.planBackupRestore).
    func apply(_ plan: TripRestorePlan) { trips = plan.trips; expenses = plan.expenses }

    func addTrip(name: String, currencyCode: String, people: [String]) throws {
        guard TripSplit.fractionDigits(currencyCode) != nil else { throw TripSplitError.invalidCurrency }
        let who = Array(Set(people.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })).sorted()
        guard !who.isEmpty else { throw TripSplitError.noParticipants }
        trips.append(SplitTrip(name: String(name.trimmingCharacters(in: .whitespaces).prefix(80)),
                               currencyCode: currencyCode, people: who))
    }

    func add(_ e: TripExpense, to trip: SplitTrip) throws {
        try TripSplit.validate(e, in: trip)
        expenses.append(e)
    }

    func remove(_ e: TripExpense) {
        expenses.removeAll { $0.id == e.id }
        ToastCenter.shared.undo("Removed \(e.label)") { [weak self] in self?.expenses.append(e) }
    }

    func removeTrip(_ t: SplitTrip) {
        let tripExpenses = expenses.filter { $0.tripID == t.id }
        trips.removeAll { $0.id == t.id }; expenses.removeAll { $0.tripID == t.id }
        ToastCenter.shared.undo("Removed trip \(t.name)", title: "Restore") { [weak self] in
            self?.trips.append(t); self?.expenses.append(contentsOf: tripExpenses)
        }
    }
}

struct TripListView: View {
    @Environment(AppSession.self) private var session
    private let store = TripSplitStore.shared
    @State private var showNew = false

    var body: some View {
        List {
            Section {
                if store.trips.isEmpty {
                    Text("No trips yet. A trip keeps one shopping run or holiday separate, in one currency.").foregroundStyle(.secondary)
                }
                ForEach(store.trips) { trip in
                    NavigationLink { TripDetailView(tripID: trip.id) } label: {
                        VStack(alignment: .leading) {
                            Text(trip.name).font(.headline)
                            Text("\(trip.currencyCode) · \(trip.people.joined(separator: ", "))").font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { idx in idx.map { store.trips[$0] }.forEach { store.removeTrip($0) } }
            } footer: {
                Text("Trips are saved on this device only. Your existing shared costs are not moved into a trip.")
            }
        }
        .navigationTitle("Trips")
        .toolbar { ToolbarItem(placement: .topBarTrailing) { Button { showNew = true } label: { Image(systemName: "plus").accessibilityLabel("New trip") } } }
        .stockedSheet(isPresented: $showNew) { NewTripSheet().environment(session) }
    }
}

private struct NewTripSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let people = SplitStore.shared.people
    @State private var name = ""
    @State private var currency = Locale.current.currency?.identifier ?? "USD"
    @State private var chosen: Set<String> = []
    @State private var extra = ""
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("Trip name (e.g. Lake weekend)", text: $name)
                Picker("Currency", selection: $currency) {
                    ForEach(Locale.commonISOCurrencyCodes.sorted(), id: \.self) { Text($0).tag($0) }
                }
                Section {
                    ForEach(people, id: \.self) { p in
                        Button { if chosen.contains(p) { chosen.remove(p) } else { chosen.insert(p) } } label: {
                            HStack { Text(p).foregroundStyle(.primary); Spacer(); if chosen.contains(p) { Image(systemName: "checkmark") } }
                        }
                    }
                    TextField("Someone else (optional)", text: $extra)
                } header: { Text("Who is on this trip?") } footer: {
                    Text("The currency is fixed for the trip. Different currencies are never converted or added together.")
                }
                if let error { Text(error).foregroundStyle(.orange) }
            }
            .navigationTitle("New trip").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        do {
                            try TripSplitStore.shared.addTrip(name: name, currencyCode: currency, people: Array(chosen) + [extra])
                            dismiss()
                        } catch { self.error = "Pick at least one person and a valid currency." }
                    }.disabled(name.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
    }
}

struct TripDetailView: View {
    let tripID: UUID
    private let store = TripSplitStore.shared
    @State private var showAdd = false

    private var trip: SplitTrip? { store.trips.first { $0.id == tripID } }
    private var tripExpenses: [TripExpense] { store.expenses.filter { $0.tripID == tripID }.sorted { $0.date > $1.date } }

    var body: some View {
        if let trip {
            List {
                Section("Settle up") {
                    switch Result(catching: { try TripSplit.settlements(store.expenses, in: trip) }) {
                    case .success(let transfers):
                        if tripExpenses.isEmpty { Text("No purchases yet.").foregroundStyle(.secondary) }
                        else if transfers.isEmpty { Text("Everyone's square.").foregroundStyle(.green) }
                        ForEach(Array(transfers.enumerated()), id: \.offset) { _, t in
                            HStack { Text("\(t.from) pays \(t.to)"); Spacer()
                                Text(TripSplit.format(t.minorUnits, currencyCode: trip.currencyCode)).bold() }
                        }
                    case .failure:
                        Label("This trip has an entry in another currency or an unknown person, so no total is shown. Remove or fix that entry.",
                              systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                    }
                }
                Section("Purchases") {
                    ForEach(tripExpenses) { e in
                        VStack(alignment: .leading) {
                            HStack { Text(e.label); Spacer(); Text(TripSplit.format(e.minorUnits, currencyCode: e.currencyCode)) }
                            Text("\(e.paidBy) paid · split \(e.sharedWith.isEmpty ? "evenly" : e.sharedWith.joined(separator: ", "))")
                                .font(.caption).foregroundStyle(.secondary)
                        }.accessibilityElement(children: .combine)
                    }
                    .onDelete { idx in idx.map { tripExpenses[$0] }.forEach { store.remove($0) } }
                }
            }
            .navigationTitle(trip.name)
            .toolbar { ToolbarItem(placement: .topBarTrailing) { Button { showAdd = true } label: { Image(systemName: "plus").accessibilityLabel("Add purchase") } } }
            .stockedSheet(isPresented: $showAdd) { AddTripExpenseSheet(trip: trip) }
        } else {
            ContentUnavailableView("Trip not found", systemImage: "airplane", description: Text("It may have been removed."))
        }
    }
}

private struct AddTripExpenseSheet: View {
    let trip: SplitTrip
    @Environment(\.dismiss) private var dismiss
    @State private var label = ""
    @State private var amount = ""
    @State private var paidBy = ""
    @State private var shared: Set<String> = []
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                TextField("What was it?", text: $label)
                TextField("Amount in \(trip.currencyCode)", text: $amount).keyboardType(.decimalPad)
                Picker("Paid by", selection: $paidBy) { ForEach(trip.people, id: \.self) { Text($0).tag($0) } }
                Section {
                    ForEach(trip.people, id: \.self) { p in
                        Button { if shared.contains(p) { shared.remove(p) } else { shared.insert(p) } } label: {
                            HStack { Text(p).foregroundStyle(.primary); Spacer(); if shared.contains(p) { Image(systemName: "checkmark") } }
                        }
                    }
                } header: { Text("Split between") } footer: { Text(shared.isEmpty ? "Nobody selected: splits evenly across the trip." : "Split \(shared.count) ways.") }
                if let error { Text(error).foregroundStyle(.orange) }
            }
            .navigationTitle("Add purchase").navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Save") { save() }.disabled(label.trimmingCharacters(in: .whitespaces).isEmpty) }
            }
            .onAppear { if paidBy.isEmpty { paidBy = trip.people.first ?? "" } }
        }
    }

    private func save() {
        do {
            let seps = TripSplit.separators(for: .current)
            let minor = try TripSplit.parseMinorUnits(amount, currencyCode: trip.currencyCode, decimalSeparator: seps.decimal,
                                                      groupingSeparator: seps.group,
                                                      indianGrouping: Locale.current.region?.identifier == "IN")
            let e = TripExpense(tripID: trip.id, label: String(label.trimmingCharacters(in: .whitespaces).prefix(120)),
                                minorUnits: minor, currencyCode: trip.currencyCode, paidBy: paidBy,
                                sharedWith: shared.count == trip.people.count ? [] : Array(shared).sorted())
            try TripSplitStore.shared.add(e, to: trip)
            dismiss()
        } catch {
            self.error = "Enter a positive amount in \(trip.currencyCode) with at most \(TripSplit.fractionDigits(trip.currencyCode) ?? 2) decimals."
        }
    }
}
