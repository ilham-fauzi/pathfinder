import Foundation

/// Size and modification time of a file, compared exactly (milliseconds).
struct VaultFileStat: Equatable, Sendable {
    var size: Int64
    var mtimeMs: Int64

    static func of(path: String) -> VaultFileStat? {
        var st = stat()
        guard stat(path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else { return nil }
        return VaultFileStat(size: Int64(st.st_size), mtimeMs: Int64(st.st_mtimespec.tv_sec) * 1000 + Int64(st.st_mtimespec.tv_nsec) / 1_000_000)
    }

    static func of(fd: Int32) -> VaultFileStat? {
        var st = stat()
        guard fstat(fd, &st) == 0 else { return nil }
        return VaultFileStat(size: Int64(st.st_size), mtimeMs: Int64(st.st_mtimespec.tv_sec) * 1000 + Int64(st.st_mtimespec.tv_nsec) / 1_000_000)
    }
}

enum VaultDeleteMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case trash, permanent
    var id: String { rawValue }
}

enum VaultKeepReason: String, Equatable, Sendable {
    case copyMode = "copy mode: the original stays"
    case deletionOff = "deleting is switched off"
    case notConfirmed = "the server did not confirm the file"
    case sizeMismatch = "the server's size differs from the local size"
    case hashMissing = "no hash was sent, so a duplicate cannot be trusted"
    case hashMismatch = "the server's hash differs from the local hash"
    case fileChanged = "the file changed since the upload began"
    case fileMissing = "the file is already gone"
}

enum VaultDeletionDecision: Equatable, Sendable {
    case delete
    case keep(VaultKeepReason)
}

/// The only place that decides whether a local original may be removed after an upload.
/// Everything must hold; the first failing rule wins and the file is left alone.
enum VaultDeletionPolicy {
    struct Input: Sendable {
        var mode: VaultSyncMode
        var deletionEnabled: Bool
        var finish: VaultFinishResult?
        /// Local file as it was when the upload began.
        var started: VaultFileStat
        /// Local file right now (nil: missing or unreadable).
        var current: VaultFileStat?
        /// Hash sent when the upload was declared (the server checks it and refuses the file on a mismatch).
        var localHash: String?
        /// A hash the server reported for the stored item, if it reported one.
        var serverHash: String?
    }

    static func evaluate(_ i: Input) -> VaultDeletionDecision {
        guard i.mode == .move else { return .keep(.copyMode) }
        guard i.deletionEnabled else { return .keep(.deletionOff) }
        guard case .done(let itemID, let duplicate, let serverSize)? = i.finish, !itemID.isEmpty else { return .keep(.notConfirmed) }
        guard serverSize == i.started.size else { return .keep(.sizeMismatch) }
        if duplicate && (i.localHash ?? "").isEmpty { return .keep(.hashMissing) }
        if let sh = i.serverHash, let lh = i.localHash, sh.lowercased() != lh.lowercased() { return .keep(.hashMismatch) }
        if i.serverHash != nil && i.localHash == nil { return .keep(.hashMissing) }
        guard let now = i.current else { return .keep(.fileMissing) }
        guard now == i.started else { return .keep(.fileChanged) }
        return .delete
    }

    /// Delayed deletion: the file must still be exactly what was uploaded.
    static func evaluateDeferred(entry: VaultLedgerEntry, current: VaultFileStat?, deletionEnabled: Bool) -> VaultDeletionDecision {
        guard entry.mode == .move else { return .keep(.copyMode) }
        guard deletionEnabled else { return .keep(.deletionOff) }
        guard entry.status == .done || entry.status == .duplicate, entry.itemID != nil else { return .keep(.notConfirmed) }
        guard let current else { return .keep(.fileMissing) }
        guard current.size == entry.size, current.mtimeMs == entry.mtimeMs else { return .keep(.fileChanged) }
        return .delete
    }
}

enum VaultFileRemover {
    enum Failure: Error, Equatable { case failed(String) }

    /// Moves to the Trash or removes for good. Returns how it was done.
    static func remove(path: String, how: VaultDeleteMode, trash: (URL) throws -> Void = { try FileManager.default.trashItem(at: $0, resultingItemURL: nil) }) throws {
        let url = URL(fileURLWithPath: path)
        do {
            switch how {
            case .trash: try trash(url)
            case .permanent: try FileManager.default.removeItem(at: url)
            }
        } catch {
            throw Failure.failed(error.localizedDescription)
        }
    }
}
