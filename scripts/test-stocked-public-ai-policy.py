#!/usr/bin/env python3
"""Compile the exact release policy, no simulator, account, or provider."""
from pathlib import Path
import re
import subprocess
import tempfile

root = Path(__file__).resolve().parents[1]
stocked = root / "Stocked"
def read(name):
    return (stocked / (name + ".swift")).read_text()

source = read("UnifiedWorker")
policy = re.search(r"^nonisolated enum StockedAIPrivacy \{.*?^}", source, re.M | re.S).group()
assert read("StockedWorkerClient").count("guard StockedAIPrivacy.allows(route.privacyScope)") == 2
assert "guard StockedAIPrivacy.hasUserOwnedCloudConnection else { return nil }" in read("StockedSession")
assert "modelAvailable: AppleOnDeviceAI.isAvailable" in read("SettingsPageView")
assert "if AppleOnDeviceIntent.isAvailable" in read("InventoryChangeProposal")
assert "if AppleOnDeviceReceipt.isAvailable" in read("ReceiptScannerView")
assert "StockedAIPrivacy.allows(.kitchen) && StockedWorkerClient.isConfigured" in read("RecipeGeneratorAI")
assert "StockedAIPrivacy.allows(.kitchen) && StockedWorkerClient.isConfigured" in read("RecipeImportAI")
assert "Toggle(\"Cloud AI" not in read("SettingsPageView") + read("ReceiptScannerView")
test = r"""
@main struct Fixture {
    static func main() {
        let name = "example.stocked.public-fixture.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        precondition(!StockedAIPrivacy.hasUserOwnedCloudConnection)
        for kitchen in [false, true] {
            for receipt in [false, true] {
                defaults.set(kitchen, forKey: StockedAIPrivacy.kitchenKey)
                defaults.set(receipt, forKey: StockedAIPrivacy.receiptTextKey)
                precondition(!StockedAIPrivacy.allows(.kitchen, defaults: defaults))
                precondition(!StockedAIPrivacy.allows(.receiptText, defaults: defaults))
                precondition(!StockedAIPrivacy.allows(.disabled, defaults: defaults))
                precondition(StockedAIPrivacy.deviceAvailability(modelAvailable: true) == .onDevice)
                precondition(StockedAIPrivacy.deviceAvailability(modelAvailable: false) == .unavailable)
                precondition(defaults.bool(forKey: StockedAIPrivacy.kitchenKey) == kitchen)
                precondition(defaults.bool(forKey: StockedAIPrivacy.receiptTextKey) == receipt)
            }
        }
        print("Public policy: 28 fresh/upgrade, device-ready/unready, and preference preservation checks passed")
    }
}
"""
with tempfile.TemporaryDirectory(prefix="StockedPublicAIPolicy-") as temporary:
    temp = Path(temporary)
    swift = temp / "fixture.swift"
    binary = temp / "fixture"
    swift.write_text("import Foundation\n" + policy + "\n" + test)
    subprocess.run(["swiftc", "-swift-version", "6", "-parse-as-library", str(swift), "-o", str(binary)], check=True)
    subprocess.run([str(binary)], check=True)
