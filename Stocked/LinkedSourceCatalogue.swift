// LinkedSourceCatalogue.swift — iOS adapter for LinkedSourceCompletion.swift.
//
// Linked shared-catalogue rows stay invisible until this device has completed them from the
// publisher page, one page at a time: a search completes up to `perSearchBudget` matches,
// opening the catalogue (Recipe Finder without a query) completes up to `perBrowseBudget`
// more, and a slow background fill runs only on unmetered Wi-Fi/Ethernet while charging and
// not in Low Power Mode. Completed recipes are returned as ordinary
// `RecipeDatabaseEntry` values to search and Recipe Finder, credited to the publisher with
// its source URL. They are never written to the recipe database, the approved-originals
// cache or household sync.

import Foundation
import UIKit
import os

@MainActor
final class LinkedSourceCatalogue {
    static let shared = LinkedSourceCatalogue()

    nonisolated static let perSearchBudget = 2
    nonisolated static let perBrowseBudget = 4
    nonisolated static let backgroundInterval: Duration = .seconds(30)
    nonisolated static let walkInterval: TimeInterval = 6 * 60 * 60
    /// An app launched as a unit-test host never walks the live linked route.
    nonisolated static let isTestHost = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil

    let store: LinkedSourceStore
    private let completer: LinkedSourceCompleter
    private let fetch: LinkedFetch
    private let isOnline: @MainActor () -> Bool
    private var walkTask: Task<Void, Never>?
    private var completionTask: Task<Void, Never>?
    private var backgroundFill: LinkedBackgroundFill?
    private(set) var revision = 0

    init(store: LinkedSourceStore = LinkedSourceStore(directory: LinkedSourceStore.defaultDirectory(folder: "Stocked")),
         fetch: @escaping LinkedFetch = LinkedSourceTransport.live, spacing: Duration = .seconds(2),
         isOnline: @escaping @MainActor () -> Bool = { ConnectivityMonitor.isOnlineFlag }) {
        self.store = store
        self.fetch = fetch
        self.isOnline = isOnline
        self.completer = LinkedSourceCompleter(store: store, fetch: fetch, spacing: spacing)
    }

    // MARK: Catalogue metadata

    /// Called after a managed approved-recipes page. Keyless Stocked API only; never a publisher.
    func refreshIfStale(origin: URL) {
        guard walkTask == nil, !Self.isTestHost else { return }
        let store = self.store, fetch = self.fetch
        walkTask = Task { [weak self] in
            defer { self?.walkTask = nil }
            if let last = await store.lastWalkAt(), Date().timeIntervalSince(last) < Self.walkInterval { return }
            do { try await LinkedCatalogueWalker.walk(origin: origin, store: store, fetch: fetch) }
            catch { Log.data.info("Linked catalogue walk incomplete: \(error.localizedDescription, privacy: .public)") }
            self?.revision &+= 1
            self?.startBackgroundFill()
        }
    }

    /// Managed tombstones and approved ids from the approved-recipes route.
    func observeManagedPage(withdrawn: [String], approvedIDs: [String]) async {
        var changed = false
        if !withdrawn.isEmpty { changed = await store.withdraw(withdrawn) }
        if !approvedIDs.isEmpty { await store.noteApproved(approvedIDs) }
        if changed { revision &+= 1 }
    }

    // MARK: Presentation

    /// Completed recipes matching the query, plus on-demand completion of a couple of matching
    /// linked rows. Newly completed rows appear on the next search or refresh.
    func searchMatches(_ query: String, limit: Int) async -> [RecipeDatabaseEntry] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }
        let found = await store.completedRecipes(matching: trimmed, limit: limit)
        requestCompletion(query: trimmed, budget: Self.perSearchBudget)
        return found.map(Self.entry)
    }

    /// Recipe Finder: a query completes a couple of matching linked rows; opening it without a
    /// query is browsing and completes a few more of any due rows.
    func noteSearch(_ query: String) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { noteBrowse() } else { requestCompletion(query: trimmed, budget: Self.perSearchBudget) }
    }

    /// Browsing the catalogue: complete up to `perBrowseBudget` due rows.
    func noteBrowse() { requestCompletion(query: nil, budget: Self.perBrowseBudget) }

    /// Slow background fill: one page per `backgroundInterval`, only on unmetered Wi-Fi/Ethernet
    /// while charging and not in Low Power Mode. Never in a unit-test host.
    func startBackgroundFill(conditions: (@Sendable () async -> Bool)? = nil, interval: Duration = LinkedSourceCatalogue.backgroundInterval) {
        guard conditions != nil || !Self.isTestHost else { return }
        let store = self.store, completer = self.completer
        let fill = backgroundFill ?? LinkedBackgroundFill(store: store, completer: completer, interval: interval,
                                                         conditions: conditions ?? Self.deviceAllowsBackgroundFill)
        if backgroundFill == nil {
            backgroundFill = fill
            Task { await fill.setOnCompleted { [weak self] _ in await MainActor.run { self?.revision &+= 1 } } }
        }
        Task { await fill.start() }
    }

    func stopBackgroundFill() async { await backgroundFill?.stop() }

    @Sendable nonisolated static func deviceAllowsBackgroundFill() async -> Bool {
        guard LinkedNetworkMonitor.shared.isUnmetered, !ProcessInfo.processInfo.isLowPowerModeEnabled else { return false }
        return await MainActor.run {
            UIDevice.current.isBatteryMonitoringEnabled = true
            let state = UIDevice.current.batteryState
            return (state == .charging || state == .full) && ConnectivityMonitor.isOnlineFlag
        }
    }

    /// Every completed recipe, for Recipe Finder's full catalogue walk.
    func completedEntries() async -> [RecipeDatabaseEntry] {
        await store.completedRecipes().map(Self.entry)
    }

    private func requestCompletion(query: String?, budget: Int) {
        guard completionTask == nil, isOnline() else { return }
        let store = self.store, completer = self.completer
        completionTask = Task { [weak self] in
            defer { self?.completionTask = nil }
            let due = await store.dueCandidates(matching: query, limit: budget)
            guard !due.isEmpty else { return }
            let done = await completer.complete(due)
            if !done.isEmpty { self?.revision &+= 1 }
        }
    }

    /// Test hook: wait for a search-triggered completion to finish.
    func waitForCompletion() async { await completionTask?.value }

    // MARK: Mapping

    static func entry(_ item: LinkedCompletedRecipe) -> RecipeDatabaseEntry {
        let row = item.row
        if let image = UIImage(data: item.photo) {
            // Display uses the verified local bytes; the app's image loader never needs to go
            // back to the publisher for this photo.
            ImageCache.shared.store(image, for: item.completion.photoURL)
        }
        var seen = Set<String>()
        let tags = (row.tags + row.categories + [row.cuisine]).filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
        return RecipeDatabaseEntry(
            id: stableUUID(row.id),
            title: row.title,
            description: "",
            sourceURL: row.sourceURL,
            sourceName: row.attribution,
            prepTime: row.prepTime,
            cookTime: row.cookTime,
            totalTime: "",
            servings: row.servings.map(String.init) ?? "",
            category: row.categories.first ?? tags.first ?? "",
            cuisine: row.cuisine,
            tags: tags,
            ingredients: row.ingredients,
            steps: item.completion.steps,
            imageURL: item.completion.photoURL,
            author: nil, license: nil,
            imageAttribution: "Photo: \(row.attribution)"
        )
    }

    /// Same FNV-1a derivation the catalogue sync uses for non-UUID ids.
    nonisolated static func stableUUID(_ s: String) -> UUID {
        func fnv1a(_ input: String) -> UInt64 {
            input.utf8.reduce(UInt64(0xcbf29ce484222325)) { ($0 ^ UInt64($1)) &* 0x100000001b3 }
        }
        let hi = fnv1a(s), lo = fnv1a("harvest-salt::" + s)
        var b = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 { b[i] = UInt8((hi >> (8 * UInt64(7 - i))) & 0xff); b[8 + i] = UInt8((lo >> (8 * UInt64(7 - i))) & 0xff) }
        return UUID(uuid: (b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]))
    }
}
