import BucketeerCore
import BucketeerSSH
import Foundation

/// Account presets. The kind only sets defaults — every account speaks the same S3 protocol.
public enum AccountKind: String, Codable, Sendable, CaseIterable {
    case amazonS3
    case minio
    case otherS3Compatible

    public var defaultRegion: String { "us-east-1" }

    public var defaultAddressingStyle: AddressingStyle {
        switch self {
        case .amazonS3: .automatic
        case .minio: .path
        case .otherS3Compatible: .automatic
        }
    }
}

/// Where an account's keys come from.
public enum AccountCredentialSource: Codable, Sendable, Equatable {
    /// Access key ID stored in the account; the secret lives in the Keychain.
    case keychain(accessKeyID: String)
    /// Linked to a profile in `~/.aws` (keys are never copied).
    case awsProfile(name: String)
}

/// A configured S3 account.
public struct Account: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var name: String
    public var kind: AccountKind
    /// nil = the AWS regional endpoint for `region`.
    public var endpointURL: URL?
    public var region: String
    public var addressingStyle: AddressingStyle
    /// Explicit consent for unencrypted HTTP (required for any `http://` endpoint).
    public var allowsInsecureHTTP: Bool
    /// SHA-256 of a self-signed leaf certificate the user chose to trust (hex, lowercase).
    public var trustedCertificateSHA256: String?
    public var credentials: AccountCredentialSource
    /// For keys that can't call ListBuckets.
    public var defaultBucket: String?
    /// Route all traffic through an SSH tunnel (jump hosts). nil = direct connection.
    /// Secrets (SSH passwords, key passphrases) are in the Keychain, keyed by account + hop ID.
    public var sshTunnel: SSHTunnelConfiguration?

    public init(id: UUID = UUID(), name: String, kind: AccountKind, endpointURL: URL? = nil,
                region: String? = nil, addressingStyle: AddressingStyle? = nil,
                allowsInsecureHTTP: Bool = false, trustedCertificateSHA256: String? = nil,
                credentials: AccountCredentialSource, defaultBucket: String? = nil,
                sshTunnel: SSHTunnelConfiguration? = nil) {
        self.id = id
        self.name = name
        self.kind = kind
        self.endpointURL = endpointURL
        self.region = region ?? kind.defaultRegion
        self.addressingStyle = addressingStyle ?? kind.defaultAddressingStyle
        self.allowsInsecureHTTP = allowsInsecureHTTP
        self.trustedCertificateSHA256 = trustedCertificateSHA256
        self.credentials = credentials
        self.defaultBucket = defaultBucket
        self.sshTunnel = sshTunnel
    }

    /// The tunnel, if one is configured and has at least one hop.
    public var activeSSHTunnel: SSHTunnelConfiguration? {
        guard let sshTunnel, !sshTunnel.hops.isEmpty else { return nil }
        return sshTunnel
    }

    /// How the endpoint's traffic is protected, taking the tunnel into account
    /// (`Encrypted by SSH up to “bastion”, unencrypted from there to the endpoint.`).
    public var routeSecurity: RouteSecurity {
        let security = connectionSecurity
        if let tunnel = activeSSHTunnel, case .insecure = security, let last = tunnel.hops.last {
            return .sshThenUnencrypted(lastHop: last.host)
        }
        return .direct(security)
    }

    public var endpoint: S3Endpoint {
        guard let endpointURL else {
            var aws = S3Endpoint.aws(region: region)
            aws.addressingStyle = addressingStyle
            return aws
        }
        return S3Endpoint(baseURL: endpointURL, region: region, addressingStyle: addressingStyle)
    }

    public var connectionSecurity: ConnectionSecurity {
        ConnectionSecurity.classify(endpoint.baseURL)
    }

    /// Problems that prevent saving the account.
    public func validate() -> [AccountValidationError] {
        var errors: [AccountValidationError] = []
        if name.trimmingCharacters(in: .whitespaces).isEmpty { errors.append(.missingName) }
        if let url = endpointURL {
            let scheme = url.scheme?.lowercased()
            if scheme != "http" && scheme != "https" || url.host == nil { errors.append(.invalidEndpoint) }
        } else if kind != .amazonS3 {
            errors.append(.invalidEndpoint)
        }
        // Through a tunnel the note is neutral and no consent is needed (UX spec 9.4).
        if case .insecure = connectionSecurity, !allowsInsecureHTTP, activeSSHTunnel == nil {
            errors.append(.insecureHTTPNeedsConsent)
        }
        if region.isEmpty { errors.append(.missingRegion) }
        if let tunnel = activeSSHTunnel {
            do { try tunnel.validate() } catch { errors.append(.invalidSSHTunnel(error.errorDescription ?? "\(error)")) }
        }
        return errors
    }
}

/// Connection security including the SSH tunnel (UX spec 9.4).
public enum RouteSecurity: Sendable, Equatable {
    case direct(ConnectionSecurity)
    /// HTTP endpoint behind a tunnel: encrypted up to the last SSH host, plain from there.
    case sshThenUnencrypted(lastHop: String)
}

public enum AccountValidationError: Error, Sendable, Equatable {
    case missingName
    case invalidEndpoint
    case missingRegion
    case insecureHTTPNeedsConsent
    case invalidSSHTunnel(String)
}

/// How an endpoint's traffic is protected; drives the warning UI.
public enum ConnectionSecurity: Sendable, Equatable {
    case encrypted
    case insecure(HostScope)

    public enum HostScope: Sendable, Equatable {
        /// localhost — consent is pre-ticked, neutral note.
        case loopback
        /// LAN / private address — neutral note, consent must be ticked manually.
        case privateNetwork
        /// Anywhere else — orange warning, consent must be ticked manually.
        case remote
    }

    public static func classify(_ url: URL) -> ConnectionSecurity {
        guard url.scheme?.lowercased() == "http" else { return .encrypted }
        return .insecure(HostClassifier.scope(of: url.host ?? ""))
    }

    /// Whether the consent checkbox starts ticked.
    public var consentPreTicked: Bool { self == .insecure(.loopback) }
}

enum HostClassifier {
    static func scope(of rawHost: String) -> ConnectionSecurity.HostScope {
        let host = rawHost.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if host == "localhost" || host.hasSuffix(".localhost") || host == "::1" { return .loopback }

        if let octets = ipv4(host) {
            switch (octets[0], octets[1]) {
            case (127, _): return .loopback
            case (10, _), (192, 168), (169, 254): return .privateNetwork
            case (172, 16...31): return .privateNetwork
            case (100, 64...127): return .privateNetwork // carrier-grade NAT / Tailscale
            default: return .remote
            }
        }
        if host.contains(":") { // IPv6
            if host.hasPrefix("fc") || host.hasPrefix("fd") || host.hasPrefix("fe80") { return .privateNetwork }
            return .remote
        }
        if !host.contains(".") { return .privateNetwork } // single-label name, e.g. `nas`
        for suffix in [".local", ".lan", ".internal", ".home.arpa", ".intranet", ".corp"] where host.hasSuffix(suffix) {
            return .privateNetwork
        }
        return .remote
    }

    private static func ipv4(_ host: String) -> [Int]? {
        let parts = host.split(separator: ".")
        guard parts.count == 4 else { return nil }
        let octets = parts.compactMap { Int($0) }
        guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else { return nil }
        return octets
    }
}
