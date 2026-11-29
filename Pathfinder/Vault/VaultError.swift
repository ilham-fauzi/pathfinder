import Foundation

/// Everything that can go wrong talking to a vaultvid server, with messages meant for the person using the app.
enum VaultError: Error, Equatable, LocalizedError {
    case invalidAddress(String)
    case notConfigured(String)
    /// Server off, unreachable or the connection dropped.
    case offline(String)
    /// The server certificate does not match the pinned fingerprint.
    case certificateMismatch(seen: String)
    /// A certificate that is not signed by a known authority and has not been pinned yet.
    case untrustedCertificate(fingerprint: String)
    /// The device token was refused: wrong, or revoked on the server.
    case tokenRejected
    /// The token works but may not upload (needs the `uploader` role).
    case wrongRole(String)
    case uploadsDisabled
    /// 503: the vault is released for maintenance or busy.
    case serverLocked(retryAfter: TimeInterval?)
    case rateLimited(retryAfter: TimeInterval?)
    case tooLarge
    case quotaExceeded
    case insufficientStorage
    case tooManyUploads
    case unsupportedMedia
    case hashMismatch
    case invalidRequest(String)
    /// The server forgot this upload (expired or removed).
    case uploadGone
    /// 409 with the position the server really has.
    case offsetMismatch(serverOffset: Int64)
    case sessionExpired
    case fileChanged
    case fileUnreadable(String)
    case cancelled
    case server(status: Int, code: String, message: String)

    /// Worth trying again later without bothering the person (the server or network may come back).
    var isTransient: Bool {
        switch self {
        case .offline, .serverLocked, .rateLimited, .tooManyUploads, .quotaExceeded, .insufficientStorage: return true
        case .server(let status, _, _): return status >= 500
        default: return false
        }
    }

    /// Stop the whole queue, not only this file (nothing else would work either).
    var isGlobal: Bool {
        switch self {
        case .offline, .serverLocked, .tokenRejected, .wrongRole, .uploadsDisabled, .certificateMismatch,
             .untrustedCertificate, .notConfigured, .insufficientStorage, .invalidAddress: return true
        default: return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidAddress(let m), .notConfigured(let m): return m
        case .offline(let m): return "The server cannot be reached (\(m)). Files wait in the queue until it is back."
        case .certificateMismatch(let seen):
            return "The server certificate does not match the saved fingerprint. If you did not replace the certificate, do not continue. Seen: \(seen)"
        case .untrustedCertificate(let fp): return "The server uses a certificate your Mac does not trust yet. Fingerprint: \(fp)"
        case .tokenRejected: return "The token was refused. It may be wrong or revoked: create a new `uploader` token on the server."
        case .wrongRole(let r): return "This token has the role “\(r)”. Uploading needs a token with the `uploader` role."
        case .uploadsDisabled: return "Uploads are switched off on the server. Start it with --enable-upload."
        case .serverLocked: return "The server vault is locked for maintenance or busy. Files wait until it is back."
        case .rateLimited(let s): return "The server asked to slow down" + (s.map { " (\(Int($0)) s)" } ?? "") + "."
        case .tooLarge: return "The file is larger than the server accepts (--upload-max-size)."
        case .quotaExceeded: return "The server upload quota is full. Finish or cancel other uploads, or raise --upload-quota."
        case .insufficientStorage: return "The server is low on disk space."
        case .tooManyUploads: return "The server allows only a few uploads at once for this token."
        case .unsupportedMedia: return "The server does not accept this file type."
        case .hashMismatch: return "The server received different bytes than were sent (hash mismatch)."
        case .invalidRequest(let m): return "The server rejected the request: \(m)"
        case .uploadGone: return "The server no longer has this upload."
        case .offsetMismatch: return "The server is at a different position."
        case .sessionExpired: return "The session ended and could not be renewed."
        case .fileChanged: return "The file changed while it was being sent. It was not deleted; send it again."
        case .fileUnreadable(let m): return "The file cannot be read (\(m))."
        case .cancelled: return "Cancelled."
        case .server(let status, let code, let message): return "Server error \(status) (\(code)): \(message)"
        }
    }

    /// Map a server error body and status to the matching case.
    static func from(status: Int, code: String, message: String, headers: [String: String]) -> VaultError {
        let retry = headers["retry-after"].flatMap { TimeInterval($0) }
        switch (status, code) {
        case (404, "uploads_disabled"): return .uploadsDisabled
        case (404, "not_found"), (404, "upload_not_found"): return .uploadGone
        case (409, "offset_mismatch"):
            return .offsetMismatch(serverOffset: headers["upload-offset"].flatMap { Int64($0) } ?? -1)
        case (401, "invalid_token"): return .tokenRejected
        case (401, "session_expired"), (401, "session_revoked"): return .sessionExpired
        case (413, "too_large"), (413, "exceeds_declared_size"): return .tooLarge
        case (415, _): return .unsupportedMedia
        case (422, "hash_mismatch"): return .hashMismatch
        case (422, _): return .invalidRequest(message)
        case (429, "too_many_uploads"): return .tooManyUploads
        case (429, _): return .rateLimited(retryAfter: retry)
        case (503, _): return .serverLocked(retryAfter: retry)
        case (507, "quota_exceeded"): return .quotaExceeded
        case (507, _): return .insufficientStorage
        case (403, "read_only"), (403, "forbidden"): return .wrongRole("not allowed")
        default: return .server(status: status, code: code, message: message)
        }
    }
}
