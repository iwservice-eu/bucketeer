import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import Security
import Testing
@testable import BucketeerSSH

/// Server-side user auth that accepts a fixed set of public keys (`ssh-ed25519 AAAA…`) and records the offers.
/// NIOSSH verifies the signature over the session-bound payload before asking this delegate.
final class AcceptKeysDelegate: NIOSSHServerUserAuthenticationDelegate, @unchecked Sendable {
    let accepted: Set<String>
    let offers = LockedBox<[String]>([])

    init(accepted: [String]) { self.accepted = Set(accepted) }

    var supportedAuthenticationMethods: NIOSSHAvailableUserAuthenticationMethods { .publicKey }

    func requestReceived(request: NIOSSHUserAuthenticationRequest,
                         responsePromise: EventLoopPromise<NIOSSHUserAuthenticationOutcome>) {
        guard case .publicKey(let publicKey) = request.request else {
            responsePromise.succeed(.failure)
            return
        }
        let line = String(openSSHPublicKey: publicKey.publicKey)
        offers.value.append(line)
        responsePromise.succeed(accepted.contains(line) ? .success : .failure)
    }
}

/// An in-process NIOSSH server on 127.0.0.1 (public key auth only; Ed25519 / ECDSA client keys).
struct LocalSSHServer {
    let channel: any Channel
    let delegate: AcceptKeysDelegate
    var port: Int { channel.localAddress?.port ?? 0 }

    static func start(accepting keys: [String]) async throws -> LocalSSHServer {
        let delegate = AcceptKeysDelegate(accepted: keys)
        let hostKey = NIOSSHPrivateKey(ed25519Key: .init())
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    let handler = NIOSSHHandler(role: .server(.init(hostKeys: [hostKey], userAuthDelegate: delegate)),
                                                allocator: channel.allocator, inboundChildChannelInitializer: nil)
                    try channel.pipeline.syncOperations.addHandler(handler)
                    try channel.pipeline.syncOperations.addHandler(CloseOnErrorHandler())
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        return LocalSSHServer(channel: channel, delegate: delegate)
    }

    func stop() async { try? await channel.close() }
}

/// A minimal agent on a unix socket: lists fixed identities and answers sign requests with `signResponse`.
final class FakeAgentHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    let identities: [SSHAgentIdentity]
    /// nil = SSH_AGENT_FAILURE.
    let signResponse: (@Sendable (Data) -> Data?)
    private var buffer = ByteBuffer()

    init(identities: [SSHAgentIdentity], signResponse: @escaping @Sendable (Data) -> Data?) {
        self.identities = identities
        self.signResponse = signResponse
    }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var incoming = unwrapInboundIn(data)
        buffer.writeBuffer(&incoming)
        while let length = buffer.getInteger(at: buffer.readerIndex, as: UInt32.self),
              buffer.readableBytes >= 4 + Int(length) {
            buffer.moveReaderIndex(forwardBy: 4)
            let payload = Data(buffer.readBytes(length: Int(length)) ?? [])
            var writer = SSHWireWriter()
            switch payload.first {
            case SSHAgentProtocol.requestIdentities:
                writer.writeByte(SSHAgentProtocol.identitiesAnswer)
                writer.writeUInt32(UInt32(identities.count))
                for identity in identities {
                    writer.writeString(Array(identity.publicKeyBlob))
                    writer.writeString(identity.comment)
                }
            case SSHAgentProtocol.signRequest:
                var reader = SSHWireReader(payload.dropFirst())
                _ = try? reader.readString()
                if let data = try? reader.readString(), let signature = signResponse(Data(data)) {
                    writer.writeByte(SSHAgentProtocol.signResponse)
                    writer.writeString(Array(signature))
                } else {
                    writer.writeByte(SSHAgentProtocol.failure)
                }
            default:
                writer.writeByte(SSHAgentProtocol.failure)
            }
            context.writeAndFlush(wrapOutboundOut(ByteBuffer(bytes: SSHAgentProtocol.frame(writer.bytes))), promise: nil)
        }
    }
}

struct FakeAgent {
    let channel: any Channel
    let directory: URL
    let socketPath: String

    static func start(identities: [SSHAgentIdentity], signResponse: @escaping @Sendable (Data) -> Data?) async throws -> FakeAgent {
        let directory = try TestSupport.temporaryDirectory()
        let path = directory.appendingPathComponent("fake.sock").path
        let channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(FakeAgentHandler(identities: identities, signResponse: signResponse))
                }
            }
            .bind(unixDomainSocketPath: path).get()
        return FakeAgent(channel: channel, directory: directory, socketPath: path)
    }

    func stop() async {
        try? await channel.close()
        try? FileManager.default.removeItem(at: directory)
    }
}

@Suite("Agent authentication (local NIOSSH server)", .serialized)
struct AgentAuthenticationTests {
    static func tunnel(_ authentication: SSHAuthenticationMethod, port: Int, user: String = "u") -> SSHTunnel {
        var options = SSHTunnelOptions()
        options.connectTimeout = 5
        options.handshakeTimeout = 10
        return SSHTunnel(configuration: SSHTunnelConfiguration(hops: [SSHHop(host: "127.0.0.1", port: port, username: user,
                                                                             authentication: authentication)]),
                         credentials: StaticSSHCredentials(), hostKeyTrust: RecordingTrust(), options: options)
    }

    @Test func agentKeysAreOfferedInOrderUntilOneIsAccepted() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (stranger, _) = try TestSupport.generateKey(in: directory, name: "stranger", arguments: ["-t", "ed25519"])
        let (accepted, acceptedPub) = try TestSupport.generateKey(in: directory, name: "accepted", arguments: ["-t", "ecdsa", "-b", "256"])
        let agent = try TestAgent()
        defer { agent.stop() }
        try agent.add(stranger.path)
        try agent.add(accepted.path)

        let server = try await LocalSSHServer.start(accepting: [PrivateKeyParsingTests.publicKeyPrefix(acceptedPub)])
        let tunnel = Self.tunnel(.agent(.custom(path: agent.socketPath)), port: server.port)
        try await tunnel.start()
        #expect(await tunnel.state == .connected)
        #expect(server.delegate.offers.value.count == 2)
        #expect(await tunnel.hopSummaries.first?.message == "connected to 127.0.0.1 as u (agent key accepted)")
        await tunnel.stop()

        // With a fingerprint, only that key is offered.
        let fingerprint = try SSHPrivateKeyParser.parse(Data(contentsOf: accepted)).fingerprint
        server.delegate.offers.value = []
        let selected = Self.tunnel(.agent(.custom(path: agent.socketPath), keyFingerprint: fingerprint), port: server.port)
        try await selected.start()
        #expect(server.delegate.offers.value == [PrivateKeyParsingTests.publicKeyPrefix(acceptedPub)])
        await selected.stop()
        await server.stop()
    }

    @Test func rejectedAgentKeys() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (first, _) = try TestSupport.generateKey(in: directory, name: "one", arguments: ["-t", "ed25519"])
        let (second, _) = try TestSupport.generateKey(in: directory, name: "two", arguments: ["-t", "ecdsa", "-b", "384"])
        let agent = try TestAgent()
        defer { agent.stop() }
        try agent.add(first.path)
        try agent.add(second.path)
        let server = try await LocalSSHServer.start(accepting: [])
        let tunnel = Self.tunnel(.agent(.custom(path: agent.socketPath)), port: server.port, user: "deploy")
        do {
            try await tunnel.start()
            Issue.record("Expected authenticationRejected")
        } catch {
            #expect(error == .authenticationRejected(host: "127.0.0.1", username: "deploy", method: .agent, keyCount: 2))
            #expect(error.errorDescription == "127.0.0.1 accepted none of the 2 agent keys for “deploy”")
            #expect(!error.isRetryable)
        }
        #expect(server.delegate.offers.value.count == 2)
        await tunnel.stop()
        await server.stop()
    }

    @Test func agentThatRefusesToSign() async throws {
        let key = Curve25519.Signing.PrivateKey()
        let line = String(openSSHPublicKey: NIOSSHPrivateKey(ed25519Key: key).publicKey)
        let blob = try #require(Data(base64Encoded: String(line.split(separator: " ")[1])))
        let identity = SSHAgentIdentity(publicKeyBlob: blob, comment: "locked-key")
        let server = try await LocalSSHServer.start(accepting: [line])

        // SSH_AGENT_FAILURE (request declined in 1Password, agent locked meanwhile).
        let refusing = try await FakeAgent.start(identities: [identity]) { _ in nil }
        let tunnel = Self.tunnel(.agent(.custom(path: refusing.socketPath)), port: server.port)
        do {
            try await tunnel.start()
            Issue.record("Expected agentSigningFailed")
        } catch {
            guard case .agentSigningFailed(let path, let details) = error else { Issue.record("\(error)"); return }
            #expect(path == refusing.socketPath)
            #expect(details.contains("locked-key"))
            #expect(error.errorDescription == "the SSH agent refused to sign in with the key")
            #expect(!error.isRetryable)
        }
        await tunnel.stop()
        await refusing.stop()

        // A signature in the wrong format (e.g. SHA-1 `ssh-rsa`) is reported, not sent.
        let wrongFormat = try await FakeAgent.start(identities: [identity]) { _ in
            var writer = SSHWireWriter()
            writer.writeString("ssh-rsa")
            writer.writeString([1, 2, 3])
            return writer.data
        }
        let second = Self.tunnel(.agent(.custom(path: wrongFormat.socketPath)), port: server.port)
        do {
            try await second.start()
            Issue.record("Expected agentSigningFailed")
        } catch {
            guard case .agentSigningFailed(_, let details) = error else { Issue.record("\(error)"); return }
            #expect(details.contains("“ssh-rsa”"))
        }
        #expect(server.delegate.offers.value.isEmpty)
        await second.stop()
        await wrongFormat.stop()

        // A fake agent that signs correctly works (the signature covers the session identifier).
        let signing = try await FakeAgent.start(identities: [identity]) { data in
            var writer = SSHWireWriter()
            writer.writeString("ssh-ed25519")
            writer.writeString(Array((try? key.signature(for: data)) ?? Data()))
            return writer.data
        }
        let third = Self.tunnel(.agent(.custom(path: signing.socketPath)), port: server.port)
        try await third.start()
        #expect(await third.hopSummaries.first?.authenticationSummary == "agent key locked-key")
        await third.stop()
        await signing.stop()
        await server.stop()
    }

    @Test func onlyUnusableAgentKeys() async throws {
        var dsa = SSHWireWriter()
        dsa.writeString("ssh-dss")
        var certificate = SSHWireWriter()
        certificate.writeString("ssh-ed25519-cert-v01@openssh.com")
        let agent = try await FakeAgent.start(identities: [SSHAgentIdentity(publicKeyBlob: dsa.data, comment: "old"),
                                                           SSHAgentIdentity(publicKeyBlob: certificate.data, comment: "cert")]) { _ in nil }
        let tunnel = Self.tunnel(.agent(.custom(path: agent.socketPath)), port: 1)
        do {
            try await tunnel.start()
            Issue.record("Expected agentNoUsableKeys")
        } catch {
            guard case .agentNoUsableKeys(_, let details) = error else { Issue.record("\(error)"); return }
            #expect(details.contains("DSA"))
        }
        await tunnel.stop()
        await agent.stop()
    }

    @Test func rsaAgentSignaturesUseSHA2() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (path, _) = try TestSupport.generateKey(in: directory, name: "rsa", arguments: ["-t", "rsa", "-b", "2048"])
        let agent = try TestAgent()
        defer { agent.stop() }
        try agent.add(path.path)
        let identity = try #require(try await SSHAgentClient(socketPath: agent.socketPath).identities().first)
        #expect(identity.algorithm == .rsa)
        #expect(identity.isUsableForAuthentication)
        let external = identity.externalKey(socketPath: agent.socketPath)
        #expect(external.algorithm == "rsa-sha2-512")

        let message = Data("rsa agent payload".utf8)
        let blob = try await external.sign(message)
        var reader = SSHWireReader(blob)
        #expect(try reader.readUTF8String() == "rsa-sha2-512")
        let signature = Data(try reader.readString())

        // Verify with the public key from the agent's blob: string "ssh-rsa", mpint e, mpint n.
        var keyReader = SSHWireReader(identity.publicKeyBlob)
        #expect(try keyReader.readUTF8String() == "ssh-rsa")
        let e = try keyReader.readString(), n = try keyReader.readString()
        let der = DER.sequence([DER.integer(n), DER.integer(e)])
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeyClass: kSecAttrKeyClassPublic]
        let publicKey = try #require(SecKeyCreateWithData(Data(der) as CFData, attributes as CFDictionary, nil))
        #expect(SecKeyVerifySignature(publicKey, .rsaSignatureMessagePKCS1v15SHA512, message as CFData, signature as CFData, nil))

        // The same key file signs identically through Security.framework (PKCS#1 v1.5 is deterministic).
        let parsed = try SSHPrivateKeyParser.parse(Data(contentsOf: path))
        #expect(parsed.publicKeyBlob == identity.publicKeyBlob)
        #expect(try parsed.rsaKey?.signatureBlob(for: message, algorithm: .sha512) == blob)
        let sha256 = try await SSHAgentClient(socketPath: agent.socketPath).sign(message, with: identity, flags: SSHRSASignatureAlgorithm.sha256.agentFlag)
        #expect(try parsed.rsaKey?.signatureBlob(for: message, algorithm: .sha256) == sha256)
    }
}
