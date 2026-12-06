import Foundation
import Testing
import BucketeerCore

/// Runs against a real S3-compatible server. Disabled unless `BUCKETEER_IT=1`.
///
/// Defaults match `docker-compose.yml` (Silo on 127.0.0.1:19000). Override with
/// `BUCKETEER_IT_ENDPOINT`, `BUCKETEER_IT_REGION`, `BUCKETEER_IT_ACCESS_KEY`, `BUCKETEER_IT_SECRET_KEY`.
enum IntegrationConfig {
    static let env = ProcessInfo.processInfo.environment
    static let enabled = env["BUCKETEER_IT"] == "1"

    static func client() -> S3Client {
        let endpoint = S3Endpoint(
            baseURL: URL(string: env["BUCKETEER_IT_ENDPOINT"] ?? "http://127.0.0.1:19000")!,
            region: env["BUCKETEER_IT_REGION"] ?? "us-east-1")
        let credentials = AWSCredentials(
            accessKeyID: env["BUCKETEER_IT_ACCESS_KEY"] ?? "bucketeer",
            secretAccessKey: env["BUCKETEER_IT_SECRET_KEY"] ?? "bucketeer-test-secret")
        return S3Client(endpoint: endpoint, credentials: StaticCredentialsProvider(credentials))
    }
}

@Suite("Integration — S3-compatible server", .enabled(if: IntegrationConfig.enabled), .serialized)
struct SiloIntegrationTests {
    let client = IntegrationConfig.client()

    @Test func objectLifecycleRoundTrip() async throws {
        let bucket = "bucketeer-it-\(UUID().uuidString.prefix(8).lowercased())"
        try await client.createBucket(bucket)
        defer { Task { [client] in try? await client.deleteBucket(bucket) } }

        let buckets = try await client.listBuckets()
        #expect(buckets.contains { $0.name == bucket })

        let keys = ["web/images/hero.webp", "web/index.html", "web/folder one/zażółć & co.txt", "root.txt"]
        for key in keys {
            try await client.putObject(bucket: bucket, key: key, data: Data("hello \(key)".utf8),
                                       options: PutOptions(contentType: "text/plain", userMetadata: ["uploaded-by": "it"]))
        }

        let rootPage = try await client.listObjects(bucket: bucket)
        #expect(rootPage.objects.map(\.key) == ["root.txt"])
        #expect(rootPage.commonPrefixes == ["web/"])

        let webPage = try await client.listObjects(bucket: bucket, prefix: "web/")
        #expect(Set(webPage.objects.map(\.key)) == ["web/index.html"])
        #expect(Set(webPage.commonPrefixes) == ["web/images/", "web/folder one/"])

        // Paging with max-keys = 1 over all keys (no delimiter).
        var collected: [String] = []
        var token: String?
        repeat {
            let page = try await client.listObjects(bucket: bucket, delimiter: nil, continuationToken: token, maxKeys: 1)
            collected += page.objects.map(\.key)
            token = page.nextContinuationToken
        } while token != nil
        #expect(Set(collected) == Set(keys))

        let unicodeKey = "web/folder one/zażółć & co.txt"
        let head = try await client.headObject(bucket: bucket, key: unicodeKey)
        #expect(head.contentType == "text/plain")
        #expect(head.userMetadata["uploaded-by"] == "it")
        #expect(head.size == Int64("hello \(unicodeKey)".utf8.count))

        let body = try await client.getObject(bucket: bucket, key: unicodeKey)
        #expect(String(decoding: body, as: UTF8.self) == "hello \(unicodeKey)")
        let range = try await client.getObject(bucket: bucket, key: "root.txt", range: 0...4)
        #expect(String(decoding: range, as: UTF8.self) == "hello")

        try await client.copyObject(sourceBucket: bucket, sourceKey: unicodeKey, bucket: bucket, key: "copy/zażółć.txt")
        let copied = try await client.getObject(bucket: bucket, key: "copy/zażółć.txt")
        #expect(copied == body)

        let missing = await #expect(throws: S3ServiceError.self) {
            _ = try await client.getObject(bucket: bucket, key: "nope")
        }
        #expect(missing?.code == "NoSuchKey")

        for key in keys + ["copy/zażółć.txt"] {
            try await client.deleteObject(bucket: bucket, key: key)
        }
        let empty = try await client.listObjects(bucket: bucket, delimiter: nil)
        #expect(empty.objects.isEmpty)
        try await client.deleteBucket(bucket)
    }
}
