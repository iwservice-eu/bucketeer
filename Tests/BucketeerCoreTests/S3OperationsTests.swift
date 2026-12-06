import CryptoKit
import Foundation
import Testing
@testable import BucketeerCore

@Suite("S3Client — multipart, batch, versions, bucket settings")
struct S3OperationsTests {
    let credentials = StaticCredentialsProvider(AWSCredentials(accessKeyID: "AK", secretAccessKey: "SK"))
    let local = S3Endpoint(baseURL: URL(string: "http://127.0.0.1:9000")!, region: "us-east-1")
    let tls = S3Endpoint(baseURL: URL(string: "https://s3.example.test")!, region: "us-east-1", addressingStyle: .path)

    func client(_ responses: [MockTransport.Canned], endpoint: S3Endpoint? = nil) -> (S3Client, MockTransport) {
        let transport = MockTransport(responses)
        return (S3Client(endpoint: endpoint ?? local, credentials: credentials, transport: transport), transport)
    }

    // MARK: Multipart

    @Test func createMultipartUploadSendsOptions() async throws {
        let (client, transport) = client([.init(status: 200, body: """
            <InitiateMultipartUploadResult><Bucket>b</Bucket><Key>big.bin</Key><UploadId>up-1</UploadId></InitiateMultipartUploadResult>
            """)])
        let uploadID = try await client.createMultipartUpload(bucket: "b", key: "big.bin", options: PutOptions(
            contentType: "application/octet-stream", storageClass: "STANDARD_IA", encryption: .s3, userMetadata: ["a": "1"]))
        #expect(uploadID == "up-1")
        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.queryString == "uploads=")
        #expect(request.value(forHTTPHeaderField: "x-amz-storage-class") == "STANDARD_IA")
        #expect(request.value(forHTTPHeaderField: "x-amz-server-side-encryption") == "AES256")
        #expect(request.value(forHTTPHeaderField: "x-amz-meta-a") == "1")
        #expect(request.value(forHTTPHeaderField: "Content-Type") == "application/octet-stream")
    }

    @Test func uploadPartReturnsETag() async throws {
        let (client, transport) = client([.init(status: 200, headers: ["ETag": "\"abc\""])])
        let data = Data("part".utf8)
        let eTag = try await client.uploadPart(bucket: "b", key: "k", uploadID: "u/1", partNumber: 3, data: data, sendContentMD5: true)
        #expect(eTag == "abc")
        let request = try #require(transport.requests.first)
        #expect(request.queryString == "partNumber=3&uploadId=u%2F1")
        #expect(request.value(forHTTPHeaderField: "Content-MD5") == Data(Insecure.MD5.hash(data: data)).base64EncodedString())
        #expect(request.value(forHTTPHeaderField: "x-amz-content-sha256") == SigV4.sha256Hex(data))
    }

    @Test func uploadPartCopySendsRange() async throws {
        let (client, transport) = client([.init(status: 200, body: """
            <CopyPartResult><LastModified>2026-12-05T17:42:08.000Z</LastModified><ETag>"e1"</ETag></CopyPartResult>
            """)])
        let part = try await client.uploadPartCopy(sourceBucket: "src", sourceKey: "a b", sourceVersionID: "v1",
                                                   range: 0...5_368_709_119, bucket: "b", key: "k", uploadID: "u", partNumber: 1)
        #expect(part.eTag == "e1")
        #expect(part.lastModified != nil)
        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "x-amz-copy-source") == "/src/a%20b?versionId=v1")
        #expect(request.value(forHTTPHeaderField: "x-amz-copy-source-range") == "bytes=0-5368709119")
    }

    @Test func uploadPartCopyErrorInsideHTTP200() async throws {
        let (client, _) = client([.init(status: 200, body: "<Error><Code>SlowDown</Code><Message>m</Message></Error>")])
        let error = await #expect(throws: S3ServiceError.self) {
            _ = try await client.uploadPartCopy(sourceBucket: "s", sourceKey: "k", bucket: "b", key: "k", uploadID: "u", partNumber: 1)
        }
        #expect(error?.code == "SlowDown")
    }

    @Test func completeMultipartUploadSortsPartsAndQuotesETags() async throws {
        let (client, transport) = client([.init(status: 200, headers: ["x-amz-version-id": "v9"], body: """
            <CompleteMultipartUploadResult><Location>http://x/b/k</Location><Bucket>b</Bucket><Key>k</Key><ETag>"abc-2"</ETag></CompleteMultipartUploadResult>
            """)])
        let result = try await client.completeMultipartUpload(bucket: "b", key: "k", uploadID: "u", parts: [
            CompletedPart(partNumber: 2, eTag: "two"), CompletedPart(partNumber: 1, eTag: "\"one\""),
        ])
        #expect(result.eTag == "abc-2")
        #expect(result.versionID == "v9")
        let body = try #require(transport.requests.first).bodyString
        #expect(body.contains("<Part><PartNumber>1</PartNumber><ETag>&quot;one&quot;</ETag></Part><Part><PartNumber>2</PartNumber>"))
    }

    @Test func completeMultipartUploadErrorInsideHTTP200() async throws {
        let (client, _) = client([.init(status: 200, body: """
            <?xml version="1.0" encoding="UTF-8"?>
            <Error><Code>InternalError</Code><Message>We encountered an internal error. Please try again.</Message><RequestId>R1</RequestId></Error>
            """)])
        let error = await #expect(throws: S3ServiceError.self) {
            try await client.completeMultipartUpload(bucket: "b", key: "k", uploadID: "u", parts: [CompletedPart(partNumber: 1, eTag: "e")])
        }
        #expect(error?.code == "InternalError")
        #expect(error?.statusCode == 200)
        #expect(error?.requestID == "R1")
    }

    @Test func abortMultipartUpload() async throws {
        let (client, transport) = client([.init(status: 204)])
        try await client.abortMultipartUpload(bucket: "b", key: "k", uploadID: "u")
        #expect(transport.requests.first?.httpMethod == "DELETE")
        #expect(transport.requests.first?.queryString == "uploadId=u")
    }

    @Test func listPartsFollowsPaging() async throws {
        let (client, transport) = client([
            .init(status: 200, body: """
                <ListPartsResult><IsTruncated>true</IsTruncated><NextPartNumberMarker>1</NextPartNumberMarker>
                <Part><PartNumber>1</PartNumber><LastModified>2026-12-05T17:42:08.000Z</LastModified><ETag>"p1"</ETag><Size>5242880</Size></Part>
                </ListPartsResult>
                """),
            .init(status: 200, body: """
                <ListPartsResult><IsTruncated>false</IsTruncated>
                <Part><PartNumber>2</PartNumber><ETag>"p2"</ETag><Size>10</Size></Part>
                </ListPartsResult>
                """),
        ])
        let parts = try await client.listAllParts(bucket: "b", key: "k", uploadID: "u")
        #expect(parts.map(\.partNumber) == [1, 2])
        #expect(parts.map(\.eTag) == ["p1", "p2"])
        #expect(parts[0].size == 5_242_880)
        #expect(parts[1].completed == CompletedPart(partNumber: 2, eTag: "p2"))
        #expect(transport.requests[1].queryString == "max-parts=1000&part-number-marker=1&uploadId=u")
    }

    @Test func listMultipartUploads() async throws {
        let (client, transport) = client([.init(status: 200, body: """
            <ListMultipartUploadsResult><Bucket>b</Bucket><IsTruncated>true</IsTruncated>
            <NextKeyMarker>logs/b.bin</NextKeyMarker><NextUploadIdMarker>u2</NextUploadIdMarker>
            <Upload><Key>logs/a.bin</Key><UploadId>u1</UploadId><Initiated>2026-12-05T17:42:08.000Z</Initiated><StorageClass>STANDARD</StorageClass></Upload>
            <Upload><Key>logs/b.bin</Key><UploadId>u2</UploadId></Upload>
            <CommonPrefixes><Prefix>logs/x/</Prefix></CommonPrefixes>
            </ListMultipartUploadsResult>
            """)])
        let page = try await client.listMultipartUploads(bucket: "b", prefix: "logs/", keyMarker: "logs/0")
        #expect(page.uploads.map(\.uploadID) == ["u1", "u2"])
        #expect(page.uploads[0].initiated != nil)
        #expect(page.commonPrefixes == ["logs/x/"])
        #expect(page.nextKeyMarker == "logs/b.bin")
        #expect(page.nextUploadIDMarker == "u2")
        #expect(transport.requests[0].queryString == "encoding-type=url&key-marker=logs%2F0&max-uploads=1000&prefix=logs%2F&uploads=")
    }

    // MARK: Payload hashing and pre-signed requests

    @Test func payloadHashPolicy() {
        let small = Data(repeating: 1, count: 100)
        let large = Data(repeating: 1, count: S3Client.unsignedPayloadThreshold + 1)
        #expect(S3Client.payloadHash(for: nil, endpoint: tls) == SigV4.emptyPayloadHash)
        #expect(S3Client.payloadHash(for: small, endpoint: tls) == SigV4.sha256Hex(small))
        #expect(S3Client.payloadHash(for: large, endpoint: tls) == SigV4.unsignedPayload)
        #expect(S3Client.payloadHash(for: large, endpoint: local) == SigV4.sha256Hex(large))
    }

    @Test func largeUploadOverHTTPSIsUnsigned() async throws {
        let (client, transport) = client([.init(status: 200, headers: ["ETag": "\"e\""])], endpoint: tls)
        let data = Data(repeating: 7, count: S3Client.unsignedPayloadThreshold + 1)
        _ = try await client.uploadPart(bucket: "b", key: "k", uploadID: "u", partNumber: 1, data: data)
        #expect(transport.requests[0].value(forHTTPHeaderField: "x-amz-content-sha256") == "UNSIGNED-PAYLOAD")
    }

    @Test func signedRequestUsesRegionCache() async throws {
        let (client, _) = client([.init(status: 200, headers: ["x-amz-bucket-region": "eu-west-1"])], endpoint: .aws(region: "us-east-1"))
        let head = try await client.headBucket("acme")
        #expect(head.region == "eu-west-1")
        #expect(await client.cachedRegion(for: "acme") == "eu-west-1")

        let request = try await client.signedRequest(method: "GET", bucket: "acme", key: "a b.txt",
                                                     headers: ["Range": "bytes=0-9"])
        #expect(request.url?.absoluteString == "https://acme.s3.eu-west-1.amazonaws.com/a%20b.txt")
        #expect(request.httpBody == nil)
        let auth = try #require(request.value(forHTTPHeaderField: "Authorization"))
        #expect(auth.contains("/eu-west-1/s3/aws4_request"))
        #expect(auth.contains("SignedHeaders=host;range;x-amz-content-sha256;x-amz-date"))
        #expect(request.value(forHTTPHeaderField: "x-amz-content-sha256") == SigV4.emptyPayloadHash)

        let upload = try await client.signedRequest(method: "PUT", bucket: "acme", key: "k",
                                                    query: S3Client.partQuery(uploadID: "u", partNumber: 2),
                                                    payloadHash: SigV4.unsignedPayload)
        #expect(upload.value(forHTTPHeaderField: "x-amz-content-sha256") == "UNSIGNED-PAYLOAD")
        #expect(upload.url?.query == "partNumber=2&uploadId=u")
    }

    @Test func signedRequestRefusesUnsignedPayloadOverHTTP() async throws {
        let (client, _) = client([])
        await #expect(throws: S3ClientError.self) {
            _ = try await client.signedRequest(method: "PUT", bucket: "b", key: "k", payloadHash: SigV4.unsignedPayload)
        }
        #expect(!client.allowsUnsignedPayload)
    }

    @Test func learnRegionFromExternalResponse() async throws {
        let (client, _) = client([], endpoint: .aws(region: "us-east-1"))
        let response = HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 301, httpVersion: nil,
                                       headerFields: ["x-amz-bucket-region": "ap-south-1"])!
        #expect(await client.learnRegion(from: response, body: Data(), bucket: "b"))
        #expect(await client.cachedRegion(for: "b") == "ap-south-1")
        #expect(await client.learnRegion(from: response, body: Data(), bucket: "b") == false)
    }

    @Test func fileHashMatchesInMemoryHash() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bucketeer-hash-\(UUID().uuidString)")
        let data = Data((0..<3_000_000).map { UInt8($0 % 251) })
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try S3Client.sha256Hex(fileURL: url) == SigV4.sha256Hex(data))
        #expect(try S3Client.sha256Hex(fileURL: url, range: 1_000_000..<2_500_001) == SigV4.sha256Hex(data[1_000_000..<2_500_001]))
    }

    // MARK: DeleteObjects

    @Test func deleteObjectsBuildsQuietRequestWithMD5() async throws {
        let (client, transport) = client([.init(status: 200, body: """
            <DeleteResult>
              <Deleted><Key>a</Key><DeleteMarker>true</DeleteMarker><DeleteMarkerVersionId>dm1</DeleteMarkerVersionId></Deleted>
              <Error><Key>b &amp; c</Key><VersionId>v2</VersionId><Code>AccessDenied</Code><Message>Access Denied</Message></Error>
            </DeleteResult>
            """)])
        let result = try await client.deleteObjects(bucket: "b", objects: [
            S3ObjectIdentifier(key: "a"), S3ObjectIdentifier(key: "b & c", versionID: "v2"),
        ])
        #expect(result.deleted == [S3DeletedObject(key: "a", versionID: nil, deleteMarker: true, deleteMarkerVersionID: "dm1")])
        #expect(result.errors == [S3DeleteError(key: "b & c", versionID: "v2", code: "AccessDenied", message: "Access Denied")])

        let request = try #require(transport.requests.first)
        #expect(request.httpMethod == "POST")
        #expect(request.queryString == "delete=")
        let body = try #require(request.httpBody)
        #expect(request.value(forHTTPHeaderField: "Content-MD5") == Data(Insecure.MD5.hash(data: body)).base64EncodedString())
        #expect(request.bodyString.contains("<Quiet>true</Quiet>"))
        #expect(request.bodyString.contains("<Object><Key>b &amp; c</Key><VersionId>v2</VersionId></Object>"))
    }

    @Test func deleteObjectsChunksLargeLists() async throws {
        let (client, transport) = client(Array(repeating: .init(status: 200, body: "<DeleteResult/>"), count: 3))
        let objects = (0..<2_345).map { S3ObjectIdentifier(key: "k\($0)") }
        let result = try await client.deleteObjects(bucket: "b", objects: objects)
        #expect(result.errors.isEmpty)
        #expect(transport.requests.count == 3)
        let counts = transport.requests.map { $0.bodyString.components(separatedBy: "<Object>").count - 1 }
        #expect(counts == [1000, 1000, 345])
    }

    // MARK: Versions

    @Test func parsesObjectVersions() async throws {
        let (client, transport) = client([.init(status: 200, body: """
            <ListVersionsResult><Name>b</Name><Prefix>docs/</Prefix><IsTruncated>true</IsTruncated>
              <NextKeyMarker>docs/b.txt</NextKeyMarker><NextVersionIdMarker>v0</NextVersionIdMarker>
              <DeleteMarker><Key>docs/a.txt</Key><VersionId>dm</VersionId><IsLatest>true</IsLatest><LastModified>2026-12-05T17:42:08.000Z</LastModified></DeleteMarker>
              <Version><Key>docs/a.txt</Key><VersionId>v2</VersionId><IsLatest>false</IsLatest><LastModified>2026-12-04T17:42:08.000Z</LastModified>
                <ETag>"e2"</ETag><Size>12</Size><StorageClass>GLACIER</StorageClass></Version>
              <Version><Key>docs/b.txt</Key><VersionId>null</VersionId><IsLatest>true</IsLatest><Size>3</Size></Version>
              <CommonPrefixes><Prefix>docs/sub/</Prefix></CommonPrefixes>
            </ListVersionsResult>
            """)])
        let page = try await client.listObjectVersions(bucket: "b", prefix: "docs/", keyMarker: "k", versionIDMarker: "vm")
        #expect(page.entries.map(\.versionID) == ["dm", "v2", "null"])
        #expect(page.deleteMarkers.count == 1)
        #expect(page.deleteMarkers[0].isLatest)
        #expect(page.deleteMarkers[0].storageClass == nil)
        #expect(page.versions.map(\.storageClass) == ["GLACIER", "STANDARD"])
        #expect(page.versions[0].eTag == "e2")
        #expect(page.versions[0].size == 12)
        #expect(page.commonPrefixes == ["docs/sub/"])
        #expect(page.nextKeyMarker == "docs/b.txt")
        #expect(page.nextVersionIDMarker == "v0")
        #expect(transport.requests[0].queryString == "delimiter=%2F&encoding-type=url&key-marker=k&max-keys=1000&prefix=docs%2F&version-id-marker=vm&versions=")
    }

    @Test func bucketVersioningStates() async throws {
        let (client, transport) = client([
            .init(status: 200, body: #"<VersioningConfiguration xmlns="http://s3.amazonaws.com/doc/2006-03-01/"/>"#),
            .init(status: 200, body: "<VersioningConfiguration><Status>Enabled</Status></VersioningConfiguration>"),
            .init(status: 200, body: "<VersioningConfiguration><Status>Suspended</Status><MfaDelete>Disabled</MfaDelete></VersioningConfiguration>"),
            .init(status: 200),
        ])
        #expect(try await client.getBucketVersioning(bucket: "b") == .unversioned)
        #expect(try await client.getBucketVersioning(bucket: "b") == .enabled)
        #expect(try await client.getBucketVersioning(bucket: "b") == .suspended)
        try await client.putBucketVersioning(bucket: "b", enabled: false)
        let put = transport.requests[3]
        #expect(put.httpMethod == "PUT")
        #expect(put.bodyString.contains("<Status>Suspended</Status>"))
        #expect(put.value(forHTTPHeaderField: "Content-MD5") != nil)
    }

    // MARK: Encryption

    @Test func bucketEncryption() async throws {
        let (client, _) = client([
            .init(status: 200, body: """
                <ServerSideEncryptionConfiguration><Rule><ApplyServerSideEncryptionByDefault>
                <SSEAlgorithm>aws:kms</SSEAlgorithm><KMSMasterKeyID>arn:aws:kms:eu-central-1:1:key/abc</KMSMasterKeyID>
                </ApplyServerSideEncryptionByDefault><BucketKeyEnabled>true</BucketKeyEnabled></Rule></ServerSideEncryptionConfiguration>
                """),
            .init(status: 404, body: "<Error><Code>ServerSideEncryptionConfigurationNotFoundError</Code><Message>none</Message></Error>"),
            .init(status: 403, body: "<Error><Code>AccessDenied</Code><Message>no</Message></Error>"),
        ])
        #expect(try await client.getBucketEncryption(bucket: "b") ==
            BucketEncryption(algorithm: "aws:kms", kmsKeyID: "arn:aws:kms:eu-central-1:1:key/abc", bucketKeyEnabled: true))
        #expect(try await client.getBucketEncryption(bucket: "b") == nil)
        await #expect(throws: S3ServiceError.self) { _ = try await client.getBucketEncryption(bucket: "b") }
    }

    @Test func headBucketMissing() async throws {
        let (client, _) = client([.init(status: 404)])
        let error = await #expect(throws: S3ServiceError.self) { try await client.headBucket("nope") }
        #expect(error?.code == "NotFound")
    }

    // MARK: Capability cache and storage classes

    @Test func capabilityCacheRemembersNotImplemented() async throws {
        let cache = CapabilityCache()
        let notImplemented = S3ServiceError(operation: "GetBucketLifecycleConfiguration", statusCode: 501,
                                            code: "NotImplemented", message: "", requestID: nil, rawBody: "")
        let denied = S3ServiceError(operation: "GetBucketLifecycleConfiguration", statusCode: 403,
                                    code: "AccessDenied", message: "", requestID: nil, rawBody: "")
        #expect(await cache.record(denied, feature: .lifecycle, bucket: "b") == false)
        #expect(await cache.isUnsupported(.lifecycle, bucket: "b") == false)

        await #expect(throws: S3ServiceError.self) {
            _ = try await cache.run(.lifecycle, bucket: "b") { () async throws -> Int in throw notImplemented }
        }
        #expect(await cache.isUnsupported(.lifecycle, bucket: "b"))
        #expect(await cache.isUnsupported(.lifecycle, bucket: "other") == false)
        #expect(await cache.isUnsupported(.versioning, bucket: "b") == false)

        let methodNotAllowed = S3ServiceError(operation: "x", statusCode: 405, code: "MethodNotAllowed", message: "", requestID: nil, rawBody: "")
        #expect(await cache.record(methodNotAllowed, feature: .versioning, bucket: "b"))
        #expect(await cache.unsupportedFeatures(bucket: "b") == [.lifecycle, .versioning])
        await cache.reset(bucket: "b")
        #expect(await cache.unsupportedFeatures(bucket: "b").isEmpty)
    }

    @Test func storageClassNames() {
        let expected = [
            "STANDARD": "Standard", "STANDARD_IA": "Standard-IA", "ONEZONE_IA": "One Zone-IA",
            "INTELLIGENT_TIERING": "Intelligent-Tiering", "GLACIER_IR": "Glacier Instant Retrieval",
            "GLACIER": "Glacier Flexible Retrieval", "DEEP_ARCHIVE": "Glacier Deep Archive",
            "REDUCED_REDUNDANCY": "Reduced Redundancy", "EXPRESS_ONEZONE": "Express One Zone",
            "OUTPOSTS": "Outposts", "SNOW": "Snow", "WARM_TIER": "WARM_TIER",
        ]
        for (raw, name) in expected {
            #expect(S3StorageClass.displayName(raw) == name, "\(raw)")
        }
        for raw in S3StorageClass.knownClasses {
            #expect(S3StorageClass.displayName(raw) != raw)
        }
        #expect(S3StorageClass.isArchived("GLACIER"))
        #expect(S3StorageClass.isArchived("DEEP_ARCHIVE"))
        #expect(!S3StorageClass.isArchived("GLACIER_IR"))
        #expect(!S3StorageClass.isArchived("STANDARD"))
    }
}
