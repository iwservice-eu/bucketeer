import Foundation
import Testing
@testable import BucketeerAccounts
import BucketeerCore
import BucketeerSSH

@Suite("Accounts — session token, SSH tunnel model and secrets")
struct SSHAccountTests {
    @Test func decodesAccountsWithoutTunnel() throws {
        // accounts.json written before the tunnel and session token existed.
        let json = """
        {"version":1,"accounts":[{"id":"7D5A2B2C-1111-4C7B-9C38-5E1F4C3D2A10","name":"Silo","kind":"minio",
        "endpointURL":"http://127.0.0.1:19000","region":"us-east-1","addressingStyle":"path","allowsInsecureHTTP":true,
        "credentials":{"keychain":{"accessKeyID":"AK"}}}]}
        """
        let url = FileManager.default.temporaryDirectory.appending(path: "acc-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        try Data(json.utf8).write(to: url)
        let accounts = try AccountStore(fileURL: url).load()
        #expect(accounts.count == 1)
        #expect(accounts[0].sshTunnel == nil)
        #expect(accounts[0].activeSSHTunnel == nil)
        #expect(accounts[0].routeSecurity == .direct(.insecure(.loopback)))
    }

    @Test func tunnelRoundTripsThroughStore() throws {
        let hop1 = SSHHop(host: "bastion.example.com", username: "deploy", authentication: .privateKey(path: "~/.ssh/id_ed25519", bookmark: Data([1, 2])),
                          trustedHostKey: SSHTrustedHostKey(algorithm: "ssh-ed25519", fingerprintSHA256: "SHA256:abc"))
        let hop2 = SSHHop(host: "gw.internal", port: 2222, username: "ops", authentication: .agent(.onePassword, keyFingerprint: "SHA256:k"))
        let account = Account(name: "Internal", kind: .minio, endpointURL: URL(string: "http://minio.internal:9000"),
                              credentials: .keychain(accessKeyID: "AK"), sshTunnel: SSHTunnelConfiguration(hops: [hop1, hop2]))
        let url = FileManager.default.temporaryDirectory.appending(path: "acc-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let store = AccountStore(fileURL: url)
        try store.save([account])
        let loaded = try store.load()
        #expect(loaded == [account])
        #expect(loaded[0].sshTunnel?.routeDescription(endpointHost: "minio.internal", endpointPort: 9000)
                == "This Mac → bastion.example.com → gw.internal:2222 → minio.internal:9000")
    }

    @Test func tunnelChangesHTTPConsentAndValidation() {
        var account = Account(name: "x", kind: .minio, endpointURL: URL(string: "http://minio.example.net:9000"),
                              credentials: .keychain(accessKeyID: "AK"))
        #expect(account.validate().contains(.insecureHTTPNeedsConsent))
        account.sshTunnel = SSHTunnelConfiguration(hops: [SSHHop(host: "bastion", username: "u", authentication: .password)])
        #expect(!account.validate().contains(.insecureHTTPNeedsConsent))
        #expect(account.routeSecurity == .sshThenUnencrypted(lastHop: "bastion"))
        account.sshTunnel?.hops[0].username = ""
        #expect(account.validate().contains { if case .invalidSSHTunnel = $0 { true } else { false } })
        // An empty hop list is “no tunnel”.
        account.sshTunnel = SSHTunnelConfiguration(hops: [])
        #expect(account.activeSSHTunnel == nil)
    }

    @Test func secretKeyFormats() {
        let account = UUID(uuidString: "7D5A2B2C-1111-4C7B-9C38-5E1F4C3D2A10")!
        let hop = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        // Account-wide keys keep the original format (existing Keychain items keep working).
        #expect(SecretKey(accountID: account, kind: .secretAccessKey).keychainAccount == "7D5A2B2C-1111-4C7B-9C38-5E1F4C3D2A10.secretAccessKey")
        #expect(SecretKey(accountID: account, kind: .sshPassword, hopID: hop).keychainAccount
                == "7D5A2B2C-1111-4C7B-9C38-5E1F4C3D2A10.sshPassword.00000000-0000-0000-0000-000000000001")
        #expect(SecretKey(accountID: account, kind: .sshPassword, hopID: hop) != SecretKey(accountID: account, kind: .sshPassword))
        let all = SecretKey.allKeys(accountID: account, hopIDs: [hop])
        #expect(all.count == SecretKey.Kind.allCases.count + 2)
    }

    @Test func sessionTokenIsUsedWhenStored() async throws {
        let secrets = InMemorySecretStore()
        let account = Account(name: "x", kind: .amazonS3, credentials: .keychain(accessKeyID: "ASIA1"))
        try secrets.setSecret("secret", for: SecretKey(accountID: account.id, kind: .secretAccessKey))
        let resolver = AccountCredentialsResolver(secrets: secrets, awsDirectory: nil)
        #expect(try await resolver.provider(for: account).credentials().sessionToken == nil)
        try secrets.setSecret("token-1", for: SecretKey(accountID: account.id, kind: .sessionToken))
        let credentials = try await resolver.provider(for: account).credentials()
        #expect(credentials.sessionToken == "token-1")
        #expect(credentials.secretAccessKey == "secret")
    }

    @Test func keychainCredentialSourcePerHop() async throws {
        let secrets = InMemorySecretStore()
        let accountID = UUID()
        let hop1 = SSHHop(host: "a", username: "u", authentication: .password)
        let hop2 = SSHHop(host: "b", username: "u", authentication: .privateKey(path: "/nonexistent/id"))
        try secrets.setSecret("pw-1", for: KeychainSSHCredentialSource.passwordKey(accountID: accountID, hopID: hop1.id))
        let source = KeychainSSHCredentialSource(accountID: accountID, secrets: secrets)
        #expect(try await source.password(for: hop1, index: 0) == "pw-1")
        #expect(try await source.password(for: hop2, index: 1) == nil)
        // No stored passphrase and no prompt: nil (the tunnel reports “protected by a passphrase”).
        #expect(try await source.passphrase(forKeyAt: "/k", hop: hop2, index: 1) == nil)

        // Overrides (unsaved form) win.
        let testing = KeychainSSHCredentialSource(accountID: accountID, secrets: secrets, overridePasswords: [hop1.id: "typed"])
        #expect(try await testing.password(for: hop1, index: 0) == "typed")
    }

    @Test func passphrasePromptRemembersOrCachesForSession() async throws {
        let secrets = InMemorySecretStore()
        let session = SSHSessionSecrets()
        let accountID = UUID()
        let hop = SSHHop(host: "h", username: "u", authentication: .privateKey(path: "~/.ssh/id"))
        let counter = PromptCounter()
        let once = KeychainSSHCredentialSource(accountID: accountID, secrets: secrets, sessionSecrets: session, passphrasePrompt: { prompt in
            counter.increment()
            return prompt.keyPath == "~/.ssh/id" ? SSHPassphraseAnswer(passphrase: "pp", remember: false) : nil
        })
        #expect(try await once.passphrase(forKeyAt: "~/.ssh/id", hop: hop, index: 0) == "pp")
        #expect(try await once.passphrase(forKeyAt: "~/.ssh/id", hop: hop, index: 0) == "pp")
        #expect(counter.value == 1) // asked once per session
        #expect(try secrets.secret(for: KeychainSSHCredentialSource.passphraseKey(accountID: accountID, hopID: hop.id)) == nil)

        let remember = KeychainSSHCredentialSource(accountID: accountID, secrets: secrets, sessionSecrets: SSHSessionSecrets(),
                                                  passphrasePrompt: { _ in SSHPassphraseAnswer(passphrase: "kept", remember: true) })
        let other = SSHHop(host: "h2", username: "u", authentication: .privateKey(path: "~/.ssh/id"))
        #expect(try await remember.passphrase(forKeyAt: "~/.ssh/id", hop: other, index: 0) == "kept")
        #expect(try secrets.secret(for: KeychainSSHCredentialSource.passphraseKey(accountID: accountID, hopID: other.id)) == "kept")
    }

    @Test func keyFileReadThroughGrantedFolder() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "ssh-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "id_test")
        try Data("KEY".utf8).write(to: file)
        let hop = SSHHop(host: "h", username: "u", authentication: .privateKey(path: file.path))
        let source = KeychainSSHCredentialSource(accountID: UUID(), secrets: InMemorySecretStore(), keyFolder: { folder })
        #expect(try await source.privateKeyData(at: file.path, bookmark: nil, hop: hop, index: 0) == Data("KEY".utf8))
        await #expect(throws: (any Error).self) {
            try await source.privateKeyData(at: folder.path + "/missing", bookmark: nil, hop: hop, index: 0)
        }
    }

    @Test func sessionFactoryRoutesThroughSOCKS() {
        let account = Account(name: "x", kind: .minio, endpointURL: URL(string: "https://minio.internal"),
                              credentials: .keychain(accessKeyID: "AK"))
        let direct = AccountTransportFactory.makeSession(for: account, socksPort: nil)
        #expect(direct.configuration.connectionProxyDictionary == nil)
        let tunneled = AccountTransportFactory.makeSession(for: account, socksPort: 51_234)
        let proxy = tunneled.configuration.connectionProxyDictionary
        #expect(proxy?[kCFNetworkProxiesSOCKSPort as String] as? Int == 51_234)
        #expect(proxy?[kCFNetworkProxiesSOCKSProxy as String] as? String == "127.0.0.1")
        #expect(tunneled.transport.session.configuration.connectionProxyDictionary?[kCFNetworkProxiesSOCKSEnable as String] as? Int == 1)
    }
}

final class PromptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}
