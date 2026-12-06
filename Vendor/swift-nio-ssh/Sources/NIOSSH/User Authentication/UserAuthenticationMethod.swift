//===----------------------------------------------------------------------===//
//
// This source file is part of the SwiftNIO open source project
//
// Copyright (c) 2020 Apple Inc. and the SwiftNIO project authors
// Licensed under Apache License v2.0
//
// See LICENSE.txt for license information
// See CONTRIBUTORS.txt for the list of SwiftNIO project authors
//
// SPDX-License-Identifier: Apache-2.0
//
//===----------------------------------------------------------------------===//
import NIOCore

/// The user authentication modes available at this point in time.
///
/// User authentication in SSH proceeds in a dynamic fashion, and it is possible to require multiple forms
/// of authentication sequentially, or to be able to accept one of many forms.
public struct NIOSSHAvailableUserAuthenticationMethods: OptionSet, Sendable {
    public var rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    /// Public key authentication is acceptable.
    public static let publicKey: NIOSSHAvailableUserAuthenticationMethods = .init(rawValue: 1 << 0)

    /// Password-based authentication is acceptable.
    public static let password: NIOSSHAvailableUserAuthenticationMethods = .init(rawValue: 1 << 1)

    /// Host-based authentication is acceptable.
    public static let hostBased: NIOSSHAvailableUserAuthenticationMethods = .init(rawValue: 1 << 2)

    /// A short-hand for all supported authentication types.
    public static let all: NIOSSHAvailableUserAuthenticationMethods = [.publicKey, .password, .hostBased]
}

extension NIOSSHAvailableUserAuthenticationMethods {
    internal init(_ message: SSHMessage.UserAuthFailureMessage) {
        self = .init()

        for message in message.authentications {
            switch message {
            case "publickey":
                self.insert(.publicKey)
            case "password":
                self.insert(.password)
            case "hostbased":
                self.insert(.hostBased)
            default:
                // This is an unknown method, which we ignore.
                break
            }
        }
    }

    internal var strings: [Substring] {
        guard self != .init() else {
            return []
        }

        // We need an array.
        var methods = [Substring]()
        methods.reserveCapacity(3)

        if self.contains(.password) {
            methods.append("password")
        }
        if self.contains(.publicKey) {
            methods.append("publickey")
        }
        if self.contains(.hostBased) {
            methods.append("hostbased")
        }

        return methods
    }
}

extension NIOSSHAvailableUserAuthenticationMethods: Hashable {}

/// A specific request for user authentication. This type is the one observed from the server side. The
/// associated client side type is ``NIOSSHUserAuthenticationOffer``.
public struct NIOSSHUserAuthenticationRequest: Sendable {
    /// The username for which the client would like to authenticate.
    public var username: String

    /// The specific authentication request.
    public var request: Request

    public init(username: String, serviceName: String, request: Request) {
        self.username = username
        self.request = request
    }
}

extension NIOSSHUserAuthenticationRequest {
    /// ``NIOSSHUserAuthenticationRequest/Request-swift.enum`` describes the kind of authentication attempt the client is making.
    public enum Request: Sendable {
        /// The client would like to perform public key authentication.
        case publicKey(PublicKey)

        /// The client would like to perform password authentication.
        case password(Password)

        /// The client would like to perform host-based authentication.
        ///
        /// This method is currently unsupported by ``NIOSSH``.
        case hostBased(HostBased)

        /// The client believes it does not need authentication.
        case none
    }
}

extension NIOSSHUserAuthenticationRequest.Request {
    /// Information provided by the client when attempting to perform a public-key authentication.
    public struct PublicKey: Sendable {
        /// The user's public key.
        public var publicKey: NIOSSHPublicKey

        public init(publicKey: NIOSSHPublicKey) {
            self.publicKey = publicKey
        }
    }

    /// Information provided by the client when attempting to perform password-based authentication.
    public struct Password: Sendable {
        /// The user's password.
        public var password: String

        public init(password: String) {
            self.password = password
        }
    }

    /// Information provided by the client when attempting to perform host-based authentication.
    ///
    /// This method is currently unsupported by ``NIOSSH``.
    public struct HostBased: Sendable {
        init() {
            fatalError("PublicKeyRequest is currently unimplemented")
        }
    }
}

extension NIOSSHUserAuthenticationRequest: Hashable {}

extension NIOSSHUserAuthenticationRequest.Request: Hashable {}

extension NIOSSHUserAuthenticationRequest.Request.PublicKey: Hashable {}

extension NIOSSHUserAuthenticationRequest.Request.Password: Hashable {}

extension NIOSSHUserAuthenticationRequest.Request.HostBased: Hashable {}

/// A specific offer of user authentication. This type is the one used on the client side. The
/// associated server side type is ``NIOSSHUserAuthenticationRequest``.
public struct NIOSSHUserAuthenticationOffer: Sendable {
    /// The username for which the client would like to authenticate.
    public var username: String

    /// The specific authentication offer.
    public var offer: Offer

    public init(username: String, serviceName: String, offer: Offer) {
        self.username = username
        self.offer = offer
    }
}

extension NIOSSHUserAuthenticationOffer {
    /// ``NIOSSHUserAuthenticationOffer/Offer-swift.enum`` describes the kind of authentication offer the client is making.
    public enum Offer: Sendable {
        /// The client would like to perform private key authentication.
        case privateKey(PrivateKey)

        /// The client would like to perform password authentication.
        case password(Password)

        /// The client would like to perform host-based authentication.
        ///
        /// This method is currently unsupported by ``NIOSSH``.
        case hostBased(HostBased)

        /// The client believes it does not need authentication.
        case none

        // BUCKETEER PATCH (external signer): begin
        /// The client would like to perform public key authentication with a key whose private part
        /// is held elsewhere (an SSH agent, a hardware token, the system keychain, ...).
        ///
        /// ``NIOSSH`` builds the data to be signed (RFC 4252 § 7) and asks the
        /// ``NIOSSHUserAuthenticationOffer/Offer-swift.enum/ExternalKey`` to sign it.
        case externalKey(ExternalKey)
        // BUCKETEER PATCH (external signer): end
    }
}

extension NIOSSHUserAuthenticationOffer.Offer {
    /// Information provided by the client when attempting to perform private key authentication.
    public struct PrivateKey: Sendable {
        /// The client's private key.
        ///
        /// This is not sent to the server, but is used by ``NIOSSH`` to respond to auth challenges.
        public var privateKey: NIOSSHPrivateKey

        /// The client's public key.
        ///
        /// This is sent to the server.
        public var publicKey: NIOSSHPublicKey

        public init(privateKey: NIOSSHPrivateKey) {
            self.privateKey = privateKey
            self.publicKey = privateKey.publicKey
        }

        public init(privateKey: NIOSSHPrivateKey, certifiedKey: NIOSSHCertifiedPublicKey) {
            self.privateKey = privateKey
            self.publicKey = NIOSSHPublicKey(certifiedKey)
        }
    }

    /// Information provided by the client when attempting to perform password-based authentication.
    public struct Password: Sendable {
        /// The client's password.
        public var password: String

        public init(password: String) {
            self.password = password
        }
    }

    /// Information provided by the client when attempting to perform host-based authentication.
    ///
    /// This method is currently unsupported by ``NIOSSH``.
    public struct HostBased: Sendable {
        init() {
            fatalError("PublicKeyRequest is currently unimplemented")
        }
    }
}

// BUCKETEER PATCH (external signer): begin
extension NIOSSHUserAuthenticationOffer.Offer {
    /// A public key whose signatures are produced outside of ``NIOSSH``, e.g. by an SSH agent.
    ///
    /// The key is described by its SSH wire-format public key blob (RFC 4253 § 6.6, the base64 part of an
    /// `authorized_keys` line) and the public key algorithm name used in the authentication request. For most keys
    /// the algorithm name is the key type (`ssh-ed25519`, `ecdsa-sha2-nistp256`, ...). RSA keys (`ssh-rsa` blobs)
    /// use `rsa-sha2-256` or `rsa-sha2-512` (RFC 8332).
    ///
    /// The signer receives the exact bytes to sign (session identifier, `SSH_MSG_USERAUTH_REQUEST`, user name,
    /// service, `"publickey"`, `TRUE`, algorithm name, public key blob) and must return the SSH signature blob:
    ///
    ///     string    signature format identifier (must equal `algorithm`)
    ///     string    signature
    ///
    /// which is what an SSH agent returns in `SSH_AGENT_SIGN_RESPONSE`. A signer that fails its future fails the
    /// authentication attempt with that error; a blob of the wrong shape fails it with
    /// ``NIOSSHError/ErrorType-swift.struct/invalidUserAuthSignature``.
    public struct ExternalKey: Sendable {
        /// The public key algorithm name sent to the server and covered by the signature.
        public var algorithm: String

        /// The SSH wire-format public key blob sent to the server.
        public var publicKeyBlob: ByteBuffer

        /// Signs the user authentication payload. Called on the connection's event loop.
        public var sign: @Sendable (_ dataToSign: ByteBuffer, _ eventLoop: EventLoop) -> EventLoopFuture<ByteBuffer>

        public init(
            algorithm: String,
            publicKeyBlob: ByteBuffer,
            sign: @escaping @Sendable (_ dataToSign: ByteBuffer, _ eventLoop: EventLoop) -> EventLoopFuture<ByteBuffer>
        ) {
            self.algorithm = algorithm
            self.publicKeyBlob = publicKeyBlob
            self.sign = sign
        }

        /// Creates an external key whose signer is an `async` function.
        @available(macOS 10.15, iOS 13, tvOS 13, watchOS 6, *)
        public init(
            algorithm: String,
            publicKeyBlob: ByteBuffer,
            sign: @escaping @Sendable (_ dataToSign: ByteBuffer) async throws -> ByteBuffer
        ) {
            self.init(algorithm: algorithm, publicKeyBlob: publicKeyBlob) { data, eventLoop in
                let promise = eventLoop.makePromise(of: ByteBuffer.self)
                promise.completeWithTask { try await sign(data) }
                return promise.futureResult
            }
        }
    }
}

extension SSHMessage.UserAuthRequestMessage {
    /// Builds the request for `request`, asking an external signer for the signature when needed.
    static func make(
        request: NIOSSHUserAuthenticationOffer,
        sessionID: ByteBuffer,
        eventLoop: EventLoop
    ) -> EventLoopFuture<SSHMessage.UserAuthRequestMessage> {
        guard case .externalKey(let externalKey) = request.offer else {
            return eventLoop.makeCompletedFuture { try Self(request: request, sessionID: sessionID) }
        }
        let username = request.username
        let service = "ssh-connection"
        let dataToSign = UserAuthSignablePayload(
            sessionIdentifier: sessionID,
            userName: username,
            serviceName: service,
            algorithm: externalKey.algorithm,
            publicKeyBlob: externalKey.publicKeyBlob
        )
        return externalKey.sign(dataToSign.bytes, eventLoop).hop(to: eventLoop).flatMapThrowing { signature in
            try Self(username: username, service: service, externalKey: externalKey, signature: signature)
        }
    }

    /// A signed public key request for an external key. Checks the shape of the signature blob.
    init(username: String, service: String, externalKey: NIOSSHUserAuthenticationOffer.Offer.ExternalKey,
         signature: ByteBuffer) throws {
        var reader = signature
        guard let format = reader.readSSHString(), reader.readSSHString() != nil, reader.readableBytes == 0,
            format.readableBytesView.elementsEqual(externalKey.algorithm.utf8)
        else {
            throw NIOSSHError.invalidUserAuthSignature
        }
        self.init(
            username: username,
            service: service,
            method: .publicKey(
                .external(algorithm: externalKey.algorithm, publicKeyBlob: externalKey.publicKeyBlob, signature: signature)
            )
        )
    }
}
// BUCKETEER PATCH (external signer): end

extension SSHMessage.UserAuthRequestMessage {
    init(request: NIOSSHUserAuthenticationOffer, sessionID: ByteBuffer) throws {
        // We only ever ask for the ssh-connection service.
        self.username = request.username
        self.service = "ssh-connection"

        switch request.offer {
        case .privateKey(let privateKeyRequest):
            let dataToSign = UserAuthSignablePayload(
                sessionIdentifier: sessionID,
                userName: self.username,
                serviceName: self.service,
                publicKey: privateKeyRequest.publicKey
            )
            let signature = try privateKeyRequest.privateKey.sign(dataToSign)
            self.method = .publicKey(.known(key: privateKeyRequest.publicKey, signature: signature))
        case .password(let passwordRequest):
            self.method = .password(passwordRequest.password)
        case .hostBased:
            fatalError("Unsupported")
        case .none:
            self.method = .none
        case .externalKey:  // BUCKETEER PATCH (external signer): signed asynchronously, see `make`.
            preconditionFailure("External keys are signed by SSHMessage.UserAuthRequestMessage.make")
        }
    }
}

/// The outcome of a user authentication attempt.
public enum NIOSSHUserAuthenticationOutcome: Sendable {
    /// The authentication attempt succeeded and the client is authenticated.
    case success

    /// The authentication attempt partially succeeded, but additional authentication is required.
    ///
    /// The additional authentication requirements are described in `remainingMethods`.
    case partialSuccess(remainingMethods: NIOSSHAvailableUserAuthenticationMethods)

    /// The authentication attempt failed.
    case failure
}

enum NIOSSHUserAuthenticationResponseMessage {
    case success
    case failure(SSHMessage.UserAuthFailureMessage)
    case publicKeyOK(SSHMessage.UserAuthPKOKMessage)
    case disconnect(SSHMessage.DisconnectMessage)
}

extension NIOSSHUserAuthenticationResponseMessage {
    init(_ outcome: NIOSSHUserAuthenticationOutcome, supportedMethods: NIOSSHAvailableUserAuthenticationMethods) {
        switch outcome {
        case .success:
            self = .success
        case .partialSuccess(remainingMethods: let remaining):
            let message = SSHMessage.UserAuthFailureMessage(authentications: remaining.strings, partialSuccess: true)
            self = .failure(message)
        case .failure:
            let message = SSHMessage.UserAuthFailureMessage(
                authentications: supportedMethods.strings,
                partialSuccess: false
            )
            self = .failure(message)
        }
    }
}
