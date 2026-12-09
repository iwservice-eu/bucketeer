import Foundation
import Testing
@testable import BucketeerCore

@Suite("S3Client response handling")
struct S3ClientTests {
    let credentials = StaticCredentialsProvider(AWSCredentials(accessKeyID: "AK", secretAccessKey: "SK"))
    let local = S3Endpoint(baseURL: URL(string: "http://127.0.0.1:9000")!, region: "us-east-1")

    @Test func parsesListObjectsV2() async throws {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ListBucketResult xmlns="http://s3.amazonaws.com/doc/2006-03-01/">
          <Name>b</Name><Prefix>web/</Prefix><KeyCount>3</KeyCount><MaxKeys>2</MaxKeys>
          <IsTruncated>true</IsTruncated><NextContinuationToken>tok/en+1</NextContinuationToken>
          <Contents><Key>web/a &amp; b.txt</Key><LastModified>2026-12-05T17:42:08.000Z</LastModified>
            <ETag>&quot;9b2c&quot;</ETag><Size>1214336</Size><StorageClass>GLACIER_IR</StorageClass></Contents>
          <Contents><Key>web/c.txt</Key><LastModified>2026-12-05T17:42:08Z</LastModified><Size>1</Size></Contents>
          <CommonPrefixes><Prefix>web/images/</Prefix></CommonPrefixes>
        </ListBucketResult>
        """
        let transport = MockTransport([.init(status: 200, body: xml)])
        let client = S3Client(endpoint: local, credentials: credentials, transport: transport)
        let page = try await client.listObjects(bucket: "b", prefix: "web/", continuationToken: "x y")

        #expect(page.objects.count == 2)
        #expect(page.objects[0].key == "web/a & b.txt")
        #expect(page.objects[0].eTag == "9b2c")
        #expect(page.objects[0].size == 1_214_336)
        #expect(page.objects[0].storageClass == "GLACIER_IR")
        #expect(page.objects[0].lastModified != nil)
        #expect(page.objects[1].storageClass == "STANDARD")
        #expect(page.objects[1].lastModified != nil)
        #expect(page.commonPrefixes == ["web/images/"])
        #expect(page.isTruncated)
        #expect(page.nextContinuationToken == "tok/en+1")

        let url = try #require(transport.requests.first?.url)
        #expect(url.path(percentEncoded: true) == "/b")
        #expect(url.query(percentEncoded: true) == "continuation-token=x%20y&delimiter=%2F&encoding-type=url&list-type=2&max-keys=1000&prefix=web%2F")
    }

    @Test func mapsErrorDocument() async throws {
        let xml = """
        <Error><Code>NoSuchBucket</Code><Message>The specified bucket does not exist</Message>
        <RequestId>17E2A9C4</RequestId></Error>
        """
        let client = S3Client(endpoint: local, credentials: credentials,
                              transport: MockTransport([.init(status: 404, body: xml)]))
        let error = await #expect(throws: S3ServiceError.self) {
            _ = try await client.listObjects(bucket: "missing")
        }
        #expect(error?.code == "NoSuchBucket")
        #expect(error?.requestID == "17E2A9C4")
        #expect(error?.operation == "ListObjectsV2")
    }

    @Test func detectsNotImplemented() {
        let error = S3ServiceError.from(operation: "GetBucketLifecycleConfiguration", statusCode: 501,
                                        headers: [:], body: Data())
        #expect(error.isNotImplemented)
        #expect(error.code == "NotImplemented")
    }

    @Test func followsRegionRedirectOnce() async throws {
        let redirect = """
        <Error><Code>PermanentRedirect</Code><Message>Use the regional endpoint</Message></Error>
        """
        let transport = MockTransport([
            .init(status: 301, headers: ["x-amz-bucket-region": "eu-central-1"], body: redirect),
            .init(status: 200, body: "<ListBucketResult><IsTruncated>false</IsTruncated></ListBucketResult>"),
        ])
        let client = S3Client(endpoint: .aws(region: "us-east-1"), credentials: credentials, transport: transport)
        _ = try await client.listObjects(bucket: "acme.logs")

        #expect(transport.requests.count == 2)
        let second = try #require(transport.requests.last)
        #expect(second.url?.host == "s3.eu-central-1.amazonaws.com")
        #expect(second.value(forHTTPHeaderField: "Authorization")?.contains("/eu-central-1/s3/") == true)
    }

    @Test func copyObjectErrorInsideHTTP200() async throws {
        let transport = MockTransport([.init(status: 200, body: "<Error><Code>InternalError</Code><Message>retry</Message></Error>")])
        let client = S3Client(endpoint: local, credentials: credentials, transport: transport)
        await #expect(throws: S3ServiceError.self) {
            try await client.copyObject(sourceBucket: "a", sourceKey: "k 1", bucket: "b", key: "k")
        }
        #expect(transport.requests.first?.value(forHTTPHeaderField: "x-amz-copy-source") == "/a/k%201")
    }

    @Test func putSendsEncryptionAndMetadataHeaders() async throws {
        let transport = MockTransport([.init(status: 200, headers: ["x-amz-version-id": "v1"])])
        let client = S3Client(endpoint: local, credentials: credentials, transport: transport)
        let version = try await client.putObject(bucket: "b", key: "k", data: Data("x".utf8), options: PutOptions(
            contentType: "text/plain", encryption: .kms(keyID: "alias/prod", bucketKey: true),
            userMetadata: ["Uploaded-By": "ci"]))
        #expect(version == "v1")
        let request = try #require(transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "x-amz-server-side-encryption") == "aws:kms")
        #expect(request.value(forHTTPHeaderField: "x-amz-server-side-encryption-aws-kms-key-id") == "alias/prod")
        #expect(request.value(forHTTPHeaderField: "x-amz-meta-uploaded-by") == "ci")
        #expect(request.value(forHTTPHeaderField: "Authorization")?.contains("x-amz-server-side-encryption") == true)
    }
}

@Suite("Listing key encoding")
struct ListingKeyEncodingTests {
    let credentials = StaticCredentialsProvider(AWSCredentials(accessKeyID: "AK", secretAccessKey: "SK"))
    let local = S3Endpoint(baseURL: URL(string: "http://127.0.0.1:9000")!, region: "us-east-1")

    @Test func decodesDeclaredURLEncoding() async throws {
        let xml = """
        <ListBucketResult><EncodingType>url</EncodingType><IsTruncated>false</IsTruncated>
        <Contents><Key>Zrzut+ekranu+2026%2B1.png</Key><Size>1</Size></Contents>
        <Contents><Key>za%C5%BC%C3%B3%C5%82%C4%87%25.txt</Key><Size>1</Size></Contents>
        <CommonPrefixes><Prefix>folder+one%2F</Prefix></CommonPrefixes></ListBucketResult>
        """
        let client = S3Client(endpoint: local, credentials: credentials, transport: MockTransport([.init(status: 200, body: xml)]))
        let page = try await client.listObjects(bucket: "b")
        #expect(page.objects.map(\.key) == ["Zrzut ekranu 2026+1.png", "zażółć%.txt"])
        #expect(page.commonPrefixes == ["folder one/"])
    }

    @Test func keepsRawKeysWhenServerIgnoresEncodingType() async throws {
        let xml = "<ListBucketResult><IsTruncated>false</IsTruncated><Contents><Key>a+b%20c.txt</Key><Size>1</Size></Contents></ListBucketResult>"
        let client = S3Client(endpoint: local, credentials: credentials, transport: MockTransport([.init(status: 200, body: xml)]))
        let page = try await client.listObjects(bucket: "b")
        #expect(page.objects.map(\.key) == ["a+b%20c.txt"])
    }
}

@Suite("Local network denial")
struct LocalNetworkDenialTests {
    @Test func detectsProhibitedPath() {
        let error = NSError(domain: NSURLErrorDomain, code: URLError.notConnectedToInternet.rawValue,
                            userInfo: ["_NSURLErrorNWPathKey": "unsatisfied (Local network prohibited), interface: en0"])
        let client = S3ClientError.transportFailure(error)
        #expect(client.isLocalNetworkDenied)
        #expect(client.isOffline)
    }

    @Test func plainOfflineIsNotDenial() {
        let client = S3ClientError.transportFailure(URLError(.notConnectedToInternet))
        #expect(!client.isLocalNetworkDenied)
    }
}
