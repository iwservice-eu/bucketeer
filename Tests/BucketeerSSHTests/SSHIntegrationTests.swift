import BucketeerCore
import Foundation
import Testing
@testable import BucketeerSSH

/// Runs against the SSH jump hosts from `docker-compose.yml` (profile `ssh`). Disabled unless `BUCKETEER_IT=1`.
///
///     docker compose up -d                                   # Silo
///     docker compose --profile ssh up -d --build             # ssh-bastion (127.0.0.1:12222) + ssh-inner
///     BUCKETEER_IT=1 swift test --filter BucketeerSSHTests
enum SSHIntegrationConfig {
    static let env = ProcessInfo.processInfo.environment
    static let enabled = env["BUCKETEER_IT"] == "1"
    static let bastionHost = env["BUCKETEER_IT_SSH_HOST"] ?? "127.0.0.1"
    static let bastionPort = Int(env["BUCKETEER_IT_SSH_PORT"] ?? "") ?? 12222
    static let password = "tunnel-test-password"
    static let keyPassphrase = "bucketeer-it-passphrase"
    static let ed25519Key = TestSupport.fixtures.appendingPathComponent("id_ed25519_it").path
    static let encryptedECDSAKey = TestSupport.fixtures.appendingPathComponent("id_ecdsa384_it_encrypted").path
    /// RSA 2048, unencrypted (loaded into a temporary ssh-agent).
    static let rsaKey = TestSupport.fixtures.appendingPathComponent("id_rsa_it").path
    /// RSA 3072, OpenSSH format, encrypted with `keyPassphrase`.
    static let encryptedRSAKey = TestSupport.fixtures.appendingPathComponent("id_rsa_it_encrypted").path

    /// Silo as seen from inside the Docker network — only resolvable on the SSH hosts.
    static func s3Client(transport: any HTTPTransport) -> S3Client {
        S3Client(endpoint: S3Endpoint(baseURL: URL(string: "http://silo:9000")!, region: "us-east-1", addressingStyle: .path),
                 credentials: StaticCredentialsProvider(AWSCredentials(accessKeyID: "bucketeer", secretAccessKey: "bucketeer-test-secret")),
                 transport: transport)
    }

    static func bastion(_ authentication: SSHAuthenticationMethod, user: String = "tunnel") -> SSHHop {
        SSHHop(host: bastionHost, port: bastionPort, username: user, authentication: authentication)
    }

    static func inner(_ authentication: SSHAuthenticationMethod, host: String = "ssh-inner") -> SSHHop {
        SSHHop(host: host, port: 22, username: "tunnel", authentication: authentication)
    }

    static let composeFile = env["BUCKETEER_IT_COMPOSE_FILE"]
        ?? TestSupport.repositoryRoot.appendingPathComponent("docker-compose.yml").path
    static let docker = env["BUCKETEER_IT_DOCKER"] ?? "/usr/local/bin/docker"

    static var fastOptions: SSHTunnelOptions {
        var options = SSHTunnelOptions()
        options.connectTimeout = 5
        options.handshakeTimeout = 15
        return options
    }
}

/// Trusts every new host key and records the requests.
final class RecordingTrust: SSHHostKeyTrustDelegate {
    let answer: Bool
    let requests = LockedBox<[SSHHostKeyTrustRequest]>([])
    let trusted = LockedBox<[SSHTrustedHostKey]>([])

    init(answer: Bool = true) { self.answer = answer }

    func shouldTrust(_ request: SSHHostKeyTrustRequest) async -> Bool {
        requests.value.append(request)
        return answer
    }

    func didTrust(_ key: SSHTrustedHostKey, for request: SSHHostKeyTrustRequest) async {
        trusted.value.append(key)
    }
}

@Suite("Integration — SSH tunnel", .enabled(if: SSHIntegrationConfig.enabled), .serialized)
struct SSHIntegrationTests {
    typealias C = SSHIntegrationConfig

    @Test func passwordOneHopListBuckets() async throws {
        let hop = C.bastion(.password)
        let trust = RecordingTrust()
        let tunnel = SSHTunnel(configuration: SSHTunnelConfiguration(hops: [hop]),
                               credentials: StaticSSHCredentials(passwords: [hop.id: C.password]), hostKeyTrust: trust,
                               options: C.fastOptions)
        let port = try await tunnel.start()
        #expect(port > 0)
        #expect(await tunnel.state == .connected)
        #expect(trust.requests.value.count == 1)
        #expect(trust.requests.value.first?.key.fingerprintSHA256.hasPrefix("SHA256:") == true)
        #expect(trust.requests.value.first?.reachedThrough == nil)
        #expect(await tunnel.configuration.hops[0].trustedHostKey == trust.trusted.value.first)
        #expect(await tunnel.hopSummaries.first?.message == "connected to \(C.bastionHost) as tunnel")

        let transport = try #require(await tunnel.makeTransport())
        let client = C.s3Client(transport: transport)
        let bucket = "bucketeer-ssh-\(UUID().uuidString.prefix(8).lowercased())"
        try await client.createBucket(bucket)
        #expect(try await client.listBuckets().contains { $0.name == bucket })
        try await client.putObject(bucket: bucket, key: "through/tunnel.txt", data: Data(repeating: 0x61, count: 300_000))
        let page = try await client.listObjects(bucket: bucket, prefix: "through/")
        #expect(page.objects.first?.size == 300_000)
        try await client.deleteObject(bucket: bucket, key: "through/tunnel.txt")
        try await client.deleteBucket(bucket)

        // Reconnecting with the stored key doesn't ask again.
        let stored = await tunnel.configuration
        await tunnel.stop()
        #expect(await tunnel.state == .disconnected)
        let again = SSHTunnel(configuration: stored, credentials: StaticSSHCredentials(passwords: [hop.id: C.password]),
                              hostKeyTrust: RejectUnknownHostKeys(), options: C.fastOptions)
        try await again.start()
        _ = try await C.s3Client(transport: try #require(await again.makeTransport())).listBuckets()
        await again.stop()
    }

    @Test func twoHopsWithKeysThroughConnectionTest() async throws {
        let first = C.bastion(.privateKey(path: C.ed25519Key))
        let second = C.inner(.privateKey(path: C.encryptedECDSAKey))
        let trust = RecordingTrust()
        let (stages, tunnel) = await SSHConnectionTest.run(
            configuration: SSHTunnelConfiguration(hops: [first, second]),
            credentials: StaticSSHCredentials(passphrases: [second.id: C.keyPassphrase]),
            hostKeyTrust: trust, options: C.fastOptions)
        #expect(stages.map(\.label) == ["SSH 1", "SSH 2"])
        #expect(stages.map(\.message) == ["connected to \(C.bastionHost) as tunnel (key id_ed25519_it)",
                                          "connected to ssh-inner as tunnel (key id_ecdsa384_it_encrypted)"])
        #expect(trust.requests.value.map(\.hopIndex) == [0, 1])
        #expect(trust.requests.value.last?.reachedThrough == C.bastionHost)
        #expect(trust.requests.value.last?.hopCount == 2)
        let running = try #require(tunnel)

        try await running.probeForwarding(host: "silo", port: 9000)
        let buckets = try await C.s3Client(transport: try #require(await running.makeTransport())).listBuckets()
        #expect(buckets.count >= 0)
        await running.stop()
    }

    @Test func wrongPasswordIsReported() async throws {
        let hop = C.bastion(.password)
        let (stages, tunnel) = await SSHConnectionTest.run(
            configuration: SSHTunnelConfiguration(hops: [hop]),
            credentials: StaticSSHCredentials(passwords: [hop.id: "not-the-password"]),
            hostKeyTrust: RecordingTrust(), options: C.fastOptions)
        #expect(tunnel == nil)
        #expect(stages[0].outcome == .failed(.authenticationRejected(host: C.bastionHost, username: "tunnel", method: .password, keyCount: nil)))
        #expect(stages[0].message == "the server rejected the password for “tunnel”")
    }

    @Test func keyNotAuthorizedIsReported() async throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (path, _) = try TestSupport.generateKey(in: directory, name: "stranger", arguments: ["-t", "ed25519"])
        let hop = C.bastion(.privateKey(path: path.path))
        let (stages, _) = await SSHConnectionTest.run(configuration: SSHTunnelConfiguration(hops: [hop]),
                                                      credentials: StaticSSHCredentials(), hostKeyTrust: RecordingTrust(),
                                                      options: C.fastOptions)
        #expect(stages[0].outcome == .failed(.authenticationRejected(host: C.bastionHost, username: "tunnel", method: .privateKey, keyCount: nil)))
    }

    @Test func changedHostKeyIsAHardFailure() async throws {
        let bogus = SSHTrustedHostKey(algorithm: "ssh-ed25519", fingerprintSHA256: "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        var hop = C.bastion(.password)
        hop.trustedHostKey = bogus
        let trust = RecordingTrust()
        let tunnel = SSHTunnel(configuration: SSHTunnelConfiguration(hops: [hop]),
                               credentials: StaticSSHCredentials(passwords: [hop.id: C.password]), hostKeyTrust: trust,
                               options: C.fastOptions)
        do {
            try await tunnel.start()
            Issue.record("Expected hostKeyChanged")
        } catch {
            guard case .hostKeyChanged(let host, let port, let expected, let received) = error else {
                Issue.record("Unexpected \(error)")
                return
            }
            #expect(host == C.bastionHost)
            #expect(port == C.bastionPort)
            #expect(expected == bogus)
            #expect(received.fingerprintSHA256 != bogus.fingerprintSHA256)
            #expect(!error.isRetryable)
        }
        #expect(trust.requests.value.isEmpty)
        if case .failed(let failure) = await tunnel.state { #expect(failure.hopIndex == 0) } else { Issue.record("not failed") }
        await tunnel.stop()
    }

    @Test func declinedHostKey() async throws {
        let hop = C.bastion(.password)
        let (stages, _) = await SSHConnectionTest.run(configuration: SSHTunnelConfiguration(hops: [hop]),
                                                      credentials: StaticSSHCredentials(passwords: [hop.id: C.password]),
                                                      hostKeyTrust: RecordingTrust(answer: false), options: C.fastOptions)
        #expect(stages[0].outcome == .failed(.hostKeyNotTrusted(host: C.bastionHost)))
        #expect(stages[0].message == "host key not trusted")
    }

    @Test func forwardingRefusedAndUnreachableNextHop() async throws {
        // AllowTcpForwarding no for user "nofwd".
        let noForward = C.bastion(.password, user: "nofwd")
        let tunnel = SSHTunnel(configuration: SSHTunnelConfiguration(hops: [noForward]),
                               credentials: StaticSSHCredentials(passwords: [noForward.id: C.password]),
                               hostKeyTrust: RecordingTrust(), options: C.fastOptions)
        try await tunnel.start()
        do {
            try await tunnel.probeForwarding(host: "silo", port: 9000)
            Issue.record("Expected forwardingRefused")
        } catch {
            guard case .forwardingRefused(let via, let target, let port, _) = error else { Issue.record("\(error)"); return }
            #expect(via == C.bastionHost)
            #expect(target == "silo")
            #expect(port == 9000)
            #expect(error.errorDescription == "\(C.bastionHost) refused to forward to silo:9000")
        }
        #expect(await tunnel.lastForwardingError != nil)
        // URLSession through the refused tunnel fails instead of hanging.
        let client = C.s3Client(transport: try #require(await tunnel.makeTransport()))
        await #expect(throws: (any Error).self) { _ = try await client.listBuckets() }
        await tunnel.stop()

        // Second hop name that doesn't resolve on the bastion.
        let first = C.bastion(.privateKey(path: C.ed25519Key))
        let second = C.inner(.password, host: "no-such-inner-host")
        let (stages, _) = await SSHConnectionTest.run(configuration: SSHTunnelConfiguration(hops: [first, second]),
                                                      credentials: StaticSSHCredentials(passwords: [second.id: C.password]),
                                                      hostKeyTrust: RecordingTrust(), options: C.fastOptions)
        if case .succeeded = stages[0].outcome {} else { Issue.record("SSH 1 should succeed: \(stages[0].message)") }
        guard case .failed(.forwardingRefused(let via, let target, let port, _)) = stages[1].outcome else {
            Issue.record("SSH 2 should fail with forwardingRefused: \(stages[1].outcome)")
            return
        }
        #expect(via == C.bastionHost)
        #expect(target == "no-such-inner-host")
        #expect(port == 22)
    }

    @Test func agentWithEd25519Key() async throws {
        let agent = try TestAgent()
        defer { agent.stop() }
        // A key the server doesn't know first: the tunnel offers the next one.
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (stranger, _) = try TestSupport.generateKey(in: directory, name: "stranger", arguments: ["-t", "ecdsa"])
        try agent.add(stranger.path)
        try agent.add(C.ed25519Key)

        let hop = C.bastion(.agent(.custom(path: agent.socketPath)))
        let tunnel = SSHTunnel(configuration: SSHTunnelConfiguration(hops: [hop]), credentials: StaticSSHCredentials(),
                               hostKeyTrust: RecordingTrust(), options: C.fastOptions)
        try await tunnel.start()
        #expect(await tunnel.hopSummaries.first?.message == "connected to \(C.bastionHost) as tunnel (agent key bucketeer-it-ed25519)")
        _ = try await C.s3Client(transport: try #require(await tunnel.makeTransport())).listBuckets()
        await tunnel.stop()

        // Restricted to the stranger key: rejected, reported with the key count.
        let strangerFingerprint = try SSHPrivateKeyParser.parse(Data(contentsOf: stranger)).fingerprint
        let restricted = C.bastion(.agent(.custom(path: agent.socketPath), keyFingerprint: strangerFingerprint))
        let (stages, _) = await SSHConnectionTest.run(configuration: SSHTunnelConfiguration(hops: [restricted]),
                                                      credentials: StaticSSHCredentials(), hostKeyTrust: RecordingTrust(),
                                                      options: C.fastOptions)
        #expect(stages[0].outcome == .failed(.authenticationRejected(host: C.bastionHost, username: "tunnel", method: .agent, keyCount: 1)))
    }

    @Test func agentWithRSAKey() async throws {
        let agent = try TestAgent()
        defer { agent.stop() }
        try agent.add(C.rsaKey)
        let identities = try await SSHAgentClient(socketPath: agent.socketPath).identities()
        #expect(identities.map(\.algorithm) == [.rsa])

        let hop = C.bastion(.agent(.custom(path: agent.socketPath)))
        let tunnel = SSHTunnel(configuration: SSHTunnelConfiguration(hops: [hop]), credentials: StaticSSHCredentials(),
                               hostKeyTrust: RecordingTrust(), options: C.fastOptions)
        try await tunnel.start()
        #expect(await tunnel.hopSummaries.first?.authenticationSummary == "agent key bucketeer-it-rsa-agent")
        _ = try await C.s3Client(transport: try #require(await tunnel.makeTransport())).listBuckets()
        await tunnel.stop()
    }

    @Test func encryptedRSAKeyFile() async throws {
        let hop = C.bastion(.privateKey(path: C.encryptedRSAKey))
        let (stages, tunnel) = await SSHConnectionTest.run(
            configuration: SSHTunnelConfiguration(hops: [hop]),
            credentials: StaticSSHCredentials(passphrases: [hop.id: C.keyPassphrase]),
            hostKeyTrust: RecordingTrust(), options: C.fastOptions)
        #expect(stages.map(\.message) == ["connected to \(C.bastionHost) as tunnel (key id_rsa_it_encrypted)"])
        let running = try #require(tunnel)
        _ = try await C.s3Client(transport: try #require(await running.makeTransport())).listBuckets()
        await running.stop()

        // Wrong passphrase.
        let (wrong, _) = await SSHConnectionTest.run(configuration: SSHTunnelConfiguration(hops: [hop]),
                                                     credentials: StaticSSHCredentials(passphrases: [hop.id: "nope"]),
                                                     hostKeyTrust: RecordingTrust(), options: C.fastOptions)
        #expect(wrong[0].outcome == .failed(.wrongPassphrase(keyFile: C.encryptedRSAKey)))
    }

    @Test func twoHopsWithAgentOnTheSecondHop() async throws {
        let agent = try TestAgent()
        defer { agent.stop() }
        try agent.add(C.rsaKey)
        try agent.add(C.ed25519Key)
        let first = C.bastion(.privateKey(path: C.encryptedRSAKey))
        let second = C.inner(.agent(.custom(path: agent.socketPath)))
        let trust = RecordingTrust()
        let (stages, tunnel) = await SSHConnectionTest.run(
            configuration: SSHTunnelConfiguration(hops: [first, second]),
            credentials: StaticSSHCredentials(passphrases: [first.id: C.keyPassphrase]),
            hostKeyTrust: trust, options: C.fastOptions)
        #expect(stages.map(\.message) == ["connected to \(C.bastionHost) as tunnel (key id_rsa_it_encrypted)",
                                          "connected to ssh-inner as tunnel (agent key bucketeer-it-rsa-agent)"])
        #expect(trust.requests.value.map(\.hopIndex) == [0, 1])
        let running = try #require(tunnel)
        try await running.probeForwarding(host: "silo", port: 9000)
        let client = C.s3Client(transport: try #require(await running.makeTransport()))
        let bucket = "bucketeer-agent-\(UUID().uuidString.prefix(8).lowercased())"
        try await client.createBucket(bucket)
        #expect(try await client.listBuckets().contains { $0.name == bucket })
        try await client.deleteBucket(bucket)
        await running.stop()
    }

    @Test func reconnectsAfterTheBastionRestarts() async throws {
        let inner = C.inner(.password)
        let configuration = SSHTunnelConfiguration(hops: [C.bastion(.privateKey(path: C.ed25519Key)), inner])
        let real = SSHTunnel(configuration: configuration, credentials: StaticSSHCredentials(passwords: [inner.id: C.password]),
                             hostKeyTrust: RecordingTrust(), options: C.fastOptions)
        let port = try await real.start()
        let transport = try #require(await real.makeTransport())
        _ = try await C.s3Client(transport: transport).listBuckets()

        let states = LockedBox<[SSHTunnelState]>([])
        let stream = await real.stateUpdates()
        let watcher = Task {
            for await state in stream {
                states.value.append(state)
                if case .reconnecting = state { continue }
                if states.value.contains(where: { if case .reconnecting = $0 { return true } else { return false } }),
                   state == .connected || { if case .failed = state { return true } else { return false } }() {
                    break
                }
            }
        }
        try TestSupport.run(C.docker, ["compose", "-f", C.composeFile,
                                                     "--profile", "ssh", "restart", "-t", "0", "ssh-bastion"])
        let finished = await withTaskGroup(of: Bool.self) { group in
            group.addTask { await watcher.value; return true }
            group.addTask { try? await Task.sleep(for: .seconds(90)); return false }
            let first = await group.next() ?? false
            group.cancelAll()
            return first
        }
        watcher.cancel()
        #expect(finished, "states: \(states.value)")
        #expect(states.value.contains { if case .reconnecting = $0 { return true } else { return false } })
        #expect(states.value.last == .connected)
        #expect(await real.socksPort == port)
        // The same URLSession keeps working after the reconnect.
        _ = try await C.s3Client(transport: transport).listBuckets()
        await real.stop()
    }
}
