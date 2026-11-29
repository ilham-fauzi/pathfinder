import Foundation
import CoreServices

/// Waits until files have stopped growing before they are offered for upload.
/// A file is "stable" when its size and modification time did not change for `stableFor` seconds.
struct VaultStabilityTracker {
    struct Seen { var stat: VaultFileStat; var since: Date }
    private(set) var seen: [String: Seen] = [:]
    var stableFor: TimeInterval

    init(stableFor: TimeInterval) { self.stableFor = stableFor }

    /// Record an observation; returns the paths that became stable at `now`.
    mutating func observe(path: String, stat: VaultFileStat?, now: Date) {
        guard let stat else { seen[path] = nil; return }
        if let s = seen[path], s.stat == stat { return }
        seen[path] = Seen(stat: stat, since: now)
    }

    /// Re-stat everything pending and return (and forget) the stable ones.
    mutating func takeStable(now: Date, stat: (String) -> VaultFileStat?) -> [(String, VaultFileStat)] {
        var out: [(String, VaultFileStat)] = []
        for (path, s) in seen {
            guard let current = stat(path) else { seen[path] = nil; continue }
            if current != s.stat { seen[path] = Seen(stat: current, since: now); continue }
            if now.timeIntervalSince(s.since) >= stableFor { out.append((path, current)); seen[path] = nil }
        }
        return out
    }

    var pendingCount: Int { seen.count }
}

/// FSEvents on the chosen folders. Reports file paths that changed; the caller decides what is worth uploading.
final class VaultWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "pathfinder.vault.watcher")
    private let onPaths: @Sendable ([String]) -> Void

    init(onPaths: @escaping @Sendable ([String]) -> Void) { self.onPaths = onPaths }

    func start(folders: [String]) {
        stop()
        let existing = folders.filter { FileManager.default.fileExists(atPath: $0) }
        guard !existing.isEmpty else { return }
        var ctx = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let me = Unmanaged<VaultWatcher>.fromOpaque(info).takeUnretainedValue()
            guard let list = unsafeBitCast(paths, to: NSArray.self) as? [String] else { return }
            var out: [String] = []
            for i in 0..<count {
                let f = flags[i]
                let isFile = f & UInt32(kFSEventStreamEventFlagItemIsFile) != 0
                let isSymlink = f & UInt32(kFSEventStreamEventFlagItemIsSymlink) != 0
                let removed = f & UInt32(kFSEventStreamEventFlagItemRemoved) != 0
                if isFile && !isSymlink && !removed { out.append(list[i]) }
            }
            if !out.isEmpty { me.onPaths(out) }
        }
        guard let s = FSEventStreamCreate(nil, callback, &ctx, existing as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow), 1.0,
                                          FSEventStreamCreateFlags(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer)) else { return }
        FSEventStreamSetDispatchQueue(s, queue)
        FSEventStreamStart(s)
        stream = s
    }

    func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }

    deinit { stop() }
}
