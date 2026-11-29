import Foundation
import CryptoKit
import Security

struct VaultResponse: Sendable {
    let status: Int
    /// Header names in lower case.
    let headers: [String: String]
    let body: Data

    var json: [String: Any]? { (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] }
    var errorCode: String { ((json?["error"] as? [String: Any])?["code"] as? String) ?? "" }
    var errorMessage: String { ((json?["error"] as? [String: Any])?["message"] as? String) ?? "" }

    var asError: VaultError {
        VaultError.from(status: status, code: errorCode, message: errorMessage, headers: headers)
    }
}

/// Remembers the certificate a TLS handshake was refused for, so the caller can show its fingerprint.
final class CertificateProbe: @unchecked Sendable {
    enum Failure: Equatable { case mismatch(seen: String), untrusted(fingerprint: String) }
    private let lock = NSLock()
    private var failure: Failure?
    func record(_ f: Failure) { lock.lock(); failure = f; lock.unlock() }
    func take() -> Failure? { lock.lock(); defer { lock.unlock() }; let f = failure; failure = nil; return f }
}

/// TLS handling for the vault connection: a pinned fingerprint replaces CA validation (for self-signed
/// servers); without a pin the system trust store decides. Never a blanket "accept anything".
final class VaultTLSDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let pin: @Sendable () -> String?
    let probe: CertificateProbe
    init(pin: @escaping @Sendable () -> String?, probe: CertificateProbe) { self.pin = pin; self.probe = probe }

    static func leafFingerprint(of trust: SecTrust) -> String? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return nil }
        let der = SecCertificateCopyData(leaf) as Data
        return SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        let seen = Self.leafFingerprint(of: trust) ?? "unknown"
        if let pinned = pin().flatMap(VaultAddress.normalizedFingerprint) {
            if seen == pinned {
                completionHandler(.useCredential, URLCredential(trust: trust))
            } else {
                probe.record(.mismatch(seen: VaultAddress.displayFingerprint(seen)))
                completionHandler(.cancelAuthenticationChallenge, nil)
            }
            return
        }
        var error: CFError?
        if SecTrustEvaluateWithError(trust, &error) {
            completionHandler(.performDefaultHandling, nil)
        } else {
            probe.record(.untrusted(fingerprint: VaultAddress.displayFingerprint(seen)))
            completionHandler(.cancelAuthenticationChallenge, nil)
        }
    }
}

/// One HTTP exchange with the server. Owns its own URLSession: no cookies, no cache, nothing shared with the
/// in-app browser.
final class VaultClient: @unchecked Sendable {
    let baseURL: @Sendable () throws -> URL
    private let urlSession: URLSession
    let probe: CertificateProbe

    init(baseURL: @escaping @Sendable () throws -> URL, pin: @escaping @Sendable () -> String? = { nil },
         configuration: URLSessionConfiguration? = nil) {
        let probe = CertificateProbe()
        self.probe = probe
        self.baseURL = baseURL
        let config = configuration ?? URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.timeoutIntervalForRequest = 60
        config.waitsForConnectivity = false
        config.httpMaximumConnectionsPerHost = 4
        urlSession = URLSession(configuration: config, delegate: VaultTLSDelegate(pin: pin, probe: probe), delegateQueue: nil)
    }

    func send(_ method: String, _ path: String, headers: [String: String] = [:], body: Data? = nil,
              timeout: TimeInterval? = nil) async throws -> VaultResponse {
        let base = try baseURL()
        guard let url = URL(string: path, relativeTo: base)?.absoluteURL else {
            throw VaultError.invalidAddress("The address is not valid.")
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        if let timeout { req.timeoutInterval = timeout }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        do {
            let (data, resp): (Data, URLResponse)
            if let body { (data, resp) = try await urlSession.upload(for: req, from: body) }
            else { (data, resp) = try await urlSession.data(for: req) }
            guard let http = resp as? HTTPURLResponse else { throw VaultError.offline("no HTTP response") }
            var h: [String: String] = [:]
            for (k, v) in http.allHeaderFields { h[String(describing: k).lowercased()] = String(describing: v) }
            return VaultResponse(status: http.statusCode, headers: h, body: data)
        } catch let e as VaultError {
            throw e
        } catch is CancellationError {
            throw VaultError.cancelled
        } catch let e as URLError {
            throw map(e)
        } catch {
            throw VaultError.offline(error.localizedDescription)
        }
    }

    private func map(_ e: URLError) -> VaultError {
        if let f = probe.take() {
            switch f {
            case .mismatch(let seen): return .certificateMismatch(seen: seen)
            case .untrusted(let fp): return .untrustedCertificate(fingerprint: fp)
            }
        }
        switch e.code {
        case .cancelled: return .cancelled
        case .cannotConnectToHost: return .offline("connection refused")
        case .timedOut: return .offline("timed out")
        case .networkConnectionLost: return .offline("connection lost")
        case .notConnectedToInternet: return .offline("no network")
        case .cannotFindHost, .dnsLookupFailed: return .offline("host not found")
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
             .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected:
            return .untrustedCertificate(fingerprint: "unknown")
        default: return .offline(e.localizedDescription)
        }
    }

    func invalidate() { urlSession.invalidateAndCancel() }
}
