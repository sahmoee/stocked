// NotificationPermissionCoordinator.swift — single, presentation-safe permission ask.
//
// System permission UI must never be requested from launch restoration, migrations, or a
// property observer. iOS can queue a request made before the first active key window; the app
// then appears blank while the dialog does not become visible until a later activation.

import Foundation
import UIKit
@preconcurrency import UserNotifications

@MainActor
enum NotificationPermissionCoordinator {

    private static var promptTask: Task<Void, Never>?

    /// Ask only when someone enables a reminder, not during sign-in or setup.
    static func promptFromUserAction() {
        promptTask?.cancel()
        promptTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }

            // Do not ask until UIKit has an active scene and a key window. Retry briefly rather
            // than issuing a request that iOS may park behind an active presentation.
            for _ in 0..<40 {
                if canPresentSystemPrompt { break }
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled else { return }
            }
            guard canPresentSystemPrompt else { return }

            let center = UNUserNotificationCenter.current()
            let settings = await center.notificationSettings()
            guard !Task.isCancelled, canPresentSystemPrompt,
                  settings.authorizationStatus == .notDetermined else { return }
            _ = try? await center.requestAuthorization(options: [.alert, .sound, .badge])
        }
    }

    /// Ready only with an active key window AND nothing presented over it. Requesting the
    /// system dialog while a SwiftUI alert (e.g. the post-sign-in "Restore your Stocked data?"
    /// prompt) or sheet is up made the two presentations collide; the onboarding hand-off to
    /// Home could then render blank until the app was relaunched.
    private static var canPresentSystemPrompt: Bool {
        guard UIApplication.shared.applicationState == .active else { return false }
        guard let key = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .filter({ $0.activationState == .foregroundActive })
            .flatMap(\.windows)
            .first(where: \.isKeyWindow) else { return false }
        return key.rootViewController?.presentedViewController == nil
    }

    /// Runs body only when notifications are already authorized (or provisional). It never
    /// requests permission and is therefore safe for launch/background rescheduling.
    static func ifAuthorized(_ body: @escaping @MainActor () -> Void) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional, .ephemeral:
                Task { @MainActor in body() }
            default:
                break
            }
        }
    }
}
