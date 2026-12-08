// LoginView.swift — Entry screen with Sign in with Apple + name entry
import SwiftUI
import AuthenticationServices
import Combine

struct LoginView: View {
    @Environment(AppSession.self) var session
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.stockedLayout) private var layoutMetrics
    @State private var name      = ""
    @State private var animateIn = false
    @State private var appleError: String? = nil

    private var trimmedName: String { name.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        ZStack {
            session.themeBgColor.ignoresSafeArea()
            // A readable form scrolls when the keyboard or larger text needs room.
            ScrollView {
            VStack(spacing: 0) {

                // Logo
                VStack(spacing: 10) {
                    StockedWordmark(size: 52)
                    Text("Find meals you can make with what you have")
                        .scaledFont(14, weight: .light, design: .serif)
                        .foregroundStyle(session.themeSecondaryText)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }
                .opacity(animateIn ? 1 : 0).offset(y: animateIn ? 0 : 16)
                .padding(.bottom, 24)

                // Sign in with Apple — overlay approach avoids NSAutoresizingMaskLayoutConstraint conflict
                Color.clear
                    .frame(maxWidth: 375)   // Apple's internal cap — match it to prevent NSLayoutConstraint conflict on iPad
                    .frame(height: 54)
                    .overlay {
                        SignInWithAppleButton(.signIn,
                            onRequest: { request in
                                request.requestedScopes = [.fullName, .email]
                            },
                            onCompletion: { result in
                                handleAppleSignIn(result)
                            }
                        )
                        .signInWithAppleButtonStyle(session.isDarkMode ? .whiteOutline : .black)
                        .allowsHitTesting(true)
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 27))
                    .padding(.horizontal, 32)
                    .frame(maxWidth: .infinity)   // centre on iPad
                    .opacity(animateIn ? 1 : 0)
                    .padding(.bottom, 16)

                // Divider
                HStack {
                    Rectangle().fill(session.themeSecondaryText.opacity(0.30)).frame(height: 1)
                    Text("or").scaledFont(13).foregroundStyle(session.themeSecondaryText).padding(.horizontal, 12)
                    Rectangle().fill(session.themeSecondaryText.opacity(0.30)).frame(height: 1)
                }
                .padding(.horizontal, 32).padding(.bottom, 16)
                .opacity(animateIn ? 1 : 0)

                VStack(alignment: .leading, spacing: 6) {
                    Text("Name")
                        .scaledFont(13, weight: .semibold)
                        .foregroundStyle(session.themeTextColor)
                        .accessibilityHidden(true)
                    TextField("Your name", text: $name)
                        .scaledFont(16)
                        .foregroundStyle(session.themeTextColor)
                        .textContentType(.givenName)
                        .autocorrectionDisabled()
                        .accessibilityLabel("Name")
                        .accessibilityIdentifier("stocked.login.name")
                        .frame(minHeight: layoutMetrics.minimumControlHeight)
                    Rectangle().fill(session.themeSecondaryText.opacity(0.30)).frame(height: 1)
                        .accessibilityHidden(true)
                }
                .padding(.horizontal, 32)
                .opacity(animateIn ? 1 : 0)
                .padding(.bottom, 20)

                // Guest path — requires a name. This and Sign in with Apple are the ONLY two
                // ways past this screen; the old "Continue without a name" bypass is removed.
                Button {
                    session.enterKitchen(name: name)
                } label: {
                    Text("Continue as Guest")
                        .scaledFont(16, weight: .semibold)
                        .foregroundStyle(trimmedName.isEmpty ? session.themeSecondaryText : Color.stockedWhite)
                        .frame(maxWidth: .infinity, minHeight: layoutMetrics.minimumControlHeight)
                        .padding(.vertical, 10)
                        .background(trimmedName.isEmpty ? session.themeCardColor : Color.stockedCharcoal)
                        .clipShape(Capsule())
                }
                .disabled(trimmedName.isEmpty)
                .padding(.horizontal, 32)
                .opacity(animateIn ? 1 : 0)
                .padding(.bottom, 10)

                Text("Guest mode keeps your kitchen on this device.")
                    .scaledFont(12)
                    .foregroundStyle(session.themeSecondaryText)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 40)
                    .opacity(animateIn ? 1 : 0)

                if let err = appleError {
                    Text(err).scaledFont(12).foregroundStyle(Color.stockedErrorInk)
                        .padding(.top, 8).multilineTextAlignment(.center)
                        .padding(.horizontal, 32)
                }

                // Legal links — shown at account creation (App Store guideline 5.1.1).
                HStack(spacing: 6) {
                    Button("Privacy Policy") { if let u = URL(string: BuildConfig.privacyURL) { openURL(u) } }
                    Text("·").foregroundStyle(session.themeTextColor.opacity(0.7))
                    Button("Terms") { if let u = URL(string: BuildConfig.termsURL) { openURL(u) } }
                }
                .scaledFont(11)
                .tint(session.themeTextColor.opacity(0.5))
                .padding(.top, 10)
                .opacity(animateIn ? 1 : 0)
            }
            .padding(.vertical, 24)
            .frame(maxWidth: 480)
            .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .onAppear {
            if reduceMotion { animateIn = true }
            else { withAnimation(.easeOut(duration: 0.22)) { animateIn = true } }
        }
        .alert("Keep your saved kitchen?", isPresented: migrationBinding) {
            Button("Keep Saved Items") { session.resolveSignInMigration(keepGuestData: true) }
            Button("Start Empty", role: .destructive) {
                session.resolveSignInMigration(keepGuestData: false)
            }
        } message: {
            Text("Bring the items you saved as a guest into your account, or start with an empty kitchen.")
        }
    }

    // Two-way binding so the alert can dismiss itself; writing false clears the pending flag
    // without taking a migration action (used only if the alert is dismissed by other means).
    private var migrationBinding: Binding<Bool> {
        Binding(
            get: { session.pendingSignInMigration },
            set: { if !$0 { session.pendingSignInMigration = false } }
        )
    }

    private func handleAppleSignIn(_ result: Result<ASAuthorization, Error>) {
        switch result {
        case .success(let auth):
            guard let cred = auth.credential as? ASAuthorizationAppleIDCredential else { return }
            let userID    = cred.user
            // Upgrade the Worker session from guest → Apple-verified using this sign-in's
            // identity token (best-effort; the app keeps working if the Worker is unreachable).
            let appleJWT = cred.identityToken.flatMap { String(data: $0, encoding: .utf8) }
            Task { await StockedSession.shared.setAppleIdentityToken(appleJWT) }
            // Apple only includes fullName/email on the FIRST authorization for a given Apple
            // ID; on every later sign-in they're nil. Capture everything Apple sends into the
            // per-Apple-ID vault, then read the merged profile back. Because the vault is keyed
            // to the Apple ID, sign-out can wipe the active profile completely while a returning
            // user still gets their real name and email restored here.
            let freshFirst = cred.fullName?.givenName?.trimmingCharacters(in: .whitespaces) ?? ""
            let freshFull: String = {
                guard let n = cred.fullName else { return "" }
                return [n.givenName, n.familyName]
                    .compactMap { $0?.trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }.joined(separator: " ")
            }()
            let freshEmail = cred.email?.trimmingCharacters(in: .whitespaces) ?? ""
            AppleProfileVault.remember(userID: userID, firstName: freshFirst,
                                       fullName: freshFull, email: freshEmail)
            let stored = AppleProfileVault.profile(for: userID)

            let firstName = freshFirst.isEmpty ? (stored?.firstName ?? "") : freshFirst
            // Keep the legacy single-name cache in step for anything still reading it.
            if !firstName.isEmpty {
                UserDefaults.standard.set(firstName, forKey: DBKey.appleFirstName.rawValue)
            }

            // FR-03 FIX: don't silently fall back to "Chef" (or a random private-relay email
            // prefix) when Apple gives no name. Register with whatever real first name we have
            // (from this auth or the Keychain vault); if that's empty, flag the name-entry prompt
            // so RootView asks the user directly. A non-relay email prefix is still an acceptable
            // greeting, so only prompt when we have neither a name nor a real email.
            let realEmail = (freshEmail.isEmpty ? (stored?.email ?? "") : freshEmail)
            let isPrivateRelay = realEmail.hasSuffix("@privaterelay.appleid.com")
            let emailPrefix = (realEmail.isEmpty || isPrivateRelay) ? "" : (realEmail.components(separatedBy: "@").first ?? "")
            let displayName = firstName.isEmpty ? emailPrefix : firstName

            // Detect whether the user already has local guest data BEFORE we register the
            // account, so signIn() can flag the migrate-vs-discard prompt.
            let hadGuestData = !session.guestStore.inventoryItems.isEmpty
                            || !session.guestStore.groceryItems.isEmpty
                            || !session.guestStore.userRecipes.isEmpty

            // Register the account (accountType -> .registered, sync enabled, wasGuest cleared).
            // The old code called enterKitchen(), which forced accountType back to .guest.
            session.signIn(appleUserID: userID, name: displayName, hadGuestData: hadGuestData)

            // Ask for a name when we couldn't derive a real one from Apple.
            if displayName.trimmingCharacters(in: .whitespaces).isEmpty {
                session.pendingAppleNamePrompt = true
            }

            // FR-01 FIX (point 4): do NOT auto-restore. If this device has no local data and the
            // Apple ID has an iCloud backup, OFFER to restore — RootView prompts, and only a "yes"
            // pulls it. When local guest data exists, the migrate/discard prompt handles that
            // instead; the user can still restore later from Settings.
            if !hadGuestData {
                // transferManager is session-owned, so the async task isn't orphaned.
                Task { @MainActor in
                    if await session.transferManager.latestBackupExists() {
                        session.pendingICloudRestoreOffer = true
                    }
                }
            }

        case .failure(let error):
            let nsErr = error as NSError
            // Code 1001 = user cancelled — don't show error for that
            if nsErr.code != 1001 {
                appleError = "Sign in failed: \(error.localizedDescription)"
            }
        }
    }
}

#Preview { LoginView().environment(AppSession()) }
