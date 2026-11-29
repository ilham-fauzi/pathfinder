import Foundation

struct VaultUploadOptions: Sendable {
    /// Preferred piece size; rounded down to a multiple of the server's chunk size and capped by its maximum.
    var pieceSize: Int64 = 4 * 1_048_576
    /// Average upload speed limit, bytes per second (nil = unlimited).
    var bytesPerSecond: Int64?
    /// Consecutive failures tolerated before the file is handed back to the queue to wait.
    var maxAttempts = 6
    var baseDelay: TimeInterval = 1
    var maxDelay: TimeInterval = 30
    var computeHash = true
    var finishPollInterval: TimeInterval = 2
    var finishPollLimit = 300
    var sleep: @Sendable (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
}

enum VaultBackoff {
    /// base * 2^attempt, capped.
    static func delay(attempt: Int, base: TimeInterval, cap: TimeInterval) -> TimeInterval {
        min(cap, base * pow(2, Double(max(0, attempt))))
    }
}

struct VaultUploadTicket: Sendable {
    var path: String
    var name: String
    var title: String?
    var size: Int64
    /// Size and mtime when the file was queued; the file must still match them at every step.
    var started: VaultFileStat
    var hash: String?
    var uploadID: String?
}

struct VaultUploadProgress: Sendable {
    enum Phase: Sendable { case hashing, uploading, finishing }
    var phase: Phase
    var done: Int64
    var total: Int64
}

struct VaultUploadOutcome: Equatable, Sendable {
    var uploadID: String
    var finish: VaultFinishResult
    var hash: String?
    var started: VaultFileStat
}

/// Streams one file to the server in resumable pieces. Reads from disk piece by piece, so memory stays
/// at one piece (a few MiB) however large the file is. Never writes anything next to or from the source.
final class VaultUploader: Sendable {
    private let api: VaultAPI
    private let options: VaultUploadOptions

    init(api: VaultAPI, options: VaultUploadOptions) { self.api = api; self.options = options }

    /// `onDeclared` is called with the upload id and hash as soon as the server accepted the declaration,
    /// so the ledger can resume after a crash.
    func run(_ ticket: VaultUploadTicket, onDeclared: @Sendable (String, String?) -> Void,
             onProgress: @Sendable (VaultUploadProgress) -> Void) async throws -> VaultUploadOutcome {
        let fd = open(ticket.path, O_RDONLY)
        guard fd >= 0 else { throw VaultError.fileUnreadable(String(cString: strerror(errno))) }
        defer { close(fd) }
        func ensureUnchanged() throws {
            guard let now = VaultFileStat.of(fd: fd) else { throw VaultError.fileUnreadable("cannot stat") }
            guard now == ticket.started else { throw VaultError.fileChanged }
        }
        try ensureUnchanged()

        // 1. hash (streaming)
        let hash: String?
        if let known = ticket.hash { hash = known }
        else if options.computeHash {
            hash = try await Self.hashFile(fd: fd, size: ticket.size, onProgress: { onProgress(.init(phase: .hashing, done: $0, total: ticket.size)) })
            try ensureUnchanged()
        } else { hash = nil }

        // 2. declare or resume
        var info: VaultUploadInfo?
        if let id = ticket.uploadID {
            do {
                let s = try await retrying { try await self.api.status(id) }
                if s.size == ticket.size { info = s } else { try? await api.cancel(id) }
            } catch VaultError.uploadGone { info = nil }
        }
        if info == nil {
            info = try await retrying { try await self.api.createUpload(name: ticket.name, size: ticket.size, hash: hash, title: ticket.title) }
        }
        guard var up = info else { throw VaultError.uploadGone }
        onDeclared(up.id, hash)

        if up.state == "done" || up.state == "processing" {
            return try await finish(up.id, hash: hash, ticket: ticket, onProgress: onProgress)
        }

        // 3. pieces
        let chunk = max(1, up.chunkSize)
        let piece = max(chunk, (min(options.pieceSize, up.maxPieceBytes) / chunk) * chunk)
        var offset = up.offset
        var failures = 0
        var mismatches = 0
        var buffer = Data(count: Int(piece))
        onProgress(.init(phase: .uploading, done: offset, total: ticket.size))

        while offset < ticket.size {
            try Task.checkCancellation()
            try ensureUnchanged()
            let n = Int(min(piece, ticket.size - offset))
            try Self.read(fd: fd, into: &buffer, count: n, at: offset)
            let started = Date()
            do {
                let slice = n == buffer.count ? buffer : buffer.prefix(n)
                let newOffset = try await api.patch(up.id, offset: offset, data: Data(slice))
                guard newOffset > offset || newOffset == ticket.size else { throw VaultError.server(status: 200, code: "no_progress", message: "server did not advance") }
                offset = newOffset
                failures = 0
                mismatches = 0
                onProgress(.init(phase: .uploading, done: offset, total: ticket.size))
                try await throttle(bytes: n, since: started)
            } catch VaultError.offsetMismatch(let serverOffset) {
                mismatches += 1
                guard serverOffset >= 0, serverOffset <= ticket.size, mismatches <= 5 else { throw VaultError.server(status: 409, code: "offset_mismatch", message: "cannot agree on the position") }
                offset = serverOffset
            } catch let e as VaultError where Self.isRetryable(e) {
                failures += 1
                if failures > options.maxAttempts { throw e }
                try await options.sleep(Self.wait(for: e, attempt: failures - 1, options: options))
                // The server is the truth for the position (the piece may or may not have arrived).
                if let s = try? await api.status(up.id), s.size == ticket.size { offset = s.offset; up = s }
            }
        }

        // 4. finish
        return try await finish(up.id, hash: hash, ticket: ticket, onProgress: onProgress)
    }

    // MARK: Finish

    private func finish(_ id: String, hash: String?, ticket: VaultUploadTicket,
                        onProgress: @Sendable (VaultUploadProgress) -> Void) async throws -> VaultUploadOutcome {
        onProgress(.init(phase: .finishing, done: ticket.size, total: ticket.size))
        var result = try await retrying { try await self.api.finish(id) }
        var polls = 0
        while case .processing = result {
            polls += 1
            if polls > options.finishPollLimit { throw VaultError.offline("the server is still processing the file") }
            try Task.checkCancellation()
            try await options.sleep(options.finishPollInterval)
            result = try await retrying { try await self.api.result(id) }
        }
        return VaultUploadOutcome(uploadID: id, finish: result, hash: hash, started: ticket.started)
    }

    // MARK: Helpers

    static func isRetryable(_ e: VaultError) -> Bool {
        switch e {
        case .offline, .serverLocked, .rateLimited: return true
        case .server(let status, _, _): return status >= 500
        default: return false
        }
    }

    static func wait(for e: VaultError, attempt: Int, options: VaultUploadOptions) -> TimeInterval {
        let backoff = VaultBackoff.delay(attempt: attempt, base: options.baseDelay, cap: options.maxDelay)
        switch e {
        case .rateLimited(let s?), .serverLocked(let s?): return min(max(s, backoff), 120)
        default: return backoff
        }
    }

    private func retrying<T: Sendable>(_ op: @Sendable () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            try Task.checkCancellation()
            do { return try await op() }
            catch let e as VaultError where Self.isRetryable(e) {
                attempt += 1
                if attempt > options.maxAttempts { throw e }
                try await options.sleep(Self.wait(for: e, attempt: attempt - 1, options: options))
            }
        }
    }

    private func throttle(bytes: Int, since start: Date) async throws {
        guard let bps = options.bytesPerSecond, bps > 0 else { return }
        let expected = Double(bytes) / Double(bps)
        let spent = Date().timeIntervalSince(start)
        if expected > spent { try await options.sleep(expected - spent) }
    }

    static func read(fd: Int32, into buffer: inout Data, count: Int, at offset: Int64) throws {
        var done = 0
        try buffer.withUnsafeMutableBytes { raw in
            while done < count {
                let r = pread(fd, raw.baseAddress!.advanced(by: done), count - done, off_t(offset) + off_t(done))
                if r < 0 { if errno == EINTR { continue }; throw VaultError.fileUnreadable(String(cString: strerror(errno))) }
                if r == 0 { throw VaultError.fileChanged }   // shorter than expected: it shrank
                done += r
            }
        }
    }

    /// BLAKE3 of the file, read in 4 MiB steps (constant memory), cooperative with cancellation.
    static func hashFile(fd: Int32, size: Int64, onProgress: @Sendable (Int64) -> Void) async throws -> String {
        var hasher = Blake3()
        let step = 4 * 1_048_576
        var buffer = Data(count: step)
        var offset: Int64 = 0
        while offset < size {
            try Task.checkCancellation()
            let n = Int(min(Int64(step), size - offset))
            try read(fd: fd, into: &buffer, count: n, at: offset)
            buffer.withUnsafeBytes { hasher.update(UnsafeRawBufferPointer(rebasing: $0[0..<n])) }
            offset += Int64(n)
            onProgress(offset)
            await Task.yield()
        }
        return hasher.finalizeHex()
    }
}
