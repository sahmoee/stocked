// TripSplit.swift — per-trip cost groups with a currency fixed for the trip (pure; no UI).
//
// Money rules: amounts are integers in the currency's minor unit; shares are allocated with a
// deterministic remainder (participants sorted by name, the first `remainder` get one extra minor
// unit), so the shares always add back to the exact total. Different currencies are never
// converted or summed: an expense whose currency differs from its trip is rejected, and the
// trip reports "mixed currency" instead of a number. Legacy ledger expenses are never assigned
// to a trip here.
import Foundation

nonisolated struct SplitTrip: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var name: String
    var currencyCode: String               // ISO 4217, fixed at creation
    var people: [String]
    var createdAt = Date()
    var isClosed = false
}

nonisolated struct TripExpense: Codable, Identifiable, Equatable, Sendable {
    var id = UUID()
    var tripID: UUID
    var label: String
    var minorUnits: Int                    // > 0
    var currencyCode: String               // copy of the trip's currency at entry time
    var paidBy: String
    var sharedWith: [String]               // empty = everyone in the trip
    var date = Date()
}

nonisolated struct TripTransfer: Equatable, Sendable { var from: String; var to: String; var minorUnits: Int }

nonisolated enum TripSplitError: Error, Equatable {
    case invalidAmount, mixedCurrency, unknownPerson, noParticipants, invalidCurrency
}

nonisolated enum TripSplit {
    static let maxMinorUnits = 1_000_000_000_00   // 1 billion major units, any currency: refuses absurd input

    /// Minor-unit exponent for a currency (USD 2, JPY 0, KWD 3). nil for an unknown code.
    static func fractionDigits(_ code: String) -> Int? {
        guard code.count == 3, code.allSatisfy({ $0.isASCII && $0.isLetter }), code == code.uppercased() else { return nil }
        let f = NumberFormatter(); f.numberStyle = .currency; f.currencyCode = code; f.locale = Locale(identifier: "en_US")
        guard Locale.commonISOCurrencyCodes.contains(code) else { return nil }
        return f.maximumFractionDigits
    }

    /// Separators a locale uses, for the strict parser below.
    static func separators(for locale: Locale) -> (decimal: Character, group: Character?) {
        let d = locale.decimalSeparator?.first ?? "."
        let g = locale.groupingSeparator?.first
        return (d, g == d ? nil : g)
    }

    /// Parses user text ("12.5", "1,299.99") into minor units without floating point. Strict: grouping
    /// separators are VALIDATED, never silently stripped — in a locale grouping by commas, "1,23" is an
    /// error (not 123), and "1,2345" too. Accepts ungrouped digits, or groups of exactly three after a
    /// first group of 1–3 digits (and the Indian 3-then-2 pattern for the IN region). Rejects signs,
    /// symbols, exponents, extra decimals, too many decimals for the currency, zero and overflow.
    static func parseMinorUnits(_ text: String, currencyCode: String, decimalSeparator: Character = ".",
                                groupingSeparator: Character? = nil, indianGrouping: Bool = false) throws -> Int {
        guard let digits = fractionDigits(currencyCode) else { throw TripSplitError.invalidCurrency }
        let group: Character? = groupingSeparator ?? (decimalSeparator == "." ? "," : ".")
        let spaceLike: Set<Character> = [" ", "\u{00A0}", "\u{202F}", "\u{2009}"]
        let isGroup: (Character) -> Bool = { c in c == group || (group.map(spaceLike.contains) ?? false) && spaceLike.contains(c) }
        let cleaned = text.trimmingCharacters(in: .whitespaces)
        guard !cleaned.isEmpty, cleaned.count <= 32 else { throw TripSplitError.invalidAmount }
        // Split once on the decimal separator; every other character must be a digit or a grouping separator.
        let halves = cleaned.split(separator: decimalSeparator, maxSplits: 2, omittingEmptySubsequences: false)
        guard halves.count <= 2 else { throw TripSplitError.invalidAmount }
        let intPart = String(halves[0])
        var frac = halves.count == 2 ? String(halves[1]) : ""
        guard frac.allSatisfy({ $0.isASCII && $0.isNumber }), frac.count <= digits else { throw TripSplitError.invalidAmount }
        // Integer part: validate grouping.
        var intDigits = ""
        if intPart.contains(where: isGroup) {
            let groups = intPart.split(omittingEmptySubsequences: false, whereSeparator: isGroup).map(String.init)
            guard groups.count >= 2, groups.allSatisfy({ !$0.isEmpty && $0.allSatisfy { $0.isASCII && $0.isNumber } }) else { throw TripSplitError.invalidAmount }
            let first = groups[0], rest = Array(groups.dropFirst())
            let western = (1...3).contains(first.count) && rest.allSatisfy { $0.count == 3 }
            let indian = indianGrouping && first.count <= 2 && rest.last?.count == 3
                && rest.dropLast().allSatisfy { $0.count == 2 }
            guard western || indian else { throw TripSplitError.invalidAmount }
            intDigits = groups.joined()
        } else {
            guard intPart.allSatisfy({ $0.isASCII && $0.isNumber }) else { throw TripSplitError.invalidAmount }
            intDigits = intPart
        }
        guard intDigits.count <= 12 else { throw TripSplitError.invalidAmount }
        if intDigits.isEmpty && frac.isEmpty { throw TripSplitError.invalidAmount }
        while frac.count < digits { frac.append("0") }
        guard let whole = Int(intDigits.isEmpty ? "0" : intDigits), let fracValue = Int(frac.isEmpty ? "0" : frac) else { throw TripSplitError.invalidAmount }
        var scale = 1; for _ in 0..<digits { scale *= 10 }
        let (m, o1) = whole.multipliedReportingOverflow(by: scale)
        let (total, o2) = m.addingReportingOverflow(fracValue)
        guard !o1, !o2, total > 0, total <= maxMinorUnits else { throw TripSplitError.invalidAmount }
        return total
    }

    /// Exact allocation: shares sum to `total`; the remainder goes to the first names in sorted order.
    static func allocate(total: Int, among people: [String]) -> [(person: String, minorUnits: Int)] {
        let sorted = Array(Set(people)).sorted()
        guard !sorted.isEmpty, total >= 0 else { return [] }
        let base = total / sorted.count, remainder = total % sorted.count
        return sorted.enumerated().map { ($1, base + ($0 < remainder ? 1 : 0)) }
    }

    static func validate(_ e: TripExpense, in trip: SplitTrip) throws {
        guard e.currencyCode == trip.currencyCode else { throw TripSplitError.mixedCurrency }
        guard e.minorUnits > 0, e.minorUnits <= maxMinorUnits else { throw TripSplitError.invalidAmount }
        guard trip.people.contains(e.paidBy), e.sharedWith.allSatisfy(trip.people.contains) else { throw TripSplitError.unknownPerson }
        guard !trip.people.isEmpty else { throw TripSplitError.noParticipants }
    }

    /// Net minor units per person: positive = owed. Throws on a mixed-currency expense; never converts.
    static func balances(_ expenses: [TripExpense], in trip: SplitTrip) throws -> [String: Int] {
        var net: [String: Int] = [:]
        trip.people.forEach { net[$0] = 0 }
        for e in expenses where e.tripID == trip.id {
            try validate(e, in: trip)
            net[e.paidBy, default: 0] += e.minorUnits
            let who = e.sharedWith.isEmpty ? trip.people : e.sharedWith
            for share in allocate(total: e.minorUnits, among: who) { net[share.person, default: 0] -= share.minorUnits }
        }
        return net
    }

    /// Greedy settle-up on integers; ties broken by name so the result is deterministic.
    static func settlements(_ expenses: [TripExpense], in trip: SplitTrip) throws -> [TripTransfer] {
        var net = try balances(expenses, in: trip)
        var out: [TripTransfer] = []
        while out.count < 200 {
            guard let debtor = net.filter({ $0.value < 0 }).min(by: { ($0.value, $0.key) < ($1.value, $1.key) }),
                  let creditor = net.filter({ $0.value > 0 }).max(by: { ($0.value, $1.key) < ($1.value, $0.key) }) else { break }
            let amount = min(-debtor.value, creditor.value)
            out.append(TripTransfer(from: debtor.key, to: creditor.key, minorUnits: amount))
            net[debtor.key]! += amount; net[creditor.key]! -= amount
        }
        return out
    }

    static func totalMinorUnits(_ expenses: [TripExpense], in trip: SplitTrip) throws -> Int {
        try expenses.filter { $0.tripID == trip.id }.reduce(0) { sum, e in
            guard e.currencyCode == trip.currencyCode else { throw TripSplitError.mixedCurrency }
            return sum + e.minorUnits
        }
    }

    static func format(_ minor: Int, currencyCode: String, locale: Locale = .current) -> String {
        let digits = fractionDigits(currencyCode) ?? 2
        var scale = Decimal(1); for _ in 0..<digits { scale *= 10 }
        return (Decimal(minor) / scale).formatted(.currency(code: currencyCode).locale(locale))
    }
}

nonisolated struct TripRestorePlan: Equatable, Sendable {
    var trips: [SplitTrip]
    var expenses: [TripExpense]
}

nonisolated extension TripSplit {
    static func isValid(_ t: SplitTrip) -> Bool {
        fractionDigits(t.currencyCode) != nil && !t.people.isEmpty && Set(t.people).count == t.people.count
            && t.people.allSatisfy { !$0.trimmingCharacters(in: .whitespaces).isEmpty && $0.count <= 80 }
            && !t.name.trimmingCharacters(in: .whitespaces).isEmpty && t.name.count <= 80
    }

    /// Validates an incoming backup's trip data BEFORE any mutation. Returns nil when anything is invalid
    /// (bad currency, unknown trip/person reference, mixed-currency expense, non-positive/absurd money,
    /// duplicate ids) so the caller leaves existing data untouched. Omitted (nil) sections keep what exists;
    /// in merge mode incoming rows are added by id and never overwrite an existing row.
    static func planBackupRestore(incomingTrips: [SplitTrip]?, incomingExpenses: [TripExpense]?,
                                  existingTrips: [SplitTrip], existingExpenses: [TripExpense], merge: Bool) -> TripRestorePlan? {
        if let t = incomingTrips, Set(t.map(\.id)).count != t.count { return nil }
        if let e = incomingExpenses, Set(e.map(\.id)).count != e.count { return nil }
        guard (incomingTrips ?? []).allSatisfy(isValid) else { return nil }
        let trips = incomingTrips.map { merge ? existingTrips + $0.filter { n in !existingTrips.contains { $0.id == n.id } } : $0 } ?? existingTrips
        let expenses: [TripExpense]
        if let e = incomingExpenses {
            expenses = merge ? existingExpenses + e.filter { n in !existingExpenses.contains { $0.id == n.id } } : e
        } else { expenses = existingExpenses }       // omitted: keep, then verify references below
        let byID = Dictionary(trips.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        for e in expenses {
            guard let trip = byID[e.tripID], (try? validate(e, in: trip)) != nil else { return nil }
        }
        return TripRestorePlan(trips: trips, expenses: expenses)
    }
}
