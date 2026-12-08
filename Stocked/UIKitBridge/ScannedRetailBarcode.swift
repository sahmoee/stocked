// Vision's symbology disambiguates compressed UPC-E from an unrelated EAN-8.
nonisolated enum ScannedRetailBarcode {
    static func payload(_ raw: String, isUPCE: Bool) -> String? {
        guard isUPCE else { return raw }
        let bytes = Array(raw.utf8)
        guard bytes.allSatisfy({ (48...57).contains($0) }) else { return nil }
        if bytes.count == 12 { return validUPCA(bytes) ? raw : nil }
        guard bytes.count == 8, bytes[0] == 48 || bytes[0] == 49 else { return nil }
        let zero: UInt8 = 48
        let n = bytes[0], a = bytes[1], b = bytes[2], c = bytes[3]
        let d = bytes[4], e = bytes[5], f = bytes[6], check = bytes[7]
        let expanded: [UInt8]
        switch f {
        case 48...50: expanded = [n, a, b, f, zero, zero, zero, zero, c, d, e, check]
        case 51: expanded = [n, a, b, c, zero, zero, zero, zero, zero, d, e, check]
        case 52: expanded = [n, a, b, c, d, zero, zero, zero, zero, zero, e, check]
        default: expanded = [n, a, b, c, d, e, zero, zero, zero, zero, f, check]
        }
        return validUPCA(expanded) ? String(decoding: expanded, as: UTF8.self) : nil
    }

    private static func validUPCA(_ bytes: [UInt8]) -> Bool {
        guard bytes.count == 12, bytes.contains(where: { $0 != 48 }) else { return false }
        return bytes.enumerated().reduce(0) { result, pair in
            result + Int(pair.element - 48) * (pair.offset.isMultiple(of: 2) ? 3 : 1)
        }.isMultiple(of: 10)
    }
}
