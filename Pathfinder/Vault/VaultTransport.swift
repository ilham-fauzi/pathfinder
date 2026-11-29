import Foundation

/// The path to the server for the real app: opens Vault Sync's own SSH tunnel when that mode is chosen
/// (a separate `SSHTunnelManager` from the VPN one) and closes it again after a quiet spell.
@MainActor
final class LiveVaultTransport: VaultTransportControl {
    private let settings: VaultSettings
    let tunnel: SSHTunnelManager
    private var closeTask: Task<Void, Never>?
    static let idleClose: TimeInterval = 120

    init(settings: VaultSettings) {
        self.settings = settings
        tunnel = SSHTunnelManager(settings: settings.tunnel)
    }

    func ensureReady() async throws {
        closeTask?.cancel()
        guard settings.mode == .sshTunnel else { return }
        if let missing = settings.tunnel.missingField { throw VaultError.notConfigured(missing) }
        if tunnel.status.isConnected { scheduleClose(); return }
        if !tunnel.status.isConnecting { tunnel.setOn(true) }
        let end = Date().addingTimeInterval(45)
        while Date() < end {
            try Task.checkCancellation()
            switch tunnel.status {
            case .connected: scheduleClose(); return
            case .failed(let message): throw VaultError.offline("SSH tunnel: \(message)")
            case .disconnected where !tunnel.wantsVPN: throw VaultError.offline("SSH tunnel: connection was cancelled")
            default: break
            }
            try await Task.sleep(for: .milliseconds(150))
        }
        throw VaultError.offline("SSH tunnel: the server did not respond in time")
    }

    func idle() { scheduleClose() }

    private func scheduleClose() {
        closeTask?.cancel()
        guard settings.mode == .sshTunnel else { return }
        closeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.idleClose))
            guard !Task.isCancelled, let self else { return }
            self.tunnel.setOn(false)
        }
    }

    func closeNow() { closeTask?.cancel(); tunnel.setOn(false) }
}

extension VaultSyncManager {
    /// Wire the manager for the app: settings, Keychain credentials, TLS pinning, tunnel, notifications, log.
    static func live(settings: VaultSettings, logs: LogStore, notificationsEnabled: @escaping () -> Bool) throws -> (VaultSyncManager, LiveVaultTransport) {
        let transport = LiveVaultTransport(settings: settings)
        let client = VaultClient(baseURL: { try settings.baseURL() }, pin: { settings.pinnedFingerprint.isEmpty ? nil : settings.pinnedFingerprint })
        let session = VaultSession(client: client, store: settings.credentialStore)
        let manager = VaultSyncManager(ledger: try VaultLedger(url: VaultLedger.defaultURL), api: VaultAPI(client: client, session: session),
                                       transport: transport, options: { settings.options })
        manager.onLog = { level, message in logs.append(LogEntry(timestamp: Date(), level: level, message: message)) }
        manager.notifyUser = { title, body in
            guard notificationsEnabled() else { return }
            Notifier.notify(title: title, body: body, category: .vault)
        }
        return (manager, transport)
    }
}
