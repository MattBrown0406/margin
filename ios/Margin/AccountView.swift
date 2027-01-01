import SwiftUI
import SwiftData
import AuthenticationServices
import CryptoKit

private struct SessionResponse: Decodable { let sessionToken: String; let expiresAt: String; let userId: String }
private struct DeletedResponse: Decodable { let deleted: Bool }
private struct SignedOutResponse: Decodable { let signedOut: Bool }

@MainActor final class AccountModel: ObservableObject {
    @Published private(set) var isSignedIn = false
    @Published var isWorking = false
    @Published var message: String?
    private let tokens = SessionTokenStore()
    /// The raw nonce for the sign-in in flight; Apple signs its SHA-256 into the identity token.
    private var nonce: String?

    init() { refresh() }
    var serviceConfigured: Bool { MarginService.baseURL != nil }
    func refresh() { isSignedIn = tokens.validToken() != nil }

    func prepare(_ request: ASAuthorizationAppleIDRequest) {
        let raw = Self.randomNonce()
        nonce = raw
        request.requestedScopes = []      // Margin needs no name or email
        request.nonce = Self.sha256(raw)
    }

    func complete(_ result: Result<ASAuthorization, Error>) async {
        defer { nonce = nil }
        switch result {
        case .failure(let error):
            if (error as? ASAuthorizationError)?.code != .canceled { message = error.localizedDescription }
        case .success(let authorization):
            guard let credential = authorization.credential as? ASAuthorizationAppleIDCredential,
                  let tokenData = credential.identityToken, let identityToken = String(data: tokenData, encoding: .utf8),
                  let nonce, let url = MarginService.baseURL else { message = "Apple didn’t return a usable sign-in. Try again."; return }
            isWorking = true; defer { isWorking = false }
            // The one-time authorization code lets the service revoke Apple's tokens if the account is deleted.
            var body: [String: Any] = ["identityToken": identityToken, "nonce": nonce]
            if let code = credential.authorizationCode.flatMap({ String(data: $0, encoding: .utf8) }) { body["authorizationCode"] = code }
            do {
                let session = try await MarginAPI(baseURL: url, sessionToken: nil)
                    .request("/v1/auth/apple", method: "POST", body: body, as: SessionResponse.self)
                tokens.save(session.sessionToken); tokens.saveAppleUserID(credential.user); BankSyncViewModel.signedIn()
                message = nil
            } catch { message = error.localizedDescription }
            refresh()
        }
    }

    /// Signs out of this device only; other devices stay signed in.
    func signOut() { clearSession() }

    /// Ends every session on the service, e.g. after losing a device. Only says so once the service has confirmed it; if
    /// it can't be reached, this device stays signed in so the person can try again.
    func signOutEverywhere() async {
        let ended = "Your session ended. Sign in again to sign out your other devices."
        guard let api = MarginAPI.signedIn() else { clearSession(); message = ended; return }
        isWorking = true; defer { isWorking = false }
        do {
            _ = try await api.request("/v1/session", method: "DELETE", as: SignedOutResponse.self)
            clearSession()
            message = "Signed out on all your devices."
        } catch {
            refresh()   // a 401 clears the session
            message = isSignedIn ? "Your other devices are still signed in: \(error.localizedDescription)" : ended
        }
    }
    private func clearSession() { tokens.delete(); refresh(); BankSyncViewModel.shared.signedOut() }

    /// True once the service has deleted the account.
    func deleteAccount() async -> Bool {
        guard let api = MarginAPI.signedIn() else { clearSession(); message = "Your session ended. Sign in again to delete your account."; return false }
        isWorking = true; defer { isWorking = false }
        do {
            _ = try await api.request("/v1/account", method: "DELETE", timeout: 90, as: DeletedResponse.self)
            clearSession(); MarginService.lastKnownConnected = false
            message = "Your Stabilis account and bank connections were deleted. Your budget stays on your devices."
            return true
        } catch {
            refresh()   // a 401 clears the session; show the signed-out state rather than a dead Delete button
            if !isSignedIn, (error as? MarginAPIError)?.code == "NO_CONNECTIONS" {
                // Most likely an earlier try that went through after this device stopped waiting for it. No bank is left either way.
                message = "No bank connections are left on the service, and you’re signed out. To be certain the account is gone too, sign in again and delete it."
                return true
            }
            message = isSignedIn ? error.localizedDescription : "Your session ended. Sign in again to delete your account."
            return false
        }
    }

    /// Signs out if the person revoked Margin in Settings › Apple ID › Sign in with Apple.
    func checkAppleCredential() async {
        guard let id = tokens.appleUserID() else { return }
        if let state = try? await ASAuthorizationAppleIDProvider().credentialState(forUserID: id), state == .revoked || state == .notFound { clearSession() }
    }

    private static func randomNonce() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else { return UUID().uuidString + UUID().uuidString }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
    private static func sha256(_ value: String) -> String { SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined() }
}

struct AccountView: View {
    @Environment(\.modelContext) private var context
    @Query private var settingsList: [FinanceSettings]
    @StateObject private var account = AccountModel()
    @AppStorage(MarginStore.iCloudSyncKey) private var iCloudSync = true
    @State private var confirmDelete = false

    private var iCloudStatus: String {
        if !MarginStore.isUsingCloudKit { return iCloudSync ? "Starts next launch" : "Off" }
        return iCloudSync ? "On when signed in to iCloud" : "Stops next launch"
    }

    var body: some View {
        Form {
            Section {
                if account.isSignedIn {
                    Label("Signed in with Apple", systemImage: "person.crop.circle.badge.checkmark")
                    Button("Sign out") { account.signOut() }.disabled(account.isWorking)
                    Button("Sign out on all devices") { Task { await account.signOutEverywhere() } }.disabled(account.isWorking)
                    Button("Delete account", role: .destructive) { confirmDelete = true }.disabled(account.isWorking)
                } else if account.serviceConfigured {
                    SignInWithAppleButton(.signIn) { account.prepare($0) } onCompletion: { result in Task { await account.complete(result) } }
                        .frame(height: 48).disabled(account.isWorking)
                } else {
                    Text("The Stabilis service isn’t set up in this build yet, so sign-in is unavailable. Everything else works on your device.").font(.subheadline).foregroundStyle(.secondary)
                }
                if account.isWorking { ProgressView() }
                if let message = account.message { Text(message).font(.subheadline).foregroundStyle(.secondary) }
            } header: { Text("Account") } footer: {
                Text("Signing in unlocks bank connections, sorting with AI and Ask Stabilis. Your budget itself stays on your devices and in your iCloud.")
            }
            if let privacy = MarginService.baseURL?.appending(path: "privacy") {
                Section { Link(destination: privacy) { Label("Privacy Policy", systemImage: "hand.raised") } }
            }
            if let settings = FinanceSettings.pick(settingsList) { RemindersSection(settings: settings) }
            AppLockSection()
            Section {
                Toggle("Sync with iCloud", isOn: $iCloudSync)
                LabeledContent("Status", value: iCloudStatus)
            } header: { Text("Backup & sync") } footer: {
                Text("Keeps your budget backed up and in sync across your iPhone and iPad. Changes take effect the next time you open Stabilis.")
            }
        }
        .navigationTitle("Settings")
        .task { await account.checkAppleCredential() }
        .confirmationDialog("Delete your Stabilis account?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Delete account", role: .destructive) {
                Task {
                    // Every bank went with it, so debts that followed one keep their balance and are updated by hand again.
                    guard await account.deleteAccount() else { return }
                    for debt in (try? context.fetch(FetchDescriptor<Debt>())) ?? [] where debt.linkedAccountID != nil { debt.linkedAccountID = nil }
                    try? context.save()
                }
            }
        } message: { Text("This disconnects every bank and deletes what the Stabilis service stores about you. Your budget on this device isn’t affected.") }
    }
}
