import Foundation

/// A user-presentable tunnel failure. `errorDescription` follows the wording of UX spec 9.7;
/// `technicalDetails` is what `Show Details` displays.
public enum SSHTunnelError: Error, Sendable, Equatable, LocalizedError {
    public enum UnreachableReason: Sendable, Equatable {
        case timedOut
        case refused
        case cannotResolve
        case networkUnreachable
        case other(String)
    }

    /// TCP connection to the first hop failed.
    case hostUnreachable(host: String, port: Int, reason: UnreachableReason)
    /// The connection dropped during the handshake or while in use.
    case connectionClosed(host: String, details: String)
    /// The handshake didn't finish in time.
    case handshakeTimedOut(host: String)
    /// The server rejected the password / key / agent keys for the user.
    case authenticationRejected(host: String, username: String, method: SSHAuthenticationMethod.Kind, keyCount: Int?)
    /// The server doesn't accept this kind of sign-in at all (e.g. password authentication disabled).
    case authenticationMethodNotAccepted(host: String, username: String, method: SSHAuthenticationMethod.Kind)
    /// The server asks for keyboard-interactive / a verification code (2FA), not supported yet.
    case verificationCodeRequired(host: String)
    /// No password stored and none supplied.
    case passwordMissing(host: String, username: String)
    /// The key passphrase is wrong (or missing for an encrypted key).
    case wrongPassphrase(keyFile: String)
    case passphraseRequired(keyFile: String)
    /// The key type can't be used (DSA, FIDO).
    case unsupportedKeyType(keyFile: String, algorithm: SSHKeyAlgorithm)
    /// The key file can't be read (missing, no sandbox access, …).
    case keyFileUnreadable(path: String, details: String)
    /// The key file is not a usable private key.
    case invalidKeyFile(path: String, details: String)
    /// The agent socket isn't configured, doesn't exist or doesn't answer.
    case agentUnavailable(socketPath: String?, details: String)
    /// The agent has no keys (e.g. 1Password locked).
    case agentHasNoKeys(socketPath: String)
    /// The agent only holds key types Bucketeer can't use, or the chosen key is not there.
    case agentNoUsableKeys(socketPath: String, details: String)
    /// The agent didn't sign the authentication request (declined in 1Password, agent locked meanwhile, …).
    case agentSigningFailed(socketPath: String, details: String)
    /// The host key differs from the trusted one. Never retried automatically.
    case hostKeyChanged(host: String, port: Int, expected: SSHTrustedHostKey, received: SSHHostKeyInfo)
    /// The user declined to trust a new host key (cancelled sheet).
    case hostKeyNotTrusted(host: String)
    /// `via` refused to open a direct-tcpip channel to `target:port`.
    case forwardingRefused(via: String, target: String, port: Int, reason: String)
    /// Invalid configuration (missing host, user…).
    case invalidConfiguration(String)
    /// The tunnel was stopped.
    case stopped
    /// Anything else from the SSH layer.
    case protocolError(host: String, details: String)

    public var errorDescription: String? {
        switch self {
        case .hostUnreachable(let host, let port, let reason):
            switch reason {
            case .timedOut: return "can’t reach \(host):\(port) (timed out)"
            case .refused: return "\(host):\(port) refused the connection"
            case .cannotResolve: return "can’t resolve \(host)"
            case .networkUnreachable: return "can’t reach \(host):\(port) (network unreachable)"
            case .other(let details): return "can’t reach \(host):\(port) (\(details))"
            }
        case .connectionClosed(let host, _):
            return "the connection to \(host) was closed"
        case .handshakeTimedOut(let host):
            return "\(host) didn’t finish the SSH handshake in time"
        case .authenticationRejected(let host, let username, let method, let keyCount):
            switch method {
            case .password: return "the server rejected the password for “\(username)”"
            case .privateKey: return "the server rejected the key for “\(username)”"
            case .agent:
                let count = keyCount ?? 0
                return "\(host) accepted none of the \(count) agent key\(count == 1 ? "" : "s") for “\(username)”"
            }
        case .authenticationMethodNotAccepted(let host, let username, let method):
            let what: String
            switch method {
            case .password: what = "password sign-in"
            case .privateKey: what = "key sign-in"
            case .agent: what = "key sign-in"
            }
            return "\(host) doesn’t accept \(what) for “\(username)”"
        case .verificationCodeRequired(let host):
            return "“\(host)” asks for a verification code, which isn’t supported yet"
        case .passwordMissing(_, let username):
            return "no password saved for “\(username)”"
        case .wrongPassphrase(let keyFile):
            return "wrong passphrase for \((keyFile as NSString).lastPathComponent)"
        case .passphraseRequired(let keyFile):
            return "\((keyFile as NSString).lastPathComponent) is protected by a passphrase"
        case .unsupportedKeyType(_, let algorithm):
            switch algorithm {
            case .rsa: return "this RSA key can’t be used, use an Ed25519, ECDSA or RSA key in OpenSSH format"
            case .dsa: return "DSA keys aren’t supported, use an Ed25519, ECDSA or RSA key"
            case .securityKeyEd25519, .securityKeyECDSA: return "hardware security keys (FIDO) aren’t supported yet, use an Ed25519, ECDSA or RSA key"
            default: return "\(algorithm.displayName) keys aren’t supported"
            }
        case .keyFileUnreadable(let path, _):
            return "can’t read key file \((path as NSString).abbreviatingWithTildeInPath)"
        case .invalidKeyFile(let path, let details):
            return "\((path as NSString).lastPathComponent) isn’t a usable private key: \(details)"
        case .agentUnavailable(let path, _):
            return path == nil ? "no SSH agent is configured (SSH_AUTH_SOCK is not set)" : "the SSH agent isn’t running"
        case .agentHasNoKeys(let path):
            if path.contains("1password") { return "the agent has no keys — is 1Password unlocked?" }
            return "the agent has no keys"
        case .agentNoUsableKeys(_, let details):
            return details
        case .agentSigningFailed(let path, _):
            if path.contains("1password") { return "1Password didn’t approve the SSH sign-in request" }
            return "the SSH agent refused to sign in with the key"
        case .hostKeyChanged(let host, _, _, _):
            return "the SSH host key for “\(host)” has changed"
        case .hostKeyNotTrusted:
            return "host key not trusted"
        case .forwardingRefused(let via, let target, let port, _):
            return "\(via) refused to forward to \(target):\(port)"
        case .invalidConfiguration(let message):
            return message
        case .stopped:
            return "the SSH tunnel was closed"
        case .protocolError(let host, _):
            return "SSH error with \(host)"
        }
    }

    /// Raw details for `Show Details`.
    public var technicalDetails: String {
        switch self {
        case .hostUnreachable(_, _, let reason):
            if case .other(let details) = reason { return details }
            return String(describing: reason)
        case .connectionClosed(_, let details), .keyFileUnreadable(_, let details), .invalidKeyFile(_, let details),
             .agentUnavailable(_, let details), .agentNoUsableKeys(_, let details), .agentSigningFailed(_, let details),
             .protocolError(_, let details):
            return details
        case .forwardingRefused(_, _, _, let reason):
            return reason + "\nThe SSH server may not allow TCP forwarding (AllowTcpForwarding)."
        case .hostKeyChanged(_, _, let expected, let received):
            return "Expected: \(expected.algorithm) \(expected.fingerprintSHA256)\nReceived: \(received.algorithm) \(received.fingerprintSHA256)"
        default:
            return errorDescription ?? String(describing: self)
        }
    }

    /// Whether automatic reconnection makes sense (spec: auth failures, locked agent and changed host
    /// keys are never retried automatically).
    public var isRetryable: Bool {
        switch self {
        case .hostUnreachable, .connectionClosed, .handshakeTimedOut, .forwardingRefused, .protocolError:
            return true
        default:
            return false
        }
    }
}
