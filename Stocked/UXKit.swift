// UXKit.swift — Shared, app-wide UX building blocks introduced in the Build 128 polish pass.
//
// Everything here is additive and reusable so individual screens don't each reinvent
// toasts, count-up numbers, pulses, or step markers. Pieces:
//   • ToastCenter / StockedToastOverlay / .stockedToasts()  — app-wide confirm + undo toasts (#11, #13)
//   • .pulseOnChange(_:)                                     — quick scale/flash when a value changes (#4)
//   • StepIndicator                                          — "step N of M" dots for flows (#8)
//   • Color.appSubtextStrong(_:)                             — WCAG-AA-friendlier muted text (#15)
//   • .stockedCard(...)                                      — one elevation language for tappable cards (#17)
//
// Design language matches the existing in-app toasts (charcoal capsule, gold accent,
// bottom placement) so nothing looks out of place.

import SwiftUI

// MARK: - Toast model

enum StockedToastStyle: Equatable {
    case success     // green check — something completed
    case info        // gold dot — neutral status / the app did something for you
    case undo        // trash + Undo action
    case warning     // orange triangle — an error/failure notice (never a green check)

    var icon: String {
        switch self {
        case .success: return "checkmark.circle.fill"
        case .info:    return "info.circle"
        case .undo:    return "trash"
        case .warning: return "exclamationmark.triangle.fill"
        }
    }
    var tint: Color {
        switch self {
        case .success: return .stockedGreen
        case .info:    return .stockedGold
        case .undo:    return .stockedWhite
        case .warning: return .orange
        }
    }
}

struct StockedToast: Identifiable, Equatable {
    let id = UUID()
    var message: String
    var style: StockedToastStyle
    var undoTitle: String = "Undo"
    var localAddPendingOperationIDs: Set<UUID>? = nil
    var isLocalAdd: Bool { localAddPendingOperationIDs != nil }
    // Stored as an optional box so Equatable still works (closures aren't Equatable).
    fileprivate var action: ActionBox? = nil

    static func == (lhs: StockedToast, rhs: StockedToast) -> Bool { lhs.id == rhs.id }
}

// Wrapper so we can keep a closure on an Equatable value type.
fileprivate final class ActionBox {
    nonisolated deinit {}
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}

// MARK: - Toast center (app-wide)
// Injected once at the app root via .environment(ToastCenter.shared) and surfaced by
// .stockedToasts(). Any view can call ToastCenter.shared.success("…") etc.

@Observable
final class ToastCenter {
    nonisolated deinit {}
    static let shared = ToastCenter()
    private init() {}

    private(set) var current: StockedToast? = nil
    private var dismissTask: Task<Void, Never>? = nil
    @ObservationIgnored private var animatedLocalAddID: UUID?

    /// A neutral confirmation that the app did something on the user's behalf (#13).
    func info(_ message: String, duration: Double = 2.4) {
        present(StockedToast(message: message, style: .info), duration: duration)
    }

    /// A success confirmation (e.g. saved, added, completed).
    func success(_ message: String, duration: Double = 2.4) {
        present(StockedToast(message: message, style: .success), duration: duration)
    }

    /// Something went wrong but the app is fine (network failures, server hiccups).
    /// Orange triangle instead of the green check, so errors never look like wins.
    func warning(_ message: String, duration: Double = 3.0) {
        present(StockedToast(message: message, style: .warning), duration: duration)
    }

    /// A destructive action with an Undo affordance (#11). The action runs if the user taps Undo.
    func undo(_ message: String, title: String = "Undo",
              duration: Double = StockedUI.undoToastDuration,
              onUndo: @escaping () -> Void) {
        present(StockedToast(message: message, style: .undo, undoTitle: title,
                             action: ActionBox(onUndo)), duration: duration)
    }

    func itemAdded(_ message: String, pendingOperationIDs: Set<UUID>,
                   onUndo: @escaping () -> Void) {
        present(StockedToast(message: message, style: .undo,
                             localAddPendingOperationIDs: pendingOperationIDs, action: ActionBox(onUndo)),
                duration: StockedUI.undoToastDuration)
    }

    func claimLocalAddAnimation(id: UUID) -> Bool {
        guard current?.id == id, animatedLocalAddID != id else { return false }
        animatedLocalAddID = id
        return true
    }

    func dismiss() {
        dismissTask?.cancel()
        // Clear the toast quickly without changing how long its action stays available.
        withAnimation(current?.isLocalAdd == true ? nil : StockedMotion.ui(.press)) {
            current = nil
        }
    }

    func performUndo() {
        guard let toast = current, let action = toast.action else { return }
        action.run()
        // The undo can be rejected by a newer shared edit and replace this toast
        // with an explanation. Leave the replacement and its timer alone.
        guard current?.id == toast.id else { return }
        HapticManager.success()
        dismiss()
    }

    private func present(_ toast: StockedToast, duration: Double) {
        dismissTask?.cancel()
        withAnimation(toast.isLocalAdd ? nil : StockedMotion.ui(.navigation)) {
            current = toast
        }
        if toast.style == .success || toast.isLocalAdd { HapticManager.success() }
        else { HapticManager.light() }
        announceAccessibilityStatus(toast.style == .undo ? "\(toast.message). Undo available." : toast.message)
        dismissTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: UInt64(duration * 1_000_000_000))
            guard !Task.isCancelled else { return }
            // Only auto-dismiss if it's still the same toast.
            if current?.id == toast.id { dismiss() }
        }
    }
}

// MARK: - Toast overlay + modifier

struct StockedToastOverlay: View {
    @Environment(ToastCenter.self) private var center
    @Environment(\.stockedLayout) private var layout
    /// Bottom inset so the toast clears the global bottom navigation.
    var bottomInset: CGFloat = StockedUI.navHeight + 52

    var body: some View {
        if let toast = center.current {
                let arrangement = layout.isAccessibilityText
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                    : AnyLayout(HStackLayout(alignment: .center, spacing: 12))
                arrangement {
                    if toast.isLocalAdd {
                        StockedLocalAddCheckmark(toastID: toast.id)
                    } else {
                        Image(systemName: toast.style.icon)
                            .scaledFont(15, weight: .semibold)
                            .foregroundStyle(toast.style == .undo ? Color.stockedWhite.opacity(0.7) : toast.style.tint)
                            .a11yDecorative()
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text(toast.message)
                            .scaledFont(13, weight: .semibold)
                            .foregroundStyle(.white)
                            .fixedSize(horizontal: false, vertical: true)
                        if let ids = toast.localAddPendingOperationIDs, !ids.isEmpty {
                            StockedLocalAddSyncStatus(operationIDs: ids)
                        }
                    }
                    if toast.style == .undo {
                        Button { center.performUndo() } label: {
                            Text(toast.undoTitle)
                                .scaledFont(13, weight: .bold)
                                .foregroundStyle(Color.stockedGoldDark)
                                .padding(.horizontal, 6)
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(StockedTactileButtonStyle())
                        .a11yButton(toast.undoTitle, hint: "Reverses the last action")
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, toast.style == .undo ? (layout.isAccessibilityText ? 12 : 2) : 11)
                .stockedLift(RoundedRectangle(cornerRadius: 18, style: .continuous),
                             fill: .stockedCharcoal, elevation: .featured, dark: true)
                .padding(.horizontal, 24)
                .padding(.bottom, bottomInset)
                .transition(.stockedMove(edge: .bottom).combined(with: .opacity))
                .accessibilityElement(children: toast.style == .undo ? .contain : .combine)
                .allowsHitTesting(toast.style == .undo)
        }
    }
}

private struct StockedLocalAddCheckmark: View {
    @Environment(ToastCenter.self) private var center
    @Environment(\.stockedMotion) private var motion
    let toastID: UUID
    @State private var effectTrigger = 0

    var body: some View {
        Image(systemName: "checkmark.circle.fill")
            .scaledFont(15, weight: .semibold)
            .foregroundStyle(Color.stockedGreen)
            .symbolEffect(.bounce, options: .nonRepeating, value: effectTrigger)
            .a11yDecorative()
            .task(id: toastID) {
                guard !Task.isCancelled, motion.permitsDecorativeMotion,
                      center.claimLocalAddAnimation(id: toastID) else { return }
                effectTrigger += 1
            }
    }
}

/// Only the exact outstanding operations created by this save can display a sync status.
/// Acknowledgment, removal, or coalescing clears the hint without claiming delivery.
private struct StockedLocalAddSyncStatus: View {
    let operationIDs: Set<UUID>

    var body: some View {
        if HouseholdSync.shared.pendingOps.contains(where: { operationIDs.contains($0.id) }) {
            Text("Household sync pending")
                .scaledFont(12)
                .foregroundStyle(Color.white.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

extension View {
    /// Adds the app-wide toast overlay. Apply once near the root of the live shell.
    func stockedToasts(bottomInset: CGFloat = StockedUI.navHeight + 52) -> some View {
        overlay(alignment: .bottom) {
            StockedToastOverlay(bottomInset: bottomInset).environment(ToastCenter.shared)
        }
    }
}

// MARK: - Count-up number (#4)
// Animates between integer values using SwiftUI's numeric content transition, with a
// brief tint flash on change. Reduce-Motion safe.

// MARK: - Pulse on change (#4)
// A subtle scale bump whenever an Equatable value changes — good for chips/badges.

private struct PulseOnChange<V: Equatable>: ViewModifier {
    @Environment(\.stockedMotion) private var motion
    let value: V
    @State private var scale: CGFloat = 1

    func body(content: Content) -> some View {
        content
            .scaleEffect(scale)
            .onChange(of: value) { _, _ in
                guard motion.permitsDecorativeMotion else { return }
                motion.animate(.press, intent: .decorative) { scale = 1.06 }
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 180_000_000)
                    guard !Task.isCancelled else { return }
                    motion.animate(.selection, intent: .decorative) { scale = 1 }
                }
            }
    }
}

extension View {
    func pulseOnChange<V: Equatable>(_ value: V) -> some View { modifier(PulseOnChange(value: value)) }
}

// MARK: - Step indicator (#8)
// A small "Step N of M" with dots, for multi-step flows (e.g. cook → serving → plan).

struct StepIndicator: View {
    @Environment(\.stockedMotion) private var motion
    let current: Int   // 1-based
    let total: Int
    var tint: Color = .stockedGold
    var dim: Color = .stockedCharcoal

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 6) {
                ForEach(1...max(total, 1), id: \.self) { i in
                    Capsule()
                        .fill(i <= current ? tint : dim.opacity(0.18))
                        .frame(width: i == current ? 18 : 7, height: 7)
                        .animation(motion.animation(.selection, intent: .spatial), value: current)
                }
            }
            Text("Step \(current) of \(total)")
                .scaledFont(11, weight: .semibold)
                .foregroundStyle(dim.opacity(0.7))
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Step \(current) of \(total)")
    }
}

// MARK: - Contrast-safe muted text (#15)
// The old muted text used opacity 0.55–0.6 over the tan background, which can fall below
// the WCAG-AA 4.5:1 body-text ratio. These tokens use denser values that read clearly in
// both modes while staying visually "secondary".

extension Color {
    /// Higher-contrast secondary/label text for body copy on the app background.
    static func appSubtextStrong(_ dark: Bool) -> Color {
        dark ? Color.darkLabel.opacity(0.72)
             : Color.stockedBlack.opacity(0.72)
    }
}

// MARK: - One elevation language for cards (#17)
// A single, consistent "tappable surface" treatment so users learn what's interactive by
// sight. Use .stockedCard() on grouped content instead of ad-hoc background+shadow combos.

private struct StockedCardModifier: ViewModifier {
    @Environment(\.colorSchemeContrast) private var accessibilityContrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.stockedLayout) private var layout
    var isDark: Bool
    var padding: CGFloat
    var radius: CGFloat

    func body(content: Content) -> some View {
        content
            .padding(max(padding, layout.surfaceContentPadding))
            .background(isDark ? Color.darkElevatedSurface :
                Color.lightSurface.opacity(reduceTransparency ? 1 : 0.88))
            .clipShape(RoundedRectangle(cornerRadius: max(radius, layout.surfaceCornerRadius), style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: max(radius, layout.surfaceCornerRadius), style: .continuous)
                    .stroke((accessibilityContrast == .increased ? Color.appSecondary(isDark) : StockedPastel.border(isDark)),
                        lineWidth: accessibilityContrast == .increased ? 2 : 0.75)
            )
            .shadow(color: .black.opacity(isDark ? 0.30 : 0.06), radius: 8, y: 3)
    }
}

extension View {
    func stockedCard(isDark: Bool, padding: CGFloat = StockedSpacing.md, radius: CGFloat = StockedUI.cornerRadiusLg) -> some View {
        modifier(StockedCardModifier(isDark: isDark, padding: padding, radius: radius))
    }
}

// MARK: - Minimal interactive-surface language
private struct StockedInteractiveSurfaceModifier: ViewModifier {
    @Environment(AppSession.self) private var session
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.stockedLayout) private var layout

    func body(content: Content) -> some View {
        content
            .frame(minWidth: 44, minHeight: layout.minimumControlHeight)
            .padding(.horizontal, max(0, (layout.controlHorizontalPadding - 12) / 2))
            .contentShape(RoundedRectangle(cornerRadius: layout.controlCornerRadius))
            .overlay {
                RoundedRectangle(cornerRadius: layout.controlCornerRadius)
                    .stroke(session.themeContrastAccent.opacity(contrast == .increased ? 0.72 : 0.30),
                            lineWidth: contrast == .increased ? 2 : 1)
            }
            .hoverEffect(.highlight)
    }
}

extension View {
    func stockedInteractiveSurface() -> some View { modifier(StockedInteractiveSurfaceModifier()) }
}

// MARK: - Horizontal scroll settling
// Every horizontal rail opts into view-aligned targets and size-aware bounce. This prevents
// carousels from stopping between cards or remaining overscrolled with empty trailing space.
private struct StockedCardRailBehaviorModifier: ViewModifier {
    @Environment(\.stockedScrollActivity) private var parentActivity
    @State private var activity = StockedScrollActivity.idle

    private var effectiveActivity: StockedScrollActivity {
        if activity.isScrolling { return activity }
        if parentActivity.isScrolling { return parentActivity }
        return activity
    }

    func body(content: Content) -> some View {
        content
            .stockedRailSnapping()
            .stockedTrackScrollActivity($activity)
            .environment(\.stockedScrollActivity, effectiveActivity)
    }
}

extension View {
    func stockedScrollTargetLayout() -> some View {
        stockedSnapTargetLayout()
    }

    func stockedHorizontalSnap() -> some View {
        stockedChipRailSnapping()
    }

    /// One complete leading-aligned card per gesture for visual carousels. Compact
    /// chip/filter rails retain multi-item flicking through `stockedHorizontalSnap`.
    func stockedCardRailSnap() -> some View {
        modifier(StockedCardRailBehaviorModifier())
    }
}

// MARK: - Icon-only buttons (accessibility)
extension View {
    /// For icon-only buttons: a 44-pt hit area without changing the visual layout, plus a
    /// spoken name ("minus circle, button" told VoiceOver users nothing about the action).
    func stockedIconButton(_ label: LocalizedStringKey) -> some View {
        self.frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
            .accessibilityLabel(Text(label))
    }
}
