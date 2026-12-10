#!/bin/bash
set -eu
temp="$(mktemp -d)"
trap 'rm -rf "$temp"' EXIT
awk 'BEGIN {print "import Foundation"} /nonisolated enum StockedAIPrivacy/ { copying=1 } /\/\/\/ AI and session credentials/ {exit} copying { print }' Stocked/UnifiedWorker.swift > "$temp/Privacy.swift"
swiftc -swift-version 6 Stocked/ReceiptOCRPolicy.swift "$temp/Privacy.swift" scripts/StockedReceiptOCRChecks.swift -o "$temp/check"
"$temp/check"
swiftc -frontend -parse Stocked/ReceiptScannerView.swift Stocked/ReceiptOCRPolicy.swift
