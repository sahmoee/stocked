import Foundation

nonisolated enum ReceiptReviewRetry {
    /// A retry may recover a line not found earlier, but it must not replace a
    /// reviewed row, re-check an excluded item, or discard an earlier page.
    static func merging<Row>(reviewed: [Row], recovered: [Row], excluding: Set<String> = [],
                             key: (Row) -> String) -> [Row] {
        var seen = Set(reviewed.map(key).filter { !$0.isEmpty }).union(excluding)
        return reviewed + recovered.filter {
            let identity = key($0)
            return !identity.isEmpty && seen.insert(identity).inserted
        }
    }
}
