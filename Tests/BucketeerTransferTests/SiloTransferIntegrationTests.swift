import BucketeerCore
import CryptoKit
import Foundation
import Testing
@testable import BucketeerTransfer

/// Transfer engine against a real S3-compatible server (Silo on 127.0.0.1:19000). Only with `BUCKETEER_IT=1`.
enum TransferIntegrationConfig {
    static let env = ProcessInfo.processInfo.environment
    static let enabled = env["BUCKETEER_IT"] == "1"

    static var endpoint: S3Endpoint {
        S3Endpoint(baseURL: URL(string: env["BUCKETEER_IT_ENDPOINT"] ?? "http://127.0.0.1:19000")!,
                   region: env["BUCKETEER_IT_REGION"] ?? "us-east-1")
    }

    static var credentials: AWSCredentials {
        AWSCredentials(accessKeyID: env["BUCKETEER_IT_ACCESS_KEY"] ?? "bucketeer",
                       secretAccessKey: env["BUCKETEER_IT_SECRET_KEY"] ?? "bucketeer-test-secret")
    }
}

/// Counts control requests sent through the S3 client (streamed transfers use the engine's own session).
final class CountingTransport: HTTPTransport, @unchecked Sendable {
    let inner = URLSessionTransport(session: URLSession(configuration: .ephemeral))
    private let lock = NSLock()
    private var counts: [String: Int] = [:]

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let query = request.url?.query ?? ""
        let method = request.httpMethod ?? "GET"
        let name: String
        if method == "POST" && query.hasPrefix("uploads") { name = "CreateMultipartUpload" }
        else if method == "GET" && query.contains("uploadId=") { name = "ListParts" }
        else if method == "POST" && query.contains("uploadId=") { name = "CompleteMultipartUpload" }
        else { name = method }
        lock.withLock { counts[name, default: 0] += 1 }
        return try await inner.send(request)
    }

    func count(_ name: String) -> Int { lock.withLock { counts[name] ?? 0 } }
}

struct SiloProvider: TransferClientProvider {
    let transport = CountingTransport()

    var client: S3Client {
        S3Client(endpoint: TransferIntegrationConfig.endpoint,
                 credentials: StaticCredentialsProvider(TransferIntegrationConfig.credentials), transport: transport)
    }

    func connection(for accountID: String) async throws -> TransferConnection {
        TransferConnection(client: client, sessionConfiguration: .ephemeral)
    }
}

@Suite("Integration — transfer engine on Silo", .enabled(if: TransferIntegrationConfig.enabled), .serialized)
struct SiloTransferIntegrationTests {
    let directory: URL

    init() {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("bucketeer-transfer-it-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    private func makeBucket(_ client: S3Client) async throws -> String {
        let bucket = "bucketeer-tr-\(UUID().uuidString.prefix(8).lowercased())"
        try await client.createBucket(bucket)
        return bucket
    }

    private func dropBucket(_ client: S3Client, _ bucket: String) async {
        var token: String?
        repeat {
            guard let page = try? await client.listObjects(bucket: bucket, delimiter: nil, continuationToken: token) else { break }
            _ = try? await client.deleteObjects(bucket: bucket, objects: page.objects.map { S3ObjectIdentifier(key: $0.key) })
            token = page.nextContinuationToken
        } while token != nil
        if let uploads = try? await client.listMultipartUploads(bucket: bucket) {
            for upload in uploads.uploads { try? await client.abortMultipartUpload(bucket: bucket, key: upload.key, uploadID: upload.uploadID) }
        }
        try? await client.deleteBucket(bucket)
        try? FileManager.default.removeItem(at: directory)
    }

    private func engine(_ provider: SiloProvider, journal: URL? = nil,
                        _ configure: (inout TransferConfiguration) -> Void = { _ in }) -> TransferEngine {
        var configuration = TransferConfiguration()
        configuration.temporaryDirectory = directory.appendingPathComponent("tmp")
        configuration.cacheDirectory = directory.appendingPathComponent("cache")
        configure(&configuration)
        return TransferEngine(configuration: configuration, journalDirectory: journal, provider: provider)
    }

    private func write(_ relative: String, _ data: Data) -> URL {
        let url = directory.appendingPathComponent(relative)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url)
        return url
    }

    @Test func folderUploadAndPrefixDownloadRoundTrip() async throws {
        let provider = SiloProvider()
        let client = provider.client
        let bucket = try await makeBucket(client)
        defer { Task { await dropBucket(client, bucket) } }
        let files = ["Site/index.html": Data("<html/>".utf8), "Site/css/app.css": Data("body{}".utf8),
                     "Site/img/deep/zażółć logo.png": randomData(300_000), "Site/empty.txt": Data()]
        for (path, data) in files { _ = write("src/" + path, data) }
        let engine = engine(provider)

        let upload = await engine.upload([LocalLocation(url: directory.appendingPathComponent("src/Site"))], toBucket: bucket,
                                         prefix: "web/", accountID: "silo")
        let uploaded = await engine.waitUntilSettled(upload)
        #expect(uploaded?.state == .completed)
        #expect(uploaded?.completedItems == 4)
        let head = try await client.headObject(bucket: bucket, key: "web/Site/css/app.css")
        #expect(head.contentType == "text/css")

        let destination = directory.appendingPathComponent("dl")
        let download = await engine.download([.prefix("web/Site/")], fromBucket: bucket, accountID: "silo",
                                             to: LocalLocation(url: destination))
        #expect(await engine.waitUntilSettled(download)?.state == .completed)
        for (path, data) in files {
            #expect(try Data(contentsOf: destination.appendingPathComponent(path)) == data)
        }
    }

    @Test func multipartUploadOver20MiB() async throws {
        let provider = SiloProvider()
        let client = provider.client
        let bucket = try await makeBucket(client)
        defer { Task { await dropBucket(client, bucket) } }
        let data = randomData(22 * 1024 * 1024 + 123)
        let file = write("big.bin", data)
        let engine = engine(provider)
        let id = await engine.upload([LocalLocation(url: file)], toBucket: bucket, accountID: "silo",
                                     options: UploadOptions(userMetadata: ["origin": "it"]))
        #expect(await engine.waitUntilSettled(id)?.state == .completed)
        let head = try await client.headObject(bucket: bucket, key: "big.bin")
        #expect(head.size == Int64(data.count))
        #expect(head.eTag?.hasSuffix("-3") == true)
        #expect(head.userMetadata["origin"] == "it")
        #expect(provider.transport.count("CreateMultipartUpload") == 1)

        let back = try await engine.downloadToCache(bucket: bucket, key: "big.bin", accountID: "silo")
        #expect(try Data(contentsOf: back) == data)
    }

    @Test func multipartUploadResumesAfterEngineTeardown() async throws {
        let firstProvider = SiloProvider()
        let client = firstProvider.client
        let bucket = try await makeBucket(client)
        defer { Task { await dropBucket(client, bucket) } }
        let data = randomData(30 * 1024 * 1024)
        let file = write("resume.bin", data)
        let journal = directory.appendingPathComponent("journal")
        let configure: (inout TransferConfiguration) -> Void = {
            $0.partSize = 5 * 1024 * 1024
            $0.maxConcurrentParts = 1
            $0.uploadSpeedLimit = 10 * 1024 * 1024
        }
        let first = engine(firstProvider, journal: journal, configure)
        let id = await first.upload([LocalLocation(url: file)], toBucket: bucket, accountID: "silo")
        #expect(await eventually(timeout: 30) { (await first.items(of: id).first?.item.multipart?.parts.count ?? 0) >= 2 })
        await first.flushJournal()
        let crashed = directory.appendingPathComponent("crashed")
        try FileManager.default.copyItem(at: journal, to: crashed)
        await first.pauseAll()

        let secondProvider = SiloProvider()
        let second = engine(secondProvider, journal: crashed)
        #expect(await second.restore() == 1)
        let restored = try #require(await second.jobSnapshot(id))
        #expect(restored.state == .interrupted)
        #expect(restored.transferredBytes >= 10 * 1024 * 1024)
        await second.resume(id)
        let result = await second.waitUntilSettled(id)
        #expect(result?.state == .completed)
        #expect(secondProvider.transport.count("CreateMultipartUpload") == 0)
        #expect(secondProvider.transport.count("ListParts") == 1)
        let head = try await client.headObject(bucket: bucket, key: "resume.bin")
        #expect(head.size == Int64(data.count))
        let downloaded = try await client.getObject(bucket: bucket, key: "resume.bin")
        #expect(downloaded == data)
    }

    @Test func downloadResumesFromPartialFile() async throws {
        let provider = SiloProvider()
        let client = provider.client
        let bucket = try await makeBucket(client)
        defer { Task { await dropBucket(client, bucket) } }
        let data = randomData(12 * 1024 * 1024)
        try await client.putObject(bucket: bucket, key: "movie.mov", data: data)
        let journal = directory.appendingPathComponent("journal")
        let destination = directory.appendingPathComponent("downloads")
        let first = engine(provider, journal: journal) { $0.downloadSpeedLimit = 4 * 1024 * 1024 }
        let id = await first.download([.object("movie.mov")], fromBucket: bucket, accountID: "silo", to: LocalLocation(url: destination))
        let partial = destination.appendingPathComponent("movie.mov.part")
        #expect(await eventually(timeout: 30) {
            ((try? FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.int64Value ?? 0) > 3 * 1024 * 1024
        })
        await first.flushJournal()
        let crashed = directory.appendingPathComponent("crashed")
        try FileManager.default.copyItem(at: journal, to: crashed)
        await first.pauseAll()
        let partialSize = (try FileManager.default.attributesOfItem(atPath: partial.path)[.size] as? NSNumber)?.int64Value ?? 0
        #expect(partialSize > 0 && partialSize < Int64(data.count))

        let second = engine(SiloProvider(), journal: crashed)
        #expect(await second.restore() == 1)
        await second.resume(id)
        let result = await second.waitUntilSettled(id)
        #expect(result?.state == .completed)
        #expect(try Data(contentsOf: destination.appendingPathComponent("movie.mov")) == data)
        #expect(!FileManager.default.fileExists(atPath: partial.path))
    }

    @Test func prefixCopyMoveAndRecursiveDelete() async throws {
        let provider = SiloProvider()
        let client = provider.client
        let bucket = try await makeBucket(client)
        defer { Task { await dropBucket(client, bucket) } }
        let keys = ["logs/2025/a.log", "logs/2025/b.log", "logs/2026/c.log", "logs/readme.txt"]
        for key in keys { try await client.putObject(bucket: bucket, key: key, data: Data(key.utf8)) }
        let engine = engine(provider)

        let copy = await engine.copy([.into(prefix: "backup/", source: .prefix("logs/"))], fromBucket: bucket, toBucket: bucket,
                                     accountID: "silo")
        #expect(await engine.waitUntilSettled(copy)?.completedItems == 4)
        let copied = try await client.getObject(bucket: bucket, key: "backup/logs/2026/c.log")
        #expect(copied == Data("logs/2026/c.log".utf8))

        let rename = await engine.rename(bucket: bucket, from: "logs/", to: "archive/", accountID: "silo")
        #expect(await engine.waitUntilSettled(rename)?.state == .completed)
        let afterRename = try await client.listObjects(bucket: bucket, delimiter: nil).objects.map(\.key).sorted()
        #expect(afterRename == ["archive/2025/a.log", "archive/2025/b.log", "archive/2026/c.log", "archive/readme.txt",
                                "backup/logs/2025/a.log", "backup/logs/2025/b.log", "backup/logs/2026/c.log", "backup/logs/readme.txt"])

        let move = await engine.copy([CopyEntry(source: .object("archive/readme.txt"), destination: "README.txt")],
                                     fromBucket: bucket, toBucket: bucket, accountID: "silo", move: true)
        #expect(await engine.waitUntilSettled(move)?.state == .completed)

        let estimate = try await engine.estimate([.prefix("backup/")], inBucket: bucket, accountID: "silo", kind: .delete)
        #expect(estimate.objects == 4)
        let delete = await engine.delete([.prefix("backup/"), .prefix("archive/")], fromBucket: bucket, accountID: "silo")
        let deleted = await engine.waitUntilSettled(delete)
        #expect(deleted?.state == .completed)
        #expect(deleted?.completedItems == 7)
        let remaining = try await client.listObjects(bucket: bucket, delimiter: nil).objects.map(\.key)
        #expect(remaining == ["README.txt"])
    }

    @Test func conflictKeepBoth() async throws {
        let provider = SiloProvider()
        let client = provider.client
        let bucket = try await makeBucket(client)
        defer { Task { await dropBucket(client, bucket) } }
        let file = write("photo.jpg", Data("first".utf8))
        let engine = engine(provider) { $0.conflictPolicy = .keepBoth }
        let first = await engine.upload([LocalLocation(url: file)], toBucket: bucket, prefix: "pics/", accountID: "silo")
        #expect(await engine.waitUntilSettled(first)?.state == .completed)
        try Data("second".utf8).write(to: file)
        let second = await engine.upload([LocalLocation(url: file)], toBucket: bucket, prefix: "pics/", accountID: "silo")
        #expect(await engine.waitUntilSettled(second)?.state == .completed)
        try Data("third".utf8).write(to: file)
        let third = await engine.upload([LocalLocation(url: file)], toBucket: bucket, prefix: "pics/", accountID: "silo")
        #expect(await engine.waitUntilSettled(third)?.state == .completed)
        #expect(try await client.getObject(bucket: bucket, key: "pics/photo.jpg") == Data("first".utf8))
        #expect(try await client.getObject(bucket: bucket, key: "pics/photo 2.jpg") == Data("second".utf8))
        #expect(try await client.getObject(bucket: bucket, key: "pics/photo 3.jpg") == Data("third".utf8))

        // Copy onto an existing key with keep-both as well.
        let copy = await engine.copy([CopyEntry(source: .object("pics/photo 2.jpg"), destination: "pics/photo.jpg")],
                                     fromBucket: bucket, toBucket: bucket, accountID: "silo")
        #expect(await engine.waitUntilSettled(copy)?.state == .completed)
        #expect(try await client.getObject(bucket: bucket, key: "pics/photo 4.jpg") == Data("second".utf8))
    }

    /// Reported problem: ~4 MB/s against a 1–2 MB/s limit, and “52.4 MB of 52.4 MB” at part 5 of 7.
    @Test func uploadLimitHoldsOnLoopbackAndProgressWaitsForAcknowledgement() async throws {
        let provider = SiloProvider()
        let client = provider.client
        let bucket = try await makeBucket(client)
        defer { Task { await dropBucket(client, bucket) } }
        let data = randomData(12 * 1024 * 1024)
        let file = write("limited.bin", data)
        let limit: Int64 = 2 * 1024 * 1024
        let engine = engine(provider) {
            $0.multipartThreshold = 6 * 1024 * 1024
            $0.partSize = 5 * 1024 * 1024
            $0.maxConcurrentParts = 3
            $0.uploadSpeedLimit = limit
        }
        let start = Date()
        let id = await engine.upload([LocalLocation(url: file)], toBucket: bucket, accountID: "silo")
        var sawFullBeforeCompletion = false
        var overTotal = false
        while true {
            guard let job = await engine.jobSnapshot(id) else { break }
            if job.transferredBytes > job.totalBytes { overTotal = true }
            if !job.state.isFinished && job.totalBytes > 0 && job.transferredBytes >= job.totalBytes { sawFullBeforeCompletion = true }
            if job.state.isFinished { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(await engine.jobSnapshot(id)?.state == .completed)
        #expect(!overTotal)
        #expect(!sawFullBeforeCompletion)
        // 12 MiB at 2 MiB/s with a 1-second burst: ≥ 5 s; allow 15 % for timing.
        let rate = Double(data.count) / elapsed
        #expect(rate < Double(limit) * 1.15 * 6 / 5)
        #expect(elapsed > 4.5)
        let downloaded = try await client.getObject(bucket: bucket, key: "limited.bin")
        #expect(downloaded == data)
    }
}
