import Foundation
import Security

/// Where the Margin service lives, from the MARGIN_API_BASE_URL build setting via Info.plist.
enum MarginService {
    /// Whether banks were connected the last time this device could ask the service; nil if it never has.
    static var lastKnownConnected: Bool? {
        get { UserDefaults.standard.object(forKey: "margin.bankConnected") as? Bool }
        set { UserDefaults.standard.set(newValue, forKey: "margin.bankConnected") }
    }
    static var baseURL: URL? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "MARGIN_API_BASE_URL") as? String,
              !value.isEmpty, value != "https://api.example.com", !value.hasPrefix("$("),
              let url = URL(string: value), let host = url.host else { return nil }
        // HTTPS only, except a local development server.
        return url.scheme == "https" || (url.scheme == "http" && ["localhost", "127.0.0.1"].contains(host)) ? url : nil
    }
}

struct MarginAPIError: LocalizedError {
    let message: String
    var status: Int? = nil
    /// The service's own name for what went wrong, if it gave one.
    var code: String? = nil
    var errorDescription: String? { message }
}

/// The signed Margin session (from Sign in with Apple) and the Apple user it belongs to, in the Keychain.
final class SessionTokenStore {
    private let service = "com.mattbrown.margin.api"
    #if DEBUG && targetEnvironment(simulator)
    /// Stands in for the Keychain in tests: an unsigned simulator build has none.
    nonisolated(unsafe) static var testing: [String: String]?
    #endif

    func read() -> String? { string(for: "session") }
    func save(_ token: String) { set(token, for: "session") }
    func delete() { remove("session"); remove("appleUserID") }
    func appleUserID() -> String? { string(for: "appleUserID") }
    func saveAppleUserID(_ id: String) { set(id, for: "appleUserID") }

    private func claims(_ token: String) -> [String: Any]? {
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }
        var payload = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        return Data(base64Encoded: payload).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
    /// The session token, unless it is missing or its `exp` claim has passed.
    func validToken(now: Date = .now) -> String? {
        guard let token = read(), let exp = claims(token)?["exp"] as? Double, Date(timeIntervalSince1970: exp) > now else { return nil }
        return token
    }
    /// Who the session belongs to: the same after signing in again.
    func userID() -> String? { read().flatMap(claims)?["sub"] as? String }

    private func query(_ account: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: account]
    }
    private func string(for account: String) -> String? {
        #if DEBUG && targetEnvironment(simulator)
        if let testing = Self.testing { return testing[account] }
        #endif
        var q = query(account); q[kSecReturnData as String] = true
        var result: AnyObject?
        guard SecItemCopyMatching(q as CFDictionary, &result) == errSecSuccess, let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }
    private func set(_ value: String, for account: String) {
        #if DEBUG && targetEnvironment(simulator)
        if Self.testing != nil { Self.testing?[account] = value; return }
        #endif
        remove(account)
        var q = query(account); q[kSecValueData as String] = Data(value.utf8); q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(q as CFDictionary, nil)
    }
    private func remove(_ account: String) {
        #if DEBUG && targetEnvironment(simulator)
        if Self.testing != nil { Self.testing?[account] = nil; return }
        #endif
        SecItemDelete(query(account) as CFDictionary)
    }
}

struct MarginAPI {
    let baseURL: URL
    /// Nil only for the sign-in call itself.
    let sessionToken: String?
    private let decoder = JSONDecoder()

    init(baseURL: URL, sessionToken: String?) { self.baseURL = baseURL; self.sessionToken = sessionToken }

    /// A client for the signed-in user, or nil when the service isn't configured or nobody is signed in.
    static func signedIn() -> MarginAPI? {
        guard let url = MarginService.baseURL, let token = SessionTokenStore().validToken() else { return nil }
        return MarginAPI(baseURL: url, sessionToken: token)
    }

    func request<T: Decodable>(_ path: String, method: String = "GET", query: [URLQueryItem] = [], body: [String: Any]? = nil, timeout: TimeInterval = 30, as: T.Type) async throws -> T {
        // Appending (not resolving) keeps a path prefix on the base URL, e.g. https://host/margin/v1/...
        let url = baseURL.appending(path: path)
        var request = URLRequest(url: query.isEmpty ? url : url.appending(queryItems: query)); request.httpMethod = method
        if let sessionToken { request.setValue("Bearer \(sessionToken)", forHTTPHeaderField: "Authorization") }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = timeout
        if let body { request.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw MarginAPIError(message: "No response from the Stabilis service") }
        guard (200..<300).contains(http.statusCode) else {
            let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any], code = reply?["code"] as? String
            if http.statusCode == 401, let sessionToken {
                // Only forget the session this request used: a newer sign-in may have replaced it meanwhile.
                let store = SessionTokenStore()
                if store.read() == sessionToken {
                    store.delete()
                    // The account was deleted or has no banks, so Net worth has no connected balances to wait for.
                    if code == "NO_CONNECTIONS" { MarginService.lastKnownConnected = false }
                    await BankSyncViewModel.shared.sessionEnded()
                }
                throw MarginAPIError(message: "Your session ended. Sign in again in Settings.", status: 401, code: code)
            }
            throw MarginAPIError(message: reply?["error"] as? String ?? "The Stabilis service returned \(http.statusCode)", status: http.statusCode, code: code)
        }
        return try decoder.decode(T.self, from: data)
    }
}
