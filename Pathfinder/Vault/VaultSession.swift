import Foundation

/// Access + refresh pair kept in the Keychain (never in files or UserDefaults).
struct VaultStoredSession: Codable, Equatable, Sendable {
    var access: String
    var refresh: String
    var accessExpiresAt: Date
    var absoluteExpiresAt: Date
}

protocol VaultCredentialStore: Sendable {
    func deviceToken() -> String?
    func loadSession() -> VaultStoredSession?
    func saveSession(_ s: VaultStoredSession)
    func clearSession()
}

/// Native session flow from the vaultvid API: device token -> access + refresh, silent rotating refresh,
/// re-login when the family is revoked. One refresh at a time: a second concurrent refresh would present an
/// already-replaced refresh token and make the server kill the whole session family.
actor VaultSession {
    private let client: VaultClient
    private let store: VaultCredentialStore
    private let now: @Sendable () -> Date
    private var current: VaultStoredSession?
    private var inflight: Task<VaultStoredSession, Error>?
    /// How many requests went to the network for login/refresh (for tests and the log).
    private(set) var loginCount = 0
    private(set) var refreshCount = 0

    init(client: VaultClient, store: VaultCredentialStore, now: @escaping @Sendable () -> Date = { Date() }) {
        self.client = client
        self.store = store
        self.now = now
        self.current = store.loadSession()
    }

    /// A usable access token, refreshing quietly when it is about to expire.
    func accessToken() async throws -> String {
        if let s = current {
            let remaining = s.accessExpiresAt.timeIntervalSince(now())
            if remaining > 60 { return s.access }
            if s.absoluteExpiresAt > now() { return try await renew(stale: s.access).access }
        }
        return try await renew(stale: nil).access
    }

    /// The server said 401 for `used`. If somebody already replaced it, use the new one; otherwise renew.
    /// `relogin` skips the refresh token (session expired or revoked).
    func recover(from used: String, relogin: Bool) async throws -> String {
        if let s = current, s.access != used { return s.access }
        if relogin { current = nil; store.clearSession() }
        return try await renew(stale: relogin ? nil : used).access
    }

    func logout() async {
        if let s = current {
            _ = try? await client.send("POST", "/api/v1/auth/logout",
                                       headers: ["Authorization": "Bearer \(s.access)", "Content-Type": "application/json"],
                                       body: Data("{}".utf8), timeout: 10)
        }
        current = nil
        store.clearSession()
    }

    func forget() { current = nil; inflight?.cancel(); inflight = nil; store.clearSession() }

    // MARK: - Serialised renewal

    private func renew(stale: String?) async throws -> VaultStoredSession {
        if let task = inflight { return try await task.value }
        let refreshToken = stale == nil ? nil : current?.refresh
        let task = Task { try await self.performRenew(refreshToken: refreshToken) }
        inflight = task
        defer { inflight = nil }
        return try await task.value
    }

    private func performRenew(refreshToken: String?) async throws -> VaultStoredSession {
        if let refreshToken {
            refreshCount += 1
            let body = try JSONSerialization.data(withJSONObject: ["refresh_token": refreshToken])
            let r = try await client.send("POST", "/api/v1/auth/refresh", headers: ["Content-Type": "application/json"], body: body, timeout: 20)
            if r.status == 200, let s = parse(r) { return commit(s) }
            // The refresh token is dead (idle/absolute limit, revoked, reused): fall back to the device token.
            if r.status == 401 || r.status == 403 {
                current = nil
                store.clearSession()
            } else {
                throw r.asError
            }
        }
        return try await login()
    }

    private func login() async throws -> VaultStoredSession {
        guard let token = store.deviceToken(), !token.isEmpty else {
            throw VaultError.notConfigured("No token is saved. Paste the `uploader` token in Settings > Vault.")
        }
        loginCount += 1
        let body = try JSONSerialization.data(withJSONObject: ["token": token])
        let r = try await client.send("POST", "/api/v1/auth/session", headers: ["Content-Type": "application/json"], body: body, timeout: 20)
        guard r.status == 200, let s = parse(r) else {
            if r.status == 401 { throw VaultError.tokenRejected }
            throw r.asError
        }
        return commit(s)
    }

    /// Persist before use: if the app dies between the answer and the write, the old refresh token is only
    /// good once more, inside the server's short tolerance window.
    private func commit(_ s: VaultStoredSession) -> VaultStoredSession {
        store.saveSession(s)
        current = s
        return s
    }

    private func parse(_ r: VaultResponse) -> VaultStoredSession? {
        guard let j = r.json, let access = j["access_token"] as? String, let refresh = j["refresh_token"] as? String else { return nil }
        let t = now()
        let expiresIn = (j["expires_in"] as? Double) ?? 900
        let absolute = (j["absolute_expires_at"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? t.addingTimeInterval(7 * 86400)
        return VaultStoredSession(access: access, refresh: refresh, accessExpiresAt: t.addingTimeInterval(expiresIn), absoluteExpiresAt: absolute)
    }
}

/// Keychain-backed credentials for the real app.
struct KeychainVaultCredentials: VaultCredentialStore {
    static let service = "com.pathfinder.vault"
    enum Account { static let device = "deviceToken", session = "session" }

    func deviceToken() -> String? { KeychainStore.get(Account.device, service: Self.service) }
    func loadSession() -> VaultStoredSession? {
        KeychainStore.get(Account.session, service: Self.service).flatMap { try? JSONDecoder().decode(VaultStoredSession.self, from: Data($0.utf8)) }
    }
    func saveSession(_ s: VaultStoredSession) {
        if let data = try? JSONEncoder().encode(s) { KeychainStore.set(String(decoding: data, as: UTF8.self), for: Account.session, service: Self.service) }
    }
    func clearSession() { KeychainStore.remove(Account.session, service: Self.service) }
}
