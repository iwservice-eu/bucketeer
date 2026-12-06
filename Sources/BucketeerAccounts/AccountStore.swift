import BucketeerCore
import Foundation
import Security

// MARK: - Account list persistence

/// Saves the account list as JSON (secrets are never written here).
public struct AccountStore: Sendable {
    public let fileURL: URL

    public init(fileURL: URL) { self.fileURL = fileURL }

    /// `~/Library/Application Support/Bucketeer/accounts.json` (inside the sandbox container when sandboxed).
    public static func standard() throws -> AccountStore {
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                  appropriateFor: nil, create: true)
        return AccountStore(fileURL: support.appending(path: "Bucketeer/accounts.json"))
    }

    public func load() throws -> [Account] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let file = try JSONDecoder().decode(StoredFile.self, from: Data(contentsOf: fileURL))
        return file.accounts
    }

    public func save(_ accounts: [Account]) throws {
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(StoredFile(version: 1, accounts: accounts)).write(to: fileURL, options: .atomic)
    }

    private struct StoredFile: Codable {
        var version: Int
        var accounts: [Account]
    }
}

// MARK: - Secrets

/// Stores secret values (secret access keys, SSH passwords, key passphrases).
public protocol SecretStore: Sendable {
    func secret(for key: SecretKey) throws -> String?
    func setSecret(_ value: String, for key: SecretKey) throws
    func removeSecret(for key: SecretKey) throws
}

/// Identifies one secret belonging to an account (and, for SSH secrets, to one hop of its tunnel).
public struct SecretKey: Sendable, Hashable {
    public var accountID: UUID
    public var kind: Kind
    /// The `SSHHop.id` for per-hop SSH secrets; nil for account-wide secrets.
    public var hopID: UUID?

    public enum Kind: String, Sendable, CaseIterable {
        case secretAccessKey
        /// Optional STS session token that goes with static keys.
        case sessionToken
        case sshPassword
        case sshKeyPassphrase
    }

    public init(accountID: UUID, kind: Kind, hopID: UUID? = nil) {
        self.accountID = accountID
        self.kind = kind
        self.hopID = hopID
    }

    /// Keychain `account` attribute: `<account>.<kind>` or `<account>.<kind>.<hop>`.
    /// Account-wide keys keep the original format, so existing items still resolve.
    public var keychainAccount: String {
        guard let hopID else { return "\(accountID.uuidString).\(kind.rawValue)" }
        return "\(accountID.uuidString).\(kind.rawValue).\(hopID.uuidString)"
    }

    /// Every secret an account may own (for removing the account): account-wide ones plus per-hop SSH secrets.
    public static func allKeys(accountID: UUID, hopIDs: [UUID] = []) -> [SecretKey] {
        var keys = Kind.allCases.map { SecretKey(accountID: accountID, kind: $0) }
        for hop in hopIDs {
            keys.append(SecretKey(accountID: accountID, kind: .sshPassword, hopID: hop))
            keys.append(SecretKey(accountID: accountID, kind: .sshKeyPassphrase, hopID: hop))
        }
        return keys
    }
}

public enum KeychainError: Error, Sendable, Equatable {
    case status(OSStatus)
}

/// Generic-password items in the user's login keychain.
public struct KeychainSecretStore: SecretStore {
    public let service: String

    public init(service: String = "Bucketeer") { self.service = service }

    private func query(_ key: SecretKey) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: key.keychainAccount]
    }

    public func secret(for key: SecretKey) throws -> String? {
        var query = query(key)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw KeychainError.status(status) }
        return String(decoding: data, as: UTF8.self)
    }

    public func setSecret(_ value: String, for key: SecretKey) throws {
        try setSecret(value, for: key, label: nil)
    }

    /// `label` is what Keychain Access shows (`Bucketeer: <account name>`).
    public func setSecret(_ value: String, for key: SecretKey, label: String?) throws {
        let data = Data(value.utf8)
        let update = SecItemUpdate(query(key) as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if update == errSecSuccess { return }
        guard update == errSecItemNotFound else { throw KeychainError.status(update) }
        var add = query(key)
        add[kSecValueData as String] = data
        add[kSecAttrLabel as String] = label ?? "Bucketeer — \(key.kind.rawValue)"
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError.status(status) }
    }

    public func removeSecret(for key: SecretKey) throws {
        let status = SecItemDelete(query(key) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw KeychainError.status(status) }
    }
}

/// In-memory store for tests and previews.
public final class InMemorySecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var values: [SecretKey: String] = [:]

    public init() {}

    public func secret(for key: SecretKey) throws -> String? { lock.withLock { values[key] } }
    public func setSecret(_ value: String, for key: SecretKey) throws { lock.withLock { values[key] = value } }
    public func removeSecret(for key: SecretKey) throws { _ = lock.withLock { values.removeValue(forKey: key) } }
}

// MARK: - Credentials for an account

public enum AccountCredentialsError: Error, Sendable, Equatable {
    case missingSecret
    /// `~/.aws` hasn't been granted to the sandbox (or the grant was lost).
    case awsFolderNeedsAccess
}

/// Turns an account into a credentials provider.
public struct AccountCredentialsResolver: Sendable {
    public var secrets: any SecretStore
    /// The granted `~/.aws` folder (security-scoped), or nil when not granted.
    public var awsDirectory: URL?
    public var stsTransport: any HTTPTransport

    public init(secrets: any SecretStore, awsDirectory: URL?, stsTransport: any HTTPTransport = URLSessionTransport()) {
        self.secrets = secrets
        self.awsDirectory = awsDirectory
        self.stsTransport = stsTransport
    }

    public func provider(for account: Account) throws -> any CredentialsProvider {
        switch account.credentials {
        case .keychain(let accessKeyID):
            guard let secret = try secrets.secret(for: SecretKey(accountID: account.id, kind: .secretAccessKey)) else {
                throw AccountCredentialsError.missingSecret
            }
            let token = (try? secrets.secret(for: SecretKey(accountID: account.id, kind: .sessionToken)))
                .flatMap { $0.isEmpty ? nil : $0 }
            return StaticCredentialsProvider(AWSCredentials(accessKeyID: accessKeyID, secretAccessKey: secret,
                                                            sessionToken: token))
        case .awsProfile(let name):
            guard let directory = awsDirectory else { throw AccountCredentialsError.awsFolderNeedsAccess }
            let file = try AWSConfigFile.load(directory: directory)
            let source = ProfileResolver(file: file, defaultRegion: account.region).resolve(name)
            // Non-AWS servers expose STS on the S3 endpoint itself.
            let sts = STSClient(transport: stsTransport, endpoint: account.endpointURL)
            let factory = ProfileCredentialsFactory(
                sts: sts, ssoPortal: SSOPortalClient(transport: stsTransport),
                ssoTokens: FileSSOTokenStore(directory: directory.appending(path: "sso/cache")))
            return try factory.provider(for: source)
        }
    }
}
