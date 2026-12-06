import BucketeerAccounts
import BucketeerCore
import BucketeerSSH
import Foundation

/// A place in the object hierarchy: account › bucket › prefix. Used as window value and favorites.
struct Location: Codable, Hashable, Sendable {
    var accountID: UUID
    var bucket: String
    /// Folder prefix ending with `/`, or empty for the bucket root.
    var prefix: String

    init(accountID: UUID, bucket: String, prefix: String = "") {
        self.accountID = accountID
        self.bucket = bucket
        self.prefix = prefix
    }

    var s3URI: String { "s3://\(bucket)/\(prefix)" }
    var parent: Location? {
        guard !prefix.isEmpty else { return nil }
        return Location(accountID: accountID, bucket: bucket, prefix: PathParser.parent(of: prefix))
    }
}

/// A bucket of an account; identifies a Bucket Settings window.
struct BucketRef: Codable, Hashable, Sendable {
    var accountID: UUID
    var bucket: String
}

struct Favorite: Codable, Hashable, Identifiable, Sendable {
    var id = UUID()
    var location: Location

    /// `bucket / last-segment` as in the spec.
    var label: String {
        location.prefix.isEmpty ? location.bucket : "\(location.bucket) / \(PathParser.lastSegment(location.prefix))"
    }
}

/// Everything needed to send requests for one account.
struct Connection: Sendable {
    let client: S3Client
    let raw: RawS3
    let trust: PinnedTrustDelegate
    let host: String
    let accountName: String
    /// Builds the configuration for `URLSession`s of the caller's own (the transfer engine streams
    /// through separate sessions): TLS settings, plus the SOCKS proxy when the account uses an SSH tunnel
    /// (starting the tunnel if needed). Use `sessionDelegate` as the session delegate (certificate pinning).
    let makeSessionConfiguration: @Sendable () async throws -> URLSessionConfiguration
    /// The tunnel (nil = direct connection).
    let tunnel: AccountTunnel?

    var sessionDelegate: PinnedTrustDelegate { trust }

    func sessionConfiguration() async throws -> URLSessionConfiguration {
        try await makeSessionConfiguration()
    }

    func appError(_ error: any Error) -> AppError {
        AppError.from(error, host: host, accountName: accountName, trust: trust)
    }
}

enum LoadPhase: Equatable {
    case idle
    case loading
    case loaded
    case failed(AppError)
}

/// Live state of one account: its client, buckets and what was learned about the server.
@MainActor @Observable
final class AccountSession: Identifiable {
    private(set) var account: Account
    @ObservationIgnored private unowned let model: AppModel
    @ObservationIgnored private var cachedConnection: Connection?

    var listedBuckets: [String] = []
    var bucketsPhase: LoadPhase = .idle
    /// ListBuckets was denied — the sidebar offers “Add Bucket by Name…”.
    var cantListBuckets = false
    var manualBuckets: [String]
    var versioning: [String: BucketVersioningStatus] = [:]
    var bucketRegions: [String: String] = [:]
    /// Storage classes seen in listings and lifecycle rules (suggested in combo boxes).
    var seenStorageClasses: Set<String> = []
    /// Bucket-level features the server answered “not implemented” for (feature → raw details).
    var unsupportedFeatures: [String: [S3Feature: AppError]] = [:]
    /// Server limitations learned from responses, persisted per account for 7 days (spec 13.3).
    let capabilities: CapabilityCache
    /// The account's SSH tunnel controller (nil = direct connection).
    private(set) var tunnel: AccountTunnel?

    nonisolated var id: UUID { _id }
    @ObservationIgnored private let _id: UUID

    init(account: Account, model: AppModel) {
        self.account = account
        self._id = account.id
        self.model = model
        self.manualBuckets = UserDefaults.standard.stringArray(forKey: Self.manualKey(account.id)) ?? []
        self.capabilities = CapabilityCache(fileURL: Self.capabilitiesURL(account.id))
        if let configuration = account.activeSSHTunnel {
            tunnel = AccountTunnel(accountID: account.id, configuration: configuration)
        }
    }

    static func capabilitiesURL(_ id: UUID) -> URL? {
        (try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true))?
            .appending(path: "Bucketeer/Capabilities/\(id.uuidString).json")
    }

    static func manualKey(_ id: UUID) -> String { "manualBuckets.\(id.uuidString)" }

    func update(account: Account) {
        let endpointChanged = account.endpoint != self.account.endpoint
            || account.trustedCertificateSHA256 != self.account.trustedCertificateSHA256
            || account.credentials != self.account.credentials
        self.account = account
        let tunnelChanged = account.activeSSHTunnel != tunnel?.configuration
        if endpointChanged {
            invalidateConnection()
            unsupportedFeatures = [:]
            Task { await capabilities.reset() }
        }
        if tunnelChanged {
            invalidateConnection()
            Task { await applyTunnelConfiguration() }
        }
    }

    /// Creates, replaces or removes the tunnel after the account's SSH settings changed.
    func applyTunnelConfiguration() async {
        let wanted = account.activeSSHTunnel
        switch (tunnel, wanted) {
        case (nil, let configuration?):
            tunnel = AccountTunnel(accountID: account.id, configuration: configuration)
        case (let current?, nil):
            tunnel = nil
            current.shutdown()
        case (let current?, let configuration?):
            await current.update(configuration: configuration)
        case (nil, nil):
            break
        }
        invalidateConnection()
    }

    /// The tunnel is back after a drop or a manual Reconnect: reload what failed meanwhile.
    func tunnelDidReconnect() {
        if case .failed = bucketsPhase { Task { await refreshBuckets() } }
    }

    /// The account was removed: stop the tunnel and forget learned limitations.
    func shutdown() {
        tunnel?.shutdown()
        tunnel = nil
        cachedConnection = nil
        Task { await capabilities.reset() }
    }

    /// All buckets shown in the sidebar: listed ∪ added by name ∪ default bucket.
    var buckets: [String] {
        var all = Set(listedBuckets).union(manualBuckets)
        if let defaultBucket = account.defaultBucket, !defaultBucket.isEmpty { all.insert(defaultBucket) }
        return all.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// `host` or `host:port`.
    var hostLabel: String {
        let url = account.endpoint.baseURL
        guard let host = url.host else { return url.absoluteString }
        if let port = url.port { return "\(host):\(port)" }
        return host
    }

    var security: ConnectionSecurity { account.connectionSecurity }

    /// HTTP behind an SSH tunnel: the indicators are grey, the note neutral (spec 9.4).
    var routeSecurity: RouteSecurity { account.routeSecurity }

    var problem: AppError? {
        if case .failed(let error) = bucketsPhase { return error }
        return nil
    }

    // MARK: Connection

    /// The account's client and transport. Synchronous: with an SSH tunnel the transport starts the
    /// tunnel on the first request (the sidebar shows the progress).
    func connection() throws -> Connection {
        if let cachedConnection { return cachedConnection }
        let transport: any HTTPTransport
        let trust: PinnedTrustDelegate
        let makeConfiguration: @Sendable () async throws -> URLSessionConfiguration
        if let tunnel {
            trust = PinnedTrustDelegate(pinnedSHA256: account.trustedCertificateSHA256)
            let tunneled = TunneledTransport(tunnel: tunnel, account: account, trust: trust)
            transport = tunneled
            makeConfiguration = { try await tunneled.sessionParts().configuration }
        } else {
            let made = AccountTransportFactory.makeSession(for: account, socksPort: nil)
            transport = made.transport
            trust = made.trust
            let configuration = made.configuration
            makeConfiguration = { configuration }
        }
        let resolver = model.credentialsResolver(stsTransport: transport)
        let provider = try resolver.provider(for: account)
        let client = S3Client(endpoint: account.endpoint, credentials: provider, transport: transport)
        let connection = Connection(client: client, raw: RawS3(client: client, transport: transport),
                                    trust: trust, host: hostLabel, accountName: account.name,
                                    makeSessionConfiguration: makeConfiguration, tunnel: tunnel)
        cachedConnection = connection
        return connection
    }

    /// The connection plus what the transfer engine needs for its own sessions (starts the tunnel).
    func preparedConnection() async throws -> (connection: Connection, sessionConfiguration: URLSessionConfiguration,
                                                sessionDelegate: PinnedTrustDelegate) {
        let connection = try connection()
        let configuration = try await connection.sessionConfiguration()
        return (connection, configuration, connection.sessionDelegate)
    }

    func invalidateConnection() {
        cachedConnection = nil
    }

    func appError(_ error: any Error) -> AppError {
        AppError.from(error, host: hostLabel, accountName: account.name, trust: cachedConnection?.trust)
    }

    // MARK: Buckets

    func refreshBucketsIfNeeded() {
        if bucketsPhase == .idle { Task { await refreshBuckets() } }
    }

    func refreshBuckets() async {
        bucketsPhase = .loading
        do {
            let connection = try connection()
            do {
                let buckets = try await connection.client.listBuckets()
                listedBuckets = buckets.map(\.name)
                cantListBuckets = false
            } catch let error as S3ServiceError where Self.isListBucketsUnavailable(error) {
                // Keys limited to some buckets, or servers without ListBuckets: buckets added by name still work.
                listedBuckets = []
                cantListBuckets = true
            }
            bucketsPhase = .loaded
            loadVersioningForSidebar()
        } catch {
            let appError = appError(error)
            bucketsPhase = .failed(appError)
            if case .untrustedCertificate = appError.kind { model.pendingCertificate = (account.id, appError) }
        }
    }

    /// A ListBuckets failure that doesn't mean the account is broken: denied for this key, not implemented,
    /// or rejected as a bad request by a server that only serves bucket-level requests. Credential problems
    /// (bad key, bad signature, expired token) still fail the account.
    static func isListBucketsUnavailable(_ error: S3ServiceError) -> Bool {
        let credentialCodes: Set<String> = ["InvalidAccessKeyId", "SignatureDoesNotMatch", "ExpiredToken",
                                            "InvalidToken", "TokenRefreshRequired", "AuthorizationHeaderMalformed",
                                            "RequestTimeTooSkewed", "InvalidClientTokenId"]
        if credentialCodes.contains(error.code) { return false }
        if error.isNotImplemented || error.code == "AccessDenied" || error.statusCode == 403 { return true }
        return [400, 404, 405].contains(error.statusCode)
    }

    func addManualBucket(_ name: String) {
        guard !manualBuckets.contains(name) else { return }
        manualBuckets.append(name)
        UserDefaults.standard.set(manualBuckets, forKey: Self.manualKey(account.id))
    }

    func removeBucketFromSidebar(_ name: String) {
        manualBuckets.removeAll { $0 == name }
        listedBuckets.removeAll { $0 == name }
        UserDefaults.standard.set(manualBuckets, forKey: Self.manualKey(account.id))
    }

    /// Fetches versioning status for the clock glyphs (limited fan-out).
    private func loadVersioningForSidebar() {
        let names = Array(buckets.prefix(60))
        Task {
            for start in stride(from: 0, to: names.count, by: 4) {
                let tasks = names[start..<min(start + 4, names.count)].map { name in
                    Task { _ = await self.loadVersioning(bucket: name) }
                }
                for task in tasks { await task.value }
            }
        }
    }

    /// Versioning status of a bucket (cached). nil when unknown (denied / unsupported).
    @discardableResult
    func loadVersioning(bucket: String, force: Bool = false) async -> BucketVersioningStatus? {
        if !force, let known = versioning[bucket] { return known }
        guard let connection = try? connection() else { return nil }
        if await capabilities.isUnsupported(.versioning, bucket: bucket), !force { return nil }
        do {
            let status = try await capabilities.run(.versioning, bucket: bucket) {
                try await connection.client.getBucketVersioning(bucket: bucket)
            }
            versioning[bucket] = status
            return status
        } catch {
            let appError = connection.appError(error)
            if appError.isNotImplemented { markUnsupported(.versioning, bucket: bucket, error: appError) }
            return nil
        }
    }

    func markUnsupported(_ feature: S3Feature, bucket: String, error: AppError) {
        unsupportedFeatures[bucket, default: [:]][feature] = error
    }

    func forgetLimitations() {
        unsupportedFeatures = [:]
        Task { await capabilities.reset() }
    }

    func noteStorageClasses<S: Sequence>(_ classes: S) where S.Element == String {
        for value in classes where !value.isEmpty && !seenStorageClasses.contains(value) {
            seenStorageClasses.insert(value)
        }
    }
}
