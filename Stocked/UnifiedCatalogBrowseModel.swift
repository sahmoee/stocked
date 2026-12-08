import Foundation

extension UnifiedCatalogFeed {
    nonisolated struct DisplayRow: Identifiable, Sendable {
        let id: Key
        let title: String
        let record: Record
        let brand: String?
    }
}

extension UnifiedCatalogFeed.Cache {
    nonisolated func barcodeRow(_ raw: String) -> UnifiedCatalogFeed.DisplayRow? {
        guard let gtin = UnifiedCatalogFeed.canonicalGTIN(raw),
              let record = product(scannedBarcode: raw),
              case .product(let name, _, _) = record else { return nil }
        let productID = "product:" + gtin
        return .init(id: .init(kind: .product, id: productID), title: name, record: record,
                     brand: brandName(forProductID: productID))
    }

    nonisolated func displayRows(kind: UnifiedCatalogFeed.Kind, query: String) -> [UnifiedCatalogFeed.DisplayRow] {
        let term = String(query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        var output: [UnifiedCatalogFeed.DisplayRow] = []
        // Get a stable range of matches without collecting every row in the projection.
        let before: (UnifiedCatalogFeed.DisplayRow, UnifiedCatalogFeed.DisplayRow) -> Bool = { a, b in
            let comparison = a.title.localizedStandardCompare(b.title)
            return comparison == .orderedSame ? a.id.id < b.id.id : comparison == .orderedAscending
        }
        for (id, record) in records where id.kind == kind {
            let title: String
            switch record {
            case .recipe(let value, _, _, _), .brand(let value), .product(let value, _, _): title = value
            }
            let brand = kind == .product ? brandName(forProductID: id.id) : nil
            let gtinMatch: Bool
            if case .product(_, _, let gtin?) = record, let queryGTIN = UnifiedCatalogFeed.canonicalGTIN(term) {
                gtinMatch = gtin == queryGTIN
            } else { gtinMatch = false }
            guard gtinMatch || term.isEmpty || title.localizedCaseInsensitiveContains(term) ||
                brand?.localizedCaseInsensitiveContains(term) == true else { continue }
            let candidate = UnifiedCatalogFeed.DisplayRow(id: id, title: title, record: record, brand: brand)
            if output.count >= 60 {
                guard let last = output.last, before(candidate, last) else { continue }
                output.removeLast()
            }
            let index = output.firstIndex { before(candidate, $0) } ?? output.endIndex
            output.insert(candidate, at: index)
        }
        return output
    }
}
