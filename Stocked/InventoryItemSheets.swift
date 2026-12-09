// InventoryItemSheets.swift — extracted from InventoryView.swift (#8/#9 file split).
// Self-contained sheet/popup components: EditItemSheet, AddItemSheet, IngredientBrowserSheet,
// ExpiryDateRow, ItemDetailPopup, ItemPhotoPicker, IngredientPairingsSheet.
// These are independent SwiftUI View types (no reference to InventoryView privates), so they
// move out cleanly to shrink the 2,667-line InventoryView.swift.
import SwiftUI
import Combine
import PhotosUI
import os

@MainActor
func performInventoryConsumption(store: GuestDataStore, id: UUID, finishAll: Bool) {
    guard let undo = store.consumeInventory(id: id, finishAll: finishAll) else { return }
    let name = undo.before.name.displayNormalized
    ToastCenter.shared.undo(finishAll ? "Finished \(name)" : "Used one \(name)",
                            duration: StockedUI.pantryConsumptionUndoDuration) {
        if !store.undoInventoryConsumption(undo) {
            ToastCenter.shared.info("Item or shopping list changed. Your newer changes were kept.")
        }
    }
}

private struct InventoryEditorUndoSurface: ViewModifier {
    let isPresentedSheet: Bool
    func body(content: Content) -> some View {
        if isPresentedSheet { content.stockedToasts(bottomInset: 8) }
        else { content }
    }
}

private struct ManualInventoryBrandField: View {
    @Environment(AppSession.self) private var session
    @Binding var brand: String
    let identifier: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Brand (Optional)")
                .scaledFont(12, weight: .semibold)
                .foregroundStyle(session.themeSecondaryText)
            TextField("Brand name", text: $brand,
                      prompt: Text("Brand name").foregroundColor(session.themeSecondaryText))
                .scaledFont(15)
                .foregroundStyle(session.themeTextColor)
                .padding(.horizontal, 14).padding(.vertical, 11)
                .stockedPastelCard(radius: StockedUI.cornerRadiusMd)
                .accessibilityIdentifier(identifier)
        }
    }
}

struct EditItemSheet: View {
    @Environment(AppSession.self) var session
    @Environment(\.dismiss) var dismiss
    @Environment(\.stockedMotion) private var motion
    var item: LocalInventoryItem
    let onClose: (() -> Void)?
    @State private var originalItem: LocalInventoryItem
    @State private var level:       Double
    @State private var zone:        String
    @State private var hasExpiry:   Bool
    @State private var expiryDate:  Date
    @State private var qty:         Int
    @State private var unit:        String
    @State private var hasCount:    Bool
    @State private var countValue:  Int
    @State private var imageData:   Data?
    @State private var par:         Int
    @State private var category:    String
    @State private var subZone:     String
    @State private var showPhotoPicker = false
    @State private var editedName:    String
    @State private var editedBrand: String
    @State private var isEditingName: Bool = false
    @FocusState private var nameFieldFocused: Bool

    let zones = ["Fridge","Freezer","Pantry","Staples"]
    let commonUnits = ["items","g","kg","ml","L","oz","lb","bag","box","pack","can","jar","bottle","bunch","dozen"]

    init(item: LocalInventoryItem, onClose: (() -> Void)? = nil) {
        self.item = item
        self.onClose = onClose
        _originalItem = State(initialValue: item)
        _level     = State(initialValue: InventoryFormPolicy.editableFillLevel(item.level))
        _zone      = State(initialValue: item.zone)
        _hasExpiry  = State(initialValue: item.expirationDate != nil)
        _expiryDate = State(initialValue: item.expirationDate ?? Date().addingTimeInterval(7*86400))
        _qty        = State(initialValue: InventoryFormPolicy.editableQuantity(item.quantity))
        _unit       = State(initialValue: item.containerType.isEmpty ? "item" : item.containerType)
        _hasCount   = State(initialValue: false)
        _countValue = State(initialValue: 1)
        _imageData  = State(initialValue: item.imageData)
        _par        = State(initialValue: item.parQuantity ?? 0)
        _category   = State(initialValue: item.customCategory ?? "")
        _subZone    = State(initialValue: item.subZone ?? "")
        _editedName = State(initialValue: item.name.displayNormalized)
        _editedBrand = State(initialValue: item.brand ?? "")
    }

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }

    private var subZonePlaceholder: String {
        switch zone {
        case "Fridge":  return "e.g. Door, Top shelf, Crisper"
        case "Freezer": return "e.g. Top drawer, Door bin"
        case "Pantry":  return "e.g. Top shelf, Spice rack"
        default:         return "e.g. Cabinet, Counter"
        }
    }

    private var liveItem: LocalInventoryItem? {
        let store = session.guestStore
        return store.inventoryIndex(of: item.id).map { store.inventoryItems[$0] }
    }

    private var hasDraftAmount: Bool {
        qty != InventoryFormPolicy.editableQuantity(originalItem.quantity)
            || level != InventoryFormPolicy.editableFillLevel(originalItem.level)
    }

    private var canUseOne: Bool {
        guard let liveItem, HouseholdSync.shared.can(.inventoryEdit) else { return false }
        return InventoryFormPolicy.consumption(quantity: liveItem.quantity, level: liveItem.level,
                                               finishAll: false) != nil
    }

    private var savedStockLabel: String {
        guard let liveItem else { return String(localized: "No longer in inventory") }
        guard InventoryFormPolicy.consumption(quantity: liveItem.quantity, level: liveItem.level,
                                              finishAll: false) != nil else {
            return String(localized: "Out of stock")
        }
        return String(localized: "\(liveItem.quantity) in stock")
    }

    private func reconcileLiveAmount(_ live: LocalInventoryItem?) {
        guard let live else { return }
        // The quick action (and its Undo) changes the saved row immediately.
        // Keep unrelated field drafts and never replace a manually edited amount.
        let rebasedQuantity = InventoryFormPolicy.rebasingUntouchedDraft(
            live: InventoryFormPolicy.editableQuantity(live.quantity),
            initial: InventoryFormPolicy.editableQuantity(originalItem.quantity), draft: qty)
        if qty != rebasedQuantity.draft { qty = rebasedQuantity.draft }
        if originalItem.quantity != rebasedQuantity.initial { originalItem.quantity = rebasedQuantity.initial }
        let rebasedLevel = InventoryFormPolicy.rebasingUntouchedDraft(
            live: InventoryFormPolicy.editableFillLevel(live.level),
            initial: InventoryFormPolicy.editableFillLevel(originalItem.level), draft: level)
        if level != rebasedLevel.draft { level = rebasedLevel.draft }
        if originalItem.level != rebasedLevel.initial { originalItem.level = rebasedLevel.initial }
    }

    private var useOneControl: some View {
        VStack(alignment: .leading, spacing: 5) {
            Button {
                guard !hasDraftAmount, canUseOne else { return }
                performInventoryConsumption(store: session.guestStore, id: item.id, finishAll: false)
                reconcileLiveAmount(liveItem)
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        Label("Use one", systemImage: "minus.circle")
                        Spacer(minLength: 4)
                        Text(savedStockLabel).foregroundStyle(session.themeSecondaryText)
                    }
                    VStack(alignment: .leading, spacing: 4) {
                        Label("Use one", systemImage: "minus.circle")
                        Text(savedStockLabel).foregroundStyle(session.themeSecondaryText)
                    }
                }
                .scaledFont(15, weight: .semibold)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
                .stockedPastelCard(radius: StockedUI.cornerRadiusSm,
                                   elevation: canUseOne && !hasDraftAmount ? .action : .flat)
            }
            .buttonStyle(StockedTactileButtonStyle())
            .foregroundStyle(session.themeTextColor)
            .opacity(!canUseOne || hasDraftAmount ? 0.55 : 1)
            .disabled(!canUseOne || hasDraftAmount)
            .accessibilityIdentifier("inventory.editor.useOne")
            .accessibilityLabel("Use one")
            .accessibilityValue(Text(savedStockLabel))
            .accessibilityHint("Updates inventory immediately. You can undo it.")
            if hasDraftAmount {
                Text("Save your quantity or fill-level edit before using one.")
                    .scaledFont(12)
                    .foregroundStyle(session.themeSecondaryText)
            }
        }
    }

    private func commitName() {
        let trimmed = editedName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            editedName = item.name.displayNormalized
        } else {
            editedName = trimmed
        }
        withAnimation(StockedMotion.ui(.selection)) { isEditingName = false }
        nameFieldFocused = false
        HapticManager.select()
    }

    var body: some View {
        ZStack {
            session.inventoryCanvas.ignoresSafeArea()
            ScrollView(showsIndicators: false) {
                VStack(spacing: 0) {
                    InventoryEditorialHeading(title: "Keep it stocked", subtitle: "Update the details, amount, and storage.", artwork: 1)
                        .padding(.horizontal, 20)
                    Capsule().fill(Color.stockedCharcoal.opacity(0.2))
                        .frame(width: 40, height: 4).padding(.top, 12).padding(.bottom, 16)

                    // Item name — tap the pencil to rename in place.
                    if isEditingName {
                        HStack(spacing: 8) {
                            TextField("Item name", text: $editedName, axis: .vertical)
                                .scaledFont(22, weight: .bold, design: .serif)
                                .foregroundStyle(session.themeTextColor)
                                .tint(Color.stockedGold)
                                .focused($nameFieldFocused)
                                .submitLabel(.done)
                                .onSubmit { commitName() }
                            Button { commitName() } label: {
                                Image(systemName: "checkmark.circle.fill")
                                    .scaledFont(22)
                                    .foregroundStyle(Color.stockedAccentInk)
                            }.buttonStyle(.plain)
                            .a11yButton("Save name")
                        }
                        .padding(.horizontal, 20).padding(.bottom, 16)
                    } else {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(editedName)
                                .scaledFont(22, weight: .bold, design: .serif)
                                .foregroundStyle(session.themeTextColor)
                            Button {
                                withAnimation(StockedMotion.ui(.selection)) { isEditingName = true }
                            } label: {
                                Image(systemName: "square.and.pencil")
                                    .scaledFont(16, weight: .semibold)
                                    .foregroundStyle(Color.stockedAccentInk)
                            }.buttonStyle(.plain)
                            .a11yButton("Edit name", hint: "Rename this item")
                        }
                        .padding(.horizontal, 20).padding(.bottom, 16)
                    }

                    useOneControl
                        .padding(.horizontal, 20).padding(.bottom, 16)

                    ManualInventoryBrandField(brand: $editedBrand, identifier: "inventory.edit.brand")
                        .disabled(!HouseholdSync.shared.myCanEdit)
                        .padding(.horizontal, 20).padding(.bottom, 14)

                    // Brand & price from the grocery catalog — hidden until data loads.
                    BrandPriceView(itemName: editedName, compact: false)
                        .padding(.horizontal, 20).padding(.bottom, 14)

                    if item.barcode != nil || item.nutrition != nil || !(item.productLabels ?? []).isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    if let source = item.nutritionSource, !source.isEmpty {
                                        Text("Nutrition from \(source)")
                                            .scaledFont(10.5)
                                            .foregroundStyle(session.themeSecondaryText)
                                    }
                                }
                                Spacer()
                                if let barcode = item.barcode, !barcode.isEmpty {
                                    Text(barcode)
                                        .scaledFont(9.5, design: .monospaced)
                                        .foregroundStyle(session.themeSecondaryText)
                                }
                            }

                            if let facts = item.nutrition {
                                HStack(spacing: 8) {
                                    productMetric("Calories", "\(facts.calories)")
                                    productMetric("Protein", "\(facts.protein.formatted(.number.precision(.fractionLength(0...1))))g")
                                    productMetric("Carbs", "\(facts.totalCarbs.formatted(.number.precision(.fractionLength(0...1))))g")
                                    productMetric("Fat", "\(facts.totalFat.formatted(.number.precision(.fractionLength(0...1))))g")
                                }
                            }

                            if let labels = item.productLabels, !labels.isEmpty {
                                ScrollView(.horizontal, showsIndicators: false) {
                                    HStack(spacing: 6) {
                                        ForEach(labels.prefix(8), id: \.self) { label in
                                            Text(label)
                                                .scaledFont(10, weight: .semibold)
                                                .foregroundStyle(session.themeSecondaryText)
                                                .padding(.horizontal, 8).padding(.vertical, 4)
                                                .background(Capsule().fill(Color.stockedGold.opacity(0.12)))
                                        }
                                    }
                                    .stockedScrollTargetLayout()
                                }
                                .stockedHorizontalSnap()
                            }
                        }
                        .padding(12)
                        .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.34))
                        .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
                        .padding(.horizontal, 20).padding(.bottom, 16)
                    }

                    // ── Photo row ────────────────────────────────────────
                    photoRow
                    InventoryStoragePicker(selection: $zone)
                        .padding(.horizontal, 20).padding(.bottom, 20)

                    // ── Quantity row: (N) (unit) of (N optional) ────
                    quantityRow

                    // ── Amount slider (fill level) ───────────────────
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Fill Level")
                                .scaledFont(12, weight: .semibold)
                                .foregroundStyle(session.themeSecondaryText)
                            Spacer()
                            Text("\(Int(level*100))%")
                                .scaledFont(12, weight: .bold)
                                .foregroundStyle(Color.stockedAccentInk)
                        }
                        Slider(value: $level, in: 0...1.0, step: 0.05).tint(session.inventoryGold)
                            .accessibilityLabel("Fill level")
                            .accessibilityValue("\(Int(level * 100)) percent")
                    }.padding(.horizontal, 20).padding(.bottom, 20)

                    // ── Par level (auto-reorder) ─────────────────────
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Keep at least")
                                .scaledFont(12, weight: .semibold)
                                .foregroundStyle(session.themeSecondaryText)
                            Spacer()
                            Text(par > 0 ? "\(par) in stock" : "Off")
                                .scaledFont(12, weight: .bold)
                                .foregroundStyle(par > 0 ? Color.stockedAccentInk : session.themeTextColor.opacity(0.7))
                        }
                        HStack(spacing: 16) {
                            Button { if par > 0 { motion.animate(.selection, intent: .spatial) { par -= 1 } } } label: {
                                Image(systemName: "minus.circle.fill").scaledFont(26)
                                    .foregroundStyle(par > 0 ? Color.stockedAccentInk : session.themeTextColor.opacity(0.7))
                            }.buttonStyle(.plain).disabled(par == 0)
                            .stockedIconButton("Lower minimum stock")
                            Text(par > 0 ? "\(par)" : "—")
                                .scaledFont(18, weight: .bold)
                                .foregroundStyle(session.themeTextColor)
                                .frame(minWidth: 28)
                            Button { motion.animate(.selection, intent: .spatial) { par += 1 } } label: {
                                Image(systemName: "plus.circle.fill").scaledFont(26)
                                    .foregroundStyle(Color.stockedAccentInk)
                            }.buttonStyle(.plain)
                            .stockedIconButton("Raise minimum stock")
                            Spacer()
                            Text(par > 0 ? "Below \(par), Grocery suggests restocking for you to review. This minimum stays on this device. If automatic adding of missing items is on, an item that runs out completely is still added for you." : "Set a minimum to get a restock suggestion to review. It stays on this device.")
                                .scaledFont(11)
                                .foregroundStyle(session.themeSecondaryText)
                                .multilineTextAlignment(.trailing)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }.padding(.horizontal, 20).padding(.bottom, 20)

                    // ── Organize: category + spot (surfaces customCategory / subZone) ──
                    VStack(alignment: .leading, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Category")
                                .scaledFont(12, weight: .semibold)
                                .foregroundStyle(session.themeSecondaryText)
                            TextField("e.g. Snacks, Baking, Drinks", text: $category)
                                .scaledFont(15)
                                .foregroundStyle(session.themeTextColor)
                                .tint(Color.stockedGold)
                                .padding(.horizontal, 14).padding(.vertical, 11)
                                .stockedPastelCard(radius: StockedUI.cornerRadiusMd)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Spot in \(zone)")
                                .scaledFont(12, weight: .semibold)
                                .foregroundStyle(session.themeSecondaryText)
                            TextField(subZonePlaceholder, text: $subZone)
                                .scaledFont(15)
                                .foregroundStyle(session.themeTextColor)
                                .tint(Color.stockedGold)
                                .padding(.horizontal, 14).padding(.vertical, 11)
                                .stockedPastelCard(radius: StockedUI.cornerRadiusMd)
                        }
                    }
                    .padding(.horizontal, 20).padding(.bottom, 20)

                    // ── Expiry ───────────────────────────────────────
                    if let provenance = item.fieldProvenance?["expiry"], hasExpiry {
                        Text(provenance.badge == .estimated ? "Estimated date — check the package" : provenance.sourceName)
                            .scaledFont(12).foregroundStyle(session.themeSecondaryText)
                            .padding(.horizontal, 20)
                    }
                    ExpiryDateRow(hasExpiry: $hasExpiry, expiryDate: $expiryDate)
                        .padding(.horizontal, 20).padding(.bottom, 24)

                    // ── Actions ──────────────────────────────────────
                    actionButtons
                }
            }
        }
        .onChange(of: liveItem, initial: true) { _, live in
            reconcileLiveAmount(live)
        }
        // A presented editor has a separate SwiftUI surface. Keep its Undo above
        // the sheet; the inline iPad inspector already uses the root toast host.
        .modifier(InventoryEditorUndoSurface(isPresentedSheet: onClose == nil))
        .presentationDetents([.large]).presentationDragIndicator(.hidden)
        .stockedPresentationSurface(width: .form, canvasColor: session.inventoryCanvas)
    }

    @ViewBuilder private var photoRow: some View {
        Button { showPhotoPicker = true } label: {
            ZStack {
                CachedLocalDataImage(
                    data: imageData,
                    maxDimension: 640,
                    height: 140,
                    clip: .roundedRectangle(cornerRadius: StockedUI.cornerRadiusMd)
                ) {
                    ZStack {
                        RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd)
                            .fill(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.35))
                            .frame(height: 80)
                        VStack(spacing: 6) {
                            Image(systemName: "camera.fill")
                                .scaledFont(22)
                                .foregroundStyle(session.themeTextColor.opacity(0.7))
                            Text("Add Photo")
                                .scaledFont(12)
                                .foregroundStyle(session.themeTextColor.opacity(0.7))
                        }
                    }
                }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(imageData == nil ? "Add item photo" : "Change item photo")
        // Keep removal outside the photo button so it cannot also open the picker.
        .overlay(alignment: .topTrailing) {
            if imageData != nil {
                Button { imageData = nil } label: {
                    Image(systemName: "xmark.circle.fill")
                        .scaledFont(22).foregroundStyle(.white)
                        .shadow(radius: 3).frame(width: 44, height: 44)
                }
                .buttonStyle(.plain).accessibilityLabel("Remove item photo")
                .padding(4)
            }
        }
        .padding(.horizontal, 20).padding(.bottom, 20)
        .stockedSheet(isPresented: $showPhotoPicker) {
            ItemPhotoPicker(imageData: $imageData)
        }
    }

    private func productMetric(_ label: String, _ value: String) -> some View {
        VStack(spacing: 2) {
            Text(value)
                .scaledFont(11.5, weight: .bold)
                .foregroundStyle(session.themeTextColor)
            Text(label)
                .scaledFont(9.5)
                .foregroundStyle(session.themeSecondaryText)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(Color.stockedGold.opacity(0.07))
        .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusSm))
    }

    @ViewBuilder private var quantityRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("QUANTITY")
                .scaledFont(10, weight: .bold).tracking(1)
                .foregroundStyle(session.themeSecondaryText)

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) { containerQuantityControl; containerUnitControl }
                VStack(alignment: .leading, spacing: 10) { containerQuantityControl; containerUnitControl }
            }

            Text("Units per container")
                .scaledFont(12).foregroundStyle(session.themeSecondaryText)
            HStack(spacing: 12) {
                if hasCount {
                    HStack(spacing: 0) {
                        Button { countValue = max(1, countValue - 1) } label: {
                            Image(systemName: "minus").frame(width: 44, height: 44)
                        }.buttonStyle(.plain).accessibilityLabel("Decrease units per container")
                        Text("\(countValue)")
                            .scaledFont(18, weight: .bold, design: .serif)
                            .foregroundStyle(session.inventoryGold).frame(minWidth: 32)
                        Button { countValue += 1 } label: {
                            Image(systemName: "plus").frame(width: 44, height: 44)
                        }.buttonStyle(.plain).accessibilityLabel("Increase units per container")
                    }
                    .stockedPastelCard(radius: StockedUI.cornerRadiusSm)
                    Button {
                        motion.animate(.selection, intent: .spatial) { hasCount = false }
                    } label: {
                        Image(systemName: "xmark.circle.fill").frame(width: 44, height: 44)
                    }.buttonStyle(.plain).accessibilityLabel("Remove units per container")
                } else {
                    Button {
                        motion.animate(.selection, intent: .spatial) { hasCount = true; countValue = 1 }
                    } label: {
                        Label("None", systemImage: "plus")
                            .scaledFont(13, weight: .semibold)
                            .padding(.horizontal, 12).frame(minHeight: 44)
                            .stockedPastelCard(radius: StockedUI.cornerRadiusSm)
                    }.buttonStyle(.plain).accessibilityLabel("Set units per container")
                }
            }
            .foregroundStyle(session.themeTextColor)

            let preview = hasCount ? "\(qty) \(unit) of \(countValue)" : "\(qty) \(unit)"
            Text(preview + " of \(item.name)")
                .scaledFont(12, design: .serif)
                .foregroundStyle(session.themeSecondaryText)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 20).padding(.bottom, 20)
    }

    private var containerQuantityControl: some View {
        HStack(spacing: 0) {
            Button { qty = max(0, qty - 1) } label: {
                Image(systemName: "minus").frame(width: 44, height: 44)
            }.buttonStyle(.plain).disabled(qty == 0).accessibilityLabel("Decrease container quantity")
            Text("\(qty)")
                .scaledFont(18, weight: .bold, design: .serif)
                .foregroundStyle(session.inventoryGold).frame(minWidth: 32)
            Button { qty += 1 } label: {
                Image(systemName: "plus").frame(width: 44, height: 44)
            }.buttonStyle(.plain).accessibilityLabel("Increase container quantity")
        }
        .foregroundStyle(session.themeTextColor)
        .stockedPastelCard(radius: StockedUI.cornerRadiusSm)
    }

    private var containerUnitControl: some View {
        Menu {
            ForEach(commonUnits, id: \.self) { value in Button(value) { unit = value } }
        } label: {
            HStack(spacing: 6) {
                Text(unit).scaledFont(14, weight: .semibold)
                Image(systemName: "chevron.up.chevron.down").scaledFont(10)
            }
            .foregroundStyle(session.themeTextColor)
            .padding(.horizontal, 12).frame(minHeight: 44)
            .stockedPastelCard(radius: StockedUI.cornerRadiusSm)
        }.accessibilityLabel("Container unit, \(unit)")
    }

    @ViewBuilder private var actionButtons: some View {
        VStack(spacing: 12) {
            Button {
                guard HouseholdSync.shared.myCanEdit else { return }
                commitName()   // fold in any in-progress rename
                let finalName = editedName.trimmingCharacters(in: .whitespacesAndNewlines)
                let initial = originalItem
                if let i = session.guestStore.inventoryItems.firstIndex(where: { $0.id == item.id }) {
                    // Publish one coherent edit, not a separate persistence/sync mutation per field.
                    var updated = session.guestStore.inventoryItems[i]
                    if !finalName.isEmpty {
                        updated.name = InventoryFormPolicy.mergeDraft(live: updated.name,
                            initial: initial.name.displayNormalized, draft: finalName)
                    }
                    let brand = InventoryFormPolicy.normalizedBrand(editedBrand)
                    if brand != InventoryFormPolicy.normalizedBrand(initial.brand) {
                        updated.brand = brand
                        var provenance = updated.fieldProvenance ?? [:]
                        provenance["brand"] = FieldProvenance(sourceID: InventoryFormPolicy.manualBrandSourceID,
                            sourceName: "Brand entered by you", badge: .userAdded)
                        updated.fieldProvenance = provenance
                    }
                    updated.level = InventoryFormPolicy.mergeDraft(live: updated.level,
                        initial: InventoryFormPolicy.editableFillLevel(initial.level), draft: level)
                    updated.storageCategory = InventoryFormPolicy.mergeDraft(live: updated.storageCategory,
                        initial: initial.storageCategory, draft: StorageCategory(rawValue: zone) ?? .pantry)
                    let draftExpiry = hasExpiry ? expiryDate : nil
                    if draftExpiry != initial.expirationDate {
                        var provenance = updated.fieldProvenance ?? [:]
                        provenance["expiry"] = draftExpiry == nil ? nil : FieldProvenance(
                            sourceID: "manual-expiry", sourceName: "Date entered by you", badge: .userAdded)
                        updated.fieldProvenance = provenance
                    }
                    updated.expirationDate = InventoryFormPolicy.mergeDraft(live: updated.expirationDate,
                        initial: initial.expirationDate, draft: hasExpiry ? expiryDate : nil)
                    updated.quantity = InventoryFormPolicy.mergeDraft(live: updated.quantity,
                        initial: InventoryFormPolicy.editableQuantity(initial.quantity), draft: qty)
                    updated.containerType = InventoryFormPolicy.mergeDraft(live: updated.containerType,
                        initial: initial.containerType.isEmpty ? "item" : initial.containerType, draft: unit)
                    updated.imageData = InventoryFormPolicy.mergeDraft(live: updated.imageData,
                        initial: initial.imageData, draft: imageData)
                    updated.parQuantity = InventoryFormPolicy.mergeDraft(live: updated.parQuantity,
                        initial: initial.parQuantity, draft: par > 0 ? par : nil)
                    let cat  = category.trimmingCharacters(in: .whitespacesAndNewlines)
                    let spot = subZone.trimmingCharacters(in: .whitespacesAndNewlines)
                    updated.customCategory = InventoryFormPolicy.mergeDraft(live: updated.customCategory,
                        initial: initial.customCategory, draft: cat.isEmpty ? nil : cat)
                    updated.subZone = InventoryFormPolicy.mergeDraft(live: updated.subZone,
                        initial: initial.subZone, draft: spot.isEmpty ? nil : spot)
                    if hasCount {
                        updated.quantityUsed = Double(countValue)
                    }
                    if updated != session.guestStore.inventoryItems[i] {
                        session.guestStore.inventoryItems[i] = updated
                    }
                } else {
                    ToastCenter.shared.warning("This item was removed from your kitchen. Close this sheet to refresh.")
                    return
                }
                close()
            } label: {
                Text("Save Changes")
                    .scaledFont(16, weight: .semibold, design: .serif)
                    .foregroundStyle(Color.stockedWhite)
                    .frame(maxWidth: .infinity).padding(.vertical, 16)
                    .background(session.themeButtonColor).clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusXL))
            }.buttonStyle(.plain).padding(.horizontal, 20)
            .disabled(!HouseholdSync.shared.myCanEdit)

            Button(role: .destructive) {
                let store = session.guestStore
                guard HouseholdSync.shared.myCanRemove,
                      let removed = store.inventoryItems.first(where: { $0.id == item.id }) else { return }
                store.removeInventoryItem(id: item.id)
                ToastCenter.shared.undo("Removed \(removed.name.displayNormalized)") {
                    guard !store.inventoryItems.contains(where: { $0.id == removed.id }) else { return }
                    guard HouseholdSync.shared.myCanAdd else {
                        ToastCenter.shared.warning("Your household access no longer allows restoring items")
                        return
                    }
                    // Restore exact quantities/photos/provenance; restock merging would alter them.
                    store.inventoryItems.append(removed)
                }
                close()
            } label: {
                Text("Remove Item")
                    .scaledFont(14).foregroundStyle(Color.stockedErrorInk)
                    .frame(minHeight: 44)
            }
            .disabled(!HouseholdSync.shared.myCanRemove)
        }.padding(.bottom, 32)
    }
}

// MARK: - Add Item Sheet — 3-step flow
struct AddItemSheet: View {
    @Environment(AppSession.self) var session
    @Environment(\.dismiss) var dismiss
    // Opened from Home / the drawer / ⌘N this sheet lives in MainTabView's overlay, where
    // the system dismiss is a no-op. Prefer the overlay's close (same fix as the scanners).
    @Environment(\.stockedDismiss) var stockedDismiss
    @Environment(\.stockedMotion) private var motion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private func close() { if let stockedDismiss { stockedDismiss() } else { dismiss() } }

    var defaultZone: String = "Fridge"

    // ── Step state ─────────────────────────────────────────────────
    @State private var step: Int = 1

    // Step 1
    @State private var itemName:       String = ""
    @State private var itemBrand = ""
    @State private var nameTouched:    Bool   = false   // inline validation (#9)
    @State private var zone:           String
    @State private var zoneManuallySelected = false
    @State private var confirmDiscard = false
    @State private var quantityManuallySelected = false
    @State private var containerManuallySelected = false
    @State private var measurementManuallySelected = false
    @State private var rememberedSubZone: String?
    @State private var automaticDefaultsName = ""
    @State private var automaticDefaultsZone: String?
    @State private var quantity:       Int    = 1
    @State private var containerType:  String = ""
    // Combined size + current-amount control (e.g. "6 of 12 eggs"). totalUnits is how many the
    // full container holds; currentUnits is how many are left → drives the stored fill level.
    @State private var hasAmount:      Bool   = false
    @State private var totalUnits:     Double = 12
    @State private var currentUnits:   Double = 12

    // Step 2
    @State private var showSizeDetails: Bool   = false
    @State private var sizeAmount:      String = ""
    @State private var sizeUnit:        String = ""

    // Step 3
    @State private var seededExpiry: Date?
    @State private var hasExpiry:  Bool = false
    @State private var expiryDate: Date = Date().addingTimeInterval(7 * 86400)

    // Browse
    // Single .sheet(item:) — stacked .sheet(isPresented:) made these need a second tap.
    private enum AddItemSheet: Int, Identifiable {
        case browse, scanBarcode
        var id: Int { rawValue }
    }
    @State private var activeAddSheet: AddItemSheet? = nil
    // Duplicate detection
    @State private var duplicateItem: LocalInventoryItem? = nil
    @State private var showDuplicateAlert = false
    /// True when the duplicate alert came from the one-step "Add" button (save on confirm).
    @State private var quickAddPending = false
    @State private var isSavingItem = false
    // UPC fallback — name provided by user after failed barcode scan
    var upcFallbackName: String? = nil

    let zones = ["Fridge", "Freezer", "Pantry", "Staples"]

    init(defaultZone: String = "Fridge") {
        self.defaultZone = defaultZone
        _zone = State(initialValue: defaultZone)
    }

    // MARK: Body
    var body: some View {
        ZStack {
            session.inventoryCanvas.ignoresSafeArea()
            if !HouseholdSync.shared.myCanAdd {
                // Household permission gate: this member's access level can't add items. The owner
                // sets levels in the member profile. Owner and solo users always pass this.
                VStack(spacing: 14) {
                    Capsule().fill(Color.stockedCharcoal.opacity(0.2))
                        .frame(width: 40, height: 4).padding(.top, 12)
                    Spacer(minLength: 40)
                    Image(systemName: "lock.fill").scaledFont(34).foregroundStyle(session.themeTextColor.opacity(0.4))
                    Text("View only").scaledFont(20, weight: .bold, design: .serif).foregroundStyle(session.themeTextColor)
                    Text("Your household access level doesn't allow adding items. Ask the household owner if you need to add things.")
                        .scaledFont(14).foregroundStyle(session.themeTextColor.opacity(0.7))
                        .multilineTextAlignment(.center).padding(.horizontal, 40)
                    Button { close() } label: {
                        Text("Close").scaledFont(15, weight: .semibold).foregroundStyle(Color.stockedWhite)
                            .frame(maxWidth: .infinity).padding(.vertical, 12)
                            .background(Color.stockedGold, in: RoundedRectangle(cornerRadius: 10))
                    }.padding(.horizontal, 40).padding(.top, 8)
                    Spacer()
                }
            } else {
            VStack(spacing: 0) {

                // ── Handle ──────────────────────────────────────────────
                Capsule().fill(Color.stockedCharcoal.opacity(0.2))
                    .frame(width: 40, height: 4).padding(.top, 12).padding(.bottom, 4)

                HStack(spacing: 8) {
                    Text("Add Item")
                        .scaledFont(22, weight: .bold, design: .serif)
                        .foregroundStyle(session.themeTextColor)
                        .accessibilityAddTraits(.isHeader)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                    Button {
                        if !name.isEmpty || InventoryFormPolicy.normalizedBrand(itemBrand) != nil {
                            confirmDiscard = true
                        } else {
                            close()
                        }
                    } label: {
                        Image(systemName: "xmark")
                            .scaledFont(16, weight: .semibold)
                            .foregroundStyle(session.themeTextColor)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close add item")
                }
                .padding(.horizontal, 20)

                ScrollView(showsIndicators: false) {
                    VStack(spacing: 14) {
                        entryControls
                        switch step {
                        case 1:  stepOneContent
                        case 2:  stepTwoContent
                        default: stepThreeContent
                        }
                    }
                    .padding(.top, 6).padding(.bottom, 24)
                }
            }
            }
        }
        .presentationDetents([.large])
        .presentationDragIndicator(.hidden)
        .stockedPresentationSurface(width: .form, canvasColor: session.themeCardColor)
        .presentationBackground(session.themeCardColor)
        .interactiveDismissDisabled(!name.isEmpty)
        .confirmationDialog("Discard this item?", isPresented: $confirmDiscard, titleVisibility: .visible) {
            Button("Discard draft", role: .destructive) { close() }
            Button("Keep editing", role: .cancel) { }
        }
        .dismissKeyboardOnTap()
        .keyboardDoneToolbar()
        .stockedSheet(item: $activeAddSheet) { sheet in
            switch sheet {
            case .browse:
                IngredientBrowserSheet(defaultZone: zone).environment(session)
            case .scanBarcode:
                // #250 — BarcodeScannerView adds the scanned item to inventory itself, then
                // calls onResult and dismisses. Once it returns having added something, close
                // the Add Item sheet too so the user lands back on their pantry.
                BarcodeScannerView { name, _ in
                    activeAddSheet = nil
                    if !name.isEmpty { close() }
                }
                .environment(session)
            }
        }
        .animation(StockedMotion.ui(.navigation), value: step)
        // Overlay tap/swipe must not silently throw away a half-filled item.
        .onChange(of: name.isEmpty && InventoryFormPolicy.normalizedBrand(itemBrand) == nil, initial: true) { _, empty in
            OverlayDismissGuard.shared.interceptor = empty ? nil : { [confirm = $confirmDiscard] in
                confirm.wrappedValue = true
            }
        }
        .onDisappear { OverlayDismissGuard.shared.interceptor = nil }
    }

    private var entryControls: some View {
        let actionLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 8))
            : AnyLayout(HStackLayout(spacing: 8))
        return VStack(alignment: .leading, spacing: 10) {
            actionLayout {
                entryAction("Scan", icon: "barcode.viewfinder") { activeAddSheet = .scanBarcode }
                entryAction("Browse", icon: "list.bullet") { activeAddSheet = .browse }
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Step \(step) of 3 · \(stepLabel)")
                    .scaledFont(12, weight: .semibold)
                    .foregroundStyle(session.themeSecondaryText)
                    .fixedSize(horizontal: false, vertical: true)
                ProgressView(value: Double(step), total: 3)
                    .tint(session.inventoryGold)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, 20)
    }

    private func entryAction(_ title: LocalizedStringKey, icon: String,
                             action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .scaledFont(13, weight: .semibold)
                .foregroundStyle(session.themeTextColor)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .stockedPastelCard(radius: 12)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func entryField<Content: View>(invalid: Bool = false,
                                           @ViewBuilder content: () -> Content) -> some View {
        content()
            // This sheet owns the field surface; the app-wide style would add a second one.
            .textFieldStyle(.plain)
            .scaledFont(16)
            .foregroundStyle(session.themeTextColor)
            .tint(session.accentColor)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .stockedPastelCard(radius: 12)
            .overlay {
                if invalid {
                    RoundedRectangle(cornerRadius: 12)
                        .strokeBorder(session.themeContrastAccent, lineWidth: 1.5)
                        .allowsHitTesting(false)
                }
            }
    }

    private var stepLabel: String {
        switch step {
        case 1: return "Item details"
        case 2: return "Size details (optional)"
        default: return "Expiration (optional)"
        }
    }

    // MARK: - Step 1: Basic Info
    private var stepOneContent: some View {
        VStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Item name")
                    .scaledFont(12, weight: .semibold)
                    .foregroundStyle(session.themeSecondaryText)
                    .accessibilityHidden(true)
                entryField(invalid: showNameError) {
                    FoodPredictiveTextField(
                        placeholder: "Item name",
                        text: $itemName,
                        onCommit: {},
                        onSelect: { selected in
                            // Auto-classify zone when user picks a suggestion
                            let suggested = ZoneClassifier.classify(selected).rawValue
                            motion.animate(.selection, intent: .spatial) {
                                zone = InventoryFormPolicy.storageSelection(current: zone, suggested: suggested,
                                    manuallySelected: zoneManuallySelected)
                            }
                        }
                    )
                    .onChange(of: itemName) { _, name in
                        synchronizeEntryDefaults()
                        if !name.isEmpty { nameTouched = true }
                        guard name.count >= 2 else { return }
                        // The zone follows what you're adding (so a seasoning lands on
                        // Staples) rather than sticking to the last/viewed area. The user
                        // can still tap a different zone to override.
                        let suggested = ZoneClassifier.classify(name).rawValue
                        if !zoneManuallySelected, zone != suggested {
                            motion.animate(.selection, intent: .spatial) { zone = suggested }
                        }
                    }
                }
                // Inline validation message — appears only once the user has typed then cleared
                // it, explaining why Continue is disabled instead of a dead button (#9).
                if showNameError {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.circle.fill")
                            .scaledFont(11).foregroundStyle(Color.stockedAccentInk)
                        Text("Give the item a name to continue")
                            .scaledFont(12).foregroundStyle(Color.stockedAccentInk)
                    }
                    .transition(.opacity.combined(with: .stockedMove(edge: .top)))
                    .accessibilityElement(children: .combine)
                }
            }.padding(.horizontal, 20)
            .animation(StockedMotion.ui(.standard, intent: .opacity), value: showNameError)

            VStack(alignment: .leading, spacing: 6) {
                Text("Brand (optional)")
                    .scaledFont(12, weight: .semibold)
                    .foregroundStyle(session.themeSecondaryText)
                    .accessibilityHidden(true)
                entryField {
                    TextField("Brand name", text: $itemBrand,
                              prompt: Text("Brand name").foregroundColor(session.themeSecondaryText))
                        .accessibilityLabel("Brand, optional")
                        .accessibilityIdentifier("inventory.add.brand")
                }
            }
            .padding(.horizontal, 20)

            // Zone tabs
            VStack(alignment: .leading, spacing: 8) {
                Text("Stored in")
                    .scaledFont(12, weight: .semibold)
                    .foregroundStyle(session.themeSecondaryText)
                InventoryStoragePicker(selection: $zone) { zoneManuallySelected = true }
            }.padding(.horizontal, 20)

            // Quantity
            VStack(alignment: .leading, spacing: 8) {
                Text("QUANTITY")
                    .scaledFont(10, weight: .bold).tracking(1)
                    .foregroundStyle(session.themeSecondaryText)
                // Natural-language amount: "6 cans of 8 oz", "half a bag of chips" — fills
                // the name (if empty), quantity, container, and per-container size below.
                NaturalQuantityField { parsed in
                    quantityManuallySelected = true
                    containerManuallySelected = true
                    measurementManuallySelected = true
                    if itemName.trimmingCharacters(in: .whitespaces).isEmpty, !parsed.item.isEmpty {
                        itemName = parsed.item.capitalized
                    }
                    quantity = max(1, Int(parsed.count.rounded()))
                    if parsed.container != "item" { containerType = parsed.container }
                    if let amt = parsed.amountEach {
                        showSizeDetails = true
                        sizeAmount = ParsedAmount.trim(amt)
                        sizeUnit   = parsed.unitEach ?? sizeUnit
                    }
                }
                HStack(spacing: 0) {
                    Button { quantityManuallySelected = true; if quantity > 1 { motion.animate(.selection, intent: .spatial) { quantity -= 1 } } } label: {
                        Image(systemName: "minus")
                            .scaledFont(16, weight: .semibold)
                            .foregroundStyle(session.themeTextColor)
                            .frame(width: 52, height: 46).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                    Text("\(quantity)")
                        .scaledFont(22, weight: .bold, design: .serif)
                        .foregroundStyle(Color.stockedAccentInk).frame(minWidth: 50)
                    Button { quantityManuallySelected = true; motion.animate(.selection, intent: .spatial) { quantity += 1 } } label: {
                        Image(systemName: "plus")
                            .scaledFont(16, weight: .semibold)
                            .foregroundStyle(session.themeTextColor)
                            .frame(width: 52, height: 46).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.4))
                .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
            }.padding(.horizontal, 20)
            .task(id: itemName) {
                // Smart quantity/container defaults — only when the user hasn't set them.
                // Own history first (typical purchase of this exact item), crowd second.
                synchronizeEntryDefaults()
                let requestName = automaticDefaultsName
                let rawName = itemName.trimmingCharacters(in: .whitespaces)
                let name = GroceryEntryPolicy.draft(rawName)?.name ?? rawName
                guard !name.isEmpty else { return }
                try? await Task.sleep(nanoseconds: 600_000_000)   // settle while typing
                guard canApplyEntryDefaults(requestName: requestName) else { return }
                let mine = session.guestStore.inventoryItems.filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                if let last = mine.max(by: { $0.updatedAt < $1.updatedAt }) {
                    if !zoneManuallySelected { zone = last.zone }
                    if !quantityManuallySelected { quantity = max(1, last.quantity) }
                    if !containerManuallySelected { containerType = last.containerType }
                    if !measurementManuallySelected {
                        sizeAmount = last.sizeAmount.map(ParsedAmount.trim) ?? ""
                        sizeUnit = last.sizeUnit ?? ""
                    }
                    if !zoneManuallySelected {
                        rememberedSubZone = last.subZone
                        automaticDefaultsZone = last.zone
                    }
                    return
                }
                if let remembered = GroceryUsuals.shared.inventoryDefaults(for: name) {
                    if !containerManuallySelected { containerType = remembered.container }
                    if !zoneManuallySelected {
                        zone = remembered.zone
                        rememberedSubZone = remembered.subZone
                        automaticDefaultsZone = remembered.zone
                    }
                    if !measurementManuallySelected {
                        sizeAmount = remembered.sizeAmount.map(ParsedAmount.trim) ?? ""
                        sizeUnit = remembered.sizeUnit ?? ""
                    }
                    return
                }
                if let s = await CrowdDB.suggest(name: name), s.count >= 3 {
                    guard canApplyEntryDefaults(requestName: requestName) else { return }
                    if !quantityManuallySelected, let q = s.avgQuantity { quantity = max(1, Int(q.rounded())) }
                    if !containerManuallySelected, let c = s.topContainer, c != "item" { containerType = c }
                }
            }

            // Container type
            VStack(alignment: .leading, spacing: 8) {
                Text("CONTAINER TYPE")
                    .scaledFont(10, weight: .bold).tracking(1)
                    .foregroundStyle(session.themeSecondaryText)
                Menu {
                    ForEach(ContainerType.all, id: \.self) { c in
                        Button(c) { containerManuallySelected = true; containerType = c }
                    }
                } label: {
                    HStack {
                        Text(containerType.isEmpty ? "Select container type" : containerType)
                            .scaledFont(15)
                            .foregroundStyle(containerType.isEmpty ? session.themeTextColor.opacity(0.7) : session.themeTextColor)
                        Spacer()
                        Image(systemName: "chevron.down")
                            .scaledFont(12)
                            .foregroundStyle(session.themeTextColor.opacity(0.7))
                    }
                    .padding(14)
                    .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.5))
                    .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
                }
            }.padding(.horizontal, 20)

            // Current amount — combined size + how-much-you-have slider ("6 of 12 eggs").
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("CURRENT AMOUNT")
                        .scaledFont(10, weight: .bold).tracking(1)
                        .foregroundStyle(session.themeSecondaryText)
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { hasAmount },
                        set: { newValue in
                            measurementManuallySelected = true
                            motion.animate(.selection, intent: .spatial) { hasAmount = newValue }
                        }
                    )).labelsHidden()
                        .tint(Color.stockedGold)
                }
                if hasAmount {
                    // Total size (how many a full one holds)
                    HStack(spacing: 10) {
                        Text("Holds")
                            .scaledFont(14).foregroundStyle(session.themeSecondaryText)
                        Button { if totalUnits > 1 { totalUnits -= 1; currentUnits = min(currentUnits, totalUnits) } } label: {
                            Image(systemName: "minus.circle").scaledFont(18).foregroundStyle(session.themeTextColor.opacity(0.6))
                        }.buttonStyle(.plain)
                        .stockedIconButton("Decrease amount it holds")
                        Text("\(Int(totalUnits))")
                            .scaledFont(18, weight: .bold, design: .serif).foregroundStyle(Color.stockedAccentInk).frame(minWidth: 34)
                        Button { totalUnits += 1 } label: {
                            Image(systemName: "plus.circle").scaledFont(18).foregroundStyle(session.themeTextColor.opacity(0.6))
                        }.buttonStyle(.plain)
                        .stockedIconButton("Increase amount it holds")
                        Text(containerType.isEmpty ? "total" : "per \(containerType)")
                            .scaledFont(13).foregroundStyle(session.themeSecondaryText)
                        Spacer()
                    }
                    // Current amount slider, shown as "X of Y"
                    VStack(alignment: .leading, spacing: 4) {
                        Text("You have \(Int(currentUnits)) of \(Int(totalUnits))")
                            .scaledFont(14, weight: .semibold).foregroundStyle(session.themeTextColor)
                        Slider(value: $currentUnits, in: 0...totalUnits, step: 1).tint(Color.stockedGold)
                    }
                }
            }.padding(.horizontal, 20)

            // One step for the common case: name + zone → Add. Size and expiry are optional
            // extras behind "More details" instead of two mandatory Continue screens.
            addButton(enabled: !name.isEmpty) {
                if let match = findDuplicate() {
                    duplicateItem = match
                    quickAddPending = true
                    showDuplicateAlert = true
                } else {
                    saveItem()
                }
            }
            .padding(.horizontal, 20)
            Button {
                if let match = findDuplicate() {
                    duplicateItem = match
                    quickAddPending = false
                    showDuplicateAlert = true
                } else {
                    withAnimation { step = 2 }
                }
            } label: {
                Text("More details (size, expiry)")
                    .scaledFont(15, weight: .semibold, design: .serif)
                    .foregroundStyle(name.isEmpty ? session.themeSecondaryText : session.themeTextColor)
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .buttonStyle(.plain)
            .disabled(name.isEmpty)
            .padding(.horizontal, 20)
            .alert("Already in your kitchen", isPresented: $showDuplicateAlert, presenting: duplicateItem) { match in
                Button("Add Anyway") {
                    if quickAddPending { saveItem() } else { withAnimation { step = 2 } }
                }
                Button("Cancel", role: .cancel) {}
            } message: { match in
                Text("\"\(match.name)\" is already in your \(match.zone). Add another or cancel to update that item instead.")
            }
        }
    }

    // MARK: - Step 2: Size Details
    private var stepTwoContent: some View {
        VStack(spacing: 20) {
            // Summary row
            summaryRow

            // Toggle
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Add size details")
                            .scaledFont(15, weight: .medium, design: .serif)
                            .foregroundStyle(session.themeTextColor)
                        Text("optional")
                            .scaledFont(11).foregroundStyle(session.themeSecondaryText)
                    }
                    Spacer()
                    Toggle("", isOn: Binding(
                        get: { showSizeDetails },
                        set: { newValue in
                            motion.animate(.standard, intent: .spatial) { showSizeDetails = newValue }
                        }
                    ))
                        .tint(Color.stockedGold).labelsHidden()
                }
                .padding(16)
                .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.4))
                .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))

                if showSizeDetails {
                    VStack(spacing: 14) {
                        // Amount per container
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Amount per container")
                                .scaledFont(12, weight: .medium)
                                .foregroundStyle(session.themeSecondaryText)
                            TextField("e.g. 16, 12, 1.5", text: Binding(get: { sizeAmount }, set: { sizeAmount = $0; measurementManuallySelected = true }))
                                .foregroundStyle(session.isDarkMode ? Color.stockedWhite : Color.stockedCharcoal)
                                .scaledFont(15).foregroundStyle(session.themeTextColor)
                                .keyboardType(.decimalPad)
                                .padding(14)
                                .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.5))
                                .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
                        }
                        // Measurement unit
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Measurement Unit")
                                .scaledFont(12, weight: .medium)
                                .foregroundStyle(session.themeSecondaryText)
                            Menu {
                                ForEach(MeasurementUnit.all, id: \.self) { u in
                                    Button(u) { measurementManuallySelected = true; sizeUnit = u }
                                }
                            } label: {
                                HStack {
                                    Text(sizeUnit.isEmpty ? "Select unit" : sizeUnit)
                                        .scaledFont(15)
                                        .foregroundStyle(sizeUnit.isEmpty ? session.themeTextColor.opacity(0.7) : session.themeTextColor)
                                    Spacer()
                                    Image(systemName: "chevron.down")
                                        .scaledFont(12)
                                        .foregroundStyle(session.themeTextColor.opacity(0.7))
                                }
                                .padding(14)
                                .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.5))
                                .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
                            }
                        }
                    }
                    .padding(.horizontal, 2)
                    .transition(.opacity.combined(with: .stockedMove(edge: .top)))
                }
            }.padding(.horizontal, 20)

            // Live preview
            if !itemName.isEmpty {
                previewBadge
            }

            HStack(spacing: 12) {
                backButton
                continueButton(enabled: true) {
                    withAnimation { step = 3 }
                }
            }.padding(.horizontal, 20)
        }
    }

    // MARK: - Step 3: Extras
    private var stepThreeContent: some View {
        VStack(spacing: 20) {
            summaryRow

            // Expiry
            VStack(alignment: .leading, spacing: 8) {
                Text("EXPIRES ON (optional)")
                    .scaledFont(10, weight: .bold).tracking(1)
                    .foregroundStyle(session.themeSecondaryText)
                if !hasExpiry, let estimate = estimatedExpiry {
                    Text("Best by ~\(estimate.formatted(.dateTime.month(.abbreviated).day())) (estimated — Stocked tracks this for you)")
                        .scaledFont(12)
                        .foregroundStyle(session.themeSecondaryText)
                }
                ExpiryDateRow(hasExpiry: $hasExpiry, expiryDate: $expiryDate)
                    .padding(14)
                    .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.4))
                    .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
                    .onAppear {
                        // Seed the picker before interaction; never replace a date the user selected.
                        guard !hasExpiry else { return }
                        if let estimate = estimatedExpiry { seededExpiry = estimate; expiryDate = estimate; return }
                        let days: TimeInterval
                        switch zone {
                        case "Freezer": days = 90
                        case "Pantry":  days = 180
                        case "Staples": days = 365
                        default:        days = 7      // Fridge
                        }
                        let estimate = Date().addingTimeInterval(days * 86400)
                        seededExpiry = estimate
                        expiryDate = estimate
                    }
            }.padding(.horizontal, 20)

            if !itemName.isEmpty {
                previewBadge
            }

            HStack(spacing: 12) {
                backButton

                addButton(enabled: !name.isEmpty) { saveItem() }
            }.padding(.horizontal, 20)
        }
    }

    /// Canonical-name / whole-word duplicate check (was inline in the step-1 Continue button).
    private func findDuplicate() -> LocalInventoryItem? {
        let name = itemName.trimmingCharacters(in: .whitespaces).lowercased()
        let canonName = IngredientMatcher.canonical(name)
        let newWords = Set(name.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
        return session.guestStore.inventoryItems.first(where: {
            let existing = $0.name.lowercased()
            if existing == name { return true }
            if IngredientMatcher.canonical(existing) == canonName { return true }
            let existingWords = Set(existing.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init))
            return !newWords.isEmpty && newWords == existingWords
        })
    }

    /// Estimated best-by shown when the user hasn't set an expiry themselves.
    private var estimatedExpiry: Date? {
        guard !name.isEmpty else { return nil }
        let category = StorageCategory(rawValue: zone) ?? .fridge
        return ShelfLifeEstimator.estimate(name: name, zone: category).date
    }

    /// Automatic suggestions belong to one item name; explicit choices survive a rename.
    private func entryDefaultsKey(_ raw: String) -> String {
        let name = GroceryEntryPolicy.draft(raw)?.name ?? raw
        return name.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private func synchronizeEntryDefaults() {
        let key = entryDefaultsKey(itemName)
        guard key != automaticDefaultsName else { return }
        automaticDefaultsName = key
        automaticDefaultsZone = nil
        rememberedSubZone = nil
        if !quantityManuallySelected { quantity = 1 }
        if !containerManuallySelected { containerType = "" }
        if !measurementManuallySelected { sizeAmount = ""; sizeUnit = "" }
        if !zoneManuallySelected {
            let name = GroceryEntryPolicy.draft(itemName)?.name ?? itemName
            zone = ZoneClassifier.classify(name).rawValue
        }
    }

    private func canApplyEntryDefaults(requestName: String) -> Bool {
        !Task.isCancelled && requestName == automaticDefaultsName && requestName == entryDefaultsKey(itemName)
    }

    private func saveItem() {
        guard !isSavingItem else { return }
        let store = session.guestStore
        let household = HouseholdSync.shared
        guard household.myCanAdd else {
            ToastCenter.shared.warning("Your household access level doesn't allow adding items.")
            return
        }
        guard store.hasCompletedInitialHydration else {
            ToastCenter.shared.warning("Your kitchen is still loading. Try again in a moment.")
            return
        }
        synchronizeEntryDefaults()
        guard let draft = GroceryEntryPolicy.draft(itemName) else {
            ToastCenter.shared.warning("Enter an item with a valid quantity.")
            return
        }
        let name = draft.name
        let explicitEntry = name.caseInsensitiveCompare(itemName.trimmingCharacters(in: .whitespacesAndNewlines)) != .orderedSame
        let package = QuantityParser.parse(draft.sizeText + " " + name)
        let savedQuantity = explicitEntry && !quantityManuallySelected ? draft.quantity : quantity
        let savedContainer = explicitEntry && !containerManuallySelected && !draft.sizeText.isEmpty ? package.container : containerType
        let savedAmount = explicitEntry && !measurementManuallySelected && package.amountEach != nil ? package.amountEach : Double(sizeAmount)
        let savedUnit = explicitEntry && !measurementManuallySelected && package.unitEach != nil ? package.unitEach : (sizeUnit.isEmpty ? nil : sizeUnit)
        let savedSubZone = !zoneManuallySelected && automaticDefaultsName == entryDefaultsKey(name) &&
            automaticDefaultsZone == zone ? rememberedSubZone : nil
        // Derive the fill level from the current-amount control if used ("6 of 12" → 0.5).
        let derivedLevel = (hasAmount && totalUnits > 0) ? max(0.0, min(1.0, currentUnits / totalUnits)) : 1.0
        var item = LocalInventoryItem(
            name: name, level: derivedLevel, zone: zone,
            quantity: savedQuantity,
            containerType: savedContainer.isEmpty ? "item" : savedContainer,
            sizeAmount: hasAmount ? totalUnits : savedAmount,
            sizeUnit: savedUnit
        )
        item.brand = InventoryFormPolicy.normalizedBrand(itemBrand)
        item.expirationDate   = hasExpiry ? expiryDate : nil
        if hasExpiry {
            let estimated = expiryDate == seededExpiry
            item.fieldProvenance = ["expiry": FieldProvenance(
                sourceID: estimated ? "shelf-life-estimate" : "manual-expiry",
                sourceName: estimated ? "Shelf-life estimate" : "Date entered by you",
                badge: estimated ? .estimated : .userAdded)]
        }
        item.subZone = savedSubZone
        item.storePurchasedAt = session.preferredStore
        isSavingItem = true
        let pendingBefore = Set(household.pendingOps.map(\.id))
        var proposal = InventoryProposalBatch.reviewableAdd(
            item: item,
            origin: .manual,
            sourceID: "manual-add",
            badge: .userAdded,
            reason: "Added manually"
        )
        if item.brand != nil {
            proposal.fieldProvenance[.brand] = FieldProvenance(sourceID: InventoryFormPolicy.manualBrandSourceID,
                sourceName: "Brand entered by you", badge: .userAdded)
        }
        if let expirySource = item.fieldProvenance?["expiry"] {
            proposal.fieldProvenance[.expiry] = expirySource
        }
        let result = store.applyProposalBatch(
            InventoryProposalBatch(
                origin: .manual,
                title: "Add \(name)",
                changes: [proposal],
                mergePolicy: .storeCompatible
            ),
            brandPreferences: session.guestStore.cookingProfile.brandPreferences,
            retailerID: GroceryKnowledgeBase.retailer(matching: session.preferredStore)?.id
        )
        guard result.appliedCount > 0, !result.changedItemIDs.isEmpty else {
            isSavingItem = false
            ToastCenter.shared.warning("The item wasn't added. Your draft is still here.")
            return
        }
        let pendingForAdd = Set(household.pendingOps.compactMap { operation -> UUID? in
            guard operation.entityType == .inventoryItem,
                  result.changedItemIDs.contains(operation.entityID),
                  !pendingBefore.contains(operation.id) else { return nil }
            return operation.id
        })
        GroceryUsuals.shared.recordInventoryDefaults(name: name, container: item.containerType, zone: zone,
            sizeAmount: item.sizeAmount, sizeUnit: item.sizeUnit, subZone: item.subZone)
        UsageMetrics.shared.record(.itemAddedManual)
        // Crowd DB — opt-in anonymized report of item facts (fire and forget).
        let rn = name, rc = zone, ru = sizeUnit, rct = item.containerType, rq = Double(quantity)
        Task { await CrowdDB.report(items: [(name: rn, category: rc, unit: ru, container: rct, quantity: rq)]) }
        close()
        ToastCenter.shared.itemAdded("Added \(name) to \(zone) on this device",
                                     pendingOperationIDs: pendingForAdd) {
            let beforeUndo = store.inventoryItems
            guard let undoID = result.undoEntryID,
                  AppUndoJournal.shared.undo(id: undoID),
                  store.inventoryItems != beforeUndo else {
                ToastCenter.shared.warning("This addition couldn't be undone. Your current items were kept.")
                return
            }
        }
    }

    /// Gold "Add to <zone>" button shared by step 1 and step 3.
    private func addButton(enabled: Bool, action: @escaping () -> Void) -> some View {
        let enabled = enabled && !isSavingItem
        return Button(action: action) {
            Text("Add to \(zone)")
                .scaledFont(16, weight: .bold, design: .serif)
                .foregroundStyle(enabled ? Color.stockedWhite : Color.stockedWhite.opacity(0.7))
                .frame(maxWidth: .infinity).padding(.vertical, 16)
                .background(
                    RoundedRectangle(cornerRadius: StockedUI.cornerRadiusXL)
                        .fill(enabled ? Color.stockedGold : Color.stockedGold.opacity(0.4))
                )
        }
        .disabled(!enabled)
        .buttonStyle(.plain)
    }

    // MARK: - Shared components
    private var summaryRow: some View {
        HStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.stockedAccentInk)
            VStack(alignment: .leading, spacing: 1) {
                Text(itemName.isEmpty ? "Item" : itemName)
                    .scaledFont(14, weight: .semibold, design: .serif)
                    .foregroundStyle(session.themeTextColor)
                Text("\(quantity) \(containerType.isEmpty ? "item" : containerType) · \(zone)")
                    .scaledFont(11).foregroundStyle(session.themeSecondaryText)
            }
            Spacer()
        }
        .padding(.horizontal, 20).padding(.vertical, 10)
        .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.3))
    }

    private var previewBadge: some View {
        let preview: String = {
            let amt = Double(sizeAmount)
            let container = containerType.isEmpty ? "item" : containerType
            if showSizeDetails, let a = amt, !sizeAmount.isEmpty, !sizeUnit.isEmpty {
                return "\(quantity) \(container) (\(a.clean) \(sizeUnit) each) of \(itemName)"
            }
            return "\(quantity) \(container) of \(itemName)"
        }()
        return HStack(spacing: 8) {
            Text(preview).scaledFont(13, design: .serif)
                .foregroundStyle(session.themeSecondaryText)
            Spacer()
        }
        .padding(.horizontal, 20)
    }

    private var backButton: some View {
        Button {
            withAnimation { step -= 1 }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "chevron.left").scaledFont(13, weight: .semibold)
                Text("Back").scaledFont(15, weight: .semibold, design: .serif)
            }
            .foregroundStyle(session.themeTextColor)
            .padding(.vertical, 16).padding(.horizontal, 20)
            .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.4))
            .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusXL))
        }.buttonStyle(.plain)
    }

    private func continueButton(enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text("Continue")
                .scaledFont(16, weight: .semibold, design: .serif)
                .foregroundStyle(enabled ? Color.stockedWhite : Color.stockedWhite.opacity(0.7))
                .frame(maxWidth: .infinity).padding(.vertical, 16)
                .background(
                    RoundedRectangle(cornerRadius: StockedUI.cornerRadiusXL)
                        .fill(enabled ? Color.stockedCharcoal : Color.stockedCharcoal.opacity(0.4))
                )
        }
        .disabled(!enabled)
        .buttonStyle(.plain)
        .padding(.horizontal, 20)
    }

    // Computed property to avoid closure capture issue
    private var name: String { GroceryEntryPolicy.draft(itemName)?.name ?? InventoryFormPolicy.normalizedName(itemName) }
    // True once the user has interacted with the name field and left it empty (#9).
    private var showNameError: Bool { nameTouched && name.isEmpty }
}

// MARK: - Ingredient Browser Sheet (accessed via Browse button)
struct IngredientBrowserSheet: View {
    @Environment(AppSession.self) var session
    @Environment(\.dismiss) var dismiss

    var defaultZone: String = "Fridge"
    @State private var searchText      = ""
    @State private var selectedCategory: String? = nil
    @State private var recentlyAdded:  Set<String> = []
    @State private var detailEntry:    IngredientEntry? = nil
    @State private var detailQty:      Int    = 1
    @State private var detailUnit:     String = "items"
    @State private var detailNote:     String = ""
    @State private var detailHasExpiry: Bool  = false
    @State private var detailExpiry:   Date   = Date().addingTimeInterval(7*86400)

    private let kb = StockedKnowledgeBase.shared

    private var filteredItems: [KnowledgeIngredient] {
        let q = searchText.trimmingCharacters(in: .whitespaces)
        if !q.isEmpty {
            return kb.ingredients.filter { $0.name.searchMatches(q) }
        }
        if let cat = selectedCategory {
            return kb.ingredients.filter { $0.category == cat }
                .sorted { $0.name < $1.name }
        }
        return kb.ingredients.sorted { $0.name < $1.name }
    }
    private var categories: [String] {
        Array(Set(kb.ingredients.map(\.category))).sorted()
    }

    var body: some View {
        ZStack {
            session.inventoryCanvas.ignoresSafeArea()
            VStack(spacing: 0) {
                Capsule().fill(Color.stockedCharcoal.opacity(0.2)).frame(width: 40, height: 4).padding(.top, 12)
                InventoryEditorialHeading(title: "Find an ingredient", subtitle: "Everyday essentials for your shelves.", artwork: 3)
                    .padding(.horizontal, 20)
                HStack {
                    Text("Browse Ingredients")
                        .scaledFont(22, weight: .bold, design: .serif).foregroundStyle(session.themeTextColor)
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill").scaledFont(22)
                            .foregroundStyle(session.themeSecondaryText)
                            .frame(width: 44, height: 44)
                    }.buttonStyle(.plain).accessibilityLabel("Close ingredient browser")
                }.padding(.horizontal, 20).padding(.top, 12).padding(.bottom, 16)

                HStack(spacing: 8) {
                    Image(systemName: "magnifyingglass").foregroundStyle(session.themeTextColor.opacity(0.4))
                    FoodPredictiveTextField(placeholder: "Search ingredients…", text: $searchText, onCommit: {})
                    .textFieldStyle(.plain)
                        .scaledFont(15).foregroundStyle(session.themeTextColor)
                    if !searchText.isEmpty {
                        Button { searchText = "" } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(session.themeSecondaryText).frame(width: 44, height: 44)
                        }.buttonStyle(.plain).accessibilityLabel("Clear ingredient search")
                    }
                }.padding(12).background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.4)).clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
                 .padding(.horizontal, 20).padding(.bottom, 12)

                if searchText.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(categories, id: \.self) { cat in
                                Button {
                                    selectedCategory = selectedCategory == cat ? nil : cat
                                } label: {
                                    Text(cat)
                                        .font(.stockedSystem(size: 12, weight: selectedCategory == cat ? .bold : .medium))
                                        .foregroundStyle(selectedCategory == cat ? Color.stockedWhite : session.themeTextColor)
                                        .padding(.horizontal, 12).padding(.vertical, 10)
                                        .frame(minHeight: 44)
                                        .background(selectedCategory == cat ? Color.stockedCharcoal : session.themeCardColor)
                                        .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusLg))
                                }.buttonStyle(.plain)
                                .accessibilityAddTraits(selectedCategory == cat ? [.isSelected] : [])
                            }
                        }
                        .stockedScrollTargetLayout().padding(.horizontal, 20).padding(.bottom, 12)
                    }
                    .stockedHorizontalSnap()
                }

                let matches = filteredItems
                Text("\(matches.count) ingredient\(matches.count == 1 ? "" : "s")")
                    .font(.stocked(.caption)).foregroundStyle(session.themeSecondaryText)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20).padding(.bottom, 8)
                if matches.isEmpty {
                    VStack(spacing: 12) {
                        Text("No ingredients found")
                            .font(.stockedSerif(21, weight: .semibold, relativeTo: .title2))
                        Text("Try another name or clear your filters to browse the catalogue.")
                            .font(.stocked(.subheadline)).foregroundStyle(session.themeSecondaryText)
                            .multilineTextAlignment(.center)
                        Button("Clear filters") { searchText = ""; selectedCategory = nil }
                            .foregroundStyle(session.inventoryGold).frame(minHeight: 44)
                    }
                    .padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                List {
                    ForEach(matches) { ki in
                        browserRow(ki.asIngredientEntry)
                    }
                }.listStyle(.plain).scrollContentBackground(.hidden)
                .scrollDismissesKeyboard(.interactively)
                }
            }
        }
        .stockedPresentationSurface(width: .form, canvasColor: session.inventoryCanvas)
        .stockedSheet(item: $detailEntry) { entry in
            ItemDetailPopup(
                entry: entry, qty: $detailQty, unit: $detailUnit,
                note: $detailNote, hasExpiry: $detailHasExpiry, expiry: $detailExpiry,
                onAdd: { qty, unit, note, hasExp, expDate in
                    let zone = defaultZone
                    var item = LocalInventoryItem(name: entry.name, level: 1.0, zone: zone,
                                                   quantity: qty, containerType: unit)
                    item.expirationDate = hasExp ? expDate : nil
                    item.storePurchasedAt = session.preferredStore
                    if let topBrand = BrandDatabase.brands(for: entry.name).first {
                        item.brand = topBrand.brand; item.nutrition = topBrand.nutrition.toFacts()
                    }
                    let proposal = InventoryProposalBatch.reviewableAdd(
                        item: item,
                        origin: .manual,
                        sourceID: "catalog-manual-add",
                        badge: .userAdded,
                        reason: "Added from the item catalog"
                    )
                    session.guestStore.applyProposalBatch(
                        InventoryProposalBatch(
                            origin: .manual,
                            title: "Add \(entry.name)",
                            changes: [proposal],
                            mergePolicy: .storeCompatible
                        ),
                        brandPreferences: session.guestStore.cookingProfile.brandPreferences,
                        retailerID: GroceryKnowledgeBase.retailer(matching: session.preferredStore)?.id
                    )
                    session.guestStore.recordItemAdded(name: entry.name, zone: zone,
                                                       unit: unit, brand: item.brand ?? "")
                    recentlyAdded.insert(entry.name)
                    Task {
                        try? await Task.sleep(nanoseconds: 1400000000)
                        recentlyAdded.remove(entry.name)
                    }
                    detailEntry = nil
                }
            ).environment(session)
        }
    }

    private func browserRow(_ entry: IngredientEntry) -> some View {
        HStack(spacing: 14) {
            Text(itemIcon(for: entry)).scaledFont(26).frame(width: 36)
            VStack(alignment: .leading, spacing: 10) {
                Text(entry.name).scaledFont(15, weight: .semibold).foregroundStyle(session.themeTextColor)
                Text(entry.category).scaledFont(11).foregroundStyle(session.themeSecondaryText)
            }
            Spacer()
            if recentlyAdded.contains(entry.name) {
                Label("Added!", systemImage: "checkmark.circle.fill")
                    .scaledFont(11, weight: .bold).foregroundStyle(Color.stockedSuccessInk)
            } else {
                Button {
                    detailEntry = entry; detailQty = 1
                    detailUnit = defaultUnit(for: entry); detailNote = ""
                    detailHasExpiry = false
                    detailExpiry = Date().addingTimeInterval(7*86400)
                } label: {
                    Image(systemName: "plus.circle.fill").scaledFont(22).foregroundStyle(session.inventoryGold)
                        .frame(width: 44, height: 44)
                }.buttonStyle(.plain).accessibilityLabel("Add \(entry.name)")
            }
        }
        .padding(.vertical, 10)
        .listRowBackground(Color.clear)
    }

    private func itemIcon(for entry: IngredientEntry) -> String {
        // reuse same logic
        switch entry.category {
        case "Meats","Poultry": return "🥩"
        case "Seafood": return "🐟"
        case "Dairy": return "🥛"
        case "Produce": return "🥦"
        case "Bakery": return "🍞"
        case "Beverages": return "🧃"
        case "Snacks": return "🍪"
        case "Condiments": return "🫙"
        case "Freezer": return "🧊"
        default: return entry.emoji
        }
    }

    private func defaultUnit(for entry: IngredientEntry) -> String {
        switch entry.category {
        case "Meats","Poultry","Seafood": return "lb"
        case "Produce": return "g"
        case "Beverages": return "bottle"
        case "Dairy": return "carton"
        case "Bakery": return "loaf"
        default: return "item"
        }
    }
}

struct ExpiryDateRow: View {
    @Environment(AppSession.self) var session
    @Environment(\.stockedMotion) private var motion
    @Binding var hasExpiry:  Bool
    @Binding var expiryDate: Date
    @State private var mode: ExpiryMode = .useBy

    enum ExpiryMode: String, CaseIterable {
        case useBy     = "Use By"
        case expiresOn = "Expires On"
    }

    var body: some View {
        VStack(spacing: 10) {
            // Toggle row
            HStack(spacing: 0) {
                ForEach(ExpiryMode.allCases, id: \.self) { m in
                    Button {
                        motion.animate(.selection, intent: .spatial) {
                            mode = m
                            if !hasExpiry { hasExpiry = false }
                        }
                    } label: {
                        Text(m.rawValue)
                            .scaledFont(13, weight: .semibold)
                            .foregroundStyle(mode == m ? Color.stockedWhite : session.themeSecondaryText)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 12)
                            .background(mode == m ? Color.stockedGold : Color.clear)
                            .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusSm))
                    }.buttonStyle(.plain)
                }
            }
            .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.3))
            .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusSm))

            // Date picker row
            HStack(spacing: 12) {
                Image(systemName: "calendar")
                    .scaledFont(15)
                    .foregroundStyle(Color.stockedAccentInk)
                    .frame(width: 22)
                Text(mode.rawValue)
                    .scaledFont(14)
                    .foregroundStyle(session.themeTextColor)
                Spacer()
                if hasExpiry {
                    Button {
                        motion.animate(.selection, intent: .spatial) { hasExpiry = false }
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .scaledFont(15)
                            .foregroundStyle(session.themeTextColor.opacity(0.7))
                    }.buttonStyle(.plain)
                } else {
                    Text("Optional")
                        .scaledFont(11)
                        .foregroundStyle(session.themeTextColor.opacity(0.7))
                }
                DatePicker("", selection: Binding(get: { expiryDate }, set: { date in
                    expiryDate = date
                    hasExpiry = true
                }), in: Date()..., displayedComponents: .date)
                    .datePickerStyle(.compact)
                    .tint(Color.stockedGold)
                    .labelsHidden()
            }
        }
    }
}

// MARK: - Item Detail Popup (shown when tapping + on any ingredient)
struct ItemDetailPopup: View {
    @Environment(AppSession.self) var session
    @Environment(\.stockedMotion) private var motion
    let entry:       IngredientEntry
    @Binding var qty:          Int
    @Binding var unit:         String      // containerType
    @Binding var note:         String
    @Binding var hasExpiry:    Bool
    @Binding var expiry:       Date
    let onAdd: (Int, String, String, Bool, Date) -> Void
    @Environment(\.dismiss) var dismiss

    // Size details
    @State private var sizeAmountInput: String = ""
    @State private var sizeUnit: String = "oz"
    @State private var showSizeDetails = false

    var previewText: String {
        let amt = Double(sizeAmountInput)
        if showSizeDetails, let a = amt, !sizeAmountInput.isEmpty {
            return "\(qty) \(unit) (\(a.clean) \(sizeUnit) each) of \(entry.name)"
        }
        return "\(qty) \(unit) of \(entry.name)"
    }

    var body: some View {
        ZStack {
            session.inventoryCanvas.ignoresSafeArea()
            VStack(spacing: 0) {
                // Handle
                Capsule().fill(Color.stockedCharcoal.opacity(0.2))
                    .frame(width: 40, height: 4).padding(.top, 12)

                // Header
                HStack {
                    Text(entry.emoji).scaledFont(28)
                    VStack(alignment: .leading, spacing: 10) {
                        Text(entry.name)
                            .scaledFont(20, weight: .bold, design: .serif)
                            .foregroundStyle(session.themeTextColor)
                        Text(entry.category)
                            .scaledFont(12)
                            .foregroundStyle(session.themeSecondaryText)
                    }
                    Spacer()
                    Button { dismiss() } label: {
                        Image(systemName: "xmark.circle.fill")
                            .scaledFont(22)
                            .foregroundStyle(session.themeTextColor.opacity(0.2))
                    }.buttonStyle(.plain)
                }
                .padding(.horizontal, 20).padding(.top, 16).padding(.bottom, 20)

                ScrollView(showsIndicators: false) {
                    VStack(spacing: 20) {

                        // ── QUANTITY ──────────────────────────────────────────
                        quantitySection

                        Divider().padding(.horizontal, 20)

                        // ── SIZE DETAILS (optional) ───────────────────────────
                        sizeDetailsSection

                        // ── LIVE PREVIEW ──────────────────────────────────────
                        HStack {
                            Image(systemName: "eye")
                                .scaledFont(11).foregroundStyle(Color.stockedAccentInk)
                            Text(previewText)
                                .scaledFont(13, design: .serif)
                                .foregroundStyle(session.themeSecondaryText)
                            Spacer()
                        }
                        .padding(.horizontal, 20)
                        .animation(StockedMotion.ui(.selection, intent: .opacity), value: previewText)

                        Divider().padding(.horizontal, 20)

                        // ── EXPIRY ────────────────────────────────────────────
                        VStack(alignment: .leading, spacing: 8) {
                            Text("EXPIRY DATE")
                                .scaledFont(10, weight: .bold).tracking(1)
                                .foregroundStyle(session.themeSecondaryText)
                            ExpiryDateRow(hasExpiry: $hasExpiry, expiryDate: $expiry)
                        }.padding(.horizontal, 20)

                        // ── ADD BUTTON ────────────────────────────────────────
                        Button {
                            onAdd(qty, unit, note, hasExpiry, expiry)
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "plus.circle.fill")
                                Text(previewText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .scaledFont(15, weight: .semibold, design: .serif)
                            .foregroundStyle(Color.stockedWhite)
                            .frame(maxWidth: .infinity).padding(.vertical, 16)
                            .background(session.themeButtonColor).clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusXL))
                        }
                        .padding(.horizontal, 20).padding(.bottom, 32)
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.hidden)
        .stockedPresentationSurface(width: .form, canvasColor: session.inventoryCanvas)
        .dismissKeyboardOnTap()
        .keyboardDoneToolbar()
    }

    @ViewBuilder private var quantitySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("QUANTITY")
                .scaledFont(10, weight: .bold).tracking(1)
                .foregroundStyle(session.themeSecondaryText)

            HStack(spacing: 14) {
                // Stepper
                HStack(spacing: 0) {
                    Button {
                        motion.animate(.selection, intent: .spatial) { qty = max(1, qty - 1) }
                    } label: {
                        Image(systemName: "minus")
                            .scaledFont(16, weight: .semibold)
                            .foregroundStyle(session.themeTextColor)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain)

                    Text("\(qty)")
                        .scaledFont(22, weight: .bold, design: .serif)
                        .foregroundStyle(Color.stockedAccentInk).frame(minWidth: 40)

                    Button {
                        motion.animate(.selection, intent: .spatial) { qty += 1 }
                    } label: {
                        Image(systemName: "plus")
                            .scaledFont(16, weight: .semibold)
                            .foregroundStyle(session.themeTextColor)
                            .frame(width: 44, height: 44).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
                .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.4)).clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))

                // Container Type
                Menu {
                    ForEach(ContainerType.all, id: \.self) { c in
                        Button(c) { unit = c }
                    }
                } label: {
                    HStack(spacing: 6) {
                        Text(unit)
                            .scaledFont(15, weight: .semibold)
                            .foregroundStyle(session.themeTextColor)
                        Image(systemName: "chevron.up.chevron.down")
                            .scaledFont(11)
                            .foregroundStyle(session.themeTextColor.opacity(0.7))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.4)).clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
                }
                Spacer()
            }
        }
        .padding(.horizontal, 20)
    }

    @ViewBuilder private var sizeDetailsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                motion.animate(.standard, intent: .spatial) { showSizeDetails.toggle() }
            } label: {
                HStack {
                    Text("SIZE DETAILS")
                        .scaledFont(10, weight: .bold).tracking(1)
                        .foregroundStyle(session.themeSecondaryText)
                    Text("optional")
                        .scaledFont(10)
                        .foregroundStyle(Color.stockedAccentInk)
                    Spacer()
                    Image(systemName: showSizeDetails ? "chevron.up" : "chevron.down")
                        .scaledFont(11)
                        .foregroundStyle(session.themeTextColor.opacity(0.7))
                }
            }.buttonStyle(.plain)

            if showSizeDetails {
                HStack(spacing: 12) {
                    // Amount per container
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Amount per \(unit)")
                            .scaledFont(11)
                            .foregroundStyle(session.themeSecondaryText)
                        TextField("e.g. 24", text: $sizeAmountInput)
                        .foregroundStyle(session.isDarkMode ? Color.stockedWhite : Color.stockedCharcoal)
                            .scaledFont(15, weight: .semibold)
                            .foregroundStyle(session.isDarkMode ? Color.stockedWhite : Color.stockedCharcoal)
                            .keyboardType(.decimalPad)
                            .padding(10)
                            .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.4))
                            .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusSm))
                    }

                    // Measurement unit
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Unit")
                            .scaledFont(11)
                            .foregroundStyle(session.themeSecondaryText)
                        Menu {
                            ForEach(MeasurementUnit.all, id: \.self) { u in
                                Button(u) { sizeUnit = u }
                            }
                        } label: {
                            HStack(spacing: 6) {
                                Text(sizeUnit)
                                    .scaledFont(15, weight: .semibold)
                                    .foregroundStyle(session.themeTextColor)
                                Image(systemName: "chevron.up.chevron.down")
                                    .scaledFont(10)
                                    .foregroundStyle(session.themeTextColor.opacity(0.7))
                            }
                            .padding(10)
                            .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.4))
                            .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusSm))
                        }
                    }
                }
                .transition(.opacity.combined(with: .stockedMove(edge: .top)))
            }
        }
        .padding(.horizontal, 20)
    }
}

// MARK: - Photo Picker wrapper (PHPicker)
struct ItemPhotoPicker: UIViewControllerRepresentable {
    @Binding var imageData: Data?
    @Environment(\.dismiss) var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    class Coordinator: NSObject, PHPickerViewControllerDelegate {
        nonisolated deinit {}
        let parent: ItemPhotoPicker
        init(_ parent: ItemPhotoPicker) { self.parent = parent }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            parent.dismiss()
            guard let provider = results.first?.itemProvider,
                  provider.canLoadObject(ofClass: UIImage.self) else { return }
            provider.loadObject(ofClass: UIImage.self) { image, _ in
                // Compress here (off-main) so only Sendable `Data` — never the non-Sendable
                // UIImage — crosses into the @MainActor task.
                let data = (image as? UIImage)?.jpegData(compressionQuality: 0.8).map { StoredPhoto.prepared($0) }
                Task { @MainActor in self.parent.imageData = data }
            }
        }
    }
}

// MARK: - Ingredient Pairings Sheet
struct IngredientPairingsSheet: View {
    @Environment(AppSession.self) var session
    let itemName: String

    // Populated on appear from the prebuilt cooccurrence DB (RecipeStore), with the
    // curated fallback applied inside IngredientCooccurrence. Held in state so the
    // async warm-up can refresh the list once data-derived pairings load.
    @State private var pairList: [(name: String, inStock: Bool)] = []

    private func loadPairings() async {
        // Pull data-derived pairings from SQLite into the session cache first…
        await IngredientCooccurrence.shared.warm(for: itemName)
        // …then read the now-warmed (or curated-fallback) list synchronously.
        var pairs = IngredientCooccurrence.shared.pairings(for: itemName, limit: 10)
        // Crowd DB — blend community pairings in after local data (dedup, cap 12). Read-only
        // and anonymous; works whether or not the user opted into reporting.
        let crowd = await CrowdDB.pairings(name: itemName).map(\.0)
        for c in crowd where !pairs.contains(where: { $0.caseInsensitiveCompare(c) == .orderedSame }) {
            pairs.append(c.capitalized)
            if pairs.count >= 12 { break }
        }
        let pantry = Set(session.guestStore.inventoryItems.map { $0.name.lowercased() })
        pairList = pairs.map { (name: $0, inStock: pantry.contains($0.lowercased())) }
    }

    var body: some View {
        ZStack {
            session.themeBgColor.ignoresSafeArea()
            VStack(spacing: 0) {
                Capsule().fill(Color.stockedCharcoal.opacity(0.2))
                    .frame(width: 40, height: 4).padding(.top, 12).padding(.bottom, 16)
                Text("Pairs well with \(itemName)")
                    .scaledFont(18, weight: .bold, design: .serif)
                    .foregroundStyle(session.themeTextColor)
                    .padding(.bottom, 20)

                if pairList.isEmpty {
                    Text("No pairing data for this item yet.")
                        .scaledFont(14)
                        .foregroundStyle(session.themeSecondaryText)
                        .padding(.top, 40)
                } else {
                    ScrollView(showsIndicators: false) {
                        VStack(spacing: 10) {
                            ForEach(pairList.sorted { $0.inStock && !$1.inStock }, id: \.name) { pair in
                                HStack(spacing: 14) {
                                    Image(systemName: pair.inStock ? "checkmark.circle.fill" : "circle.dashed")
                                        .scaledFont(20)
                                        .foregroundStyle(pair.inStock ? Color.stockedAccentInk : session.themeTextColor.opacity(0.7))
                                    Text(pair.name)
                                        .scaledFont(15, design: .serif)
                                        .foregroundStyle(session.themeTextColor)
                                    Spacer()
                                    if pair.inStock {
                                        Text("In stock")
                                            .scaledFont(11, weight: .semibold)
                                            .foregroundStyle(Color.stockedAccentInk)
                                    }
                                }
                                .padding(14)
                                .background(session.isDarkMode ? Color.darkSurface : Color.stockedWhite.opacity(0.35))
                                .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
                            }
                        }
                        .padding(.horizontal, 20).padding(.bottom, 40)
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .task { await loadPairings() }
    }
}

#Preview { InventoryView().environment(AppSession()) }
