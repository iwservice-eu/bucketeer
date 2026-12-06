import CryptoKit
import Foundation
import NIOCore
import NIOPosix
import NIOSSH
import Testing
@testable import BucketeerSSH

/// Records the first bytes of a connection; answers HTTP requests, closes after a TLS ClientHello.
private final class CaptureHandler: ChannelInboundHandler {
    typealias InboundIn = ByteBuffer
    typealias OutboundOut = ByteBuffer

    let record: LockedBox<[UInt8]>
    private var received: [UInt8] = []

    init(record: LockedBox<[UInt8]>) { self.record = record }

    func channelRead(context: ChannelHandlerContext, data: NIOAny) {
        var buffer = unwrapInboundIn(data)
        received += buffer.readBytes(length: buffer.readableBytes) ?? []
        record.value = received
        if received.first == 0x16, received.count >= 5 {
            let length = Int(received[3]) << 8 | Int(received[4])
            if received.count >= 5 + length { context.close(promise: nil) }
        } else if String(decoding: received, as: UTF8.self).contains("\r\n\r\n") {
            let response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok"
            let channel = context.channel
            context.writeAndFlush(wrapOutboundOut(channel.allocator.buffer(string: response))).whenComplete { _ in
                channel.close(promise: nil)
            }
        }
    }
}

/// SOCKS upstream that ignores the requested target and connects to the local capture server.
private struct RecordingConnector: SOCKSUpstreamConnector {
    let capturePort: Int
    let targets: LockedBox<[String]>

    func openChannel(host: String, port: Int, on eventLoop: any EventLoop) -> EventLoopFuture<any Channel> {
        targets.value.append("\(host):\(port)")
        return ClientBootstrap(group: eventLoop).connect(host: "127.0.0.1", port: capturePort)
    }

    func reply(for error: any Error) -> SOCKS5ServerHandshake.Reply { .generalFailure }
}

/// Extracts the server_name extension from a TLS ClientHello record.
func extractSNI(_ bytes: [UInt8]) -> String? {
    var index = 5  // record header
    guard bytes.count > index + 4, bytes[0] == 0x16, bytes[index] == 0x01 else { return nil }
    index += 4 + 2 + 32  // handshake header, client_version, random
    guard bytes.count > index else { return nil }
    index += 1 + Int(bytes[index])  // session id
    guard bytes.count > index + 2 else { return nil }
    index += 2 + (Int(bytes[index]) << 8 | Int(bytes[index + 1]))  // cipher suites
    guard bytes.count > index else { return nil }
    index += 1 + Int(bytes[index])  // compression methods
    guard bytes.count > index + 2 else { return nil }
    let extensionsEnd = index + 2 + (Int(bytes[index]) << 8 | Int(bytes[index + 1]))
    index += 2
    while index + 4 <= min(extensionsEnd, bytes.count) {
        let type = Int(bytes[index]) << 8 | Int(bytes[index + 1])
        let length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
        index += 4
        if type == 0, index + 5 <= bytes.count {
            let nameLength = Int(bytes[index + 3]) << 8 | Int(bytes[index + 4])
            guard index + 5 + nameLength <= bytes.count else { return nil }
            return String(decoding: bytes[(index + 5)..<(index + 5 + nameLength)], as: UTF8.self)
        }
        index += length
    }
    return nil
}

@Suite("SOCKS proxy with URLSession", .serialized)
struct SOCKSURLSessionTests {
    @Test func urlSessionSendsHostNamesAndOriginalSNI() async throws {
        let loop = MultiThreadedEventLoopGroup.singleton.next()
        let record = LockedBox<[UInt8]>([])
        let capture = try await ServerBootstrap(group: loop)
            .childChannelInitializer { channel in
                channel.eventLoop.makeCompletedFuture { try channel.pipeline.syncOperations.addHandler(CaptureHandler(record: record)) }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        let targets = LockedBox<[String]>([])
        let socks = try await SOCKS5Server.start(on: loop, connector: RecordingConnector(capturePort: capture.localAddress!.port!, targets: targets))
        let session = URLSession(configuration: SSHTunnelProxy.configuration(socksPort: socks.port))
        defer { session.invalidateAndCancel() }

        // Plain HTTP: an internal name that only the far side could resolve.
        let (data, response) = try await session.data(from: URL(string: "http://silo-test.bucketeer.invalid:9000/hello")!)
        #expect(String(decoding: data, as: UTF8.self) == "ok")
        #expect((response as? HTTPURLResponse)?.statusCode == 200)
        #expect(targets.value.last == "silo-test.bucketeer.invalid:9000")
        let request = String(decoding: record.value, as: UTF8.self)
        #expect(request.hasPrefix("GET /hello HTTP/1.1"))
        #expect(request.lowercased().contains("host: silo-test.bucketeer.invalid:9000"))

        // HTTPS: the TLS ClientHello carries the original host as SNI (so certificate validation uses it too).
        record.value = []
        await #expect(throws: (any Error).self) {
            _ = try await session.data(from: URL(string: "https://my-bucket.s3.bucketeer.invalid/key")!)
        }
        #expect(targets.value.last == "my-bucket.s3.bucketeer.invalid:443")
        #expect(extractSNI(record.value) == "my-bucket.s3.bucketeer.invalid")

        await socks.close()
        try await capture.close()
    }

    @Test func proxyDictionaryKeys() {
        let dictionary = SSHTunnelProxy.proxyDictionary(socksPort: 4242)
        #expect(dictionary[kCFNetworkProxiesSOCKSEnable as String] as? Int == 1)
        #expect(dictionary[kCFNetworkProxiesSOCKSProxy as String] as? String == "127.0.0.1")
        #expect(dictionary[kCFNetworkProxiesSOCKSPort as String] as? Int == 4242)
        let configuration = SSHTunnelProxy.configuration(socksPort: 4242)
        #expect(configuration.connectionProxyDictionary?[kCFNetworkProxiesSOCKSPort as String] as? Int == 4242)
    }
}

@Suite("Tunnel errors without a server", .serialized)
struct LocalTunnelErrorTests {
    @Test func refusedAndUnresolvable() async throws {
        var options = SSHTunnelOptions()
        options.connectTimeout = 3
        let refused = SSHTunnelConfiguration(hops: [SSHHop(host: "127.0.0.1", port: 1, username: "u", authentication: .password)])
        let (hop) = refused.hops[0]
        let (stages, tunnel) = await SSHConnectionTest.run(configuration: refused,
                                                           credentials: StaticSSHCredentials(passwords: [hop.id: "x"]),
                                                           hostKeyTrust: RejectUnknownHostKeys(), options: options)
        #expect(tunnel == nil)
        #expect(stages.count == 1)
        #expect(stages[0].label == "SSH")
        #expect(stages[0].outcome == .failed(.hostUnreachable(host: "127.0.0.1", port: 1, reason: .refused)))

        let unresolvable = SSHHop(host: "no-such-host.bucketeer.invalid", username: "u", authentication: .password)
        let second = SSHHop(host: "inner", username: "u", authentication: .password)
        let (chainStages, _) = await SSHConnectionTest.run(
            configuration: SSHTunnelConfiguration(hops: [unresolvable, second]),
            credentials: StaticSSHCredentials(passwords: [unresolvable.id: "x", second.id: "x"]),
            hostKeyTrust: RejectUnknownHostKeys(), options: options)
        #expect(chainStages.map(\.label) == ["SSH 1", "SSH 2"])
        #expect(chainStages[0].outcome == .failed(.hostUnreachable(host: "no-such-host.bucketeer.invalid", port: 22, reason: .cannotResolve)))
        #expect(chainStages[1].outcome == .notTested)
        #expect(chainStages[1].message == "not tested")
    }

    @Test func missingPasswordAndKeyErrorsBeforeConnecting() async throws {
        let hop = SSHHop(host: "127.0.0.1", port: 1, username: "deploy", authentication: .password)
        let tunnel = SSHTunnel(configuration: SSHTunnelConfiguration(hops: [hop]), credentials: StaticSSHCredentials(),
                               hostKeyTrust: RejectUnknownHostKeys())
        await #expect(throws: SSHTunnelError.passwordMissing(host: "127.0.0.1", username: "deploy")) { try await tunnel.start() }
        if case .failed(let failure) = await tunnel.state {
            #expect(failure.hopIndex == 0)
        } else {
            Issue.record("Expected failed state")
        }
        await tunnel.stop()
        #expect(await tunnel.state == .disconnected)

        let missingKey = SSHHop(host: "127.0.0.1", port: 1, username: "deploy", authentication: .privateKey(path: "/nonexistent/id_ed25519"))
        let keyTunnel = SSHTunnel(configuration: SSHTunnelConfiguration(hops: [missingKey]), credentials: StaticSSHCredentials(),
                                  hostKeyTrust: RejectUnknownHostKeys())
        do {
            try await keyTunnel.start()
            Issue.record("Expected failure")
        } catch {
            if case .keyFileUnreadable(let path, _) = error { #expect(path == "/nonexistent/id_ed25519") } else { Issue.record("\(error)") }
        }
        await keyTunnel.stop()

        let encrypted = TestSupport.fixtures.appendingPathComponent("id_ecdsa384_it_encrypted").path
        let encryptedHop = SSHHop(host: "127.0.0.1", port: 1, username: "deploy", authentication: .privateKey(path: encrypted))
        let passphraseCases: [(String?, SSHTunnelError)] = [(nil, SSHTunnelError.passphraseRequired(keyFile: encrypted)),
                                                             ("wrong", SSHTunnelError.wrongPassphrase(keyFile: encrypted))]
        for (passphrase, expected) in passphraseCases {
            let credentials = StaticSSHCredentials(passphrases: passphrase.map { [encryptedHop.id: $0] } ?? [:])
            let tunnel = SSHTunnel(configuration: SSHTunnelConfiguration(hops: [encryptedHop]), credentials: credentials,
                                   hostKeyTrust: RejectUnknownHostKeys())
            await #expect(throws: expected) { try await tunnel.start() }
            await tunnel.stop()
        }
        #expect(SSHTunnelError.wrongPassphrase(keyFile: encrypted).errorDescription == "wrong passphrase for id_ecdsa384_it_encrypted")
    }

    @Test func stateStreamReportsConnectingAndFailed() async throws {
        let hop = SSHHop(host: "127.0.0.1", port: 1, username: "u", authentication: .password)
        let tunnel = SSHTunnel(configuration: SSHTunnelConfiguration(hops: [hop]),
                               credentials: StaticSSHCredentials(passwords: [hop.id: "x"]), hostKeyTrust: RejectUnknownHostKeys())
        let stream = await tunnel.stateUpdates()
        let collector = Task {
            var states: [SSHTunnelState] = []
            for await state in stream {
                states.append(state)
                if case .failed = state { break }
            }
            return states
        }
        _ = try? await tunnel.start()
        let states = await collector.value
        #expect(states.first == .disconnected)
        #expect(states.contains(.connecting(hop: 1, of: 1)))
        if case .failed(let failure) = states.last {
            #expect(failure.error == .hostUnreachable(host: "127.0.0.1", port: 1, reason: .refused))
        } else {
            Issue.record("Expected failed, got \(states)")
        }
        await tunnel.stop()
    }
}

/// Runs a private ssh-agent for the duration of a test.
final class TestAgent {
    let socketPath: String
    private let pid: String
    let directory: URL

    init() throws {
        directory = try TestSupport.temporaryDirectory()
        socketPath = directory.appendingPathComponent("agent.sock").path
        let output = try TestSupport.run("/usr/bin/ssh-agent", ["-s", "-a", socketPath])
        guard let range = output.range(of: "SSH_AGENT_PID=") else { throw NSError(domain: "agent", code: 1) }
        pid = String(output[range.upperBound...].prefix { $0.isNumber })
    }

    func add(_ keyPath: String) throws {
        try TestSupport.run("/usr/bin/ssh-add", [keyPath], environment: ["SSH_AUTH_SOCK": socketPath])
    }

    func stop() {
        _ = try? TestSupport.run("/bin/kill", [pid])
        try? FileManager.default.removeItem(at: directory)
    }
}

@Suite("SSH agent client (local ssh-agent)", .serialized)
struct AgentClientTests {
    @Test func listAndSignWithRealAgent() async throws {
        let agent = try TestAgent()
        defer { agent.stop() }
        let client = SSHAgentClient(socketPath: agent.socketPath)
        #expect(try await client.identities().isEmpty)
        #expect(await SSHAgentStatus.check(.custom(path: agent.socketPath)) == .noKeys)

        let keyPath = TestSupport.fixtures.appendingPathComponent("id_ed25519_it").path
        try agent.add(keyPath)
        let identities = try await client.identities()
        #expect(identities.count == 1)
        #expect(identities[0].comment == "bucketeer-it-ed25519")
        #expect(identities[0].algorithm == .ed25519)
        let parsed = try SSHPrivateKeyParser.parse(Data(contentsOf: URL(fileURLWithPath: keyPath)))
        #expect(identities[0].fingerprintSHA256 == parsed.fingerprint)

        // Sign and verify the signature with the public key.
        let message = Data("bucketeer agent test".utf8)
        let signatureBlob = try await client.sign(message, with: identities[0])
        var reader = SSHWireReader(signatureBlob)
        #expect(try reader.readUTF8String() == "ssh-ed25519")
        let signature = try reader.readString()
        var keyReader = SSHWireReader(identities[0].publicKeyBlob)
        _ = try keyReader.readString()
        let publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: keyReader.readString())
        #expect(publicKey.isValidSignature(signature, for: message))

        if case .keys(let keys) = await SSHAgentStatus.check(.custom(path: agent.socketPath)) {
            #expect(keys.count == 1)
        } else {
            Issue.record("Expected keys")
        }

        // The agent keys are usable: the tunnel gets as far as connecting (nothing listens on port 1).
        let hop = SSHHop(host: "127.0.0.1", port: 1, username: "u", authentication: .agent(.custom(path: agent.socketPath)))
        let tunnel = SSHTunnel(configuration: SSHTunnelConfiguration(hops: [hop]), credentials: StaticSSHCredentials(),
                               hostKeyTrust: RejectUnknownHostKeys())
        await #expect(throws: SSHTunnelError.hostUnreachable(host: "127.0.0.1", port: 1, reason: .refused)) { try await tunnel.start() }
        await tunnel.stop()

        let filtered = SSHHop(host: "127.0.0.1", port: 1, username: "u",
                              authentication: .agent(.custom(path: agent.socketPath), keyFingerprint: "SHA256:nope"))
        let filteredTunnel = SSHTunnel(configuration: SSHTunnelConfiguration(hops: [filtered]), credentials: StaticSSHCredentials(),
                                       hostKeyTrust: RejectUnknownHostKeys())
        do {
            try await filteredTunnel.start()
        } catch {
            if case .agentNoUsableKeys = error {} else { Issue.record("\(error)") }
        }
        await filteredTunnel.stop()
    }

    @Test func unreachableAndEmptyAgent() async throws {
        let missing = SSHHop(host: "127.0.0.1", port: 1, username: "u", authentication: .agent(.custom(path: "/nonexistent/agent.sock")))
        let tunnel = SSHTunnel(configuration: SSHTunnelConfiguration(hops: [missing]), credentials: StaticSSHCredentials(),
                               hostKeyTrust: RejectUnknownHostKeys())
        do {
            try await tunnel.start()
        } catch {
            if case .agentUnavailable(let path, _) = error { #expect(path == "/nonexistent/agent.sock") } else { Issue.record("\(error)") }
        }
        await tunnel.stop()
        #expect(await SSHAgentStatus.check(.custom(path: "/nonexistent/agent.sock")).summary == "Agent not running")

        let agent = try TestAgent()
        defer { agent.stop() }
        let empty = SSHHop(host: "127.0.0.1", port: 1, username: "u", authentication: .agent(.custom(path: agent.socketPath)))
        let emptyTunnel = SSHTunnel(configuration: SSHTunnelConfiguration(hops: [empty]), credentials: StaticSSHCredentials(),
                                    hostKeyTrust: RejectUnknownHostKeys())
        await #expect(throws: SSHTunnelError.agentHasNoKeys(socketPath: agent.socketPath)) { try await emptyTunnel.start() }
        await emptyTunnel.stop()
    }
}
