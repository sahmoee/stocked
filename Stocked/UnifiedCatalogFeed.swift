import Foundation

/// Staged public projection only. No URLSession wiring or private store integration.
nonisolated enum UnifiedCatalogFeed {
    static let enabled = false
    static let path = "/catalog/v1/changes"
    static let maxPageBytes = 4 * 1024 * 1024
    static let maxPageLimit = 500

    enum FeedError: Error, Equatable { case invalidPage, invalidRecord }
    enum Kind: String, Codable, Hashable, Sendable { case recipe, brand, product }
    enum Operation: String, Decodable, Sendable { case upsert, delete }

    struct Key: Codable, Hashable, Sendable { let kind: Kind; let id: String }
    enum Record: Codable, Equatable, Sendable {
        case recipe(title: String, ingredients: [String], instructions: [String], servings: Int?)
        case brand(name: String)
        case product(name: String, brandId: String?, gtin: String?)
    }

    struct Change: Decodable, Sendable {
        let key: Key
        let revision: Int
        let operation: Operation
        let record: Record?

        private enum CodingKeys: String, CodingKey { case kind, id, revision, operation, record }
        private enum RecordKeys: String, CodingKey { case title, ingredients, instructions, servings, name, brandId, gtin }
        private struct AnyKey: CodingKey {
            var stringValue: String
            var intValue: Int? { nil }
            init?(intValue: Int) { return nil }
            init?(stringValue: String) { self.stringValue = stringValue }
        }

        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            let kind = try values.decode(Kind.self, forKey: .kind)
            let id = try values.decode(String.self, forKey: .id)
            revision = try values.decode(Int.self, forKey: .revision)
            operation = try values.decode(Operation.self, forKey: .operation)
            guard Self.validID(id), revision > 0 else { throw FeedError.invalidRecord }
            key = .init(kind: kind, id: id)
            if operation == .delete {
                guard !values.contains(.record) else { throw FeedError.invalidRecord }
                record = nil
                return
            }
            let keys = try values.nestedContainer(keyedBy: AnyKey.self, forKey: .record)
            let forbidden: Set<String> = ["household","householdid","owner","ownerid","notes","privatenotes",
                "originaltext","private","userdata","appleuserid","email","useremail","privatepayload"]
            guard !keys.allKeys.contains(where: {
                forbidden.contains($0.stringValue.lowercased().filter(\.isLetter))
            }) else { throw FeedError.invalidRecord }
            let row = try values.nestedContainer(keyedBy: RecordKeys.self, forKey: .record)
            switch kind {
            case .recipe:
                let title = try row.decode(String.self, forKey: .title)
                let ingredients = try row.decode([String].self, forKey: .ingredients)
                let instructions = try row.decode([String].self, forKey: .instructions)
                let servings = try row.decodeIfPresent(Int.self, forKey: .servings)
                guard Self.validText(title), Self.validLines(ingredients), Self.validLines(instructions),
                    servings.map({ $0 > 0 }) ?? true else { throw FeedError.invalidRecord }
                record = .recipe(title: title, ingredients: ingredients, instructions: instructions, servings: servings)
            case .brand:
                let name = try row.decode(String.self, forKey: .name)
                guard Self.validText(name) else { throw FeedError.invalidRecord }
                record = .brand(name: name)
            case .product:
                let name = try row.decode(String.self, forKey: .name)
                let brandId = try row.decodeIfPresent(String.self, forKey: .brandId)
                let gtin = try row.decodeIfPresent(String.self, forKey: .gtin)
                guard Self.validText(name), brandId.map(Self.validID) ?? true,
                    gtin.map({ UnifiedCatalogFeed.canonicalGTIN($0) == $0 }) ?? true else { throw FeedError.invalidRecord }
                record = .product(name: name, brandId: brandId, gtin: gtin)
            }
        }

        private static func validID(_ value: String) -> Bool {
            validText(value) && value.utf8.count <= 256 && value == value.trimmingCharacters(in: .whitespacesAndNewlines)
                && !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        }
        private static func validText(_ value: String) -> Bool {
            value.utf8.count <= 8_192 && !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        private static func validLines(_ lines: [String]) -> Bool {
            !lines.isEmpty && lines.count <= 500 && lines.allSatisfy(validText)
        }

    }

    /// Call after a known UPC-E camera symbol has been expanded. Unknown raw eight
    /// digits are treated as GTIN-8, never guessed to be compressed UPC-E.
    static func canonicalGTIN(_ value: String) -> String? {
        let bytes = Array(value.utf8)
        guard [8, 12, 13, 14].contains(bytes.count),
              bytes.allSatisfy({ (48...57).contains($0) }),
              bytes.contains(where: { $0 != 48 }) else { return nil }
        let prefix = 14 - bytes.count
        let sum = bytes.enumerated().reduce(0) {
            $0 + Int($1.element - 48) * (($1.offset + prefix).isMultiple(of: 2) ? 3 : 1)
        }
        guard sum.isMultiple(of: 10) else { return nil }
        return String(repeating: "0", count: prefix) + value
    }

    struct Page: Decodable, Sendable {
        let schemaVersion: Int
        let changes: [Change]
        let nextRevision: Int
        let hasMore: Bool
    }

    /// Only public feed records are addressable. Neither a private store nor a title/barcode
    /// join enters this model, so a public tombstone cannot remove an owner-authored record.
    struct Cache: Codable, Sendable {
        private(set) var revision = 0
        private(set) var records: [Key: Record] = [:]

        /// Resolves only a public brand ID, never a private overlay or a similar display name.
        func brandName(forProductID id: String) -> String? {
            guard case .product(_, let brandID?, _)? = records[.init(kind: .product, id: id)],
                  case .brand(let name)? = records[.init(kind: .brand, id: brandID)] else { return nil }
            return name
        }

        /// Uses the canonical product ID from the publisher, not a matching name.
        func product(scannedBarcode: String) -> Record? {
            guard let canonical = UnifiedCatalogFeed.canonicalGTIN(scannedBarcode),
                  case .product(_, _, let gtin)? = records[.init(kind: .product, id: "product:" + canonical)],
                  gtin == canonical else { return nil }
            return records[.init(kind: .product, id: "product:" + canonical)]
        }

        @discardableResult mutating func apply(_ data: Data, requestedAfter: Int, limit: Int) throws -> Bool {
            guard requestedAfter >= 0, (1...UnifiedCatalogFeed.maxPageLimit).contains(limit),
                  data.count <= UnifiedCatalogFeed.maxPageBytes else { throw FeedError.invalidPage }
            let page = try JSONDecoder().decode(Page.self, from: data)
            guard page.schemaVersion == 1, page.changes.count <= limit else { throw FeedError.invalidPage }
            var cursor = requestedAfter
            for change in page.changes {
                guard change.revision > cursor else { throw FeedError.invalidPage }
                cursor = change.revision
            }
            guard cursor == page.nextRevision,
                !page.hasMore || !page.changes.isEmpty else { throw FeedError.invalidPage }
            // Completed/stale replay can't revert the current projection.
            guard requestedAfter == revision else {
                if requestedAfter < revision, page.nextRevision <= revision { return false }
                throw FeedError.invalidPage
            }
            // All checks precede any write. Apply without an intermediate copy of the full cache.
            for change in page.changes { records[change.key] = change.record }
            revision = page.nextRevision
            return !page.changes.isEmpty
        }
    }
}
