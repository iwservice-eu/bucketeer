import Foundation

/// The SSH tunnel of one account: an ordered chain of hops (ProxyJump). Traffic to the S3 endpoint
/// leaves through the last hop. Secrets (passwords, passphrases) are not part of this model; they
/// come from an `SSHCredentialSource` (the app backs it with the Keychain).
public struct SSHTunnelConfiguration: Codable, Sendable, Equatable {
    public var hops: [SSHHop]

    public init(hops: [SSHHop]) {
        self.hops = hops
    }

    /// `This Mac → bastion.example.com → gw.internal → minio.internal:9000`
    public func routeDescription(endpointHost: String?, endpointPort: Int?) -> String {
        var parts = ["This Mac"] + hops.map(\.displayName)
        if let endpointHost {
            parts.append(endpointPort.map { "\(endpointHost):\($0)" } ?? endpointHost)
        }
        return parts.joined(separator: " → ")
    }

    public func validate() throws(SSHTunnelError) {
        guard !hops.isEmpty else { throw .invalidConfiguration("Add at least one SSH host.") }
        for (index, hop) in hops.enumerated() {
            if hop.host.trimmingCharacters(in: .whitespaces).isEmpty {
                throw .invalidConfiguration("SSH host \(index + 1) has no address.")
            }
            if hop.username.trimmingCharacters(in: .whitespaces).isEmpty {
                throw .invalidConfiguration("SSH host \(hop.host) has no user name.")
            }
            if !(1...65535).contains(hop.port) {
                throw .invalidConfiguration("SSH host \(hop.host) has an invalid port \(hop.port).")
            }
        }
    }
}

/// One SSH server in the chain.
public struct SSHHop: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var host: String
    public var port: Int
    public var username: String
    public var authentication: SSHAuthenticationMethod
    /// The host key trusted on first use for this account and hop (nil = ask on first connection).
    public var trustedHostKey: SSHTrustedHostKey?

    public init(id: UUID = UUID(), host: String, port: Int = 22, username: String,
                authentication: SSHAuthenticationMethod, trustedHostKey: SSHTrustedHostKey? = nil) {
        self.id = id
        self.host = host
        self.port = port
        self.username = username
        self.authentication = authentication
        self.trustedHostKey = trustedHostKey
    }

    /// `host` or `host:port` when the port isn't 22.
    public var displayName: String { port == 22 ? host : "\(host):\(port)" }
}

/// How a hop authenticates the user.
public enum SSHAuthenticationMethod: Codable, Sendable, Equatable {
    /// Password from the credential source (Keychain).
    case password
    /// Private key file. `bookmark` is an optional security-scoped bookmark the app resolves (9.8);
    /// the passphrase, if any, comes from the credential source.
    case privateKey(path: String, bookmark: Data? = nil)
    /// An SSH agent. `keyFingerprint` (`SHA256:…`) restricts the offer to one key (nil = any).
    case agent(SSHAgentSocket, keyFingerprint: String? = nil)

    public var kind: Kind {
        switch self {
        case .password: return .password
        case .privateKey: return .privateKey
        case .agent: return .agent
        }
    }

    public enum Kind: String, Sendable, Codable {
        case password, privateKey, agent
    }
}

/// Where the SSH agent's unix socket lives.
public enum SSHAgentSocket: Codable, Sendable, Equatable, Hashable {
    /// The socket in `SSH_AUTH_SOCK`.
    case system
    /// 1Password's agent: `~/Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock`.
    case onePassword
    /// Any other socket path.
    case custom(path: String)

    public static let onePasswordRelativePath = "Library/Group Containers/2BUA8C4S2C.com.1password/t/agent.sock"

    /// Resolves the socket path. Uses the real home directory (not the sandbox container).
    public func resolvedPath(environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        switch self {
        case .system:
            guard let path = environment["SSH_AUTH_SOCK"], !path.isEmpty else { return nil }
            return path
        case .onePassword:
            return (Self.realHomeDirectory() as NSString).appendingPathComponent(Self.onePasswordRelativePath)
        case .custom(let path):
            return (path as NSString).expandingTildeInPath
        }
    }

    /// The user's home directory from the password database; `NSHomeDirectory()` points into the
    /// sandbox container in a sandboxed app.
    public static func realHomeDirectory() -> String {
        if let entry = getpwuid(getuid()), let dir = entry.pointee.pw_dir {
            return String(cString: dir)
        }
        return NSHomeDirectory()
    }
}

/// A host key the user decided to trust for one account and hop.
public struct SSHTrustedHostKey: Codable, Sendable, Equatable, Hashable {
    /// Wire name, e.g. `ssh-ed25519`.
    public var algorithm: String
    /// `SHA256:<base64 without padding>`, as printed by OpenSSH.
    public var fingerprintSHA256: String
    public var trustedAt: Date

    public init(algorithm: String, fingerprintSHA256: String, trustedAt: Date = Date()) {
        self.algorithm = algorithm
        self.fingerprintSHA256 = fingerprintSHA256
        self.trustedAt = trustedAt
    }

    public init(_ info: SSHHostKeyInfo, trustedAt: Date = Date()) {
        self.init(algorithm: info.algorithm, fingerprintSHA256: info.fingerprintSHA256, trustedAt: trustedAt)
    }
}

/// Timeouts and retry policy.
public struct SSHTunnelOptions: Sendable, Equatable {
    /// TCP connect timeout for the first hop.
    public var connectTimeout: TimeInterval = 15
    /// Time allowed for key exchange + authentication of one hop (excluding time spent waiting for the user).
    public var handshakeTimeout: TimeInterval = 30
    /// Delays between automatic reconnect attempts (sum ≈ 2 minutes, UX spec 9.7).
    public var reconnectDelays: [TimeInterval] = [1, 2, 5, 15, 30, 30, 30]
    /// How long a SOCKS CONNECT waits for a tunnel that is (re)connecting.
    public var channelWaitTimeout: TimeInterval = 30
    /// TCP keepalive: idle seconds before probing, probe interval, probe count.
    public var keepAliveIdle: Int = 30
    public var keepAliveInterval: Int = 10
    public var keepAliveCount: Int = 3

    public init() {}
}
