import BucketeerCore
import CFNetwork
import Foundation

/// Routes `URLSession` traffic through a tunnel's local SOCKS5 listener.
///
/// CFNetwork sends the request's host name to the SOCKS server (address type DOMAINNAME), so DNS is
/// resolved by the last SSH host, while TLS (SNI and certificate validation) still uses the original
/// S3 host name from the URL.
public enum SSHTunnelProxy {
    public static let proxyHost = "127.0.0.1"

    /// The `connectionProxyDictionary` for a SOCKS port. HTTP(S) proxies are disabled explicitly so
    /// system proxy settings don't bypass the tunnel.
    public static func proxyDictionary(socksPort: Int) -> [AnyHashable: Any] {
        [
            kCFNetworkProxiesSOCKSEnable as String: 1,
            kCFNetworkProxiesSOCKSProxy as String: proxyHost,
            kCFNetworkProxiesSOCKSPort as String: socksPort,
            kCFNetworkProxiesHTTPEnable as String: 0,
            kCFNetworkProxiesHTTPSEnable as String: 0,
            kCFNetworkProxiesProxyAutoConfigEnable as String: 0,
            kCFNetworkProxiesProxyAutoDiscoveryEnable as String: 0,
            kCFNetworkProxiesExceptionsList as String: [String](),
            kCFNetworkProxiesExcludeSimpleHostnames as String: 0,
        ]
    }

    /// Applies the SOCKS proxy to an existing configuration.
    public static func apply(to configuration: URLSessionConfiguration, socksPort: Int) {
        configuration.connectionProxyDictionary = proxyDictionary(socksPort: socksPort)
    }

    /// A copy of `base` routed through the SOCKS port.
    public static func configuration(socksPort: Int, base: URLSessionConfiguration = .ephemeral) -> URLSessionConfiguration {
        let configuration = base.copy() as! URLSessionConfiguration
        apply(to: configuration, socksPort: socksPort)
        return configuration
    }

    /// A BucketeerCore transport routed through the SOCKS port.
    public static func transport(socksPort: Int, base: URLSessionConfiguration = .ephemeral,
                                 delegate: (any URLSessionDelegate)? = nil) -> URLSessionTransport {
        let session = URLSession(configuration: configuration(socksPort: socksPort, base: base), delegate: delegate, delegateQueue: nil)
        return URLSessionTransport(session: session)
    }
}

extension SSHTunnel {
    /// A transport for `S3Client` routed through this tunnel (nil until started).
    public func makeTransport(base: URLSessionConfiguration = .ephemeral,
                              delegate: (any URLSessionDelegate)? = nil) -> URLSessionTransport? {
        guard let port = socksPort else { return nil }
        return SSHTunnelProxy.transport(socksPort: port, base: base, delegate: delegate)
    }
}

/// One line of Test Connection (`SSH 1: connected to bastion.example.com as deploy`).
public struct SSHConnectionStage: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable {
        case succeeded(SSHHopSummary)
        case failed(SSHTunnelError)
        case notTested
    }

    /// `SSH` for a single hop, `SSH 1`, `SSH 2`… for a chain.
    public var label: String
    public var hopIndex: Int
    public var host: String
    public var username: String
    public var outcome: Outcome

    public var message: String {
        switch outcome {
        case .succeeded(let summary): return summary.message
        case .failed(let error): return error.errorDescription ?? String(describing: error)
        case .notTested: return "not tested"
        }
    }
}

/// Runs the SSH stages of Test Connection hop by hop. On success the returned tunnel is running so the
/// caller can run the S3 stage through it (`tunnel.makeTransport()`), then must `stop()` it.
public enum SSHConnectionTest {
    public static func run(configuration: SSHTunnelConfiguration, credentials: any SSHCredentialSource,
                           hostKeyTrust: any SSHHostKeyTrustDelegate,
                           options: SSHTunnelOptions = SSHTunnelOptions()) async -> (stages: [SSHConnectionStage], tunnel: SSHTunnel?) {
        let hops = configuration.hops
        func label(_ index: Int) -> String { hops.count == 1 ? "SSH" : "SSH \(index + 1)" }
        let collected = LockedBox<[Int: SSHConnectionStage.Outcome]>([:])
        let tunnel = SSHTunnel(configuration: configuration, credentials: credentials, hostKeyTrust: hostKeyTrust, options: options)
        var startError: SSHTunnelError?
        do {
            try await tunnel.start { event in
                switch event {
                case .connecting: break
                case .connected(let summary): collected.value[summary.hopIndex] = .succeeded(summary)
                case .failed(let index, _, let error): collected.value[index] = .failed(error)
                }
            }
        } catch {
            startError = error
        }
        let outcomes = collected.value
        var stages = hops.enumerated().map { index, hop in
            SSHConnectionStage(label: label(index), hopIndex: index, host: hop.host, username: hop.username,
                               outcome: outcomes[index] ?? .notTested)
        }
        if let startError, !stages.contains(where: { if case .failed = $0.outcome { return true } else { return false } }) {
            // Failed before any hop (configuration / local listener): report on the first hop.
            if !stages.isEmpty { stages[0].outcome = .failed(startError) }
        }
        if startError != nil {
            await tunnel.stop()
            return (stages, nil)
        }
        return (stages, tunnel)
    }
}
