// GroceryIntentQueue.swift — durable hand-off from the "Add to Stocked groceries" App Intent (which
// runs outside the hydrated store) to the grocery list.
//
// Causality, not quantities: every request owns a stable `id` AND a pre-assigned `rowID`. Applying a
// request appends exactly one NEW row carrying that `rowID`, so "this request was applied" means
// "a row with this rowID exists", never "some matching total went up". The per-key JSON store cannot
// commit the list and this queue atomically, so an interrupted state that cannot be proven is moved to
// `needsReview` and stays visible until the user explicitly retries or discards it. Nothing is ever
// acknowledged, expired or dropped silently. Same key as before; entries only gained optional fields,
// and older entries decode as plain pending requests.
import Foundation

nonisolated enum GroceryIntentState: String, Codable, Sendable {
    case pending        // queued, not yet attempted
    case applying       // write-ahead record: `rowID` is about to be (or was) written
    case needsReview    // ambiguous, refused, expired or invalid: waits for the user
}

nonisolated enum GroceryIntentReason: String, Codable, Sendable {
    case interrupted    // relaunch found an `applying` request whose row is not on the list
    case roleRefused    // household role cannot add grocery items
    case expired        // queued longer than `maxAge`
    case invalid        // text could not be read as a grocery item
    case writeRejected  // the store reverted the write
    case flushFailed    // written in memory but the save to disk failed
}

nonisolated struct PendingGroceryAdd: Codable, Equatable, Sendable, Identifiable {
    var id: UUID
    var name: String
    var queuedAt: TimeInterval
    var rowID: UUID
    var state: GroceryIntentState
    var reason: GroceryIntentReason?

    init(id: UUID = UUID(), name: String, queuedAt: TimeInterval, rowID: UUID = UUID(),
         state: GroceryIntentState = .pending, reason: GroceryIntentReason? = nil) {
        self.id = id; self.name = name; self.queuedAt = queuedAt; self.rowID = rowID; self.state = state; self.reason = reason
    }

    private enum CodingKeys: String, CodingKey { case id, name, queuedAt, rowID, state, reason }
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        queuedAt = try c.decodeIfPresent(Double.self, forKey: .queuedAt) ?? 0
        rowID = try c.decodeIfPresent(UUID.self, forKey: .rowID) ?? UUID()
        state = try c.decodeIfPresent(GroceryIntentState.self, forKey: .state) ?? .pending
        reason = try c.decodeIfPresent(GroceryIntentReason.self, forKey: .reason)
    }
}

nonisolated enum GroceryIntentQueue {
    static let key = "stocked.pendingGroceryAdds.v1"
    static let maxEntries = 50
    static let maxNameLength = 120
    static let maxAge: TimeInterval = 7 * 86_400

    static func load(_ defaults: UserDefaults = .standard) -> [PendingGroceryAdd] {
        guard let data = defaults.data(forKey: key),
              let list = try? JSONDecoder().decode([PendingGroceryAdd].self, from: data) else { return [] }
        return list
    }

    @discardableResult
    static func save(_ list: [PendingGroceryAdd], _ defaults: UserDefaults = .standard) -> Bool {
        if list.isEmpty {
            defaults.removeObject(forKey: key)
            NotificationCenter.default.post(name: .groceryIntentQueueChanged, object: nil)
            return true
        }
        guard let data = try? JSONEncoder().encode(list) else { return false }
        defaults.set(data, forKey: key)
        NotificationCenter.default.post(name: .groceryIntentQueueChanged, object: nil)
        return true
    }

    /// Returns nil for blank/oversized input or a full queue (the caller tells the user honestly).
    @discardableResult
    static func enqueue(name raw: String, now: Date = Date(), id: UUID = UUID(), rowID: UUID = UUID(),
                        defaults: UserDefaults = .standard) -> PendingGroceryAdd? {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name.count <= maxNameLength else { return nil }
        var list = load(defaults)
        guard list.count < maxEntries else { return nil }
        let entry = PendingGroceryAdd(id: id, name: name, queuedAt: now.timeIntervalSince1970, rowID: rowID)
        list.append(entry)
        return save(list, defaults) ? entry : nil
    }

    /// Persists the new state before anything depends on it (write-ahead).
    @discardableResult
    static func update(id: UUID, state: GroceryIntentState, reason: GroceryIntentReason? = nil, newRowID: UUID? = nil,
                       defaults: UserDefaults = .standard) -> Bool {
        var list = load(defaults)
        guard let i = list.firstIndex(where: { $0.id == id }) else { return false }
        list[i].state = state; list[i].reason = reason
        if let newRowID { list[i].rowID = newRowID }
        return save(list, defaults)
    }

    /// Removes an entry. Called ONLY after the row reached disk, or when the user explicitly discards.
    static func remove(ids: Set<UUID>, defaults: UserDefaults = .standard) {
        guard !ids.isEmpty else { return }
        save(load(defaults).filter { !ids.contains($0.id) }, defaults)
    }

    /// Only an explicit user retry renews expiry. It retains the request identity and retains its
    /// causal row when present; a missing row gets a new causal row id for the next write-ahead pass.
    @discardableResult
    static func retry(id: UUID, rowIDsOnList: Set<UUID>, now: Date = Date(),
                      defaults: UserDefaults = .standard) -> Bool {
        var list = load(defaults)
        guard let i = list.firstIndex(where: { $0.id == id }) else { return false }
        list[i].state = .pending
        list[i].reason = nil
        list[i].queuedAt = now.timeIntervalSince1970
        if !rowIDsOnList.contains(list[i].rowID) { list[i].rowID = UUID() }
        return save(list, defaults)
    }

    static func isExpired(_ entry: PendingGroceryAdd, now: Date = Date()) -> Bool {
        now.timeIntervalSince1970 - entry.queuedAt > maxAge
    }

    /// What a relaunch may conclude about an `applying` request. Only the request's own row is evidence.
    enum Recovery: Equatable { case applied, needsReview }
    static func recover(_ entry: PendingGroceryAdd, rowIDsOnList: Set<UUID>) -> Recovery {
        rowIDsOnList.contains(entry.rowID) ? .applied : .needsReview
    }
}

nonisolated extension Notification.Name {
    /// Queue persistence changed. Review UI observes this rather than relying on grocery revision or time.
    static let groceryIntentQueueChanged = Notification.Name("stocked.groceryIntentQueueChanged")
}
