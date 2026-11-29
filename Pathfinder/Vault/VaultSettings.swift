import Foundation

/// SSH details for Vault Sync's own tunnel (a port forward to the vaultvid port on the server). Separate from the
/// VPN settings on purpose: different server, different port, never the same ssh process.
@Observable
final class VaultTunnelSettings: SSHTunnelConfig {
    enum Account { static let password = "ssh.password", localKeyPassphrase = "ssh.localKeyPassphrase" }
    private static let service = KeychainVaultCredentials.service

    var host: String = UserDefaults.standard.string(forKey: "vault.ssh.host") ?? "" {
        didSet { UserDefaults.standard.set(host, forKey: "vault.ssh.host") }
    }
    var sshPort: Int = UserDefaults.standard.object(forKey: "vault.ssh.port") as? Int ?? 22 {
        didSet { UserDefaults.standard.set(sshPort, forKey: "vault.ssh.port") }
    }
    var username: String = UserDefaults.standard.string(forKey: "vault.ssh.user") ?? "" {
        didSet { UserDefaults.standard.set(username, forKey: "vault.ssh.user") }
    }
    /// Port on this Mac that the tunnel listens on (127.0.0.1 only).
    var localPort: Int = UserDefaults.standard.object(forKey: "vault.ssh.localPort") as? Int ?? 18765 {
        didSet { UserDefaults.standard.set(localPort, forKey: "vault.ssh.localPort") }
    }
    /// The port `vaultvid serve` listens on at the server's own 127.0.0.1.
    var remotePort: Int = UserDefaults.standard.object(forKey: "vault.ssh.remotePort") as? Int ?? 8765 {
        didSet { UserDefaults.standard.set(remotePort, forKey: "vault.ssh.remotePort") }
    }
    /// Only `.localKey` and `.password` are offered for Vault Sync.
    var authMethod: VPNAuthMethod = VPNAuthMethod(rawValue: UserDefaults.standard.string(forKey: "vault.ssh.auth") ?? "") ?? .localKey {
        didSet { UserDefaults.standard.set(authMethod.rawValue, forKey: "vault.ssh.auth") }
    }
    var localKeyPath: String = UserDefaults.standard.string(forKey: "vault.ssh.keyPath") ?? VPNSettings.discoverLocalKeys().first ?? "" {
        didSet { UserDefaults.standard.set(localKeyPath, forKey: "vault.ssh.keyPath") }
    }
    var hasPassword: Bool = KeychainStore.has(Account.password, service: VaultTunnelSettings.service)
    var hasLocalKeyPassphrase: Bool = KeychainStore.has(Account.localKeyPassphrase, service: VaultTunnelSettings.service)

    var proxyURL: String { "" }
    var forwardRemotePort: Int? { remotePort }

    var missingField: String? {
        if host.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the SSH server address." }
        if username.trimmingCharacters(in: .whitespaces).isEmpty { return "Enter the SSH user name." }
        if !(1...65535).contains(sshPort) || !(1...65535).contains(remotePort) || !(1024...65535).contains(localPort) { return "Check the port numbers." }
        switch authMethod {
        case .localKey:
            if localKeyPath.isEmpty { return "Choose a key file from this Mac." }
            if !FileManager.default.fileExists(atPath: localKeyPath) { return "The key file no longer exists. Choose another one." }
        case .password: if !hasPassword { return "Enter the SSH password and save it." }
        case .key: return "Use a key file on this Mac, or a password."
        }
        return nil
    }

    func secret(_ kind: TunnelSecret) -> String? {
        switch kind {
        case .password: return KeychainStore.get(Account.password, service: Self.service)
        case .localKeyPassphrase: return KeychainStore.get(Account.localKeyPassphrase, service: Self.service)
        case .privateKey, .passphrase: return nil
        }
    }

    func savePassword(_ value: String) {
        if value.isEmpty { KeychainStore.remove(Account.password, service: Self.service) } else { KeychainStore.set(value, for: Account.password, service: Self.service) }
        hasPassword = !value.isEmpty
    }

    func saveLocalKeyPassphrase(_ value: String) {
        if value.isEmpty { KeychainStore.remove(Account.localKeyPassphrase, service: Self.service) } else { KeychainStore.set(value, for: Account.localKeyPassphrase, service: Self.service) }
        hasLocalKeyPassphrase = !value.isEmpty
    }

    func removeSecrets() { savePassword(""); saveLocalKeyPassphrase("") }
}

/// Everything configurable about Vault Sync. Non-secret values are in UserDefaults; the device token and the
/// session pair are only ever in the Keychain.
@Observable
final class VaultSettings {
    private static func key(_ k: String) -> String { "vault.\(k)" }
    private let defaults = UserDefaults.standard

    let tunnel = VaultTunnelSettings()
    private let credentials = KeychainVaultCredentials()

    // Connection
    var displayName: String = UserDefaults.standard.string(forKey: "vault.name") ?? "" { didSet { defaults.set(displayName, forKey: Self.key("name")) } }
    var mode: VaultConnectionMode = VaultConnectionMode(rawValue: UserDefaults.standard.string(forKey: "vault.mode") ?? "") ?? .sshTunnel {
        didSet { defaults.set(mode.rawValue, forKey: Self.key("mode")) }
    }
    var address: String = UserDefaults.standard.string(forKey: "vault.address") ?? "" { didSet { defaults.set(address, forKey: Self.key("address")) } }
    /// SHA-256 of the pinned server certificate (lower-case hex). Empty = trust the system store only.
    var pinnedFingerprint: String = UserDefaults.standard.string(forKey: "vault.pin") ?? "" { didSet { defaults.set(pinnedFingerprint, forKey: Self.key("pin")) } }
    private(set) var hasToken: Bool = KeychainStore.has(KeychainVaultCredentials.Account.device, service: KeychainVaultCredentials.service)

    // Sync behaviour
    var syncMode: VaultSyncMode = VaultSyncMode(rawValue: UserDefaults.standard.string(forKey: "vault.syncMode") ?? "") ?? .copy {
        didSet { defaults.set(syncMode.rawValue, forKey: Self.key("syncMode")) }
    }
    /// Must be switched on by hand, and only matters in move mode.
    var deleteAfterUpload: Bool = UserDefaults.standard.bool(forKey: "vault.deleteAfter") { didSet { defaults.set(deleteAfterUpload, forKey: Self.key("deleteAfter")) } }
    var deleteMode: VaultDeleteMode = VaultDeleteMode(rawValue: UserDefaults.standard.string(forKey: "vault.deleteMode") ?? "") ?? .trash {
        didSet { defaults.set(deleteMode.rawValue, forKey: Self.key("deleteMode")) }
    }
    /// 0 = right away; otherwise hours to wait (the file shows in a "waiting to be deleted" list).
    var deleteDelayHours: Int = UserDefaults.standard.integer(forKey: "vault.deleteDelayHours") { didSet { defaults.set(deleteDelayHours, forKey: Self.key("deleteDelayHours")) } }
    var concurrency: Int = max(1, min(3, UserDefaults.standard.object(forKey: "vault.concurrency") as? Int ?? 1)) {
        didSet { concurrency = max(1, min(3, concurrency)); defaults.set(concurrency, forKey: Self.key("concurrency")) }
    }
    /// 0 = unlimited.
    var bandwidthKBps: Int = UserDefaults.standard.integer(forKey: "vault.bandwidthKBps") { didSet { defaults.set(max(0, bandwidthKBps), forKey: Self.key("bandwidthKBps")) } }
    var titleFromName: Bool = UserDefaults.standard.bool(forKey: "vault.titleFromName") { didSet { defaults.set(titleFromName, forKey: Self.key("titleFromName")) } }

    // Sources
    var extensionsText: String = UserDefaults.standard.string(forKey: "vault.extensions") ?? VaultFilter.defaultExtensions.joined(separator: ", ") {
        didSet { defaults.set(extensionsText, forKey: Self.key("extensions")) }
    }
    var excludeText: String = UserDefaults.standard.string(forKey: "vault.exclude") ?? "" { didSet { defaults.set(excludeText, forKey: Self.key("exclude")) } }
    var minSizeMB: Int = UserDefaults.standard.integer(forKey: "vault.minSizeMB") { didSet { defaults.set(max(0, minSizeMB), forKey: Self.key("minSizeMB")) } }
    var ignoreHidden: Bool = UserDefaults.standard.object(forKey: "vault.ignoreHidden") as? Bool ?? true { didSet { defaults.set(ignoreHidden, forKey: Self.key("ignoreHidden")) } }
    var watchFolders: [String] = UserDefaults.standard.stringArray(forKey: "vault.watchFolders") ?? [] { didSet { defaults.set(watchFolders, forKey: Self.key("watchFolders")) } }
    var watchEnabled: Bool = UserDefaults.standard.bool(forKey: "vault.watchEnabled") { didSet { defaults.set(watchEnabled, forKey: Self.key("watchEnabled")) } }
    var watchStableSeconds: Int = UserDefaults.standard.object(forKey: "vault.watchStable") as? Int ?? 10 { didSet { defaults.set(max(2, watchStableSeconds), forKey: Self.key("watchStable")) } }
    var sendAfterDownload: Bool = UserDefaults.standard.bool(forKey: "vault.afterDownload") { didSet { defaults.set(sendAfterDownload, forKey: Self.key("afterDownload")) } }
    var maskNamesInLog: Bool = UserDefaults.standard.bool(forKey: "vault.maskLog") { didSet { defaults.set(maskNamesInLog, forKey: Self.key("maskLog")) } }
    var notify: Bool = UserDefaults.standard.object(forKey: "vault.notify") as? Bool ?? true { didSet { defaults.set(notify, forKey: Self.key("notify")) } }

    var filter: VaultFilter {
        VaultFilter(extensions: Self.list(extensionsText).map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ". ")).lowercased() }.filter { !$0.isEmpty },
                    excludePatterns: Self.list(excludeText), minSizeBytes: Int64(max(0, minSizeMB)) * 1_048_576, ignoreHidden: ignoreHidden)
    }

    static func list(_ text: String) -> [String] {
        text.split(whereSeparator: { $0 == "," || $0 == "\n" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    // MARK: Connection helpers

    /// The base URL requests go to right now.
    func baseURL() throws -> URL { try VaultConnectionConfig.baseURL() }

    var isConfigured: Bool {
        guard hasToken else { return false }
        switch mode {
        case .sshTunnel: return tunnel.missingField == nil
        case .https: return (try? baseURL()) != nil
        }
    }

    func saveToken(_ token: String) {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return }
        KeychainStore.set(t, for: KeychainVaultCredentials.Account.device, service: KeychainVaultCredentials.service)
        credentials.clearSession()
        hasToken = true
    }

    /// "Disconnect": forget the token, the session and the SSH secrets. The vault is untouched.
    func disconnect() {
        KeychainStore.remove(KeychainVaultCredentials.Account.device, service: KeychainVaultCredentials.service)
        credentials.clearSession()
        tunnel.removeSecrets()
        hasToken = false
    }

    var credentialStore: VaultCredentialStore { credentials }
}

/// What the HTTP client needs from the settings, read straight from UserDefaults (which is thread-safe), so the
/// client can ask from any thread without touching the main-actor settings object.
enum VaultConnectionConfig {
    static func baseURL(_ d: UserDefaults = .standard) throws -> URL {
        let mode = VaultConnectionMode(rawValue: d.string(forKey: "vault.mode") ?? "") ?? .sshTunnel
        switch mode {
        case .sshTunnel:
            return VaultAddress.tunnelURL(localPort: d.object(forKey: "vault.ssh.localPort") as? Int ?? 18765)
        case .https:
            let url = try VaultAddress.validate(d.string(forKey: "vault.address") ?? "")
            guard url.scheme == "https" else { throw VaultError.invalidAddress("Direct connections must use https://. For plain http, use the SSH tunnel.") }
            return url
        }
    }

    static func pin(_ d: UserDefaults = .standard) -> String? {
        let p = d.string(forKey: "vault.pin") ?? ""
        return p.isEmpty ? nil : p
    }
}
