import XCTest
@testable import Pathfinder

final class VaultDeletionPolicyTests: XCTestCase {
    private let stat = VaultFileStat(size: 1000, mtimeMs: 1_700_000_000_000)
    private func input(mode: VaultSyncMode = .move, enabled: Bool = true, finish: VaultFinishResult? = .done(itemID: "item1", duplicate: false, size: 1000),
                       current: VaultFileStat?? = .some(VaultFileStat(size: 1000, mtimeMs: 1_700_000_000_000)),
                       local: String? = "aa", server: String? = nil) -> VaultDeletionPolicy.Input {
        .init(mode: mode, deletionEnabled: enabled, finish: finish, started: stat, current: current ?? nil, localHash: local, serverHash: server)
    }

    func testDeletesOnlyWhenEverythingHolds() {
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input()), .delete)
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input(server: "aa")), .delete)
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input(server: "AA")), .delete, "hex case does not matter")
    }

    func testCopyModeNeverDeletes() { XCTAssertEqual(VaultDeletionPolicy.evaluate(input(mode: .copy)), .keep(.copyMode)) }
    func testDeletionOptionOffKeepsFile() { XCTAssertEqual(VaultDeletionPolicy.evaluate(input(enabled: false)), .keep(.deletionOff)) }

    func testNotConfirmedByServerKeepsFile() {
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input(finish: nil)), .keep(.notConfirmed))
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input(finish: .processing)), .keep(.notConfirmed))
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input(finish: .done(itemID: "", duplicate: false, size: 1000))), .keep(.notConfirmed))
    }

    func testSizeMismatchKeepsFile() {
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input(finish: .done(itemID: "i", duplicate: false, size: 999))), .keep(.sizeMismatch))
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input(finish: .done(itemID: "i", duplicate: false, size: -1))), .keep(.sizeMismatch))
    }

    func testDuplicateNeedsClientHash() {
        let dup = VaultFinishResult.done(itemID: "i", duplicate: true, size: 1000)
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input(finish: dup, local: nil)), .keep(.hashMissing))
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input(finish: dup, local: "")), .keep(.hashMissing))
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input(finish: dup, local: "aa")), .delete)
    }

    func testPlainDoneWithoutHashIsAllowedWhenSizeMatches() {
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input(local: nil)), .delete)
    }

    func testHashMismatchKeepsFile() {
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input(server: "bb")), .keep(.hashMismatch))
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input(local: nil, server: "bb")), .keep(.hashMissing))
    }

    func testChangedFileKeepsFile() {
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input(current: .some(VaultFileStat(size: 1001, mtimeMs: stat.mtimeMs)))), .keep(.fileChanged))
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input(current: .some(VaultFileStat(size: 1000, mtimeMs: stat.mtimeMs + 1)))), .keep(.fileChanged))
    }

    func testMissingFileKeepsNothingToDelete() {
        XCTAssertEqual(VaultDeletionPolicy.evaluate(input(current: .some(nil))), .keep(.fileMissing))
    }

    func testDeferredDeletionRechecksTheFile() {
        var e = VaultLedgerEntry(path: "/x/a.mp4", size: 1000, mtimeMs: 5, status: .done, itemID: "i", mode: .move)
        XCTAssertEqual(VaultDeletionPolicy.evaluateDeferred(entry: e, current: VaultFileStat(size: 1000, mtimeMs: 5), deletionEnabled: true), .delete)
        XCTAssertEqual(VaultDeletionPolicy.evaluateDeferred(entry: e, current: VaultFileStat(size: 1000, mtimeMs: 6), deletionEnabled: true), .keep(.fileChanged))
        XCTAssertEqual(VaultDeletionPolicy.evaluateDeferred(entry: e, current: nil, deletionEnabled: true), .keep(.fileMissing))
        XCTAssertEqual(VaultDeletionPolicy.evaluateDeferred(entry: e, current: VaultFileStat(size: 1000, mtimeMs: 5), deletionEnabled: false), .keep(.deletionOff))
        e.status = .failed
        XCTAssertEqual(VaultDeletionPolicy.evaluateDeferred(entry: e, current: VaultFileStat(size: 1000, mtimeMs: 5), deletionEnabled: true), .keep(.notConfirmed))
        e.status = .done; e.mode = .copy
        XCTAssertEqual(VaultDeletionPolicy.evaluateDeferred(entry: e, current: VaultFileStat(size: 1000, mtimeMs: 5), deletionEnabled: true), .keep(.copyMode))
    }

    func testRemoverTrashAndPermanent() throws {
        let dir = TempDir.make("rm"); defer { try? FileManager.default.removeItem(at: dir) }
        let a = TempDir.write(dir, "a.mp4", bytes: 10), b = TempDir.write(dir, "b.mp4", bytes: 10)
        nonisolated(unsafe) var trashed: URL?
        try VaultFileRemover.remove(path: a.path, how: .trash, trash: { trashed = $0 })
        XCTAssertEqual(trashed?.path, a.path)
        XCTAssertTrue(FileManager.default.fileExists(atPath: a.path), "the injected trash did nothing; the real one is exercised in the integration run")
        try VaultFileRemover.remove(path: b.path, how: .permanent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: b.path))
        XCTAssertThrowsError(try VaultFileRemover.remove(path: b.path, how: .permanent))
    }

    func testRealTrashMovesFileToTrash() throws {
        let dir = TempDir.make("trash"); defer { try? FileManager.default.removeItem(at: dir) }
        let a = TempDir.write(dir, "pf-trash-test-\(UUID().uuidString).mp4", bytes: 10)
        try VaultFileRemover.remove(path: a.path, how: .trash)
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.path))
        let trash = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash/\(a.lastPathComponent)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: trash.path))
        try? FileManager.default.removeItem(at: trash)
    }
}

final class VaultFilterTests: XCTestCase {
    func testTemporaryFilesAreRecognised() {
        for n in ["a.mp4.part", "a.crdownload", "Unconfirmed 123.crdownload", "x.download", "x.tmp", "x.ytdl", "a.f137.mp4", "a.f399-1.mp4", "a.temp.mp4", "a.mp4.part-Frag12", "a.aria2", ".com.google.Chrome.XyZ"] {
            XCTAssertTrue(VaultFilter.isTemporary(name: n), n)
        }
        for n in ["a.mp4", "movie.f.mp4", "my.film.2024.mkv", "formula f1.mp4", "temporary notes.mp3"] {
            XCTAssertFalse(VaultFilter.isTemporary(name: n), n)
        }
    }

    func testDefaultFilterKeepsVideoAndAudioOnly() {
        let f = VaultFilter()
        XCTAssertNil(f.skipReason(name: "a.MP4", relativePath: "a.MP4", size: 10))
        XCTAssertNil(f.skipReason(name: "song.flac", relativePath: "x/song.flac", size: 10))
        XCTAssertEqual(f.skipReason(name: "notes.txt", relativePath: "notes.txt", size: 10), .extensionNotIncluded)
        XCTAssertEqual(f.skipReason(name: ".hidden.mp4", relativePath: ".hidden.mp4", size: 10), .hidden)
        XCTAssertEqual(f.skipReason(name: "._a.mp4", relativePath: "._a.mp4", size: 10), .hidden)
        XCTAssertEqual(f.skipReason(name: "a.mp4.part", relativePath: "a.mp4.part", size: 10), .temporary)
    }

    func testExcludeGlobMinSizeAndHiddenToggle() {
        var f = VaultFilter()
        f.excludePatterns = ["*sample*", "trailers/*"]
        f.minSizeBytes = 100
        XCTAssertEqual(f.skipReason(name: "my Sample.mp4", relativePath: "my Sample.mp4", size: 500), .excluded)
        XCTAssertEqual(f.skipReason(name: "t.mp4", relativePath: "trailers/t.mp4", size: 500), .excluded)
        XCTAssertEqual(f.skipReason(name: "a.mp4", relativePath: "a.mp4", size: 99), .tooSmall)
        XCTAssertNil(f.skipReason(name: "a.mp4", relativePath: "a.mp4", size: 100))
        f.ignoreHidden = false
        XCTAssertNil(f.skipReason(name: ".a.mp4", relativePath: ".a.mp4", size: 500))
    }

    func testEmptyExtensionListMeansAnyExtension() {
        var f = VaultFilter(); f.extensions = []
        XCTAssertNil(f.skipReason(name: "a.xyz", relativePath: "a.xyz", size: 1))
    }
}

final class VaultScannerTests: XCTestCase {
    var dir: URL!
    override func setUp() { dir = TempDir.make("scan") }
    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func testRecursiveScanWithOddNames() throws {
        TempDir.write(dir, "a.mp4", bytes: 10)
        TempDir.write(dir, "sub/with space ünï 🎬.mkv", bytes: 20)
        TempDir.write(dir, "sub/deeper/b.mp3", bytes: 30)
        TempDir.write(dir, "sub/readme.txt", bytes: 5)
        TempDir.write(dir, ".hiddenfolder/c.mp4", bytes: 5)
        TempDir.write(dir, "d.mp4.part", bytes: 5)
        let r = VaultScanner.scan(roots: [dir], filter: VaultFilter())
        XCTAssertEqual(Set(r.candidates.map(\.name)), ["a.mp4", "with space ünï 🎬.mkv", "b.mp3"])
        XCTAssertEqual(r.totalBytes, 60)
        XCTAssertEqual(r.skipped[.extensionNotIncluded], 1)
        XCTAssertEqual(r.skipped[.temporary], 1)
    }

    func testSymlinksAreNeverFollowed() throws {
        let outside = TempDir.make("outside"); defer { try? FileManager.default.removeItem(at: outside) }
        TempDir.write(outside, "secret.mp4", bytes: 10)
        TempDir.write(dir, "real.mp4", bytes: 10)
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("link.mp4").path, withDestinationPath: outside.appendingPathComponent("secret.mp4").path)
        try FileManager.default.createSymbolicLink(atPath: dir.appendingPathComponent("linkdir").path, withDestinationPath: outside.path)
        let r = VaultScanner.scan(roots: [dir], filter: VaultFilter())
        XCTAssertEqual(r.candidates.map(\.name), ["real.mp4"])
        XCTAssertEqual(r.skipped[.symlink], 2)
        // A chosen root that is itself a symlink is refused too.
        let r2 = VaultScanner.scan(roots: [dir.appendingPathComponent("linkdir")], filter: VaultFilter())
        XCTAssertTrue(r2.candidates.isEmpty)
    }

    func testUnreadableFileIsSkippedNotFatal() throws {
        let f = TempDir.write(dir, "locked.mp4", bytes: 10)
        TempDir.write(dir, "ok.mp4", bytes: 10)
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: f.path)
        let r = VaultScanner.scan(roots: [dir], filter: VaultFilter())
        XCTAssertEqual(r.candidates.map(\.name), ["ok.mp4"])
        XCTAssertEqual(r.skipped[.unreadable], 1)
    }

    func testSingleFileRootAndAlreadySyncedCount() {
        let f = TempDir.write(dir, "one.mp4", bytes: 10)
        let r = VaultScanner.scan(roots: [f], filter: VaultFilter(), alreadySynced: { p, _, _ in p == f.path })
        XCTAssertTrue(r.candidates.isEmpty)
        XCTAssertEqual(r.skipped[.alreadySynced], 1)
    }

    func testThousandsOfSmallFilesScanQuickly() {
        for i in 0..<3000 { TempDir.write(dir, "d\(i % 30)/f\(i).mp4", bytes: 4) }
        let t0 = Date()
        let r = VaultScanner.scan(roots: [dir], filter: VaultFilter())
        XCTAssertEqual(r.candidates.count, 3000)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 10)
    }

    func testCancellationStopsTheScan() {
        for i in 0..<200 { TempDir.write(dir, "f\(i).mp4", bytes: 4) }
        nonisolated(unsafe) var n = 0
        let r = VaultScanner.scan(roots: [dir], filter: VaultFilter(), isCancelled: { n += 1; return n > 20 })
        XCTAssertLessThan(r.candidates.count, 200)
    }
}

final class VaultLedgerTests: XCTestCase {
    func testRoundTripOfEveryField() throws {
        let l = try VaultLedger(url: nil)
        let e = VaultLedgerEntry(path: "/a/b.mp4", size: 5, mtimeMs: 9, hash: "h", status: .done, uploadID: "u", itemID: "i", source: .watch, mode: .move,
                                 priority: 3, error: "x", deleteAfter: Date(timeIntervalSince1970: 100), deletedAt: nil, deleteHow: "trash")
        l.upsert(e)
        let back = try XCTUnwrap(l.entry(id: e.id))
        XCTAssertEqual(back.path, e.path); XCTAssertEqual(back.size, 5); XCTAssertEqual(back.mtimeMs, 9); XCTAssertEqual(back.hash, "h")
        XCTAssertEqual(back.status, .done); XCTAssertEqual(back.uploadID, "u"); XCTAssertEqual(back.itemID, "i"); XCTAssertEqual(back.source, .watch)
        XCTAssertEqual(back.mode, .move); XCTAssertEqual(back.priority, 3); XCTAssertEqual(back.error, "x")
        XCTAssertEqual(back.deleteAfter, Date(timeIntervalSince1970: 100)); XCTAssertNil(back.deletedAt); XCTAssertEqual(back.deleteHow, "trash")
    }

    func testUpdateReplacesAndForgetClears() throws {
        let l = try VaultLedger(url: nil)
        var e = VaultLedgerEntry(path: "/a.mp4", size: 1, mtimeMs: 1)
        l.upsert(e); e.status = .done; l.upsert(e)
        XCTAssertEqual(l.count(), 1)
        XCTAssertEqual(l.entry(id: e.id)?.status, .done)
        l.upsert(VaultLedgerEntry(path: "/b.mp4", size: 1, mtimeMs: 1, status: .pending))
        l.removeFinished()
        XCTAssertEqual(l.count(), 1, "queued items survive 'clear finished'")
        l.removeAll()
        XCTAssertEqual(l.count(), 0)
    }

    func testExistingMatchesPathSizeAndMtimeOnly() throws {
        let l = try VaultLedger(url: nil)
        l.upsert(VaultLedgerEntry(path: "/a.mp4", size: 10, mtimeMs: 100, status: .done))
        XCTAssertNotNil(l.existing(path: "/a.mp4", size: 10, mtimeMs: 100))
        XCTAssertNil(l.existing(path: "/a.mp4", size: 11, mtimeMs: 100), "changed size -> new upload")
        XCTAssertNil(l.existing(path: "/a.mp4", size: 10, mtimeMs: 101), "changed mtime -> new upload")
        l.upsert(VaultLedgerEntry(path: "/f.mp4", size: 10, mtimeMs: 100, status: .failed))
        XCTAssertNil(l.existing(path: "/f.mp4", size: 10, mtimeMs: 100), "failed ones may be queued again")
    }

    func testPersistsOnDiskAcrossReopenAndIsPrivate() throws {
        let dir = TempDir.make("ledger"); defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("l.sqlite")
        do { let l = try VaultLedger(url: url); l.upsert(VaultLedgerEntry(id: "x", path: "/a.mp4", size: 1, mtimeMs: 1, status: .uploading, uploadID: "up1")) }
        let again = try VaultLedger(url: url)
        XCTAssertEqual(again.entry(id: "x")?.uploadID, "up1")
        let perms = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        XCTAssertEqual(perms, 0o600)
    }

    func testStatusQueriesAndOrdering() throws {
        let l = try VaultLedger(url: nil)
        l.upsert(VaultLedgerEntry(path: "/1", size: 1, mtimeMs: 1, status: .pending, priority: 0))
        l.upsert(VaultLedgerEntry(path: "/2", size: 1, mtimeMs: 1, status: .pending, priority: 5))
        l.upsert(VaultLedgerEntry(path: "/3", size: 1, mtimeMs: 1, status: .done))
        XCTAssertEqual(l.entries(status: [.pending]).map(\.path), ["/2", "/1"], "higher priority first")
        XCTAssertEqual(l.entries(status: [.done]).count, 1)
    }

    func testNoSecretsInTheSchema() throws {
        let l = try VaultLedger(url: nil)
        l.upsert(VaultLedgerEntry(path: "/a.mp4", size: 1, mtimeMs: 1))
        // The columns are fixed; make sure nothing token-like exists by name.
        let mirror = Mirror(reflecting: VaultLedgerEntry(path: "/a", size: 1, mtimeMs: 1))
        XCTAssertFalse(mirror.children.contains { ($0.label ?? "").lowercased().contains("token") })
    }
}
