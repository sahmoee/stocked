import Foundation

@main
struct StockedReceiptOCRChecks {
    static func main() {
        let full = """
        Organic Milk 3.29
        APPLE 1.00
        APPLE 1.00
        Phone 555-555-0011 2.44
        123 Main Street 4.12
        VISA CARD 5.12
        """
        let clean = StockedAIPrivacy.receiptTextForCloud(full)
        let row: (String) -> [String: Any] = { ["raw": $0, "resolved": "Reviewed suggestion"] }
        var count = 0
        func check(_ name: String, _ passes: Bool) {
            precondition(passes, name)
            count += 1
            print("PASS", name)
        }
        check("only priced candidate product rows leave the scanner boundary", clean.components(separatedBy: .newlines) == ["Organic Milk 3.29", "APPLE 1.00", "APPLE 1.00"])
        check("double filtering is safe and idempotent", StockedAIPrivacy.receiptTextForCloud(clean) == clean)
        check("same physical product can occur twice", ReceiptOCRPolicy.groundCloudRows([row("Organic   MILK 3.29"), row("APPLE 1.00"), row("Apple 1.00")], in: clean)?.count == 3)
        check("missing occurrence falls back", ReceiptOCRPolicy.groundCloudRows([row("Organic Milk 3.29"), row("APPLE 1.00")], in: clean) == nil)
        check("injected occurrence falls back", ReceiptOCRPolicy.groundCloudRows([row("Organic Milk 3.29"), row("APPLE 1.00"), row("Phantom 1.00")], in: clean) == nil)
        check("sensitive row excluded from cloud result", ReceiptOCRPolicy.groundCloudRows([row("Phone 555-555-0011 2.44")], in: clean) == nil)
        check("older server no-raw payload falls back", ReceiptOCRPolicy.groundCloudRows([["name":"Apple"]], in: clean) == nil)
        check("empty scan cannot be accepted", ReceiptOCRPolicy.groundCloudRows([], in: "") == nil)
        let prefs = UserDefaults(suiteName: "stocked.fixture.\(UUID())")!
        check("opt-in defaults off", !StockedAIPrivacy.allows(.receiptText, defaults: prefs))
        prefs.set(true, forKey: StockedAIPrivacy.receiptTextKey)
        check("explicit receipt opt-in is scoped", StockedAIPrivacy.allows(.receiptText, defaults: prefs) && !StockedAIPrivacy.allows(.kitchen, defaults: prefs))
        prefs.set(false, forKey: StockedAIPrivacy.receiptTextKey)
        check("revoking consent disables cloud again", !StockedAIPrivacy.allows(.receiptText, defaults: prefs))
        print(count, "offline checks passed")
    }
}
