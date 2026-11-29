import XCTest
@testable import Pathfinder

/// An in-memory stand-in for a vaultvid server, served through URLProtocol. Implements the sessions and the
/// upload endpoints of docs/API.md, with switches to inject the failures the client must survive.
final class FakeVault: @unchecked Sendable {
    struct Upload { var id: String; var name: String; var size: Int64; var hash: String?; var data = Data(); var finished: (String, Bool)? }
    struct Logged { var method: String; var path: String }

    static let deviceToken = "vvt_testid01_not-a-real-token"
    private let lock = NSLock()
    var log: [Logged] = []
    var uploadsEnabled = true
    var role = "uploader"
    var tokenValid = true
    var maxSize: Int64 = .max
    var quota: Int64 = .max
    var serverLocked = false          // 503 maintenance on everything except health
    var maxParallel = 99
    var accessLifetime: TimeInterval = 900
    var now: Date = Date()
    /// Throw this URLError for the next N requests matching the predicate (simulates a dead network).
    var dropNext = 0
    var dropWhen: (Logged) -> Bool = { _ in true }
    /// Answer the next N matching requests with this status instead (e.g. 429, 503).
    var forceStatus: [(match: (Logged) -> Bool, status: Int, code: String, headers: [String: String])] = []
    /// After this many bytes were stored, drop the connection once (mid-upload outage).
    var dropAfterBytes: Int64?
    var pieceMaxBytes: Int64 = 8 * 1_048_576
    var chunkSize: Int64 = 262_144
    var finishProcessing = 0
    var finishSizeOverride: Int64?
    var latency: TimeInterval = 0
    var onPatch: ((FakeVault, Int64) -> Void)?

    var accessTokens: [String: (family: String, expires: Date)] = [:]
    var refreshTokens: [String: String] = [:]
    var usedRefresh: [String: (family: String, at: Date)] = [:]
    var revokedFamilies = Set<String>()
    var uploads: [String: Upload] = [:]
    var items: [String: String] = [:]    // hash -> item id
    var loginCalls = 0, refreshCalls = 0
    private var counter = 0

    func reset() { lock.lock(); defer { lock.unlock() }; self.log = [] }
    func count(_ method: String, _ prefix: String) -> Int { lock.lock(); defer { lock.unlock() }; return log.filter { $0.method == method && $0.path.hasPrefix(prefix) }.count }

    private func next(_ p: String) -> String { counter += 1; return "\(p)\(String(format: "%04d", counter))" }

    // MARK: Routing

    func handle(_ req: URLRequest, body: Data) -> (Int, [String: String], Data)? {
        lock.lock(); defer { lock.unlock() }
        let path = req.url?.path ?? ""
        let method = req.httpMethod ?? "GET"
        let l = Logged(method: method, path: path)
        log.append(l)
        if dropNext > 0, dropWhen(l) { dropNext -= 1; return nil }
        if let i = forceStatus.firstIndex(where: { $0.match(l) }) {
            let f = forceStatus.remove(at: i)
            return err(f.status, f.code, headers: f.headers)
        }
        if path == "/api/v1/health" { return json(200, ["status": "ok"]) }
        if serverLocked { return err(503, "maintenance", headers: ["Retry-After": "1"]) }

        if method == "POST" && path == "/api/v1/auth/session" {
            loginCalls += 1
            guard tokenValid, let j = obj(body), j["token"] as? String == Self.deviceToken else { return err(401, "invalid_token") }
            return json(200, newSession(family: next("fam")))
        }
        if method == "POST" && path == "/api/v1/auth/refresh" {
            refreshCalls += 1
            guard let j = obj(body), let r = j["refresh_token"] as? String else { return err(400, "bad_request") }
            if let used = usedRefresh[r] {
                // The real server tolerates one repeat within 10 s; the fake does not, so the tests catch any double refresh.
                revokedFamilies.insert(used.family)
                return err(401, "session_revoked")
            }
            guard let fam = refreshTokens[r] else { return err(401, "unauthorized") }
            if revokedFamilies.contains(fam) { return err(401, "session_revoked") }
            refreshTokens[r] = nil
            usedRefresh[r] = (fam, now)
            return json(200, newSession(family: fam))
        }
        if method == "POST" && path == "/api/v1/auth/logout" { return json(200, ["ok": true]) }

        // authenticated from here
        guard let auth = req.value(forHTTPHeaderField: "Authorization"), auth.hasPrefix("Bearer ") else { return err(401, "session_required") }
        let access = String(auth.dropFirst(7))
        guard let a = accessTokens[access] else { return err(401, "access_expired") }
        if revokedFamilies.contains(a.family) { return err(401, "session_revoked") }
        if a.expires <= now { return err(401, "access_expired") }

        if method == "GET" && path == "/api/v1/server" {
            return json(200, ["name": "vaultvid", "version": "0.5.0", "api": "v1", "items": items.count,
                              "you": ["id": "testid01", "name": "test", "role": role]])
        }
        guard path.hasPrefix("/api/v1/uploads") else { return err(404, "not_found") }
        guard uploadsEnabled else { return err(404, "uploads_disabled") }
        guard role == "uploader" || role == "admin" else { return err(403, "forbidden") }

        if path == "/api/v1/uploads" {
            if method == "GET" { return json(200, ["uploads": []]) }
            guard method == "POST", let j = obj(body), let name = j["name"] as? String, let size = (j["size"] as? NSNumber)?.int64Value else { return err(400, "invalid_json") }
            if size > maxSize { return err(413, "too_large") }
            if uploads.values.filter({ $0.finished == nil }).count >= maxParallel { return err(429, "too_many_uploads") }
            if uploads.values.filter({ $0.finished == nil }).reduce(0, { $0 + $1.size }) + size > quota { return err(507, "quota_exceeded") }
            let id = next("up")
            uploads[id] = Upload(id: id, name: name, size: size, hash: j["hash"] as? String)
            return (201, ["Content-Type": "application/json", "Location": "/api/v1/uploads/\(id)"], data(info(uploads[id]!)))
        }
        let parts = path.split(separator: "/").map(String.init)   // api v1 uploads ID [finish]
        guard parts.count >= 4, var up = uploads[parts[3]] else { return err(404, "not_found") }
        if parts.count == 5 && parts[4] == "finish" {
            guard method == "POST" else { return err(405, "method_not_allowed") }
            if let (item, dup) = up.finished { return json(200, ["state": "done", "item_id": item, "duplicate": dup, "size": up.size]) }
            guard Int64(up.data.count) == up.size else { return err(409, "incomplete") }
            let h = Blake3.hash(up.data)
            if let want = up.hash, want != h { uploads[up.id] = nil; return err(422, "hash_mismatch") }
            let dup = items[h] != nil
            let item = items[h] ?? next("item")
            items[h] = item
            up.finished = (item, dup)
            uploads[up.id] = up
            if finishProcessing > 0 { finishProcessing -= 1; return json(202, ["state": "processing"]) }
            return (dup ? 200 : 201, ["Content-Type": "application/json"], data(["state": "done", "item_id": item, "duplicate": dup, "size": finishSizeOverride ?? up.size]))
        }
        switch method {
        case "GET", "HEAD":
            if let (item, dup) = up.finished { return json(200, ["id": up.id, "size": up.size, "offset": up.size, "complete": true, "state": "done", "item_id": item, "duplicate": dup]) }
            return (200, ["Content-Type": "application/json", "Upload-Offset": String(up.data.count)], data(info(up)))
        case "PATCH":
            guard let want = req.value(forHTTPHeaderField: "Upload-Offset").flatMap({ Int64($0) }) else { return err(400, "bad_request") }
            if want != Int64(up.data.count) { return err(409, "offset_mismatch", headers: ["Upload-Offset": String(up.data.count)]) }
            if Int64(body.count) > pieceMaxBytes { return err(413, "bad_request") }
            if Int64(up.data.count + body.count) > up.size { return err(413, "exceeds_declared_size") }
            up.data.append(body)
            uploads[up.id] = up
            onPatch?(self, Int64(up.data.count))
            if let limit = dropAfterBytes, Int64(up.data.count) >= limit { dropAfterBytes = nil; return nil }   // stored, but the answer never arrives
            return (200, ["Content-Type": "application/json", "Upload-Offset": String(up.data.count)], data(info(up)))
        case "DELETE":
            uploads[up.id] = nil
            return (204, [:], Data())
        default: return err(405, "method_not_allowed")
        }
    }

    // MARK: Helpers

    private func newSession(family: String) -> [String: Any] {
        let a = "vva_" + next("a"), r = "vvr_" + next("r")
        accessTokens[a] = (family, now.addingTimeInterval(accessLifetime))
        refreshTokens[r] = family
        return ["token_type": "Bearer", "access_token": a, "refresh_token": r, "expires_in": accessLifetime,
                "absolute_expires_at": now.addingTimeInterval(7 * 86400).timeIntervalSince1970, "family_id": family, "role": role]
    }
    private func info(_ u: Upload) -> [String: Any] {
        ["id": u.id, "name": u.name, "size": u.size, "offset": u.data.count, "complete": Int64(u.data.count) == u.size,
         "state": "uploading", "chunk_size": chunkSize, "max_piece_bytes": pieceMaxBytes]
    }
    private func obj(_ d: Data) -> [String: Any]? { (try? JSONSerialization.jsonObject(with: d)) as? [String: Any] }
    private func data(_ o: [String: Any]) -> Data { (try? JSONSerialization.data(withJSONObject: o)) ?? Data() }
    private func json(_ s: Int, _ o: [String: Any]) -> (Int, [String: String], Data) { (s, ["Content-Type": "application/json"], data(o)) }
    private func err(_ s: Int, _ code: String, headers: [String: String] = [:]) -> (Int, [String: String], Data) {
        var h = headers; h["Content-Type"] = "application/json"
        return (s, h, data(["error": ["code": code, "message": code]]))
    }
}

final class FakeVaultProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var server: FakeVault?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buf = [UInt8](repeating: 0, count: 65536)
            while stream.hasBytesAvailable { let n = stream.read(&buf, maxLength: buf.count); if n <= 0 { break }; body.append(buf, count: n) }
            stream.close()
        }
        guard let server = Self.server, let (status, headers, data) = server.handle(request, body: body) else {
            client?.urlProtocol(self, didFailWithError: URLError(.networkConnectionLost))
            return
        }
        let deliver = { [self] in
            let resp = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        }
        if server.latency > 0 { DispatchQueue.global().asyncAfter(deadline: .now() + server.latency) { deliver() } } else { deliver() }
    }
    override func stopLoading() {}
}

final class MemoryCredentials: VaultCredentialStore, @unchecked Sendable {
    private let lock = NSLock()
    private var token: String? = FakeVault.deviceToken
    private var session: VaultStoredSession?
    func deviceToken() -> String? { lock.lock(); defer { lock.unlock() }; return token }
    func setToken(_ t: String?) { lock.lock(); token = t; lock.unlock() }
    func loadSession() -> VaultStoredSession? { lock.lock(); defer { lock.unlock() }; return session }
    func saveSession(_ s: VaultStoredSession) { lock.lock(); session = s; lock.unlock() }
    func clearSession() { lock.lock(); session = nil; lock.unlock() }
}

struct VaultRig {
    let server: FakeVault
    let creds: MemoryCredentials
    let client: VaultClient
    let session: VaultSession
    let api: VaultAPI

    init(now: @escaping @Sendable () -> Date = { Date() }) {
        server = FakeVault()
        FakeVaultProtocol.server = server
        creds = MemoryCredentials()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [FakeVaultProtocol.self]
        client = VaultClient(baseURL: { URL(string: "http://127.0.0.1:9")! }, configuration: config)
        session = VaultSession(client: client, store: creds, now: now)
        api = VaultAPI(client: client, session: session)
    }
}

/// Temp directory helpers.
enum TempDir {
    static func make(_ label: String = "vs") -> URL {
        let u = FileManager.default.temporaryDirectory.appendingPathComponent("pf-\(label)-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
        return u
    }
    @discardableResult
    static func write(_ dir: URL, _ name: String, bytes: Int, seed: UInt8 = 7) -> URL {
        let url = dir.appendingPathComponent(name)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        var d = Data(count: bytes)
        d.withUnsafeMutableBytes { p in for i in 0..<bytes { p[i] = UInt8(truncatingIfNeeded: i &* 31 &+ Int(seed)) } }
        try? d.write(to: url)
        return url
    }
}
