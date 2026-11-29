import XCTest
@testable import Pathfinder

final class Notes: @unchecked Sendable {
    private let lock = NSLock(); private(set) var all: [(String, String)] = []
    func add(_ t: String, _ b: String) { lock.lock(); all.append((t, b)); lock.unlock() }
}

final class Box<T>: @unchecked Sendable {
    var value: T
    init(_ v: T) { value = v }
}

@MainActor
final class VaultSyncManagerTests: XCTestCase {
    var dir: URL!
    var rig: VaultRig!
    var manager: VaultSyncManager!
    var opts: Box<VaultSyncOptions>!
    var notes: Notes!
    var clock: Box<Date>!

    override func setUp() async throws {
        dir = TempDir.make("mgr")
        notes = Notes()
        clock = Box(Date())
        try build(ledger: VaultLedger(url: nil))
    }
    override func tearDown() async throws {
        manager.stop()
        try? FileManager.default.removeItem(at: dir)
    }

    private func build(ledger: VaultLedger, options: VaultSyncOptions? = nil) {
        rig = rig ?? VaultRig()
        opts = opts ?? Box(options ?? VaultSyncOptions())
        let box = opts!
        manager = VaultSyncManager(ledger: ledger, api: rig.api, options: { box.value }, uploadOptions: { _ in
            var u = VaultUploadOptions()
            u.pieceSize = 262_144; u.maxAttempts = 2; u.baseDelay = 0.01; u.maxDelay = 0.02; u.finishPollInterval = 0.01
            u.sleep = { try await Task.sleep(for: .milliseconds(Int($0 * 1000))) }
            return u
        })
        manager.healthInterval = 0.2
        let n = notes!
        manager.notifyUser = { n.add($0, $1) }
        manager.trash = { try FileManager.default.removeItem(at: $0) }      // stands in for the Trash (the real one has its own test)
        let c = clock!
        manager.now = { c.value }
    }

    private func candidate(_ url: URL) -> VaultCandidate {
        let s = VaultFileStat.of(path: url.path)!
        return VaultCandidate(path: url.path, size: s.size, mtimeMs: s.mtimeMs)
    }

    private func waitUntil(_ timeout: TimeInterval = 10, _ what: String = "", _ cond: () -> Bool) async {
        let end = Date().addingTimeInterval(timeout)
        while !cond() && Date() < end { try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(cond(), "timed out: \(what)")
    }

    private func settle() async { await waitUntil(15, "queue idle") { self.manager.items.allSatisfy { !$0.status.isActive } } }

    private func entry(_ item: VaultItem) -> VaultLedgerEntry { manager.ledger.entry(id: item.id)! }

    // MARK: Copy / move

    func testCopyModeUploadsAndKeepsTheOriginal() async throws {
        let f = TempDir.write(dir, "a.mp4", bytes: 600_000)
        manager.enqueue([candidate(f)], source: .manual)
        await settle()
        let item = manager.items[0]
        XCTAssertEqual(item.status, .done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.path))
        let e = entry(item)
        XCTAssertNotNil(e.itemID); XCTAssertEqual(e.hash, Blake3.hash(try Data(contentsOf: f)))
        XCTAssertEqual(rig.server.uploads[e.uploadID!]?.data, try Data(contentsOf: f))
    }

    func testMoveModeWithDeletionOnRemovesOriginalAndRecordsIt() async throws {
        opts.value.mode = .move; opts.value.deleteEnabled = true
        let f = TempDir.write(dir, "b.mp4", bytes: 300_000)
        manager.enqueue([candidate(f)], source: .manual)
        await settle()
        XCTAssertEqual(manager.items[0].status, .deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.path))
        let e = entry(manager.items[0])
        XCTAssertNotNil(e.deletedAt); XCTAssertEqual(e.deleteHow, "trash"); XCTAssertNotNil(e.itemID)
    }

    func testMoveModeWithDeletionOptionOffKeepsOriginal() async throws {
        opts.value.mode = .move; opts.value.deleteEnabled = false
        let f = TempDir.write(dir, "c.mp4", bytes: 300_000)
        manager.enqueue([candidate(f)], source: .manual)
        await settle()
        XCTAssertEqual(manager.items[0].status, .done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.path))
    }

    func testPermanentDeleteMode() async throws {
        opts.value.mode = .move; opts.value.deleteEnabled = true; opts.value.deleteMode = .permanent
        nonisolated(unsafe) var trashCalled = false
        manager.trash = { _ in trashCalled = true }
        let f = TempDir.write(dir, "d.mp4", bytes: 300_000)
        manager.enqueue([candidate(f)], source: .manual)
        await settle()
        XCTAssertEqual(manager.items[0].status, .deleted)
        XCTAssertFalse(trashCalled)
        XCTAssertEqual(entry(manager.items[0]).deleteHow, "permanent")
    }

    func testDelayedDeletionKeepsFileThenSweepsIt() async throws {
        opts.value.mode = .move; opts.value.deleteEnabled = true; opts.value.deleteDelayHours = 24
        let f = TempDir.write(dir, "e.mp4", bytes: 300_000)
        manager.enqueue([candidate(f)], source: .manual)
        await settle()
        XCTAssertEqual(manager.items[0].status, .done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.path))
        XCTAssertEqual(manager.pendingDeletions.count, 1)
        manager.sweepDeletions()
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.path), "not due yet")
        clock.value = clock.value.addingTimeInterval(25 * 3600)
        manager.sweepDeletions()
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.path))
        XCTAssertEqual(manager.ledger.entry(id: manager.items[0].id)?.status, .deleted)
        XCTAssertTrue(manager.pendingDeletions.isEmpty)
    }

    func testDelayedDeletionIsSkippedWhenFileChangedMeanwhile() async throws {
        opts.value.mode = .move; opts.value.deleteEnabled = true; opts.value.deleteDelayHours = 1
        let f = TempDir.write(dir, "f.mp4", bytes: 300_000)
        manager.enqueue([candidate(f)], source: .manual)
        await settle()
        try Data(count: 300_000).write(to: f)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(500)], ofItemAtPath: f.path)
        clock.value = clock.value.addingTimeInterval(2 * 3600)
        manager.sweepDeletions()
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.path))
        XCTAssertTrue(manager.pendingDeletions.isEmpty)
        XCTAssertEqual(manager.ledger.entry(id: manager.items[0].id)?.status, .changed)
    }

    func testCancelledDeletionKeepsTheFile() async throws {
        opts.value.mode = .move; opts.value.deleteEnabled = true; opts.value.deleteDelayHours = 1
        let f = TempDir.write(dir, "g.mp4", bytes: 300_000)
        manager.enqueue([candidate(f)], source: .manual)
        await settle()
        manager.cancelDeletion(manager.items[0].id)
        clock.value = clock.value.addingTimeInterval(2 * 3600)
        manager.sweepDeletions()
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.path))
    }

    func testServerRefusalKeepsOriginal() async throws {
        opts.value.mode = .move; opts.value.deleteEnabled = true
        rig.server.forceStatus = [(match: { $0.path.hasSuffix("/finish") }, status: 422, code: "invalid_request", headers: [:])]
        let f = TempDir.write(dir, "h.mp4", bytes: 300_000)
        manager.enqueue([candidate(f)], source: .manual)
        await settle()
        XCTAssertEqual(manager.items[0].status, .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.path))
    }

    func testHashMismatchFromServerKeepsOriginal() async throws {
        opts.value.mode = .move; opts.value.deleteEnabled = true
        rig.server.forceStatus = [(match: { $0.path.hasSuffix("/finish") }, status: 422, code: "hash_mismatch", headers: [:])]
        let f = TempDir.write(dir, "i.mp4", bytes: 300_000)
        manager.enqueue([candidate(f)], source: .manual)
        await settle()
        XCTAssertEqual(manager.items[0].status, .failed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.path))
    }

    func testServerReportingADifferentSizeKeepsOriginal() async throws {
        opts.value.mode = .move; opts.value.deleteEnabled = true
        rig.server.finishSizeOverride = 12345
        let f = TempDir.write(dir, "j.mp4", bytes: 300_000)
        manager.enqueue([candidate(f)], source: .manual)
        await settle()
        XCTAssertEqual(manager.items[0].status, .done)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.path))
        XCTAssertTrue(entry(manager.items[0]).error?.contains("size") ?? false)
    }

    func testFileChangedWhileUploadingIsMarkedAndNeverDeleted() async throws {
        opts.value.mode = .move; opts.value.deleteEnabled = true
        let f = TempDir.write(dir, "k.mp4", bytes: 1_000_000)
        rig.server.onPatch = { _, stored in
            if stored == 262_144, let h = try? FileHandle(forWritingTo: f) { try? h.seekToEnd(); try? h.write(contentsOf: Data([9])); try? h.close() }
        }
        manager.enqueue([candidate(f)], source: .manual)
        await settle()
        XCTAssertEqual(manager.items[0].status, .changed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.path))
        XCTAssertGreaterThan(rig.server.count("DELETE", "/api/v1/uploads/"), 0, "the half upload is removed from the server")
        // "Upload again" sends what is there now, and then the move rules apply.
        rig.server.onPatch = nil
        manager.retry(manager.items[0].id)
        await settle()
        XCTAssertEqual(manager.items[0].status, .deleted)
    }

    func testDuplicateWithHashIsDeletedInMoveMode() async throws {
        opts.value.mode = .move; opts.value.deleteEnabled = true
        let f = TempDir.write(dir, "l.mp4", bytes: 300_000)
        let copy = TempDir.write(dir, "l-copy.mp4", bytes: 300_000)
        manager.enqueue([candidate(f)], source: .manual)
        await settle()
        manager.enqueue([candidate(copy)], source: .manual)
        await settle()
        XCTAssertEqual(manager.items[1].status, .deleted)
        XCTAssertEqual(rig.server.items.count, 1, "one stored item, the duplicate was recognised")
        XCTAssertEqual(entry(manager.items[1]).itemID, entry(manager.items[0]).itemID)
    }

    func testDuplicateWithoutClientHashIsNotTrusted() async throws {
        opts.value.mode = .move; opts.value.deleteEnabled = true
        let noHash: (VaultSyncOptions) -> VaultUploadOptions = { _ in
            var u = VaultUploadOptions(); u.computeHash = false; u.pieceSize = 262_144; u.baseDelay = 0.01; u.maxAttempts = 2
            u.sleep = { try await Task.sleep(for: .milliseconds(Int($0 * 1000))) }
            return u
        }
        let box = opts!
        manager = VaultSyncManager(ledger: manager.ledger, api: rig.api, options: { box.value }, uploadOptions: noHash)
        manager.trash = { try FileManager.default.removeItem(at: $0) }
        let a = TempDir.write(dir, "m1.mp4", bytes: 300_000), b = TempDir.write(dir, "m2.mp4", bytes: 300_000)
        manager.enqueue([candidate(a)], source: .manual)
        await settle()
        XCTAssertEqual(manager.items[0].status, .deleted, "a plain 'done' with matching size may go")
        manager.enqueue([candidate(b)], source: .manual)
        await settle()
        XCTAssertEqual(manager.items[1].status, .duplicate)
        XCTAssertTrue(FileManager.default.fileExists(atPath: b.path), "a duplicate with no client hash is never trusted")
    }

    // MARK: Outages

    func testNetworkDeadDuringFinishLeavesFileAndFinishesWhenBack() async throws {
        opts.value.mode = .move; opts.value.deleteEnabled = true
        let f = TempDir.write(dir, "n.mp4", bytes: 300_000)
        rig.server.dropNext = 50
        rig.server.dropWhen = { $0.path.hasSuffix("/finish") }
        manager.enqueue([candidate(f)], source: .manual)
        await waitUntil(10, "item waits offline") { if case .offline = self.manager.connection { return self.manager.items[0].status == .pending }; return false }
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.path))
        XCTAssertNotEqual(manager.items[0].status, .failed, "an outage is not a permanent failure")
        rig.server.dropNext = 0
        await manager.refreshConnection()
        await settle()
        XCTAssertEqual(manager.items[0].status, .deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: f.path))
    }

    func testLockedServerKeepsQueueWaitingThenContinues() async throws {
        let f = TempDir.write(dir, "o.mp4", bytes: 300_000)
        rig.server.serverLocked = true
        manager.enqueue([candidate(f)], source: .manual)
        await waitUntil(10, "locked") { self.manager.connection == .locked }
        XCTAssertEqual(manager.items[0].status, .pending)
        rig.server.serverLocked = false
        await manager.refreshConnection()
        await settle()
        XCTAssertEqual(manager.items[0].status, .done)
    }

    func testRevokedTokenStopsTheQueueAndNotifiesOnce() async throws {
        rig.server.tokenValid = false
        let files = (0..<3).map { TempDir.write(dir, "p\($0).mp4", bytes: 100_000) }
        manager.enqueue(files.map(candidate), source: .manual)
        await waitUntil(10, "blocked") { self.manager.blocked != nil }
        XCTAssertTrue(manager.items.allSatisfy { $0.status == .pending || $0.status == .uploading })
        if case .authFailed = manager.connection {} else { XCTFail("\(manager.connection)") }
        XCTAssertEqual(notes.all.filter { $0.0 == "Vault Sync stopped" }.count, 1)
    }

    func testUploadsDisabledIsReported() async throws {
        rig.server.uploadsEnabled = false
        let f = TempDir.write(dir, "q.mp4", bytes: 100_000)
        manager.enqueue([candidate(f)], source: .manual)
        await waitUntil(10, "uploads off") { self.manager.connection == .uploadsOff }
        XCTAssertNotNil(manager.blocked)
    }

    func testPermanentRejectionsFailOnlyThatFile() async throws {
        rig.server.maxSize = 150_000
        let big = TempDir.write(dir, "big.mp4", bytes: 300_000), small = TempDir.write(dir, "small.mp4", bytes: 100_000)
        manager.enqueue([candidate(big), candidate(small)], source: .manual)
        await settle()
        XCTAssertEqual(manager.items[0].status, .failed)
        XCTAssertEqual(manager.items[1].status, .done)
        XCTAssertTrue(manager.items[0].error?.contains("larger") ?? false)
    }

    // MARK: Queue controls and recovery

    func testEnqueueSkipsFilesAlreadyInTheLedgerButNotChangedOnes() async throws {
        let f = TempDir.write(dir, "r.mp4", bytes: 100_000)
        XCTAssertEqual(manager.enqueue([candidate(f)], source: .manual).added, 1)
        await settle()
        XCTAssertEqual(manager.enqueue([candidate(f)], source: .manual).skipped, 1)
        try Data(count: 100_001).write(to: f)
        XCTAssertEqual(manager.enqueue([candidate(f)], source: .manual).added, 1, "a changed file is a new upload")
        await settle()
        XCTAssertEqual(manager.ledger.count(), 2)
    }

    func testConcurrencyIsRespectedAndPauseResumeWorkPerItem() async throws {
        opts.value.concurrency = 2
        rig.server.latency = 0.15
        let files = (0..<4).map { TempDir.write(dir, "s\($0).mp4", bytes: 900_000, seed: UInt8($0)) }
        manager.enqueue(files.map(candidate), source: .manual)
        var maxActive = 0
        await waitUntil(10, "two active") { maxActive = max(maxActive, self.manager.items.filter { $0.status == .uploading }.count); return maxActive >= 2 }
        XCTAssertEqual(maxActive, 2)
        let first = manager.items[0]
        manager.pause(first.id)
        XCTAssertEqual(first.status, .paused)
        for _ in 0..<30 { maxActive = max(maxActive, manager.items.filter { $0.status == .uploading }.count); try? await Task.sleep(for: .milliseconds(20)) }
        XCTAssertLessThanOrEqual(maxActive, 2)
        rig.server.latency = 0
        await waitUntil(15, "others done") { self.manager.items.dropFirst().allSatisfy { $0.status == .done } }
        XCTAssertEqual(first.status, .paused, "a paused item stays paused")
        manager.resume(first.id)
        await settle()
        XCTAssertEqual(first.status, .done)
        XCTAssertEqual(rig.server.items.count, 4)
    }

    func testGlobalPauseHoldsEverythingAndResumeContinues() async throws {
        rig.server.latency = 0.1
        let files = (0..<3).map { TempDir.write(dir, "t\($0).mp4", bytes: 600_000, seed: UInt8($0 + 10)) }
        manager.enqueue(files.map(candidate), source: .manual)
        await waitUntil(5, "started") { self.manager.items.contains { $0.status == .uploading } }
        manager.pauseAll()
        try? await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(manager.items.allSatisfy { $0.status == .pending }, "interrupted items keep their place in the queue")
        XCTAssertTrue(manager.isPaused)
        rig.server.latency = 0
        manager.resumeAll()
        await settle()
        XCTAssertTrue(manager.items.allSatisfy { $0.status == .done })
    }

    func testCancelRemovesTheItemAndTheServerUpload() async throws {
        rig.server.latency = 0.2
        let f = TempDir.write(dir, "u.mp4", bytes: 1_500_000)
        manager.enqueue([candidate(f)], source: .manual)
        await waitUntil(5, "uploading") { self.manager.ledger.all().first?.uploadID != nil }
        manager.cancel(manager.items[0].id)
        XCTAssertTrue(manager.items.isEmpty)
        await waitUntil(5, "server delete") { self.rig.server.count("DELETE", "/api/v1/uploads/") > 0 }
        XCTAssertEqual(manager.ledger.count(), 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.path))
    }

    func testRestartRestoresQueueAndContinuesFromTheServersOffset() async throws {
        let f = TempDir.write(dir, "v.mp4", bytes: 1_048_576)
        let data = try Data(contentsOf: f)
        let up = try await rig.api.createUpload(name: "v.mp4", size: Int64(data.count), hash: Blake3.hash(data), title: nil)
        _ = try await rig.api.patch(up.id, offset: 0, data: data.prefix(524_288))
        // What a crash leaves behind: a ledger row in "uploading" with the upload id.
        let ledger = manager.ledger
        let s = VaultFileStat.of(path: f.path)!
        ledger.upsert(VaultLedgerEntry(id: "row1", path: f.path, size: s.size, mtimeMs: s.mtimeMs, hash: Blake3.hash(data), status: .uploading, uploadID: up.id))
        manager.stop()
        rig.server.reset()
        build(ledger: ledger)
        manager.start()
        XCTAssertEqual(manager.items.count, 1)
        await settle()
        XCTAssertEqual(manager.items[0].status, .done)
        XCTAssertEqual(rig.server.uploads[up.id]?.data, data)
        XCTAssertEqual(rig.server.count("PATCH", "/api/v1/uploads/"), 2, "only the second half is sent (2 x 256 KiB pieces)")
    }

    func testBatchOfFilesGivesOneNotification() async throws {
        opts.value.mode = .move; opts.value.deleteEnabled = true
        let files = (0..<6).map { TempDir.write(dir, "w\($0).mp4", bytes: 50_000, seed: UInt8($0 + 30)) }
        manager.enqueue(files.map(candidate), source: .manual)
        await settle()
        await waitUntil(5, "summary notification") { !self.notes.all.isEmpty }
        XCTAssertEqual(notes.all.count, 1)
        XCTAssertTrue(notes.all[0].1.contains("6 files sent"))
        XCTAssertTrue(notes.all[0].1.contains("6 originals removed"))
    }

    func testThousandsOfSmallFilesQueueQuicklyAndFinish() async throws {
        for i in 0..<400 { TempDir.write(dir, "bulk/f\(i).mp4", bytes: 2_000, seed: UInt8(i % 250)) }
        let scan = await manager.preview(roots: [dir.appendingPathComponent("bulk")])
        XCTAssertEqual(scan.candidates.count, 400)
        let t0 = Date()
        manager.enqueue(scan.candidates, source: .manual)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 3, "queueing does not block the main actor")
        await waitUntil(60, "bulk done") { self.manager.items.allSatisfy { $0.status.isFinished } }
        XCTAssertEqual(manager.items.filter { $0.status == .done || $0.status == .duplicate }.count, 400)
    }

    func testForgetHistoryClearsLedgerButNotTheQueue() async throws {
        let a = TempDir.write(dir, "x1.mp4", bytes: 50_000), b = TempDir.write(dir, "x2.mp4", bytes: 50_001)
        manager.enqueue([candidate(a)], source: .manual)
        await settle()
        rig.server.latency = 5
        manager.enqueue([candidate(b)], source: .manual)
        await waitUntil(5, "second active") { self.manager.items.last?.status == .uploading }
        manager.forgetHistory()
        XCTAssertEqual(manager.ledger.count(), 1)
        XCTAssertTrue(manager.history().isEmpty)
        XCTAssertEqual(rig.server.items.count, 1, "the vault itself is untouched")
    }

    // MARK: Watch

    func testWatchedFilesAreQueuedOnlyOnceStableAndTemporaryOnesIgnored() async throws {
        manager.configureWatch(folders: [], enabled: false)
        let root = dir.path
        manager.configureWatch(folders: [root], enabled: true)
        defer { manager.configureWatch(folders: [], enabled: false) }
        let growing = TempDir.write(dir, "growing.mp4", bytes: 1000)
        let temp = TempDir.write(dir, "pending.mp4.part", bytes: 1000)
        let hidden = TempDir.write(dir, ".hidden/x.mp4", bytes: 1000)
        let text = TempDir.write(dir, "notes.txt", bytes: 10)
        manager.handleWatchPaths([growing.path, temp.path, hidden.path, text.path])
        XCTAssertTrue(manager.takeStableFiles())
        XCTAssertTrue(manager.items.isEmpty, "not stable yet")
        clock.value = clock.value.addingTimeInterval(5)
        try Data(count: 2000).write(to: growing)           // still growing
        manager.handleWatchPaths([growing.path])
        _ = manager.takeStableFiles()
        XCTAssertTrue(manager.items.isEmpty)
        clock.value = clock.value.addingTimeInterval(11)
        XCTAssertFalse(manager.takeStableFiles())
        XCTAssertEqual(manager.items.map(\.name), ["growing.mp4"])
        XCTAssertEqual(manager.items[0].source, .watch)
    }

    func testDownloadIntegrationUsesTheRealExtensionAsName() async throws {
        let f = TempDir.write(dir, "movie.jpg", bytes: 50_000)     // disguised download
        manager.enqueueDownloaded(path: f.path, realExtension: "mp4")
        await settle()
        let e = entry(manager.items[0])
        XCTAssertEqual(e.source, .download)
        XCTAssertEqual(rig.server.uploads[e.uploadID!]?.name, "movie.mp4")
        manager.enqueueDownloaded(path: dir.appendingPathComponent("x.mp4.part").path, realExtension: nil)
        XCTAssertEqual(manager.items.count, 1, "temporary files are never queued")
    }

    func testConnectionTestReportsEachStep() async throws {
        var steps = await manager.testConnection(tunnelNeeded: false)
        XCTAssertEqual(steps.map(\.title), ["Server reachable", "Token accepted", "Role", "Uploads enabled"])
        XCTAssertTrue(steps.allSatisfy { if case .ok = $0.result { return true }; return false })
        XCTAssertTrue(manager.connection.isOnline)

        rig.server.role = "read_only"
        steps = await manager.testConnection(tunnelNeeded: false)
        guard case .failed(let m) = steps.last!.result else { return XCTFail() }
        XCTAssertTrue(m.contains("uploader"))
        rig.server.role = "uploader"; rig.server.uploadsEnabled = false
        steps = await manager.testConnection(tunnelNeeded: false)
        guard case .failed(let m2) = steps.last!.result else { return XCTFail() }
        XCTAssertTrue(m2.contains("--enable-upload"))
        rig.server.uploadsEnabled = true; rig.server.tokenValid = false
        rig.server.revokedFamilies = Set(rig.server.accessTokens.values.map(\.family))    // the token was revoked: its sessions die too
        steps = await manager.testConnection(tunnelNeeded: false)
        XCTAssertEqual(steps.last?.title, "Token accepted")
        guard case .failed(let m3) = steps.last!.result else { return XCTFail() }
        XCTAssertTrue(m3.contains("refused"))
    }
}
