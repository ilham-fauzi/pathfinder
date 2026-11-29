import Foundation

enum VaultSkipReason: String, CaseIterable, Sendable {
    case extensionNotIncluded = "extension not included"
    case excluded = "excluded by pattern"
    case tooSmall = "smaller than the minimum"
    case hidden = "hidden or system file"
    case temporary = "temporary or unfinished download"
    case symlink = "symbolic link"
    case unreadable = "cannot be read"
    case notRegular = "not a regular file"
    case alreadySynced = "already in the ledger"
}

struct VaultFilter: Codable, Equatable, Sendable {
    var extensions: [String] = VaultFilter.defaultExtensions
    var excludePatterns: [String] = []
    var minSizeBytes: Int64 = 0
    var ignoreHidden = true

    static let defaultExtensions = ["mp4", "mkv", "webm", "mov", "avi", "m4v", "flv", "ts", "mts", "m2ts", "mpg", "mpeg", "ogv", "wmv",
                                    "mp3", "m4a", "flac", "wav", "ogg", "opus", "aac"]

    static let temporaryExtensions: Set<String> = ["part", "crdownload", "download", "tmp", "temp", "ytdl", "partial", "aria2",
                                                   "opdownload", "filepart", "!ut", "bc!", "unfinished", "swp"]

    /// Names that are yt-dlp / browser leftovers: `x.mp4.part`, `x.f137.mp4`, `x.temp.mp4`, `.com.google.Chrome.abc`.
    static func isTemporary(name: String) -> Bool {
        let lower = name.lowercased()
        let ext = (lower as NSString).pathExtension
        if temporaryExtensions.contains(ext) { return true }
        if lower.contains(".part-") || lower.hasSuffix(".part") { return true }
        if lower.range(of: #"\.f[0-9]+(-[0-9]+)?\.[a-z0-9]+$"#, options: .regularExpression) != nil { return true }   // yt-dlp stream pieces
        if lower.range(of: #"\.temp\.[a-z0-9]+$"#, options: .regularExpression) != nil { return true }
        if lower.hasPrefix(".com.google.chrome.") || lower.hasPrefix(".~") { return true }
        return false
    }

    static func isHiddenOrSystem(name: String) -> Bool {
        name.hasPrefix(".") || name.hasPrefix("._") || name == "Thumbs.db" || name == "desktop.ini" || name == "Icon\r"
    }

    static func glob(_ pattern: String, matches text: String) -> Bool {
        fnmatch(pattern, text, FNM_CASEFOLD) == 0
    }

    /// Why a file would be skipped, or nil when it should be sent. `relativePath` is relative to the chosen folder.
    func skipReason(name: String, relativePath: String, size: Int64) -> VaultSkipReason? {
        if ignoreHidden && Self.isHiddenOrSystem(name: name) { return .hidden }
        if Self.isTemporary(name: name) { return .temporary }
        let ext = (name as NSString).pathExtension.lowercased()
        if !extensions.isEmpty && !extensions.map({ $0.lowercased() }).contains(ext) { return .extensionNotIncluded }
        for p in excludePatterns where !p.isEmpty {
            if Self.glob(p, matches: name) || Self.glob(p, matches: relativePath) { return .excluded }
        }
        if size < minSizeBytes { return .tooSmall }
        return nil
    }

    /// Hidden directory components also hide what is inside.
    func hidesDirectory(named name: String) -> Bool { ignoreHidden && name.hasPrefix(".") }
}

struct VaultCandidate: Equatable, Sendable {
    var path: String
    var size: Int64
    var mtimeMs: Int64
    var name: String { (path as NSString).lastPathComponent }
}

struct VaultScanResult: Sendable {
    var candidates: [VaultCandidate] = []
    var skipped: [VaultSkipReason: Int] = [:]
    var totalBytes: Int64 { candidates.reduce(0) { $0 + $1.size } }
    var skippedCount: Int { skipped.values.reduce(0, +) }
    mutating func skip(_ r: VaultSkipReason) { skipped[r, default: 0] += 1 }
}

enum VaultScanner {
    /// Walk the chosen files and folders. Never follows symlinks and never leaves the chosen roots.
    /// `alreadySynced` is asked for each candidate (path, size, mtime) to fill the "skip" count of a dry-run.
    static func scan(roots: [URL], filter: VaultFilter, alreadySynced: (String, Int64, Int64) -> Bool = { _, _, _ in false },
                     isCancelled: () -> Bool = { false }, onProgress: ((Int) -> Void)? = nil) -> VaultScanResult {
        var result = VaultScanResult()
        let fm = FileManager.default
        var seen = Set<String>()
        var visited = 0

        func consider(_ url: URL, root: URL, isRoot: Bool) {
            let name = url.lastPathComponent
            var rel = url.path
            let rootPath = root.path
            if rel.hasPrefix(rootPath + "/") { rel = String(rel.dropFirst(rootPath.count + 1)) } else { rel = name }
            guard let st = VaultFileStat.of(path: url.path) else { result.skip(.notRegular); return }
            if let reason = filter.skipReason(name: name, relativePath: rel, size: st.size) { result.skip(reason); return }
            guard fm.isReadableFile(atPath: url.path) else { result.skip(.unreadable); return }
            guard seen.insert(url.path).inserted else { return }
            if alreadySynced(url.path, st.size, st.mtimeMs) { result.skip(.alreadySynced); return }
            result.candidates.append(VaultCandidate(path: url.path, size: st.size, mtimeMs: st.mtimeMs))
        }

        for root in roots {
            if isCancelled() { break }
            var isDir: ObjCBool = false
            let values = try? root.resourceValues(forKeys: [.isSymbolicLinkKey])
            if values?.isSymbolicLink == true { result.skip(.symlink); continue }
            guard fm.fileExists(atPath: root.path, isDirectory: &isDir) else { result.skip(.unreadable); continue }
            if !isDir.boolValue { consider(root, root: root.deletingLastPathComponent(), isRoot: true); continue }

            guard let walker = fm.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey],
                                             options: [.skipsPackageDescendants], errorHandler: { _, _ in result.skip(.unreadable); return true }) else { continue }
            let resolvedRoot = root.resolvingSymlinksInPath().path
            for case let url as URL in walker {
                if isCancelled() { break }
                visited += 1
                if visited % 500 == 0 { onProgress?(visited) }
                let v = try? url.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey])
                if v?.isSymbolicLink == true { result.skip(.symlink); walker.skipDescendants(); continue }
                if v?.isDirectory == true {
                    if filter.hidesDirectory(named: url.lastPathComponent) { walker.skipDescendants() }
                    continue
                }
                guard v?.isRegularFile == true else { result.skip(.notRegular); continue }
                // Belt and braces: the real path must still be inside the chosen folder.
                guard url.resolvingSymlinksInPath().path.hasPrefix(resolvedRoot + "/") else { result.skip(.symlink); continue }
                consider(url, root: root, isRoot: false)
            }
        }
        onProgress?(visited)
        return result
    }
}
