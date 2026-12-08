// InventoryView.swift — Database-powered add, expiration, full-cell tappable rows
import SwiftUI
import Combine
import PhotosUI
import os

/// Width policy shared by iPad inventory browsing and its item inspector.
struct StockedInventoryWidthPolicy {
    let isPad: Bool
    let width: CGFloat
    let accessibilityText: Bool

    static let dividerWidth: CGFloat = 14
    var allowsInspector: Bool { isPad && width >= 880 && !accessibilityText }

    func columns(inspecting: Bool) -> Int {
        isPad && width >= 760 && !accessibilityText && !inspecting ? 2 : 1
    }

    func listWidth(fraction: CGFloat) -> CGFloat {
        let usable = width - Self.dividerWidth
        return max(320, min(usable * fraction, usable - 360))
    }
}

// The list can use a smaller or larger share of its current window. The editor
// always keeps enough width for its labels and fields.
enum SplitPreset: String, CaseIterable {
    case narrowList   // small list, large editor
    case even         // balanced
    case wideList     // large list, small editor

    var listFraction: CGFloat {
        switch self {
        case .narrowList: return 1.0 / 3.0
        case .even:       return 0.5
        case .wideList:   return 2.0 / 3.0
        }
    }
    var label: String {
        switch self {
        case .narrowList: return "List ⅓"
        case .even:       return "Even"
        case .wideList:   return "List ⅔"
        }
    }

    private static let key = "inventorySplitPreset"
    static func load() -> SplitPreset {
        SplitPreset(rawValue: UserDefaults.standard.string(forKey: key) ?? "") ?? .wideList
    }
    func save() { UserDefaults.standard.set(rawValue, forKey: SplitPreset.key) }
}

// One enum drives a SINGLE .sheet(item:) — stacking multiple .sheet(isPresented:)
// modifiers on one view is unreliable in SwiftUI (only one fires), which is why the
// Add Item button and drag-to-plan sheet were dead.
enum InventorySheet: Identifiable {
    case add
    case barcode
    case receipt
    case cookLater(CookLaterContext)
    var id: String {
        switch self {
        case .add: return "add"
        case .barcode: return "barcode"
        case .receipt: return "receipt"
        case .cookLater(let context): return "cook-later-\(context.id.uuidString)"
        }
    }
}

struct InventoryView: View {
    init(initialZone: String = "Fridge") {
        _selectedZone = State(initialValue: initialZone)
    }
    @Environment(AppSession.self) var session
    @Environment(\.stockedLayout) private var layoutMetrics
    @Environment(\.stockedMotion) private var motion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @FocusState private var inventorySearchFocused: Bool
    @State private var selectedZone   = "Fridge"
    @State private var expandedSubs:   Set<String> = []
    @State private var preEditExpanded: Set<String> = []   // restore on exiting edit mode
    @State private var buildToast: String? = nil           // drag-to-build confirmation
    @State private var detailItemID: UUID? = nil           // iPad master-detail selection
    // #17 — item opened from an expiry-reminder deep link (works on iPhone + iPad).
    @State private var deepLinkItem: LocalInventoryItem? = nil
    // Split-view master (list) width is chosen from presets, not dragged.
    @State private var splitPreset: SplitPreset = SplitPreset.load()
    private var splitListWidth: CGFloat { inventoryLayout.listWidth(fraction: splitPreset.listFraction) }
    @State private var activeSheet:    InventorySheet? = nil
    @State private var editMode       = false
    @State private var selectedIDs:    Set<UUID> = []
    @State private var showZonePicker  = false
    @State private var showSearchField = false   // #245 — header magnifier toggles the field
    @State private var showAllRows     = false   // #245 — "View All <zone> Items" footer
    @State private var listHasScrolled = false
    let zones = ["All","Fridge","Freezer","Pantry","Staples"]

    // #235 mockup — per-zone chip icon.
    private func zoneIcon(_ zone: String) -> String {
        switch zone {
        case "All":     return "square.grid.2x2"
        case "Fridge":  return "refrigerator"
        case "Pantry":  return "cabinet"
        case "Freezer": return "snowflake"
        case "Staples": return "star"
        default:        return "archivebox"
        }
    }

    /// Memoised filtered/sorted list. The body reads `items` several times per render and
    /// re-renders on every keystroke and scroll-collapse toggle; recompute only when the
    /// inventory, zone, sort or search actually changed.
    @State private var itemsCache = InventoryListCache()

    var items: [LocalInventoryItem] {
        let key = InventoryListCache.Key(revision: session.guestStore.inventoryRevision, zone: selectedZone,
                                         sort: invSort.rawValue,
                                         query: invSearch.trimmingCharacters(in: .whitespaces))
        if let cached = itemsCache.value(for: key) { return cached }
        let result = computeItems(query: key.query)
        itemsCache.store(result, for: key)
        return result
    }

    private func computeItems(query q: String) -> [LocalInventoryItem] {
        let all = session.guestStore.inventoryItems
        var filtered = selectedZone == "All" ? all : all.filter { $0.zone == selectedZone }
        // #16/#9 — accent- and case-insensitive search across name + brand + category.
        if !q.isEmpty {
            filtered = filtered.filter {
                SearchNormalization.discoveryMatches([$0.name, $0.brand ?? "", $0.customCategory ?? "",
                    $0.zone, $0.subZone ?? ""], query: q)
            }
        }
        // #5/#6 — sort by the chosen mode (default = use-first / soonest expiry).
        switch invSort {
        case .useFirst:
            // Compute each item's days-to-expiry once (a Calendar lookup) instead of per comparison.
            return filtered.map { ($0, $0.daysUntilExpiry ?? 999) }
                .sorted { $0.1 < $1.1 }
                .map(\.0)
        case .name:      return filtered.sorted { $0.name.lowercased() < $1.name.lowercased() }
        case .quantity:  return filtered.sorted { $0.quantity > $1.quantity }
        case .lowFirst:  return filtered.sorted { $0.effectiveLevel < $1.effectiveLevel }
        case .recent:    return filtered.sorted { ($0.purchaseDate ?? .distantPast) > ($1.purchaseDate ?? .distantPast) }
        case .needsCheck:
            // Stale items first (most overdue at top), then everything else by expiry.
            return filtered.map { ($0, GuestDataStore.staleness(of: $0) ?? -1) }
                .sorted { $0.1 > $1.1 }
                .map(\.0)
        }
    }

    enum InvSort: String, CaseIterable {
        case useFirst = "Use first"
        case name     = "Name"
        case quantity = "Quantity"
        case lowFirst = "Low first"
        case recent   = "Recent"
        case needsCheck = "Needs check"   // #A3 — stalest (least recently confirmed) first
    }
    @State private var invSort: InvSort = .useFirst   // #5
    @State private var invSearch: String = ""          // #16
    var startWithSearch: Bool = false                  // #246 — hub magnifier opens list with search live
    @State private var inventoryShareCSV: String? = nil // #20 share payload

    private var inventoryLayout: StockedInventoryWidthPolicy {
        StockedInventoryWidthPolicy(isPad: UIDevice.current.userInterfaceIdiom == .pad,
                                    width: layoutMetrics.contentWidth,
                                    accessibilityText: dynamicTypeSize.isAccessibilitySize)
    }

    private var splitActive: Bool { inventoryLayout.allowsInspector }

    // Keep the whole canvas for browsing until an item is selected on a wide iPad.
    private var showDetailPane: Bool { splitActive && detailItemID != nil }
    // A selected editor remains the same view on resize. In a narrow window it
    // takes over the canvas, so an in-progress edit isn't discarded.
    private var editorTakesCanvas: Bool { detailItemID != nil && !splitActive }
    private var workspaceLayout: AnyLayout {
        editorTakesCanvas
            ? AnyLayout(VStackLayout(spacing: 0))
            : AnyLayout(HStackLayout(spacing: 0))
    }

    var body: some View {
        StockedShell(showBack: true, scrollDisabled: true,
                     trailingIcon: editorTakesCanvas ? nil : "magnifyingglass", trailingLabel: "Search",
                     onTrailing: {
                         motion.animate(.selection, intent: .spatial) {
                             showSearchField.toggle()
                             if !showSearchField { invSearch = "" }
                         }
                         inventorySearchFocused = showSearchField
                     },
                     trailingMenu: editorTakesCanvas ? nil : AnyView(headerSortMenu),
                     canvasColor: session.inventoryCanvas) {
            workspaceLayout {
            if !editorTakesCanvas {
            VStack(alignment: .leading, spacing: 0) {

                if !listHasScrolled {
                InventoryEditorialHeading(title: selectedZone == "All" ? "Your inventory" : selectedZone,
                    subtitle: "Browse, organize, and keep good food in reach.",
                    artwork: selectedZone == "Freezer" ? 6 : selectedZone == "Pantry" ? 7 : 1,
                    artworkLeading: selectedZone == "Freezer" || selectedZone == "Pantry")
                    .padding(.horizontal, 24)

                // ── Combined expiry + drag-to-plan strip ─────────────
                WeeklyPlanStrip(
                    onDrop: { itemName, dayIndex in
                        activeSheet = .cookLater(.inventory(
                            name: itemName,
                            day: dayIndex,
                            servings: max(1, session.guestStore.cookingProfile.householdSize)
                        ))
                    },
                    onTap: { dayIndex in
                        activeSheet = .cookLater(.direct(day: dayIndex, source: .inventory))
                    }
                )
                .padding(.horizontal, 20).padding(.bottom, 8)

                // Bulk action bar — shown when items are selected
                batchActionBar

                // Scanner buttons row
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        scannerActions
                        Spacer(minLength: 0)
                        inventoryEditButton
                    }
                    VStack(spacing: 10) {
                        scannerActions
                        inventoryEditButton.frame(maxWidth: .infinity, alignment: .trailing)
                    }
                }
                .padding(.horizontal, 24).padding(.bottom, 16)

                // Compact segmented-style filters give way to a native menu when
                // accessibility text needs the full width for the chosen zone.
                if dynamicTypeSize.isAccessibilitySize {
                    Picker("Storage zone", selection: $selectedZone) {
                        ForEach(zones, id: \.self) { zone in
                            Label(zone, systemImage: zoneIcon(zone)).tag(zone)
                        }
                    }
                    .pickerStyle(.menu)
                    .tint(session.themeContrastAccent)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .padding(.horizontal, 24).padding(.bottom, 14)
                } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(zones, id: \.self) { z in
                            let isSel = selectedZone == z
                            Button { motion.animate(.selection, intent: .spatial) { selectedZone = z } } label: {
                                Label(z, systemImage: zoneIcon(z))
                                    .font(.stockedSerif(14, weight: .semibold, relativeTo: .subheadline))
                                    .foregroundStyle(isSel
                                        ? (session.isDarkMode ? Color.stockedCharcoal : .stockedWhite)
                                        : session.themeTextColor)
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: 44)
                                    .background(isSel ? session.inventoryGold : session.themeCardColor,
                                                in: RoundedRectangle(cornerRadius: 12))
                                    .overlay(RoundedRectangle(cornerRadius: 12)
                                        .stroke(session.inventoryGold.opacity(isSel ? 0.5 : 0.22), lineWidth: 0.7))
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSel ? [.isSelected] : [])
                            .accessibilityLabel("\(z) inventory")
                        }
                    }
                    .stockedScrollTargetLayout().padding(.horizontal, 24)
                }
                .stockedHorizontalSnap()
                    .padding(.bottom, 14)
                }

                // ── Zone title + Sort pill (#245 exact) ──────────────────
                HStack(alignment: .bottom) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(selectedZone)
                            .scaledFont(24, weight: .bold, design: .serif)
                            .foregroundStyle(session.themeTextColor)
                        Text("\(items.count) item\(items.count == 1 ? "" : "s")")
                            .scaledFont(13)
                            .foregroundStyle(session.themeSecondaryText)
                    }
                    Spacer()
                    Menu { sortMenuActions } label: {
                        HStack(spacing: 5) {
                            Text("Sort: \(invSort.rawValue)")
                                .scaledFont(12, weight: .semibold)
                            Image(systemName: "chevron.down")
                                .scaledFont(9, weight: .semibold)
                        }
                        .foregroundStyle(session.themeTextColor.opacity(0.75))
                        .padding(.horizontal, 12).padding(.vertical, 8)
                        .background(session.themeCardColor)
                        .clipShape(Capsule())
                    }
                }
                .padding(.horizontal, 24).padding(.bottom, 10)
                .onChange(of: selectedZone) { _, _ in showAllRows = false }
                }

                // ── Search field — hidden until the header magnifier (#245) ──
                if showSearchField { inlineSearchField }

                // ── SCROLLABLE LIST ──────────────────────────────────────
                inventoryListScroll
            }
            .frame(width: showDetailPane ? splitListWidth : nil)
            .frame(maxWidth: showDetailPane ? splitListWidth : .infinity)
            }

            detailPane
            }
        }
        .onChange(of: invSort) { _, newValue in
            // #246 — keep the hub's sort dialog and this list in agreement.
            UserDefaults.standard.set(newValue.rawValue, forKey: DBKey.invSort.rawValue)
        }
        .onAppear {
            // #246 — pick up a sort chosen on the hub before this list was pushed.
            if let saved = UserDefaults.standard.string(forKey: DBKey.invSort.rawValue),
               let mode = InvSort(rawValue: saved) {
                invSort = mode
            }
            if startWithSearch { showSearchField = true }
        }
        .overlay(alignment: .bottom) {
            if let toast = buildToast {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.stockedSuccessInk)
                    Text(toast).scaledFont(13, weight: .semibold).foregroundStyle(.white)
                }
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(Color.stockedCharcoal).clipShape(Capsule())
                .shadow(color: .black.opacity(0.25), radius: 10, y: 4)
                .padding(.bottom, 130)
                .transition(.stockedMove(edge: .bottom).combined(with: .opacity))
            }
        }
        .onAppear {
            // Keep expiry reminders in sync with current inventory (#9).
            DailyBriefNotificationManager.shared.rescheduleExpiryIfNeeded(store: session.guestStore)
            // The morning brief carries counts too; refresh it with the current kitchen.
            DailyBriefNotificationManager.shared.rescheduleIfNeeded(store: session.guestStore)
            // Keep the "use it up" cook suggestion in sync too (#13).
            DailyBriefNotificationManager.shared.scheduleCookSuggestionIfEnabled(store: session.guestStore)
        }
        .stockedSheet(item: $activeSheet) { sheet in
            switch sheet {
            case .add:
                AddItemSheet(defaultZone: selectedZone == "All" ? "Fridge" : selectedZone).environment(session)
            case .barcode:
                BarcodeScannerView { _, _ in }.environment(session)
            case .receipt:
                ReceiptScannerView().environment(session)
            case .cookLater(let context):
                NavigationStack {
                    CookLaterWorkspaceView(context: context)
                        .environment(session)
                }
            }
        }
        .stockedSheet(isPresented: Binding(get: { inventoryShareCSV != nil },
                                    set: { if !$0 { inventoryShareCSV = nil } })) {
            // #20 — write CSV to a temp file and present the system share sheet.
            if let csv = inventoryShareCSV {
                ShareSheet(items: [Self.writeInventoryCSV(csv)])
            }
        }
        // #17 — open the exact item when an expiry reminder is tapped. On iPad it also
        // selects the split-pane detail; everywhere it presents the editor sheet.
        .onReceive(NotificationCenter.default.publisher(for: .stockedOpenInventoryItem)) { note in
            guard let idStr = note.object as? String, let uuid = UUID(uuidString: idStr) else { return }
            if let match = session.guestStore.inventoryItems.first(where: { $0.id == uuid }) {
                if splitActive { selectForInspector(uuid) }
                else { deepLinkItem = match }
            }
        }
        .stockedSheet(item: $deepLinkItem) { item in
            NavigationStack { EditItemSheet(item: item).environment(session) }
        }
    }

    // Writes the CSV to a temp file for the share sheet, logging if the write fails
    // instead of silently handing back a URL to a missing file (#10).
    private static func writeInventoryCSV(_ csv: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Stocked-Inventory.csv")
        do {
            if let data = csv.data(using: .utf8) { try data.write(to: url, options: .atomic) }
        } catch {
            Log.app.error("CSV export: write failed: \(error.localizedDescription, privacy: .public)")
        }
        return url
    }

    // MARK: - Quick Add
    // Create an inventory item from just a typed name. Zone is inferred via ZoneClassifier,
    // a sensible default expiry is applied by zone, and duplicates bump quantity instead of
    // creating a second row. One line replaces the 3-step sheet for the common case.
    // Shared category accordion builder used by both the iPad two-column layout and the
    // iPhone single-column layout, so the disclosure logic lives in one place.
    // Single exit path for edit mode: clears selection and restores the categories
    // to whatever was expanded before editing (so auto-expanded ones re-collapse).
    private func exitEditMode() {
        selectedIDs.removeAll()
        editMode = false
        motion.animate(.selection, intent: .spatial) { expandedSubs = preEditExpanded }
        HapticManager.success()
    }

    // Drag-to-build: dropping an inventory item on a day adds it to that day's
    // "building" meal (creating one if needed), so multiple drops accumulate into a
    // single recipe-in-progress rather than separate one-ingredient meals.
    private func addToBuildingMeal(itemName: String, dayIndex: Int) {
        let name = itemName.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty else { return }
        var meals = session.guestStore.plannedMeals
        if let idx = meals.firstIndex(where: { $0.dayIndex == dayIndex && $0.isBuilding }) {
            // Append to the existing building meal (avoid duplicate ingredient).
            if !meals[idx].ingredients.contains(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                meals[idx].ingredients.append(name)
            }
            buildToast = "Added \(name.displayNormalized) — \(meals[idx].ingredients.count) items"
        } else {
            // Start a new building meal for this day.
            let meal = PlannedMeal(
                dayIndex:    dayIndex,
                title:       "New Recipe",
                servings:    session.guestStore.cookingProfile.householdSize > 0 ? session.guestStore.cookingProfile.householdSize : 2,
                ingredients: [name],
                mealType:    "Dinner",
                isBuilding:  true
            )
            meals.append(meal)
            buildToast = "Started a recipe with \(name.displayNormalized)"
        }
        session.guestStore.plannedMeals = meals
        HapticManager.success()
        // Auto-dismiss the toast.
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            await MainActor.run { withAnimation { buildToast = nil } }
        }
    }

    @ViewBuilder private var batchActionBar: some View {
        if editMode && !selectedIDs.isEmpty {
            VStack(spacing: 8) {
                HStack(spacing: 8) {
                    Text("\(selectedIDs.count) selected")
                        .scaledFont(12, weight: .semibold)
                        .foregroundStyle(session.isDarkMode ? Color.stockedWhite : Color.stockedCharcoal)
                    Spacer()
                    // #4 — bulk quantity: nudge every selected item's count up or down.
                    Button {
                        for id in selectedIDs {
                            if let i = session.guestStore.inventoryItems.firstIndex(where: { $0.id == id }),
                               session.guestStore.inventoryItems[i].quantity > 1 {
                                session.guestStore.inventoryItems[i].quantity -= 1
                            }
                        }
                        HapticManager.select()
                    } label: {
                        Label("Qty −1", systemImage: "minus.circle")
                            .scaledFont(13, weight: .bold)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10).padding(.vertical, 9)
                            .background(Color.stockedCharcoal).clipShape(Capsule())
                    }.buttonStyle(.plain)
                    .frame(minHeight: 44).contentShape(Rectangle())
                    Button {
                        for id in selectedIDs {
                            if let i = session.guestStore.inventoryItems.firstIndex(where: { $0.id == id }) {
                                session.guestStore.inventoryItems[i].quantity += 1
                            }
                        }
                        HapticManager.select()
                    } label: {
                        Label("Qty +1", systemImage: "plus.circle")
                            .scaledFont(13, weight: .bold)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10).padding(.vertical, 9)
                            .background(Color.stockedCharcoal).clipShape(Capsule())
                    }.buttonStyle(.plain)
                    .frame(minHeight: 44).contentShape(Rectangle())
                    // Add selected to grocery list
                    Button {
                        for id in selectedIDs {
                            if let item = session.guestStore.inventoryItems.first(where: { $0.id == id }) {
                                session.guestStore.addToGroceryIfMissing(item.name, recommended: true)
                            }
                        }
                        exitEditMode()
                    } label: {
                        Label("To list", systemImage: "cart.badge.plus")
                            .scaledFont(13, weight: .bold)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10).padding(.vertical, 9)
                            .background(Color.stockedGreen).clipShape(Capsule())
                    }.buttonStyle(.plain)
                    .frame(minHeight: 44).contentShape(Rectangle())
                    // Delete selected
                    Button {
                        let ids = selectedIDs
                        let removed = session.guestStore.inventoryItems.filter { ids.contains($0.id) }
                        withAnimation {
                            session.guestStore.inventoryItems.removeAll { ids.contains($0.id) }
                        }
                        exitEditMode()
                        let count = removed.count
                        ToastCenter.shared.undo(count == 1 ? "Item deleted" : "\(count) items deleted") {
                            withAnimation {
                                session.guestStore.inventoryItems.append(contentsOf: removed)
                            }
                        }
                    } label: {
                        Label("Delete", systemImage: "trash")
                            .scaledFont(13, weight: .bold)
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10).padding(.vertical, 9)
                            .background(Color.stockedError).clipShape(Capsule())
                    }.buttonStyle(.plain)
                    .frame(minHeight: 44).contentShape(Rectangle())
                }
                // Move-to-zone row
                HStack(spacing: 8) {
                    Text("Move to:")
                        .scaledFont(11, weight: .medium)
                        .foregroundStyle(session.themeSecondaryText)
                    ForEach(["Fridge","Freezer","Pantry","Staples"], id: \.self) { z in
                        Button(z) {
                            for id in selectedIDs {
                                if let idx = session.guestStore.inventoryItems.firstIndex(where: { $0.id == id }) {
                                    session.guestStore.inventoryItems[idx].storageCategory = StorageCategory(rawValue: z) ?? .pantry
                                }
                            }
                            exitEditMode()
                        }
                        .scaledFont(11, weight: .bold)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 5)
                        .background(Color.stockedCharcoal).clipShape(Capsule())
                    }
                    Spacer()
                }
            }
            .padding(.horizontal, 24).padding(.vertical, 8)
            .background(Color.stockedGold.opacity(0.1))
            .transition(.stockedMove(edge: .top).combined(with: .opacity))
        }
    }

    private var inventoryEditButton: some View {
        Button(editMode ? "Done" : "Edit") {
            motion.animate(.selection, intent: .spatial) {
                editMode.toggle()
                if editMode {
                    // Remember what was open, then expand every category so all
                    // items are visible to select.
                    preEditExpanded = expandedSubs
                    for (subcat, _) in groupedItems(items, zone: selectedZone) {
                        expandedSubs.insert(subcat)
                    }
                } else {
                    selectedIDs.removeAll()
                    // Restore the categories to how they were before editing.
                    expandedSubs = preEditExpanded
                }
            }
        }
        .scaledFont(13, weight: .semibold)
        .foregroundStyle(session.inventoryGold)
        .frame(minWidth: 44, minHeight: 44)
    }

    @ViewBuilder private var scannerActions: some View {
        scannerAction("Scan Barcode", icon: "barcode.viewfinder", sheet: .barcode)
        scannerAction("Scan Receipt", icon: "doc.text.viewfinder", sheet: .receipt)
    }

    private func scannerAction(_ title: String, icon: String, sheet: InventorySheet) -> some View {
        Button { activeSheet = sheet } label: {
            Label(title, systemImage: icon)
                .font(.stockedSerif(14, weight: .semibold, relativeTo: .subheadline))
                .fixedSize(horizontal: false, vertical: true)
                .foregroundStyle(Color.stockedWhite)
                .padding(.horizontal, 12).padding(.vertical, 10)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(session.themeButtonColor, in: RoundedRectangle(cornerRadius: 14))
        }.buttonStyle(.plain)
    }

    // Search is visible whenever it filters the list; closing it clears the query.
    @ViewBuilder private var inlineSearchField: some View {
        StockedSearchField(text: $invSearch, prompt: "Search items", focus: $inventorySearchFocused,
                           onSubmit: { inventorySearchFocused = false })
        .padding(.horizontal, 24).padding(.bottom, 12)
        .transition(.opacity.combined(with: .stockedMove(edge: .top)))
    }

    private var headerSortMenu: some View {
        Menu { sortMenuActions } label: {
            Image(systemName: "line.3.horizontal.decrease")
                .font(.stockedSystem(size: 20, weight: .regular))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Sort inventory")
        .accessibilityValue(invSort.rawValue)
        .accessibilityIdentifier("inventory.header.sort")
    }

    private var sortMenuActions: some View {
        ForEach(InvSort.allCases, id: \.self) { mode in
            Button { invSort = mode } label: {
                Label(mode.rawValue, systemImage: invSort == mode ? "checkmark" : "arrow.up.arrow.down")
            }
        }
    }

    @ViewBuilder private var searchSortExportBar: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                    .scaledFont(12).foregroundStyle(Color.stockedWhite.opacity(0.7))
                TextField("", text: $invSearch, prompt: Text("Search items").foregroundColor(Color.stockedWhite.opacity(0.7)))
                .textFieldStyle(.plain)
                    .scaledFont(13).foregroundStyle(Color.stockedWhite)
                    .autocorrectionDisabled()
                if !invSearch.isEmpty {
                    Button { invSearch = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                            .scaledFont(13).foregroundStyle(Color.stockedWhite.opacity(0.7))
                    }.buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(session.themeButtonColor.opacity(0.6)).clipShape(Capsule())

            Menu { sortMenuActions } label: {
                Image(systemName: "arrow.up.arrow.down")
                    .scaledFont(13, weight: .semibold)
                    .foregroundStyle(Color.stockedWhite)
                    .padding(.horizontal, 11).padding(.vertical, 9)
                    .background(session.themeButtonColor).clipShape(Capsule())
            }

            Menu {
                Button {
                    UIPasteboard.general.string = session.guestStore.inventoryCSV()
                } label: { Label("Copy CSV to clipboard", systemImage: "doc.on.clipboard") }
                Button {
                    inventoryShareCSV = session.guestStore.inventoryCSV()
                } label: { Label("Share CSV…", systemImage: "square.and.arrow.up") }
            } label: {
                Image(systemName: "square.and.arrow.up")
                    .scaledFont(13, weight: .semibold)
                    .foregroundStyle(Color.stockedWhite)
                    .padding(.horizontal, 11).padding(.vertical, 9)
                    .background(session.themeButtonColor).clipShape(Capsule())
            }
        }
        .padding(.horizontal, 24).padding(.bottom, 14)
    }

    @ViewBuilder private var inventoryListScroll: some View {
        if items.isEmpty {
          ScrollView(showsIndicators: false) {
            VStack(alignment: .leading, spacing: 0) {
                    // #A5 receipt-first onboarding: an empty pantry's hero action is the
                    // one-photo bulk populate (receipt scan), with manual add secondary.
                    if !invSearch.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        StockedEmptyState(
                            icon: "🔎", title: "No matching items",
                            subtitle: "Nothing in \(selectedZone) matches “\(invSearch)”. Clear your search to browse this area.",
                            ctaLabel: "Clear Search", onCTA: { invSearch = "" }
                        )
                        if selectedZone != "All" {
                            Button("Search all inventory") { selectedZone = "All" }
                                .font(.stockedSerif(15, weight: .semibold, relativeTo: .body))
                                .foregroundStyle(session.inventoryGold)
                                .frame(maxWidth: .infinity, minHeight: 44)
                        }
                    } else if session.guestStore.inventoryItems.isEmpty {
                        VStack(spacing: 14) {
                            StockedEmptyState(
                                icon: "🧺",
                                title: "Your pantry is empty",
                                subtitle: "The fastest way to fill it: snap a photo of your last grocery receipt and Stocked adds everything at once.",
                                ctaLabel: "Scan a Receipt",
                                onCTA: {
                                    NotificationCenter.default.post(name: .stockedQuickAction,
                                                                    object: DrawerQuickAction.scanReceipt)
                                }
                            )
                            // #F1 — staples quick-grid: tap the things you usually have for an
                            // instant starter pantry, no typing. Tapped chips add immediately.
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Or tap what you usually have:")
                                    .scaledFont(13, weight: .semibold)
                                    .foregroundStyle(session.themeSecondaryText)
                                let staples = ["Milk", "Eggs", "Butter", "Bread", "Rice", "Pasta",
                                               "Chicken", "Ground beef", "Cheese", "Onions",
                                               "Garlic", "Potatoes", "Tomatoes", "Olive oil",
                                               "Salt", "Flour", "Sugar", "Coffee", "Cereal", "Bananas"]
                                let cols = [GridItem(.adaptive(minimum: 96), spacing: 8)]
                                LazyVGrid(columns: cols, spacing: 8) {
                                    ForEach(staples, id: \.self) { name in
                                        let added = session.guestStore.inventoryItems.contains {
                                            GuestDataStore.mergeKey($0.name) == GuestDataStore.mergeKey(name)
                                        }
                                        Button {
                                            guard !added else { return }
                                            session.guestStore.addInventoryItem(LocalInventoryItem(name: name))
                                            HapticManager.light()
                                        } label: {
                                            HStack(spacing: 4) {
                                                if added { Image(systemName: "checkmark").scaledFont(9, weight: .bold) }
                                                Text(name).scaledFont(12.5, weight: .semibold)
                                            }
                                            .foregroundStyle(added ? Color.stockedWhite : session.themeTextColor.opacity(0.75))
                                            .frame(maxWidth: .infinity)
                                            .padding(.vertical, 9)
                                            .background(added ? Color.stockedGold : session.themeTextColor.opacity(0.07))
                                            .clipShape(Capsule())
                                        }
                                        .buttonStyle(.plain)
                                        .a11yButton(added ? "\(name), added" : "Add \(name)")
                                    }
                                }
                            }
                            .padding(.horizontal, 24)
                            Button { activeSheet = .add } label: {
                                Text("Or add items by hand")
                                    .scaledFont(13, weight: .semibold)
                                    .foregroundStyle(Color.stockedAccentInk)
                            }
                            .buttonStyle(.plain)
                            .a11yButton("Add items by hand")
                        }
                    } else {
                        StockedEmptyState(
                            icon: "🧺",
                            title: "Nothing in \(selectedZone) yet",
                            subtitle: "Items you add to \(selectedZone) will appear here.",
                            ctaLabel: "Add an item",
                            onCTA: { activeSheet = .add }
                        )
                    }
            }
            .padding(.bottom, 12)
          }
        } else if inventoryLayout.isPad {
            tabletInventoryScroll
        } else {
            // #UIKit — the populated pantry is a UICollectionView (real cell reuse, the
            // whole list scrolls smoothly) instead of a LazyVStack capped at 8 rows.
            // UIHostingConfiguration does not inherit the environment, so inject session.
            CollectionGrid(items: items,
                           columns: 1,
                           interItemSpacing: 8,
                           lineSpacing: 8,
                           contentInsets: .init(top: 4, leading: 24, bottom: 12, trailing: 24),
                           onVerticalCollapseChange: { collapsed in
                               guard listHasScrolled != collapsed else { return }
                               withAnimation(StockedMotion.ui(.standard)) {
                                   listHasScrolled = collapsed
                               }
                           }) { item in
                InventoryItemRow(item: item)
                    .environment(session)
            }
        }
    }

    private var tabletInventoryScroll: some View {
        let columns = Array(repeating: GridItem(.flexible(minimum: 0), spacing: 12, alignment: .top),
                            count: inventoryLayout.columns(inspecting: showDetailPane))
        return ScrollView(.vertical, showsIndicators: true) {
            LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
                ForEach(items) { item in
                    InventoryItemRow(item: item, onSelect: inventorySelectionHandler,
                                     isInspectorSelection: showDetailPane && detailItemID == item.id)
                }
            }
            .padding(.horizontal, 24)
            .padding(.top, 4)
            .padding(.bottom, 12)
        }
        .onScrollGeometryChange(for: Bool.self) { geometry in
            geometry.contentOffset.y + geometry.contentInsets.top > 24
        } action: { _, collapsed in
            guard listHasScrolled != collapsed else { return }
            withAnimation(StockedMotion.ui(.standard)) { listHasScrolled = collapsed }
        }
    }

    private var inventorySelectionHandler: ((UUID) -> Void)? {
        guard splitActive else { return nil }
        return { id in selectForInspector(id) }
    }

    private func selectForInspector(_ id: UUID) {
        motion.animate(.navigation, intent: .spatial) { detailItemID = id }
    }

    @ViewBuilder private var detailPane: some View {
        if showDetailPane {
            // Static divider: choose a preset instead of dragging.
            ZStack {
                Divider()
                Capsule()
                    .fill(session.themeTextColor.opacity(0.25))
                    .frame(width: 4, height: 40)
            }
            .frame(width: StockedInventoryWidthPolicy.dividerWidth)
            .accessibilityHidden(true)
        }

        if let id = detailItemID {
            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    if showDetailPane {
                        ForEach(SplitPreset.allCases, id: \.self) { preset in
                            Button {
                                withAnimation(StockedMotion.ui(.selection)) { splitPreset = preset }
                                splitPreset.save()
                                HapticManager.light()
                            } label: {
                                Text(preset.label)
                                    .scaledFont(12, weight: .semibold)
                                    .foregroundStyle(splitPreset == preset ? Color.stockedAccentInk : session.themeTextColor.opacity(0.7))
                                    .padding(.horizontal, 12).padding(.vertical, 6)
                                    .background(
                                        Capsule().fill(splitPreset == preset
                                            ? session.themeButtonColor
                                            : session.themeButtonColor.opacity(0.4)))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Split layout: \(preset.label)")
                            .accessibilityAddTraits(splitPreset == preset ? .isSelected : [])
                        }
                    }
                    Spacer()
                    Button(action: closeInspector) {
                        Image(systemName: "xmark.circle.fill")
                            .scaledFont(22)
                            .foregroundStyle(session.themeTextColor.opacity(0.7))
                            .frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close item details")
                }
                .padding(.horizontal, 12)
                if let item = session.guestStore.inventoryItems.first(where: { $0.id == id }) {
                    StockedContainerLayout {
                        EditItemSheet(item: item, onClose: closeInspector)
                            .environment(session)
                    }
                    .id(item.id)  // rebuild the editor only when a different item is picked
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "hand.tap")
                            .scaledFont(40).foregroundStyle(session.themeTextColor.opacity(0.7))
                        Text("This item is no longer in your inventory")
                            .scaledFont(14).foregroundStyle(session.themeSecondaryText)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func closeInspector() {
        motion.animate(.navigation, intent: .spatial) { detailItemID = nil }
    }

    @ViewBuilder
    private func categoryDisclosure(_ subcat: String, _ subcatItems: [LocalInventoryItem]) -> some View {
        SubcategoryDisclosure(
            editMode: editMode,
            selectedIDs: $selectedIDs,
            onSelect: inventorySelectionHandler,
            inspectedItemID: showDetailPane ? detailItemID : nil,
            title: subcat,
            items: subcatItems,
            isExpanded: expandedSubs.contains(subcat)
        ) {
            motion.animate(.standard, intent: .spatial) {
                if expandedSubs.contains(subcat) { expandedSubs.remove(subcat) }
                else { expandedSubs = [subcat] }
            }
        }
    }

    // Default shelf life by storage zone (nil = no default expiry).
    private func defaultExpiryDays(for zone: StorageCategory) -> Int? {
        switch zone {
        case .fridge:  return 7      // perishables — a week is a safe default nudge
        case .freezer: return 90     // frozen — long
        case .pantry:  return 180    // dry goods — months
        case .staples: return nil    // salt/sugar/etc. — no meaningful expiry
        }
    }
}

// MARK: - Subcategory grouping helper
private func groupedItems(_ items: [LocalInventoryItem], zone: String = "All") -> [(String, [LocalInventoryItem])] {
    var dict: [String: [LocalInventoryItem]] = [:]
    for item in items {
        let key = subcategoryFor(item)
        dict[key, default: []].append(item)
    }
    let order = subcategoryOrder(for: zone)
    return order.compactMap { key in dict[key].map { (key, $0) } }
        + dict.filter { !order.contains($0.key) }.map { ($0.key, $0.value) }.sorted { $0.0 < $1.0 }
}

private func subcategoryOrder(for zone: String) -> [String] {
    switch zone {
    case "Fridge":
        return ["Proteins","Dairy & Eggs","Vegetables","Fruits","Sauces & Condiments","Beverages","Leftovers","Other"]
    case "Freezer":
        return ["Proteins","Fruits & Veg","Prepared & Meals","Other"]
    case "Pantry":
        return ["Grains & Pasta","Canned & Jarred","Sauces & Condiments","Snacks","Baking","Beverages","Other"]
    case "Staples":
        return ["Oils & Fats","Aromatics","Seasonings & Spices","Sweeteners","Other"]
    default: // "All" — zone-neutral
        return ["Proteins","Dairy & Eggs","Vegetables","Fruits","Grains & Pasta",
                "Canned & Jarred","Sauces & Condiments","Oils & Fats","Aromatics",
                "Seasonings & Spices","Snacks","Baking","Beverages","Leftovers","Other"]
    }
}

private func subcategoryFor(_ item: LocalInventoryItem) -> String {
    let n = item.name.lowercased()

    if item.isLeftover { return "Leftovers" }

    // Beverages FIRST — a drink's name often contains fruit or sweetener words
    // ("Blueberry-Pomegranate Water", "Sweet Tea", "Honey Lemonade"), but it's still a
    // beverage. Checking drinks before produce/sweeteners stops that misrouting.
    let beverages = ["juice","water","soda","cola","pepsi","sprite","coffee","tea","wine","beer",
                     "drink","lemonade","smoothie","kombucha","seltzer","sparkling water","tonic",
                     "club soda","gatorade","powerade","energy drink","sports drink","cold brew",
                     "iced coffee","iced tea","coconut water","kefir","protein shake","cider",
                     "hard seltzer","lacroix","la croix","perrier","snapple","arizona","vitamin water",
                     "vitaminwater","glaceau","red bull","monster","nesquik","capri sun","sunny d"]
    if beverages.contains(where: { n.contains($0) }) { return "Beverages" }

    // Proteins
    let proteins = ["chicken","beef","pork","steak","turkey","lamb","salmon","tuna","shrimp","fish",
                    "bacon","sausage","ground","chorizo","ham","veal","bison","cod","tilapia",
                    "crab","lobster","scallop","squid","tofu","tempeh","edamame","egg","eggs"]
    if proteins.contains(where: { n.contains($0) }) { return "Proteins" }

    // Dairy & Eggs
    let dairy = ["milk","cheese","yogurt","butter","cream","cheddar","mozzarella","parmesan",
                 "brie","feta","ricotta","sour cream","whipping","half and half","kefir","ghee"]
    if dairy.contains(where: { n.contains($0) }) { return "Dairy & Eggs" }

    // Vegetables
    let vegetables = ["carrot","broccoli","spinach","lettuce","kale","cabbage","onion","garlic",
                      "tomato","pepper","celery","zucchini","squash","mushroom","corn","pea",
                      "asparagus","cucumber","eggplant","leek","beet","radish","artichoke",
                      "fennel","chard","arugula","bok choy","bean sprout","brussels","cauliflower"]
    if vegetables.contains(where: { n.contains($0) }) { return "Vegetables" }

    // Fruits
    let fruits = ["apple","banana","orange","grape","strawberry","blueberry","raspberry","mango",
                  "pineapple","peach","plum","pear","cherry","watermelon","melon","lemon","lime",
                  "avocado","fig","date","kiwi","papaya","pomegranate","grapefruit","coconut"]
    if fruits.contains(where: { n.contains($0) }) { return "Fruits" }

    // Grains & Pasta
    let grains = ["rice","pasta","noodle","spaghetti","linguine","penne","bread","flour","oat",
                  "quinoa","barley","couscous","tortilla","cracker","cereal","granola","farro"]
    if grains.contains(where: { n.contains($0) }) { return "Grains & Pasta" }

    // Canned & Jarred
    let canned = ["canned","can of","jar","jarred","bean","lentil","chickpea","soup","broth",
                  "stock","tomato sauce","tomato paste","diced tomato","coconut milk","pickle"]
    if canned.contains(where: { n.contains($0) }) { return "Canned & Jarred" }

    // Sauces & Condiments
    let sauces = ["sauce","ketchup","mustard","mayo","mayonnaise","hot sauce","soy sauce",
                  "worcestershire","bbq","ranch","vinaigrette","dressing","salsa","hummus",
                  "tahini","pesto","aioli","sriracha","teriyaki","hoisin","oyster sauce"]
    if sauces.contains(where: { n.contains($0) }) { return "Sauces & Condiments" }

    // Oils & Fats
    let oils = ["oil","olive oil","coconut oil","vegetable oil","canola","lard","shortening",
                "sesame oil","avocado oil","butter","margarine"]
    if oils.contains(where: { n.contains($0) }) { return "Oils & Fats" }

    // Aromatics
    let aromatics = ["garlic","onion","shallot","ginger","scallion","green onion","chive",
                     "lemongrass","turmeric root","horseradish"]
    if aromatics.contains(where: { n.contains($0) }) { return "Aromatics" }

    // Seasonings & Spices
    let spices = ["salt","pepper","cumin","paprika","oregano","basil","thyme","rosemary",
                  "cinnamon","nutmeg","cayenne","chili powder","curry","bay leaf","coriander",
                  "cardamom","clove","allspice","dill","parsley","sage","turmeric","sumac",
                  "za'atar","seasoning","spice","herb","vanilla","extract"]
    if spices.contains(where: { n.contains($0) }) { return "Seasonings & Spices" }

    // Sweeteners
    let sweet = ["sugar","honey","maple syrup","agave","molasses","syrup","brown sugar",
                 "powdered sugar","stevia","splenda","corn syrup","jam","jelly","preserve"]
    if sweet.contains(where: { n.contains($0) }) { return "Sweeteners" }

    // Baking
    let baking = ["baking powder","baking soda","yeast","cocoa","chocolate chip","vanilla",
                  "cornstarch","cream of tartar","gelatin","agar","buttermilk","evaporated"]
    if baking.contains(where: { n.contains($0) }) { return "Baking" }

    // Snacks
    let snacks = ["chip","crisp","pretzel","popcorn","nut","almond","cashew","walnut","peanut",
                  "seed","trail mix","granola bar","cookie","cracker","dried fruit","jerky"]
    if snacks.contains(where: { n.contains($0) }) { return "Snacks" }

    // Frozen catch-all
    if item.zone == "Freezer" { return "Prepared & Meals" }

    return "Other"
}

// MARK: - Subcategory disclosure row
struct SubcategoryDisclosure: View {
    @Environment(AppSession.self) var session
    var editMode: Bool = false
    var selectedIDs: Binding<Set<UUID>>? = nil
    var onSelect: ((UUID) -> Void)? = nil
    var inspectedItemID: UUID? = nil
    let title:      String
    let items:      [LocalInventoryItem]
    let isExpanded: Bool
    let onToggle:   () -> Void

    var body: some View {
        VStack(spacing: 0) {
            // Header row
            Button(action: onToggle) {
                HStack {
                    Text(title)
                        .scaledFont(13, weight: .bold, design: .serif)
                        .foregroundStyle(session.themeSecondaryText)
                    Spacer()
                    Text("\(items.count)")
                        .scaledFont(11, weight: .semibold)
                        .foregroundStyle(Color.stockedAccentInk)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.stockedGold.opacity(0.12))
                        .clipShape(Capsule())
                    Image(systemName: isExpanded ? "chevron.up" : "chevron.down")
                        .scaledFont(11, weight: .semibold)
                        .foregroundStyle(session.themeTextColor.opacity(0.7))
                        .padding(.leading, 6)
                }
                .padding(.horizontal, 16).padding(.vertical, 12)
                .background(Color.stockedCharcoal.opacity(0.35))
                .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
            }
            .buttonStyle(.plain)

            // Items
            if isExpanded {
                VStack(spacing: 0) {
                    ForEach(items) { item in
                        if editMode, let sel = selectedIDs {
                            // Edit mode: show a checkbox and toggle selection on tap.
                            Button {
                                withAnimation(StockedMotion.ui(.press)) {
                                    if sel.wrappedValue.contains(item.id) { sel.wrappedValue.remove(item.id) }
                                    else { sel.wrappedValue.insert(item.id) }
                                }
                                HapticManager.light()
                            } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: sel.wrappedValue.contains(item.id) ? "checkmark.circle.fill" : "circle")
                                        .scaledFont(20)
                                        .foregroundStyle(sel.wrappedValue.contains(item.id) ? Color.stockedAccentInk : session.themeTextColor.opacity(0.7))
                                        .padding(.leading, 12)
                                    InventoryItemRow(item: item)
                                        .allowsHitTesting(false)   // taps select, not open the row
                                }
                            }
                            .buttonStyle(.plain)
                        } else {
                            InventoryItemRow(item: item, onSelect: onSelect,
                                             isInspectorSelection: inspectedItemID == item.id)
                                .padding(.horizontal, 4)
                        }
                        if item.id != items.last?.id {
                            Divider().background(session.themeTextColor.opacity(0.08))
                                .padding(.horizontal, 16)
                        }
                    }
                }
                .transition(.opacity.combined(with: .stockedMove(edge: .top)))
            }
        }
    }
}

// MARK: - Rounded corners helper
struct RoundedCorners: Shape {
    var tl: CGFloat; var tr: CGFloat; var bl: CGFloat; var br: CGFloat
    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX + tl, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - tr, y: rect.minY))
        path.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + tr),
                          control: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - br))
        path.addQuadCurve(to: CGPoint(x: rect.maxX - br, y: rect.maxY),
                          control: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + bl, y: rect.maxY))
        path.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - bl),
                          control: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + tl))
        path.addQuadCurve(to: CGPoint(x: rect.minX + tl, y: rect.minY),
                          control: CGPoint(x: rect.minX, y: rect.minY))
        path.closeSubpath()
        return path
    }
}

// MARK: - Inventory Item Row — full cell tappable
// MARK: - Inventory Meal Plan Strip
// 7 day cells — drag any inventory item here to plan a meal for that day
// MARK: - WeeklyPlanStrip (merged ExpiryWeekStripView + InventoryMealPlanStrip)
private struct WeeklyDayData: Identifiable {
    let id: Int; let label: String; let dayNum: String
    let expiryCount: Int; let dotColor: Color
}

struct WeeklyPlanStrip: View {
    var onDrop: (String, Int) -> Void
    var onTap:  (Int) -> Void = { _ in }
    @Environment(AppSession.self) private var session

    private var days: [WeeklyDayData] {
        let cal   = Calendar.current
        let today = cal.startOfDay(for: Date())
        let items = session.guestStore.inventoryItems
        return (0..<7).map { offset in
            let date  = cal.date(byAdding: .day, value: offset, to: today) ?? today
            let label = offset == 0 ? "Today" : offset == 1 ? "Tmrw"
                      : cal.weekdaySymbols[cal.component(.weekday, from: date) - 1].prefix(3).description
            let num   = cal.component(.day, from: date)
            let expiring = items.filter {
                guard let exp = $0.expirationDate else { return false }
                return cal.isDate(exp, inSameDayAs: date)
            }.count
            let dot: Color = expiring == 0 ? session.themeTextColor.opacity(0.15)
                           : offset == 0   ? .red : offset <= 2 ? .orange : Color.stockedGold
            return WeeklyDayData(id: offset, label: label, dayNum: "\(num)",
                                 expiryCount: expiring, dotColor: dot)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Drag to plan  ·  dots = expiring")
                .scaledFont(9, weight: .semibold)
                .foregroundStyle(session.themeSecondaryText)
                .padding(.leading, 2)
            HStack(spacing: 5) {
                ForEach(days) { day in
                    WeeklyPlanCell(day: day, onDrop: onDrop, onTap: onTap)
                        .environment(session)
                }
            }
        }
    }
}

private struct WeeklyPlanCell: View {
    @Environment(AppSession.self) private var session
    let day:    WeeklyDayData
    var onDrop: (String, Int) -> Void
    var onTap:  (Int) -> Void = { _ in }
    @State private var isTargeted = false

    var body: some View {
        VStack(spacing: 3) {
            Text(day.label)
                .scaledFont(9, weight: .semibold)
                .foregroundStyle(isTargeted ? session.accentColor : session.themeTextColor.opacity(0.7))
                .fixedSize(horizontal: false, vertical: true)
            ZStack {
                Circle().fill(isTargeted ? session.accentColor : day.dotColor)
                    .frame(width: 30, height: 30)
                if isTargeted { Image(systemName: "plus").scaledFont(11, weight: .bold).foregroundStyle(session.isDarkMode ? Color.stockedDarkBg : Color.stockedWhite) }
                else if day.expiryCount > 0 { Text("\(day.expiryCount)").scaledFont(11, weight: .bold).foregroundStyle(.white) }
            }
            Text(day.dayNum)
                .scaledFont(11, weight: .semibold)
                .foregroundStyle(isTargeted ? session.accentColor : session.themeTextColor.opacity(0.7))
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd)
            .fill(isTargeted ? session.accentColor.opacity(0.12) : session.themeCardColor.opacity(session.isDarkMode ? 1.0 : 0.5)))
        .scaleEffect(isTargeted ? 1.06 : 1.0)
        .stockedAnimation(.selection, intent: .spatial, value: isTargeted)
        .dropDestination(for: String.self) { items, _ -> Bool in
            guard let name = items.first else { return false }
            onDrop(name, day.id); return true
        } isTargeted: { isTargeted = $0 }
        .onTapGesture { onTap(day.id) }
        .accessibilityAddTraits(.isButton)
    }
}

struct InventoryItemRow: View {
    @Environment(AppSession.self) var session
    let item: LocalInventoryItem
    var onSelect: ((UUID) -> Void)? = nil   // iPad: route tap to detail pane instead of sheet
    var isInspectorSelection = false
    @State private var showUndo = false
    @State private var undoItem: LocalInventoryItem? = nil
    // Single .sheet(item:) — stacked .sheet(isPresented:) made these need a second tap.
    private enum RowSheet: Identifiable {
        case edit
        case pairings
        case cookLater(CookLaterContext)
        var id: String {
            switch self {
            case .edit: return "edit"
            case .pairings: return "pairings"
            case .cookLater(let context): return "cook-later-\(context.id.uuidString)"
            }
        }
    }
    @State private var activeRowSheet: RowSheet? = nil

    private var batteryColor: Color {
        if item.isExpired { return .red }
        if item.isExpiringSoon { return .orange }
        return item.effectiveLevel < KitchenThresholds.lowFillLevel ? .red
             : item.effectiveLevel < 0.5 ? Color.stockedAccentInk : Color.stockedSuccessInk
    }
    // #241 — exact mockup quantity line: count when >1, otherwise the fill word.
    private var qtyLine: String {
        if item.quantity > 1 { return "\(item.quantity) count" }
        return item.level >= 0.66 ? "Full" : item.level >= 0.33 ? "Half" : "Low"
    }
    private var levelLabel: String {
        if item.isExpired { return "Expired" }
        if item.isExpiringSoon, let d = item.daysUntilExpiry { return d == 0 ? "Expires today" : (d == 1 ? "Expires tomorrow" : "Expires in \(d) days") }
        return item.level >= 0.66 ? "Full" : item.level >= 0.33 ? "Half" : "Low"
    }

    private func consume(finishAll: Bool) {
        performInventoryConsumption(store: session.guestStore, id: item.id, finishAll: finishAll)
    }

    private func markOpened() {
        // Opening also starts the item's "once opened" clock, which can bring its expiry forward.
        let store = session.guestStore
        guard let change = store.applyOpenedShelfLife(id: item.id) else { return }
        ToastCenter.shared.undo(change.message) {
            store.undoOpenedShelfLife(change)
        }
    }

    var body: some View {
        Button {
            if let onSelect { onSelect(item.id) } else { activeRowSheet = .edit }
        } label: {
            // #237 — full mockup row: emoji/photo tile · name + qty line · right-aligned
            // expiry in orange · chevron. The level bar moved into a thin strip under the
            // name so drag/level info isn't lost.
            HStack(spacing: 14) {
                CachedLocalDataImage(
                    data: item.imageData,
                    maxDimension: 42,
                    width: 42,
                    height: 42,
                    clip: .roundedRectangle(cornerRadius: StockedUI.cornerRadiusSm)
                ) {
                    ZStack {
                        RoundedRectangle(cornerRadius: StockedUI.cornerRadiusSm)
                            .fill(session.themeCardColor)
                            .frame(width: 42, height: 42)
                        Text(ImageFallbackService.emoji(for: item.name))
                            .scaledFont(22)
                    }
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.name.displayNormalized)
                        .font(.stockedSerif(18, weight: .semibold, relativeTo: .headline))

                        .foregroundStyle(session.themeTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Text(qtyLine)
                            .scaledFont(12.5)
                            .foregroundStyle(session.themeSecondaryText)
                        // #A3 staleness — the app hasn't seen this touched in a while; a
                        // subtle chip turns invisible drift into a visible, fixable state.
                        if GuestDataStore.isStale(item) {
                            Text("Still have this?")
                                .scaledFont(10, weight: .semibold)
                                .foregroundStyle(Color.stockedWarningInk)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(Color.orange.opacity(0.12))
                                .clipShape(Capsule())
                        }
                        // #E1 household attribution — who added it, when synced from a member.
                        if let who = item.addedBy, !who.isEmpty, who != session.userName {
                            Text("by \(who)")
                                .scaledFont(10.5)
                                .foregroundStyle(Color.stockedAccentInk.opacity(0.8))
                        }
                        // #B3 reserved — committed to an upcoming planned meal, so it looks
                        // free but is spoken for. Prevents planning two meals around one onion.
                        if session.guestStore.isReservedForMeal(item) {
                            HStack(spacing: 2) {
                                Image(systemName: "calendar").scaledFont(8)
                                Text("planned")
                            }
                            .scaledFont(10, weight: .semibold)
                            .foregroundStyle(Color.stockedSuccessInk)
                            .padding(.horizontal, 6).padding(.vertical, 2)
                            .background(Color.stockedGreen.opacity(0.12))
                            .clipShape(Capsule())
                        }
                    }
                }

                Spacer(minLength: 8)

                if let d = item.daysUntilExpiry {
                    Text((item.fieldProvenance?["expiry"]?.badge == .estimated ? "Estimated: " : "") +
                        (d < 0 ? "Expired" : d == 0 ? "Expires today" : d == 1 ? "Expires tomorrow" : "Expires in \(d) days"))
                        .scaledFont(12, weight: .semibold)
                        .foregroundStyle(d < 0 ? Color.red : d <= 1 ? Color.red.opacity(0.8) : Color.orange)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(item.level >= 0.66 ? "Full" : item.level >= 0.33 ? "Half" : "Low")
                        .scaledFont(12, weight: .semibold)
                        .foregroundStyle(batteryColor)
                }
                Image(systemName: isInspectorSelection ? "checkmark.circle.fill" : "chevron.right")
                    .scaledFont(12, weight: .semibold)
                    .foregroundStyle(session.inventoryGold)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 14).padding(.vertical, 13)
            .background(isInspectorSelection ? session.themeButtonColor.opacity(0.2)
                        : item.isExpired ? Color.red.opacity(0.08)
                        : (session.isDarkMode ? session.themeCardColor : session.inventoryCanvas.opacity(0.5)))
            .clipShape(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd))
            .overlay(RoundedRectangle(cornerRadius: StockedUI.cornerRadiusMd)
                .strokeBorder(isInspectorSelection ? session.inventoryGold
                              : item.isExpired ? Color.red.opacity(0.3) : session.inventoryGold.opacity(0.25),
                              lineWidth: isInspectorSelection ? 1.5 : 0.7))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isInspectorSelection ? .isSelected : [])
        .accessibilityAction(named: "Use one") { consume(finishAll: false) }
        .accessibilityAction(named: "Finished") { consume(finishAll: true) }
        .accessibilityAction(named: "Mark opened on this device") { markOpened() }
        .contextMenu {
            Button { consume(finishAll: false) } label: {
                Label("Use one", systemImage: "minus.circle")
            }.disabled(item.quantity <= 0 || item.level <= 0)
            Button { consume(finishAll: true) } label: {
                Label("Finished", systemImage: "checkmark.circle")
            }.disabled(item.quantity <= 0 || item.level <= 0)
            Button { markOpened() } label: {
                if let date = InventoryOpenedHistory.shared.openedDate(for: item.id) {
                    Label("Opened \(date.formatted(date: .abbreviated, time: .omitted)) (this device)", systemImage: "shippingbox")
                } else {
                    Label("Mark opened (this device)", systemImage: "shippingbox")
                }
            }.disabled(item.quantity <= 0 || item.level <= 0 || InventoryOpenedHistory.shared.openedDate(for: item.id) != nil)
            Button { session.guestStore.updateInventoryLevel(id: item.id, level: min(1, item.level + 0.25)) } label: {
                Label("Restock (+25%)", systemImage: "arrow.up.circle")
            }
            Button { session.guestStore.updateInventoryLevel(id: item.id, level: max(0.1, item.level - 0.25)) } label: {
                Label("Use Some (-25%)", systemImage: "minus.circle")
            }
            Button {
                activeRowSheet = .cookLater(.inventory(
                    name: item.name,
                    day: item.isExpiringSoon ? 0 : 1,
                    servings: max(1, session.guestStore.cookingProfile.householdSize)
                ))
            } label: {
                Label("Plan in Cook Later", systemImage: "calendar.badge.plus")
            }
            Button { activeRowSheet = .pairings } label: {
                Label("Ingredient Pairings", systemImage: "link.circle")
            }
            Button {
                // Move out of inventory and onto the grocery list (e.g. used it up, need to rebuy).
                guard let undo = session.guestStore.moveInventoryToGrocery(expected: item) else { return }
                ToastCenter.shared.undo("Moved \(item.name.displayNormalized) to Grocery List") {
                    if !session.guestStore.undoInventoryMove(undo) {
                        ToastCenter.shared.info("Your newer household changes were kept.")
                    }
                }
            } label: {
                Label("Move to Grocery List", systemImage: "cart.badge.plus")
            }
            Divider()
            Button(role: .destructive) {
                // #251 — undoable delete (mirrors the batch-delete + grocery clear pattern).
                let removed = item
                session.guestStore.removeInventoryItem(id: item.id)
                UsageMetrics.shared.record(.itemDeleted)
                ToastCenter.shared.undo("Deleted \(item.name.displayNormalized)") {
                    session.guestStore.restoreInventoryItems([removed])
                }
            } label: {
                Label("Remove", systemImage: "trash")
            }
        }
        .stockedSheet(item: $activeRowSheet) { sheet in
            switch sheet {
            case .edit:
                EditItemSheet(item: item).environment(session)
            case .pairings:
                IngredientPairingsSheet(itemName: item.name).environment(session)
            case .cookLater(let context):
                NavigationStack {
                    CookLaterWorkspaceView(context: context).environment(session)
                }
            }
        }
        // Drag to meal calendar — transfers item name as plain text
        .draggable(item.name)
        // Swipe left to delete (undoable), mirroring the context-menu Remove action.
        .swipeToDelete {
            let removed = item
            session.guestStore.removeInventoryItem(id: item.id)
            UsageMetrics.shared.record(.itemDeleted)
            ToastCenter.shared.undo("Deleted \(item.name.displayNormalized)") {
                session.guestStore.restoreInventoryItems([removed])
            }
        }
    }
}

/// Reference-typed memo for InventoryView.items (mutated during body without invalidating it).
final class InventoryListCache {
    // Explicit nonisolated destruction avoids the older isolated-deinit runtime bug.
    nonisolated deinit {}

    struct Key: Equatable {
        let revision: Int
        let zone: String
        let sort: String
        let query: String
    }
    private var key: Key?
    private var cached: [LocalInventoryItem] = []
    func value(for key: Key) -> [LocalInventoryItem]? { self.key == key ? cached : nil }
    func store(_ value: [LocalInventoryItem], for key: Key) { self.key = key; cached = value }
}
