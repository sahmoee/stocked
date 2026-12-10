import Foundation

/// Local proposal only. Do not send pantry rows or mutate a canonical
/// product. A future review UI must display every public value before consent.
nonisolated enum ProductContributionDraft {
    static let submissionEnabled = false

    enum Unit: String, Codable, Sendable { case grams, milliliters, count }

    struct Pack: Codable, Equatable, Hashable, Sendable {
        let amount: Double
        let unit: Unit
    }

    struct Preview: Codable, Equatable, Sendable {
        let product: String
        let brand: String?
        let gtin: String?
        let pack: Pack?

        // Without an exact GTIN, an incomplete name alone doesn't establish
        // identity. Different package sizes are always separate proposals.
        var identity: Identity? {
            if let gtin { return .barcode(gtin) }
            guard let brand, let pack else { return nil }
            return .named(brand: Self.fold(brand), product: Self.fold(product), pack: pack)
        }

        private static func fold(_ text: String) -> String {
            text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
                         locale: Locale(identifier: "en_US_POSIX"))
        }
    }

    enum Identity: Equatable, Hashable, Sendable {
        case barcode(String)
        case named(brand: String, product: String, pack: Pack)
    }

    static func prepare(product: String, brand: String?, rawGTIN: String?, pack: Pack?) -> Preview? {
        guard let product = cleaned(product) else { return nil }
        let cleanBrand = brand.flatMap(cleaned)
        if brand != nil && cleanBrand == nil { return nil }
        let gtin = rawGTIN.flatMap(UnifiedCatalogFeed.canonicalGTIN)
        if rawGTIN != nil && gtin == nil { return nil }
        if let pack {
            guard pack.amount.isFinite, (0.01...100_000).contains(pack.amount) else { return nil }
            if pack.unit == .count && pack.amount != pack.amount.rounded(.towardZero) { return nil }
        }
        return Preview(product: product, brand: cleanBrand, gtin: gtin, pack: pack)
    }

    private static func cleaned(_ raw: String) -> String? {
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, value.utf8.count <= 120,
              value.unicodeScalars.contains(where: CharacterSet.letters.contains),
              !value.contains("@"), !value.contains("://"),
              !value.unicodeScalars.contains(where: {
                  $0.properties.generalCategory == .control || $0.properties.generalCategory == .format
              }) else { return nil }
        return value.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
