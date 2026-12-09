// ReceiptScannerView.swift
// Camera-based receipt scanner using DataScannerViewController (iOS 16+).
import SwiftUI
import VisionKit
import Vision
import ImageIO
import PhotosUI
import Combine

// MARK: - Data model
nonisolated struct ReceiptLineItem: Identifiable, Sendable {
    let id       = UUID()
    var rawText:  String
    var resolved: String
    var isFood:   Bool
    var isChecked: Bool   = true
    var zone:     String  = "Pantry"
    var suggestedExpiry: Date? = nil
    var quantity: Int     = 1        // parsed from "2LB", "3CT", "4 PACK"
    var confidence: Int   = 100      // 0–100 based on ReceiptDatabase scanCount
    var brand:    String? = nil      // store brand kept separate from the food name
    var sizeAmount: Double? = nil
    var sizeUnit: String? = nil
    var unitPrice: Double? = nil     // #1 price per unit, from the receipt
    var totalPrice: Double? = nil    // #1 line total, from the receipt

    /// Provenance badge derived from the numeric confidence, via the shared mapping so the
    /// receipt review screen labels certainty the same way the rest of the app does.
    var badge: SourceBadge { SourceBadge.from(confidence: confidence) }

    /// Which grouped-review section this line belongs in. Non-food lines the parser kept for
    /// transparency are .ignored; everything else follows its badge (Confident / Needs review).
    var reviewGroup: ReviewGroup { isFood ? badge.reviewGroup : .ignored }
}

/// Receipt lines describe purchases, not just catalog names. Prefer keeping
/// uncertain or priced lines visible over silently combining them.
nonisolated enum ReceiptLineReviewPolicy {
    private struct UnpricedVariant: Hashable {
        let raw: String
        let name: String
        let brand: String
        let size: Double
        let unit: String

        init?(_ line: ReceiptLineItem) {
            let raw = line.rawText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let name = line.resolved.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let brand = line.brand?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            let unit = line.sizeUnit?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
            guard !raw.isEmpty, !name.isEmpty, !brand.isEmpty, !unit.isEmpty,
                  let size = line.sizeAmount, size.isFinite, size > 0,
                  line.unitPrice == nil, line.totalPrice == nil else { return nil }
            self.raw = raw
            self.name = name
            self.brand = brand
            self.size = size
            self.unit = unit
        }
    }

    static func consolidate(_ items: [ReceiptLineItem]) -> [ReceiptLineItem] {
        var positions: [UnpricedVariant: Int] = [:]
        var results: [ReceiptLineItem] = []
        for item in items {
            if let key = UnpricedVariant(item) {
                if let position = positions[key] {
                    let (quantity, overflow) = max(1, results[position].quantity)
                        .addingReportingOverflow(max(1, item.quantity))
                    results[position].quantity = overflow ? Int.max : quantity
                    continue
                }
                positions[key] = results.count
            }
            results.append(item)
        }
        return results
    }

    static func retryEvidence(_ line: ReceiptLineItem) -> String {
        let raw = FoodNameMatcher.normalized(line.rawText)
        return raw.isEmpty ? FoodNameMatcher.normalized(line.resolved) : raw
    }

    static func mergeRetry(reviewed: [ReceiptLineItem], recovered: [ReceiptLineItem],
                           excluding: Set<String>) -> [ReceiptLineItem] {
        let priorEvidence = Set(reviewed.map(retryEvidence)).union(excluding)
        return reviewed + recovered.filter {
            let key = retryEvidence($0)
            return !key.isEmpty && !priorEvidence.contains(key)
        }
    }

    static func appendPage(reviewed: [ReceiptLineItem], parsed: [ReceiptLineItem]) -> [ReceiptLineItem] {
        // A new page may show a separate purchase with exactly the same label.
        // Never assume an overlap based solely on OCR or enrichment fields.
        reviewed + parsed
    }
}

// MARK: - Receipt Archive Entry
nonisolated struct ReceiptArchiveEntry: Identifiable, Codable, Sendable {
    var id        = UUID()
    var date:     Date     = Date()
    var storeName: String  = ""
    var itemCount: Int     = 0
    var items:     [String] = []     // #14 — saved item names for re-import
    var totalSpend: Double  = 0       // #19 — receipt total for spend tracking
}

// MARK: - ReceiptScannerView
// #18: Replaces hasFiredCapture + isProcessing + guard logic with a single state machine
nonisolated enum ScanState: Equatable, Sendable {
    case idle
    case scanning
    case processing
    case done(items: [String])
    case failed(reason: String)
}

struct ReceiptScannerView: View {
    @Environment(AppSession.self) var session
    @Environment(\.dismiss) var dismiss
    @Environment(\.stockedMotion) private var motion
    // When presented via MainTabView's custom overlaySheet (not a real .sheet), the
    // SwiftUI @Environment(\.dismiss) is a no-op. overlaySheet injects \.stockedDismiss,
    // so prefer that and fall back to the system dismiss when shown as a real sheet
    // (e.g. from InventoryView). This is why the header X did nothing in the overlay.
    @Environment(\.stockedDismiss) var stockedDismiss
    private func closeScanner() {
        stopReceiptWork()
        if let stockedDismiss { stockedDismiss() } else { dismiss() }
    }

    @AppStorage(StockedAIPrivacy.receiptTextKey) private var receiptCloudAI = false
    @State private var receiptParseTask: Task<Void, Never>?
    @State private var receiptPhotoTask: Task<Void, Never>?
    @State private var receiptScanID = UUID()
    @State private var phase:        Phase  = .instructions
    @State private var capturedText  = ""
    @State private var lineItems:    [ReceiptLineItem] = []
    @State private var receiptRetryExclusions: Set<String> = []
    @State private var scanState:    ScanState = .idle   // #18: unified state
    @State private var isProcessing  = false             // kept for existing call-site compat
    @State private var errorMsg      = ""
    @State private var addedCount    = 0
    @State private var refreshedCount = 0
    @State private var receiptSuccessPulse = false
    @State private var detectedStore = ""

    // Multi-receipt session
    @State private var sessionTotal  = 0
    @State private var scanCount     = 0

    // Receipt archive
    @State private var archive: [ReceiptArchiveEntry] = []
    @State private var isAddingAnotherPage = false       // #4 multi-photo stitching
    @State private var detectedDate: Date? = nil          // #5 receipt date
    @State private var showArchive   = false

    // Bulk zone override
    @State private var showBulkZone  = false

    // Screenshot import
    @State private var showPhotoPicker = false
    @State private var photoPickerItems: [PhotosPickerItem] = []

    // RL-007 — duplicate-purchase protection. When the dedupe engine flags lines that
    // match a recent import (a re-scanned receipt, or a shopping trip already moved to
    // the pantry), the review sheet asks Merge / Keep Both / Skip before anything lands.
    @State private var dupReview: PurchaseDupReviewContext? = nil
    @State private var pendingTransactionKey = ""

    nonisolated enum Phase: Sendable { case instructions, scanning, review, done }

    var scannerAvailable: Bool {
        if #available(iOS 16.0, *) {
            return DataScannerViewController.isAvailable && DataScannerViewController.isSupported
        }
        return false
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if phase == .scanning {
                if scannerAvailable {
                    if #available(iOS 16.0, *) {
                        LiveTextScannerPanel(onCapture: { text in
                            guard phase == .scanning else { return }
                            if !isAddingAnotherPage { receiptRetryExclusions.removeAll() }
                            capturedText = text
                            detectedStore = detectStoreName(from: text)
                            parseReceiptWithAI(text)
                            phase = .review
                        }, onCaptureImage: { image in
                            guard phase == .scanning else { return }
                            parseReceipt(image: image)
                        })
                        .ignoresSafeArea()
                    }
                }
                VStack {
                    HStack {
                        Button { phase = .instructions } label: {
                            Image(systemName: "xmark")
                                .scaledFont(18, weight: .semibold)
                                .foregroundStyle(.white)
                                .frame(width: 36, height: 36)
                                .background(Color.black.opacity(0.4))
                                .clipShape(Circle())
                        }
                        .a11yButton("Cancel scan", hint: "Stops scanning and returns to instructions")
                        Spacer()
                        if scanCount > 0 {
                            Text("Receipt \(scanCount + 1) · \(sessionTotal) added so far")
                                .scaledFont(12, weight: .semibold).foregroundStyle(.white)
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .background(Color.black.opacity(0.5)).clipShape(Capsule())
                        } else {
                            Text("Scan Receipt")
                                .scaledFont(16, weight: .semibold, design: .serif).foregroundStyle(.white)
                        }
                        Spacer()
                        Color.clear.frame(width: 36)
                    }
                    .padding(.horizontal, 20).padding(.top, 56)
                    Spacer()
                    Text("Point at receipt · Tap anywhere to capture")
                        .scaledFont(13).foregroundStyle(.white.opacity(0.85))
                        .padding(.horizontal, 20).padding(.vertical, 8)
                        .background(Color.black.opacity(0.5)).clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusLg)).padding(.bottom, 24)
                    Button { NotificationCenter.default.post(name: .captureReceiptShutter, object: nil) } label: {
                        ZStack {
                            Circle().stroke(Color.white, lineWidth: 3).frame(width: 72, height: 72)
                            Circle().fill(Color.white).frame(width: 60, height: 60)
                        }
                    }
                    .buttonStyle(.plain).padding(.bottom, 48)
                    .a11yButton("Capture receipt", hint: "Takes a photo of the receipt")
                }
            } else {
                session.themeBgColor.ignoresSafeArea()
                VStack(spacing: 0) {
                    HStack {
                        Button { closeScanner() } label: {
                            Image(systemName: "xmark")
                                .scaledFont(18, weight: .semibold)
                                .foregroundStyle(session.themeTextColor)
                        }
                        .a11yButton("Close", hint: "Closes the receipt scanner")
                        Spacer()
                        VStack(spacing: 2) {
                            Text("Scan Receipt")
                                .scaledFont(22, weight: .bold, design: .serif)
                                .foregroundStyle(session.themeTextColor)
                            if !detectedStore.isEmpty {
                                Text(detectedStore)
                                    .scaledFont(11, weight: .semibold)
                                    .foregroundStyle(Color.stockedAccentInk)
                            }
                        }
                        Spacer()
                        Button { showArchive = true } label: {
                            Image(systemName: "clock.arrow.circlepath")
                                .scaledFont(18)
                                .foregroundStyle(archive.isEmpty
                                    ? session.themeTextColor.opacity(0.3) : session.themeTextColor)
                        }
                        .disabled(archive.isEmpty)
                        .a11yButton("Receipt history", hint: "View previously scanned receipts")
                    }
                    .padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 12)

                    switch phase {
                    case .instructions: instructionsView
                    case .scanning:     EmptyView()
                    case .review:       reviewView
                    case .done:         doneView
                    }
                }
            }
        }
        .stockedSheet(isPresented: $showArchive) {
            ReceiptArchiveSheet(entries: archive).environment(session)
        }
        // RL-007 — flagged-duplicate review before the import commits. item-driven so it
        // can't collide with the archive sheet (only one context exists at a time).
        .stockedSheet(item: $dupReview) { context in
            PurchaseDedupReviewView(context: context,
                                    onCommit: { resolutions in
                                        dupReview = nil
                                        commitItemsToPantry(resolutions: resolutions)
                                    },
                                    onCancel: { dupReview = nil })
                .environment(session)
        }
        .photosPicker(isPresented: $showPhotoPicker, selection: $photoPickerItems, maxSelectionCount: 1, matching: .images)
        .onChange(of: photoPickerItems) { _, items in
            guard let item = items.first else { return }
            // Reset selection so a user can retry the same image.
            photoPickerItems = []
            let scanID = beginReceiptImage()
            receiptPhotoTask = Task { @MainActor in
                let data = try? await item.loadTransferable(type: Data.self)
                guard !Task.isCancelled, receiptScanID == scanID else { return }
                guard let data, let image = UIImage(data: data) else {
                    isProcessing = false
                    errorMsg = "Couldn’t open this image. Try choosing it again."
                    return
                }
                runOCROnImage(image, scanID: scanID)
            }
        }
        .task { await loadArchive() }
        .onDisappear { stopReceiptWork() }
        .qaScreen("Receipt Scanner")
    }

    // MARK: - Instructions
    var instructionsView: some View {
        ScrollView {
        VStack(spacing: 16) {

            ZStack {
                RoundedRectangle(cornerRadius: StockedUI.cornerRadiusLg)
                    .fill(Color.stockedCharcoal)
                    .frame(height: 200)
                VStack(spacing: 16) {
                    Image(systemName: "doc.text.viewfinder")
                        .scaledFont(54)
                        .foregroundStyle(Color.stockedAccentInk)
                    Text("Point your camera at\na grocery receipt")
                        .scaledFont(16, design: .serif)
                        .foregroundStyle(Color.stockedWhite.opacity(0.85))
                        .multilineTextAlignment(.center)
                }
            }
            .padding(.horizontal, 20)

            VStack(alignment: .leading, spacing: 14) {
                tipRow(icon: "lightbulb.fill",        text: "Hold phone flat above the receipt")
                tipRow(icon: "sun.max.fill",           text: "Use good lighting — avoid shadows")
                tipRow(icon: "checkmark.circle.fill",  text: "Review food items before adding them")
                tipRow(icon: "photo.on.rectangle",     text: "Or import a screenshot of an e-receipt")
            }
            .padding(.horizontal, 20)


            VStack(alignment: .leading, spacing: 4) {
                Toggle("Cloud AI for receipt text", isOn: $receiptCloudAI)
                    .tint(session.accentColor)
                Text("Optional fallback if on-device reading can't help. Stocked sends only selected item text, never the photo.")
                    .scaledFont(12).foregroundStyle(session.themeSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 20)

            VStack(spacing: 12) {
                if scannerAvailable {
                    Button { phase = .scanning } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "camera.fill")
                            Text("Scan Receipt")
                                .scaledFont(17, weight: .semibold, design: .serif)
                        }
                        .foregroundStyle(Color.stockedWhite)
                        .frame(maxWidth: .infinity).padding(.vertical, 17)
                        .background(Color.stockedCharcoal).clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusXL))
                    }
                    .padding(.horizontal, 20)
                } else {
                    Button { loadDemoReceipt() } label: {
                        HStack(spacing: 10) {
                            Image(systemName: "doc.text.fill")
                            Text("Load Demo Receipt (Simulator)")
                                .scaledFont(17, weight: .semibold, design: .serif)
                        }
                        .foregroundStyle(Color.stockedWhite)
                        .frame(maxWidth: .infinity).padding(.vertical, 17)
                        .background(Color.stockedCharcoal).clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusXL))
                    }
                    .padding(.horizontal, 20)
                    Text("Camera scanning requires a physical iPhone with iOS 16+")
                        .scaledFont(12).foregroundStyle(session.themeTextColor.opacity(0.7))
                        .multilineTextAlignment(.center).padding(.horizontal, 20)
                }

                // Screenshot / e-receipt import
                Button { showPhotoPicker = true } label: {
                    HStack(spacing: 10) {
                        Image(systemName: "photo.on.rectangle")
                        Text("Import Screenshot")
                            .scaledFont(15, weight: .semibold, design: .serif)
                    }
                    .foregroundStyle(session.themeTextColor.opacity(0.7))
                    .frame(maxWidth: .infinity).padding(.vertical, 14)
                    .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.35))
                    .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusXL))
                }
                .padding(.horizontal, 20)
            }
        }
        .padding(.top, 8).padding(.bottom, 20)
        }
    }

    // MARK: - Review
    var reviewView: some View {
        VStack(spacing: 0) {
            if isProcessing {
                VStack(spacing: 20) {
                    Spacer()
                    ProgressView().tint(Color.stockedCharcoal).scaleEffect(1.5)
                    Text("Identifying food items…")
                        .scaledFont(16, design: .serif)
                        .foregroundStyle(session.themeTextColor)
                    Text("Preparing items for your review")
                        .scaledFont(13)
                        .foregroundStyle(session.themeTextColor.opacity(0.7))
                    Spacer()
                }
            } else if lineItems.isEmpty {
                VStack(spacing: 16) {
                    Spacer()
                    Image(systemName: "doc.text.magnifyingglass")
                        .scaledFont(48)
                        .foregroundStyle(session.themeTextColor.opacity(0.7))
                    Text("No food items found")
                        .scaledFont(18, design: .serif)
                        .foregroundStyle(session.themeTextColor)
                    Text(errorMsg.isEmpty ? "Try scanning again with better lighting" : errorMsg)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 24)
                        .scaledFont(13)
                        .foregroundStyle(session.themeTextColor.opacity(0.7))
                    Button { phase = .instructions } label: {
                        Text("Try Again")
                            .scaledFont(15, weight: .semibold)
                            .foregroundStyle(Color.stockedWhite)
                            .padding(.horizontal, 32).padding(.vertical, 14)
                            .background(Color.stockedCharcoal).clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusXL))
                    }.buttonStyle(.plain)
                    Spacer()
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    // Distinct, retryable failure banner (#12) — shown when the AI parse failed
                    // and we fell back to a basic local scan. Non-blocking; results still show.
                    if !errorMsg.isEmpty {
                        HStack(spacing: 10) {
                            Image(systemName: "wifi.exclamationmark")
                                .scaledFont(14, weight: .semibold)
                                .foregroundStyle(Color.stockedAccentInk)
                            Text(errorMsg)
                                .scaledFont(12)
                                .foregroundStyle(session.themeTextColor)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 8)
                            Button {
                                errorMsg = ""
                                if capturedText.isEmpty {
                                    phase = .instructions
                                } else {
                                    parseReceiptWithAI(capturedText, preservingReviewedRows: true)
                                }
                            } label: {
                                Text("Retry")
                                    .scaledFont(12, weight: .bold)
                                    .foregroundStyle(Color.stockedWhite)
                                    .padding(.horizontal, 12).padding(.vertical, 7)
                                    .background(Color.stockedCharcoal).clipShape(Capsule())
                            }
                            .buttonStyle(.plain)
                            .a11yButton("Retry smart reading")
                        }
                        .padding(12)
                        .background(Color.stockedGold.opacity(0.12))
                        .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
                        .padding(.horizontal, 24).padding(.top, 12)
                    }
                    // Header row
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(lineItems.filter { $0.isChecked }.count) items ready to add")
                                .scaledFont(16, weight: .bold, design: .serif)
                                .foregroundStyle(session.themeTextColor)
                            if !detectedStore.isEmpty {
                                Text(detectedStore)
                                    .scaledFont(11, weight: .semibold)
                                    .foregroundStyle(Color.stockedAccentInk)
                            }
                        }
                        Spacer()
                        // Bulk zone override button
                        Menu {
                            ForEach(["Fridge","Freezer","Pantry","Staples"], id: \.self) { z in
                                Button("Move all checked to \(z)") {
                                    for i in lineItems.indices where lineItems[i].isChecked {
                                        lineItems[i].zone = z
                                    }
                                    HapticManager.success()
                                }
                            }
                            Divider()
                            // #17 — fast multi-item review corrections.
                            Button("Check all") {
                                for i in lineItems.indices { lineItems[i].isChecked = true }
                                HapticManager.select()
                            }
                            Button("Uncheck all") {
                                for i in lineItems.indices { lineItems[i].isChecked = false }
                                HapticManager.select()
                            }
                            Button(role: .destructive) {
                                receiptRetryExclusions.formUnion(lineItems.filter { !$0.isChecked }.map(ReceiptLineReviewPolicy.retryEvidence))
                                withAnimation { lineItems.removeAll { !$0.isChecked } }
                                HapticManager.warning()
                            } label: { Text("Remove unchecked items") }
                        } label: {
                            Label("Bulk Edit", systemImage: "arrow.up.arrow.down.circle")
                                .scaledFont(12, weight: .semibold)
                                .foregroundStyle(session.themeTextColor.opacity(0.7))
                        }
                        Button { phase = .instructions } label: {
                            Text("Scan Again")
                                .scaledFont(13)
                                .foregroundStyle(session.themeTextColor.opacity(0.7))
                        }
                        .padding(.leading, 8)
                    }
                    .padding(.horizontal, 24).padding(.bottom, 12)

                    // #7 — Review summary: counts per zone + total spend.
                    reviewSummaryBar
                        .padding(.horizontal, 24).padding(.bottom, 10)

                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 14) {
                            // Grouped review: Confident / Needs review / Ignored, so the user's
                            // eye goes to what actually needs checking. Groups line items
                            // by their ReviewGroup (shared vocabulary used across every AI-review
                            // screen), then renders each section.
                            ForEach(reviewSections, id: \.group) { section in
                                VStack(alignment: .leading, spacing: 8) {
                                    reviewSectionHeader(section.group, count: section.items.count)
                                    ForEach(section.items) { item in
                                        reviewRow(item: item)
                                    }
                                }
                            }
                        }
                        .padding(.horizontal, 20)
                        .padding(.bottom, 16)
                    }
                    .frame(maxHeight: .infinity)   // fill the sheet instead of leaving a gap

                    // Add to pantry button — pinned directly below the (now full-height) list.
                    Button { addItemsToPantry() } label: {
                        Text("Add \(lineItems.filter { $0.isChecked }.count) Items to Pantry")
                            .scaledFont(17, weight: .semibold, design: .serif)
                            .foregroundStyle(Color.stockedWhite)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 17)
                            .background(Color.stockedCharcoal)
                            .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusXL))
                    }
                    .padding(.horizontal, 20).padding(.top, 8).padding(.bottom, 6)

                    // #4 — add another page of a long receipt; next scan appends to this list.
                    Button {
                        isAddingAnotherPage = true
                        phase = .instructions
                    } label: {
                        Label("Scan another page", systemImage: "plus.viewfinder")
                            .scaledFont(13, weight: .semibold)
                            .foregroundStyle(session.themeTextColor.opacity(0.7))
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 22)
                }
                .frame(maxHeight: .infinity)
            }
        }
        .frame(maxHeight: .infinity)
    }

    // #7 — summary bar: total items, per-zone counts, and total spend if prices exist.
    private var reviewSummaryBar: some View {
        let checked = lineItems.filter { $0.isChecked }
        let zones = Dictionary(grouping: checked, by: { $0.zone }).mapValues { $0.count }
        let total = checked.compactMap { $0.totalPrice ?? $0.unitPrice }.reduce(0, +)
        let zoneOrder = ["Fridge","Freezer","Pantry","Staples"]
        let zoneText = zoneOrder.compactMap { z -> String? in
            guard let count = zones[z], count > 0 else { return nil }
            return "\(count) \(z)"
        }.joined(separator: " · ")
        return HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(checked.count) item\(checked.count == 1 ? "" : "s")")
                    .scaledFont(13, weight: .bold)
                    .foregroundStyle(session.themeTextColor)
                if !zoneText.isEmpty {
                    Text(zoneText)
                        .scaledFont(11)
                        .foregroundStyle(session.themeSecondaryText)
                }
            }
            Spacer()
            if total > 0 {
                VStack(alignment: .trailing, spacing: 2) {
                    Text(String(format: "$%.2f", total))
                        .scaledFont(15, weight: .bold)
                        .foregroundStyle(Color.stockedAccentInk)
                    Text("est. total")
                        .scaledFont(9)
                        .foregroundStyle(session.themeSecondaryText)
                }
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.4))
        .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
    }

    /// Nonempty groups in review order; lowest-confidence items first.
    /// The rows retain item IDs instead of inheriting each other's local state on removal.
    private var reviewSections: [(group: ReviewGroup, items: [ReceiptLineItem])] {
        Dictionary(grouping: lineItems, by: \.reviewGroup)
            .sorted { $0.key < $1.key }
            .map { (group: $0.key,
                    items: $0.value.sorted { $0.confidence < $1.confidence }) }
    }

    /// Header for a grouped-review section (Confident / Needs review / Ignored).
    @ViewBuilder func reviewSectionHeader(_ group: ReviewGroup, count: Int) -> some View {
        HStack(spacing: 7) {
            Image(systemName: group.symbol)
                .scaledFont(12, weight: .bold)
                .foregroundStyle(group == .needsReview ? Color.stockedAccentInk
                                 : group == .confident ? Color.stockedSuccessInk
                                 : session.themeTextColor.opacity(0.4))
            VStack(alignment: .leading, spacing: 1) {
                Text("\(group.title) · \(count)")
                    .scaledFont(13, weight: .bold)
                    .foregroundStyle(session.themeTextColor)
                Text(group.subtitle)
                    .scaledFont(10)
                    .foregroundStyle(session.themeSecondaryText)
            }
            Spacer()
        }
        .padding(.top, 4)
    }

    func reviewRow(item: ReceiptLineItem) -> some View {
        ReviewRowView(
            item: item,
            onToggle: {
                guard let index = lineItems.firstIndex(where: { $0.id == item.id }) else { return }
                lineItems[index].isChecked.toggle()
            },
            onCorrect: { corrected in
                guard let index = lineItems.firstIndex(where: { $0.id == item.id }) else { return }
                ReceiptAbbreviationDatabase.shared.recordCorrection(raw: item.rawText, corrected: corrected)
                // #13 — the store is recorded alongside the correction so two chains that use the
                // same abbreviation for different products stop overwriting each other.
                session.guestStore.learnOCRCorrection(
                    raw: item.rawText, resolved: corrected,
                    store: detectedStore.isEmpty ? session.preferredStore : detectedStore)
                AICorrectionStore.shared.record(kind: .itemName, original: item.rawText,
                                                predicted: item.resolved, final: corrected,
                                                outcome: corrected == item.resolved ? .accepted : .edited)
                lineItems[index].resolved = corrected
            },
            onZoneChange: { newZone in
                guard let index = lineItems.firstIndex(where: { $0.id == item.id }) else { return }
                AICorrectionStore.shared.record(kind: .zone, original: item.rawText,
                                                predicted: item.zone, final: newZone,
                                                outcome: newZone == item.zone ? .accepted : .edited)
                lineItems[index].zone = newZone
            },
            onQuantityChange: { newQty in
                guard let index = lineItems.firstIndex(where: { $0.id == item.id }) else { return }
                AICorrectionStore.shared.record(kind: .quantity, original: item.rawText,
                                                predicted: String(item.quantity), final: String(max(1, newQty)),
                                                outcome: newQty == item.quantity ? .accepted : .edited)
                lineItems[index].quantity = max(1, newQty)
            }
        )
    }
}

// MARK: - Inline review row with correction support
private struct ReviewRowView: View {
    @Environment(AppSession.self) var session
    let item: ReceiptLineItem
    var onToggle: () -> Void
    var onCorrect: (String) -> Void
    var onZoneChange: (String) -> Void
    var onQuantityChange: (Int) -> Void = { _ in }

    @State private var editing       = false
    @State private var editText      = ""
    @State private var showSaveAbbrev = false  // auto-learn prompt
    @State private var lastCorrected = ""      // the corrected name to save

    // Unknown token = raw text wasn't already in the abbreviation DB
    private var wasUnknown: Bool {
        ReceiptAbbreviationDatabase.shared.lookup(item.rawText) == nil &&
        item.rawText.uppercased() != item.resolved.uppercased()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top, spacing: 8) {
                    Button(action: onToggle) {
                        Image(systemName: item.isChecked ? "checkmark.circle.fill" : "circle")
                            .scaledFont(22)
                            .foregroundStyle(item.isChecked ? Color.stockedSuccessInk : session.themeSecondaryText)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Include \(item.resolved)")
                    .accessibilityValue(item.isChecked ? "Included" : "Not included")

                    VStack(alignment: .leading, spacing: 4) {
                        if editing {
                            TextField("Correct name…", text: $editText)
                                .scaledFont(15, weight: .semibold)
                                .foregroundStyle(session.themeTextColor)
                                .textFieldStyle(.plain)
                                .frame(minHeight: 44)
                                .onSubmit(saveCorrection)
                        } else {
                            Text(item.resolved)
                                .scaledFont(15, weight: .semibold)
                                .foregroundStyle(session.themeTextColor)
                                .strikethrough(!item.isChecked)
                                .fixedSize(horizontal: false, vertical: true)
                            SourceBadgeView(badge: item.badge)
                            if item.rawText.uppercased() != item.resolved.uppercased() {
                                Text("Was: \(item.rawText)")
                                    .scaledFont(10)
                                    .foregroundStyle(session.themeSecondaryText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)

                    if !editing {
                        Button {
                            editText = item.resolved
                            editing = true
                        } label: {
                            Image(systemName: "pencil.circle")
                                .scaledFont(18)
                                .foregroundStyle(session.themeSecondaryText)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Correct name for \(item.resolved)")
                    }
                }

                if editing {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 12) { correctionActions }
                        VStack(alignment: .leading, spacing: 8) { correctionActions }
                    }
                }
                if let brand = item.brand, !brand.isEmpty {
                    Text(brand)
                        .scaledFont(11)
                        .foregroundStyle(session.themeSecondaryText)
                }
                if let size = item.sizeAmount, let unit = item.sizeUnit {
                    Text("\(size.formatted()) \(unit)")
                        .scaledFont(11)
                        .foregroundStyle(session.themeSecondaryText)
                }
                if let price = item.totalPrice ?? item.unitPrice {
                    Text(price, format: .currency(code: "USD"))
                        .scaledFont(11, weight: .semibold)
                        .foregroundStyle(session.themeSecondaryText)
                }
                if item.confidence < 60 {
                    Text("Uncertain — review the item name")
                        .scaledFont(11, weight: .semibold)
                        .foregroundStyle(Color.stockedWarningInk)
                }

                // Allow fixed-size targets to wrap into their own rows rather than squeezing
                // the item name and its controls on narrow devices or at large text sizes.
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 12) {
                        quantityControls
                        zonePicker.fixedSize(horizontal: true, vertical: false)
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        quantityControls
                        zonePicker
                    }
                }
            }
            .padding(14)
            .background(item.isChecked
                        ? Color.stockedWhite.opacity(0.35)
                        : session.themeTextColor.opacity(0.04))
            .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
            .stockedAnimation(.selection, intent: .spatial, value: item.isChecked)

            // ── Auto-learn abbreviation prompt ──────────────────────
            if showSaveAbbrev {
                HStack(spacing: 10) {
                    Image(systemName: "sparkles")
                        .scaledFont(12).foregroundStyle(Color.stockedAccentInk)
                    Text("Save \"\(item.rawText)\" → \"\(lastCorrected)\" as abbreviation?")
                        .scaledFont(12).foregroundStyle(session.themeSecondaryText)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Save") {
                        ReceiptAbbreviationDatabase.shared.add(
                            item.rawText.uppercased(),
                            resolved: lastCorrected,
                            source: .userAdded
                        )
                        withAnimation { showSaveAbbrev = false }
                    }
                    .scaledFont(12, weight: .bold).foregroundStyle(Color.stockedAccentInk)
                    .buttonStyle(.plain)
                    Button("Skip") { withAnimation { showSaveAbbrev = false } }
                        .scaledFont(12).foregroundStyle(session.themeTextColor.opacity(0.7))
                        .buttonStyle(.plain)
                }
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Color.stockedGold.opacity(0.08))
                .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
                .transition(.opacity.combined(with: .stockedMove(edge: .top)))
            }
        }
    }

    @ViewBuilder
    private var correctionActions: some View {
        Button(action: saveCorrection) {
            Text("Save")
                .scaledFont(13, weight: .bold)
                .foregroundStyle(Color.stockedAccentInk)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(editText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        Button {
            editing = false
        } label: {
            Text("Cancel")
                .scaledFont(12)
                .foregroundStyle(session.themeSecondaryText)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func saveCorrection() {
        let trimmed = editText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onCorrect(trimmed)
        if wasUnknown {
            lastCorrected = trimmed
            withAnimation { showSaveAbbrev = true }
        }
        editing = false
    }

    private var quantityControls: some View {
        HStack(spacing: 0) {
            quantityButton(symbol: "minus", label: "Decrease quantity") {
                onQuantityChange(max(1, item.quantity - 1))
            }
            .disabled(item.quantity <= 1)

            Text("×\(item.quantity)")
                .scaledFont(11, weight: .bold)
                .foregroundStyle(session.themeSecondaryText)
                .frame(minWidth: 22)
                .accessibilityLabel("Quantity \(item.quantity)")

            quantityButton(symbol: "plus", label: "Increase quantity") {
                guard item.quantity < Int.max else { return }
                onQuantityChange(item.quantity + 1)
            }
            .disabled(item.quantity == Int.max)
        }
        .background(session.themeTextColor.opacity(0.06), in: Capsule())
    }

    private func quantityButton(symbol: String, label: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button {
            action()
            HapticManager.select()
        } label: {
            Image(systemName: symbol)
                .scaledFont(13, weight: .bold)
                .foregroundStyle(session.themeTextColor)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private var zonePicker: some View {
        Menu {
            ForEach(["Fridge", "Freezer", "Pantry", "Staples"], id: \.self) { zone in
                Button(zone) { onZoneChange(zone) }
            }
        } label: {
            Text(item.zone)
                .scaledFont(12, weight: .semibold)
                .foregroundStyle(Color.stockedAccentInk)
                .padding(.horizontal, 10)
                .frame(minWidth: 44, minHeight: 44)
                .background(session.themeTextColor.opacity(0.06),
                            in: RoundedRectangle(cornerRadius: StockedUI.cornerRadiusSm))
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Storage location")
        .accessibilityValue(item.zone)
    }

}

// MARK: - ReceiptScannerView extension continued
extension ReceiptScannerView {
    // MARK: - Done
    var doneView: some View {
        VStack(spacing: 20) {
            Spacer()
            let committed = addedCount > 0 || refreshedCount > 0
            Image(systemName: committed ? "checkmark.circle.fill" : "doc.text")
                .scaledFont(60).foregroundStyle(committed ? Color.stockedSuccessInk : session.themeSecondaryText)
                .scaleEffect(receiptSuccessPulse ? 1.12 : 1)
                .accessibilityHidden(true)
                .task {
                    guard committed, motion.permitsSpatialMotion else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    motion.animate(.press, intent: .decorative) { receiptSuccessPulse = true }
                    try? await Task.sleep(for: .milliseconds(180))
                    guard !Task.isCancelled else { return }
                    motion.animate(.selection, intent: .decorative) { receiptSuccessPulse = false }
                }
            Text(addedCount == 1 ? "Added 1 item" : addedCount > 0 ? "Added \(addedCount) items"
                 : refreshedCount > 0 ? "Receipt details updated" : "No items added")
                .scaledFont(24, weight: .bold, design: .serif)
                .foregroundStyle(session.themeTextColor)
                .accessibilityAddTraits(.isHeader)
            if sessionTotal > addedCount {
                Text("\(sessionTotal) total across \(scanCount) receipts this session")
                    .scaledFont(13).foregroundStyle(session.themeSecondaryText)
            } else {
                Text(committed ? "See the updates in Inventory." : "Your inventory hasn’t changed.")
                    .scaledFont(15).foregroundStyle(session.themeSecondaryText)
            }

            // Scan another receipt in same session
            Button {
                lineItems = []
                capturedText = ""
                detectedStore = ""
                isAddingAnotherPage = false
                receiptSuccessPulse = false
                phase = .scanning
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "doc.text.viewfinder")
                    Text("Scan Another Receipt")
                        .scaledFont(15, weight: .semibold, design: .serif)
                }
                .foregroundStyle(session.themeTextColor)
                .frame(maxWidth: .infinity).padding(.vertical, 14)
                .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.35))
                .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusXL))
            }
            .buttonStyle(.plain).padding(.horizontal, 28)

            Button { closeScanner() } label: {
                Text("Done")
                    .scaledFont(17, weight: .semibold, design: .serif)
                    .foregroundStyle(Color.stockedWhite)
                    .frame(maxWidth: .infinity).padding(.vertical, 17)
                    .background(Color.stockedCharcoal).clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusXL))
            }
            .padding(.horizontal, 28)
            Spacer()
        }
    }

    // MARK: - Helpers
    private func tipRow(icon: String, text: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon).scaledFont(16).foregroundStyle(Color.stockedAccentInk).frame(width: 24)
            Text(text).scaledFont(14).foregroundStyle(session.themeSecondaryText)
        }
    }

    private func addItemsToPantry() {
        // RL-007 — before anything lands, ask the dedupe engine whether these lines match
        // a recent import (this exact receipt re-scanned, or the same trip already moved
        // to the pantry from the grocery list). Flagged lines go through the review sheet;
        // a clean bill commits straight away, same as before.
        let toAdd = lineItems.filter { $0.isChecked }
        let storeForImport = detectedStore.isEmpty ? session.preferredStore : detectedStore
        pendingTransactionKey = PurchaseDedupEngine.transactionKey(
            store: storeForImport,
            date: detectedDate ?? Date(),
            itemNames: toAdd.map { $0.resolved })
        let candidates = toAdd.map { item in
            PurchaseImportCandidate(id: item.id, name: item.resolved,
                                    quantity: max(1, item.quantity),
                                    sizeAmount: item.sizeAmount, sizeUnit: item.sizeUnit,
                                    store: storeForImport, source: .receipt)
        }
        let flags = PurchaseDedupEngine.evaluate(candidates: candidates,
                                                 history: PurchaseImportLog.shared.records,
                                                 transactionKey: pendingTransactionKey)
        if flags.isEmpty {
            commitItemsToPantry(resolutions: [:])
        } else {
            dupReview = PurchaseDupReviewContext(title: "Receipt Import",
                                                 candidates: candidates, flags: flags)
        }
    }

    /// The actual import, after RL-007 review (or directly when nothing was flagged).
    /// `resolutions` carries the user's per-line choices; lines without an entry import
    /// normally. Skipped lines never enter inventory; merged lines refresh the existing
    /// row's details without double-counting quantity.
    private func commitItemsToPantry(resolutions: [UUID: PurchaseDupResolution]) {
        let toAdd = lineItems.filter { $0.isChecked && resolutions[$0.id] != .skip }
        let rdb   = ReceiptDatabase.shared
        var added = 0
        var additionsConfirmed = 0
        var refreshed = 0
        let store = session.guestStore
        // #20 — attribute who added (household member name, falling back to device).
        let who = session.householdMemberName
        let storeForImport = detectedStore.isEmpty ? session.preferredStore : detectedStore
        var importRecords: [PurchaseImportRecord] = []

        for item in toAdd where resolutions[item.id] == .merge {
            // Same physical purchase seen twice — refresh details on the existing row.
            if PurchaseImportMerge.refreshExisting(
                in: store, name: item.resolved,
                price: item.totalPrice ?? item.unitPrice,
                storeName: detectedStore.isEmpty ? nil : detectedStore,
                brand: item.brand, expiry: item.suggestedExpiry,
                origin: .receipt) {
                refreshed += 1
            }
        }

        for item in toAdd where resolutions[item.id] != .merge {
            // Confirmation itself is a useful calibration signal, even when the user made no edit.
            AICorrectionStore.shared.record(kind: .itemName, original: item.rawText,
                                            predicted: item.resolved, final: item.resolved, outcome: .accepted)
            AICorrectionStore.shared.record(kind: .zone, original: item.rawText,
                                            predicted: item.zone, final: item.zone, outcome: .accepted)
            // No duplicate-skip here: addInventoryItem() now MERGES equivalent items
            // (bumps quantity) instead of creating duplicates (#2/#18).
            var inv = LocalInventoryItem(
                name: item.resolved, level: 1.0, zone: item.zone,
                quantity: max(1, item.quantity)
            )
            inv.expirationDate   = item.suggestedExpiry
            inv.brand            = item.brand                       // brand
            inv.sizeAmount       = item.sizeAmount
            inv.sizeUnit         = item.sizeUnit
            inv.price            = item.totalPrice ?? item.unitPrice // #1 price
            inv.purchaseDate     = detectedDate ?? Date()           // #5 date
            inv.storePurchasedAt = detectedStore.isEmpty ? nil : detectedStore // #5 store
            inv.addedBy          = who                              // #20
            inv.sourceBadge      = item.badge                       // provenance from OCR confidence

            // Adopt the shared receipt identity/provenance contract at the real commit boundary.
            // The reviewed name, quantity, and zone above remain authoritative; catalog metadata
            // only fills fields the review row does not carry.
            let normalized = ReceiptProcessingService.normalize(
                raw: item.rawText,
                aiResolved: item.resolved,
                storeName: storeForImport,
                // `item.resolved` is the value the user just reviewed. Older learned/OCR
                // translations were useful while building the review row, but must not replace
                // that final value when identity and provenance are committed.
                learnedTranslation: nil,
                abbreviationTranslation: nil
            )
            let proposal = normalized?.proposedChange()
            inv.brand = item.brand ?? proposal?.product?.brand
            inv.barcode = proposal?.product?.barcode
            if StorageCategory(rawValue: item.zone) == nil,
               let fallbackStorage = proposal?.product?.storageCategory {
                inv.storageCategory = fallbackStorage
            }
            var provenance = proposal.map {
                Dictionary(uniqueKeysWithValues: $0.fieldProvenance.map {
                    ($0.key.rawValue, $0.value)
                })
            } ?? [:]
            let reviewed = FieldProvenance(sourceID: "receipt-review",
                                           sourceName: "Receipt review",
                                           badge: item.badge)
            provenance[InventoryProposalField.name.rawValue] = reviewed
            provenance[InventoryProposalField.quantity.rawValue] = reviewed
            provenance[InventoryProposalField.storageCategory.rawValue] = reviewed
            if item.brand != nil { provenance[InventoryProposalField.brand.rawValue] = reviewed }
            inv.fieldProvenance = provenance
            let existing = store.inventoryItems.first { GuestDataStore.isSameItem($0, inv) }
            store.addInventoryItem(inv)
            added += 1
            // Keep the existing import and bookkeeping path intact. Only the
            // confirmation UI uses this independent readback of the saved row.
            if let index = store.inventoryIndex(of: existing?.id ?? inv.id),
               store.inventoryItems[index].quantity != (existing?.quantity ?? 0)
                   || existing?.level != store.inventoryItems[index].level {
                additionsConfirmed += 1
            }

            // RL-007 — remember this line so a later import of the same trip (grocery
            // check-off, re-scan) is recognized. The transaction key ties every line of
            // this receipt to one shopping trip.
            importRecords.append(PurchaseImportRecord(
                normalizedName: PurchaseDedupEngine.normalizedName(item.resolved),
                displayName: item.resolved, quantity: max(1, item.quantity),
                sizeAmount: item.sizeAmount, sizeUnit: item.sizeUnit,
                store: storeForImport, source: .receipt,
                transactionKey: pendingTransactionKey, importedAt: Date()))
            // RL-010 — teach the learned store map: this product comes from this store.
            if !detectedStore.isEmpty {
                session.guestStore.itemStoreHistory[PurchaseDedupEngine.normalizedName(item.resolved)] = detectedStore
            }
        }
        PurchaseImportLog.shared.record(importRecords)

        // #5 Receipt → auto-restock: check off any grocery-list items that match what was just
        // purchased, so the list reflects the shopping trip without manual ticking.
        let purchasedCanon = Set(toAdd.map { IngredientMatcher.canonical($0.resolved) })
        if !purchasedCanon.isEmpty {
            var list = session.guestStore.groceryItems
            var changed = false
            for i in list.indices where !list[i].isChecked {
                if purchasedCanon.contains(IngredientMatcher.canonical(list[i].name)) {
                    list[i].isChecked = true; changed = true
                }
            }
            if changed { session.guestStore.groceryItems = list }
        }

        // Teach ReceiptDatabase
        let learned = toAdd.map {
            LearnedReceiptItem(rawName: $0.rawText, resolvedName: $0.resolved,
                               zone: $0.zone, scanCount: 1, userConfirmed: true)
        }
        rdb.learn(rawText: capturedText, items: learned)

        // Update session counters
        addedCount = additionsConfirmed
        refreshedCount = refreshed
        sessionTotal += additionsConfirmed
        scanCount += 1

        // #14/#19 — save items + total spend to the archive, and log prices to history.
        let savedNames = toAdd.map { $0.resolved }
        let spend = toAdd.compactMap { $0.totalPrice ?? $0.unitPrice }.reduce(0, +)
        for it in toAdd {
            if let p = it.totalPrice ?? it.unitPrice {
                session.guestStore.priceHistory.append(
                    PriceRecord(itemName: it.resolved, price: p,
                                store: detectedStore.isEmpty ? session.preferredStore : detectedStore))
            }
        }
        if session.guestStore.priceHistory.count > 2000 {
            session.guestStore.priceHistory = Array(session.guestStore.priceHistory.suffix(2000))
        }

        // Save to archive
        saveToArchive(itemCount: added, items: savedNames, spend: spend)
        if additionsConfirmed > 0 || refreshed > 0 { HapticManager.success() }
        phase = .done
    }

    // MARK: - Store name detection
    private func detectStoreName(from text: String) -> String {
        let firstLines = text.components(separatedBy: "\n").prefix(6).joined(separator: " ").lowercased()
        // H-E-B first, with its many on-receipt forms (HEB receipts often print
        // "HEB", "H-E-B", "heb.com", "Here Everything's Better", or an HEB banner
        // like "Central Market" / "Mi Tienda" / "Joe V's").
        let hebMarkers = ["h-e-b", "heb ", " heb", "heb.com", "here everything",
                          "central market", "mi tienda", "joe v's"]
        if hebMarkers.contains(where: { firstLines.contains($0) }) { return "H-E-B" }

        let known = ["Walmart","Target","Kroger","Whole Foods","Aldi","Publix",
                     "Safeway","Costco","Trader Joe","Sprouts","Meijer","Wegmans","Food Lion",
                     "Amazon Fresh","Sam's Club","Instacart","FreshDirect","Market Basket"]
        for store in known {
            if firstLines.contains(store.lowercased()) { return store }
        }
        return ""
    }

    // MARK: - Quantity parsing helper (used by AI parse + fallback)
    private func parseQuantity(from raw: String) -> Int {
        // Pre-compiled regex patterns — try? avoids crash on bad pattern strings
        let patterns: [(NSRegularExpression?, Int)] = [
            (try? NSRegularExpression(pattern: #"(\d+)\s*(?:ct|pack|pk|ea|x)\b"#, options: .caseInsensitive), 1),
            (try? NSRegularExpression(pattern: #"qty\s*(\d+)"#,                    options: .caseInsensitive), 1),
            (try? NSRegularExpression(pattern: #"^(\d+)\s+\w"#),                  1),
        ]
        let range = NSRange(raw.startIndex..., in: raw)
        for (regex, group) in patterns {
            guard let regex else { continue }
            if let match = regex.firstMatch(in: raw, range: range),
               let r = Range(match.range(at: group), in: raw),
               let n = Int(raw[r]), n > 1, n < 50 {
                return n
            }
        }
        return 1
    }

    // MARK: - OCR on photo (screenshot / e-receipt import)
    private func stopReceiptWork() {
        receiptScanID = UUID()
        receiptPhotoTask?.cancel()
        receiptParseTask?.cancel()
    }

    private func beginReceiptImage() -> UUID {
        stopReceiptWork()
        phase = .review
        if !isAddingAnotherPage {
            lineItems = []
            receiptRetryExclusions.removeAll()
        }
        capturedText = ""
        detectedStore = ""
        errorMsg = ""
        isProcessing = true
        return receiptScanID
    }

    private func runOCROnImage(_ image: UIImage, scanID: UUID) {
        guard receiptScanID == scanID else { return }
        guard let cgImage = image.cgImage else {
            isProcessing = false
            errorMsg = "Couldn’t open that receipt image."
            return
        }
        let orientation: CGImagePropertyOrientation
        switch image.imageOrientation {
        case .up: orientation = .up
        case .down: orientation = .down
        case .left: orientation = .left
        case .right: orientation = .right
        case .upMirrored: orientation = .upMirrored
        case .downMirrored: orientation = .downMirrored
        case .leftMirrored: orientation = .leftMirrored
        case .rightMirrored: orientation = .rightMirrored
        @unknown default: orientation = .up
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true
            do {
                try VNImageRequestHandler(cgImage: cgImage, orientation: orientation).perform([request])
                let combined = (request.results ?? [])
                    .compactMap { $0.topCandidates(1).first?.string }
                    .joined(separator: "\n")
                Task { @MainActor in
                    guard self.receiptScanID == scanID else { return }
                    self.capturedText = combined
                    self.detectedStore = self.detectStoreName(from: combined)
                    self.parseReceiptWithAI(combined)
                }
            } catch {
                Task { @MainActor in
                    guard self.receiptScanID == scanID else { return }
                    self.isProcessing = false
                    self.errorMsg = "Couldn’t read this photo. Try a clearer image."
                }
            }
        }
    }

    // MARK: - Archive persistence
    private func loadArchive() async {
        guard let data = UserDefaults.standard.data(forKey: "receiptArchive_v1") else { return }
        let decoded = await Task.detached(priority: .utility) {
            (try? JSONDecoder().decode([ReceiptArchiveEntry].self, from: data))?
                .sorted { $0.date > $1.date }
        }.value
        if let decoded { archive = decoded }
    }

    private func saveToArchive(itemCount: Int, items: [String] = [], spend: Double = 0) {
        let entry = ReceiptArchiveEntry(
            date: Date(), storeName: detectedStore, itemCount: itemCount,
            items: items, totalSpend: spend
        )
        archive.insert(entry, at: 0)
        // Keep last 30 scans
        if archive.count > 30 { archive = Array(archive.prefix(30)) }
        let snapshot = archive
        Task {
            let data = await Task.detached(priority: .utility) {
                try? JSONEncoder().encode(snapshot)
            }.value
            if let data { UserDefaults.standard.set(data, forKey: "receiptArchive_v1") }
        }
    }

    private func loadDemoReceipt() {
        let demo = """
        CHICKEN BREAST 2LB
        WHOLE MILK GAL
        LARGE EGGS 12CT
        CHEDDAR CHEESE 8OZ
        SPINACH BABY 5OZ
        OLIVE OIL 16OZ
        PASTA PENNE 1LB
        TOMATO SAUCE 24OZ
        GARLIC BULB
        RED ONION
        TAX 0.00
        TOTAL 47.82
        """
        if !isAddingAnotherPage { receiptRetryExclusions.removeAll() }
        capturedText = demo
        parseReceiptWithAI(demo, allowCloud: false)
        phase = .review
    }

    // MARK: - Receipt parsing

    func parseReceipt(image: UIImage) {
        // Photos always stay on-device, even when receipt text sharing is enabled.
        let scanID = beginReceiptImage()
        runOCROnImage(image, scanID: scanID)
    }

    private func parseReceiptWithAI(_ receiptText: String, allowCloud: Bool = true,
                                    preservingReviewedRows: Bool = false) {
        isProcessing = true; errorMsg = ""
        receiptPhotoTask?.cancel()
        receiptParseTask?.cancel()
        let scanID = UUID()
        receiptScanID = scanID
        let storeHint = detectedStore.isEmpty ? session.preferredStore : detectedStore
        receiptParseTask = Task { @MainActor in
            defer { if receiptScanID == scanID { isProcessing = false } }
            guard !receiptText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                errorMsg = "No receipt text found. Try a clearer image."
                return
            }
            if AppleOnDeviceReceipt.isAvailable,
               let local = try? await AppleOnDeviceReceipt.parse(text: receiptText, storeHint: storeHint),
               local.complete, !Task.isCancelled, receiptScanID == scanID {
                let sourceRows = Set(receiptText.split(whereSeparator: \.isNewline).map { FoodNameMatcher.normalized(String($0)) })
                let rows = local.lines.compactMap { line -> [String: Any]? in
                    let source = FoodNameMatcher.normalized(line.rawText)
                    guard !source.isEmpty, sourceRows.contains(source), line.confidence >= 0.55 else { return nil }
                    var row: [String: Any] = ["raw": line.rawText, "resolved": line.name,
                                              "quantity": min(999, line.quantity), "isFood": true]
                    row["unitPrice"] = line.unitPrice
                    row["totalPrice"] = line.totalPrice
                    return row
                }
                // A partial or ungrounded model result must not discard receipt rows.
                if rows.count == local.lines.count {
                    let items = normalizeReceiptRows(rows)
                    if !items.isEmpty {
                        setParsed(items, preservingReviewedRows: preservingReviewedRows)
                        return
                    }
                }
            }
            guard !Task.isCancelled, receiptScanID == scanID else { return }
            let filtered = StockedAIPrivacy.receiptTextForCloud(receiptText)
            let canSend = allowCloud && StockedAIPrivacy.allows(.receiptText)
                && StockedWorkerClient.isConfigured && ConnectivityMonitor.isOnlineFlag
                && !filtered.isEmpty
            if canSend {
                let result = try? await StockedWorkerClient.requestData(
                    route: .receiptText, payload: ["receipt": filtered], timeout: 25, cacheTTL: 0
                )
                guard !Task.isCancelled, receiptScanID == scanID else { return }
                if let result, let items = decodeItems(from: result, groundIn: filtered), !items.isEmpty {
                    setParsed(items, preservingReviewedRows: preservingReviewedRows)
                    return
                }
                errorMsg = "Cloud reading wasn't available. Showing a basic scan instead."
            }
            setParsed(fallbackParse(receiptText), preservingReviewedRows: preservingReviewedRows)
        }
    }

    /// Every parse path (photo, OCR text, offline fallback) lands here, so a second
    /// page of a long receipt is appended to the reviewed list instead of replacing it.
    private func setParsed(_ items: [ReceiptLineItem], preservingReviewedRows: Bool = false) {
        if preservingReviewedRows {
            lineItems = ReceiptLineReviewPolicy.mergeRetry(reviewed: lineItems, recovered: items,
                                                           excluding: receiptRetryExclusions)
            return
        }
        guard isAddingAnotherPage else { lineItems = items; return }
        lineItems = ReceiptLineReviewPolicy.appendPage(reviewed: lineItems, parsed: items)
        isAddingAnotherPage = false
    }

    /// Shared decoder: Anthropic response → [ReceiptLineItem] (brand/price/qty aware).
    private func decodeItems(from data: Data, groundIn filteredText: String) -> [ReceiptLineItem]? {
        guard let response = try? AIResponseDecoder.textResponse(from: data),
              let jsonData = try? AIResponseDecoder.jsonData(from: response.text, root: "["),
              let array = try? JSONSerialization.jsonObject(with: jsonData) as? [[String: Any]] else { return nil }
        guard let grounded = ReceiptOCRPolicy.groundCloudRows(array, in: filteredText) else { return nil }
        return normalizeReceiptRows(grounded)
    }

    private func normalizeReceiptRows(_ array: [[String: Any]]) -> [ReceiptLineItem] {
        let receiptDB = ReceiptDatabase.shared
        let abbreviationDB = ReceiptAbbreviationDatabase.shared
        let storeHint = detectedStore.isEmpty ? session.preferredStore : detectedStore

        let parsed: [ReceiptLineItem] = array.compactMap { object in
            let raw = (object["raw"] as? String) ?? (object["name"] as? String) ?? ""
            let aiResolved = object["resolved"] as? String ?? object["name"] as? String
            guard !raw.isEmpty else { return nil }
            let aiCategory = object["category"] as? String
            let aiIsFood = (object["isFood"] as? Bool) ?? (object["isFood"] as? NSNumber)?.boolValue
            guard FoodWhitelist.isAllowed(aiResolved ?? raw, aiSaysFood: aiIsFood, aiCategory: aiCategory) else { return nil }

            let learned = receiptDB.learnedItems[FoodNameMatcher.normalized(aiResolved ?? raw)]
            guard let normalized = ReceiptProcessingService.normalize(
                raw: raw,
                aiResolved: aiResolved,
                storeName: storeHint,
                // #13 — store-scoped and fuzzy, so a correction learned on a previous receipt from
                // this chain applies even when the line has a different weight or promo suffix.
                learnedTranslation: session.guestStore.translateOCR(raw, store: storeHint),
                abbreviationTranslation: abbreviationDB.lookup(raw)
            ) else { return nil }

            let aiZone = (object["zone"] as? String).flatMap(StorageCategory.init(rawValue:))
            let learnedZone = learned.flatMap { StorageCategory(rawValue: $0.zone) }
            let decision = ZoneDecisionEngine.decide(name: normalized.resolved,
                                                     learnedZone: learnedZone,
                                                     learnedCount: learned?.scanCount ?? 0,
                                                     aiZone: aiZone)
            let shelfDays = (object["shelfDays"] as? NSNumber)?.intValue
            let expiry = ShelfLifeEstimator.estimate(name: normalized.resolved,
                                                     zone: decision.zone,
                                                     aiDays: shelfDays).date
            let unitPrice = (object["unitPrice"] as? NSNumber)?.doubleValue
            let totalPrice = (object["totalPrice"] as? NSNumber)?.doubleValue
            let aiQuantity = (object["quantity"] as? NSNumber)?.intValue
            let quantity = max(normalized.quantity, aiQuantity ?? 1)
            let baseConfidence = learned == nil ? decision.confidence : min(0.99, decision.confidence + 0.1)
            let confidence = Int(AICorrectionStore.shared.adjustedConfidence(
                kind: .itemName, original: raw, predicted: normalized.resolved, base: baseConfidence
            ) * 100)
            let parsedBrand = (object["brand"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let brand = parsedBrand.flatMap { $0.isEmpty ? nil : $0 } ?? normalized.brand
            return ReceiptLineItem(rawText: raw, resolved: normalized.resolved, isFood: true,
                                   zone: decision.zone.rawValue, suggestedExpiry: expiry,
                                   quantity: max(1, quantity), confidence: confidence,
                                   brand: brand,
                                   sizeAmount: normalized.sizeAmount, sizeUnit: normalized.sizeUnit,
                                   unitPrice: unitPrice, totalPrice: totalPrice)
        }
        return ReceiptLineReviewPolicy.consolidate(parsed)
    }

    private func fallbackParse(_ text: String) -> [ReceiptLineItem] {
        let rdb       = ReceiptDatabase.shared
        let abbrevDB  = ReceiptAbbreviationDatabase.shared
        let skipWords = ["tax","total","subtotal","change","cash","card","receipt","store",
                         "thank","visit","save","club","loyalty","member","qty","price","ref"]
        return text.components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { line in
                guard !line.isEmpty, line.count > 2 else { return false }
                let lower = line.lowercased()
                if lower.contains("$") || lower.allSatisfy({ $0.isNumber || $0 == "." }) { return false }
                if skipWords.contains(where: { lower.contains($0) }) { return false }
                // Food-only whitelist (same as the AI path) so the offline fallback also
                // excludes non-food/consumable lines.
                return FoodWhitelist.isAllowed(line)
            }
            .prefix(25)
            .map { raw in
                let learned = session.guestStore.translateOCR(raw)
                let normalized = ReceiptProcessingService.normalize(raw: raw,
                    aiResolved: nil, storeName: detectedStore,
                    learnedTranslation: learned, abbreviationTranslation: abbrevDB.lookup(raw))
                let resolved = normalized?.resolved ?? rdb.normalize(raw)
                let zone = StorageCategory(rawValue: rdb.bestZone(for: resolved)) ?? ZoneClassifier.classify(resolved)
                let expiry = ShelfLifeEstimator.estimate(name: resolved, zone: zone).date
                return ReceiptLineItem(rawText: raw, resolved: resolved, isFood: true,
                                       zone: zone.rawValue, suggestedExpiry: expiry,
                                       quantity: normalized?.quantity ?? 1,
                                       brand: normalized?.brand,
                                       sizeAmount: normalized?.sizeAmount, sizeUnit: normalized?.sizeUnit)
            }
    }
}

// MARK: - Shutter notification
nonisolated extension Notification.Name {
    static let captureReceiptShutter = Notification.Name("captureReceiptShutter")
}

// MARK: - LiveTextScannerPanel
// IMPORTANT: Must fill entire screen — embed in ZStack with .ignoresSafeArea()
@available(iOS 16.0, *)
struct LiveTextScannerPanel: UIViewControllerRepresentable {
    var onCapture: (String) -> Void
    var onCaptureImage: ((UIImage) -> Void)? = nil

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let vc = DataScannerViewController(
            recognizedDataTypes: [.text()],
            qualityLevel: .accurate,
            recognizesMultipleItems: true,
            isGuidanceEnabled: false,       // we show our own guidance overlay
            isHighlightingEnabled: true
        )
        vc.delegate            = context.coordinator
        context.coordinator.vc = vc
        context.coordinator.onCapture = onCapture
        context.coordinator.onCaptureImage = onCaptureImage

        // Listen for manual shutter button taps
        context.coordinator.shutterObserver = NotificationCenter.default.addObserver(
            forName: .captureReceiptShutter,
            object: nil,
            queue: .main
        ) { [weak coordinator = context.coordinator] _ in
            guard let coordinator else { return }
            MainActor.assumeIsolated {
                coordinator.triggerCapture()
            }
        }

        // Start scanning — must be called after delegate is set
        Task {
            try? await Task.sleep(nanoseconds: 100000000)
            try? vc.startScanning()
        }
        return vc
    }

    func updateUIViewController(_ vc: DataScannerViewController, context: Context) {}

    func makeCoordinator() -> Coordinator { Coordinator() }

    class Coordinator: NSObject, DataScannerViewControllerDelegate {
        weak var vc: DataScannerViewController?
        var onCapture: ((String) -> Void)?
        var onCaptureImage: ((UIImage) -> Void)?
        // nonisolated(unsafe): only assigned on the main actor, and read once from the (always
        // nonisolated) deinit to unregister the observer — no concurrent access, so it's safe.
        nonisolated(unsafe) var shutterObserver: Any?

        deinit {
            if let obs = shutterObserver {
                NotificationCenter.default.removeObserver(obs)
            }
        }

        // Tapping recognized text also triggers capture
        func dataScanner(_ scanner: DataScannerViewController, didTapOn item: RecognizedItem) {
            captureAllText(from: scanner)
        }

        @MainActor
        func triggerCapture() {
            guard let vc else { return }
            captureAllText(from: vc)
        }

        @MainActor
        func captureAllText(from scanner: DataScannerViewController) {
            scanner.stopScanning()
            Task {
                do {
                    let image = try await scanner.capturePhoto()
                    if let onCaptureImage { onCaptureImage(image) }
                    else { self.runVisionOCR(on: image) }
                } catch {
                    self.readRecognizedItems(from: scanner)
                }
            }
        }

        // Stored recognized items — updated by delegate callbacks as scanner runs
        var storedTranscripts: [String] = []

        func dataScanner(_ scanner: DataScannerViewController,
                         didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            storedTranscripts = allItems.compactMap { item -> String? in
                guard case .text(let t) = item else { return nil }
                return t.transcript
            }
        }

        func dataScanner(_ scanner: DataScannerViewController,
                         didUpdate updatedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            storedTranscripts = allItems.compactMap { item -> String? in
                guard case .text(let t) = item else { return nil }
                return t.transcript
            }
        }

        // Fallback: use stored transcripts collected by delegate
        private func readRecognizedItems(from scanner: DataScannerViewController) {
            let combined = storedTranscripts.joined(separator: "\n")
            if combined.isEmpty { return }
            Task { @MainActor in self.onCapture?(combined) }
        }

        private func runVisionOCR(on image: UIImage) {
            guard let cgImage = image.cgImage else { return }
            DispatchQueue.global(qos: .userInitiated).async {
                let request = VNRecognizeTextRequest { req, _ in
                    let strings = (req.results as? [VNRecognizedTextObservation])?
                        .compactMap { $0.topCandidates(1).first?.string } ?? []
                    let combined = strings.joined(separator: "\n")
                    Task { @MainActor in self.onCapture?(combined) }
                }
                request.recognitionLevel = .accurate
                request.usesLanguageCorrection = true
                try? VNImageRequestHandler(cgImage: cgImage).perform([request])
            }
        }
    }
}

// MARK: - Receipt Archive Sheet
struct ReceiptArchiveSheet: View {
    @Environment(AppSession.self) var session
    @Environment(\.dismiss) var dismiss
    let entries: [ReceiptArchiveEntry]
    @State private var reimportMsg = ""

    private var totalSpend: Double { entries.reduce(0) { $0 + $1.totalSpend } }

    private let df: DateFormatter = {
        let f = DateFormatter(); f.dateStyle = .medium; f.timeStyle = .short; return f
    }()

    var body: some View {
        ZStack {
            session.themeBgColor.ignoresSafeArea()
            VStack(spacing: 0) {
                Capsule().fill(Color.stockedCharcoal.opacity(0.2))
                    .frame(width: 40, height: 4).padding(.top, 12).padding(.bottom, 16)
                HStack {
                    Text("Scan History")
                        .scaledFont(20, weight: .bold, design: .serif)
                        .foregroundStyle(session.themeTextColor)
                    Spacer()
                    Button("Done") { dismiss() }
                        .scaledFont(14, weight: .semibold).foregroundStyle(Color.stockedAccentInk)
                }
                .padding(.horizontal, 24).padding(.bottom, 16)

                if totalSpend > 0 {
                    HStack {
                        Text("Total tracked spend")
                            .scaledFont(12).foregroundStyle(session.themeSecondaryText)
                        Spacer()
                        Text(String(format: "$%.2f", totalSpend))
                            .scaledFont(15, weight: .bold).foregroundStyle(Color.stockedAccentInk)
                    }
                    .padding(.horizontal, 24).padding(.bottom, 8)
                }
                if !reimportMsg.isEmpty {
                    Text(reimportMsg)
                        .scaledFont(11).foregroundStyle(Color.stockedAccentInk)
                        .padding(.bottom, 8)
                }

                if entries.isEmpty {
                    VStack(spacing: 12) {
                        Spacer()
                        Image(systemName: "clock.arrow.circlepath")
                            .scaledFont(40).foregroundStyle(session.themeTextColor.opacity(0.2))
                        Text("No scans yet")
                            .scaledFont(15, design: .serif)
                            .foregroundStyle(session.themeSecondaryText)
                        Spacer()
                    }
                } else {
                    ScrollView(showsIndicators: false) {
                        LazyVStack(spacing: 10) {   // perf: long receipts can be 50+ rows
                            ForEach(entries) { entry in
                                HStack(spacing: 14) {
                                    ZStack {
                                        RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd)
                                            .fill(Color.stockedCharcoal.opacity(0.12))
                                            .frame(width: 44, height: 44)
                                        Image(systemName: "doc.text.fill")
                                            .scaledFont(18).foregroundStyle(Color.stockedAccentInk)
                                    }
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(entry.storeName.isEmpty ? "Receipt" : entry.storeName)
                                            .scaledFont(14, weight: .semibold, design: .serif)
                                            .foregroundStyle(session.themeTextColor)
                                        Text(df.string(from: entry.date))
                                            .scaledFont(11)
                                            .foregroundStyle(session.themeSecondaryText)
                                    }
                                    Spacer()
                                    VStack(alignment: .trailing, spacing: 4) {
                                        Text("\(entry.itemCount) items")
                                            .scaledFont(12, weight: .semibold)
                                            .foregroundStyle(Color.stockedAccentInk)
                                        if entry.totalSpend > 0 {
                                            Text(String(format: "$%.2f", entry.totalSpend))
                                                .scaledFont(11, weight: .bold)
                                                .foregroundStyle(session.themeSecondaryText)
                                        }
                                        // #14 — re-import this receipt's items to the pantry.
                                        if !entry.items.isEmpty {
                                            Button {
                                                var proposals: [ProposedChange] = []
                                                for name in entry.items {
                                                    var inv = LocalInventoryItem(name: name, level: 1.0, zone: "Pantry")
                                                    inv.purchaseDate = Date()
                                                    proposals.append(InventoryProposalBatch.reviewableAdd(
                                                        item: inv,
                                                        origin: .receipt,
                                                        sourceID: "receipt-history",
                                                        reason: "Re-imported from receipt history"
                                                    ))
                                                }
                                                let n = session.guestStore.applyProposalBatch(
                                                    InventoryProposalBatch(
                                                        origin: .receipt,
                                                        title: "Re-import receipt",
                                                        changes: proposals,
                                                        mergePolicy: .storeCompatible
                                                    ),
                                                    brandPreferences: session.guestStore.cookingProfile.brandPreferences,
                                                    retailerID: GroceryKnowledgeBase.retailer(matching: entry.storeName)?.id
                                                ).appliedCount
                                                reimportMsg = "Re-added \(n) items"
                                                HapticManager.success()
                                            } label: {
                                                Text("Re-import")
                                                    .scaledFont(10, weight: .bold)
                                                    .foregroundStyle(Color.stockedWhite)
                                                    .padding(.horizontal, 8).padding(.vertical, 3)
                                                    .background(session.themeButtonColor).clipShape(Capsule())
                                            }.buttonStyle(.plain)
                                        }
                                    }
                                }
                                .padding(14)
                                .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.35))
                                .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
                            }
                        }
                        .padding(.horizontal, 24).padding(.bottom, 40)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }
}

#Preview { ReceiptScannerView().environment(AppSession()) }
