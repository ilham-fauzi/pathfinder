import Foundation

enum VaultConnectionMode: String, CaseIterable, Identifiable, Codable {
    /// Plain HTTP to 127.0.0.1 through an SSH port forward (the SSH connection is the encryption).
    case sshTunnel
    /// HTTPS straight to the server, with a pinned certificate fingerprint for self-signed servers.
    case https
    var id: String { rawValue }
    var title: String { self == .sshTunnel ? "Through an SSH tunnel" : "Directly over HTTPS" }
}

/// Validation of the server address. Plain HTTP is only ever allowed to this Mac itself (the end of the
/// SSH tunnel); anything else must be HTTPS.
enum VaultAddress {
    static func isLoopback(_ host: String) -> Bool {
        let h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if h == "localhost" || h == "::1" { return true }
        let parts = h.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let first = Int(parts[0]), parts.compactMap({ Int($0) }).allSatisfy({ $0 <= 255 }) else { return false }
        return first == 127
    }

    /// Check what the person typed and return the base URL (no trailing path).
    static func validate(_ text: String) throws -> URL {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { throw VaultError.invalidAddress("Enter the server address, for example https://vault.example.lan:8443.") }
        guard let comps = URLComponents(string: raw), let scheme = comps.scheme?.lowercased(),
              let host = comps.host, !host.isEmpty else {
            throw VaultError.invalidAddress("The address is not valid. Use the form https://host:port.")
        }
        guard scheme == "https" || scheme == "http" else {
            throw VaultError.invalidAddress("Only https:// addresses are supported (http:// only for 127.0.0.1).")
        }
        if comps.user != nil || comps.password != nil {
            throw VaultError.invalidAddress("Do not put a user name or password in the address.")
        }
        if comps.query != nil || comps.fragment != nil || !(comps.path.isEmpty || comps.path == "/") {
            throw VaultError.invalidAddress("Use only the address and port, without a path.")
        }
        if let port = comps.port, !(1...65535).contains(port) {
            throw VaultError.invalidAddress("The port must be between 1 and 65535.")
        }
        if scheme == "http", !isLoopback(host) {
            throw VaultError.invalidAddress("Plain http:// to another machine would send your token and videos unencrypted. Use https://, or an SSH tunnel.")
        }
        var out = URLComponents()
        out.scheme = scheme
        out.host = host
        out.port = comps.port
        guard let url = out.url else { throw VaultError.invalidAddress("The address is not valid.") }
        return url
    }

    /// The end of an SSH tunnel on this Mac.
    static func tunnelURL(localPort: Int) -> URL {
        URL(string: "http://127.0.0.1:\(localPort)")!
    }

    /// Normalise "AA:bb:.." / "aabb.." into lower-case hex without separators; nil when it is not a SHA-256.
    static func normalizedFingerprint(_ text: String) -> String? {
        let candidate = text.lowercased().replacingOccurrences(of: "sha256:", with: "").filter { $0.isHexDigit }
        return candidate.count == 64 ? candidate : nil
    }

    /// "AA:BB:..." for display.
    static func displayFingerprint(_ hex: String) -> String {
        stride(from: 0, to: hex.count, by: 2).map { i -> String in
            let s = hex.index(hex.startIndex, offsetBy: i)
            return String(hex[s..<hex.index(s, offsetBy: 2)]).uppercased()
        }.joined(separator: ":")
    }
}
