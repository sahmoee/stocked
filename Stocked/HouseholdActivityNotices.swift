// HouseholdActivityNotices.swift — opt-in, GENERIC "someone changed the shared list" notice.
//
// Derived only from a CONFIRMED household pull (the merge that actually changed this device's list),
// never from a push payload. The text never names a person, item or quantity. Default OFF; it
// never prompts for notification permission (it only uses permission the user already granted)
// and, when the app is in the foreground, shows an in-app toast instead of a system banner.
import Foundation
import UserNotifications
import UIKit

@MainActor
final class HouseholdActivityNotices {
    static let shared = HouseholdActivityNotices()
    private let enabledKey = "stocked.householdActivityNotices.enabled.v1"
    private var lastPresented = Date.distantPast
    static let minimumInterval: TimeInterval = 600

    var isEnabled: Bool {
        get { UserDefaults.standard.bool(forKey: enabledKey) }          // default false
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    func confirmedGroceryPull(changes: Int, now: Date = Date()) {
        guard isEnabled, changes > 0, now.timeIntervalSince(lastPresented) >= Self.minimumInterval else { return }
        lastPresented = now
        let text = HouseholdActivityDigest.message(changes: changes)
        if UIApplication.shared.applicationState == .active {
            ToastCenter.shared.info(text)
            return
        }
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            guard [.authorized, .provisional, .ephemeral].contains(settings.authorizationStatus) else { return }
            let content = UNMutableNotificationContent()
            content.title = "Stocked"; content.body = text; content.threadIdentifier = "household-activity"
            let request = UNNotificationRequest(identifier: "household-activity", content: content, trigger: nil)
            try? await UNUserNotificationCenter.current().add(request)       // same id replaces, never stacks
        }
    }
}
