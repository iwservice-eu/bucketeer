import BucketeerCore
import CryptoKit
import Foundation
import Security

/// A server certificate the system doesn't trust, captured for the “Trust for This Account” sheet.
public struct UntrustedCertificate: Sendable, Equatable {
    public var host: String
    public var summary: String
    /// SHA-256 of the DER-encoded leaf certificate, lowercase hex.
    public var sha256: String

    public init(host: String, summary: String, sha256: String) {
        self.host = host
        self.summary = summary
        self.sha256 = sha256
    }

    /// `3A:9F:0C:…` style for display.
    public var formattedFingerprint: String {
        stride(from: 0, to: sha256.count, by: 2).map { index -> String in
            let start = sha256.index(sha256.startIndex, offsetBy: index)
            return sha256[start..<sha256.index(start, offsetBy: 2)].uppercased()
        }.joined(separator: ":")
    }
}

public enum TLSTrust {
    static func leafFingerprint(_ trust: SecTrust) -> (sha256: String, summary: String)? {
        guard let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first else { return nil }
        let der = SecCertificateCopyData(leaf) as Data
        let hash = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        let summary = SecCertificateCopySubjectSummary(leaf) as String? ?? "Unknown"
        return (hash, summary)
    }
}

/// URLSession delegate that accepts a pinned self-signed certificate and reports unknown ones.
///
/// System trust is always tried first; the pin is only consulted when the system rejects the certificate,
/// and it must match the exact leaf certificate (not a whole CA).
public final class PinnedTrustDelegate: NSObject, URLSessionDelegate, @unchecked Sendable {
    private let pinnedSHA256: String?
    private let lock = NSLock()
    private var _lastUntrusted: UntrustedCertificate?

    public init(pinnedSHA256: String?) {
        self.pinnedSHA256 = pinnedSHA256?.lowercased()
    }

    /// The most recent certificate that failed both system trust and the pin.
    public var lastUntrusted: UntrustedCertificate? { lock.withLock { _lastUntrusted } }

    public func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                           completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust else {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        if SecTrustEvaluateWithError(trust, nil) {
            completionHandler(.performDefaultHandling, nil)
            return
        }
        guard let leaf = TLSTrust.leafFingerprint(trust) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        if let pinnedSHA256, leaf.sha256 == pinnedSHA256 {
            completionHandler(.useCredential, URLCredential(trust: trust))
            return
        }
        lock.withLock {
            _lastUntrusted = UntrustedCertificate(host: challenge.protectionSpace.host, summary: leaf.summary, sha256: leaf.sha256)
        }
        completionHandler(.cancelAuthenticationChallenge, nil)
    }
}

/// Builds the transport for an account: TLS pinning, plus the SSH tunnel's SOCKS proxy when given.
public enum AccountTransportFactory {
    public static func make(for account: Account) -> (transport: URLSessionTransport, trust: PinnedTrustDelegate) {
        let made = makeSession(for: account, socksPort: nil)
        return (made.transport, made.trust)
    }

    /// Everything a caller needs: the transport for `S3Client`, plus the configuration and delegate for
    /// sessions of its own (the transfer engine streams through separate `URLSession`s).
    public static func makeSession(for account: Account, socksPort: Int?) -> AccountSessionParts {
        let configuration = AccountSessionFactory.configuration(socksPort: socksPort)
        let delegate = PinnedTrustDelegate(pinnedSHA256: account.trustedCertificateSHA256)
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        return AccountSessionParts(transport: URLSessionTransport(session: session), trust: delegate,
                                   configuration: configuration)
    }
}

/// Transport + trust delegate + configuration of one account.
public struct AccountSessionParts: @unchecked Sendable {
    public var transport: URLSessionTransport
    public var trust: PinnedTrustDelegate
    /// A copy is safe to hand to other sessions (SOCKS proxy included when tunneled).
    public var configuration: URLSessionConfiguration

    public init(transport: URLSessionTransport, trust: PinnedTrustDelegate, configuration: URLSessionConfiguration) {
        self.transport = transport
        self.trust = trust
        self.configuration = configuration
    }
}
