import Foundation
import Observation

enum KitchenWatch {
    static func text(_ value: String, limit: Int) -> String { String(value.trimmingCharacters(in: .whitespacesAndNewlines).prefix(limit)) }
}
enum KitchenWatchDisk {
    static func load<T: Decodable>(_ type: T.Type, name: String) throws -> T? { nil }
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
    static let shared = UNUserNotificationCenter()
    static func current() -> UNUserNotificationCenter { shared }
    var pending = Set<String>()
    var started = Set<String>()
    var held: [String: CheckedContinuation<Void, Error>] = [:]
    func requestAuthorization(options: [Option]) async throws -> Bool { true }
    func add(_ request: UNNotificationRequest) async throws {
        started.insert(request.identifier)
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
