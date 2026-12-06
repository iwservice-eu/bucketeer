import AppKit
import SwiftUI
import BucketeerAccounts
import BucketeerCore
import Foundation

/// Result of “Test Connection”.
enum ConnectionTestResult: Equatable {
    case success(String)
    case failure(AppError)
}

/// App-wide state: accounts and their sessions, folder access, favorites, transfers seam.
@MainActor @Observable
final class AppModel {
    static let shared = AppModel()

    private(set) var accounts: [Account] = []
    private(set) var sessions: [UUID: AccountSession] = [:]
    var favorites: [Favorite] = [] { didSet { persistFavorites() } }
    private(set) var recentLocations: [Location] = []
    private(set) var folderGrants: [FolderGrant] = []
    /// Error shown when the account list itself can't be read or written.
    var storageError: AppError?
    /// A TLS failure with an unknown certificate, waiting for the trust sheet.
    var pendingCertificate: (accountID: UUID, error: AppError)?
    /// Settings ▸ Accounts selection requested from elsewhere (“Account Settings…”).
    var settingsAccountSelection: UUID?
    var settingsTab: SettingsTab = .general
    /// Tab to show when a Bucket Settings window opens (or is brought forward).
    var pendingBucketSettingsTab: [BucketRef: BucketSettingsTab] = [:]
    /// Bumped when the sandbox grants change.
    private(set) var grantsRevision = 0

    @ObservationIgnored let secrets: any SecretStore
    @ObservationIgnored let folderAccess: FolderAccessStore
    @ObservationIgnored private let accountStore: AccountStore?
    @ObservationIgnored let listings = ListingCache()
    /// The transfer engine (BucketeerTransfer) behind the `TransferService` seam.
    let transfers: EngineTransferService

    private init() {
        SettingsKey.register()
        #if DEBUG
        if ProcessInfo.processInfo.environment["BUCKETEER_DEV_SECRETS"] == "1"
            || UserDefaults.standard.bool(forKey: "BucketeerDevSecrets") {
            secrets = DevFileSecretStore()
        } else {
            secrets = KeychainSecretStore()
        }
        #else
        secrets = KeychainSecretStore()
        #endif
        let support = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: true))
            ?? FileManager.default.temporaryDirectory
        folderAccess = FolderAccessStore(fileURL: support.appending(path: "Bucketeer/folder-access.json"))
        accountStore = try? AccountStore.standard()
        transfers = EngineTransferService()
        folderGrants = folderAccess.allGrants
        loadAccounts()
        favorites = Self.loadFavorites()
    }

    // MARK: Accounts

    private func loadAccounts() {
        do {
            accounts = try accountStore?.load() ?? []
        } catch {
            storageError = AppError(title: String(localized: "Accounts Couldn’t Be Read"),
                                    message: error.localizedDescription, details: "\(error)")
        }
        for account in accounts { sessions[account.id] = AccountSession(account: account, model: self) }
    }

    private func saveAccounts() {
        do {
            try accountStore?.save(accounts)
        } catch {
            storageError = AppError(title: String(localized: "Accounts Couldn’t Be Saved"),
                                    message: error.localizedDescription, details: "\(error)")
        }
    }

    func account(_ id: UUID) -> Account? { accounts.first { $0.id == id } }
    func session(_ id: UUID?) -> AccountSession? { id.flatMap { sessions[$0] } }

    func add(_ account: Account, secret: String?) throws {
        if let secret, case .keychain = account.credentials {
            try secrets.setSecret(secret, for: SecretKey(accountID: account.id, kind: .secretAccessKey))
        }
        accounts.append(account)
        let session = AccountSession(account: account, model: self)
        sessions[account.id] = session
        saveAccounts()
        Task { await session.refreshBuckets() }
    }

    func update(_ account: Account, newSecret: String? = nil) throws {
        guard let index = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        if let newSecret {
            try secrets.setSecret(newSecret, for: SecretKey(accountID: account.id, kind: .secretAccessKey))
            sessions[account.id]?.invalidateConnection()
        }
        accounts[index] = account
        sessions[account.id]?.update(account: account)
        saveAccounts()
    }

    func remove(_ id: UUID) {
        let hopIDs = account(id)?.sshTunnel?.hops.map(\.id) ?? []
        accounts.removeAll { $0.id == id }
        sessions[id]?.shutdown()
        sessions[id] = nil
        for key in SecretKey.allKeys(accountID: id, hopIDs: hopIDs) {
            try? secrets.removeSecret(for: key)
        }
        favorites.removeAll { $0.location.accountID == id }
        listings.invalidate(accountID: id)
        UserDefaults.standard.removeObject(forKey: AccountSession.manualKey(id))
        saveAccounts()
    }

    func moveAccounts(from source: IndexSet, to destination: Int) {
        accounts.move(fromOffsets: source, toOffset: destination)
        saveAccounts()
    }

    func hasSecret(for id: UUID) -> Bool {
        (try? secrets.secret(for: SecretKey(accountID: id, kind: .secretAccessKey))) != nil
    }

    func credentialsResolver(stsTransport: any HTTPTransport) -> AccountCredentialsResolver {
        AccountCredentialsResolver(secrets: secrets, awsDirectory: try? folderAccess.url(for: .awsProfiles),
                                   stsTransport: stsTransport)
    }

    /// Connects with an unsaved account: lists buckets (or heads the default bucket).
    func testConnection(_ account: Account, secret: String?) async -> ConnectionTestResult {
        let made = AccountTransportFactory.make(for: account)
        let host = account.endpoint.baseURL.host ?? ""
        do {
            let provider: any CredentialsProvider
            if case .keychain(let keyID) = account.credentials, let secret, !secret.isEmpty {
                provider = StaticCredentialsProvider(AWSCredentials(accessKeyID: keyID, secretAccessKey: secret))
            } else {
                provider = try credentialsResolver(stsTransport: made.transport).provider(for: account)
            }
            let client = S3Client(endpoint: account.endpoint, credentials: provider, transport: made.transport)
            do {
                let buckets = try await client.listBuckets()
                let count = buckets.count
                return .success(count == 1 ? String(localized: "Connected — 1 bucket")
                                           : String(localized: "Connected — \(count) buckets"))
            } catch let error as S3ServiceError where error.code == "AccessDenied" {
                if let bucket = account.defaultBucket, !bucket.isEmpty {
                    try await client.headBucket(bucket)
                    return .success(String(localized: "Connected — can’t list buckets, “\(bucket)” is reachable"))
                }
                throw error
            }
        } catch {
            return .failure(AppError.from(error, host: host, accountName: account.name, trust: made.trust))
        }
    }

    // MARK: Folder access

    func refreshGrants() {
        folderGrants = folderAccess.allGrants
        grantsRevision += 1
        for session in sessions.values { session.invalidateConnection() }
    }

    func grantFolder(_ url: URL, purpose: FolderPurpose) throws {
        try folderAccess.grant(url, purpose: purpose)
        refreshGrants()
        for session in sessions.values where session.problem?.kind == .needsAccess(purpose) {
            Task { await session.refreshBuckets() }
        }
    }

    func revokeGrant(_ id: UUID) {
        try? folderAccess.revoke(id)
        refreshGrants()
    }

    func isGranted(_ purpose: FolderPurpose) -> Bool {
        (try? folderAccess.url(for: purpose)) != nil
    }

    /// Accounts linked to ~/.aws profiles (for “Used for” in Folder Access).
    var profileAccountCount: Int {
        accounts.filter { if case .awsProfile = $0.credentials { true } else { false } }.count
    }

    // MARK: Favorites & recents

    func addFavorite(_ location: Location) {
        guard !favorites.contains(where: { $0.location == location }) else { return }
        favorites.append(Favorite(location: location))
    }

    func removeFavorite(_ id: UUID) { favorites.removeAll { $0.id == id } }

    func noteVisited(_ location: Location) {
        recentLocations.removeAll { $0 == location }
        recentLocations.insert(location, at: 0)
        if recentLocations.count > 10 { recentLocations.removeLast() }
        if let data = try? JSONEncoder().encode(location) {
            UserDefaults.standard.set(data, forKey: "lastLocation")
        }
    }

    var lastLocation: Location? {
        guard let data = UserDefaults.standard.data(forKey: "lastLocation") else { return nil }
        return try? JSONDecoder().decode(Location.self, from: data)
    }

    private func persistFavorites() {
        if let data = try? JSONEncoder().encode(favorites) { UserDefaults.standard.set(data, forKey: "favorites") }
    }

    private static func loadFavorites() -> [Favorite] {
        guard let data = UserDefaults.standard.data(forKey: "favorites") else { return [] }
        return (try? JSONDecoder().decode([Favorite].self, from: data)) ?? []
    }

    func forgetDiscoveredLimitations() {
        for session in sessions.values { session.forgetLimitations() }
    }
}

enum SettingsTab: String, Hashable {
    case general, accounts, transfers, advanced
}

#if DEBUG
/// Development-only secret store (JSON in the app container) so ad-hoc re-signed debug builds don't
/// trigger keychain access prompts. Enabled with `BUCKETEER_DEV_SECRETS=1` or the `BucketeerDevSecrets` default.
final class DevFileSecretStore: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private let url: URL

    init() {
        let support = (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                     appropriateFor: nil, create: true)) ?? FileManager.default.temporaryDirectory
        url = support.appending(path: "Bucketeer/dev-secrets.json")
    }

    private func load() -> [String: String] {
        (try? JSONDecoder().decode([String: String].self, from: Data(contentsOf: url))) ?? [:]
    }

    private func save(_ values: [String: String]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(values).write(to: url, options: .atomic)
    }

    private func name(_ key: SecretKey) -> String { key.keychainAccount }

    func secret(for key: SecretKey) throws -> String? { lock.withLock { load()[name(key)] } }
    func setSecret(_ value: String, for key: SecretKey) throws {
        try lock.withLock { var values = load(); values[name(key)] = value; try save(values) }
    }
    func removeSecret(for key: SecretKey) throws {
        try lock.withLock { var values = load(); values[name(key)] = nil; try save(values) }
    }
}
#endif
