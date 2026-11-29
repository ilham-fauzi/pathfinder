import XCTest
@testable import Pathfinder

private final class Clock: @unchecked Sendable {
    private let lock = NSLock(); private var t = Date()
    var now: Date { lock.lock(); defer { lock.unlock() }; return t }
    func advance(_ s: TimeInterval) { lock.lock(); t = t.addingTimeInterval(s); lock.unlock() }
}

final class VaultSessionTests: XCTestCase {
    func testLoginOnceThenReuseAccessToken() async throws {
        let rig = VaultRig()
        let a1 = try await rig.session.accessToken()
        let a2 = try await rig.session.accessToken()
        XCTAssertEqual(a1, a2)
        XCTAssertEqual(rig.server.loginCalls, 1)
        XCTAssertNotNil(rig.creds.loadSession(), "the pair is written to the credential store")
    }

    func testSilentRefreshBeforeExpiryAndPairIsPersisted() async throws {
        let clock = Clock()
        let rig = VaultRig(now: { clock.now })
        rig.server.now = clock.now
        let first = try await rig.session.accessToken()
        clock.advance(880)    // 20 s left: inside the 60 s margin
        rig.server.now = clock.now
        let second = try await rig.session.accessToken()
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(rig.server.refreshCalls, 1)
        XCTAssertEqual(rig.server.loginCalls, 1)
        XCTAssertEqual(rig.creds.loadSession()?.access, second)
    }

    func testConcurrentRecoveriesRefreshExactlyOnce() async throws {
        let rig = VaultRig()
        let stale = try await rig.session.accessToken()
        let results = try await withThrowingTaskGroup(of: String.self) { group in
            for _ in 0..<25 { group.addTask { try await rig.session.recover(from: stale, relogin: false) } }
            var out: [String] = []
            for try await r in group { out.append(r) }
            return out
        }
        XCTAssertEqual(Set(results).count, 1, "everyone ends with the same new access token")
        XCTAssertEqual(rig.server.refreshCalls, 1, "a second refresh would present a replaced refresh token and kill the session family")
        XCTAssertTrue(rig.server.revokedFamilies.isEmpty)
    }

    func testRefreshReuseRevokedFallsBackToDeviceToken() async throws {
        let rig = VaultRig()
        let s = try await rig.session.accessToken()
        _ = try await rig.session.recover(from: s, relogin: false)       // rotates once
        // Simulate a stale copy of the old refresh token surviving (e.g. restored credentials).
        let old = rig.server.usedRefresh.keys.first!
        rig.creds.saveSession(VaultStoredSession(access: "vva_gone", refresh: old, accessExpiresAt: Date().addingTimeInterval(-5), absoluteExpiresAt: Date().addingTimeInterval(1000)))
        let fresh = VaultSession(client: rig.client, store: rig.creds)
        let token = try await fresh.accessToken()
        XCTAssertTrue(token.hasPrefix("vva_"))
        XCTAssertNotEqual(token, "vva_gone")
        let loginCount = await fresh.loginCount
        XCTAssertEqual(loginCount, 1, "revoked family -> new login with the device token")
    }

    func testRevokedSessionDuringRequestRecoversTransparently() async throws {
        let rig = VaultRig()
        _ = try await rig.api.serverInfo()
        rig.server.revokedFamilies = Set(rig.server.accessTokens.values.map(\.family))
        let info = try await rig.api.serverInfo()
        XCTAssertEqual(info.role, "uploader")
        XCTAssertEqual(rig.server.loginCalls, 2)
    }

    func testAccessExpiredRefreshesAndRetries() async throws {
        let rig = VaultRig()
        _ = try await rig.api.serverInfo()
        rig.server.accessTokens = rig.server.accessTokens.mapValues { ($0.family, Date().addingTimeInterval(-1)) }   // server forgot / expired it
        _ = try await rig.api.serverInfo()
        XCTAssertEqual(rig.server.refreshCalls, 1)
        XCTAssertEqual(rig.server.loginCalls, 1)
    }

    func testWrongTokenIsReportedAsRejected() async {
        let rig = VaultRig()
        rig.server.tokenValid = false
        do { _ = try await rig.api.serverInfo(); XCTFail() } catch { XCTAssertEqual(error as? VaultError, .tokenRejected) }
    }

    func testMissingTokenIsReportedAsNotConfigured() async {
        let rig = VaultRig()
        rig.creds.setToken(nil)
        do { _ = try await rig.api.serverInfo(); XCTFail() } catch {
            guard case .notConfigured? = error as? VaultError else { return XCTFail("\(error)") }
        }
    }

    func testLockedServerAndDisabledUploadsAndRole() async throws {
        let rig = VaultRig()
        rig.server.uploadsEnabled = false
        do { try await rig.api.uploadsEnabled(); XCTFail() } catch { XCTAssertEqual(error as? VaultError, .uploadsDisabled) }
        rig.server.uploadsEnabled = true
        rig.server.role = "read_only"
        do { try await rig.api.uploadsEnabled(); XCTFail() } catch { guard case .wrongRole? = error as? VaultError else { return XCTFail("\(error)") } }
        rig.server.role = "uploader"
        rig.server.serverLocked = true
        do { _ = try await rig.api.serverInfo(); XCTFail() } catch { guard case .serverLocked? = error as? VaultError else { return XCTFail("\(error)") } }
    }

    func testServerDownMapsToOffline() async {
        let rig = VaultRig()
        rig.server.dropNext = 1
        do { _ = try await rig.api.serverInfo(); XCTFail() } catch { guard case .offline? = error as? VaultError else { return XCTFail("\(error)") } }
    }

    func testLogoutClearsStoredSession() async throws {
        let rig = VaultRig()
        _ = try await rig.session.accessToken()
        await rig.session.logout()
        XCTAssertNil(rig.creds.loadSession())
    }
}

final class VaultAddressTests: XCTestCase {
    func testHTTPSAnyHostAllowed() throws {
        XCTAssertEqual(try VaultAddress.validate("https://vault.example.lan:8443").absoluteString, "https://vault.example.lan:8443")
        XCTAssertEqual(try VaultAddress.validate("  https://vault.example.lan/ ").host, "vault.example.lan")
    }

    func testPlainHTTPOnlyToLoopback() throws {
        XCTAssertNoThrow(try VaultAddress.validate("http://127.0.0.1:8765"))
        XCTAssertNoThrow(try VaultAddress.validate("http://localhost:8765"))
        XCTAssertNoThrow(try VaultAddress.validate("http://[::1]:8765"))
        for bad in ["http://vault.example.lan:8765", "http://192.0.2.10:8765", "http://10.0.0.5", "http://127.0.0.1.evil.example"] {
            XCTAssertThrowsError(try VaultAddress.validate(bad), bad)
        }
    }

    func testRejectsJunk() {
        for bad in ["", "   ", "vault.example.lan", "ftp://vault.example.lan", "https://user:pw@vault.example.lan", "https://vault.example.lan/path",
                    "https://vault.example.lan?x=1", "https://vault.example.lan:99999", "https://", "file:///etc/passwd"] {
            XCTAssertThrowsError(try VaultAddress.validate(bad), bad)
        }
    }

    func testFingerprintParsing() {
        let hex = String(repeating: "ab", count: 32)
        XCTAssertEqual(VaultAddress.normalizedFingerprint(hex.uppercased()), hex)
        XCTAssertEqual(VaultAddress.normalizedFingerprint("SHA256:" + VaultAddress.displayFingerprint(hex)), hex)
        XCTAssertNil(VaultAddress.normalizedFingerprint("abc"))
        XCTAssertEqual(VaultAddress.displayFingerprint(hex).prefix(8), "AB:AB:AB")
    }
}
