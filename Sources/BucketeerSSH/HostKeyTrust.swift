import CryptoKit
import Foundation
import NIOSSH

/// A host key presented by a server.
public struct SSHHostKeyInfo: Sendable, Equatable, Hashable {
    /// Wire name, e.g. `ssh-ed25519`, `ecdsa-sha2-nistp256`.
    public var algorithm: String
    /// `SHA256:<base64 without padding>` of the public key blob, like `ssh-keygen -l`.
    public var fingerprintSHA256: String
    /// `ssh-ed25519 AAAA…` (for `Show Details` / copying into known_hosts).
    public var openSSHPublicKey: String

    public init(algorithm: String, fingerprintSHA256: String, openSSHPublicKey: String) {
        self.algorithm = algorithm
        self.fingerprintSHA256 = fingerprintSHA256
        self.openSSHPublicKey = openSSHPublicKey
    }

    public init(_ key: NIOSSHPublicKey) {
        let line = String(openSSHPublicKey: key)
        let parts = line.split(separator: " ")
        let algorithm = parts.first.map(String.init) ?? "unknown"
        let blob = parts.count > 1 ? Data(base64Encoded: String(parts[1])) ?? Data() : Data()
        self.init(algorithm: algorithm, fingerprintSHA256: Self.fingerprint(ofPublicKeyBlob: blob), openSSHPublicKey: line)
    }

    /// OpenSSH-style SHA256 fingerprint of a public key blob.
    public static func fingerprint(ofPublicKeyBlob blob: Data) -> String {
        var base64 = Data(SHA256.hash(data: blob)).base64EncodedString()
        while base64.hasSuffix("=") { base64.removeLast() }
        return "SHA256:" + base64
    }

    /// `ED25519`, `ECDSA`, `RSA` — as in the trust sheet.
    public var displayType: String {
        SSHKeyAlgorithm(wireName: algorithm)?.displayName ?? algorithm
    }
}

/// Outcome of comparing a presented host key with the trusted one (TOFU).
public enum SSHHostKeyVerdict: Sendable, Equatable {
    case trusted
    /// First connection to this hop for this account: ask the user.
    case unknown
    /// The key differs from the trusted one: hard failure.
    case changed(expected: SSHTrustedHostKey)
}

public enum SSHHostKeyPolicy {
    public static func evaluate(presented: SSHHostKeyInfo, trusted: SSHTrustedHostKey?) -> SSHHostKeyVerdict {
        guard let trusted else { return .unknown }
        if trusted.fingerprintSHA256 == presented.fingerprintSHA256 && trusted.algorithm == presented.algorithm {
            return .trusted
        }
        return .changed(expected: trusted)
    }
}

/// What the “Connect to … for the first time?” sheet needs.
public struct SSHHostKeyTrustRequest: Sendable, Equatable {
    public var hopID: UUID
    /// 0-based index in the chain.
    public var hopIndex: Int
    public var hopCount: Int
    public var host: String
    public var port: Int
    public var key: SSHHostKeyInfo
    /// The previous hop's host for `Jump host 2 of 2, reached through …` (nil for the first hop).
    public var reachedThrough: String?
}

/// Decides about unknown host keys and persists trusted ones. Implemented by the app (sheets + account store).
public protocol SSHHostKeyTrustDelegate: Sendable {
    /// Called for a host key never seen for this account and hop. Return `true` to trust and connect.
    func shouldTrust(_ request: SSHHostKeyTrustRequest) async -> Bool
    /// Called after the user trusted a key; store it in the hop's `trustedHostKey`.
    func didTrust(_ key: SSHTrustedHostKey, for request: SSHHostKeyTrustRequest) async
}

/// Rejects every unknown host key (useful for background reconnects and tests).
public struct RejectUnknownHostKeys: SSHHostKeyTrustDelegate {
    public init() {}
    public func shouldTrust(_ request: SSHHostKeyTrustRequest) async -> Bool { false }
    public func didTrust(_ key: SSHTrustedHostKey, for request: SSHHostKeyTrustRequest) async {}
}

/// Closure-based delegate.
public struct ClosureHostKeyTrustDelegate: SSHHostKeyTrustDelegate {
    let decide: @Sendable (SSHHostKeyTrustRequest) async -> Bool
    let persist: @Sendable (SSHTrustedHostKey, SSHHostKeyTrustRequest) async -> Void

    public init(decide: @escaping @Sendable (SSHHostKeyTrustRequest) async -> Bool,
                persist: @escaping @Sendable (SSHTrustedHostKey, SSHHostKeyTrustRequest) async -> Void = { _, _ in }) {
        self.decide = decide
        self.persist = persist
    }

    public func shouldTrust(_ request: SSHHostKeyTrustRequest) async -> Bool { await decide(request) }
    public func didTrust(_ key: SSHTrustedHostKey, for request: SSHHostKeyTrustRequest) async { await persist(key, request) }
}
