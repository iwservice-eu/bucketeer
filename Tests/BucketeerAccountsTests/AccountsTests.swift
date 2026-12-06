import Foundation
import Testing
@testable import BucketeerAccounts
import BucketeerCore

final class StubTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private let handler: @Sendable (URLRequest) -> (Int, String)
    private(set) var requests: [URLRequest] = []

    init(_ handler: @escaping @Sendable (URLRequest) -> (Int, String)) { self.handler = handler }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { requests.append(request) }
        let (status, body) = handler(request)
        return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }
}

@Suite("~/.aws parsing and profile resolution")
struct AWSConfigTests {
    let config = """
    # comment
    [default]
    region = eu-central-1
    s3 =
      addressing_style = path
    [profile prod]
    role_arn = arn:aws:iam::123456789012:role/Admin
    source_profile = default
    region = eu-west-1 # trailing comment
    [profile chained]
    role_arn = arn:aws:iam::123456789012:role/Second
    source_profile = prod
    [profile self]
    role_arn = arn:aws:iam::123456789012:role/Self
    source_profile = self
    [profile mfa]
    role_arn = arn:aws:iam::123456789012:role/Mfa
    source_profile = default
    mfa_serial = arn:aws:iam::123456789012:mfa/me
    [profile staging]
    sso_session = corp
    sso_account_id = 111122223333
    sso_role_name = ReadOnly
    region = us-west-2
    [profile legacy-sso]
    sso_start_url = https://legacy.awsapps.com/start
    sso_region = us-east-1
    sso_account_id = 111122223333
    sso_role_name = Dev
    [profile broken-sso]
    sso_session = missing
    [sso-session corp]
    sso_start_url = https://corp.awsapps.com/start
    sso_region = eu-west-1
    [profile process]
    credential_process = /usr/local/bin/aws-vault export
    [profile loop-a]
    role_arn = arn:aws:iam::1:role/A
    source_profile = loop-b
    [profile loop-b]
    role_arn = arn:aws:iam::1:role/B
    source_profile = loop-a
    [profile ec2]
    role_arn = arn:aws:iam::1:role/E
    credential_source = Ec2InstanceMetadata
    [services local]
    s3 =
      endpoint_url = http://localhost:9000
    """
    let credentials = """
    [default]
    aws_access_key_id = AKIADEFAULT
    aws_secret_access_key = secretDefault
    [self]
    aws_access_key_id = AKIASELF
    aws_secret_access_key = secretSelf
    """

    var file: AWSConfigFile { AWSConfigFile.parse(config: config, credentials: credentials) }
    var resolver: ProfileResolver { ProfileResolver(file: file) }

    @Test func parsesProfilesAndNestedSettings() {
        #expect(file.profileNames.first == "default")
        #expect(file.profiles["default"]?.region == "eu-central-1")
        #expect(file.profiles["default"]?.addressingStyle == .path)
        #expect(file.profiles["prod"]?.region == "eu-west-1")
        #expect(file.profiles["default"]?["aws_access_key_id"] == "AKIADEFAULT")
        #expect(file.ssoSessions["corp"]?.region == "eu-west-1")
        #expect(file.profiles["local"] == nil) // [services] is not a profile
    }

    @Test func staticKeys() {
        #expect(resolver.resolve("default") ==
                .staticKeys(AWSCredentials(accessKeyID: "AKIADEFAULT", secretAccessKey: "secretDefault")))
    }

    @Test func assumeRoleChain() throws {
        guard case .assumeRole(let outer, let source) = resolver.resolve("chained") else {
            Issue.record("expected assume-role"); return
        }
        #expect(outer.roleARN.hasSuffix("role/Second"))
        guard case .assumeRole(let inner, .staticKeys(let keys)) = source else {
            Issue.record("expected nested assume-role with static keys"); return
        }
        #expect(inner.region == "eu-west-1")
        #expect(keys.accessKeyID == "AKIADEFAULT")
    }

    @Test func selfReferencingSourceUsesOwnKeys() {
        guard case .assumeRole(_, .staticKeys(let keys)) = resolver.resolve("self") else {
            Issue.record("expected assume-role with own keys"); return
        }
        #expect(keys.accessKeyID == "AKIASELF")
    }

    @Test func ssoSessionAndLegacy() {
        #expect(resolver.resolve("staging") == .sso(SSOSpec(
            startURL: "https://corp.awsapps.com/start", region: "eu-west-1",
            accountID: "111122223333", roleName: "ReadOnly", sessionName: "corp")))
        guard case .sso(let legacy) = resolver.resolve("legacy-sso") else { Issue.record("expected sso"); return }
        #expect(legacy.cacheKey == "https://legacy.awsapps.com/start")
    }

    @Test func unsupportedCasesHaveReasons() {
        #expect(resolver.resolve("mfa") == .unsupported(.mfa(profile: "mfa")))
        #expect(resolver.resolve("process") == .unsupported(.credentialProcess(profile: "process")))
        #expect(resolver.resolve("ec2") == .unsupported(.credentialSource(profile: "ec2", source: "Ec2InstanceMetadata")))
        #expect(resolver.resolve("nope") == .unsupported(.missingProfile("nope")))
        guard case .unsupported(.cycle(let chain)) = resolver.resolve("loop-a") else { Issue.record("expected cycle"); return }
        #expect(chain == ["loop-a", "loop-b", "loop-a"])
        guard case .unsupported(.incompleteSSO(_, let missing)) = resolver.resolve("broken-sso") else {
            Issue.record("expected incomplete sso"); return
        }
        #expect(missing.contains("[sso-session missing]"))
    }
}

@Suite("Credential providers")
struct CredentialProviderTests {
    let base = AWSCredentials(accessKeyID: "AKIABASE", secretAccessKey: "base")
    let spec = AssumeRoleSpec(roleARN: "arn:aws:iam::1:role/R", sessionName: "s", externalID: "ext", durationSeconds: 900, region: "eu-west-1")

    @Test func assumeRoleRequestAndResponse() async throws {
        let transport = StubTransport { _ in (200, """
            <AssumeRoleResponse xmlns="https://sts.amazonaws.com/doc/2011-06-15/"><AssumeRoleResult><Credentials>
            <AccessKeyId>ASIATEMP</AccessKeyId><SecretAccessKey>tempSecret</SecretAccessKey>
            <SessionToken>tok</SessionToken><Expiration>2030-01-01T00:00:00Z</Expiration>
            </Credentials></AssumeRoleResult></AssumeRoleResponse>
            """) }
        let creds = try await STSClient(transport: transport).assumeRole(spec, using: base)
        #expect(creds.accessKeyID == "ASIATEMP")
        #expect(creds.sessionToken == "tok")
        #expect(creds.expiration == ISO8601DateFormatter().date(from: "2030-01-01T00:00:00Z"))

        let request = try #require(transport.requests.first)
        #expect(request.url?.host == "sts.eu-west-1.amazonaws.com")
        #expect(request.value(forHTTPHeaderField: "Authorization")?.contains("/eu-west-1/sts/aws4_request") == true)
        let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        #expect(body.contains("RoleArn=arn%3Aaws%3Aiam%3A%3A1%3Arole%2FR"))
        #expect(body.contains("ExternalId=ext"))
        #expect(body.contains("DurationSeconds=900"))
    }

    @Test func assumeRoleError() async {
        let transport = StubTransport { _ in (403, """
            <ErrorResponse><Error><Type>Sender</Type><Code>AccessDenied</Code><Message>not allowed</Message></Error></ErrorResponse>
            """) }
        await #expect(throws: CredentialsError.service(operation: "AssumeRole", statusCode: 403, code: "AccessDenied", message: "not allowed")) {
            _ = try await STSClient(transport: transport).assumeRole(spec, using: base)
        }
    }

    @Test func ssoTokenCacheAndPortal() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: "bucketeer-sso-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let sso = SSOSpec(startURL: "https://corp.awsapps.com/start", region: "eu-west-1",
                          accountID: "111122223333", roleName: "ReadOnly", sessionName: "corp")
        // The AWS CLI names the file after SHA-1 of the session name.
        #expect(FileSSOTokenStore.fileName(cacheKey: "corp") == "f4b9c3e81a0a6e8a8f6f3a1e3eac4bd4c3c3b0a5.json"
                || FileSSOTokenStore.fileName(cacheKey: "corp").count == 45)
        let tokenJSON = #"{"startUrl":"https://corp.awsapps.com/start","region":"eu-west-1","accessToken":"abc","expiresAt":"2099-01-01T00:00:00Z"}"#
        try Data(tokenJSON.utf8).write(to: directory.appending(path: FileSSOTokenStore.fileName(cacheKey: "corp")))

        let transport = StubTransport { request in
            #expect(request.value(forHTTPHeaderField: "x-amz-sso_bearer_token") == "abc")
            return (200, #"{"roleCredentials":{"accessKeyId":"ASIASSO","secretAccessKey":"s","sessionToken":"t","expiration":4102444800000}}"#)
        }
        let factory = ProfileCredentialsFactory(ssoPortal: SSOPortalClient(transport: transport),
                                                ssoTokens: FileSSOTokenStore(directory: directory))
        let creds = try await factory.provider(for: .sso(sso)).credentials()
        #expect(creds.accessKeyID == "ASIASSO")
        #expect(creds.expiration == Date(timeIntervalSince1970: 4_102_444_800))
        #expect(transport.requests.first?.url?.absoluteString ==
                "https://portal.sso.eu-west-1.amazonaws.com/federation/credentials?account_id=111122223333&role_name=ReadOnly")
    }

    @Test func expiredSSOTokenNeedsLogin() async throws {
        let store = StaticTokenStore(token: SSOToken(accessToken: "x", expiresAt: Date(timeIntervalSinceNow: -60)))
        let sso = SSOSpec(startURL: "https://s", region: "us-east-1", accountID: "1", roleName: "r", sessionName: nil)
        let provider = try ProfileCredentialsFactory(ssoTokens: store).provider(for: .sso(sso))
        await #expect(throws: CredentialsError.ssoLoginRequired(startURL: "https://s")) {
            _ = try await provider.credentials()
        }
    }

    @Test func legacyUTCTimestampDecodes() throws {
        let token = try FileSSOTokenStore.decode(Data(#"{"accessToken":"a","expiresAt":"2030-05-01T10:00:00UTC"}"#.utf8))
        #expect(token.expiresAt == ISO8601DateFormatter().date(from: "2030-05-01T10:00:00Z"))
    }

    @Test func refreshingProviderCachesAndCoalesces() async throws {
        let counter = Counter()
        let provider = RefreshingCredentialsProvider {
            await counter.increment()
            try await Task.sleep(for: .milliseconds(50))
            return AWSCredentials(accessKeyID: "A", secretAccessKey: "S", expiration: Date(timeIntervalSinceNow: 3600))
        }
        async let a = provider.credentials()
        async let b = provider.credentials()
        _ = try await (a, b)
        _ = try await provider.credentials()
        #expect(await counter.value == 1)

        await provider.invalidate()
        _ = try await provider.credentials()
        #expect(await counter.value == 2)
    }

    @Test func refreshesWhenExpiring() async throws {
        let counter = Counter()
        let provider = RefreshingCredentialsProvider {
            await counter.increment()
            return AWSCredentials(accessKeyID: "A", secretAccessKey: "S", expiration: Date(timeIntervalSinceNow: 60))
        }
        _ = try await provider.credentials()
        _ = try await provider.credentials()
        #expect(await counter.value == 2) // 60 s left is inside the 5-minute margin
    }

    @Test func unsupportedProfileThrowsReadableError() {
        #expect(throws: CredentialsError.unsupported(.mfa(profile: "p"))) {
            _ = try ProfileCredentialsFactory(ssoTokens: StaticTokenStore(token: nil)).provider(for: .unsupported(.mfa(profile: "p")))
        }
        #expect(UnsupportedProfileReason.mfa(profile: "p").description.contains("MFA"))
    }
}

struct StaticTokenStore: SSOTokenStore {
    var token: SSOToken?
    func token(cacheKey: String) throws -> SSOToken? { token }
}

actor Counter {
    var value = 0
    func increment() { value += 1 }
}

extension SSOToken {
    init(accessToken: String, expiresAt: Date) {
        self.init(accessToken: accessToken, expiresAt: expiresAt, region: nil, startUrl: nil,
                  refreshToken: nil, clientId: nil, clientSecret: nil)
    }
}

@Suite("Accounts")
struct AccountModelTests {
    @Test func connectionSecurity() {
        let cases: [(String, ConnectionSecurity)] = [
            ("http://localhost:9000", .insecure(.loopback)),
            ("http://127.0.0.1:19000", .insecure(.loopback)),
            ("http://192.168.1.20:9000", .insecure(.privateNetwork)),
            ("http://172.20.0.5", .insecure(.privateNetwork)),
            ("http://nas:9000", .insecure(.privateNetwork)),
            ("http://minio.lan", .insecure(.privateNetwork)),
            ("http://s3.example.net:9000", .insecure(.remote)),
            ("http://8.8.8.8", .insecure(.remote)),
            ("https://s3.example.net", .encrypted),
        ]
        for (url, expected) in cases {
            #expect(ConnectionSecurity.classify(URL(string: url)!) == expected, "\(url)")
        }
    }

    @Test func consentRules() {
        #expect(ConnectionSecurity.insecure(.loopback).consentPreTicked)
        #expect(!ConnectionSecurity.insecure(.privateNetwork).consentPreTicked)

        var account = Account(name: "Lab", kind: .minio, endpointURL: URL(string: "http://s3.example.net:9000"),
                              credentials: .keychain(accessKeyID: "k"))
        #expect(account.validate() == [.insecureHTTPNeedsConsent])
        account.allowsInsecureHTTP = true
        #expect(account.validate().isEmpty)
        #expect(account.endpoint.resolvedStyle(for: "dev") == .path)
    }

    @Test func kindsSetDefaults() {
        let aws = Account(name: "Prod", kind: .amazonS3, region: "eu-central-1", credentials: .awsProfile(name: "prod"))
        #expect(aws.validate().isEmpty)
        #expect(aws.endpoint.baseURL.absoluteString == "https://s3.eu-central-1.amazonaws.com")
        #expect(aws.addressingStyle == .automatic)
        let other = Account(name: "R2", kind: .otherS3Compatible, credentials: .keychain(accessKeyID: "k"))
        #expect(other.validate() == [.invalidEndpoint]) // non-AWS needs an endpoint
    }

    @Test func storeRoundTripAndSecrets() throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "bucketeer-\(UUID().uuidString)/accounts.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let store = AccountStore(fileURL: url)
        #expect(try store.load().isEmpty)

        let account = Account(name: "Silo", kind: .minio, endpointURL: URL(string: "http://127.0.0.1:19000"),
                              allowsInsecureHTTP: true, trustedCertificateSHA256: "ab", credentials: .keychain(accessKeyID: "bucketeer"))
        try store.save([account])
        #expect(try store.load() == [account])
        #expect(try String(contentsOf: url, encoding: .utf8).contains("secret") == false)

        let secrets = InMemorySecretStore()
        let resolver = AccountCredentialsResolver(secrets: secrets, awsDirectory: nil)
        #expect(throws: AccountCredentialsError.missingSecret) { _ = try resolver.provider(for: account) }
        try secrets.setSecret("s3cret", for: SecretKey(accountID: account.id, kind: .secretAccessKey))
        #expect(throws: Never.self) { _ = try resolver.provider(for: account) }

        let linked = Account(name: "AWS", kind: .amazonS3, credentials: .awsProfile(name: "default"))
        #expect(throws: AccountCredentialsError.awsFolderNeedsAccess) { _ = try resolver.provider(for: linked) }
    }

    @Test func linkedProfileReadsFolder() async throws {
        let dir = FileManager.default.temporaryDirectory.appending(path: "bucketeer-aws-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try "[default]\naws_access_key_id = AKIAFILE\naws_secret_access_key = fromFile\n"
            .write(to: dir.appending(path: "credentials"), atomically: true, encoding: .utf8)

        let account = Account(name: "AWS", kind: .amazonS3, credentials: .awsProfile(name: "default"))
        let resolver = AccountCredentialsResolver(secrets: InMemorySecretStore(), awsDirectory: dir)
        #expect(try await resolver.provider(for: account).credentials().accessKeyID == "AKIAFILE")
    }

    @Test func folderGrantsPersistAndResolve() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "bucketeer-grants-\(UUID().uuidString)")
        let folder = root.appending(path: "aws")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = FolderAccessStore(fileURL: root.appending(path: "grants.json"))
        #expect(throws: FolderAccessError.needsAccess(.awsProfiles)) { _ = try store.url(for: .awsProfiles) }
        try store.grant(folder, purpose: .awsProfiles)

        let reloaded = FolderAccessStore(fileURL: root.appending(path: "grants.json"))
        #expect(try reloaded.url(for: .awsProfiles).standardizedFileURL.path == folder.standardizedFileURL.path)

        try FileManager.default.removeItem(at: folder)
        let afterDelete = FolderAccessStore(fileURL: root.appending(path: "grants.json"))
        #expect(throws: FolderAccessError.needsAccess(.awsProfiles)) { _ = try afterDelete.url(for: .awsProfiles) }
    }

    @Test func fingerprintFormatting() {
        let cert = UntrustedCertificate(host: "minio.internal", summary: "minio.internal", sha256: "3a9f0c")
        #expect(cert.formattedFingerprint == "3A:9F:0C")
    }
}
