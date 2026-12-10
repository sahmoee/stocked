import Foundation
import SwiftUI

@MainActor
enum UnifiedCatalogRuntime {
    static let isAvailable: Bool = UnifiedCatalogFeed.enabled && configuredEndpoint != nil
    private static var service: UnifiedCatalogSync?
    private static var lastAttempt = Date.distantPast
    private static var configuredEndpoint: URL? {
        guard let raw = Bundle.main.object(forInfoDictionaryKey: "StockedUnifiedCatalogEndpoint") as? String,
              let url = URL(string: raw), (try? UnifiedCatalogTransport(endpoint: url)) != nil else { return nil }
        return url
    }

    static func startIfAvailable() {
        guard isAvailable else { return }
        Task { try? await refresh() }
    }

    static func refresh(force: Bool = false) async throws {
        guard let sync = syncService(), force || Date().timeIntervalSince(lastAttempt) >= 120 else { return }
        lastAttempt = .now
        _ = try await sync.refresh()
    }

    static func rows(kind: UnifiedCatalogFeed.Kind, query: String) async -> [UnifiedCatalogFeed.DisplayRow] {
        guard let sync = syncService() else { return [] }
        let cache = await sync.cached()
        return await Task.detached(priority: .userInitiated) { cache.displayRows(kind: kind, query: query) }.value
    }

    static func product(scannedBarcode: String) async -> OpenFoodProduct? {
        guard let sync = syncService(),
              let row = await sync.cached().barcodeRow(scannedBarcode) else { return nil }
        return OpenFoodProduct(barcode: scannedBarcode, name: row.title, brand: row.brand ?? "",
            imageURL: nil, nutriScore: nil, allergens: [], nutrition: nil, quantity: nil,
            categories: nil, labels: [], ingredientsText: nil, sourceName: "Stocked Shared Catalog")
    }

    private static func syncService() -> UnifiedCatalogSync? {
        guard isAvailable, let endpoint = configuredEndpoint else { return nil }
        if let service { return service }
        guard let transport = try? UnifiedCatalogTransport(endpoint: endpoint),
              let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        else { return nil }
        let file = root.appendingPathComponent("Stocked/public-unified-catalog-v1.json")
        service = try? UnifiedCatalogSync(file: file, fetch: { try await transport.changes(after: $0, limit: $1, etag: $2) })
        return service
    }
}

struct UnifiedCatalogView: View {
    @Environment(\.dismiss) private var dismiss
    @State private var kind: UnifiedCatalogFeed.Kind = .recipe
    @State private var query = ""
    @State private var results: [UnifiedCatalogFeed.DisplayRow] = []
    @State private var showingSyncError = false
    @State private var loading = true

    struct SearchKey: Hashable { let kind: UnifiedCatalogFeed.Kind; let query: String }

    var body: some View {
        NavigationStack {
            List {
                Picker("Type", selection: $kind) {
                    Text("Recipes").tag(UnifiedCatalogFeed.Kind.recipe)
                    Text("Brands").tag(UnifiedCatalogFeed.Kind.brand)
                    Text("Products").tag(UnifiedCatalogFeed.Kind.product)
                }.pickerStyle(.segmented)
                if showingSyncError {
                    Text("Couldn’t refresh. Showing the last saved public catalog.").foregroundStyle(.secondary)
                }

                if results.isEmpty {
                    if loading { ProgressView("Loading catalog…") }
                    else { Text(query.isEmpty ? "No public entries yet." : "No public matches.").foregroundStyle(.secondary) }
                } else {
                    ForEach(results) { row in
                        switch row.record {
                        case .recipe(_, let ingredients, let instructions, let servings):
                            NavigationLink(row.title) {
                                List {
                                    if let servings { Text("Serves \(servings)") }
                                    Section("Ingredients") { ForEach(ingredients.indices, id: \.self) { Text(ingredients[$0]) } }
                                    Section("Instructions") { ForEach(instructions.indices, id: \.self) { Text(instructions[$0]) } }
                                }.navigationTitle(row.title)
                            }
                        case .brand: Text(row.title)
                        case .product(_, _, let gtin):
                            VStack(alignment: .leading) {
                                Text(row.title)
                                if let brand = row.brand { Text(brand).font(.caption).foregroundStyle(.secondary) }
                                if let gtin { Text(gtin).font(.caption2).foregroundStyle(.secondary) }
                            }
                        }
                    }
                }
            }
            .searchable(text: $query, prompt: "Search the public catalog")
            .navigationTitle("Shared catalog")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .refreshable { await refresh(force: true) }
            .task { await refresh(force: false) }
            .task(id: SearchKey(kind: kind, query: query)) { await loadRows() }
        }
    }

    private func refresh(force: Bool) async {
        do { try await UnifiedCatalogRuntime.refresh(force: force); showingSyncError = false }
        catch is CancellationError { return }
        catch { showingSyncError = true }
        await loadRows()
    }

    private func loadRows() async {
        let key = SearchKey(kind: kind, query: query)
        let rows = await UnifiedCatalogRuntime.rows(kind: key.kind, query: key.query)
        guard !Task.isCancelled, key == SearchKey(kind: kind, query: query) else { return }
        results = rows
        loading = false
    }
}
