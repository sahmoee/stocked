import AuthenticationServices
import SwiftUI

/// Separate, explicit public contribution flow. Editing or saving privately never calls it.
struct RecipeContributionDraftView: View {
    let title: String
    let servings: Int
    let ingredients: [String]
    let steps: [String]
    let sourceURL: String
    @Environment(\.dismiss) private var dismiss
    @Environment(AppSession.self) private var account
    @State private var recipeRights = false
    @State private var agreementAccepted = false
    @State private var session: RecipeContributionTransport.Session?
    @State private var receipt: RecipeContributionTransport.Receipt?
    @State private var trackingID = ""
    @State private var activity: Task<Void, Never>?
    @State private var message = ""
    @State private var confirmWithdraw = false
    @State private var submissionKey = UUID()

    private var isLinked: Bool { !sourceURL.isEmpty }
    private var featureEnabled: Bool {
        isLinked ? RecipeContributionPolicy.linkedReviewEnabled : RecipeContributionPolicy.reviewDraftEnabled
    }
    private var client: RecipeContributionTransport { .init(enabled: featureEnabled) }

    var body: some View {
        NavigationStack {
            Form {
                Section("Your contribution") {
                    if isLinked {
                        Text("Only the original public link is sent for review. Your edits, notes and photos stay private.")
                        Text(sourceURL)
                    } else {
                        Text("Submitting sends this preview for review. It does not change your private recipe.")
                        Text(title)
                        Text("Servings: \(servings)")
                        Text(ingredients.joined(separator: "\n"))
                        Text(steps.joined(separator: "\n"))
                        Text("Private notes, photos and the original import file are never sent.")
                    }
                }
                Section("Permission") {
                    if !isLinked {
                        Toggle("I wrote this recipe or have permission to share it.", isOn: $recipeRights)
                    }
                    Toggle("I understand approved contributions may appear in the public catalogue.", isOn: $agreementAccepted)
                    if session == nil {
                        if account.isLoggedIn && !account.appleUserID.isEmpty {
                            SignInWithAppleButton(.continue, onRequest: { _ in }, onCompletion: beginAuthentication)
                                .frame(minHeight: 45)
                        } else { Text("Sign in to Stocked with Apple first. Guest accounts cannot contribute.") }
                    }
                    Button("Submit for review", action: submit)
                        .disabled(session == nil || activity != nil || (!isLinked && !recipeRights) || !agreementAccepted || didSubmit)
                }
                Section("Track or withdraw a contribution") {
                    TextField("Submission ID", text: $trackingID)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("Check status") { track(withdraw: false) }
                        .disabled(session == nil || activity != nil || UUID(uuidString: trackingID) == nil)
                    Button("Withdraw contribution", role: .destructive) { confirmWithdraw = true }
                        .disabled(session == nil || activity != nil || UUID(uuidString: trackingID) == nil)
                    if let receipt {
                        Text(statusLabel(receipt.status))
                        Text(receipt.submissionId.uuidString.lowercased()).textSelection(.enabled)
                        ShareLink("Keep a copy of your submission ID", item: receipt.submissionId.uuidString.lowercased())
                    }
                    if !message.isEmpty { Text(message).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle("Contribute a recipe")
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .confirmationDialog("Withdraw this contribution?", isPresented: $confirmWithdraw, titleVisibility: .visible) {
                Button("Withdraw contribution", role: .destructive) { track(withdraw: true) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("This removes your contribution from review or the public catalogue. Your private recipe stays saved.")
            }
            .onChange(of: account.appleUserID) { _, _ in activity?.cancel(); activity = nil; session = nil; receipt = nil; trackingID = ""; didSubmit = false; submissionKey = UUID() }
            .onDisappear { activity?.cancel(); activity = nil; session = nil }
        }
    }

    @State private var didSubmit = false

    @MainActor
    private func beginAuthentication(_ result: Result<ASAuthorization, Error>) {
        guard featureEnabled, activity == nil,
              case .success(let authorization) = result,
              let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
              account.isLoggedIn, credential.user == account.appleUserID,
              let data = credential.identityToken, let identity = String(data: data, encoding: .utf8)
        else { message = "Continue with the Apple account signed in to Stocked."; return }
        let owner = credential.user
        activity = Task {
            defer { if !Task.isCancelled { activity = nil } }
            do {
                let verified = try await client.authenticate(appleIdentity: identity, expectedSubject: owner)
                guard !Task.isCancelled, account.isLoggedIn, account.appleUserID == owner else { return }
                session = verified
                message = ""
            } catch {
                if !Task.isCancelled { message = "Couldn’t verify this Apple sign-in. Try again." }
            }
        }
    }

    private func submit() {
        guard !didSubmit, activity == nil, let session, account.isLoggedIn, session.subject == account.appleUserID else { return }
        if isLinked {
            guard let draft = RecipeContributionPolicy.makeLinkedDraft(sourceURL: sourceURL,
                agreementAccepted: agreementAccepted, featureEnabled: featureEnabled) else { return }
            submit(draft, session: session)
        } else {
            guard let draft = RecipeContributionPolicy.makeDraft(title: title, ingredients: ingredients, steps: steps,
                servings: servings, explicitIntent: true, recipeRights: recipeRights,
                agreementAccepted: agreementAccepted, featureEnabled: featureEnabled) else { return }
            submit(draft, session: session)
        }
    }

    private func submit<Draft: Encodable & Sendable>(_ draft: Draft, session: RecipeContributionTransport.Session) {
        let key = submissionKey
        run(session: session) {
            let response = try await client.submit(draft, idempotencyKey: key, session: session)
            if !Task.isCancelled, account.appleUserID == session.subject { didSubmit = true }
            return response
        }
    }

    private func track(withdraw: Bool) {
        guard activity == nil, let id = UUID(uuidString: trackingID.trimmingCharacters(in: .whitespacesAndNewlines)),
            let session, account.isLoggedIn, session.subject == account.appleUserID else { return }
        run(session: session) {
            if withdraw { try await client.withdraw(id, session: session) }
            else { try await client.status(id, session: session) }
        }
    }

    private func run(session: RecipeContributionTransport.Session,
                     operation: @escaping @MainActor () async throws -> RecipeContributionTransport.Receipt) {
        activity = Task {
            defer { if !Task.isCancelled { activity = nil } }
            do {
                let response = try await operation()
                guard !Task.isCancelled, account.isLoggedIn, account.appleUserID == session.subject else { return }
                receipt = response
                trackingID = response.submissionId.uuidString.lowercased()
                message = ""
            } catch {
                guard !Task.isCancelled, account.appleUserID == session.subject else { return }
                switch error {
                case RecipeContributionTransport.ClientError.signInRequired, RecipeContributionTransport.ClientError.http(401):
                    self.session = nil
                    message = "Verify your Apple account again to continue."
                default: message = "Couldn’t finish this request. You can retry without creating a second submission from this draft."
                }
            }
        }
    }

    private func statusLabel(_ status: RecipeContributionTransport.Status) -> String {
        switch status {
        case .pending: "Pending review"
        case .published: "Published to the shared catalogue"
        case .rejected: "Not approved"
        case .withdrawn: "Withdrawn"
        }
    }
}
