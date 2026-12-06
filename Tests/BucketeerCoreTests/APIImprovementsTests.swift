import Foundation
import Testing
@testable import BucketeerCore

@Suite("Core API improvements — initializers, headers, tagging, copy, errors, versioning, cache, multipart")
struct APIImprovementsTests {
    let credentials = StaticCredentialsProvider(AWSCredentials(accessKeyID: "AK", secretAccessKey: "SK"))
    let local = S3Endpoint(baseURL: URL(string: "http://127.0.0.1:9000")!, region: "us-east-1")

    func client(_ responses: [MockTransport.Canned]) -> (S3Client, MockTransport) {
        let transport = MockTransport(responses)
        return (S3Client(endpoint: local, credentials: credentials, transport: transport), transport)
    }

    // MARK: 1. Public initializers

    @Test func publicInitializers() {
        let object = S3Object(key: "a.txt", size: 3)
        #expect(object.storageClass == "STANDARD")
        let deleted = S3DeletedObject(key: "a", versionID: "v", deleteMarker: true, deleteMarkerVersionID: "m")
        #expect(deleted.deleteMarker)
        let failure = S3DeleteError(key: "b", code: "AccessDenied", message: "no")
        #expect(failure.versionID == nil)
        let result = S3DeleteObjectsResult(deleted: [deleted], errors: [failure])
        #expect(result.errors.count == 1)
        #expect(S3Bucket(name: "b").creationDate == nil)
        #expect(S3ObjectListPage(objects: [object]).isTruncated == false)
        #expect(S3ObjectHead(size: 1).userMetadata.isEmpty)
        #expect(S3ObjectVersion(key: "k", versionID: "v", isLatest: true).size == 0)
        #expect(S3VersionListPage(entries: []).versions.isEmpty)
        #expect(S3MultipartUpload(key: "k", uploadID: "u", initiated: Date()).storageClass == "STANDARD")
        #expect(S3UploadedPart(partNumber: 1, eTag: "e", size: 5).completed == CompletedPart(partNumber: 1, eTag: "e"))
        #expect(S3PartListPage(parts: []).nextPartNumberMarker == nil)
        #expect(S3MultipartUploadListPage(uploads: []).uploads.isEmpty)
        #expect(S3CompletedUpload(versionID: "v").versionID == "v")
        #expect(S3CopiedPart(eTag: "e").lastModified == nil)
        #expect(S3BucketHead(region: "eu-west-1").region == "eu-west-1")
        #expect(S3ServiceError(operation: "Op", statusCode: 500, code: "X", message: "m").rawBody == "")
    }

    // MARK: 2. PutOptions headers

    @Test func putOptionsStandardAndAdditionalHeaders() async throws {
        let (client, transport) = client([.init(status: 200, headers: ["x-amz-version-id": "v9"])])
        let options = PutOptions(contentType: "text/plain", cacheControl: "max-age=60", contentDisposition: "attachment",
                                 contentEncoding: "gzip", contentLanguage: "pl", expires: "Wed, 21 Oct 2026 07:28:00 GMT",
                                 additionalHeaders: ["x-amz-website-redirect-location": "/other", "content-type": "text/html"])
        let version = try await client.putObject(bucket: "b", key: "k", data: Data("x".utf8), options: options)
        #expect(version == "v9")
        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "Cache-Control") == "max-age=60")
        #expect(request.value(forHTTPHeaderField: "Content-Disposition") == "attachment")
        #expect(request.value(forHTTPHeaderField: "Content-Encoding") == "gzip")
        #expect(request.value(forHTTPHeaderField: "Content-Language") == "pl")
        #expect(request.value(forHTTPHeaderField: "Expires") == "Wed, 21 Oct 2026 07:28:00 GMT")
        #expect(request.value(forHTTPHeaderField: "x-amz-website-redirect-location") == "/other")
        // additionalHeaders override typed fields regardless of spelling.
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "text/html")
        // Signed: every x-amz-* and standard header is in the signed set.
        let auth = request.value(forHTTPHeaderField: "Authorization") ?? ""
        #expect(auth.contains("cache-control"))
    }

    @Test func httpDateFormatting() {
        #expect(PutOptions.httpDate(Date(timeIntervalSince1970: 0)) == "Thu, 01 Jan 1970 00:00:00 GMT")
    }

    @Test func putOptionsPreservingHead() {
        let head = S3ObjectHead(size: 1, contentType: "image/png", storageClass: "STANDARD_IA",
                                serverSideEncryption: "aws:kms", kmsKeyID: "alias/k", userMetadata: ["a": "1"],
                                allHeaders: ["cache-control": "no-cache", "content-language": "en",
                                             "x-amz-server-side-encryption-bucket-key-enabled": "true"])
        let options = PutOptions(preserving: head)
        #expect(options.contentType == "image/png")
        #expect(options.cacheControl == "no-cache")
        #expect(options.contentLanguage == "en")
        #expect(options.contentDisposition == nil)
        #expect(options.storageClass == "STANDARD_IA")
        #expect(options.encryption == .kms(keyID: "alias/k", bucketKey: true))
        #expect(options.userMetadata == ["a": "1"])

        let dsse = PutOptions(preserving: S3ObjectHead(size: 1, serverSideEncryption: "aws:kms:dsse", kmsKeyID: "k"))
        #expect(dsse.encryption == nil)
        #expect(dsse.headers["x-amz-server-side-encryption"] == "aws:kms:dsse")
        #expect(PutOptions(preserving: S3ObjectHead(size: 1)).storageClass == nil)
    }

    // MARK: 3. Tagging and copy

    @Test func getObjectTagging() async throws {
        let (client, transport) = client([.init(status: 200, body: """
            <Tagging><TagSet><Tag><Key>env</Key><Value>dev</Value></Tag><Tag><Key> spaced </Key><Value></Value></Tag></TagSet></Tagging>
            """)])
        let tags = try await client.getObjectTagging(bucket: "b", key: "a b", versionID: "v1")
        #expect(tags == [S3Tag(key: "env", value: "dev"), S3Tag(key: " spaced ", value: "")])
        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "GET")
        #expect(request.queryString == "tagging=&versionId=v1")
        #expect(request.url?.path(percentEncoded: true) == "/b/a%20b")
    }

    @Test func putAndDeleteObjectTagging() async throws {
        let (client, transport) = client([.init(status: 200, headers: ["x-amz-version-id": "v2"]), .init(status: 204)])
        let version = try await client.putObjectTagging(bucket: "b", key: "k", tags: [S3Tag(key: "a&b", value: "<1>")])
        #expect(version == "v2")
        try await client.deleteObjectTagging(bucket: "b", key: "k")
        let put = transport.requests[0]
        #expect(put.httpMethod == "PUT")
        #expect(put.bodyString.contains("<Tag><Key>a&amp;b</Key><Value>&lt;1&gt;</Value></Tag>"))
        #expect(put.value(forHTTPHeaderField: "Content-MD5") != nil)
        #expect(transport.requests[1].httpMethod == "DELETE")
        #expect(transport.requests[1].queryString == "tagging=")
    }

    @Test func copyObjectReturnsVersion() async throws {
        let (client, transport) = client([.init(status: 200, headers: ["x-amz-version-id": "new-v", "x-amz-copy-source-version-id": "src-v"],
                                                body: "<CopyObjectResult><LastModified>2026-12-05T17:42:08.000Z</LastModified><ETag>\"e1\"</ETag></CopyObjectResult>")])
        let result = try await client.copyObject(sourceBucket: "s", sourceKey: "a b", bucket: "d", key: "c",
                                                 options: PutOptions(cacheControl: "no-store"))
        #expect(result.versionID == "new-v")
        #expect(result.sourceVersionID == "src-v")
        #expect(result.eTag == "e1")
        #expect(result.lastModified != nil)
        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "x-amz-metadata-directive") == "REPLACE")
        #expect(request.value(forHTTPHeaderField: "Cache-Control") == "no-store")
        #expect(request.value(forHTTPHeaderField: "x-amz-copy-source") == "/s/a%20b")
    }

    @Test func copyObjectErrorInsideHTTP200() async throws {
        let (client, _) = client([.init(status: 200, body: "<Error><Code>InternalError</Code><Message>m</Message></Error>")])
        await #expect(throws: S3ServiceError.self) {
            try await client.copyObject(sourceBucket: "s", sourceKey: "k", bucket: "d", key: "k")
        }
    }

    @Test func copyPreservingAttributesKeepsEncryptionAndClass() async throws {
        let (client, transport) = client([
            .init(status: 200, headers: ["Content-Length": "4", "x-amz-storage-class": "GLACIER_IR",
                                         "x-amz-server-side-encryption": "aws:kms",
                                         "x-amz-server-side-encryption-aws-kms-key-id": "arn:k"]),
            .init(status: 200, headers: ["x-amz-version-id": "v3"], body: "<CopyObjectResult><ETag>\"e\"</ETag></CopyObjectResult>"),
        ])
        let result = try await client.copyObjectPreservingAttributes(sourceBucket: "s", sourceKey: "k", sourceVersionID: "old",
                                                                     bucket: "d", key: "k2")
        #expect(result.versionID == "v3")
        #expect(transport.requests[0].httpMethod == "HEAD")
        let copy = transport.requests[1]
        #expect(copy.value(forHTTPHeaderField: "x-amz-metadata-directive") == nil)
        #expect(copy.value(forHTTPHeaderField: "x-amz-copy-source") == "/s/k?versionId=old")
        #expect(copy.value(forHTTPHeaderField: "x-amz-storage-class") == "GLACIER_IR")
        #expect(copy.value(forHTTPHeaderField: "x-amz-server-side-encryption") == "aws:kms")
        #expect(copy.value(forHTTPHeaderField: "x-amz-server-side-encryption-aws-kms-key-id") == "arn:k")
        #expect(copy.value(forHTTPHeaderField: "Content-Type") == nil)
    }

    @Test func copySourceIsPublic() {
        #expect(S3Client.copySource(bucket: "b", key: "a/ü", versionID: "v 1") == "/b/a/%C3%BC?versionId=v%201")
    }

    // MARK: 4. Transport errors keep the URLError code

    @Test func transportErrorKeepsURLErrorCode() {
        let offline = S3ClientError.transportFailure(URLError(.notConnectedToInternet))
        #expect(offline.urlErrorCode == .notConnectedToInternet)
        #expect(offline.isOffline)
        #expect(!offline.isUnreachable)

        let refused = S3ClientError.transportFailure(URLError(.cannotConnectToHost))
        #expect(refused.isUnreachable)
        #expect(!refused.isOffline)
        #expect(S3ClientError.transportFailure(URLError(.timedOut)).isUnreachable)
        #expect(S3ClientError.transportFailure(URLError(.cancelled)).isCancelled)
        #expect(S3ClientError.transportFailure(URLError(.serverCertificateUntrusted)).isSecureConnectionFailure)

        let ns = NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotFindHost)
        #expect(S3ClientError.transportFailure(ns).urlErrorCode == .cannotFindHost)

        struct Other: Error {}
        let other = S3ClientError.transportFailure(Other())
        if case .transport = other {} else { Issue.record("expected .transport") }
        #expect(other.urlErrorCode == nil)
        #expect(!other.isOffline)
        // Already-classified errors pass through.
        #expect(S3ClientError.transportFailure(S3ClientError.invalidResponse("x")) == .invalidResponse("x"))
    }

    @Test func urlSessionTransportMapsURLErrors() async {
        // An unroutable port on loopback: connection refused → `.network(code: .cannotConnectToHost)`.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 5
        let transport = URLSessionTransport(session: URLSession(configuration: configuration))
        do {
            _ = try await transport.send(URLRequest(url: URL(string: "http://127.0.0.1:1/")!))
            Issue.record("expected a failure")
        } catch let error as S3ClientError {
            #expect(error.urlErrorCode != nil)
            #expect(error.isUnreachable)
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    // MARK: 5. MFA Delete

    @Test func versioningReportsMFADelete() async throws {
        let (client, _) = client([
            .init(status: 200, body: "<VersioningConfiguration><Status>Enabled</Status><MfaDelete>Enabled</MfaDelete></VersioningConfiguration>"),
            .init(status: 200, body: "<VersioningConfiguration><Status>Suspended</Status><MfaDelete>Disabled</MfaDelete></VersioningConfiguration>"),
            .init(status: 200, body: "<VersioningConfiguration/>"),
            .init(status: 200, body: "<VersioningConfiguration><Status>Enabled</Status></VersioningConfiguration>"),
        ])
        #expect(try await client.getBucketVersioningConfiguration(bucket: "b") == S3BucketVersioning(status: .enabled, mfaDelete: .enabled))
        #expect(try await client.getBucketVersioningConfiguration(bucket: "b") == S3BucketVersioning(status: .suspended, mfaDelete: .disabled))
        #expect(try await client.getBucketVersioningConfiguration(bucket: "b") == S3BucketVersioning(status: .unversioned))
        // The old API still works.
        #expect(try await client.getBucketVersioning(bucket: "b") == .enabled)
    }

    // MARK: 7. Capability cache

    final class Clock: @unchecked Sendable {
        private let lock = NSLock()
        private var value: Date
        init(_ value: Date) { self.value = value }
        var now: Date { lock.withLock { value } }
        func advance(_ seconds: TimeInterval) { lock.withLock { value.addTimeInterval(seconds) } }
    }

    @Test func capabilityCachePersistsAndExpires() async throws {
        let url = FileManager.default.temporaryDirectory.appending(path: "caps-\(UUID().uuidString)/cache.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let clock = Clock(Date(timeIntervalSince1970: 1_800_000_000))
        let cache = CapabilityCache(fileURL: url, now: { clock.now })
        await cache.markUnsupported(.lifecycle, bucket: "b")
        await cache.record(S3ServiceError(operation: "GetBucketVersioning", statusCode: 501, code: "NotImplemented", message: ""),
                           feature: .versioning, bucket: CapabilityCache.accountScope)
        // AccessDenied is not a missing feature.
        #expect(await cache.record(S3ServiceError(operation: "x", statusCode: 403, code: "AccessDenied", message: ""),
                                   feature: .tagging, bucket: "b") == false)
        #expect(await cache.detectionDate(.lifecycle, bucket: "b") == clock.now)
        #expect(FileManager.default.fileExists(atPath: url.path))

        // A new instance (relaunch) reads the file.
        clock.advance(3 * 24 * 3600)
        let reloaded = CapabilityCache(fileURL: url, now: { clock.now })
        #expect(await reloaded.isUnsupported(.lifecycle, bucket: "b"))
        #expect(await reloaded.limitation(.versioning, bucket: "")?.details?.contains("NotImplemented") == true)
        #expect(await reloaded.unsupportedFeatures(bucket: "b") == [.lifecycle])

        // After 7 days the entries expire.
        clock.advance(4 * 24 * 3600 + 1)
        #expect(await reloaded.isUnsupported(.lifecycle, bucket: "b") == false)
        let afterExpiry = CapabilityCache(fileURL: url, now: { clock.now })
        #expect(await afterExpiry.allLimitations().isEmpty)
    }

    @Test func capabilityCacheResetAndMemoryOnly() async {
        let cache = CapabilityCache()
        await cache.markUnsupported(.tagging, bucket: "a")
        await cache.markUnsupported(.lifecycle, bucket: "a")
        await cache.reset(.tagging, bucket: "a")
        #expect(await cache.unsupportedFeatures(bucket: "a") == [.lifecycle])
        await cache.reset()
        #expect(await cache.allLimitations().isEmpty)
    }

    // MARK: 8. Multipart uploads

    @Test func listMultipartUploadsIncludesInitiatedAndPaginates() async throws {
        let (client, transport) = client([
            .init(status: 200, body: """
                <ListMultipartUploadsResult><IsTruncated>true</IsTruncated><NextKeyMarker>a</NextKeyMarker><NextUploadIdMarker>u1</NextUploadIdMarker>
                <Upload><Key>a</Key><UploadId>u1</UploadId><Initiated>2026-12-01T10:00:00.000Z</Initiated><StorageClass>STANDARD</StorageClass></Upload>
                </ListMultipartUploadsResult>
                """),
            .init(status: 200, body: """
                <ListMultipartUploadsResult><IsTruncated>false</IsTruncated>
                <Upload><Key>b</Key><UploadId>u2</UploadId><Initiated>2026-12-02T10:00:00Z</Initiated></Upload>
                </ListMultipartUploadsResult>
                """),
        ])
        let uploads = try await client.listAllMultipartUploads(bucket: "bk", prefix: "")
        #expect(uploads.map(\.key) == ["a", "b"])
        #expect(uploads.allSatisfy { $0.initiated != nil })
        #expect(transport.requests[1].queryString.contains("key-marker=a"))
        #expect(transport.requests[1].queryString.contains("upload-id-marker=u1"))
    }

    @Test func uploadedSizeSumsParts() async throws {
        let (client, _) = client([
            .init(status: 200, body: """
                <ListPartsResult><IsTruncated>true</IsTruncated><NextPartNumberMarker>2</NextPartNumberMarker>
                <Part><PartNumber>1</PartNumber><ETag>"a"</ETag><Size>5242880</Size></Part>
                <Part><PartNumber>2</PartNumber><ETag>"b"</ETag><Size>5242880</Size></Part>
                </ListPartsResult>
                """),
            .init(status: 200, body: """
                <ListPartsResult><IsTruncated>false</IsTruncated>
                <Part><PartNumber>3</PartNumber><ETag>"c"</ETag><Size>100</Size></Part>
                </ListPartsResult>
                """),
        ])
        let usage = try await client.uploadedSize(bucket: "b", key: "k", uploadID: "u")
        #expect(usage == S3UploadUsage(partCount: 3, bytes: 10_485_860))
    }
}
