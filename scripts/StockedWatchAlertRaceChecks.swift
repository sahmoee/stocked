import Foundation
import Observation

enum KitchenWatch {
    static func text(_ value: String, limit: Int) -> String { String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit)) }
}
@MainActor enum KitchenWatchDisk {
    static var fixture: KitchenWatchTimerState?
    static func load<T: Decodable>(_ type: T.Type, name: String) throws -> T? { fixture as? T }
    static func save<T: Encodable>(_ value: T, name: String) throws {}
}
@MainActor final class UNMutableNotificationContent {
    enum Sound { case `default` }
    var title = ""; var body = ""; var sound: Sound?
}
struct UNTimeIntervalNotificationTrigger { let timeInterval: Double; let repeats: Bool }
@MainActor struct UNNotificationRequest {
    let identifier: String
    let content: UNMutableNotificationContent
    let trigger: UNTimeIntervalNotificationTrigger
}
@MainActor final class UNUserNotificationCenter {
    enum Option { case alert, sound }
    enum Failure: Error { case stale }
    enum Authorization { case authorized, provisional, denied, notDetermined }
    struct Settings { var authorizationStatus: Authorization }
    struct Pending { var identifier: String }
    var authorization = Authorization.authorized
    var authorizationPrompts = 0
    var pendingChecks = 0
    var addCount: [String: Int] = [:]
    static let shared = UNUserNotificationCenter()
    static func current() -> UNUserNotificationCenter { shared }
    var pending = Set<String>()
    var started = Set<String>()
    var held: [String: CheckedContinuation<Void, Error>] = [:]
    func requestAuthorization(options: [Option]) async throws -> Bool {
        authorizationPrompts += 1
        return true
    }
    func notificationSettings() async -> Settings { Settings(authorizationStatus: authorization) }
    func pendingNotificationRequests() async -> [Pending] {
        pendingChecks += 1
        return pending.map { Pending(identifier: $0) }
    }
    func add(_ request: UNNotificationRequest) async throws {
        started.insert(request.identifier)
        addCount[request.identifier, default: 0] += 1
        try await withCheckedThrowingContinuation { held[request.identifier] = $0 }
        pending.insert(request.identifier)
    }
    func release(_ id: String, fail: Bool = false) {
        guard let continuation = held.removeValue(forKey: id) else { fatalError("No pending fake request") }
        if fail { continuation.resume(throwing: Failure.stale) } else { continuation.resume() }
    }
    func removePendingNotificationRequests(withIdentifiers ids: [String]) { pending.subtract(ids) }
}
@main struct AlertRaceHarness {
    @MainActor static func wait(_ reason: String, until ready: () -> Bool) async {
        for _ in 0..<1000 { if ready() { return }; await Task.yield() }
        FileHandle.standardError.write(Data("Timed out waiting for \(reason)\n".utf8)); exit(31)
    }
    @MainActor static func main() async {
        let center = UNUserNotificationCenter.shared
        let future = KitchenWatchTimerState(deadline: Date().addingTimeInterval(120))
        let restoredID = "stocked.watch.timer." + future.id.uuidString
        KitchenWatchDisk.fixture = future
        let restoredTimer = StockedWatchTimer()
        guard restoredTimer.running, restoredTimer.state == future else { exit(20) }
        await wait("missing restored alert scheduled", until: { center.held[restoredID] != nil })
        guard center.authorizationPrompts == 0 else { exit(21) }
        center.release(restoredID)
        await wait("restored alert applied", until: { center.pending.contains(restoredID) })
        let checks = center.pendingChecks
        let withPending = StockedWatchTimer()
        await wait("existing alert checked", until: { center.pendingChecks > checks })
        for _ in 0..<40 { await Task.yield() }
        guard withPending.running, center.addCount[restoredID] == 1, center.authorizationPrompts == 0 else { exit(22) }

        center.pending = []
        center.authorization = .notDetermined
        let denied = StockedWatchTimer()
        await wait("restored timer stays running without permission prompt", until: { denied.notice != nil })
        guard denied.running, center.addCount[restoredID] == 1, center.authorizationPrompts == 0 else { exit(23) }

        center.authorization = .authorized
        let stale = StockedWatchTimer()
        await wait("stale restore is held", until: { center.held[restoredID] != nil })
        stale.pause()
        stale.resume()
        let resumedID = "stocked.watch.timer." + stale.state.id.uuidString
        await wait("resume request is held", until: { center.held[resumedID] != nil })
        center.release(resumedID)
        await wait("resume request applied", until: { center.pending.contains(resumedID) })
        center.release(restoredID)
        for _ in 0..<40 { await Task.yield() }
        guard center.pending == [resumedID], stale.notice == nil else { exit(24) }
        stale.reset()

        let countBeforeInactive = center.started.count
        let checksBeforeInactive = center.pendingChecks
        KitchenWatchDisk.fixture = KitchenWatchTimerState(deadline: Date().addingTimeInterval(-120))
        let expired = StockedWatchTimer()
        KitchenWatchDisk.fixture = KitchenWatchTimerState(deadline: nil, paused: 20)
        let paused = StockedWatchTimer()
        for _ in 0..<40 { await Task.yield() }
        guard expired.finished, !paused.running, paused.remaining == 20,
              center.started.count == countBeforeInactive, center.pendingChecks == checksBeforeInactive else { exit(25) }
        print("Restore repairs the missing alert without requesting permission, reusing pending work, or arming inactive timers.")
        KitchenWatchDisk.fixture = nil
        let timer = StockedWatchTimer()
        func id() -> String { "stocked.watch.timer." + timer.state.id.uuidString }
        timer.start(seconds: 30)
        let old = id()
        await wait("old add held", until: { center.held[old] != nil })
        timer.pause()
        timer.resume()
        let new = id()
        await wait("new add held", until: { center.held[new] != nil })
        center.release(new)
        await wait("new add applied", until: { center.pending.contains(new) })
        center.release(old)
        for _ in 0..<40 { await Task.yield() }
        guard center.pending == [new] else { exit(11) }
        print("An obsolete delayed success cannot survive or remove the resumed alert.")
        timer.pause()
        timer.resume()
        let ignored = id()
        await wait("failure add held", until: { center.held[ignored] != nil })
        timer.reset()
        center.release(ignored, fail: true)
        for _ in 0..<40 { await Task.yield() }
        guard timer.notice == nil else {
            FileHandle.standardError.write(Data("A cancelled prior alert overwrote the current timer notice.\n".utf8)); exit(10)
        }
        timer.start(seconds: 30)
        let current = id()
        await wait("current add held", until: { center.held[current] != nil })
        center.release(current, fail: true)
        await wait("current failure remains visible", until: { timer.notice != nil })
        print("Only a current scheduling failure can update the timer notice.")
    }
}
