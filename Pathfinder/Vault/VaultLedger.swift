import Foundation
import SQLite3

enum VaultEntryStatus: String, Codable, CaseIterable, Sendable {
    case pending, uploading, paused, done, duplicate, failed
    /// The source file changed after the upload began; needs a fresh upload.
    case changed
    /// Uploaded and the local original was removed (move mode).
    case deleted
    var isFinished: Bool { self == .done || self == .duplicate || self == .deleted }
    var isActive: Bool { self == .pending || self == .uploading || self == .paused }
}

enum VaultSyncMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case copy, move
    var id: String { rawValue }
}

enum VaultEntrySource: String, Codable, Sendable { case manual, watch, download }

/// One file Vault Sync knows about. Holds no secrets: paths, sizes, hashes and server ids only.
struct VaultLedgerEntry: Identifiable, Equatable, Sendable {
    var id: String
    var path: String
    var size: Int64
    /// Modification time in milliseconds since 1970 (integers compare exactly).
    var mtimeMs: Int64
    var hash: String?
    var status: VaultEntryStatus
    var uploadID: String?
    var itemID: String?
    var source: VaultEntrySource
    var mode: VaultSyncMode
    var priority: Int
    var createdAt: Date
    var updatedAt: Date
    var error: String?
    /// Move mode with delayed deletion: when the local file may go.
    var deleteAfter: Date?
    var deletedAt: Date?
    var deleteHow: String?
    /// Name to use in the vault when it differs from the file name (a download saved under a disguised extension).
    var nameOverride: String?

    init(id: String = UUID().uuidString, path: String, size: Int64, mtimeMs: Int64, hash: String? = nil,
         status: VaultEntryStatus = .pending, uploadID: String? = nil, itemID: String? = nil,
         source: VaultEntrySource = .manual, mode: VaultSyncMode = .copy, priority: Int = 0,
         createdAt: Date = Date(), updatedAt: Date = Date(), error: String? = nil,
         deleteAfter: Date? = nil, deletedAt: Date? = nil, deleteHow: String? = nil, nameOverride: String? = nil) {
        self.id = id; self.path = path; self.size = size; self.mtimeMs = mtimeMs; self.hash = hash
        self.status = status; self.uploadID = uploadID; self.itemID = itemID; self.source = source
        self.mode = mode; self.priority = priority; self.createdAt = createdAt; self.updatedAt = updatedAt
        self.error = error; self.deleteAfter = deleteAfter; self.deletedAt = deletedAt; self.deleteHow = deleteHow; self.nameOverride = nameOverride
    }

    var name: String { nameOverride ?? (path as NSString).lastPathComponent }
}

/// Crash-safe history and queue on disk: SQLite in WAL mode, one transaction per change.
/// Lives in Application Support, readable only by the user. Does not store tokens.
final class VaultLedger: @unchecked Sendable {
    private var db: OpaquePointer?
    private let lock = NSLock()
    let url: URL?

    static var defaultURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pathfinder", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return base.appendingPathComponent("vault-ledger.sqlite")
    }

    /// `url` nil = in-memory (tests).
    init(url: URL?) throws {
        self.url = url
        let path = url?.path ?? ":memory:"
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            throw VaultError.fileUnreadable("ledger cannot be opened")
        }
        if url != nil { try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: path) }
        exec("PRAGMA journal_mode=WAL")
        exec("PRAGMA synchronous=FULL")
        exec("""
        CREATE TABLE IF NOT EXISTS entries (
          id TEXT PRIMARY KEY, path TEXT NOT NULL, size INTEGER NOT NULL, mtime_ms INTEGER NOT NULL, hash TEXT,
          status TEXT NOT NULL, upload_id TEXT, item_id TEXT, source TEXT NOT NULL, mode TEXT NOT NULL,
          priority INTEGER NOT NULL DEFAULT 0, created REAL NOT NULL, updated REAL NOT NULL, error TEXT,
          delete_after REAL, deleted_at REAL, delete_how TEXT, name_override TEXT)
        """)
        exec("CREATE INDEX IF NOT EXISTS entries_path ON entries(path)")
        exec("CREATE INDEX IF NOT EXISTS entries_status ON entries(status)")
    }

    deinit { sqlite3_close(db) }

    @discardableResult
    private func exec(_ sql: String) -> Bool { sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK }

    // MARK: Writes

    func upsert(_ e: VaultLedgerEntry) { upsert([e]) }

    func upsert(_ entries: [VaultLedgerEntry]) {
        lock.lock(); defer { lock.unlock() }
        exec("BEGIN IMMEDIATE")
        var stmt: OpaquePointer?
        let sql = """
        INSERT OR REPLACE INTO entries (id,path,size,mtime_ms,hash,status,upload_id,item_id,source,mode,priority,created,updated,error,delete_after,deleted_at,delete_how,name_override)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
        """
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { exec("ROLLBACK"); return }
        defer { sqlite3_finalize(stmt) }
        for e in entries {
            sqlite3_reset(stmt)
            bind(stmt, 1, e.id); bind(stmt, 2, e.path); sqlite3_bind_int64(stmt, 3, e.size); sqlite3_bind_int64(stmt, 4, e.mtimeMs)
            bind(stmt, 5, e.hash); bind(stmt, 6, e.status.rawValue); bind(stmt, 7, e.uploadID); bind(stmt, 8, e.itemID)
            bind(stmt, 9, e.source.rawValue); bind(stmt, 10, e.mode.rawValue); sqlite3_bind_int(stmt, 11, Int32(e.priority))
            sqlite3_bind_double(stmt, 12, e.createdAt.timeIntervalSince1970); sqlite3_bind_double(stmt, 13, e.updatedAt.timeIntervalSince1970)
            bind(stmt, 14, e.error); bind(stmt, 15, e.deleteAfter?.timeIntervalSince1970); bind(stmt, 16, e.deletedAt?.timeIntervalSince1970)
            bind(stmt, 17, e.deleteHow); bind(stmt, 18, e.nameOverride)
            sqlite3_step(stmt)
        }
        exec("COMMIT")
    }

    func remove(id: String) {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "DELETE FROM entries WHERE id=?", -1, &stmt, nil) == SQLITE_OK {
            bind(stmt, 1, id); sqlite3_step(stmt)
        }
        sqlite3_finalize(stmt)
    }

    /// "Forget history": clears everything in the ledger. The vault is not touched.
    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        exec("DELETE FROM entries")
    }

    /// Forget finished entries only, keep the queue.
    func removeFinished() {
        lock.lock(); defer { lock.unlock() }
        exec("DELETE FROM entries WHERE status IN ('done','duplicate','deleted','failed','changed')")
    }

    // MARK: Reads

    func all() -> [VaultLedgerEntry] { query("SELECT * FROM entries ORDER BY created, rowid") }
    func entry(id: String) -> VaultLedgerEntry? { query("SELECT * FROM entries WHERE id=?", [id]).first }
    func entries(status: [VaultEntryStatus]) -> [VaultLedgerEntry] {
        let list = status.map { "'\($0.rawValue)'" }.joined(separator: ",")
        return query("SELECT * FROM entries WHERE status IN (\(list)) ORDER BY priority DESC, created, rowid")
    }
    func entries(path: String) -> [VaultLedgerEntry] { query("SELECT * FROM entries WHERE path=? ORDER BY updated DESC", [path]) }
    func count() -> Int {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM entries", -1, &stmt, nil) == SQLITE_OK, sqlite3_step(stmt) == SQLITE_ROW else { return 0 }
        return Int(sqlite3_column_int64(stmt, 0))
    }

    /// Was this exact file (same path, size and modification time) already sent (or is it queued)?
    func existing(path: String, size: Int64, mtimeMs: Int64) -> VaultLedgerEntry? {
        entries(path: path).first { $0.size == size && $0.mtimeMs == mtimeMs && $0.status != .failed && $0.status != .changed }
    }

    private func query(_ sql: String, _ args: [String] = []) -> [VaultLedgerEntry] {
        lock.lock(); defer { lock.unlock() }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        for (i, a) in args.enumerated() { bind(stmt, Int32(i + 1), a) }
        var out: [VaultLedgerEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            func text(_ c: Int32) -> String? { sqlite3_column_type(stmt, c) == SQLITE_NULL ? nil : String(cString: sqlite3_column_text(stmt, c)) }
            func date(_ c: Int32) -> Date? { sqlite3_column_type(stmt, c) == SQLITE_NULL ? nil : Date(timeIntervalSince1970: sqlite3_column_double(stmt, c)) }
            out.append(VaultLedgerEntry(
                id: text(0) ?? UUID().uuidString, path: text(1) ?? "", size: sqlite3_column_int64(stmt, 2),
                mtimeMs: sqlite3_column_int64(stmt, 3), hash: text(4), status: VaultEntryStatus(rawValue: text(5) ?? "") ?? .failed,
                uploadID: text(6), itemID: text(7), source: VaultEntrySource(rawValue: text(8) ?? "") ?? .manual,
                mode: VaultSyncMode(rawValue: text(9) ?? "") ?? .copy, priority: Int(sqlite3_column_int(stmt, 10)),
                createdAt: date(11) ?? Date(), updatedAt: date(12) ?? Date(), error: text(13),
                deleteAfter: date(14), deletedAt: date(15), deleteHow: text(16), nameOverride: text(17)))
        }
        return out
    }

    private func bind(_ stmt: OpaquePointer?, _ i: Int32, _ s: String?) {
        if let s { sqlite3_bind_text(stmt, i, s, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) } else { sqlite3_bind_null(stmt, i) }
    }
    private func bind(_ stmt: OpaquePointer?, _ i: Int32, _ d: Double?) {
        if let d { sqlite3_bind_double(stmt, i, d) } else { sqlite3_bind_null(stmt, i) }
    }
}
