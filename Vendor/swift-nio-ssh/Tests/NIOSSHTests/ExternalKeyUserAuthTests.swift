//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftNIO open source project
//
// Copyright (c) 2026 Apple Inc. and the SwiftNIO project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftNIO project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//

// BUCKETEER PATCH (external signer): tests for `NIOSSHUserAuthenticationOffer.Offer.ExternalKey`.

import Crypto
import NIOCore
import NIOEmbedded
import XCTest

@testable import NIOSSH

/// Signs like an external agent would, using an in-memory key: returns `string format, string signature`.
private func externalKey(for key: NIOSSHPrivateKey, signed: @escaping @Sendable (ByteBuffer) -> Void = { _ in })
    -> NIOSSHUserAuthenticationOffer.Offer.ExternalKey
{
    var blob = ByteBuffer()
    blob.writeSSHHostKey(key.publicKey)
    return .init(algorithm: String(key.hostKeyAlgorithms[0]), publicKeyBlob: blob) { data, eventLoop in
        signed(data)
        let backing: NIOSSHSignature.BackingSignature
        do {
            switch key.backingKey {
            case .ed25519(let k): backing = .ed25519(.data(try k.signature(for: data.readableBytesView)))
            case .ecdsaP256(let k): backing = .ecdsaP256(try k.signature(for: data.readableBytesView))
            case .ecdsaP384(let k): backing = .ecdsaP384(try k.signature(for: data.readableBytesView))
            case .ecdsaP521(let k): backing = .ecdsaP521(try k.signature(for: data.readableBytesView))
            #if canImport(Darwin)
            case .secureEnclaveP256(let k): backing = .ecdsaP256(try k.signature(for: data.readableBytesView))
            #endif
            }
        } catch {
            return eventLoop.makeFailedFuture(error)
        }
        var signature = ByteBuffer()
        signature.writeSSHSignature(NIOSSHSignature(backingSignature: backing))
        return eventLoop.makeSucceededFuture(signature)
    }
}

private final class ExternalKeyClientAuth: NIOSSHClientUserAuthenticationDelegate {
    private var key: NIOSSHUserAuthenticationOffer.Offer.ExternalKey?

    init(_ key: NIOSSHUserAuthenticationOffer.Offer.ExternalKey) {
        self.key = key
    }

    func nextAuthenticationType(
        availableMethods: NIOSSHAvailableUserAuthenticationMethods,
        nextChallengePromise: EventLoopPromise<NIOSSHUserAuthenticationOffer?>
    ) {
        guard availableMethods.contains(.publicKey), let key = self.key else {
            nextChallengePromise.succeed(nil)
            return
        }
        self.key = nil
        nextChallengePromise.succeed(.init(username: "foo", serviceName: "ssh-connection", offer: .externalKey(key)))
    }
}

private struct TestError: Error {}

private final class Counter: @unchecked Sendable {  // Only used on an EmbeddedEventLoop.
    var value = 0
}

final class ExternalKeyUserAuthTests: XCTestCase {
    private var sessionID: ByteBuffer {
        var buffer = ByteBuffer()
        buffer.writeBytes(Array(repeating: UInt8(0x42), count: 32))
        return buffer
    }

    private let keys: [NIOSSHPrivateKey] = [
        .init(ed25519Key: .init()), .init(p256Key: .init()), .init(p384Key: .init()), .init(p521Key: .init()),
    ]

    func testPayloadMatchesInMemoryKeyPayload() throws {
        for key in self.keys {
            var blob = ByteBuffer()
            blob.writeSSHHostKey(key.publicKey)
            let external = UserAuthSignablePayload(
                sessionIdentifier: self.sessionID,
                userName: "foo",
                serviceName: "ssh-connection",
                algorithm: String(key.hostKeyAlgorithms[0]),
                publicKeyBlob: blob
            )
            let inMemory = UserAuthSignablePayload(
                sessionIdentifier: self.sessionID,
                userName: "foo",
                serviceName: "ssh-connection",
                publicKey: key.publicKey
            )
            XCTAssertEqual(external.bytes, inMemory.bytes)
        }
    }

    func testRSAPayloadUsesTheSignatureAlgorithmName() throws {
        var blob = ByteBuffer()
        blob.writeSSHString("ssh-rsa".utf8)
        blob.writeBytes([0, 0, 0, 1, 3, 0, 0, 0, 1, 7])
        var payload = UserAuthSignablePayload(
            sessionIdentifier: self.sessionID,
            userName: "foo",
            serviceName: "ssh-connection",
            algorithm: "rsa-sha2-512",
            publicKeyBlob: blob
        ).bytes
        XCTAssertEqual(payload.readSSHString(), self.sessionID)
        XCTAssertEqual(payload.readInteger(as: UInt8.self), 50)
        XCTAssertEqual(payload.readSSHString().map { String(buffer: $0) }, "foo")
        XCTAssertEqual(payload.readSSHString().map { String(buffer: $0) }, "ssh-connection")
        XCTAssertEqual(payload.readSSHString().map { String(buffer: $0) }, "publickey")
        XCTAssertEqual(payload.readSSHBoolean(), true)
        XCTAssertEqual(payload.readSSHString().map { String(buffer: $0) }, "rsa-sha2-512")
        XCTAssertEqual(payload.readSSHString(), blob)
        XCTAssertEqual(payload.readableBytes, 0)
    }

    func testSignedRequestRoundTripsAndVerifies() throws {
        let loop = EmbeddedEventLoop()
        for key in self.keys {
            let offer = NIOSSHUserAuthenticationOffer(
                username: "foo",
                serviceName: "ssh-connection",
                offer: .externalKey(externalKey(for: key))
            )
            let request = try SSHMessage.UserAuthRequestMessage.make(
                request: offer,
                sessionID: self.sessionID,
                eventLoop: loop
            ).wait()

            // On the wire it is a normal signed public key request that NIOSSH (as a server) accepts.
            var buffer = ByteBuffer()
            buffer.writeSSHMessage(.userAuthRequest(request))
            guard case .some(.userAuthRequest(let parsed)) = try buffer.readSSHMessage(),
                case .publicKey(.known(key: let parsedKey, signature: .some(let signature))) = parsed.method
            else {
                XCTFail("Unexpected message for \(key.hostKeyAlgorithms)")
                continue
            }
            XCTAssertEqual(parsed.username, "foo")
            XCTAssertEqual(parsed.service, "ssh-connection")
            XCTAssertEqual(parsedKey, key.publicKey)
            let payload = UserAuthSignablePayload(
                sessionIdentifier: self.sessionID,
                userName: "foo",
                serviceName: "ssh-connection",
                publicKey: key.publicKey
            )
            XCTAssertTrue(parsedKey.isValidSignature(signature, for: payload))
        }
    }

    func testSignatureWithTheWrongFormatIsRejected() throws {
        let loop = EmbeddedEventLoop()
        var blob = ByteBuffer()
        blob.writeSSHString("ssh-rsa".utf8)
        let key = NIOSSHUserAuthenticationOffer.Offer.ExternalKey(algorithm: "rsa-sha2-256", publicKeyBlob: blob) {
            _,
            eventLoop in
            var signature = ByteBuffer()
            signature.writeSSHString("ssh-rsa".utf8)  // SHA-1 signature: not what was asked for.
            signature.writeSSHString([1, 2, 3])
            return eventLoop.makeSucceededFuture(signature)
        }
        let offer = NIOSSHUserAuthenticationOffer(username: "foo", serviceName: "", offer: .externalKey(key))
        XCTAssertThrowsError(
            try SSHMessage.UserAuthRequestMessage.make(request: offer, sessionID: self.sessionID, eventLoop: loop).wait()
        ) { error in
            XCTAssertEqual((error as? NIOSSHError)?.type, .invalidUserAuthSignature)
        }
    }

    func testSignerErrorsPropagate() throws {
        let loop = EmbeddedEventLoop()
        let key = NIOSSHUserAuthenticationOffer.Offer.ExternalKey(algorithm: "ssh-ed25519", publicKeyBlob: ByteBuffer()) {
            _,
            eventLoop in
            eventLoop.makeFailedFuture(TestError())
        }
        let offer = NIOSSHUserAuthenticationOffer(username: "foo", serviceName: "", offer: .externalKey(key))
        XCTAssertThrowsError(
            try SSHMessage.UserAuthRequestMessage.make(request: offer, sessionID: self.sessionID, eventLoop: loop).wait()
        ) { error in
            XCTAssertTrue(error is TestError)
        }
    }

    func testEndToEndAuthentication() throws {
        for key in self.keys {
            let channel = BackToBackEmbeddedChannel()
            defer { try? channel.finish() }
            let signed = Counter()
            var harness = TestHarness()
            harness.clientAuthDelegate = ExternalKeyClientAuth(externalKey(for: key) { _ in signed.value += 1 })
            harness.serverAuthDelegate = ExpectPublicKeyAuth(key.publicKey)

            XCTAssertNoThrow(try channel.configureWithHarness(harness))
            XCTAssertNoThrow(try channel.activate())
            XCTAssertNoThrow(try channel.interactInMemory())
            XCTAssertEqual(signed.value, 1)

            _ = try channel.createNewChannel()
            XCTAssertNoThrow(try channel.interactInMemory())
            XCTAssertEqual(channel.activeServerChannels.count, 1)
        }
    }
}
