import Foundation

/// Prepares the path to the server (opens the SSH tunnel when that mode is chosen). `nil` for direct HTTPS.
@MainActor
protocol VaultTransportControl: AnyObject {
    func ensureReady() async throws
    /// Called when nothing is going on, so a tunnel can be closed again.
    func idle()
}

/// One row in the queue.
@Observable
@MainActor
final class VaultItem: Identifiable {
    let id: String
    var path: String
    var name: String
    var size: Int64
    var status: VaultEntryStatus
    var phase: VaultUploadProgress.Phase?
    var sent: Int64 = 0
    var speed: Double = 0
    var eta: TimeInterval?
    var error: String?
    var waitingNote: String?
    var retryAt: Date?
    var mode: VaultSyncMode
    var source: VaultEntrySource

    var fraction: Double { size > 0 ? min(1, Double(sent) / Double(size)) : 0 }

    init(entry: VaultLedgerEntry) {
        id = entry.id; path = entry.path; name = entry.name; size = entry.size; status = entry.status
        error = entry.error; mode = entry.mode; source = entry.source
    }
}

struct VaultTestStep: Identifiable, Equatable {
    enum Result: Equatable { case ok(String), failed(String), skipped }
    let id = UUID()
    var title: String
    var result: Result
}

@Observable
@MainActor
final class VaultSyncManager {
    enum Connection: Equatable {
        case notConfigured, unknown, checking
        case online(version: String)
        case offline(String)
        case locked
        case uploadsOff
        case authFailed(String)
        case certificate(String)

        var isOnline: Bool { if case .online = self { return true } else { return false } }
    }

    struct Summary: Equatable {
        var waiting = 0, active = 0, done = 0, failed = 0, paused = 0
        var sentBytes: Int64 = 0
        var averageSpeed: Double = 0
    }

    // MARK: State
    private(set) var items: [VaultItem] = []
    private(set) var connection: Connection = .unknown
    private(set) var isPaused = false
    /// A reason that stops the whole queue until the person fixes it (token refused, uploads off, certificate...).
    private(set) var blocked: String?
    private(set) var summary = Summary()
    private(set) var lastSkippedByLedger = 0
    private(set) var historyVersion = 0
    /// The certificate fingerprint to ask the person about (first connection with a self-signed server).
    var certificateOffer: String?

    // MARK: Dependencies
    let ledger: VaultLedger
    let api: VaultAPI
    private let options: () -> VaultSyncOptions
    private let uploadOptions: (VaultSyncOptions) -> VaultUploadOptions
    private let transport: VaultTransportControl?
    @ObservationIgnored var onLog: ((LogEntry.LogLevel, String) -> Void)?
    @ObservationIgnored var notifyUser: ((String, String) -> Void)?
    @ObservationIgnored var trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }
    @ObservationIgnored var now: () -> Date = { Date() }
    @ObservationIgnored var healthInterval: TimeInterval = 30

    // MARK: Internals
    private var running: [String: Task<Void, Never>] = [:]
    private var meters: [String: VaultSpeedMeter] = [:]
    private var lastUI: [String: Date] = [:]
    private var monitor: Task<Void, Never>?
    private var wake: Task<Void, Never>?
    private var deletionTimer: Task<Void, Never>?
    private var offlineSince: Date?
    private var offlineNotified = false
    private var batch = Batch()
    private var sessionBytes: Int64 = 0
    private var sessionStart: Date?
    private var tracker = VaultStabilityTracker(stableFor: 10)
    private var trackerTimer: Task<Void, Never>?
    private var watcher: VaultWatcher?
    private var watchRoots: [String] = []

    private struct Batch { var done = 0, failed = 0, bytes: Int64 = 0, deleted = 0 }

    init(ledger: VaultLedger, api: VaultAPI, transport: VaultTransportControl? = nil, options: @escaping () -> VaultSyncOptions,
         uploadOptions: @escaping (VaultSyncOptions) -> VaultUploadOptions = VaultSyncManager.defaultUploadOptions) {
        self.ledger = ledger
        self.api = api
        self.transport = transport
        self.options = options
        self.uploadOptions = uploadOptions
    }

    nonisolated static func defaultUploadOptions(_ o: VaultSyncOptions) -> VaultUploadOptions {
        var u = VaultUploadOptions()
        u.bytesPerSecond = o.bytesPerSecond
        if let bps = o.bytesPerSecond { u.pieceSize = max(262_144, min(u.pieceSize, (bps / 262_144) * 262_144)) }
        return u
    }

    // MARK: - Start and recovery

    /// Rebuild the queue from the ledger after a launch. What the server holds (asked again with GET) decides where an
    /// interrupted upload continues; nothing here trusts a stored offset.
    func start() {
        var restored: [VaultItem] = []
        for var e in ledger.entries(status: [.pending, .uploading, .paused]) {
            if e.status == .uploading { e.status = .pending; ledger.upsert(e) }
            restored.append(VaultItem(entry: e))
        }
        items = restored
        refreshSummary()
        if !items.isEmpty { log(.info, "Restored \(items.count) queued file(s) from the ledger.") }
        startDeletionTimer()
        pump()
    }

    func stop() {
        for t in running.values { t.cancel() }
        running = [:]
        monitor?.cancel(); wake?.cancel(); deletionTimer?.cancel(); trackerTimer?.cancel()
        watcher?.stop()
    }

    // MARK: - Adding work

    /// Put files in the queue. Files already in the ledger with the same path, size and time are skipped.
    @discardableResult
    func enqueue(_ candidates: [VaultCandidate], source: VaultEntrySource, nameOverrides: [String: String] = [:]) -> (added: Int, skipped: Int) {
        let o = options()
        var added: [VaultLedgerEntry] = []
        var skipped = 0
        let activePaths = Set(items.filter { $0.status.isActive }.map(\.path))
        for c in candidates {
            if activePaths.contains(c.path) && ledger.existing(path: c.path, size: c.size, mtimeMs: c.mtimeMs) != nil { skipped += 1; continue }
            if ledger.existing(path: c.path, size: c.size, mtimeMs: c.mtimeMs) != nil { skipped += 1; continue }
            if added.contains(where: { $0.path == c.path && $0.size == c.size && $0.mtimeMs == c.mtimeMs }) { skipped += 1; continue }
            added.append(VaultLedgerEntry(path: c.path, size: c.size, mtimeMs: c.mtimeMs, source: source, mode: o.mode,
                                          priority: 0, nameOverride: nameOverrides[c.path]))
        }
        lastSkippedByLedger = skipped
        guard !added.isEmpty else { return (0, skipped) }
        ledger.upsert(added)
        items.append(contentsOf: added.map { VaultItem(entry: $0) })
        log(.info, "Queued \(added.count) file(s)\(skipped > 0 ? ", skipped \(skipped) already sent" : "").")
        refreshSummary()
        pump()
        return (added.count, skipped)
    }

    /// A finished download, when "send to the vault after download" is on.
    func enqueueDownloaded(path: String, realExtension: String?) {
        let name = (path as NSString).lastPathComponent
        guard !VaultFilter.isTemporary(name: name), let st = VaultFileStat.of(path: path) else { return }
        var overrides: [String: String] = [:]
        if let ext = realExtension, !ext.isEmpty, (name as NSString).pathExtension.lowercased() != ext.lowercased() {
            overrides[path] = ((name as NSString).deletingPathExtension as String) + "." + ext
        }
        enqueue([VaultCandidate(path: path, size: st.size, mtimeMs: st.mtimeMs)], source: .download, nameOverrides: overrides)
    }

    /// Dry run for the preview sheet: nothing is queued.
    func preview(roots: [URL]) async -> VaultScanResult {
        let filter = options().filter
        let ledger = self.ledger
        return await Task.detached(priority: .userInitiated) {
            VaultScanner.scan(roots: roots, filter: filter, alreadySynced: { ledger.existing(path: $0, size: $1, mtimeMs: $2) != nil },
                              isCancelled: { Task.isCancelled })
        }.value
    }

    // MARK: - Controls

    func pauseAll() {
        isPaused = true
        for (id, t) in running { t.cancel(); _ = id }
        log(.info, "Paused.")
    }

    func resumeAll() {
        isPaused = false
        blocked = nil
        for i in items where i.status == .pending { i.retryAt = nil; i.waitingNote = nil }
        log(.info, "Resumed.")
        pump()
    }

    func pause(_ id: String) {
        guard let item = items.first(where: { $0.id == id }), item.status.isActive else { return }
        item.status = .paused
        item.speed = 0; item.eta = nil
        persist(item)
        running[id]?.cancel()
        refreshSummary()
    }

    func resume(_ id: String) {
        guard let item = items.first(where: { $0.id == id }), item.status == .paused else { return }
        item.status = .pending; item.retryAt = nil
        persist(item)
        pump()
    }

    /// Remove a queued file, and abort its upload on the server.
    func cancel(_ id: String) {
        guard let item = items.first(where: { $0.id == id }) else { return }
        let uploadID = ledger.entry(id: id)?.uploadID
        running[id]?.cancel()
        running[id] = nil
        items.removeAll { $0.id == id }
        ledger.remove(id: id)
        if let uploadID { Task { try? await api.cancel(uploadID) } }
        log(.info, "Cancelled \(display(item)).")
        refreshSummary()
        pump()
    }

    func cancelAll() {
        for i in items where i.status.isActive { cancel(i.id) }
    }

    func retry(_ id: String) {
        guard let item = items.first(where: { $0.id == id }), item.status == .failed || item.status == .changed else { return }
        guard var e = ledger.entry(id: id) else { return }
        if item.status == .changed || e.status == .changed {
            // Changed on disk: a new upload of what is there now.
            let uploadID = e.uploadID
            if let uploadID { Task { try? await api.cancel(uploadID) } }
            e.uploadID = nil; e.hash = nil
            if let st = VaultFileStat.of(path: e.path) { e.size = st.size; e.mtimeMs = st.mtimeMs; item.size = st.size }
        }
        e.status = .pending; e.error = nil; e.updatedAt = now()
        ledger.upsert(e)
        item.status = .pending; item.error = nil; item.sent = 0; item.retryAt = nil
        pump()
    }

    func retryFailed() { for i in items where i.status == .failed || i.status == .changed { retry(i.id) } }

    /// Move a file to the front of the queue.
    func prioritize(_ id: String) {
        guard let idx = items.firstIndex(where: { $0.id == id }), var e = ledger.entry(id: id) else { return }
        let top = (ledger.entries(status: [.pending, .paused, .uploading]).map(\.priority).max() ?? 0) + 1
        e.priority = top
        ledger.upsert(e)
        let item = items.remove(at: idx)
        items.insert(item, at: 0)
    }

    /// Take finished and failed rows off the list (the ledger keeps the history).
    func clearFinished() {
        items.removeAll { $0.status.isFinished || $0.status == .failed || $0.status == .changed }
        refreshSummary()
    }

    /// "Forget history": clears the ledger of finished entries. The vault is not touched; files waiting to be deleted are no longer tracked.
    func forgetHistory() {
        ledger.removeFinished()
        clearFinished()
        historyVersion += 1
        log(.info, "History cleared.")
    }

    func history(limit: Int = 500) -> [VaultLedgerEntry] {
        _ = historyVersion
        return Array(ledger.entries(status: [.done, .duplicate, .deleted, .failed, .changed]).sorted { $0.updatedAt > $1.updatedAt }.prefix(limit))
    }

    // MARK: - Queue engine

    private func pump() {
        guard !isPaused, blocked == nil else { updateIdle(); return }
        let o = options()
        let t = now()
        var slots = o.concurrency - running.count
        var earliestRetry: Date?
        if connection.isOnline || connection == .unknown || connection == .checking {
            for item in items where item.status == .pending && slots > 0 {
                if let r = item.retryAt, r > t { earliestRetry = min(earliestRetry ?? r, r); continue }
                start(item)
                slots -= 1
            }
        }
        for item in items where item.status == .pending { if let r = item.retryAt, r > t { earliestRetry = min(earliestRetry ?? r, r) } }
        if let r = earliestRetry {
            wake?.cancel()
            wake = Task { [weak self] in
                try? await Task.sleep(for: .seconds(max(0.2, r.timeIntervalSince(t))))
                guard !Task.isCancelled else { return }
                self?.pump()
            }
        }
        updateIdle()
    }

    private func start(_ item: VaultItem) {
        item.status = .uploading
        item.error = nil
        item.waitingNote = nil
        item.phase = nil
        item.sent = 0
        meters[item.id] = VaultSpeedMeter()
        if sessionStart == nil { sessionStart = now() }
        persist(item)
        refreshSummary()
        let id = item.id
        running[id] = Task { [weak self] in await self?.run(id) }
    }

    private func run(_ id: String) async {
        defer { running[id] = nil; pump() }
        guard let item = items.first(where: { $0.id == id }), var entry = ledger.entry(id: id) else { return }
        let o = options()

        guard let st = VaultFileStat.of(path: entry.path) else {
            finishFailed(item, entry: &entry, message: "The file is missing or cannot be read.", status: .failed)
            return
        }
        if st.size != entry.size || st.mtimeMs != entry.mtimeMs {
            if entry.uploadID != nil {
                // The upload had begun when the file changed: discard it, never delete the original.
                if let up = entry.uploadID { try? await api.cancel(up) }
                entry.uploadID = nil
                finishFailed(item, entry: &entry, message: VaultError.fileChanged.localizedDescription, status: .changed)
                return
            }
            entry.size = st.size; entry.mtimeMs = st.mtimeMs; entry.hash = nil
            item.size = st.size
            ledger.upsert(entry)
        }

        do {
            try await transport?.ensureReady()
            let title = o.titleFromName ? ((entry.name as NSString).deletingPathExtension) : nil
            let ticket = VaultUploadTicket(path: entry.path, name: entry.name, title: title, size: entry.size, started: st, hash: entry.hash, uploadID: entry.uploadID)
            let uploader = VaultUploader(api: api, options: uploadOptions(o))
            let box = ProgressGate()
            let outcome = try await uploader.run(ticket, onDeclared: { [weak self] upID, hash in
                Task { @MainActor in self?.declared(id, uploadID: upID, hash: hash) }
            }, onProgress: { [weak self] p in
                guard box.allow(p) else { return }
                Task { @MainActor in self?.progress(id, p) }
            })
            connectionIsGood()
            await completed(item, outcome: outcome, options: o)
        } catch is CancellationError {
            handleInterrupted(item)
        } catch let e as VaultError {
            await handleFailure(item, error: e)
        } catch {
            await handleFailure(item, error: .offline(error.localizedDescription))
        }
    }

    private final class ProgressGate: @unchecked Sendable {
        private let lock = NSLock(); private var last = Date.distantPast
        func allow(_ p: VaultUploadProgress) -> Bool {
            lock.lock(); defer { lock.unlock() }
            let n = Date()
            if p.done >= p.total || n.timeIntervalSince(last) > 0.15 { last = n; return true }
            return false
        }
    }

    private func declared(_ id: String, uploadID: String, hash: String?) {
        guard var e = ledger.entry(id: id), e.status == .uploading || e.status == .pending else { return }
        e.uploadID = uploadID
        if let hash { e.hash = hash }
        e.updatedAt = now()
        ledger.upsert(e)
    }

    private func progress(_ id: String, _ p: VaultUploadProgress) {
        guard let item = items.first(where: { $0.id == id }), item.status == .uploading else { return }
        item.phase = p.phase
        if p.phase == .uploading {
            let delta = p.done - item.sent
            if delta > 0 { sessionBytes += delta }
            item.sent = p.done
            meters[id, default: VaultSpeedMeter()].add(bytes: p.done, at: now().timeIntervalSinceReferenceDate)
            item.speed = meters[id]?.bytesPerSecond ?? 0
            item.eta = meters[id]?.eta(remaining: item.size - p.done)
        } else if p.phase == .hashing {
            item.sent = p.done
        } else {
            item.sent = item.size
        }
        summary.averageSpeed = sessionStart.map { sessionBytes > 0 ? Double(sessionBytes) / max(1, now().timeIntervalSince($0)) : 0 } ?? 0
    }

    // MARK: Outcomes

    private func completed(_ item: VaultItem, outcome: VaultUploadOutcome, options o: VaultSyncOptions) async {
        guard items.contains(where: { $0.id == item.id }), var e = ledger.entry(id: item.id) else { return }
        guard case .done(let itemID, let duplicate, _) = outcome.finish else { return }
        e.hash = outcome.hash ?? e.hash
        e.uploadID = outcome.uploadID
        e.itemID = itemID
        e.status = duplicate ? .duplicate : .done
        e.error = nil
        e.updatedAt = now()
        item.status = e.status
        item.sent = item.size
        item.speed = 0; item.eta = nil; item.phase = nil
        batch.done += 1; batch.bytes += item.size

        let decision = VaultDeletionPolicy.evaluate(.init(
            mode: e.mode, deletionEnabled: o.deleteEnabled, finish: outcome.finish, started: outcome.started,
            current: VaultFileStat.of(path: e.path), localHash: outcome.hash, serverHash: nil))
        log(.info, "Sent \(display(item)) (\(VaultFormat.bytes(item.size)))\(duplicate ? ", the vault already had it" : "").")
        switch decision {
        case .delete:
            if o.deleteDelayHours > 0 {
                e.deleteAfter = now().addingTimeInterval(TimeInterval(o.deleteDelayHours) * 3600)
                e.deleteHow = o.deleteMode.rawValue
                log(.info, "\(display(item)) will be removed from this Mac in \(o.deleteDelayHours) h unless cancelled.")
            } else {
                removeOriginal(&e, item: item, how: o.deleteMode)
            }
        case .keep(let reason):
            if e.mode == .move && o.deleteEnabled {
                e.error = "Kept on this Mac: \(reason.rawValue)."
                log(.warning, "Kept \(display(item)): \(reason.rawValue).")
                if reason == .fileChanged { e.status = .changed; item.status = .changed; item.error = VaultError.fileChanged.localizedDescription }
            }
        }
        ledger.upsert(e)
        item.error = e.error
        refreshSummary()
        historyVersion += 1
    }

    /// Delete the local file for good reasons only; every deletion is logged and recorded in the ledger.
    private func removeOriginal(_ e: inout VaultLedgerEntry, item: VaultItem?, how: VaultDeleteMode) {
        do {
            try VaultFileRemover.remove(path: e.path, how: how, trash: trash)
            e.status = .deleted
            e.deletedAt = now()
            e.deleteHow = how.rawValue
            e.deleteAfter = nil
            item?.status = .deleted
            batch.deleted += 1
            log(.info, "Removed the original of \(e.name) (\(how == .trash ? "moved to the Trash" : "deleted for good")).")
        } catch {
            e.error = "The upload succeeded but the original could not be removed: \(error.localizedDescription)"
            log(.warning, e.error ?? "")
        }
    }

    private func finishFailed(_ item: VaultItem, entry: inout VaultLedgerEntry, message: String, status: VaultEntryStatus) {
        entry.status = status; entry.error = message; entry.updatedAt = now()
        ledger.upsert(entry)
        item.status = status; item.error = message; item.speed = 0; item.eta = nil
        batch.failed += 1
        log(.error, "\(display(item)): \(message)")
        refreshSummary()
        historyVersion += 1
    }

    private func handleInterrupted(_ item: VaultItem) {
        guard items.contains(where: { $0.id == item.id }) else { return }
        if item.status == .paused { persist(item); return }          // the person paused this one
        item.status = .pending                                        // global pause or shutdown: keep its place
        item.speed = 0; item.eta = nil
        persist(item)
        refreshSummary()
    }

    private func handleFailure(_ item: VaultItem, error e: VaultError) async {
        guard items.contains(where: { $0.id == item.id }) else { return }
        item.speed = 0; item.eta = nil
        switch e {
        case .cancelled:
            handleInterrupted(item)
        case .fileChanged:
            if var entry = ledger.entry(id: item.id) {
                if let up = entry.uploadID { try? await api.cancel(up) }
                entry.uploadID = nil
                finishFailed(item, entry: &entry, message: e.localizedDescription, status: .changed)
            }
        case .offline, .serverLocked:
            wait(item, note: e.localizedDescription)
            apply(e)
        case .tokenRejected, .wrongRole, .uploadsDisabled, .certificateMismatch, .untrustedCertificate, .notConfigured, .invalidAddress, .sessionExpired:
            wait(item, note: e.localizedDescription)
            apply(e)
        case .insufficientStorage:
            wait(item, note: e.localizedDescription, delay: 120)
        case .quotaExceeded, .tooManyUploads, .rateLimited:
            wait(item, note: e.localizedDescription, delay: 30)
        case .uploadGone:
            if var entry = ledger.entry(id: item.id) { entry.uploadID = nil; ledger.upsert(entry) }
            item.status = .pending
        default:
            if var entry = ledger.entry(id: item.id) {
                if let up = entry.uploadID, !e.isTransient { try? await api.cancel(up); entry.uploadID = nil }
                finishFailed(item, entry: &entry, message: e.localizedDescription, status: .failed)
            }
        }
    }

    /// Back to the queue, to try again later.
    private func wait(_ item: VaultItem, note: String, delay: TimeInterval? = nil) {
        item.status = .pending
        item.waitingNote = note
        item.retryAt = delay.map { now().addingTimeInterval($0) }
        persist(item)
        refreshSummary()
    }

    // MARK: - Connection

    private func apply(_ e: VaultError) {
        switch e {
        case .offline(let m): connection = .offline(m); markOffline()
        case .serverLocked: connection = .locked; markOffline()
        case .uploadsDisabled: connection = .uploadsOff; blocked = e.localizedDescription
        case .tokenRejected, .wrongRole, .sessionExpired, .notConfigured: connection = .authFailed(e.localizedDescription); blocked = e.localizedDescription
        case .certificateMismatch(let seen): connection = .certificate(e.localizedDescription); blocked = e.localizedDescription; _ = seen
        case .untrustedCertificate(let fp): connection = .certificate(e.localizedDescription); blocked = e.localizedDescription; certificateOffer = fp
        case .invalidAddress(let m): connection = .offline(m); blocked = m
        default: break
        }
        if blocked != nil {
            notifyOnce("Vault Sync stopped", blocked ?? "")
            for t in running.values { t.cancel() }
        }
        startMonitorIfNeeded()
    }

    private func markOffline() {
        if offlineSince == nil { offlineSince = now() }
    }

    private func connectionIsGood() {
        if !connection.isOnline { connection = .online(version: "") }
        offlineSince = nil
        offlineNotified = false
    }

    /// Check the server now (also what the status light in the panel uses).
    func refreshConnection() async {
        do {
            try await transport?.ensureReady()
            let info = try await api.serverInfo()
            guard info.role == "uploader" || info.role == "admin" else { throw VaultError.wrongRole(info.role) }
            try await api.uploadsEnabled()
            connection = .online(version: info.version)
            blocked = nil
            offlineSince = nil
            offlineNotified = false
            pump()
        } catch let e as VaultError {
            apply(e)
        } catch {
            apply(.offline(error.localizedDescription))
        }
    }

    /// Background watcher: while files wait and the server is not reachable, ask again with growing pauses.
    private func startMonitorIfNeeded() {
        guard monitor == nil else { return }
        monitor = Task { [weak self] in
            var delay: TimeInterval = 5
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(delay))
                guard let self, !Task.isCancelled else { return }
                let waiting = self.items.contains { $0.status == .pending }
                if !waiting && self.blocked == nil { self.monitor = nil; return }
                if self.blocked != nil { delay = self.healthInterval; continue }   // needs the person; keep the light honest
                await self.refreshConnection()
                if self.connection.isOnline { self.monitor = nil; self.pump(); return }
                if let since = self.offlineSince, self.now().timeIntervalSince(since) > 600, !self.offlineNotified {
                    self.offlineNotified = true
                    self.notifyOnce("Vault server not reachable", "\(waiting ? "Files are waiting" : "Nothing is lost") — they will be sent when the server is back.")
                }
                delay = min(60, delay * 2)
            }
        }
    }

    /// The token, address or mode changed: drop the old session so the next request signs in again.
    func credentialsChanged() async {
        await api.session.forget()
        connection = .unknown
        blocked = nil
    }

    /// The "Test connection" button: a step by step report.
    func testConnection(tunnelNeeded: Bool) async -> [VaultTestStep] {
        var steps: [VaultTestStep] = []
        func fail(_ title: String, _ e: Error) { steps.append(.init(title: title, result: .failed((e as? VaultError)?.localizedDescription ?? e.localizedDescription))) }
        connection = .checking
        if tunnelNeeded {
            do { try await transport?.ensureReady(); steps.append(.init(title: "SSH tunnel", result: .ok("connected"))) }
            catch { fail("SSH tunnel", error); apply((error as? VaultError) ?? .offline(error.localizedDescription)); return steps }
        }
        do { _ = try await api.health(); steps.append(.init(title: "Server reachable", result: .ok("answers"))) }
        catch { fail("Server reachable", error); apply((error as? VaultError) ?? .offline(error.localizedDescription)); return steps }
        do {
            let info = try await api.serverInfo()
            steps.append(.init(title: "Token accepted", result: .ok("session started for “\(info.tokenName)”")))
            guard info.role == "uploader" || info.role == "admin" else {
                let e = VaultError.wrongRole(info.role)
                steps.append(.init(title: "Role", result: .failed(e.localizedDescription))); apply(e); return steps
            }
            steps.append(.init(title: "Role", result: .ok(info.role)))
            do { try await api.uploadsEnabled(); steps.append(.init(title: "Uploads enabled", result: .ok("vaultvid \(info.version)"))) }
            catch { fail("Uploads enabled", error); apply((error as? VaultError) ?? .offline(error.localizedDescription)); return steps }
            connection = .online(version: info.version)
            blocked = nil
            pump()
        } catch {
            fail("Token accepted", error)
            apply((error as? VaultError) ?? .offline(error.localizedDescription))
        }
        return steps
    }

    // MARK: - Deferred deletion

    var pendingDeletions: [VaultLedgerEntry] {
        _ = historyVersion
        return ledger.entries(status: [.done, .duplicate]).filter { $0.deleteAfter != nil && $0.deletedAt == nil }
    }

    /// Remove originals whose waiting time is over, re-checking each one first.
    func sweepDeletions() {
        let o = options()
        for var e in pendingDeletions {
            guard let due = e.deleteAfter, due <= now() else { continue }
            switch VaultDeletionPolicy.evaluateDeferred(entry: e, current: VaultFileStat.of(path: e.path), deletionEnabled: o.deleteEnabled) {
            case .delete:
                removeOriginal(&e, item: items.first { $0.id == e.id }, how: VaultDeleteMode(rawValue: e.deleteHow ?? "") ?? o.deleteMode)
            case .keep(let reason):
                e.deleteAfter = nil
                e.error = "Kept on this Mac: \(reason.rawValue)."
                if reason == .fileChanged { e.status = .changed }
                log(.warning, "Kept \(e.name): \(reason.rawValue).")
            }
            e.updatedAt = now()
            ledger.upsert(e)
        }
        historyVersion += 1
        if batch.deleted > 0 && running.isEmpty { flushBatch() }
    }

    func cancelDeletion(_ id: String) {
        guard var e = ledger.entry(id: id) else { return }
        e.deleteAfter = nil; e.mode = .copy; e.updatedAt = now()
        ledger.upsert(e)
        historyVersion += 1
        log(.info, "Deletion cancelled for \(e.name); the file stays.")
    }

    private func startDeletionTimer() {
        deletionTimer?.cancel()
        deletionTimer = Task { [weak self] in
            while !Task.isCancelled {
                self?.sweepDeletions()
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    // MARK: - Watching

    /// Start or stop folder watching to match the settings.
    func configureWatch(folders: [String], enabled: Bool) {
        watcher?.stop(); watcher = nil
        trackerTimer?.cancel(); trackerTimer = nil
        watchRoots = enabled ? folders : []
        guard enabled, !folders.isEmpty else { return }
        tracker = VaultStabilityTracker(stableFor: TimeInterval(options().stableSeconds))
        let w = VaultWatcher { [weak self] paths in Task { @MainActor in self?.handleWatchPaths(paths) } }
        w.start(folders: folders)
        watcher = w
        log(.info, "Watching \(folders.count) folder(s).")
    }

    func handleWatchPaths(_ paths: [String]) {
        let filter = options().filter
        for p in paths {
            guard let root = watchRoots.first(where: { p.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }) else { continue }
            let rel = String(p.dropFirst(root.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            // Hidden folders inside the watched folder hide what is in them.
            if filter.ignoreHidden, rel.split(separator: "/").dropLast().contains(where: { $0.hasPrefix(".") }) { continue }
            var l = stat()
            guard lstat(p, &l) == 0, (l.st_mode & S_IFMT) == S_IFREG else { continue }   // no symlinks
            guard let st = VaultFileStat.of(path: p) else { continue }
            if filter.skipReason(name: (p as NSString).lastPathComponent, relativePath: rel, size: st.size) != nil { continue }
            tracker.observe(path: p, stat: st, now: now())
        }
        startTrackerTimer()
    }

    private func startTrackerTimer() {
        guard trackerTimer == nil, tracker.pendingCount > 0 else { return }
        trackerTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard let self else { return }
                if !self.takeStableFiles() { self.trackerTimer = nil; return }
            }
        }
    }

    /// Returns false when nothing is left to watch for.
    @discardableResult
    func takeStableFiles() -> Bool {
        let stable = tracker.takeStable(now: now()) { VaultFileStat.of(path: $0) }
        if !stable.isEmpty {
            enqueue(stable.map { VaultCandidate(path: $0.0, size: $0.1.size, mtimeMs: $0.1.mtimeMs) }, source: .watch)
        }
        return tracker.pendingCount > 0
    }

    // MARK: - Bookkeeping

    private func persist(_ item: VaultItem) {
        guard var e = ledger.entry(id: item.id) else { return }
        e.status = item.status; e.error = item.error; e.updatedAt = now()
        ledger.upsert(e)
    }

    private func refreshSummary() {
        var s = summary
        s.waiting = items.filter { $0.status == .pending }.count
        s.active = items.filter { $0.status == .uploading }.count
        s.paused = items.filter { $0.status == .paused }.count
        s.done = items.filter { $0.status.isFinished }.count
        s.failed = items.filter { $0.status == .failed || $0.status == .changed }.count
        s.sentBytes = sessionBytes
        summary = s
    }

    private func updateIdle() {
        refreshSummary()
        let busy = items.contains { $0.status == .uploading } || !running.isEmpty
        let waiting = items.contains { $0.status == .pending }
        if !busy && !waiting {
            flushBatch()
            sessionBytes = 0; sessionStart = nil
            transport?.idle()
        } else if waiting && !busy && !connection.isOnline { startMonitorIfNeeded() }
    }

    private func flushBatch() {
        guard batch.done > 0 || batch.failed > 0 || batch.deleted > 0 else { return }
        var parts: [String] = []
        if batch.done > 0 { parts.append("\(batch.done) file\(batch.done == 1 ? "" : "s") sent (\(VaultFormat.bytes(batch.bytes)))") }
        if batch.failed > 0 { parts.append("\(batch.failed) failed") }
        if batch.deleted > 0 { parts.append("\(batch.deleted) original\(batch.deleted == 1 ? "" : "s") removed from this Mac") }
        let text = parts.joined(separator: ", ") + "."
        notifyOnce(batch.failed > 0 ? "Vault Sync finished with problems" : "Vault Sync finished", text)
        batch = Batch()
    }

    private func notifyOnce(_ title: String, _ body: String) {
        guard options().notify else { return }
        notifyUser?(title, body)
    }

    private func display(_ item: VaultItem) -> String {
        options().maskNames ? "file #\(item.id.prefix(4))" : item.name
    }

    private func log(_ level: LogEntry.LogLevel, _ message: String) {
        onLog?(level, "[vault] " + message)
    }
}
