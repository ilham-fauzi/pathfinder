import Foundation

struct VaultServerInfo: Equatable, Sendable {
    var version: String
    var items: Int
    var role: String
    var tokenName: String
}

struct VaultUploadInfo: Equatable, Sendable {
    var id: String
    var size: Int64
    var offset: Int64
    var chunkSize: Int64
    var maxPieceBytes: Int64
    var state: String
}

enum VaultFinishResult: Equatable, Sendable {
    case done(itemID: String, duplicate: Bool, size: Int64)
    case processing
}

/// The vaultvid endpoints Vault Sync needs. Every authenticated call renews the session once on 401.
final class VaultAPI: Sendable {
    let client: VaultClient
    let session: VaultSession

    init(client: VaultClient, session: VaultSession) { self.client = client; self.session = session }

    // MARK: Plain

    func health() async throws -> Bool {
        let r = try await client.send("GET", "/api/v1/health", timeout: 8)
        return r.status == 200
    }

    // MARK: Authenticated

    private func authed(_ method: String, _ path: String, headers: [String: String] = [:], body: Data? = nil,
                        timeout: TimeInterval? = nil) async throws -> VaultResponse {
        var access = try await session.accessToken()
        var attempt = 0
        while true {
            var h = headers
            h["Authorization"] = "Bearer \(access)"
            let r = try await client.send(method, path, headers: h, body: body, timeout: timeout)
            guard r.status == 401, attempt < 2 else { return r }
            attempt += 1
            switch r.errorCode {
            case "access_expired", "unauthorized":
                access = try await session.recover(from: access, relogin: false)
            case "session_expired", "session_revoked", "session_required", "session_mismatch":
                access = try await session.recover(from: access, relogin: true)
            default:
                return r
            }
        }
    }

    private func expect(_ r: VaultResponse, _ ok: Set<Int> = [200]) throws -> VaultResponse {
        guard ok.contains(r.status) else { throw r.asError }
        return r
    }

    func serverInfo() async throws -> VaultServerInfo {
        let r = try expect(try await authed("GET", "/api/v1/server", timeout: 15))
        let j = r.json ?? [:]
        let you = j["you"] as? [String: Any] ?? [:]
        return VaultServerInfo(version: j["version"] as? String ?? "?", items: j["items"] as? Int ?? 0,
                               role: you["role"] as? String ?? "?", tokenName: you["name"] as? String ?? "")
    }

    /// Probe whether uploads are enabled for this token without creating anything: listing is cheap.
    func uploadsEnabled() async throws {
        _ = try expect(try await authed("GET", "/api/v1/uploads", timeout: 15))
    }

    func createUpload(name: String, size: Int64, hash: String?, title: String?) async throws -> VaultUploadInfo {
        var payload: [String: Any] = ["name": name, "size": size]
        if let hash { payload["hash"] = hash }
        if let title { payload["title"] = title }
        let body = try JSONSerialization.data(withJSONObject: payload)
        let r = try expect(try await authed("POST", "/api/v1/uploads", headers: ["Content-Type": "application/json"], body: body, timeout: 30), [200, 201])
        return try Self.info(r)
    }

    func status(_ id: String) async throws -> VaultUploadInfo {
        try Self.info(try expect(try await authed("GET", "/api/v1/uploads/\(id)", timeout: 20)))
    }

    /// Send one piece. Returns the offset the server now has. A 409 comes back as `.offsetMismatch`.
    func patch(_ id: String, offset: Int64, data: Data) async throws -> Int64 {
        let r = try await authed("PATCH", "/api/v1/uploads/\(id)",
                                 headers: ["Upload-Offset": String(offset), "Content-Type": "application/octet-stream"],
                                 body: data, timeout: 120)
        if r.status == 200 {
            if let o = r.json?["offset"] as? Int64 { return o }
            if let o = r.json?["offset"] as? Int { return Int64(o) }
            if let o = r.headers["upload-offset"].flatMap({ Int64($0) }) { return o }
        }
        throw r.asError
    }

    func finish(_ id: String) async throws -> VaultFinishResult {
        let r = try await authed("POST", "/api/v1/uploads/\(id)/finish", headers: ["Content-Type": "application/json"],
                                 body: Data("{}".utf8), timeout: 60)
        switch r.status {
        case 200, 201: return try Self.result(r)
        case 202: return .processing
        default: throw r.asError
        }
    }

    /// Poll after a 202 from `finish`.
    func result(_ id: String) async throws -> VaultFinishResult {
        let r = try expect(try await authed("GET", "/api/v1/uploads/\(id)", timeout: 20))
        if (r.json?["state"] as? String) == "done" { return try Self.result(r) }
        if (r.json?["state"] as? String) == "failed" { throw r.asError }
        return .processing
    }

    func cancel(_ id: String) async throws {
        let r = try await authed("DELETE", "/api/v1/uploads/\(id)", timeout: 20)
        guard r.status == 204 || r.status == 200 || r.status == 404 else { throw r.asError }
    }

    // MARK: Parsing

    private static func int64(_ any: Any?) -> Int64? {
        if let i = any as? Int64 { return i }
        if let i = any as? Int { return Int64(i) }
        if let d = any as? Double { return Int64(d) }
        return nil
    }

    static func info(_ r: VaultResponse) throws -> VaultUploadInfo {
        guard let j = r.json, let id = j["id"] as? String, let size = int64(j["size"]) else {
            throw VaultError.server(status: r.status, code: "bad_response", message: "unexpected answer")
        }
        return VaultUploadInfo(id: id, size: size, offset: int64(j["offset"]) ?? 0,
                               chunkSize: int64(j["chunk_size"]) ?? 262_144,
                               maxPieceBytes: int64(j["max_piece_bytes"]) ?? 8 * 1_048_576,
                               state: j["state"] as? String ?? "uploading")
    }

    static func result(_ r: VaultResponse) throws -> VaultFinishResult {
        guard let j = r.json, (j["state"] as? String) == "done", let item = j["item_id"] as? String else {
            throw VaultError.server(status: r.status, code: "bad_response", message: "finish gave no item id")
        }
        return .done(itemID: item, duplicate: (j["duplicate"] as? Bool) ?? false, size: int64(j["size"]) ?? -1)
    }
}
