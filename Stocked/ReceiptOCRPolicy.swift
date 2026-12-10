import Foundation

/// Require cloud rows to name their exact source item line. The cloud never
/// supplies inventory records directly, and unsupported output falls back
/// to the basic parser instead of inventing or dropping receipt items.
nonisolated enum ReceiptOCRPolicy {
    static func groundCloudRows(_ rows: [[String: Any]], in sentText: String) -> [[String: Any]]? {
        func normalized(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        }
        var remaining: [String: Int] = [:]
        for line in sentText.split(whereSeparator: \.isNewline) {
            remaining[normalized(String(line)), default: 0] += 1
        }
        guard !rows.isEmpty, !remaining.isEmpty else { return nil }
        for object in rows {
            guard let raw = object["raw"] as? String else { return nil }
            let key = normalized(raw)
            guard let count = remaining[key], count > 0 else { return nil }
            remaining[key] = count - 1
        }
        // A seemingly valid partial reply must not silently omit source rows.
        return remaining.values.allSatisfy { $0 == 0 } ? rows : nil
    }
}
