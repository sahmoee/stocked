// AIInventoryAssistantView.swift
//
// Lets the user change their inventory in plain language: "I used the rest of the broccoli",
// "set the milk to half", "I bought 3 cans of beans", or "clear all my inventory". The request is
// handled locally first, with the existing authorized Worker path only when the user opts in;
// the user reviews and confirms changes in the shared ReconcileSheet before anything is applied. Nothing is changed
// without confirmation, and clearing all is restorable via the toast the reconcile flow shows.

import SwiftUI

struct AIInventoryAssistantView: View {
    @Environment(AppSession.self) var session
    @Environment(\.dismiss) var dismiss
    @Environment(\.stockedDismiss) var stockedDismiss
    private func close() { if let stockedDismiss { stockedDismiss() } else { dismiss() } }

    @AppStorage(StockedAIPrivacy.kitchenKey) private var kitchenCloudAI = false
    @State private var request: String = ""
    @State private var parser = InventoryIntentParser()
    // Identity-driven sheet payload — .sheet(item:) can't race the way a separate Bool +
    // optional can (the classic "first tap opens a blank sheet" bug).
    private struct ReviewPayload: Identifiable { let id = UUID(); let changes: [ProposedChange] }
    @State private var reviewPayload: ReviewPayload? = nil
    @State private var noChanges = false
    @FocusState private var focused: Bool
    // #FB4 — AI Inventory Scan: one-tap whole-inventory tidy-up.
    @State private var scanner = AIInventoryScanner()
    private struct ScanPayload: Identifiable { let id = UUID(); let updates: [InventoryScanUpdate] }
    @State private var scanPayload: ScanPayload? = nil
    @State private var scanClean = false

    private var ink: Color { session.isDarkMode ? Color.stockedWhite : Color.stockedCharcoal }
    private var fieldBg: Color { session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.45) }

    private let examples = [
        "I used the rest of the broccoli",
        "Set the milk to half",
        "I bought 3 cans of beans",
        "Clear all my inventory"
    ]

    var body: some View {
        ZStack {
            session.themeBgColor.ignoresSafeArea()
            VStack(spacing: 0) {
                header
                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        scanSection
                        field
                        if let err = parser.lastError {
                            Text(err).scaledFont(13).foregroundStyle(Color.stockedWarningInk)
                        }
                        if noChanges {
                            Text("Couldn't find anything to change from that. Try naming an item you have.")
                                .scaledFont(13).foregroundStyle(session.themeTextColor.opacity(0.7))
                        }
                        examplesBlock
                        askButton
                        if !kitchenCloudAI {
                            Text("Kitchen Cloud AI is off. Standard changes and scans stay on this device.")
                                .scaledFont(12).foregroundStyle(session.themeTextColor.opacity(0.7))
                        }
                    }
                    .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 40)
                }
            }
        }
        .stockedSheet(item: $reviewPayload) { payload in
            ReconcileSheet(
                title: "Review Changes",
                subtitle: "Confirm what should change in your inventory. Nothing is applied until you tap Apply.",
                changes: payload.changes,
                origin: .assistant,
                onApply: { _ in close() }
            ).environment(session)
        }
        .stockedSheet(item: $scanPayload) { payload in
            AIInventoryScanView(updates: payload.updates).environment(session)
        }
    }

    // #FB4 — one-tap scan of the whole inventory: cleaned-up names, corrected storage
    // locations, nutrition estimates, and expiry estimates, all reviewed before applying.
    private var scanSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Scan your inventory")
                .scaledFont(12.5, weight: .semibold).foregroundStyle(session.themeTextColor.opacity(0.7))
            Button {
                Task { await runScan() }
            } label: {
                HStack(alignment: .top, spacing: 12) {
                    ZStack {
                        Circle().fill(Color.stockedGold.opacity(0.14)).frame(width: 40, height: 40)
                        if scanner.isScanning {
                            ProgressView().scaleEffect(0.8).tint(Color.stockedGold)
                        } else {
                            Image(systemName: "wand.and.stars")
                                .scaledFont(16).foregroundStyle(Color.stockedAccentInk)
                        }
                    }
                    VStack(alignment: .leading, spacing: 3) {
                        Text(scanner.isScanning ? "Scanning your inventory…" : "AI Inventory Scan")
                            .scaledFont(15, weight: .semibold)
                            .foregroundStyle(session.themeTextColor)
                        Text(AppleOnDeviceAI.isAvailable || kitchenCloudAI
                             ? "Suggests clearer item names, better storage, and missing nutrition or expiry estimates. You choose what to apply."
                             : "Checks storage and estimates missing dates on this device. Name and nutrition suggestions need Apple Intelligence or optional Kitchen Cloud AI.")
                            .scaledFont(12)
                            .foregroundStyle(session.themeTextColor.opacity(0.7))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .scaledFont(12, weight: .semibold)
                        .foregroundStyle(session.themeTextColor.opacity(0.7))
                        .padding(.top, 12)
                }
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(fieldBg))
            }
            .buttonStyle(.plain)
            .disabled(scanner.isScanning)
            .accessibilityIdentifier("stocked.inventory.scanForSuggestions")

            if let err = scanner.lastError {
                Text(err).scaledFont(12.5).foregroundStyle(Color.stockedWarningInk)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if scanClean {
                Text("Your inventory already looks tidy — nothing to suggest.")
                    .scaledFont(12.5).foregroundStyle(session.themeTextColor.opacity(0.7))
            }
        }
    }

    private func runScan() async {
        scanClean = false
        focused = false
        guard let updates = await scanner.scan(store: session.guestStore) else { return }
        if updates.isEmpty { scanClean = true; return }
        scanPayload = ScanPayload(updates: updates)
    }

    private var header: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Inventory Assistant")
                    .font(.stockedSerif(24, weight: .bold))
                    .foregroundStyle(session.themeTextColor)
                Text("Scan for suggestions or tell me what changed.")
                    .scaledFont(12.5).foregroundStyle(session.themeTextColor.opacity(0.7))
            }
            Spacer()
            Button { close() } label: {
                Image(systemName: "xmark")
                    .scaledFont(13, weight: .semibold)
                    .foregroundStyle(session.themeTextColor.opacity(0.7))
                    .frame(width: 44, height: 44)
                    .background((session.isDarkMode ? Color.stockedWhite : Color.stockedCharcoal).opacity(0.08))
                    .clipShape(Circle())
            }.buttonStyle(.plain)
        }
        .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 12)
    }

    private var field: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("What changed?")
                .scaledFont(12.5, weight: .semibold).foregroundStyle(session.themeTextColor.opacity(0.7))
            TextField("e.g. I finished the eggs and used half the butter", text: $request, axis: .vertical)
                    .textFieldStyle(.plain)
                .lineLimit(2...)
                .scaledFont(15).foregroundStyle(ink)
                .focused($focused)
                .padding(12)
                .background(RoundedRectangle(cornerRadius: 12).fill(fieldBg))
        }
    }

    private var examplesBlock: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Examples")
                .scaledFont(12.5, weight: .semibold).foregroundStyle(session.themeTextColor.opacity(0.7))
            ForEach(examples, id: \.self) { ex in
                Button { request = ex } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "text.bubble").scaledFont(12).foregroundStyle(Color.stockedAccentInk)
                        Text(ex).scaledFont(13).foregroundStyle(session.themeTextColor.opacity(0.7))
                        Spacer(minLength: 0)
                    }
                    .padding(.vertical, 9).padding(.horizontal, 12)
                    .background(RoundedRectangle(cornerRadius: 10).fill(fieldBg))
                }.buttonStyle(.plain)
            }
        }
    }

    private var askButton: some View {
        Button {
            Task { await ask() }
        } label: {
            HStack(spacing: 8) {
                if parser.isParsing {
                    ProgressView().tint(Color.stockedWhite)
                    Text("Reading…")
                } else {
                    Image(systemName: "sparkles")
                    Text("Review Changes")
                }
            }
            .scaledFont(16, weight: .semibold)
            .foregroundStyle(Color.stockedWhite)
            .frame(maxWidth: .infinity).padding(.vertical, 15)
            .background(Color.stockedGold.opacity(canAsk ? 1 : 0.4))
            .clipShape(RoundedRectangle(cornerRadius: 14))
        }
        .buttonStyle(.plain)
        .disabled(!canAsk || parser.isParsing)
        .padding(.top, 4)
    }

    private var canAsk: Bool {
        request.trimmingCharacters(in: .whitespacesAndNewlines).count >= 3
    }

    private func ask() async {
        noChanges = false
        focused = false
        let changes = await parser.parse(request, store: session.guestStore)
        guard let changes else { return }          // parser.lastError is shown
        if changes.isEmpty {
            noChanges = true
            return
        }
        reviewPayload = ReviewPayload(changes: changes)
    }
}
