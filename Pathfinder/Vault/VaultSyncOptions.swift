import Foundation

/// A snapshot of the settings that matter while syncing, so the engine does not depend on UserDefaults.
struct VaultSyncOptions: Sendable {
    var mode: VaultSyncMode = .copy
    var deleteEnabled = false
    var deleteMode: VaultDeleteMode = .trash
    var deleteDelayHours = 0
    var concurrency = 1
    var bytesPerSecond: Int64?
    var titleFromName = false
    var maskNames = false
    var notify = true
    var filter = VaultFilter()
    var stableSeconds = 10
}

extension VaultSettings {
    var options: VaultSyncOptions {
        VaultSyncOptions(mode: syncMode, deleteEnabled: deleteAfterUpload, deleteMode: deleteMode, deleteDelayHours: deleteDelayHours,
                         concurrency: concurrency, bytesPerSecond: bandwidthKBps > 0 ? Int64(bandwidthKBps) * 1024 : nil,
                         titleFromName: titleFromName, maskNames: maskNamesInLog, notify: notify, filter: filter, stableSeconds: watchStableSeconds)
    }
}

/// Speed and time left from byte counts over a short sliding window (steadier than the last piece alone).
struct VaultSpeedMeter {
    private var samples: [(t: TimeInterval, bytes: Int64)] = []
    let window: TimeInterval

    init(window: TimeInterval = 4) { self.window = window }

    mutating func add(bytes: Int64, at t: TimeInterval) {
        samples.append((t, bytes))
        samples.removeAll { t - $0.t > window }
        if samples.count > 1, samples.last!.bytes < samples.first!.bytes { samples = [samples.last!] }   // restarted from an earlier offset
    }

    var bytesPerSecond: Double {
        guard let first = samples.first, let last = samples.last, last.t > first.t else { return 0 }
        return Double(last.bytes - first.bytes) / (last.t - first.t)
    }

    func eta(remaining: Int64) -> TimeInterval? {
        let s = bytesPerSecond
        return s > 1 ? Double(remaining) / s : nil
    }

    mutating func reset() { samples = [] }
}

enum VaultFormat {
    static func bytes(_ n: Int64) -> String { ByteCountFormatter.string(fromByteCount: n, countStyle: .file) }
    static func speed(_ bps: Double) -> String { bps > 1 ? ByteCountFormatter.string(fromByteCount: Int64(bps), countStyle: .file) + "/s" : "" }
    static func duration(_ s: TimeInterval) -> String {
        let t = Int(s.rounded())
        if t >= 3600 { return String(format: "%dh %02dm", t / 3600, (t % 3600) / 60) }
        if t >= 60 { return String(format: "%dm %02ds", t / 60, t % 60) }
        return "\(t)s"
    }
}
