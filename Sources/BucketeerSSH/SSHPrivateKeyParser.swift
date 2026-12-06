import CommonCrypto
import CryptoKit
import Foundation
import NIOSSH

/// Key algorithms recognised in key files and agents.
public enum SSHKeyAlgorithm: String, Sendable, Codable, Equatable {
    case ed25519 = "ssh-ed25519"
    case ecdsaP256 = "ecdsa-sha2-nistp256"
    case ecdsaP384 = "ecdsa-sha2-nistp384"
    case ecdsaP521 = "ecdsa-sha2-nistp521"
    case rsa = "ssh-rsa"
    case dsa = "ssh-dss"
    case securityKeyEd25519 = "sk-ssh-ed25519@openssh.com"
    case securityKeyECDSA = "sk-ecdsa-sha2-nistp256@openssh.com"

    /// Whether Bucketeer can authenticate with this algorithm (RSA signs `rsa-sha2-256/512`, never SHA-1).
    public var isSupported: Bool {
        switch self {
        case .ed25519, .ecdsaP256, .ecdsaP384, .ecdsaP521, .rsa: return true
        case .dsa, .securityKeyEd25519, .securityKeyECDSA: return false
        }
    }

    /// Short label like OpenSSH prints (`ED25519`, `ECDSA`, `RSA`).
    public var displayName: String {
        switch self {
        case .ed25519: return "ED25519"
        case .ecdsaP256: return "ECDSA P-256"
        case .ecdsaP384: return "ECDSA P-384"
        case .ecdsaP521: return "ECDSA P-521"
        case .rsa: return "RSA"
        case .dsa: return "DSA"
        case .securityKeyEd25519: return "ED25519-SK"
        case .securityKeyECDSA: return "ECDSA-SK"
        }
    }

    /// Algorithm from a wire name; certificate names map to their base key type.
    public init?(wireName: String) {
        var name = wireName
        if let range = name.range(of: "-cert-v01@openssh.com") { name.removeSubrange(range) }
        if name == "rsa-sha2-256" || name == "rsa-sha2-512" { name = "ssh-rsa" }
        self.init(rawValue: name)
    }
}

/// Why a private key file could not be used. Mapped into `SSHTunnelError` by the tunnel.
public enum SSHKeyFileError: Error, Sendable, Equatable {
    /// The key is encrypted and no passphrase was supplied.
    case passphraseRequired
    /// The supplied passphrase doesn't decrypt the key.
    case wrongPassphrase
    /// The key type can't be used (DSA, FIDO security keys).
    case unsupportedKeyType(SSHKeyAlgorithm)
    /// A key type we don't know at all.
    case unknownKeyType(String)
    /// The file format isn't supported (PuTTY, encrypted PEM/PKCS#8, …), with a fix-it hint.
    case unsupportedFormat(String)
    /// The cipher used to encrypt the key isn't supported.
    case unsupportedCipher(String)
    /// The file isn't a private key or is corrupted.
    case invalidFormat(String)
}

/// A decoded private key ready to be offered to the SSH server.
public struct SSHParsedPrivateKey: Sendable {
    public var algorithm: SSHKeyAlgorithm
    public var comment: String
    /// The key for NIOSSH (Ed25519 / ECDSA); nil for RSA keys, which sign through Security.framework.
    public var privateKey: NIOSSHPrivateKey?
    /// RSA keys only.
    public var rsaKey: SSHRSAPrivateKey?
    /// Wire-format public key blob.
    public var publicKeyBlob: Data

    init(algorithm: SSHKeyAlgorithm, comment: String, privateKey: NIOSSHPrivateKey) {
        self.algorithm = algorithm
        self.comment = comment
        self.privateKey = privateKey
        self.rsaKey = nil
        let line = String(openSSHPublicKey: privateKey.publicKey)
        self.publicKeyBlob = line.split(separator: " ").dropFirst().first.flatMap { Data(base64Encoded: String($0)) } ?? Data()
    }

    init(rsaKey: SSHRSAPrivateKey, comment: String) {
        self.algorithm = .rsa
        self.comment = comment
        self.privateKey = nil
        self.rsaKey = rsaKey
        self.publicKeyBlob = rsaKey.publicKeyBlob
    }

    public var publicKey: NIOSSHPublicKey? { privateKey?.publicKey }
    /// `ssh-ed25519 AAAA…` (without comment).
    public var openSSHPublicKey: String { "\(algorithm.rawValue) \(publicKeyBlob.base64EncodedString())" }
    /// `SHA256:…` fingerprint of the public key.
    public var fingerprint: String { SSHHostKeyInfo.fingerprint(ofPublicKeyBlob: publicKeyBlob) }

    var userAuthKey: SSHUserAuthKey {
        if let privateKey { return .inMemory(privateKey) }
        return .external(rsaKey!.externalKey())
    }
}

/// What can be learned from a key file without the passphrase (for the UI: whether to ask for one).
public struct SSHKeyFileInfo: Sendable, Equatable {
    public enum Format: String, Sendable, Equatable {
        case openSSH, pemEC, pkcs8, pemRSA, pemDSA, encryptedPKCS8, putty, unknown
    }

    public var format: Format
    public var algorithm: SSHKeyAlgorithm?
    public var isEncrypted: Bool
}

/// Parses private key files: OpenSSH (`openssh-key-v1`, plain or bcrypt-encrypted; Ed25519, ECDSA, RSA) and
/// unencrypted PEM/PKCS#8 ECDSA/Ed25519/RSA.
public enum SSHPrivateKeyParser {
    static let openSSHBegin = "-----BEGIN OPENSSH PRIVATE KEY-----"
    static let openSSHEnd = "-----END OPENSSH PRIVATE KEY-----"
    static let authMagic = Array("openssh-key-v1".utf8) + [0]

    /// Inspects a key file without decrypting it.
    public static func inspect(_ data: Data) -> SSHKeyFileInfo {
        let text = String(decoding: data, as: UTF8.self)
        if text.contains(openSSHBegin) {
            guard let blob = try? pemBody(text, begin: openSSHBegin, end: openSSHEnd),
                  let header = try? readOpenSSHHeader(blob) else {
                return SSHKeyFileInfo(format: .openSSH, algorithm: nil, isEncrypted: false)
            }
            return SSHKeyFileInfo(format: .openSSH, algorithm: header.publicKeyAlgorithm, isEncrypted: header.cipher != "none")
        }
        if text.contains("-----BEGIN EC PRIVATE KEY-----") {
            let encrypted = text.contains("Proc-Type: 4,ENCRYPTED")
            let algorithm = encrypted ? nil : (try? parsePEM(text))?.algorithm
            return SSHKeyFileInfo(format: .pemEC, algorithm: algorithm, isEncrypted: encrypted)
        }
        if text.contains("-----BEGIN PRIVATE KEY-----") {
            return SSHKeyFileInfo(format: .pkcs8, algorithm: (try? parsePEM(text))?.algorithm, isEncrypted: false)
        }
        if text.contains("-----BEGIN ENCRYPTED PRIVATE KEY-----") {
            return SSHKeyFileInfo(format: .encryptedPKCS8, algorithm: nil, isEncrypted: true)
        }
        if text.contains("-----BEGIN RSA PRIVATE KEY-----") {
            return SSHKeyFileInfo(format: .pemRSA, algorithm: .rsa, isEncrypted: text.contains("Proc-Type: 4,ENCRYPTED"))
        }
        if text.contains("-----BEGIN DSA PRIVATE KEY-----") {
            return SSHKeyFileInfo(format: .pemDSA, algorithm: .dsa, isEncrypted: text.contains("Proc-Type: 4,ENCRYPTED"))
        }
        if text.hasPrefix("PuTTY-User-Key-File") {
            return SSHKeyFileInfo(format: .putty, algorithm: nil, isEncrypted: !text.contains("Encryption: none"))
        }
        return SSHKeyFileInfo(format: .unknown, algorithm: nil, isEncrypted: false)
    }

    /// Parses a private key. `passphrase` is only used for encrypted keys.
    public static func parse(_ data: Data, passphrase: String? = nil) throws(SSHKeyFileError) -> SSHParsedPrivateKey {
        let text = String(decoding: data, as: UTF8.self)
        if text.contains(openSSHBegin) {
            return try parseOpenSSH(text, passphrase: passphrase)
        }
        if text.contains("-----BEGIN DSA PRIVATE KEY-----") { throw .unsupportedKeyType(.dsa) }
        if text.hasPrefix("PuTTY-User-Key-File") {
            throw .unsupportedFormat("PuTTY key files aren’t supported. Export the key in OpenSSH format from PuTTYgen.")
        }
        if text.contains("-----BEGIN ENCRYPTED PRIVATE KEY-----") || text.contains("Proc-Type: 4,ENCRYPTED") {
            throw .unsupportedFormat("Encrypted PEM keys aren’t supported. Convert the key with “ssh-keygen -p -f <file>”, which rewrites it in the OpenSSH format.")
        }
        if text.contains("-----BEGIN RSA PRIVATE KEY-----") {
            let der = try pemBody(text, begin: "-----BEGIN RSA PRIVATE KEY-----", end: "-----END RSA PRIVATE KEY-----")
            return SSHParsedPrivateKey(rsaKey: try SSHRSAPrivateKey(pkcs1: der), comment: "")
        }
        if text.contains("-----BEGIN EC PRIVATE KEY-----") || text.contains("-----BEGIN PRIVATE KEY-----") {
            return try parsePEM(text)
        }
        throw .invalidFormat("Not a private key file")
    }

    // MARK: OpenSSH format

    struct OpenSSHHeader {
        var cipher: String
        var kdf: String
        var kdfOptions: [UInt8]
        var publicKeyBlob: [UInt8]
        var privateSection: [UInt8]
        var trailing: [UInt8]

        var publicKeyAlgorithm: SSHKeyAlgorithm? {
            var reader = SSHWireReader(publicKeyBlob)
            guard let name = try? reader.readUTF8String() else { return nil }
            return SSHKeyAlgorithm(wireName: name)
        }

        var publicKeyTypeName: String? {
            var reader = SSHWireReader(publicKeyBlob)
            return try? reader.readUTF8String()
        }
    }

    static func pemBody(_ text: String, begin: String, end: String) throws(SSHKeyFileError) -> [UInt8] {
        guard let start = text.range(of: begin), let stop = text.range(of: end, range: start.upperBound..<text.endIndex) else {
            throw .invalidFormat("Missing PEM armor")
        }
        let body = text[start.upperBound..<stop.lowerBound]
            .split(whereSeparator: \.isNewline)
            .filter { !$0.contains(":") }
            .joined()
            .filter { !$0.isWhitespace }
        guard let data = Data(base64Encoded: String(body)) else { throw .invalidFormat("Invalid base64 in key file") }
        return Array(data)
    }

    static func readOpenSSHHeader(_ blob: [UInt8]) throws(SSHKeyFileError) -> OpenSSHHeader {
        guard blob.starts(with: authMagic) else { throw .invalidFormat("Missing openssh-key-v1 header") }
        var reader = SSHWireReader(blob[authMagic.count...])
        do {
            let cipher = try reader.readUTF8String()
            let kdf = try reader.readUTF8String()
            let kdfOptions = try reader.readString()
            let count = try reader.readUInt32()
            guard count == 1 else { throw SSHKeyFileError.invalidFormat("Key files with \(count) keys aren’t supported") }
            let publicKey = try reader.readString()
            let privateSection = try reader.readString()
            return OpenSSHHeader(cipher: cipher, kdf: kdf, kdfOptions: kdfOptions, publicKeyBlob: publicKey,
                                 privateSection: privateSection, trailing: reader.remainingBytes)
        } catch let error as SSHKeyFileError {
            throw error
        } catch {
            throw .invalidFormat("Truncated key file")
        }
    }

    static func parseOpenSSH(_ text: String, passphrase: String?) throws(SSHKeyFileError) -> SSHParsedPrivateKey {
        let blob = try pemBody(text, begin: openSSHBegin, end: openSSHEnd)
        let header = try readOpenSSHHeader(blob)

        // Report unsupported key types before asking for a passphrase.
        if let typeName = header.publicKeyTypeName {
            guard let algorithm = SSHKeyAlgorithm(wireName: typeName) else { throw .unknownKeyType(typeName) }
            guard algorithm.isSupported else { throw .unsupportedKeyType(algorithm) }
        }

        if header.cipher == "none" {
            return try decodePrivateSection(header.privateSection, encrypted: false)
        }
        guard let passphrase, !passphrase.isEmpty else { throw .passphraseRequired }
        guard header.kdf == "bcrypt" else { throw .unsupportedFormat("Key derivation “\(header.kdf)” isn’t supported") }
        var options = SSHWireReader(header.kdfOptions)
        guard let salt = try? options.readString(), let rounds = try? options.readUInt32() else {
            throw .invalidFormat("Invalid bcrypt parameters")
        }
        // The passphrase bytes depend on how it was typed: try it as given, then the other Unicode
        // normalization (e.g. a key created from a decomposed `ü`).
        var candidates = [passphrase]
        for variant in [passphrase.precomposedStringWithCanonicalMapping, passphrase.decomposedStringWithCanonicalMapping]
        where !candidates.contains(where: { Array($0.utf8) == Array(variant.utf8) }) {
            candidates.append(variant)
        }
        var lastError = SSHKeyFileError.wrongPassphrase
        for candidate in candidates {
            do throws(SSHKeyFileError) {
                let plaintext = try decrypt(header: header, passphrase: candidate, salt: salt, rounds: Int(rounds))
                return try decodePrivateSection(plaintext, encrypted: true)
            } catch {
                lastError = error
                if error != .wrongPassphrase { throw error }
            }
        }
        throw lastError
    }

    private static func decrypt(header: OpenSSHHeader, passphrase: String, salt: [UInt8], rounds: Int) throws(SSHKeyFileError) -> [UInt8] {
        let cipher = header.cipher
        let keyLength: Int
        let ivLength: Int
        switch cipher {
        case "aes128-ctr", "aes128-cbc": (keyLength, ivLength) = (16, 16)
        case "aes192-ctr", "aes192-cbc": (keyLength, ivLength) = (24, 16)
        case "aes256-ctr", "aes256-cbc": (keyLength, ivLength) = (32, 16)
        case "aes128-gcm@openssh.com": (keyLength, ivLength) = (16, 12)
        case "aes256-gcm@openssh.com": (keyLength, ivLength) = (32, 12)
        default: throw .unsupportedCipher(cipher)
        }
        let derived: [UInt8]
        do {
            derived = try BcryptPBKDF.derive(password: Array(passphrase.utf8), salt: salt, rounds: rounds,
                                             keyLength: keyLength + ivLength)
        } catch {
            throw .invalidFormat("Invalid bcrypt parameters")
        }
        let key = Array(derived[0..<keyLength])
        let iv = Array(derived[keyLength...])

        if cipher.hasSuffix("gcm@openssh.com") {
            guard header.trailing.count >= 16 else { throw .invalidFormat("Missing authentication tag") }
            do {
                let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: iv), ciphertext: header.privateSection,
                                                tag: header.trailing.prefix(16))
                return Array(try AES.GCM.open(box, using: SymmetricKey(data: key)))
            } catch {
                throw .wrongPassphrase
            }
        }
        guard header.privateSection.count % 16 == 0 else { throw .invalidFormat("Encrypted section isn’t block aligned") }
        let mode = cipher.hasSuffix("-ctr") ? CCMode(kCCModeCTR) : CCMode(kCCModeCBC)
        guard let output = aesDecrypt(mode: mode, key: key, iv: iv, input: header.privateSection) else {
            throw .invalidFormat("Decryption failed")
        }
        return output
    }

    static func aesDecrypt(mode: CCMode, key: [UInt8], iv: [UInt8], input: [UInt8]) -> [UInt8]? {
        var cryptor: CCCryptorRef?
        let options = mode == CCMode(kCCModeCTR) ? CCModeOptions(kCCModeOptionCTR_BE) : 0
        let status = CCCryptorCreateWithMode(CCOperation(kCCDecrypt), mode, CCAlgorithm(kCCAlgorithmAES),
                                             CCPadding(ccNoPadding), iv, key, key.count, nil, 0, 0, options, &cryptor)
        guard status == kCCSuccess, let cryptor else { return nil }
        defer { CCCryptorRelease(cryptor) }
        var output = [UInt8](repeating: 0, count: input.count)
        var moved = 0
        let update = CCCryptorUpdate(cryptor, input, input.count, &output, output.count, &moved)
        guard update == kCCSuccess, moved == input.count else { return nil }
        return output
    }

    private static func decodePrivateSection(_ plaintext: [UInt8], encrypted: Bool) throws(SSHKeyFileError) -> SSHParsedPrivateKey {
        var reader = SSHWireReader(plaintext)
        do {
            let check1 = try reader.readUInt32()
            let check2 = try reader.readUInt32()
            guard check1 == check2 else {
                throw encrypted ? SSHKeyFileError.wrongPassphrase : SSHKeyFileError.invalidFormat("Corrupted key (check mismatch)")
            }
            let typeName = try reader.readUTF8String()
            guard let algorithm = SSHKeyAlgorithm(wireName: typeName) else { throw SSHKeyFileError.unknownKeyType(typeName) }
            let privateKey: NIOSSHPrivateKey
            switch algorithm {
            case .ed25519:
                let publicBytes = try reader.readString()
                let secret = try reader.readString()
                guard publicBytes.count == 32, secret.count == 64 else { throw SSHKeyFileError.invalidFormat("Invalid Ed25519 key length") }
                let key = try Curve25519.Signing.PrivateKey(rawRepresentation: secret[0..<32])
                guard Array(key.publicKey.rawRepresentation) == publicBytes else {
                    throw SSHKeyFileError.invalidFormat("Ed25519 public key doesn’t match the private key")
                }
                privateKey = NIOSSHPrivateKey(ed25519Key: key)
            case .ecdsaP256, .ecdsaP384, .ecdsaP521:
                _ = try reader.readUTF8String()  // curve identifier
                let point = try reader.readString()
                let scalar = try reader.readString()
                privateKey = try ecdsaKey(algorithm: algorithm, scalar: scalar, expectedPublicPoint: point)
            case .rsa:
                // n, e, d, iqmp, p, q (OpenSSH PROTOCOL.key / sshkey_private_serialize).
                let n = try reader.readString(), e = try reader.readString(), d = try reader.readString()
                let iqmp = try reader.readString(), p = try reader.readString(), q = try reader.readString()
                let key = try SSHRSAPrivateKey(modulus: n, publicExponent: e, privateExponent: d, prime1: p, prime2: q,
                                               coefficient: iqmp)
                let comment = (try? reader.readUTF8String()) ?? ""
                return SSHParsedPrivateKey(rsaKey: key, comment: comment)
            default:
                throw SSHKeyFileError.unsupportedKeyType(algorithm)
            }
            let comment = (try? reader.readUTF8String()) ?? ""
            return SSHParsedPrivateKey(algorithm: algorithm, comment: comment, privateKey: privateKey)
        } catch let error as SSHKeyFileError {
            throw error
        } catch {
            throw encrypted ? .wrongPassphrase : .invalidFormat("Truncated private key")
        }
    }

    static func ecdsaKey(algorithm: SSHKeyAlgorithm, scalar: [UInt8], expectedPublicPoint: [UInt8]?) throws(SSHKeyFileError) -> NIOSSHPrivateKey {
        do {
            switch algorithm {
            case .ecdsaP256:
                guard let raw = scalar.mpintNormalized(toLength: 32) else { throw SSHKeyFileError.invalidFormat("Invalid P-256 scalar") }
                let key = try P256.Signing.PrivateKey(rawRepresentation: raw)
                if let expectedPublicPoint, Array(key.publicKey.x963Representation) != expectedPublicPoint {
                    throw SSHKeyFileError.invalidFormat("ECDSA public key doesn’t match the private key")
                }
                return NIOSSHPrivateKey(p256Key: key)
            case .ecdsaP384:
                guard let raw = scalar.mpintNormalized(toLength: 48) else { throw SSHKeyFileError.invalidFormat("Invalid P-384 scalar") }
                let key = try P384.Signing.PrivateKey(rawRepresentation: raw)
                if let expectedPublicPoint, Array(key.publicKey.x963Representation) != expectedPublicPoint {
                    throw SSHKeyFileError.invalidFormat("ECDSA public key doesn’t match the private key")
                }
                return NIOSSHPrivateKey(p384Key: key)
            case .ecdsaP521:
                guard let raw = scalar.mpintNormalized(toLength: 66) else { throw SSHKeyFileError.invalidFormat("Invalid P-521 scalar") }
                let key = try P521.Signing.PrivateKey(rawRepresentation: raw)
                if let expectedPublicPoint, Array(key.publicKey.x963Representation) != expectedPublicPoint {
                    throw SSHKeyFileError.invalidFormat("ECDSA public key doesn’t match the private key")
                }
                return NIOSSHPrivateKey(p521Key: key)
            default:
                throw SSHKeyFileError.unsupportedKeyType(algorithm)
            }
        } catch let error as SSHKeyFileError {
            throw error
        } catch {
            throw .invalidFormat("Invalid ECDSA key: \(error)")
        }
    }

    // MARK: PEM / PKCS#8

    /// DER prefix of a PKCS#8 Ed25519 key (RFC 8410) followed by the 32-byte seed.
    private static let pkcs8Ed25519Prefix: [UInt8] = [0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65,
                                                      0x70, 0x04, 0x22, 0x04, 0x20]

    static func parsePEM(_ text: String) throws(SSHKeyFileError) -> SSHParsedPrivateKey {
        // Own DER walk first: it also accepts explicit curve parameters, which macOS's LibreSSL-based
        // ssh-keygen writes and CryptoKit rejects.
        if text.contains("-----BEGIN EC PRIVATE KEY-----"),
           let der = try? pemBody(text, begin: "-----BEGIN EC PRIVATE KEY-----", end: "-----END EC PRIVATE KEY-----"),
           let key = try ecPrivateKey(fromSEC1: der) {
            return key
        }
        if text.contains("-----BEGIN PRIVATE KEY-----"),
           let der = try? pemBody(text, begin: "-----BEGIN PRIVATE KEY-----", end: "-----END PRIVATE KEY-----"),
           let sec1 = DER.pkcs8ECPrivateKey(der), let key = try ecPrivateKey(fromSEC1: sec1) {
            return key
        }
        let pem = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let key = try? P256.Signing.PrivateKey(pemRepresentation: pem) {
            return SSHParsedPrivateKey(algorithm: .ecdsaP256, comment: "", privateKey: NIOSSHPrivateKey(p256Key: key))
        }
        if let key = try? P384.Signing.PrivateKey(pemRepresentation: pem) {
            return SSHParsedPrivateKey(algorithm: .ecdsaP384, comment: "", privateKey: NIOSSHPrivateKey(p384Key: key))
        }
        if let key = try? P521.Signing.PrivateKey(pemRepresentation: pem) {
            return SSHParsedPrivateKey(algorithm: .ecdsaP521, comment: "", privateKey: NIOSSHPrivateKey(p521Key: key))
        }
        if text.contains("-----BEGIN PRIVATE KEY-----") {
            let der = try pemBody(text, begin: "-----BEGIN PRIVATE KEY-----", end: "-----END PRIVATE KEY-----")
            if der.count == pkcs8Ed25519Prefix.count + 32, der.starts(with: pkcs8Ed25519Prefix),
               let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: der[pkcs8Ed25519Prefix.count...]) {
                return SSHParsedPrivateKey(algorithm: .ed25519, comment: "", privateKey: NIOSSHPrivateKey(ed25519Key: key))
            }
            // PKCS#8 rsaEncryption (OID 1.2.840.113549.1.1.1) wrapping a PKCS#1 RSAPrivateKey.
            if let fields = DER.sequenceElements(der), fields.count >= 3, fields[1].tag == 0x30, fields[2].tag == 0x04,
               let oid = DER.elements(fields[1].value).first, oid.tag == 0x06,
               oid.value == [0x2a, 0x86, 0x48, 0x86, 0xf7, 0x0d, 0x01, 0x01, 0x01] {
                return SSHParsedPrivateKey(rsaKey: try SSHRSAPrivateKey(pkcs1: fields[2].value), comment: "")
            }
        }
        throw .invalidFormat("Unsupported PEM private key")
    }
}

extension SSHPrivateKeyParser {
    /// SEC1 `ECPrivateKey`: SEQUENCE { INTEGER 1, OCTET STRING d, [0] params OPTIONAL, [1] BIT STRING Q OPTIONAL }.
    static func ecPrivateKey(fromSEC1 der: [UInt8]) throws(SSHKeyFileError) -> SSHParsedPrivateKey? {
        guard let fields = DER.sequenceElements(der), fields.count >= 2,
              fields[0].tag == 0x02, fields[0].value == [1], fields[1].tag == 0x04 else { return nil }
        let scalar = fields[1].value
        var publicPoint: [UInt8]?
        for field in fields.dropFirst(2) where field.tag == 0xA1 {
            if let inner = DER.elements(field.value).first, inner.tag == 0x03, inner.value.count > 1 {
                publicPoint = Array(inner.value.dropFirst())  // drop the "unused bits" byte
            }
        }
        let algorithm: SSHKeyAlgorithm
        switch publicPoint?.count {
        case 65: algorithm = .ecdsaP256
        case 97: algorithm = .ecdsaP384
        case 133: algorithm = .ecdsaP521
        default:
            algorithm = scalar.count <= 32 ? .ecdsaP256 : scalar.count <= 48 ? .ecdsaP384 : .ecdsaP521
        }
        let key = try ecdsaKey(algorithm: algorithm, scalar: scalar, expectedPublicPoint: publicPoint)
        return SSHParsedPrivateKey(algorithm: algorithm, comment: "", privateKey: key)
    }
}

/// Minimal DER reader for the few structures in private key files.
enum DER {
    struct Element {
        var tag: UInt8
        var value: [UInt8]
    }

    static func elements(_ bytes: [UInt8]) -> [Element] {
        var result: [Element] = []
        var index = 0
        while index < bytes.count {
            let tag = bytes[index]
            index += 1
            guard index < bytes.count else { return result }
            var length = Int(bytes[index])
            index += 1
            if length & 0x80 != 0 {
                let count = length & 0x7f
                guard count >= 1, count <= 4, index + count <= bytes.count else { return result }
                length = 0
                for _ in 0..<count {
                    length = length << 8 | Int(bytes[index])
                    index += 1
                }
            }
            guard index + length <= bytes.count else { return result }
            result.append(Element(tag: tag, value: Array(bytes[index..<index + length])))
            index += length
        }
        return result
    }

    static func sequenceElements(_ bytes: [UInt8]) -> [Element]? {
        guard let outer = elements(bytes).first, outer.tag == 0x30 else { return nil }
        return elements(outer.value)
    }

    /// PKCS#8 `PrivateKeyInfo` with algorithm id-ecPublicKey → the inner SEC1 structure.
    static func pkcs8ECPrivateKey(_ bytes: [UInt8]) -> [UInt8]? {
        guard let fields = sequenceElements(bytes), fields.count >= 3, fields[1].tag == 0x30, fields[2].tag == 0x04,
              let oid = elements(fields[1].value).first, oid.tag == 0x06,
              oid.value == [0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01] else { return nil }
        return fields[2].value
    }
}
