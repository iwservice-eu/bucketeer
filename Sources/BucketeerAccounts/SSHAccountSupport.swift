import BucketeerCore
import BucketeerSSH
import Foundation

/// What the passphrase prompt needs (`Enter the passphrase for id_ed25519`).
public struct SSHPassphrasePrompt: Sendable, Equatable {
    public var accountID: UUID
    public var hopID: UUID
    public var hopIndex: Int
    public var host: String
    public var keyPath: String
    /// The previous attempt was rejected (wrong passphrase).
    public var retry: Bool
}

/// Answer of the passphrase prompt.
public struct SSHPassphraseAnswer: Sendable, Equatable {
    public var passphrase: String
    /// `Remember in Keychain`.
    public var remember: Bool

    public init(passphrase: String, remember: Bool) {
        self.passphrase = passphrase
        self.remember = remember
    }
}

/// Passphrases typed during this app session (asked once per session when not remembered, spec 9.7).
public final class SSHSessionSecrets: @unchecked Sendable {
    private let lock = NSLock()
    private var passphrases: [SecretKey: String] = [:]

    public init() {}

    public func passphrase(for key: SecretKey) -> String? { lock.withLock { passphrases[key] } }
    public func setPassphrase(_ value: String?, for key: SecretKey) { lock.withLock { passphrases[key] = value } }
    public func removeAll(accountID: UUID) { lock.withLock { passphrases = passphrases.filter { $0.key.accountID != accountID } } }
}

/// `SSHCredentialSource` backed by a `SecretStore` (the Keychain in the app): passwords and remembered
/// key passphrases per account and hop (`SecretKey(accountID:kind:hopID:)`).
///
/// Key files are read through their security-scoped bookmark, or through a granted folder
/// (`~/.ssh`, `FolderPurpose.sshKeys`) via `keyFolder`.
public struct KeychainSSHCredentialSource: SSHCredentialSource {
    public let accountID: UUID
    public let secrets: any SecretStore
    public let sessionSecrets: SSHSessionSecrets
    /// Asks the user for a passphrase that isn't stored (nil = no UI: fail with `passphraseRequired`).
    public let passphrasePrompt: (@Sendable (SSHPassphrasePrompt) async -> SSHPassphraseAnswer?)?
    /// Resolves (and starts accessing) the granted SSH key folder, if any.
    public let keyFolder: (@Sendable () -> URL?)?
    /// Unsaved secrets of a form being tested (Add Account), by hop ID — take precedence over the store.
    public let overridePasswords: [UUID: String]
    public let overridePassphrases: [UUID: String]

    public init(accountID: UUID, secrets: any SecretStore, sessionSecrets: SSHSessionSecrets = SSHSessionSecrets(),
                overridePasswords: [UUID: String] = [:], overridePassphrases: [UUID: String] = [:],
                keyFolder: (@Sendable () -> URL?)? = nil,
                passphrasePrompt: (@Sendable (SSHPassphrasePrompt) async -> SSHPassphraseAnswer?)? = nil) {
        self.accountID = accountID
        self.secrets = secrets
        self.sessionSecrets = sessionSecrets
        self.overridePasswords = overridePasswords
        self.overridePassphrases = overridePassphrases
        self.keyFolder = keyFolder
        self.passphrasePrompt = passphrasePrompt
    }

    public static func passwordKey(accountID: UUID, hopID: UUID) -> SecretKey {
        SecretKey(accountID: accountID, kind: .sshPassword, hopID: hopID)
    }

    public static func passphraseKey(accountID: UUID, hopID: UUID) -> SecretKey {
        SecretKey(accountID: accountID, kind: .sshKeyPassphrase, hopID: hopID)
    }

    public func password(for hop: SSHHop, index: Int) async throws -> String? {
        if let value = overridePasswords[hop.id], !value.isEmpty { return value }
        return try secrets.secret(for: Self.passwordKey(accountID: accountID, hopID: hop.id))
    }

    public func passphrase(forKeyAt path: String, hop: SSHHop, index: Int) async throws -> String? {
        let key = Self.passphraseKey(accountID: accountID, hopID: hop.id)
        if let value = overridePassphrases[hop.id], !value.isEmpty { return value }
        if let stored = try? secrets.secret(for: key), !stored.isEmpty { return stored }
        if let typed = sessionSecrets.passphrase(for: key) { return typed }
        guard let passphrasePrompt else { return nil }
        let prompt = SSHPassphrasePrompt(accountID: accountID, hopID: hop.id, hopIndex: index, host: hop.host,
                                         keyPath: path, retry: false)
        guard let answer = await passphrasePrompt(prompt) else { return nil }
        if answer.remember {
            try? secrets.setSecret(answer.passphrase, for: key)
        } else {
            sessionSecrets.setPassphrase(answer.passphrase, for: key)
        }
        return answer.passphrase
    }

    public func privateKeyData(at path: String, bookmark: Data?, hop: SSHHop, index: Int) async throws -> Data {
        do {
            return try SSHKeyFileReader.read(path: path, bookmark: bookmark)
        } catch {
            // Fall back to the granted ~/.ssh folder (security scope is started by the resolver).
            let expanded = Self.expand(path)
            if let folder = keyFolder?(), expanded.hasPrefix(folder.path + "/") || expanded.hasPrefix(folder.resolvingSymlinksInPath().path + "/") {
                return try Data(contentsOf: URL(fileURLWithPath: expanded))
            }
            throw error
        }
    }

    /// `~` means the real home directory (not the sandbox container).
    public static func expand(_ path: String) -> String {
        guard path.hasPrefix("~") else { return path }
        return SSHAgentSocket.realHomeDirectory() + path.dropFirst()
    }
}

/// Creates the URLSession pieces for an account: TLS pinning always, SOCKS proxy when tunneled.
public enum AccountSessionFactory {
    /// The base configuration shared by control requests and the transfer engine.
    public static func baseConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 60
        return configuration
    }

    /// `base` routed through a tunnel's SOCKS port (`nil` = direct).
    public static func configuration(socksPort: Int?) -> URLSessionConfiguration {
        let base = baseConfiguration()
        guard let socksPort else { return base }
        return SSHTunnelProxy.configuration(socksPort: socksPort, base: base)
    }
}
