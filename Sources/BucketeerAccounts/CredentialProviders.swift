import BucketeerCore
import CryptoKit
import Foundation

public enum CredentialsError: Error, Sendable, Equatable, CustomStringConvertible {
    /// No valid SSO token: the user must sign in (device authorization) again.
    case ssoLoginRequired(startURL: String)
    case unsupported(UnsupportedProfileReason)
    /// STS or SSO rejected the request.
    case service(operation: String, statusCode: Int, code: String, message: String)

    public var description: String {
        switch self {
        case .ssoLoginRequired(let url): "Your AWS SSO session for \(url) has expired. Sign in again."
        case .unsupported(let reason): reason.description
        case .service(let op, let status, let code, let message): "\(op) → HTTP \(status) \(code): \(message)"
        }
    }
}

/// Caches credentials and refreshes them shortly before they expire.
/// Concurrent callers share a single refresh.
public actor RefreshingCredentialsProvider: CredentialsProvider {
    private let fetch: @Sendable () async throws -> AWSCredentials
    private let refreshMargin: TimeInterval
    private var cached: AWSCredentials?
    private var inFlight: Task<AWSCredentials, Error>?

    public init(refreshMargin: TimeInterval = 300, fetch: @escaping @Sendable () async throws -> AWSCredentials) {
        self.fetch = fetch
        self.refreshMargin = refreshMargin
    }

    public func credentials() async throws -> AWSCredentials {
        if let cached, !cached.isExpiring(within: refreshMargin) { return cached }
        if let inFlight { return try await inFlight.value }
        let task = Task { try await fetch() }
        inFlight = task
        defer { inFlight = nil }
        let fresh = try await task.value
        cached = fresh
        return fresh
    }

    /// Forgets cached credentials (e.g. after the server rejected them).
    public func invalidate() { cached = nil }
}

// MARK: - STS AssumeRole

public struct STSClient: Sendable {
    let transport: any HTTPTransport
    /// Overrides the AWS regional endpoint (S3-compatible servers expose STS on their S3 endpoint).
    let endpoint: URL?

    public init(transport: any HTTPTransport = URLSessionTransport(), endpoint: URL? = nil) {
        self.transport = transport
        self.endpoint = endpoint
    }

    public func assumeRole(_ spec: AssumeRoleSpec, using credentials: AWSCredentials, now: Date = Date()) async throws -> AWSCredentials {
        let url = endpoint ?? URL(string: "https://sts.\(spec.region).amazonaws.com/")!
        var form: [(String, String)] = [
            ("Action", "AssumeRole"),
            ("Version", "2011-06-15"),
            ("RoleArn", spec.roleARN),
            ("RoleSessionName", spec.sessionName ?? "bucketeer-\(Int(now.timeIntervalSince1970))"),
        ]
        if let duration = spec.durationSeconds { form.append(("DurationSeconds", String(duration))) }
        if let external = spec.externalID { form.append(("ExternalId", external)) }
        let body = Data(form.map { "\(S3Encoding.encodePathComponent($0.0))=\(S3Encoding.encodePathComponent($0.1))" }
            .joined(separator: "&").utf8)

        let contentType = "application/x-www-form-urlencoded; charset=utf-8"
        let signed = SigV4.sign(method: "POST", url: url, headers: ["Content-Type": contentType],
                                payloadHash: SigV4.sha256Hex(body), credentials: credentials,
                                region: spec.region, service: "sts", date: now)
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        for (name, value) in signed.headers { request.setValue(value, forHTTPHeaderField: name) }

        let (data, response) = try await transport.send(request)
        let root = try XMLElementNode.parse(data)
        guard (200..<300).contains(response.statusCode) else {
            let error = root.child("Error") ?? root
            throw CredentialsError.service(operation: "AssumeRole", statusCode: response.statusCode,
                                           code: error.string("Code") ?? "HTTP\(response.statusCode)",
                                           message: error.string("Message") ?? "")
        }
        guard let creds = root.child("AssumeRoleResult")?.child("Credentials"),
              let id = creds.string("AccessKeyId"), let secret = creds.string("SecretAccessKey") else {
            throw S3ClientError.invalidResponse("AssumeRole response has no credentials")
        }
        return AWSCredentials(accessKeyID: id, secretAccessKey: secret, sessionToken: creds.string("SessionToken"),
                              expiration: ISO8601DateFormatter().date(from: creds.string("Expiration") ?? ""))
    }
}

// MARK: - SSO

/// A cached IAM Identity Center access token (`~/.aws/sso/cache/*.json`).
public struct SSOToken: Sendable, Equatable, Codable {
    public var accessToken: String
    public var expiresAt: Date
    public var region: String?
    public var startUrl: String?
    public var refreshToken: String?
    public var clientId: String?
    public var clientSecret: String?
}

public protocol SSOTokenStore: Sendable {
    func token(cacheKey: String) throws -> SSOToken?
}

/// Reads tokens written by `aws sso login` (shared cache).
public struct FileSSOTokenStore: SSOTokenStore {
    public let directory: URL

    public init(directory: URL) { self.directory = directory }

    public static func fileName(cacheKey: String) -> String {
        Insecure.SHA1.hash(data: Data(cacheKey.utf8)).map { String(format: "%02x", $0) }.joined() + ".json"
    }

    public func token(cacheKey: String) throws -> SSOToken? {
        let url = directory.appending(path: Self.fileName(cacheKey: cacheKey))
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Self.decode(Data(contentsOf: url))
    }

    static func decode(_ data: Data) throws -> SSOToken {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let raw = try decoder.singleValueContainer().decode(String.self)
            // The CLI writes `2026-12-06T10:00:00Z`; older versions used `...UTC`.
            let normalized = raw.hasSuffix("UTC") ? String(raw.dropLast(3)) + "Z" : raw
            let formatter = ISO8601DateFormatter()
            if let date = formatter.date(from: normalized) { return date }
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = formatter.date(from: normalized) { return date }
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Bad date \(raw)"))
        }
        return try decoder.decode(SSOToken.self, from: data)
    }
}

public struct SSOPortalClient: Sendable {
    let transport: any HTTPTransport

    public init(transport: any HTTPTransport = URLSessionTransport()) { self.transport = transport }

    public func roleCredentials(_ spec: SSOSpec, token: SSOToken) async throws -> AWSCredentials {
        var components = URLComponents(string: "https://portal.sso.\(spec.region).amazonaws.com/federation/credentials")!
        components.queryItems = [URLQueryItem(name: "account_id", value: spec.accountID),
                                 URLQueryItem(name: "role_name", value: spec.roleName)]
        var request = URLRequest(url: components.url!)
        request.setValue(token.accessToken, forHTTPHeaderField: "x-amz-sso_bearer_token")

        let (data, response) = try await transport.send(request)
        if response.statusCode == 401 || response.statusCode == 403 {
            throw CredentialsError.ssoLoginRequired(startURL: spec.startURL)
        }
        guard (200..<300).contains(response.statusCode) else {
            throw CredentialsError.service(operation: "GetRoleCredentials", statusCode: response.statusCode,
                                           code: "HTTP\(response.statusCode)", message: String(decoding: data, as: UTF8.self))
        }
        struct Envelope: Decodable {
            struct Role: Decodable {
                var accessKeyId: String; var secretAccessKey: String; var sessionToken: String; var expiration: Double
            }
            var roleCredentials: Role
        }
        let role = try JSONDecoder().decode(Envelope.self, from: data).roleCredentials
        return AWSCredentials(accessKeyID: role.accessKeyId, secretAccessKey: role.secretAccessKey,
                              sessionToken: role.sessionToken,
                              expiration: Date(timeIntervalSince1970: role.expiration / 1000))
    }
}

// MARK: - Factory

/// Builds a refreshing provider for a resolved profile.
public struct ProfileCredentialsFactory: Sendable {
    public var sts: STSClient
    public var ssoPortal: SSOPortalClient
    public var ssoTokens: any SSOTokenStore

    public init(sts: STSClient = STSClient(), ssoPortal: SSOPortalClient = SSOPortalClient(), ssoTokens: any SSOTokenStore) {
        self.sts = sts
        self.ssoPortal = ssoPortal
        self.ssoTokens = ssoTokens
    }

    public func provider(for source: ProfileCredentialSource) throws -> any CredentialsProvider {
        switch source {
        case .staticKeys(let keys):
            return StaticCredentialsProvider(keys)
        case .unsupported(let reason):
            throw CredentialsError.unsupported(reason)
        case .assumeRole(let spec, let sourceSpec):
            let upstream = try provider(for: sourceSpec)
            let sts = self.sts
            return RefreshingCredentialsProvider {
                try await sts.assumeRole(spec, using: try await upstream.credentials())
            }
        case .sso(let spec):
            let tokens = ssoTokens, portal = ssoPortal
            return RefreshingCredentialsProvider {
                guard let token = try tokens.token(cacheKey: spec.cacheKey), token.expiresAt > Date() else {
                    throw CredentialsError.ssoLoginRequired(startURL: spec.startURL)
                }
                return try await portal.roleCredentials(spec, token: token)
            }
        }
    }
}
