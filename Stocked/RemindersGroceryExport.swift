// RemindersGroceryExport.swift — opt-in, ONE-WAY export of unchecked grocery items to a Reminders
// list named "Stocked Groceries". No import, no two-way sync, no background prompt: access is
// requested only when the user taps "Export now". Reminders created here carry no alarms. "Remove
// export" deletes only the reminders (and the list) this feature created, tracked by identifier.
import EventKit
import SwiftUI

enum RemindersExportStatus: Equatable {
    case idle
    case working
    case done(added: Int, alreadyExported: Int)
    case denied
    case failed(String)
    /// Ownership is kept so the user can retry; `remaining` reminders created by Stocked are still tracked.
    case cannotRemove(remaining: Int, reason: String)
}

@MainActor
@Observable
final class RemindersGroceryExport {
    static let shared = RemindersGroceryExport()
    private init() {}

    private let store = EKEventStore()
    private let mapKey = "stocked.remindersExport.map.v1"           // [groceryItemID: reminderIdentifier]
    private let listKey = "stocked.remindersExport.calendarID.v1"
    private(set) var status: RemindersExportStatus = .idle

    var exportedCount: Int { loadMap().count }

    private func loadMap() -> [String: String] {
        guard let data = UserDefaults.standard.data(forKey: mapKey),
              let m = try? JSONDecoder().decode([String: String].self, from: data) else { return [:] }
        return m
    }
    private func saveMap(_ m: [String: String]) {
        if m.isEmpty { UserDefaults.standard.removeObject(forKey: mapKey); return }
        if let d = try? JSONEncoder().encode(m) { UserDefaults.standard.set(d, forKey: mapKey) }
    }

    private func requestAccess() async -> Bool {
        let current = EKEventStore.authorizationStatus(for: .reminder)
        if current == .fullAccess { return true }
        if current == .denied || current == .restricted { return false }
        return (try? await store.requestFullAccessToReminders()) ?? false
    }

    private func exportCalendar() throws -> EKCalendar {
        if let id = UserDefaults.standard.string(forKey: listKey), let cal = store.calendar(withIdentifier: id) { return cal }
        let cal = EKCalendar(for: .reminder, eventStore: store)
        cal.title = "Stocked Groceries"
        guard let source = store.defaultCalendarForNewReminders()?.source ?? store.sources.first(where: { $0.sourceType == .local })
        else { throw NSError(domain: "Stocked.Reminders", code: 1, userInfo: [NSLocalizedDescriptionKey: "No Reminders account is available."]) }
        cal.source = source
        try store.saveCalendar(cal, commit: true)
        UserDefaults.standard.set(cal.calendarIdentifier, forKey: listKey)
        return cal
    }

    /// Adds reminders for unchecked items not exported before. Never edits or deletes existing ones.
    func export(items: [LocalGroceryItem]) async {
        status = .working
        guard await requestAccess() else { status = .denied; return }
        do {
            let cal = try exportCalendar()
            var map = loadMap()
            var added = 0, already = 0
            for item in items where !item.isChecked {
                let name = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !name.isEmpty else { continue }
                if let rid = map[item.id.uuidString], store.calendarItem(withIdentifier: rid) != nil { already += 1; continue }
                let r = EKReminder(eventStore: store)
                r.calendar = cal
                let detail = item.sizeText.isEmpty ? (item.quantity > 1 ? " × \(item.quantity)" : "") : " (\(item.sizeText))"
                r.title = String((name + detail).prefix(200))
                try store.save(r, commit: false)
                map[item.id.uuidString] = r.calendarItemIdentifier
                added += 1
            }
            try store.commit()
            saveMap(map)
            status = .done(added: added, alreadyExported: already)
        } catch {
            status = .failed(error.localizedDescription)
        }
    }

    /// Deletes only reminders this feature created (tracked IDs). Ownership is forgotten ONLY for IDs that
    /// were removed or are confirmed gone; if access is off or the commit fails, every ID is kept so a later
    /// attempt can still target them. Foreign reminders (including ones the user added to our list) are never touched.
    func removeExport() async {
        let owned = loadMap()
        guard !owned.isEmpty else { status = .idle; return }
        status = .working
        guard EKEventStore.authorizationStatus(for: .reminder) == .fullAccess else {
            status = .cannotRemove(remaining: owned.count,
                                   reason: "Reminders access is off. Allow it in Settings › Privacy & Security › Reminders, then remove again. Stocked still remembers which reminders it created.")
            return
        }
        var removable: [String: EKReminder] = [:], gone: [String] = []
        for (itemID, rid) in owned {
            if let r = store.calendarItem(withIdentifier: rid) as? EKReminder { removable[itemID] = r } else { gone.append(itemID) }
        }
        do {
            for r in removable.values { try store.remove(r, commit: false) }
            try store.commit()
        } catch {
            store.reset()
            status = .cannotRemove(remaining: owned.count, reason: "Couldn't remove them (\(error.localizedDescription)). Stocked still remembers them; try again.")
            return
        }
        var map = owned
        for id in gone + Array(removable.keys) { map[id] = nil }
        saveMap(map)
        if map.isEmpty, let id = UserDefaults.standard.string(forKey: listKey), let cal = store.calendar(withIdentifier: id),
           let left = try? await remainingReminders(in: cal), left == 0 {
            try? store.removeCalendar(cal, commit: true)           // only an empty list we created
            UserDefaults.standard.removeObject(forKey: listKey)
        }
        status = .idle
    }

    private func remainingReminders(in cal: EKCalendar) async throws -> Int {
        let predicate = store.predicateForReminders(in: [cal])
        return await withCheckedContinuation { c in
            store.fetchReminders(matching: predicate) { c.resume(returning: $0?.count ?? 0) }
        }
    }
}

struct RemindersExportSheet: View {
    @Environment(AppSession.self) private var session
    @Environment(\.dismiss) private var dismiss
    private var exporter: RemindersGroceryExport { .shared }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Copies the items you still need to buy into a Reminders list called “Stocked Groceries”. It is one-way: changes you make in Reminders never come back to Stocked, and Stocked never reads your other reminders. Nothing is exported until you tap Export now.")
                        .font(.callout)
                }
                Section {
                    Button("Export now") {
                        Task { await exporter.export(items: session.guestStore.groceryItems) }
                    }
                    .disabled(exporter.status == .working)
                    if exporter.exportedCount > 0 {
                        Button("Remove exported reminders (\(exporter.exportedCount))", role: .destructive) {
                            Task { await exporter.removeExport() }
                        }
                        .disabled(exporter.status == .working)
                    }
                }
                Section("Status") { Text(statusText).accessibilityLabel("Export status: \(statusText)") }
            }
            .navigationTitle("Export to Reminders")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }
    }

    private var statusText: String {
        switch exporter.status {
        case .idle: return "Not exported."
        case .working: return "Working…"
        case .done(let a, let b): return a == 0 && b == 0 ? "Nothing to export." : "Added \(a) reminder\(a == 1 ? "" : "s"); \(b) already exported."
        case .denied: return "Reminders access is off. Allow it in Settings › Privacy & Security › Reminders, then try again."
        case .failed(let m): return "Export failed: \(m)"
        case .cannotRemove(let n, let why): return "Couldn't remove \(n) reminder\(n == 1 ? "" : "s"). \(why)"
        }
    }
}
