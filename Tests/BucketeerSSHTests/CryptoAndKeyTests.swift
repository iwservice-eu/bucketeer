import CryptoKit
import Foundation
import NIOSSH
import Security
import Testing
@testable import BucketeerSSH

@Suite("bcrypt_pbkdf")
struct BcryptPBKDFTests {
    // Vectors from Go's x/crypto/ssh/internal/bcrypt_pbkdf tests (derived from OpenBSD's regress suite).
    @Test func goldenVectors() throws {
        let vectors: [(password: [UInt8], salt: [UInt8], rounds: Int, expected: [UInt8])] = [
            (Array("password".utf8), Array("salt".utf8), 12,
             [0x1a, 0xe4, 0x2c, 0x05, 0xd4, 0x87, 0xbc, 0x02, 0xf6, 0x49, 0x21, 0xa4, 0xeb, 0xe4, 0xea, 0x93,
              0xbc, 0xac, 0xfe, 0x13, 0x5f, 0xda, 0x99, 0x97, 0x4c, 0x06, 0xb7, 0xb0, 0x1f, 0xae, 0x14, 0x9a]),
            (Array("passwordy\u{0}PASSWORD\u{0}".utf8), Array("salty\u{0}SALT\u{0}".utf8), 3,
             [0x7f, 0x31, 0x0b, 0xd3, 0xe7, 0x8c, 0x32, 0x80, 0xc5, 0x9c, 0xe4, 0x59, 0x52, 0x11, 0xa2, 0x92,
              0x8e, 0x8d, 0x4e, 0xc7, 0x44, 0xc1, 0xed, 0x2e, 0xfc, 0x9f, 0x76, 0x4e, 0x33, 0x88, 0xe0, 0xad]),
            (Array("секретное слово".utf8), Array("посолить немножко".utf8), 8,
             [0x8d, 0xf4, 0x3f, 0xc6, 0xfe, 0x13, 0x1f, 0xc4, 0x7f, 0x0c, 0x9e, 0x39, 0x22, 0x4b, 0xd9, 0x4c,
              0x70, 0xb6, 0xfc, 0xc8, 0xee, 0x81, 0x35, 0xfa, 0xdd, 0xf6, 0x11, 0x56, 0xe6, 0xcb, 0x27, 0x33,
              0xea, 0x76, 0x5f, 0x31, 0x5a, 0x3e, 0x1e, 0x4a, 0xfc, 0x35, 0xbf, 0x86, 0x87, 0xd1, 0x89, 0x25,
              0x4c, 0x1e, 0x05, 0xa6, 0xfe, 0x80, 0xc0, 0x61, 0x7f, 0x91, 0x83, 0xd6, 0x72, 0x60, 0xd6, 0xa1,
              0x15, 0xc6, 0xc9, 0x4e, 0x36, 0x03, 0xe2, 0x30, 0x3f, 0xbb, 0x43, 0xa7, 0x6a, 0x64, 0x52, 0x3f,
              0xfd, 0xa6, 0x86, 0xb1, 0xd4, 0x51, 0x85, 0x43]),
        ]
        for vector in vectors {
            let derived = try BcryptPBKDF.derive(password: vector.password, salt: vector.salt, rounds: vector.rounds,
                                                 keyLength: vector.expected.count)
            #expect(TestSupport.hex(derived) == TestSupport.hex(vector.expected))
        }
    }

    @Test func bcryptHashVector() {
        let pass = (0..<64).map { UInt8($0) }
        let salt = (0..<64).map { UInt8($0 + 64) }
        let expected: [UInt8] = [0x87, 0x90, 0x48, 0x70, 0xee, 0xf9, 0xde, 0xdd, 0xf8, 0xe7, 0x61, 0x1a, 0x14, 0x01, 0x06, 0xe6,
                                 0xaa, 0xf1, 0xa3, 0x63, 0xd9, 0xa2, 0xc5, 0x04, 0xdb, 0x35, 0x64, 0x43, 0x72, 0x1e, 0xb5, 0x55]
        #expect(BcryptPBKDF.bcryptHash(sha2pass: pass, sha2salt: salt) == expected)
    }

    @Test func blowfishConstants() {
        #expect(BlowfishConstants.p.count == 18)
        #expect(BlowfishConstants.s.count == 1024)
        #expect(BlowfishConstants.p[0] == 0x243F_6A88)
        #expect(BlowfishConstants.p[17] == 0x8979_FB1B)
        #expect(BlowfishConstants.s[0] == 0xD131_0BA6)
        #expect(BlowfishConstants.s[1023] == 0x3AC3_72E6)
    }

    @Test func rejectsInvalidParameters() {
        #expect(throws: BcryptPBKDF.Error.invalidParameters) {
            try BcryptPBKDF.derive(password: [1], salt: [], rounds: 1, keyLength: 32)
        }
        #expect(throws: BcryptPBKDF.Error.invalidParameters) {
            try BcryptPBKDF.derive(password: [1], salt: [1], rounds: 0, keyLength: 32)
        }
    }
}

@Suite("Private key parsing")
struct PrivateKeyParsingTests {
    /// `ssh-ed25519 AAAA…` without the comment.
    static func publicKeyPrefix(_ line: String) -> String {
        line.split(separator: " ").prefix(2).joined(separator: " ")
    }

    @Test func openSSHKeysWithAndWithoutPassphrase() throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let cases: [(name: String, args: [String], algorithm: SSHKeyAlgorithm)] = [
            ("ed25519", ["-t", "ed25519"], .ed25519),
            ("ecdsa256", ["-t", "ecdsa", "-b", "256"], .ecdsaP256),
            ("ecdsa384", ["-t", "ecdsa", "-b", "384"], .ecdsaP384),
            ("ecdsa521", ["-t", "ecdsa", "-b", "521"], .ecdsaP521),
        ]
        for testCase in cases {
            for passphrase in ["", "correct horse ü"] {
                // Few KDF rounds keep debug-build tests fast; the default (16) is covered below.
                let (path, pub) = try TestSupport.generateKey(in: directory, name: "\(testCase.name)-\(passphrase.isEmpty ? "plain" : "enc")",
                                                              arguments: testCase.args + ["-a", "2"], passphrase: passphrase)
                let data = try Data(contentsOf: path)
                let info = SSHPrivateKeyParser.inspect(data)
                #expect(info.format == .openSSH)
                #expect(info.algorithm == testCase.algorithm)
                #expect(info.isEncrypted == !passphrase.isEmpty)

                let key: SSHParsedPrivateKey
                do {
                    key = try SSHPrivateKeyParser.parse(data, passphrase: passphrase.isEmpty ? nil : passphrase)
                } catch {
                    Issue.record("\(path.lastPathComponent): \(error)")
                    continue
                }
                #expect(key.algorithm == testCase.algorithm)
                #expect(key.comment == path.lastPathComponent)
                #expect(key.openSSHPublicKey == Self.publicKeyPrefix(pub))

                if !passphrase.isEmpty {
                    #expect(throws: SSHKeyFileError.passphraseRequired) { try SSHPrivateKeyParser.parse(data) }
                    #expect(throws: SSHKeyFileError.wrongPassphrase) { try SSHPrivateKeyParser.parse(data, passphrase: "nope") }
                }
            }
        }
    }

    @Test func defaultRoundsAndOtherCiphers() throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // Default: aes256-ctr with 16 bcrypt rounds.
        let ciphers: [[String]] = [[], ["-Z", "aes128-ctr", "-a", "2"], ["-Z", "aes256-cbc", "-a", "2"],
                                   ["-Z", "aes256-gcm@openssh.com", "-a", "2"], ["-Z", "aes128-gcm@openssh.com", "-a", "2"]]
        for (index, extra) in ciphers.enumerated() {
            let (path, pub) = try TestSupport.generateKey(in: directory, name: "k\(index)", arguments: ["-t", "ed25519"] + extra,
                                                          passphrase: "pass phrase")
            let data = try Data(contentsOf: path)
            let key = try SSHPrivateKeyParser.parse(data, passphrase: "pass phrase")
            #expect(key.openSSHPublicKey == Self.publicKeyPrefix(pub), "cipher \(extra)")
            #expect(throws: SSHKeyFileError.wrongPassphrase) { try SSHPrivateKeyParser.parse(data, passphrase: "pass phrasE") }
        }
    }

    @Test func rsaKeysInAllFormats() throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        // OpenSSH plain / encrypted (2048, 3072, 4096 bits) and unencrypted PEM (PKCS#1) / PKCS#8.
        let cases: [(name: String, args: [String], passphrase: String)] = [
            ("rsa", ["-t", "rsa", "-b", "2048"], ""),
            ("rsa-enc", ["-t", "rsa", "-b", "3072", "-a", "2"], "secret ü"),
            ("rsa4096", ["-t", "rsa", "-b", "4096", "-a", "2", "-Z", "aes256-gcm@openssh.com"], "x"),
            ("rsa-pem", ["-t", "rsa", "-b", "2048", "-m", "PEM"], ""),
            ("rsa-pkcs8", ["-t", "rsa", "-b", "2048", "-m", "PKCS8"], ""),
        ]
        for testCase in cases {
            let (path, pub) = try TestSupport.generateKey(in: directory, name: testCase.name, arguments: testCase.args,
                                                          passphrase: testCase.passphrase)
            let data = try Data(contentsOf: path)
            #expect(SSHPrivateKeyParser.inspect(data).algorithm == .rsa)
            #expect(SSHPrivateKeyParser.inspect(data).isEncrypted == !testCase.passphrase.isEmpty)
            if !testCase.passphrase.isEmpty {
                #expect(throws: SSHKeyFileError.passphraseRequired) { try SSHPrivateKeyParser.parse(data) }
                #expect(throws: SSHKeyFileError.wrongPassphrase) { try SSHPrivateKeyParser.parse(data, passphrase: "nope") }
            }
            let key = try SSHPrivateKeyParser.parse(data, passphrase: testCase.passphrase.isEmpty ? nil : testCase.passphrase)
            #expect(key.algorithm == .rsa)
            #expect(key.privateKey == nil)
            let rsa = try #require(key.rsaKey)
            #expect(key.openSSHPublicKey == Self.publicKeyPrefix(pub), "\(testCase.name)")
            let expectedFingerprint = String(try TestSupport.run("/usr/bin/ssh-keygen", ["-l", "-E", "sha256", "-f", path.path + ".pub"])
                .split(separator: " ")[1])
            #expect(key.fingerprint == expectedFingerprint)
            // rsa-sha2-256/512 signatures verify with the public key (PKCS#1 v1.5).
            for algorithm in SSHRSASignatureAlgorithm.allCases {
                let message = Data("payload \(testCase.name)".utf8)
                let blob = try rsa.signatureBlob(for: message, algorithm: algorithm)
                var reader = SSHWireReader(blob)
                #expect(try reader.readUTF8String() == algorithm.rawValue)
                let signature = try reader.readString()
                #expect(reader.isAtEnd)
                #expect(signature.count == (rsa.bitCount + 7) / 8)
                let publicKey = try #require(SecKeyCopyPublicKey(rsa.secKey))
                #expect(SecKeyVerifySignature(publicKey, algorithm.secKeyAlgorithm, message as CFData, Data(signature) as CFData, nil))
            }
        }
        // Encrypted PEM stays unsupported, with a conversion hint.
        let (encryptedPEM, _) = try TestSupport.generateKey(in: directory, name: "rsa-pem-enc",
                                                            arguments: ["-t", "rsa", "-b", "2048", "-m", "PEM"], passphrase: "secret")
        #expect(throws: (any Error).self) { try SSHPrivateKeyParser.parse(Data(contentsOf: encryptedPEM), passphrase: "secret") }
    }

    @Test func dsaIsReportedAsUnsupported() throws {
        let pem = "-----BEGIN DSA PRIVATE KEY-----\nAAAA\n-----END DSA PRIVATE KEY-----\n"
        #expect(throws: SSHKeyFileError.unsupportedKeyType(.dsa)) { try SSHPrivateKeyParser.parse(Data(pem.utf8)) }
        let error = BucketeerSSH.SSHTunnel.mapKeyError(.unsupportedKeyType(.dsa), path: "/Users/x/.ssh/id_dsa")
        #expect(error.errorDescription == "DSA keys aren’t supported, use an Ed25519, ECDSA or RSA key")
    }

    @Test func bigIntegerAndDERHelpers() {
        // Used for the RSA CRT parameters (dP, dQ) of OpenSSH keys.
        #expect(BigUInt.mod([0x01, 0x00, 0x01], [0x03]) == [0x02])  // 65537 mod 3
        #expect(BigUInt.mod([0x12, 0x34, 0x56, 0x78, 0x9a], [0x01, 0x00]) == [0x9a])
        #expect(BigUInt.mod([0x05], [0x07]) == [0x05])
        #expect(BigUInt.subtract([0x01, 0x00], [0x01]) == [0xff])
        #expect(DER.integer([0x80]) == [0x02, 0x02, 0x00, 0x80])
        #expect(DER.integer([0x00, 0x00, 0x7f]) == [0x02, 0x01, 0x7f])
        #expect(DER.encodeLength(300) == [0x82, 0x01, 0x2c])
        var writer = SSHWireWriter()
        writer.writeMPInt([0x00, 0x80])
        #expect(writer.bytes == [0, 0, 0, 2, 0x00, 0x80])
    }

    @Test func pemAndPKCS8ECDSA() throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for (bits, algorithm) in [("256", SSHKeyAlgorithm.ecdsaP256), ("384", .ecdsaP384), ("521", .ecdsaP521)] {
            for format in ["PEM", "PKCS8"] {
                let (path, pub) = try TestSupport.generateKey(in: directory, name: "ec\(bits)\(format)",
                                                              arguments: ["-t", "ecdsa", "-b", bits, "-m", format])
                let data = try Data(contentsOf: path)
                let info = SSHPrivateKeyParser.inspect(data)
                #expect(info.format == (format == "PEM" ? .pemEC : .pkcs8))
                let key = try SSHPrivateKeyParser.parse(data)
                #expect(key.algorithm == algorithm)
                #expect(key.openSSHPublicKey == Self.publicKeyPrefix(pub))
            }
        }
    }

    @Test func pkcs8Ed25519() throws {
        let key = Curve25519.Signing.PrivateKey()
        let der = Data([0x30, 0x2e, 0x02, 0x01, 0x00, 0x30, 0x05, 0x06, 0x03, 0x2b, 0x65, 0x70, 0x04, 0x22, 0x04, 0x20]) + key.rawRepresentation
        let pem = "-----BEGIN PRIVATE KEY-----\n\(der.base64EncodedString())\n-----END PRIVATE KEY-----\n"
        let parsed = try SSHPrivateKeyParser.parse(Data(pem.utf8))
        #expect(parsed.algorithm == .ed25519)
        #expect(parsed.publicKey == NIOSSHPrivateKey(ed25519Key: key).publicKey)
    }

    @Test func garbageAndOtherFormats() {
        #expect(throws: SSHKeyFileError.invalidFormat("Not a private key file")) { try SSHPrivateKeyParser.parse(Data("hello".utf8)) }
        let putty = Data("PuTTY-User-Key-File-3: ssh-ed25519\nEncryption: none\n".utf8)
        #expect(SSHPrivateKeyParser.inspect(putty).format == .putty)
        #expect(throws: (any Error).self) { try SSHPrivateKeyParser.parse(putty) }
        let encryptedPKCS8 = Data("-----BEGIN ENCRYPTED PRIVATE KEY-----\nAAAA\n-----END ENCRYPTED PRIVATE KEY-----\n".utf8)
        #expect(SSHPrivateKeyParser.inspect(encryptedPKCS8).isEncrypted)
        #expect(throws: (any Error).self) { try SSHPrivateKeyParser.parse(encryptedPKCS8) }
    }

    @Test func fingerprintMatchesSSHKeygen() throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        for args in [["-t", "ed25519"], ["-t", "ecdsa", "-b", "384"]] {
            let (path, _) = try TestSupport.generateKey(in: directory, name: "fp\(args.count)\(args.last!)", arguments: args)
            let output = try TestSupport.run("/usr/bin/ssh-keygen", ["-l", "-E", "sha256", "-f", path.path + ".pub"])
            let expected = String(output.split(separator: " ")[1])
            let key = try SSHPrivateKeyParser.parse(Data(contentsOf: path))
            #expect(key.fingerprint == expected)
            #expect(SSHHostKeyInfo(try #require(key.publicKey)).fingerprintSHA256 == expected)
        }
    }
}
