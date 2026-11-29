import XCTest
@testable import Pathfinder

private final class Sleeps: @unchecked Sendable {
    private let lock = NSLock(); private(set) var values: [TimeInterval] = []
    func add(_ s: TimeInterval) { lock.lock(); values.append(s); lock.unlock() }
}

private func runUpload(_ rig: VaultRig, _ t: VaultUploadTicket, piece: Int64, sleeps: Sleeps, attempts: Int, bps: Int64?, progress: Progress) async throws -> VaultUploadOutcome {
    var o = VaultUploadOptions()
    o.pieceSize = piece; o.maxAttempts = attempts; o.bytesPerSecond = bps
    o.sleep = { sleeps.add($0) }
    return try await VaultUploader(api: rig.api, options: o).run(t, onDeclared: { id, _ in progress.declared(id) }, onProgress: { progress.add($0) })
}

private final class Progress: @unchecked Sendable {
    private let lock = NSLock(); private(set) var events: [VaultUploadProgress] = []; private(set) var uploadID: String?
    func add(_ p: VaultUploadProgress) { lock.lock(); events.append(p); lock.unlock() }
    func declared(_ id: String) { lock.lock(); uploadID = id; lock.unlock() }
}

final class VaultUploaderTests: XCTestCase {
    var dir: URL!
    override func setUp() { dir = TempDir.make("up") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    private func ticket(_ url: URL, hash: String? = nil, uploadID: String? = nil) -> VaultUploadTicket {
        let st = VaultFileStat.of(path: url.path)!
        return VaultUploadTicket(path: url.path, name: url.lastPathComponent, title: nil, size: st.size, started: st, hash: hash, uploadID: uploadID)
    }

    private func run(_ rig: VaultRig, _ t: VaultUploadTicket, piece: Int64 = 262_144, sleeps: Sleeps = Sleeps(), attempts: Int = 6,
                     bps: Int64? = nil, progress: Progress = Progress()) async throws -> VaultUploadOutcome {
        try await runUpload(rig, t, piece: piece, sleeps: sleeps, attempts: attempts, bps: bps, progress: progress)
    }

    private func contents(_ rig: VaultRig, _ id: String) -> Data? { rig.server.uploads[id]?.data }

    func testUploadsAFileInPiecesAndServerHasIdenticalBytes() async throws {
        let rig = VaultRig()
        let f = TempDir.write(dir, "a.mp4", bytes: 1_300_000)
        let progress = Progress()
        let out = try await run(rig, ticket(f), progress: progress)
        XCTAssertEqual(contents(rig, out.uploadID), try Data(contentsOf: f))
        guard case .done(let item, let dup, let size) = out.finish else { return XCTFail() }
        XCTAssertFalse(item.isEmpty); XCTAssertFalse(dup); XCTAssertEqual(size, 1_300_000)
        XCTAssertEqual(out.hash, Blake3.hash(try Data(contentsOf: f)))
        XCTAssertEqual(rig.server.count("PATCH", "/api/v1/uploads/"), 5, "1.3 MB in 256 KiB pieces")
        let sent = progress.events.filter { $0.phase == .uploading }.map(\.done)
        XCTAssertEqual(sent, sent.sorted())
        XCTAssertEqual(sent.last, 1_300_000)
    }

    func testPieceSizeRoundsDownToChunkMultiple() async throws {
        let rig = VaultRig()
        let f = TempDir.write(dir, "b.mp4", bytes: 1_000_000)
        _ = try await run(rig, ticket(f), piece: 300_000)    // 300000 -> 262144
        XCTAssertEqual(rig.server.count("PATCH", "/api/v1/uploads/"), 4)
    }

    func testNetworkDropMidUploadResumesFromServerOffset() async throws {
        let rig = VaultRig()
        let f = TempDir.write(dir, "c.mp4", bytes: 1_000_000)
        rig.server.dropAfterBytes = 524_288          // the 2nd piece is stored but its answer is lost
        let sleeps = Sleeps()
        let out = try await run(rig, ticket(f), sleeps: sleeps)
        XCTAssertEqual(contents(rig, out.uploadID), try Data(contentsOf: f))
        XCTAssertEqual(sleeps.values, [1], "one backoff, then straight on from the server's position")
    }

    func testBackoffGrowsExponentiallyAndStopsAtTheLimit() async throws {
        let rig = VaultRig()
        let f = TempDir.write(dir, "d.mp4", bytes: 300_000)
        rig.server.dropNext = 3
        rig.server.dropWhen = { $0.method == "PATCH" }
        let sleeps = Sleeps()
        _ = try await run(rig, ticket(f), sleeps: sleeps)
        XCTAssertEqual(sleeps.values, [1, 2, 4])

        let rig2 = VaultRig()
        rig2.server.dropNext = 100
        rig2.server.dropWhen = { $0.method == "PATCH" }
        let sleeps2 = Sleeps()
        do { _ = try await run(rig2, ticket(f), sleeps: sleeps2, attempts: 3); XCTFail() }
        catch { guard case .offline? = error as? VaultError else { return XCTFail("\(error)") } }
        XCTAssertEqual(sleeps2.values, [1, 2, 4])
    }

    func testBackoffIsCapped() {
        XCTAssertEqual(VaultBackoff.delay(attempt: 0, base: 1, cap: 30), 1)
        XCTAssertEqual(VaultBackoff.delay(attempt: 3, base: 1, cap: 30), 8)
        XCTAssertEqual(VaultBackoff.delay(attempt: 10, base: 1, cap: 30), 30)
    }

    func testOffsetMismatchContinuesFromServerOffset() async throws {
        let rig = VaultRig()
        let f = TempDir.write(dir, "e.mp4", bytes: 800_000)
        // Pre-create an upload that already holds the first 3 chunks, and resume it.
        let up = try await rig.api.createUpload(name: "e.mp4", size: 800_000, hash: nil, title: nil)
        let data = try Data(contentsOf: f)
        _ = try await rig.api.patch(up.id, offset: 0, data: data.prefix(786_432))
        // The client believes it is at 0: first PATCH answers 409 with the real offset.
        rig.server.forceStatus = [(match: { $0.method == "PATCH" }, status: 409, code: "offset_mismatch", headers: ["Upload-Offset": "786432"])]
        let out = try await run(rig, ticket(f, uploadID: up.id))
        XCTAssertEqual(contents(rig, up.id), data)
        XCTAssertEqual(out.uploadID, up.id)
    }

    func testResumeFromStoredUploadIDOnlySendsTheRest() async throws {
        let rig = VaultRig()
        let f = TempDir.write(dir, "f.mp4", bytes: 1_048_576)
        let data = try Data(contentsOf: f)
        let up = try await rig.api.createUpload(name: "f.mp4", size: Int64(data.count), hash: nil, title: nil)
        _ = try await rig.api.patch(up.id, offset: 0, data: data.prefix(786_432))
        rig.server.reset()
        let out = try await run(rig, ticket(f, uploadID: up.id))
        XCTAssertEqual(contents(rig, up.id), data)
        XCTAssertEqual(rig.server.count("PATCH", "/api/v1/uploads/"), 1)
        XCTAssertEqual(rig.server.count("POST", "/api/v1/uploads"), 1 /* finish only */)
        XCTAssertEqual(out.uploadID, up.id)
    }

    func testForgottenUploadIDStartsOver() async throws {
        let rig = VaultRig()
        let f = TempDir.write(dir, "g.mp4", bytes: 300_000)
        let out = try await run(rig, ticket(f, uploadID: "up-does-not-exist"))
        XCTAssertNotEqual(out.uploadID, "up-does-not-exist")
        XCTAssertEqual(contents(rig, out.uploadID), try Data(contentsOf: f))
    }

    func testRateLimitedWaitsForRetryAfterThenGoesOn() async throws {
        let rig = VaultRig()
        let f = TempDir.write(dir, "h.mp4", bytes: 300_000)
        rig.server.forceStatus = [(match: { $0.method == "PATCH" }, status: 429, code: "rate_limited", headers: ["Retry-After": "7"])]
        let sleeps = Sleeps()
        _ = try await run(rig, ticket(f), sleeps: sleeps)
        XCTAssertEqual(sleeps.values.first, 7)
    }

    func testServerLimitsAreReportedClearly() async throws {
        let f = TempDir.write(dir, "i.mp4", bytes: 300_000)
        let big = VaultRig(); big.server.maxSize = 1000
        do { _ = try await run(big, ticket(f)); XCTFail() } catch { XCTAssertEqual(error as? VaultError, .tooLarge) }
        let quota = VaultRig(); quota.server.quota = 1000
        do { _ = try await run(quota, ticket(f)); XCTFail() } catch { XCTAssertEqual(error as? VaultError, .quotaExceeded) }
        let par = VaultRig(); par.server.maxParallel = 0
        do { _ = try await run(par, ticket(f)); XCTFail() } catch { XCTAssertEqual(error as? VaultError, .tooManyUploads) }
        let disk = VaultRig(); disk.server.forceStatus = [(match: { $0.method == "POST" && $0.path == "/api/v1/uploads" }, status: 507, code: "insufficient_storage", headers: [:])]
        do { _ = try await run(disk, ticket(f)); XCTFail() } catch { XCTAssertEqual(error as? VaultError, .insufficientStorage) }
        let locked = VaultRig(); locked.server.serverLocked = true
        do { _ = try await run(locked, ticket(f), attempts: 1); XCTFail() } catch { guard case .serverLocked? = error as? VaultError else { return XCTFail("\(error)") } }
    }

    func testFileChangedDuringUploadIsDetected() async throws {
        let rig = VaultRig()
        let f = TempDir.write(dir, "j.mp4", bytes: 1_000_000)
        rig.server.onPatch = { _, stored in
            if stored == 262_144 { try? FileHandle(forWritingTo: f).seekToEnd(); let h = try? FileHandle(forWritingTo: f); try? h?.seekToEnd(); try? h?.write(contentsOf: Data([1, 2, 3])); try? h?.close() }
        }
        do { _ = try await run(rig, ticket(f)); XCTFail() } catch { XCTAssertEqual(error as? VaultError, .fileChanged) }
    }

    func testFileTouchedBeforeStartIsDetected() async throws {
        let rig = VaultRig()
        let f = TempDir.write(dir, "k.mp4", bytes: 1000)
        let t = ticket(f)
        try Data(count: 1000).write(to: f)    // same size, new mtime
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(60)], ofItemAtPath: f.path)
        do { _ = try await run(rig, t); XCTFail() } catch { XCTAssertEqual(error as? VaultError, .fileChanged) }
    }

    func testDuplicateIsReportedByTheServer() async throws {
        let rig = VaultRig()
        let f = TempDir.write(dir, "l.mp4", bytes: 400_000)
        let first = try await run(rig, ticket(f))
        let second = try await run(rig, ticket(f))
        guard case .done(let a, false, _) = first.finish, case .done(let b, true, _) = second.finish else { return XCTFail("\(first) \(second)") }
        XCTAssertEqual(a, b)
    }

    func testWrongHashIsRefusedByTheServer() async throws {
        let rig = VaultRig()
        let f = TempDir.write(dir, "m.mp4", bytes: 400_000)
        do { _ = try await run(rig, ticket(f, hash: String(repeating: "0", count: 64))); XCTFail() } catch { XCTAssertEqual(error as? VaultError, .hashMismatch) }
    }

    func testFinishProcessingIsPolledUntilDone() async throws {
        let rig = VaultRig()
        let f = TempDir.write(dir, "n.mp4", bytes: 300_000)
        rig.server.finishProcessing = 1
        let sleeps = Sleeps()
        let out = try await run(rig, ticket(f), sleeps: sleeps)
        guard case .done = out.finish else { return XCTFail() }
        XCTAssertEqual(sleeps.values, [2])
    }

    func testBandwidthLimitSleepsBetweenPieces() async throws {
        let rig = VaultRig()
        let f = TempDir.write(dir, "o.mp4", bytes: 524_288)
        let sleeps = Sleeps()
        _ = try await run(rig, ticket(f), sleeps: sleeps, bps: 262_144)    // 256 KiB/s => each 256 KiB piece takes ~1 s
        XCTAssertEqual(sleeps.values.count, 2)
        XCTAssertTrue(sleeps.values.allSatisfy { $0 > 0.9 && $0 <= 1.0 })
    }

    func testCancellationStopsBeforeFinishAndKeepsServerUpload() async throws {
        let rig = VaultRig()
        let f = TempDir.write(dir, "p.mp4", bytes: 2_000_000)
        let progress = Progress()
        let t = ticket(f)
        let task = Task { try await runUpload(rig, t, piece: 262_144, sleeps: Sleeps(), attempts: 6, bps: nil, progress: progress) }
        rig.server.onPatch = { _, stored in if stored >= 524_288 { task.cancel() } }
        do { _ = try await task.value; XCTFail() } catch { XCTAssertTrue(error is CancellationError || (error as? VaultError) == .cancelled) }
        XCTAssertNotNil(progress.uploadID)
        XCTAssertEqual(rig.server.count("POST", "/api/v1/uploads/\(progress.uploadID!)/finish"), 0)
        XCTAssertNotNil(rig.server.uploads[progress.uploadID!], "pause keeps the server upload so it can resume")
    }

    func testUnreadableAndMissingFiles() async throws {
        let rig = VaultRig()
        let f = TempDir.write(dir, "q.mp4", bytes: 1000)
        let t = ticket(f)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: f.path)
        do { _ = try await run(rig, t); XCTFail() } catch { guard case .fileUnreadable? = error as? VaultError else { return XCTFail("\(error)") } }
        try FileManager.default.removeItem(at: f)
        do { _ = try await run(rig, t); XCTFail() } catch { guard case .fileUnreadable? = error as? VaultError else { return XCTFail("\(error)") } }
    }

    func testOddFileNamesAreSentVerbatimAsNameField() async throws {
        let rig = VaultRig()
        for name in ["with space.mp4", "ünïcødé 日本語.mkv", "emoji 🎬.mp4", ".leading-dot.mp4"] {
            let f = TempDir.write(dir, name, bytes: 5000)
            let out = try await run(rig, ticket(f))
            XCTAssertEqual(rig.server.uploads[out.uploadID]?.name, name)
        }
    }
}
