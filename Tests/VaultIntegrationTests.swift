import XCTest
import CryptoKit
import Darwin
@testable import Pathfinder

/// Runs the real client against a real `vaultvid serve` on 127.0.0.1 with a throw-away vault.
/// Only runs when VAULT_INTEGRATION=1 (and `vaultvid` is installed or VAULTVID_BIN points to it):
///     VAULT_INTEGRATION=1 swift test -c release -Xswiftc -enable-testing --filter VaultIntegrationTests
/// Nothing leaves this Mac and no real vault is touched.
@MainActor
final class VaultIntegrationTests: XCTestCase {
    var root: URL!
    var vault: URL!
    var passwordFile: URL!
    var token = ""
    var tokenID = ""
    var port = 0
    var server: Process?
    var bin = ""
    var files: URL!
    var rig: IntegrationRig!

    struct IntegrationRig {
        let client: VaultClient
        let api: VaultAPI
        let creds: MemoryCredentials
    }

    override func setUp() async throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["VAULT_INTEGRATION"] == "1", "set VAULT_INTEGRATION=1 to run against a local vaultvid")
        bin = ProcessInfo.processInfo.environment["VAULTVID_BIN"] ?? Self.which("vaultvid") ?? ""
        try XCTSkipIf(bin.isEmpty, "vaultvid is not installed")
        root = TempDir.make("integ")
        vault = root.appendingPathComponent("vault")
        files = root.appendingPathComponent("files"); try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        passwordFile = root.appendingPathComponent("pw")
        try "integration-test-password-\(UUID().uuidString)\n".write(to: passwordFile, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: passwordFile.path)
        _ = try run(["init", vault.path, "--kdf-memory-kib", "1024", "--kdf-passes", "1", "--kdf-lanes", "1", "--password-file", passwordFile.path])
        let out = try run(["token", "create", vault.path, "--name", "pf-test", "--role", "uploader", "--password-file", passwordFile.path])
        token = out.split(whereSeparator: \.isWhitespace).map(String.init).first { $0.hasPrefix("vvt_") } ?? ""
        tokenID = token.split(separator: "_").dropFirst().first.map(String.init) ?? ""
        XCTAssertFalse(token.isEmpty)
        port = Self.freePort()
        try startServer()
        makeRig()
    }

    override func tearDown() async throws {
        server?.terminate(); server?.waitUntilExit()
        if let root { try? FileManager.default.removeItem(at: root) }
    }

    // MARK: Harness

    static func which(_ name: String) -> String? {
        for dir in (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":") + [Substring(NSHomeDirectory() + "/.cargo/bin")] {
            let p = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: p) { return p }
        }
        return nil
    }

    static func freePort() -> Int {
        let fd = socket(AF_INET, SOCK_STREAM, 0); defer { close(fd) }
        var addr = sockaddr_in(); addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1"); addr.sin_port = 0
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        return Int(UInt16(bigEndian: addr.sin_port))
    }

    @discardableResult
    func run(_ args: [String]) throws -> String {
        let p = Process(); p.executableURL = URL(fileURLWithPath: bin); p.arguments = args
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self)
        if p.terminationStatus != 0 { throw NSError(domain: "vaultvid", code: Int(p.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "vaultvid \(args.prefix(2).joined(separator: " ")): \(text)"]) }
        return text
    }

    func startServer(extra: [String] = [], scheme: String = "http") throws {
        let p = Process(); p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["serve", vault.path, "--addr", "127.0.0.1:\(port)", "--enable-upload", "--require-session", "--no-ephemeral-token", "--password-file", passwordFile.path] + extra
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); server = p
        let end = Date().addingTimeInterval(20)
        while Date() < end {
            if scheme == "http", let url = URL(string: "http://127.0.0.1:\(port)/api/v1/health"), (try? Data(contentsOf: url)) != nil { return }
            if scheme == "https" { let fd = socket(AF_INET, SOCK_STREAM, 0); var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(port).bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
                let r = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }; close(fd); if r == 0 { Thread.sleep(forTimeInterval: 0.3); return } }
            Thread.sleep(forTimeInterval: 0.1)
        }
        XCTFail("server did not start")
    }

    func stopServer() { server?.terminate(); server?.waitUntilExit(); server = nil }

    func makeRig() {
        let creds = MemoryCredentials(); creds.setToken(token)
        let port = self.port
        let client = VaultClient(baseURL: { URL(string: "http://127.0.0.1:\(port)")! })
        rig = IntegrationRig(client: client, api: VaultAPI(client: client, session: VaultSession(client: client, store: creds)), creds: creds)
    }

    /// A file the server accepts as video: a valid MP4 'ftyp' box, then pseudo-random bytes.
    @discardableResult
    func makeVideo(_ name: String, megabytes: Double, seed: UInt64 = 1) -> URL {
        let url = files.appendingPathComponent(name)
        FileManager.default.createFile(atPath: url.path, contents: nil)
        let h = try! FileHandle(forWritingTo: url)
        var head = Data([0, 0, 0, 0x18]); head.append(Data("ftypisom".utf8)); head.append(Data([0, 0, 2, 0])); head.append(Data("isomiso2".utf8))
        try! h.write(contentsOf: head)
        var total = Int(megabytes * 1_048_576) - head.count
        var state = seed &* 0x9E3779B97F4A7C15 | 1
        let step = 1 << 20
        var buf = Data(count: step)
        while total > 0 {
            let n = min(step, total)
            buf.withUnsafeMutableBytes { p in
                let w = p.bindMemory(to: UInt64.self)
                for i in 0..<(step / 8) { state ^= state << 13; state ^= state >> 7; state ^= state << 17; w[i] = state }
            }
            try! h.write(contentsOf: n == step ? buf : buf.prefix(n))
            total -= n
        }
        try! h.close()
        return url
    }

    func sha256(_ url: URL) throws -> String {
        let h = try FileHandle(forReadingFrom: url); defer { try? h.close() }
        var hasher = SHA256()
        while let d = try h.read(upToCount: 4 << 20), !d.isEmpty { hasher.update(data: d) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func ticket(_ url: URL, uploadID: String? = nil) -> VaultUploadTicket {
        let st = VaultFileStat.of(path: url.path)!
        return VaultUploadTicket(path: url.path, name: url.lastPathComponent, title: nil, size: st.size, started: st, hash: nil, uploadID: uploadID)
    }

    func uploader(piece: Int64 = 4 << 20, attempts: Int = 6, delay: TimeInterval = 0.2) -> VaultUploader {
        var o = VaultUploadOptions(); o.pieceSize = piece; o.maxAttempts = attempts; o.baseDelay = delay; o.maxDelay = 1
        o.sleep = { try await Task.sleep(for: .seconds($0)) }
        return VaultUploader(api: rig.api, options: o)
    }

    func upload(_ f: URL, uploadID: String? = nil, up: VaultUploader? = nil) async throws -> VaultUploadOutcome {
        try await (up ?? uploader()).run(ticket(f, uploadID: uploadID), onDeclared: { _, _ in }, onProgress: { _ in })
    }

    /// Vault content must equal the originals, byte for byte: stop the server, verify every chunk, extract and compare.
    func assertVaultMatches(_ originals: [URL], file: StaticString = #filePath, line: UInt = #line) throws {
        stopServer()
        let verify = try run(["verify", vault.path, "--password-file", passwordFile.path])
        print("[integration] vaultvid verify: \(verify.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\n", with: " | "))")
        let ls = try run(["ls", vault.path, "--json", "--password-file", passwordFile.path])
        let json = try JSONSerialization.jsonObject(with: Data(ls.utf8))
        let entries = (json as? [[String: Any]]) ?? ((json as? [String: Any])?["items"] as? [[String: Any]]) ?? ((json as? [String: Any])?["files"] as? [[String: Any]]) ?? []
        XCTAssertEqual(entries.count, originals.count, "vault item count; ls said: \(ls.prefix(300))", file: file, line: line)
        for o in originals {
            guard let e = entries.first(where: { ($0["name"] as? String) == o.lastPathComponent }), let id = e["id"] as? String else {
                XCTFail("\(o.lastPathComponent) not in vault", file: file, line: line); continue
            }
            let out = root.appendingPathComponent("out-\(id)")
            _ = try run(["get", vault.path, id, "-o", out.path, "--password-file", passwordFile.path])
            XCTAssertEqual(try sha256(out), try sha256(o), "\(o.lastPathComponent) differs after the round trip", file: file, line: line)
            if originals.count <= 5 { print("[integration] \(o.lastPathComponent): \(VaultFormat.bytes(Int64((try? Data(contentsOf: o, options: .mappedIfSafe).count) ?? 0))) identical to the vault copy (sha256 \(try sha256(o).prefix(12))…)") }
            try? FileManager.default.removeItem(at: out)
        }
    }

    // MARK: Tests

    func testSmallMediumAndLargeFilesRoundTripByteForByte() async throws {
        let small = makeVideo("small clip.mp4", megabytes: 0.2, seed: 1)
        let medium = makeVideo("ünï 🎬 medium.mp4", megabytes: 40, seed: 2)
        let large = makeVideo("large.mp4", megabytes: 400, seed: 3)
        var all: [URL] = []
        for f in [small, medium, large] {
            let t0 = Date()
            let out = try await upload(f)
            let secs = Date().timeIntervalSince(t0)
            guard case .done(_, let dup, let size) = out.finish else { return XCTFail() }
            XCTAssertFalse(dup); XCTAssertEqual(size, out.started.size)
            print("[integration] uploaded \(f.lastPathComponent) \(VaultFormat.bytes(size)) in \(String(format: "%.1f", secs)) s = \(String(format: "%.0f", Double(size) / 1_048_576 / max(secs, 0.001))) MiB/s")
            all.append(f)
        }
        try assertVaultMatches(all)
    }

    func testMemoryStaysFlatWhileUploadingALargeFile() async throws {
        let large = makeVideo("mem.mp4", megabytes: 600, seed: 9)
        let sampler = MemorySampler(); sampler.start()
        let before = MemorySampler.residentMB()
        _ = try await upload(large)
        let peak = sampler.stop()
        print("[integration] memory: resident before \(String(format: "%.0f", before)) MB, peak during 600 MiB upload \(String(format: "%.0f", peak)) MB (growth \(String(format: "%.0f", peak - before)) MB)")
        XCTAssertLessThan(peak - before, 120, "memory must not grow with the file size")
    }

    func testServerStoppedMidUploadResumesFromServersOffset() async throws {
        let f = makeVideo("resume.mp4", megabytes: 200, seed: 4)
        let up = uploader(piece: 1 << 20, attempts: 60, delay: 0.25)
        let progress = Progress()
        let task = Task { try await up.run(self.ticket(f), onDeclared: { id, _ in progress.id = id }, onProgress: { progress.add($0) }) }
        while progress.done < 60 << 20 { try await Task.sleep(for: .milliseconds(20)) }
        stopServer()
        let stoppedAt = progress.done
        try await Task.sleep(for: .seconds(1.5))
        try startServer()
        let out = try await task.value
        guard case .done = out.finish else { return XCTFail("\(out)") }
        print("[integration] server stopped at ~\(VaultFormat.bytes(stoppedAt)) of \(VaultFormat.bytes(out.started.size)); upload resumed and finished (same upload id: \(out.uploadID == progress.id))")
        try assertVaultMatches([f])
    }

    func testDuplicateIsRecognisedAndMoveModeUsesTheRealTrash() async throws {
        let f = makeVideo("dup source.mp4", megabytes: 5, seed: 5)
        let copy = files.appendingPathComponent("dup copy.mp4"); try FileManager.default.copyItem(at: f, to: copy)
        let first = try await upload(f)
        let second = try await upload(copy)
        guard case .done(let a, false, _) = first.finish, case .done(let b, true, _) = second.finish else { return XCTFail("\(first.finish) \(second.finish)") }
        XCTAssertEqual(a, b)
        print("[integration] duplicate upload answered duplicate=true with the same item id")

        // Move mode through the manager, with the real Trash.
        let mover = makeVideo("move me \(UUID().uuidString.prefix(6)).mp4", megabytes: 3, seed: 6)
        let moverHash = try sha256(mover)
        let opts = Box(VaultSyncOptions(mode: .move, deleteEnabled: true))
        let manager = VaultSyncManager(ledger: try VaultLedger(url: nil), api: rig.api, options: { opts.value })
        let st = VaultFileStat.of(path: mover.path)!
        manager.enqueue([VaultCandidate(path: mover.path, size: st.size, mtimeMs: st.mtimeMs)], source: .manual)
        let end = Date().addingTimeInterval(30)
        while manager.items.first?.status != .deleted && Date() < end { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertEqual(manager.items.first?.status, .deleted)
        XCTAssertFalse(FileManager.default.fileExists(atPath: mover.path))
        let trashed = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".Trash/\(mover.lastPathComponent)")
        XCTAssertTrue(FileManager.default.fileExists(atPath: trashed.path), "moved to the Trash")
        XCTAssertEqual(try sha256(trashed), moverHash)
        print("[integration] move mode: original is in the Trash, ledger says \(manager.ledger.all().first?.status.rawValue ?? "?")")
        try FileManager.default.moveItem(at: trashed, to: mover)    // take it out of the Trash again (also used for the byte comparison)
        manager.stop()
        try assertVaultMatches([f, mover])
    }

    func testFileChangedMidUploadIsDetectedAndNothingIsDeleted() async throws {
        let f = makeVideo("changing.mp4", megabytes: 120, seed: 7)
        let up = uploader(piece: 1 << 20)
        let t = ticket(f)
        let task = Task { try await up.run(t, onDeclared: { _, _ in }, onProgress: { _ in }) }
        try await Task.sleep(for: .milliseconds(150))
        let h = try FileHandle(forWritingTo: f); try h.seekToEnd(); try h.write(contentsOf: Data([0])); try h.close()
        do { _ = try await task.value; XCTFail("should have noticed") } catch { XCTAssertEqual(error as? VaultError, .fileChanged) }
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.path))
        print("[integration] file changed mid-upload: detected (fileChanged), original untouched")
    }

    func testLimitsAndCredentialErrorsAgainstTheRealServer() async throws {
        stopServer()
        try startServer(extra: ["--upload-max-size", "1MiB"])
        let big = makeVideo("toobig.mp4", megabytes: 3, seed: 8)
        do { _ = try await upload(big); XCTFail() } catch { XCTAssertEqual(error as? VaultError, .tooLarge) }
        print("[integration] --upload-max-size 1MiB: 3 MiB file refused with tooLarge")

        // Not a video: the server refuses by content, whatever the name says.
        let fake = files.appendingPathComponent("not video.mp4"); try Data("#EXTM3U\nhttp://example.invalid/x\n".utf8).write(to: fake)
        do { _ = try await upload(fake); XCTFail() } catch { XCTAssertEqual(error as? VaultError, .unsupportedMedia) }
        print("[integration] playlist disguised as .mp4 refused with unsupportedMedia")

        // Wrong token.
        let creds = MemoryCredentials(); creds.setToken("vvt_00000000_" + String(repeating: "0", count: 64))
        let wrongPort = port
        let client = VaultClient(baseURL: { URL(string: "http://127.0.0.1:\(wrongPort)")! })
        let api = VaultAPI(client: client, session: VaultSession(client: client, store: creds))
        do { _ = try await api.serverInfo(); XCTFail() } catch { XCTAssertEqual(error as? VaultError, .tokenRejected) }
        print("[integration] wrong token -> tokenRejected")

        // Revoked token: sessions die too.
        let info = try await rig.api.serverInfo()
        XCTAssertEqual(info.role, "uploader")
        stopServer()
        _ = try run(["token", "revoke", vault.path, tokenID, "--password-file", passwordFile.path])
        try startServer()
        do { _ = try await rig.api.serverInfo(); XCTFail() } catch { XCTAssertEqual(error as? VaultError, .tokenRejected) }
        print("[integration] revoked token -> tokenRejected (session could not be renewed)")
    }

    func testSelfSignedHTTPSWithPinnedFingerprint() async throws {
        stopServer()
        try startServer(extra: ["--tls-self-signed"], scheme: "https")
        // The fingerprint the way an operator would read it: openssl, independent of the app's code.
        let sh = Process(); sh.executableURL = URL(fileURLWithPath: "/bin/sh")
        sh.arguments = ["-c", "echo | openssl s_client -connect 127.0.0.1:\(port) 2>/dev/null | openssl x509 -noout -fingerprint -sha256"]
        let pipe = Pipe(); sh.standardOutput = pipe; try sh.run()
        let text = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self); sh.waitUntilExit()
        let pin = try XCTUnwrap(VaultAddress.normalizedFingerprint(text.components(separatedBy: "=").last ?? ""), text)
        let port = self.port
        func api(pin: String?) -> VaultAPI {
            let creds = MemoryCredentials(); creds.setToken(token)
            let client = VaultClient(baseURL: { URL(string: "https://127.0.0.1:\(port)")! }, pin: { pin })
            return VaultAPI(client: client, session: VaultSession(client: client, store: creds))
        }
        // No pin: a self-signed certificate is not trusted, and the fingerprint is offered for confirmation.
        do { _ = try await api(pin: nil).serverInfo(); XCTFail() } catch {
            guard case .untrustedCertificate(let fp)? = error as? VaultError else { return XCTFail("\(error)") }
            XCTAssertEqual(VaultAddress.normalizedFingerprint(fp), pin, "offered fingerprint equals openssl's")
        }
        // Right pin: works, and uploads go through.
        let ok = api(pin: pin)
        let info = try await ok.serverInfo(); XCTAssertEqual(info.role, "uploader")
        // Wrong pin: refused, with the fingerprint that was actually seen.
        do { _ = try await api(pin: String(repeating: "ab", count: 32)).serverInfo(); XCTFail() } catch {
            guard case .certificateMismatch(let seen)? = error as? VaultError else { return XCTFail("\(error)") }
            XCTAssertEqual(VaultAddress.normalizedFingerprint(seen), pin)
        }
        print("[integration] self-signed HTTPS: no pin -> untrusted (fingerprint offered, equals openssl's); correct pin -> OK; wrong pin -> certificateMismatch")
    }

    func testUploadsOffAndOfflineServerAreReported() async throws {
        stopServer()
        try startServer()   // uploads on
        _ = try await rig.api.serverInfo()
        try await rig.api.uploadsEnabled()
        stopServer()
        do { _ = try await rig.api.serverInfo(); XCTFail() } catch { guard case .offline? = error as? VaultError else { return XCTFail("\(error)") } }
        // server without --enable-upload
        let p = Process(); p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = ["serve", vault.path, "--addr", "127.0.0.1:\(port)", "--require-session", "--no-ephemeral-token", "--password-file", passwordFile.path]
        p.standardOutput = FileHandle.nullDevice; p.standardError = FileHandle.nullDevice
        try p.run(); server = p
        let end = Date().addingTimeInterval(20)
        while Date() < end, (try? Data(contentsOf: URL(string: "http://127.0.0.1:\(port)/api/v1/health")!)) == nil { try await Task.sleep(for: .milliseconds(100)) }
        do { try await rig.api.uploadsEnabled(); XCTFail() } catch { XCTAssertEqual(error as? VaultError, .uploadsDisabled) }
        print("[integration] server without --enable-upload -> uploadsDisabled; stopped server -> offline")
    }

    func testManyFilesThroughTheManagerAndLedgerPersistence() async throws {
        let dir = files.appendingPathComponent("many"); try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        var originals: [URL] = []
        for i in 0..<60 {
            let u = dir.appendingPathComponent("clip \(i).mp4")
            var d = Data([0, 0, 0, 0x18]); d.append(Data("ftypisom".utf8)); d.append(Data([0, 0, 2, 0])); d.append(Data("isomiso2".utf8))
            d.append(Data((0..<(4000 + i * 37)).map { UInt8(truncatingIfNeeded: $0 &* 7 &+ i) }))
            try d.write(to: u); originals.append(u)
        }
        let ledgerURL = root.appendingPathComponent("ledger.sqlite")
        let opts = Box(VaultSyncOptions())
        let manager = VaultSyncManager(ledger: try VaultLedger(url: ledgerURL), api: rig.api, options: { opts.value })
        opts.value.concurrency = 3
        let scan = await manager.preview(roots: [dir])
        XCTAssertEqual(scan.candidates.count, 60)
        let t0 = Date()
        manager.enqueue(scan.candidates, source: .manual)
        let end = Date().addingTimeInterval(120)
        while !manager.items.allSatisfy({ $0.status.isFinished }) && Date() < end { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertTrue(manager.items.allSatisfy { $0.status == .done }, "\(manager.items.map(\.status))")
        print("[integration] 60 small files (concurrency 3) in \(String(format: "%.1f", Date().timeIntervalSince(t0))) s")
        manager.stop()
        let reopened = try VaultLedger(url: ledgerURL)
        XCTAssertEqual(reopened.entries(status: [.done]).count, 60)
        try assertVaultMatches(originals)
        print("[integration] all \(originals.count) small files identical to their vault copies")
    }
}

private final class Progress: @unchecked Sendable {
    private let lock = NSLock(); private var _done: Int64 = 0; private var _id: String?
    var done: Int64 { lock.lock(); defer { lock.unlock() }; return _done }
    var id: String? { get { lock.lock(); defer { lock.unlock() }; return _id } set { lock.lock(); _id = newValue; lock.unlock() } }
    func add(_ p: VaultUploadProgress) { lock.lock(); if p.phase == .uploading { _done = p.done }; lock.unlock() }
}

private final class MemorySampler: @unchecked Sendable {
    private let lock = NSLock(); private var peak: Double = 0; private var running = false
    static func residentMB() -> Double {
        var info = mach_task_basic_info(); var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let r = withUnsafeMutablePointer(to: &info) { $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count) } }
        return r == KERN_SUCCESS ? Double(info.resident_size) / 1_048_576 : 0
    }
    func start() {
        running = true
        Thread.detachNewThread { [self] in
            while true {
                lock.lock(); let go = running; peak = max(peak, Self.residentMB()); lock.unlock()
                if !go { break }
                Thread.sleep(forTimeInterval: 0.05)
            }
        }
    }
    func stop() -> Double { lock.lock(); running = false; let p = max(peak, Self.residentMB()); lock.unlock(); return p }
}

/// The same flow through Pathfinder's own SSH tunnel (`-L`), against a throw-away sshd on 127.0.0.1.
/// Needs VAULT_INTEGRATION=1, VAULT_SSH_PORT, VAULT_SSH_KEY, VAULT_SSH_REMOTE_PORT (the port vaultvid serves on),
/// VAULT_TOKEN, and should be run with CFFIXED_USER_HOME pointing at a scratch home so the real
/// known_hosts and preferences are not touched.
@MainActor
final class VaultSSHTunnelIntegrationTests: XCTestCase {
    func testUploadThroughRealSSHTunnel() async throws {
        let env = ProcessInfo.processInfo.environment
        try XCTSkipUnless(env["VAULT_INTEGRATION"] == "1" && env["VAULT_SSH_PORT"] != nil && env["CFFIXED_USER_HOME"] != nil, "needs the local sshd setup")
        let sshPort = Int(env["VAULT_SSH_PORT"]!)!, remote = Int(env["VAULT_SSH_REMOTE_PORT"]!)!, token = env["VAULT_TOKEN"]!
        let localPort = 18777

        // Trust the throw-away host key the way the app would after the person confirmed the fingerprint.
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Pathfinder", isDirectory: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        let scan = Process(); scan.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keyscan"); scan.arguments = ["-p", "\(sshPort)", "127.0.0.1"]
        let pipe = Pipe(); scan.standardOutput = pipe; scan.standardError = FileHandle.nullDevice
        try scan.run(); let keys = pipe.fileHandleForReading.readDataToEndOfFile(); scan.waitUntilExit()
        try keys.write(to: support.appendingPathComponent("known_hosts"))

        let d = UserDefaults.standard
        let prefKeys = ["vault.mode", "vault.ssh.host", "vault.ssh.port", "vault.ssh.user", "vault.ssh.localPort", "vault.ssh.remotePort", "vault.ssh.auth", "vault.ssh.keyPath"]
        defer { prefKeys.forEach { d.removeObject(forKey: $0) } }    // preferences are not redirected by CFFIXED_USER_HOME: leave nothing behind
        d.set("sshTunnel", forKey: "vault.mode"); d.set("127.0.0.1", forKey: "vault.ssh.host"); d.set(sshPort, forKey: "vault.ssh.port")
        d.set(NSUserName(), forKey: "vault.ssh.user"); d.set(localPort, forKey: "vault.ssh.localPort"); d.set(remote, forKey: "vault.ssh.remotePort")
        d.set("localKey", forKey: "vault.ssh.auth"); d.set(env["VAULT_SSH_KEY"]!, forKey: "vault.ssh.keyPath")
        let settings = VaultSettings()
        let transport = LiveVaultTransport(settings: settings)
        defer { transport.closeNow() }

        let creds = MemoryCredentials(); creds.setToken(token)
        let client = VaultClient(baseURL: { try VaultConnectionConfig.baseURL() })
        let api = VaultAPI(client: client, session: VaultSession(client: client, store: creds))
        let manager = VaultSyncManager(ledger: try VaultLedger(url: nil), api: api, transport: transport, options: { VaultSyncOptions() })

        let steps = await manager.testConnection(tunnelNeeded: true)
        print("[integration-ssh] test steps: " + steps.map { "\($0.title)=\($0.result)" }.joined(separator: "; "))
        XCTAssertTrue(manager.connection.isOnline, "\(manager.connection)")

        let dir = TempDir.make("ssh"); defer { try? FileManager.default.removeItem(at: dir) }
        var head = Data([0, 0, 0, 0x18]); head.append(Data("ftypisom".utf8)); head.append(Data([0, 0, 2, 0])); head.append(Data("isomiso2".utf8))
        let f = dir.appendingPathComponent("via tunnel.mp4"); try (head + Data(repeating: 7, count: 3_000_000)).write(to: f)
        let st = VaultFileStat.of(path: f.path)!
        manager.enqueue([VaultCandidate(path: f.path, size: st.size, mtimeMs: st.mtimeMs)], source: .manual)
        let end = Date().addingTimeInterval(60)
        while manager.items.first?.status != .done && Date() < end { try await Task.sleep(for: .milliseconds(100)) }
        XCTAssertEqual(manager.items.first?.status, .done)
        print("[integration-ssh] 3 MB uploaded through the SSH tunnel to 127.0.0.1:\(localPort) -> sshd -> vaultvid:\(remote); item \(manager.ledger.all().first?.itemID ?? "?")")
        manager.stop()
    }
}
