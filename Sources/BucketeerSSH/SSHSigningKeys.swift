import Foundation
import NIOCore
import NIOSSH
import Security

/// A user-auth key whose private part NIOSSH doesn't hold: an SSH agent identity or an RSA key in
/// Security.framework. Offered through the vendored NIOSSH's `Offer.externalKey` (see Vendor/VENDORED.md).
struct SSHExternalSigningKey: Sendable {
    /// Wire-format public key blob (`string type, …`).
    var publicKeyBlob: Data
    /// Public key algorithm of the request and of the signature (`ssh-ed25519`, `rsa-sha2-512`, …).
    var algorithm: String
    /// Returns the SSH signature blob (`string algorithm, string signature`) for the user-auth payload.
    var sign: @Sendable (Data) async throws -> Data

    var fingerprintSHA256: String { SSHHostKeyInfo.fingerprint(ofPublicKeyBlob: publicKeyBlob) }

    /// The NIOSSH offer. `observer` runs on the event loop around the signature (pause / resume handshake timeout).
    func offer(onSigning observer: (@Sendable (_ started: Bool) -> Void)? = nil) -> NIOSSHUserAuthenticationOffer.Offer.ExternalKey {
        let sign = self.sign
        return .init(algorithm: algorithm, publicKeyBlob: ByteBuffer(bytes: publicKeyBlob)) { data, eventLoop in
            observer?(true)
            let promise = eventLoop.makePromise(of: ByteBuffer.self)
            let bytes = Data(data.readableBytesView)
            promise.completeWithTask { ByteBuffer(bytes: try await sign(bytes)) }
            return promise.futureResult.always { _ in observer?(false) }
        }
    }
}

/// A key for public key user authentication.
enum SSHUserAuthKey: Sendable {
    /// A key NIOSSH signs with itself (Ed25519 / ECDSA in memory).
    case inMemory(NIOSSHPrivateKey)
    /// A key signed by someone else (agent, Security.framework).
    case external(SSHExternalSigningKey)
}

/// RSA signature algorithms for user authentication (RFC 8332). SHA-1 `ssh-rsa` signatures are not offered.
public enum SSHRSASignatureAlgorithm: String, Sendable, CaseIterable {
    case sha256 = "rsa-sha2-256"
    case sha512 = "rsa-sha2-512"

    /// What OpenSSH prefers.
    public static let preferred: SSHRSASignatureAlgorithm = .sha512

    /// `SSH_AGENT_RSA_SHA2_256` / `SSH_AGENT_RSA_SHA2_512`.
    public var agentFlag: UInt32 {
        switch self {
        case .sha256: return SSHAgentProtocol.flagRSASHA256
        case .sha512: return SSHAgentProtocol.flagRSASHA512
        }
    }

    var secKeyAlgorithm: SecKeyAlgorithm {
        switch self {
        case .sha256: return .rsaSignatureMessagePKCS1v15SHA256
        case .sha512: return .rsaSignatureMessagePKCS1v15SHA512
        }
    }
}

// MARK: - RSA private keys (Security.framework)

/// An RSA private key held by Security.framework, signing `rsa-sha2-256/512`.
public struct SSHRSAPrivateKey: @unchecked Sendable {
    // SecKey is an immutable, thread-safe CF object.
    let secKey: SecKey
    /// `string "ssh-rsa", mpint e, mpint n`.
    public let publicKeyBlob: Data
    public let bitCount: Int

    /// Builds the key from its components (big-endian unsigned magnitudes, leading zeros allowed).
    init(modulus n: [UInt8], publicExponent e: [UInt8], privateExponent d: [UInt8],
         prime1 p: [UInt8], prime2 q: [UInt8], coefficient iqmp: [UInt8]) throws(SSHKeyFileError) {
        let one: [UInt8] = [1]
        guard !BigUInt.isZero(p), !BigUInt.isZero(q), !BigUInt.isZero(d) else { throw .invalidFormat("Invalid RSA key") }
        let dp = BigUInt.mod(d, BigUInt.subtract(p, one))
        let dq = BigUInt.mod(d, BigUInt.subtract(q, one))
        let der = DER.sequence([DER.integer([0]), DER.integer(n), DER.integer(e), DER.integer(d), DER.integer(p),
                                DER.integer(q), DER.integer(dp), DER.integer(dq), DER.integer(iqmp)])
        try self.init(pkcs1: der, modulus: n, publicExponent: e)
    }

    /// Builds the key from a PKCS#1 `RSAPrivateKey` DER structure.
    init(pkcs1 der: [UInt8]) throws(SSHKeyFileError) {
        guard let fields = DER.sequenceElements(der), fields.count >= 9, fields.prefix(9).allSatisfy({ $0.tag == 0x02 }) else {
            throw .invalidFormat("Invalid PKCS#1 RSA key")
        }
        try self.init(pkcs1: der, modulus: fields[1].value, publicExponent: fields[2].value)
    }

    private init(pkcs1 der: [UInt8], modulus n: [UInt8], publicExponent e: [UInt8]) throws(SSHKeyFileError) {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPrivate]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateWithData(Data(der) as CFData, attributes as CFDictionary, &error) else {
            let details = error.map { String(describing: $0.takeRetainedValue()) } ?? "unknown error"
            throw .invalidFormat("Invalid RSA key: \(details)")
        }
        let magnitude = BigUInt.trimmed(n)
        let bits = magnitude.isEmpty ? 0 : (magnitude.count - 1) * 8 + (8 - magnitude[0].leadingZeroBitCount)
        guard bits >= 1024 else { throw .invalidFormat("RSA keys shorter than 1024 bits aren’t accepted by SSH servers") }
        var writer = SSHWireWriter()
        writer.writeString("ssh-rsa")
        writer.writeMPInt(e)
        writer.writeMPInt(n)
        self.secKey = key
        self.publicKeyBlob = writer.data
        self.bitCount = bits
    }

    /// The SSH signature blob (`string "rsa-sha2-…", string signature`) of `data`.
    public func signatureBlob(for data: Data, algorithm: SSHRSASignatureAlgorithm) throws -> Data {
        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(secKey, algorithm.secKeyAlgorithm, data as CFData, &error) as Data? else {
            throw error.map { $0.takeRetainedValue() as any Error } ?? SSHWireFormatError("RSA signing failed")
        }
        var writer = SSHWireWriter()
        writer.writeString(algorithm.rawValue)
        // RFC 8332: the signature is padded to the modulus length.
        let length = (bitCount + 7) / 8
        writer.writeString([UInt8](repeating: 0, count: max(0, length - signature.count)) + Array(signature))
        return writer.data
    }

    func externalKey(algorithm: SSHRSASignatureAlgorithm = .preferred) -> SSHExternalSigningKey {
        SSHExternalSigningKey(publicKeyBlob: publicKeyBlob, algorithm: algorithm.rawValue) { data in
            try self.signatureBlob(for: data, algorithm: algorithm)
        }
    }
}

// MARK: - Agent identities

extension SSHAgentIdentity {
    /// Whether Bucketeer can authenticate with this agent key (no DSA, FIDO or certificates).
    public var isUsableForAuthentication: Bool {
        guard let algorithm, algorithm.isSupported else { return false }
        return !algorithmName.contains("-cert-")
    }

    /// The user-auth signature algorithm for this key (`rsa-sha2-512` for RSA keys).
    var signatureAlgorithm: String {
        algorithm == .rsa ? SSHRSASignatureAlgorithm.preferred.rawValue : algorithmName
    }

    /// An external signing key backed by the agent at `socketPath`. Signing errors are mapped to `SSHTunnelError`.
    func externalKey(socketPath: String, signTimeout: TimeInterval = 120) -> SSHExternalSigningKey {
        let identity = self
        let algorithm = signatureAlgorithm
        let flags: UInt32 = identity.algorithm == .rsa ? SSHRSASignatureAlgorithm.preferred.agentFlag : 0
        return SSHExternalSigningKey(publicKeyBlob: publicKeyBlob, algorithm: algorithm) { data in
            let signature: Data
            do {
                // Long timeout: 1Password / ssh-askpass may wait for the user to approve the request.
                signature = try await SSHAgentClient(socketPath: socketPath, timeout: signTimeout)
                    .sign(data, with: identity, flags: flags)
            } catch let error as SSHAgentError {
                throw SSHAgentSigning.map(error, identity: identity, socketPath: socketPath)
            }
            var reader = SSHWireReader(signature)
            let format = try? reader.readUTF8String()
            guard format == algorithm else {
                throw SSHTunnelError.agentSigningFailed(
                    socketPath: socketPath,
                    details: "The agent returned a “\(format ?? "?")” signature for key \(identity.fingerprintSHA256), expected “\(algorithm)”.")
            }
            return signature
        }
    }
}

enum SSHAgentSigning {
    static func map(_ error: SSHAgentError, identity: SSHAgentIdentity, socketPath: String) -> SSHTunnelError {
        let key = identity.comment.isEmpty ? identity.fingerprintSHA256 : "\(identity.comment) (\(identity.fingerprintSHA256))"
        switch error {
        case .socketUnavailable(_, let details):
            return .agentUnavailable(socketPath: socketPath, details: details)
        case .agentFailure:
            return .agentSigningFailed(socketPath: socketPath,
                                       details: "The agent refused to sign with \(key). The request may have been declined, or the agent was locked.")
        case .invalidResponse(let details):
            return .agentSigningFailed(socketPath: socketPath, details: "Invalid answer from the agent while signing with \(key): \(details)")
        }
    }
}

// MARK: - Helpers

extension SSHWireWriter {
    /// An SSH `mpint` from an unsigned big-endian magnitude.
    mutating func writeMPInt(_ magnitude: [UInt8]) {
        let trimmed = BigUInt.trimmed(magnitude)
        if let first = trimmed.first, first & 0x80 != 0 {
            writeString([0] + trimmed)
        } else {
            writeString(trimmed)
        }
    }
}

/// Minimal unsigned big-integer arithmetic on big-endian byte arrays (RSA CRT parameters only).
enum BigUInt {
    static func trimmed(_ value: [UInt8]) -> [UInt8] { Array(value.drop(while: { $0 == 0 })) }

    static func isZero(_ value: [UInt8]) -> Bool { value.allSatisfy { $0 == 0 } }

    static func compare(_ a: [UInt8], _ b: [UInt8]) -> Int {
        let a = trimmed(a), b = trimmed(b)
        if a.count != b.count { return a.count < b.count ? -1 : 1 }
        for (x, y) in zip(a, b) where x != y { return x < y ? -1 : 1 }
        return 0
    }

    /// a - b, requires a >= b.
    static func subtract(_ a: [UInt8], _ b: [UInt8]) -> [UInt8] {
        var result = trimmed(a)
        let b = trimmed(b)
        precondition(compare(result, b) >= 0)
        var borrow = 0
        for offset in 0..<result.count {
            let i = result.count - 1 - offset
            let j = b.count - 1 - offset
            var digit = Int(result[i]) - borrow - (j >= 0 ? Int(b[j]) : 0)
            borrow = digit < 0 ? 1 : 0
            if digit < 0 { digit += 256 }
            result[i] = UInt8(digit)
        }
        return trimmed(result)
    }

    /// a mod m (shift-and-subtract; m > 0).
    static func mod(_ a: [UInt8], _ m: [UInt8]) -> [UInt8] {
        let m = trimmed(m)
        precondition(!m.isEmpty)
        var remainder: [UInt8] = []
        for byte in trimmed(a) {
            for bit in (0..<8).reversed() {
                remainder = shiftLeftOne(remainder, carryIn: (byte >> UInt8(bit)) & 1)
                if compare(remainder, m) >= 0 { remainder = subtract(remainder, m) }
            }
        }
        return remainder.isEmpty ? [0] : remainder
    }

    private static func shiftLeftOne(_ value: [UInt8], carryIn: UInt8) -> [UInt8] {
        var result = [UInt8](repeating: 0, count: value.count + 1)
        var carry = carryIn
        for i in stride(from: value.count - 1, through: 0, by: -1) {
            result[i + 1] = value[i] << 1 | carry
            carry = value[i] >> 7
        }
        result[0] = carry
        return trimmed(result)
    }
}

extension DER {
    static func encodeLength(_ length: Int) -> [UInt8] {
        if length < 0x80 { return [UInt8(length)] }
        var bytes: [UInt8] = []
        var value = length
        while value > 0 {
            bytes.insert(UInt8(value & 0xff), at: 0)
            value >>= 8
        }
        return [0x80 | UInt8(bytes.count)] + bytes
    }

    /// A non-negative INTEGER from a big-endian magnitude.
    static func integer(_ magnitude: [UInt8]) -> [UInt8] {
        var content = BigUInt.trimmed(magnitude)
        if content.isEmpty || content[0] & 0x80 != 0 { content.insert(0, at: 0) }
        return [0x02] + encodeLength(content.count) + content
    }

    static func sequence(_ elements: [[UInt8]]) -> [UInt8] {
        let content = elements.flatMap { $0 }
        return [0x30] + encodeLength(content.count) + content
    }
}
