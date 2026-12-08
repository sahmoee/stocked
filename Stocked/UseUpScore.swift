// UseUpScore.swift — deterministic "use soon" tie-breaker for Cook Now (pure, no app types).
//
// It never changes readiness, dietary exclusion or the reservation rule; it only orders recipes
// that are otherwise equal. Items already past their date earn nothing. "Use soon" is a planning
// nudge, not a food-safety statement.
import Foundation

nonisolated struct ExpiringStock: Sendable, Equatable {
    var name: String
    var daysUntilExpiry: Int       // 0 = today … horizonDays
}

nonisolated enum UseUpScore {
    /// Bump when the formula changes so persisted Cook Now results are not reused.
    static let version = 2
    static let horizonDays = 3

    /// Identity of "today" in the user's current time zone. Part of every cache key, so a ranking
    /// computed yesterday (or in another time zone) is never served today.
    static func dayStamp(now: Date, calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: now)
        return "\(c.year ?? 0)-\(c.month ?? 0)-\(c.day ?? 0)@\(calendar.timeZone.identifier)#v\(version)"
    }

    static func daysUntil(_ expiry: Date, now: Date, calendar: Calendar) -> Int {
        calendar.dateComponents([.day], from: calendar.startOfDay(for: now),
                                to: calendar.startOfDay(for: expiry)).day ?? Int.max
    }

    /// Available, unexpired items due within the horizon.
    static func expiring(items: [(name: String, expiry: Date?, isAvailable: Bool)],
                         now: Date, calendar: Calendar) -> [ExpiringStock] {
        items.compactMap { item in
            guard item.isAvailable, let e = item.expiry else { return nil }
            let d = daysUntil(e, now: now, calendar: calendar)
            guard d >= 0, d <= horizonDays else { return nil }
            return ExpiringStock(name: item.name, daysUntilExpiry: d)
        }
    }

    /// 0…1. Each required ingredient that is satisfied directly from stock expiring within the
    /// horizon contributes more the sooner it is due; the sum is divided by the number of required
    /// ingredients so a recipe that is mostly about the expiring item outranks one that merely
    /// touches it. (Per-ingredient share, not gram share: recipe amounts are free text.)
    static func score(inStockRequired: [String], requiredCount: Int, expiring: [ExpiringStock],
                      namesMatch: (String, String) -> Bool) -> Double {
        guard requiredCount > 0, !expiring.isEmpty else { return 0 }
        var total = 0.0
        for ingredient in inStockRequired {
            let soonest = expiring.filter { namesMatch(ingredient, $0.name) }.map(\.daysUntilExpiry).min()
            guard let d = soonest else { continue }
            total += Double(horizonDays + 1 - d) / Double(horizonDays + 1)
        }
        return min(1, total / Double(requiredCount))
    }

    struct RankKey: Sendable, Equatable {
        var unresolved: Int
        var usesReserved: Bool
        var readinessRank: Int        // CookNowReadiness.rawValue: exact < readyWithSwap < swapNeedsReview …
        var score: Double
    }

    /// The Ready Now order, used verbatim by Cook Now: unresolved count, then reservation sink, then
    /// the explicit readiness tier, and only then the use-soon score. The score can never outrank readiness.
    static func ranksBefore(_ a: RankKey, _ b: RankKey) -> Bool {
        if a.unresolved != b.unresolved { return a.unresolved < b.unresolved }
        if a.usesReserved != b.usesReserved { return !a.usesReserved }
        if a.readinessRank != b.readinessRank { return a.readinessRank < b.readinessRank }
        return a.score > b.score
    }
}
