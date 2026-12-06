import BucketeerCore
import Foundation
import Testing
@testable import BucketeerTransfer

@Suite("Part sizing and helpers")
struct PartSizingTests {
    @Test func automaticPartSize() throws {
        let mib: Int64 = 1024 * 1024
        #expect(try PartSizing.partSize(for: 20 * mib) == 8 * mib)
        #expect(try PartSizing.partSize(for: 20 * mib, preferred: 1 * mib) == 5 * mib)
        // 100 GiB needs > 10 MiB parts to stay within 10,000 parts.
        let big: Int64 = 100 * 1024 * mib
        let part = try PartSizing.partSize(for: big)
        #expect(PartSizing.partCount(for: big, partSize: part) <= 10_000)
        #expect(part % mib == 0)
        // 5 TiB is the maximum object size; parts never exceed 5 GiB.
        let max = PartSizing.maximumObjectSize
        let maxPart = try PartSizing.partSize(for: max)
        #expect(maxPart <= S3Client.maximumPartSize)
        #expect(PartSizing.partCount(for: max, partSize: maxPart) <= 10_000)
        #expect(throws: TransferError.self) { try PartSizing.partSize(for: max + 1) }
        #expect(PartSizing.partCount(for: 0, partSize: 8 * mib) == 1)
        #expect(PartSizing.range(part: 3, partSize: 10, totalSize: 25) == 20..<25)
    }

    @Test func keepBothNames() {
        #expect(RemotePaths.numbered("a.txt", 2) == "a 2.txt")
        #expect(RemotePaths.numbered("noext", 3) == "noext 3")
        #expect(RemotePaths.numbered("dir/", 2) == "dir 2/")
        #expect(RemotePaths.numbered(".bashrc", 2) == ".bashrc 2")
        #expect(RemotePaths.numbered("a.tar.gz", 2) == "a.tar 2.gz")
        #expect(RemotePaths.lastComponent(of: "a/b/c.txt") == "c.txt")
        #expect(RemotePaths.lastComponent(of: "a/b/", keepTrailingSlash: true) == "b/")
        #expect(RemotePaths.parent(of: "a/b/c.txt") == "a/b/")
        #expect(RemotePaths.safeLocalComponents("../x/./y//z") == ["x", "y", "z"])
    }

    @Test func errorClassification() {
        let slow = S3ServiceError.make(operation: "PutObject", statusCode: 503, code: "SlowDown", message: "")
        let denied = S3ServiceError.make(operation: "PutObject", statusCode: 403, code: "AccessDenied", message: "")
        let expired = S3ServiceError.make(operation: "PutObject", statusCode: 400, code: "ExpiredToken", message: "")
        #expect(ErrorClassifier.classify(slow, provider: nil) == .transient)
        #expect(ErrorClassifier.classify(denied, provider: nil) == .permanent)
        #expect(ErrorClassifier.classify(expired, provider: nil) == .signIn)
        #expect(ErrorClassifier.classify(URLError(.networkConnectionLost), provider: nil) == .transient)
        #expect(ErrorClassifier.classify(CancellationError(), provider: nil) == .cancelled)
        #expect(ErrorClassifier.classify(SignInExpired(), provider: nil) == .signIn)
        #expect(ErrorClassifier.classify(CocoaError(.fileWriteNoPermission), provider: nil) == .needsAccess)
    }

    @Test func tokenBucket() {
        let bucket = TokenBucket(bytesPerSecond: 1000)
        #expect(bucket.consume(500) == 0)
        let delay = bucket.consume(2000)
        #expect(delay > 1 && delay < 2)
        let unlimited = TokenBucket(bytesPerSecond: nil)
        #expect(unlimited.consume(1 << 30) == 0)
    }

    @Test func inFlightBytesAreProvisionalUntilCommitted() {
        let board = InFlightBoard()
        let job = UUID()
        // A part handed to the socket in full counts at most 90 % until the server acknowledged it.
        board.begin(job: job, slot: "p1", capacity: 1000)
        board.add(job: job, slot: "p1", 1000)
        #expect(board.total(job: job) == 900)
        // Over-reporting (e.g. a re-sent body) never exceeds the cap either.
        board.add(job: job, slot: "p1", 500)
        #expect(board.total(job: job) == 900)
        board.begin(job: job, slot: "p2", capacity: 1000)
        board.add(job: job, slot: "p2", 300)
        #expect(board.total(job: job) == 1200)
        // A retry starts the slot over.
        board.reset(job: job, slot: "p2")
        #expect(board.total(job: job) == 900)
        board.clear(job: job, slot: "p1")
        #expect(board.total(job: job) == 0)
        // Slots without a capacity (downloads: bytes actually received) count in full.
        board.add(job: job, slot: "d", 1234)
        #expect(board.total(job: job) == 1234)
    }

    @Test func uploadBodyPumpIsPacedByTheLimit() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pump-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let data = randomData(600_000)
        let file = directory.appendingPathComponent("body.bin")
        try data.write(to: file)
        let pump = UploadBodyPump(fileURL: file, length: Int64(data.count), limiter: TokenBucket(bytesPerSecond: 200_000))
        let stream = try #require(pump.start())
        stream.open()
        defer { stream.close() }
        let start = Date()
        var received = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            received.append(buffer, count: count)
        }
        let elapsed = Date().timeIntervalSince(start)
        #expect(received == data)
        // 600 kB at 200 kB/s with a 1-second burst allowance: about 2 s, never the instant read of the old path.
        #expect(elapsed > 1.6)
        #expect(elapsed < 4)
    }

    @Test func retryPolicyRetriesTransientOnly() async throws {
        let calls = Box(0)
        let policy = RetryPolicy(maxRetries: 3, baseDelay: 0.001, provider: nil)
        let value = try await policy.run { () async throws -> Int in
            calls.mutate { $0 += 1 }
            if calls.value < 3 { throw S3ServiceError.make(operation: "x", statusCode: 500, code: "InternalError", message: "") }
            return 42
        }
        #expect(value == 42)
        #expect(calls.value == 3)

        calls.value = 0
        await #expect(throws: S3ServiceError.self) {
            try await policy.run { () async throws -> Int in
                calls.mutate { $0 += 1 }
                throw S3ServiceError.make(operation: "x", statusCode: 403, code: "AccessDenied", message: "")
            }
        }
        #expect(calls.value == 1)
    }
}

@Suite("Transfer engine with a fake S3 server")
struct TransferEngineTests {
    // MARK: Upload

    @Test func folderUploadPreservesStructure() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let root = env.folder("Photos")
        env.file("Photos/a.txt", Data("alpha".utf8))
        env.file("Photos/sub/b.json", Data("{}".utf8))
        env.file("Photos/sub/deeper/c.bin", randomData(1000))
        env.file("Photos/.DS_Store", Data("junk".utf8))
        let single = env.file("single.html", Data("<html/>".utf8))

        let engine = env.engine()
        let id = await engine.upload([LocalLocation(url: root), LocalLocation(url: single)], toBucket: "bucket",
                                     prefix: "up/", accountID: "acc")
        let result = await engine.waitUntilSettled(id)
        #expect(result?.state == .completed)
        #expect(result?.completedItems == 4)
        #expect(env.store.keys("bucket") == ["up/Photos/a.txt", "up/Photos/sub/b.json", "up/Photos/sub/deeper/c.bin", "up/single.html"])
        #expect(env.store.object("bucket", "up/Photos/a.txt")?.data == Data("alpha".utf8))
        #expect(env.store.object("bucket", "up/Photos/a.txt")?.contentType == "text/plain")
        #expect(env.store.object("bucket", "up/single.html")?.contentType == "text/html")
        // Plain HTTP: the body SHA-256 is signed, Content-MD5 is sent.
        let put = try #require(env.store.requests("PutObject").first)
        #expect(put.header("x-amz-content-sha256") != "UNSIGNED-PAYLOAD")
        #expect(put.header("Content-MD5") != nil)
    }

    @Test func uploadOptionsAreSent() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let file = env.file("doc.txt", Data("x".utf8))
        let engine = env.engine()
        let options = UploadOptions(storageClass: "STANDARD_IA", encryption: .s3, userMetadata: ["Owner": "me"])
        let id = await engine.upload([LocalLocation(url: file)], toBucket: "bucket", accountID: "acc", options: options)
        #expect(await engine.waitUntilSettled(id)?.state == .completed)
        let object = try #require(env.store.object("bucket", "doc.txt"))
        #expect(object.storageClass == "STANDARD_IA")
        #expect(object.sse == "AES256")
        #expect(object.metadata["owner"] == "me")
    }

    @Test func multipartUpload() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let data = randomData(13 * 1024 * 1024)
        let file = env.file("big.bin", data)
        let engine = env.engine { $0.multipartThreshold = 6 * 1024 * 1024; $0.partSize = 5 * 1024 * 1024 }
        let id = await engine.upload([LocalLocation(url: file)], toBucket: "bucket", accountID: "acc")
        let result = await engine.waitUntilSettled(id)
        #expect(result?.state == .completed)
        #expect(result?.transferredBytes == Int64(data.count))
        let object = try #require(env.store.object("bucket", "big.bin"))
        #expect(object.data == data)
        #expect(object.eTag.hasSuffix("-3"))
        #expect(env.store.requests("UploadPart").count == 3)
        #expect(env.store.uploadCount() == 0)
    }

    @Test func transientErrorsAreRetriedPermanentOnesFailImmediately() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let file = env.file("big.bin", randomData(11 * 1024 * 1024))
        env.store.injector = { request, attempt in
            if request.operation == "UploadPart" && request.query["partNumber"] == "2" && attempt <= 2 {
                return .error(status: 503, code: "SlowDown")
            }
            if request.operation == "PutObject" && request.key == "denied.txt" { return .error(status: 403, code: "AccessDenied") }
            return nil
        }
        let engine = env.engine { $0.multipartThreshold = 6 * 1024 * 1024; $0.partSize = 5 * 1024 * 1024 }
        let id = await engine.upload([LocalLocation(url: file)], toBucket: "bucket", accountID: "acc")
        #expect(await engine.waitUntilSettled(id)?.state == .completed)
        #expect(env.store.requests("UploadPart").filter { $0.query["partNumber"] == "2" }.count == 3)

        let denied = env.file("denied.txt", Data("no".utf8))
        let failing = await engine.upload([LocalLocation(url: denied)], toBucket: "bucket", accountID: "acc")
        let result = await engine.waitUntilSettled(failing)
        #expect(result?.state == .failed)
        #expect(env.store.requests("PutObject").filter { $0.key == "denied.txt" }.count == 1)
        let item = try #require(await engine.items(of: failing).first)
        #expect(item.item.state == .failed)
        #expect(item.item.error?.serviceError?.code == "AccessDenied")
        #expect(item.item.error?.requestID == "fake")
    }

    @Test func rejectedEncryptionPausesTheJob() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let folder = env.folder("many")
        for index in 0..<5 { env.file("many/\(index).txt", Data("\(index)".utf8)) }
        env.store.injector = { request, _ in
            request.operation == "PutObject" ? .error(status: 400, code: "KMS.NotFoundException", message: "Invalid keyId") : nil
        }
        let engine = env.engine { $0.maxConcurrentFiles = 1 }
        let id = await engine.upload([LocalLocation(url: folder)], toBucket: "bucket", accountID: "acc",
                                     options: UploadOptions(encryption: .kms(keyID: "alias/nope", bucketKey: false)))
        let result = await engine.waitUntilSettled(id)
        #expect(result?.state == .paused)
        #expect(result?.pauseReason == .encryptionRejected)
        #expect(env.store.requests("PutObject").count < 5)

        env.store.injector = nil
        await engine.updateUploadOptions(id, options: UploadOptions(encryption: .s3))
        await engine.resume(id)
        let resumed = await engine.waitUntilSettled(id)
        #expect(resumed?.state == .completed)
        #expect(resumed?.completedItems == 5)
    }

    // MARK: Conflicts

    @Test func conflictResolutions() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        env.store.put("bucket", "report.txt", Data("old".utf8))
        let file = env.file("report.txt", Data("new".utf8))
        let answer = Box(ConflictResolution.keepBoth)
        let asked = Box(0)
        let callbacks = TransferCallbacks(resolveConflict: { conflict in
            asked.mutate { $0 += 1 }
            #expect(conflict.name == "report.txt")
            #expect(conflict.isRemote)
            return ConflictDecision(answer.value)
        })
        let engine = env.engine({ $0.conflictPolicy = .ask }, callbacks: callbacks)

        var id = await engine.upload([LocalLocation(url: file)], toBucket: "bucket", accountID: "acc")
        #expect(await engine.waitUntilSettled(id)?.state == .completed)
        #expect(env.store.object("bucket", "report 2.txt")?.data == Data("new".utf8))
        #expect(env.store.object("bucket", "report.txt")?.data == Data("old".utf8))

        answer.value = .skip
        id = await engine.upload([LocalLocation(url: file)], toBucket: "bucket", accountID: "acc")
        let skipped = await engine.waitUntilSettled(id)
        #expect(skipped?.skippedItems == 1)
        #expect(env.store.object("bucket", "report.txt")?.data == Data("old".utf8))

        answer.value = .replace
        id = await engine.upload([LocalLocation(url: file)], toBucket: "bucket", accountID: "acc")
        #expect(await engine.waitUntilSettled(id)?.state == .completed)
        #expect(env.store.object("bucket", "report.txt")?.data == Data("new".utf8))

        answer.value = .stop
        id = await engine.upload([LocalLocation(url: file)], toBucket: "bucket", accountID: "acc")
        #expect(await engine.waitUntilSettled(id)?.state == .cancelled)
        #expect(asked.value == 4)
    }

    @Test func conflictApplyToAllAsksOnce() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let folder = env.folder("docs")
        for index in 0..<6 {
            env.file("docs/\(index).txt", Data("new \(index)".utf8))
            env.store.put("bucket", "docs/\(index).txt", Data("old".utf8))
        }
        let asked = Box(0)
        let callbacks = TransferCallbacks(resolveConflict: { _ in
            asked.mutate { $0 += 1 }
            try? await Task.sleep(nanoseconds: 50_000_000)
            return ConflictDecision(.keepBoth, applyToAll: true)
        })
        let engine = env.engine({ $0.conflictPolicy = .ask }, callbacks: callbacks)
        let id = await engine.upload([LocalLocation(url: folder)], toBucket: "bucket", accountID: "acc")
        #expect(await engine.waitUntilSettled(id)?.completedItems == 6)
        #expect(asked.value == 1)
        #expect(env.store.keys("bucket").filter { $0.contains(" 2.txt") }.count == 6)
    }

    @Test func policyDefaultsWithoutAsking() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        env.store.put("bucket", "a.txt", Data("old".utf8))
        let file = env.file("a.txt", Data("new".utf8))
        let callbacks = TransferCallbacks(resolveConflict: { _ in
            Issue.record("must not ask")
            return ConflictDecision(.stop)
        })
        let engine = env.engine({ $0.conflictPolicy = .skip }, callbacks: callbacks)
        let id = await engine.upload([LocalLocation(url: file)], toBucket: "bucket", accountID: "acc")
        #expect(await engine.waitUntilSettled(id)?.skippedItems == 1)
        // Replace skips the HEAD request entirely.
        env.store.clearLog()
        let replace = await engine.upload([LocalLocation(url: file)], toBucket: "bucket", accountID: "acc", conflictPolicy: .replace)
        #expect(await engine.waitUntilSettled(replace)?.state == .completed)
        #expect(env.store.requests("HeadObject").isEmpty)
        #expect(env.store.object("bucket", "a.txt")?.data == Data("new".utf8))
    }

    // MARK: Download

    @Test func downloadPrefixAndObjects() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        env.store.put("bucket", "logs/2025/a.log", Data("a".utf8))
        env.store.put("bucket", "logs/2025/b/c.log", randomData(300_000))
        env.store.put("bucket", "logs/empty/", Data())
        env.store.put("bucket", "top.txt", Data("top".utf8))
        let destination = env.folder("Downloads")
        let engine = env.engine()
        let id = await engine.download([.prefix("logs/"), .object("top.txt")], fromBucket: "bucket", accountID: "acc",
                                       to: LocalLocation(url: destination))
        let result = await engine.waitUntilSettled(id)
        #expect(result?.state == .completed)
        #expect(result?.completedItems == 4)
        #expect(try Data(contentsOf: destination.appendingPathComponent("logs/2025/a.log")) == Data("a".utf8))
        #expect(try Data(contentsOf: destination.appendingPathComponent("logs/2025/b/c.log")) == env.store.object("bucket", "logs/2025/b/c.log")?.data)
        #expect(try Data(contentsOf: destination.appendingPathComponent("top.txt")) == Data("top".utf8))
        var isDirectory: ObjCBool = false
        #expect(FileManager.default.fileExists(atPath: destination.appendingPathComponent("logs/empty").path, isDirectory: &isDirectory))
        #expect(isDirectory.boolValue)
        let leftovers = try FileManager.default.subpathsOfDirectory(atPath: destination.path).filter { $0.hasSuffix(".part") }
        #expect(leftovers.isEmpty)
    }

    @Test func downloadResumesWithRangeAfterDroppedConnection() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let data = randomData(1_000_000)
        env.store.put("bucket", "video.mov", data)
        env.store.injector = { request, attempt in
            request.operation == "GetObject" && attempt == 1 ? .truncate(bytes: 400_000) : nil
        }
        let destination = env.folder("dl")
        let engine = env.engine()
        let id = await engine.download([.object("video.mov")], fromBucket: "bucket", accountID: "acc",
                                       to: LocalLocation(url: destination))
        #expect(await engine.waitUntilSettled(id)?.state == .completed)
        #expect(try Data(contentsOf: destination.appendingPathComponent("video.mov")) == data)
        let gets = env.store.requests("GetObject")
        #expect(gets.count == 2)
        let range = try #require(gets[1].header("Range"))
        #expect(range.hasPrefix("bytes=") && range != "bytes=0-")
        #expect(gets[1].header("If-Match") == "\"\(md5Hex(data))\"")
    }

    @Test func downloadChecksumMismatchIsRetried() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let data = randomData(200_000)
        env.store.put("bucket", "f.bin", data)
        env.store.injector = { request, attempt in request.operation == "GetObject" && attempt == 1 ? .corrupt : nil }
        let destination = env.folder("dl")
        let engine = env.engine()
        let id = await engine.download([.object("f.bin")], fromBucket: "bucket", accountID: "acc", to: LocalLocation(url: destination))
        #expect(await engine.waitUntilSettled(id)?.state == .completed)
        #expect(try Data(contentsOf: destination.appendingPathComponent("f.bin")) == data)
        #expect(env.store.requests("GetObject").count == 2)
    }

    @Test func downloadKeepBothLocally() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        env.store.put("bucket", "a.txt", Data("remote".utf8))
        let destination = env.folder("dl")
        env.file("dl/a.txt", Data("local".utf8))
        let engine = env.engine { $0.conflictPolicy = .keepBoth }
        let id = await engine.download([.object("a.txt")], fromBucket: "bucket", accountID: "acc", to: LocalLocation(url: destination))
        #expect(await engine.waitUntilSettled(id)?.state == .completed)
        #expect(try Data(contentsOf: destination.appendingPathComponent("a.txt")) == Data("local".utf8))
        #expect(try Data(contentsOf: destination.appendingPathComponent("a 2.txt")) == Data("remote".utf8))
    }

    @Test func destinationWithoutAccessNeedsAccess() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        env.store.put("bucket", "a.txt", Data("x".utf8))
        let blocked = env.folder("blocked")
        let allowed = env.folder("allowed")
        let callbacks = TransferCallbacks(resolveLocation: { location, _ in
            if location.path == blocked.path(percentEncoded: false) { throw CocoaError(.fileReadNoPermission) }
            return LocalAccessGrant(url: location.url)
        })
        let engine = env.engine(callbacks: callbacks)
        let id = await engine.download([.object("a.txt")], fromBucket: "bucket", accountID: "acc", to: LocalLocation(url: blocked))
        let result = await engine.waitUntilSettled(id)
        #expect(result?.state == .needsAccess)

        await engine.relocate(id, to: LocalLocation(url: allowed))
        await engine.resume(id)
        #expect(await engine.waitUntilSettled(id)?.state == .completed)
        #expect(FileManager.default.fileExists(atPath: allowed.appendingPathComponent("a.txt").path))
    }

    @Test func downloadToCacheReusesCachedFile() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        env.store.put("bucket", "docs/report.pdf", Data("pdf".utf8))
        let engine = env.engine()
        let url = try await engine.downloadToCache(bucket: "bucket", key: "docs/report.pdf", accountID: "acc")
        #expect(url.lastPathComponent == "report.pdf")
        #expect(try Data(contentsOf: url) == Data("pdf".utf8))
        let again = try await engine.downloadToCache(bucket: "bucket", key: "docs/report.pdf", accountID: "acc")
        #expect(again == url)
        #expect(env.store.requests("GetObject").count == 1)
        env.store.put("bucket", "docs/report.pdf", Data("pdf v2".utf8))
        let updated = try await engine.downloadToCache(bucket: "bucket", key: "docs/report.pdf", accountID: "acc")
        #expect(try Data(contentsOf: updated) == Data("pdf v2".utf8))
    }

    // MARK: Copy, move, delete

    @Test func copyAndMovePrefix() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        for name in ["a.txt", "sub/b.txt", "sub/c.txt"] { env.store.put("bucket", "src/\(name)", Data(name.utf8)) }
        env.store.createBucket("other")
        let engine = env.engine()

        let copy = await engine.copy([.into(prefix: "backup/", source: .prefix("src/"))], fromBucket: "bucket", toBucket: "other",
                                     accountID: "acc")
        #expect(await engine.waitUntilSettled(copy)?.completedItems == 3)
        #expect(env.store.keys("other") == ["backup/src/a.txt", "backup/src/sub/b.txt", "backup/src/sub/c.txt"])

        let rename = await engine.rename(bucket: "bucket", from: "src/", to: "renamed/", accountID: "acc")
        let result = await engine.waitUntilSettled(rename)
        #expect(result?.state == .completed)
        #expect(env.store.keys("bucket") == ["renamed/a.txt", "renamed/sub/b.txt", "renamed/sub/c.txt"])
        #expect(env.store.requests("DeleteObjects").count == 1)

        let single = await engine.rename(bucket: "bucket", from: "renamed/a.txt", to: "renamed/z.txt", accountID: "acc")
        #expect(await engine.waitUntilSettled(single)?.state == .completed)
        #expect(env.store.object("bucket", "renamed/z.txt")?.data == Data("a.txt".utf8))
        #expect(env.store.object("bucket", "renamed/a.txt") == nil)
    }

    @Test func singleCopySendsPreconditionAndKeepsData() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let data = randomData(64 * 1024)
        env.store.put("bucket", "small.bin", data)
        let engine = env.engine()
        let id = await engine.copy([CopyEntry(source: .object("small.bin"), destination: "copy.bin")], fromBucket: "bucket",
                                   toBucket: "bucket", accountID: "acc")
        #expect(await engine.waitUntilSettled(id)?.state == .completed)
        #expect(env.store.requests("CopyObject").count == 1)
        #expect(env.store.requests("CopyObject").first?.header("x-amz-copy-source-if-match") == "\"\(md5Hex(data))\"")
        #expect(env.store.object("bucket", "copy.bin")?.data == data)
    }

    @Test func largeCopyUsesUploadPartCopy() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let data = randomData(12 * 1024 * 1024)
        env.store.put("bucket", "huge.bin", data, contentType: "video/mp4")
        let engine = env.engine { $0.multipartCopyThreshold = 6 * 1024 * 1024; $0.copyPartSize = 5 * 1024 * 1024 }
        let id = await engine.copy([CopyEntry(source: .object("huge.bin"), destination: "copy.bin")], fromBucket: "bucket",
                                   toBucket: "bucket", accountID: "acc", move: true)
        #expect(await engine.waitUntilSettled(id)?.state == .completed)
        #expect(env.store.requests("CopyObject").isEmpty)
        #expect(env.store.requests("UploadPartCopy").count == 3)
        #expect(env.store.object("bucket", "copy.bin")?.data == data)
        #expect(env.store.object("bucket", "copy.bin")?.contentType == "video/mp4")
        #expect(env.store.object("bucket", "huge.bin") == nil)
    }

    @Test func recursiveDeleteBatchesAndReportsPerKeyFailures() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        for index in 0..<2500 { env.store.put("bucket", String(format: "trash/%05d", index), Data()) }
        env.store.put("bucket", "keep.txt", Data())
        env.store.deleteDenied = ["trash/00042"]
        let engine = env.engine()
        let id = await engine.delete([.prefix("trash/")], fromBucket: "bucket", accountID: "acc")
        let result = await engine.waitUntilSettled(id)
        #expect(result?.state == .completed)
        #expect(result?.totalItems == 2500)
        #expect(result?.failedItems == 1)
        #expect(env.store.requests("DeleteObjects").count == 3)
        #expect(env.store.keys("bucket") == ["keep.txt", "trash/00042"])
        let failed = await engine.items(of: id).first
        #expect(failed?.item.sourceKey == "trash/00042")
        #expect(failed?.item.error?.code == "AccessDenied")
    }

    // MARK: Large operations

    @Test func largeOperationConfirmation() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        for index in 0..<25 { env.store.put("bucket", "p/\(index)", Data(count: 10)) }
        let prompts = Box<[LargeOperationEstimate]>([])
        let allow = Box(false)
        let callbacks = TransferCallbacks(confirmLargeOperation: { prompt in
            prompts.mutate { $0.append(prompt.estimate) }
            var last = prompt.estimate
            for await update in prompt.updates { last = update }
            #expect(last.isComplete)
            #expect(last.objects == 25)
            return allow.value
        })
        let engine = env.engine({ $0.largeOperationThreshold = LargeOperationThreshold(objects: 10, bytes: 1 << 40) },
                                callbacks: callbacks)
        let declined = await engine.delete([.prefix("p/")], fromBucket: "bucket", accountID: "acc")
        #expect(await engine.waitUntilSettled(declined)?.state == .cancelled)
        #expect(env.store.keys("bucket").count == 25)
        #expect(prompts.value.first?.objects == 11)

        allow.value = true
        let accepted = await engine.delete([.prefix("p/")], fromBucket: "bucket", accountID: "acc")
        #expect(await engine.waitUntilSettled(accepted)?.state == .completed)
        #expect(env.store.keys("bucket").isEmpty)

        // Disabled threshold: never asks.
        for index in 0..<25 { env.store.put("bucket", "q/\(index)", Data(count: 10)) }
        prompts.value = []
        await engine.updateConfiguration({ var c = await engine.configuration; c.largeOperationThreshold = nil; return c }())
        let unchecked = await engine.delete([.prefix("q/")], fromBucket: "bucket", accountID: "acc")
        #expect(await engine.waitUntilSettled(unchecked)?.state == .completed)
        #expect(prompts.value.isEmpty)
    }

    @Test func estimateCountsObjectsAndRequests() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        for index in 0..<30 { env.store.put("bucket", "e/\(index)", Data(count: 100)) }
        let engine = env.engine()
        let copy = try await engine.estimate([.prefix("e/")], inBucket: "bucket", accountID: "acc", kind: .move)
        #expect(copy.objects == 30)
        #expect(copy.totalBytes == 3000)
        #expect(copy.listRequests == 1)
        #expect(copy.copyRequests == 30)
        #expect(copy.deleteRequests == 1)
        #expect(copy.isComplete)
    }

    // MARK: Controls, sign-in, persistence

    @Test func pauseAndResume() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let folder = env.folder("slow")
        for index in 0..<4 { env.file("slow/\(index).txt", Data("\(index)".utf8)) }
        let slow = Box(true)
        env.store.injector = { request, _ in request.operation == "PutObject" && slow.value ? .delay(0.4) : nil }
        let engine = env.engine { $0.maxConcurrentFiles = 1 }
        let id = await engine.upload([LocalLocation(url: folder)], toBucket: "bucket", accountID: "acc")
        #expect(await eventually { await engine.jobSnapshot(id)?.state == .running })
        await engine.pause(id)
        #expect(await engine.jobSnapshot(id)?.state == .paused)
        let pausedCount = env.store.keys("bucket").count
        #expect(pausedCount < 4)
        slow.value = false
        await engine.resume(id)
        let result = await engine.waitUntilSettled(id)
        #expect(result?.state == .completed)
        #expect(env.store.keys("bucket").count == 4)
    }

    @Test func cancelAbortsMultipartUpload() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let file = env.file("big.bin", randomData(16 * 1024 * 1024))
        env.store.injector = { request, _ in
            request.operation == "UploadPart" && request.query["partNumber"] != "1" ? .delay(5) : nil
        }
        let engine = env.engine { $0.multipartThreshold = 6 * 1024 * 1024; $0.partSize = 5 * 1024 * 1024 }
        let id = await engine.upload([LocalLocation(url: file)], toBucket: "bucket", accountID: "acc")
        #expect(await eventually { env.store.uploadCount() == 1 })
        await engine.cancel(id)
        #expect(await engine.jobSnapshot(id)?.state == .cancelled)
        #expect(await eventually { !env.store.requests("AbortMultipartUpload").isEmpty })
        #expect(env.store.uploadCount() == 0)
    }

    @Test func credentialFailurePausesAccountJobs() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        env.provider.failure = SignInExpired()
        let file = env.file("a.txt", Data("a".utf8))
        let engine = env.engine()
        let id = await engine.upload([LocalLocation(url: file)], toBucket: "bucket", accountID: "acc")
        let result = await engine.waitUntilSettled(id)
        #expect(result?.state == .needsSignIn)
        #expect(result?.underlyingError is SignInExpired)

        env.provider.failure = nil
        await engine.retrySignIn(accountID: "acc")
        #expect(await engine.waitUntilSettled(id)?.state == .completed)
        #expect(env.store.object("bucket", "a.txt") != nil)
    }

    @Test func journalRestoresInterruptedMultipartUpload() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let data = randomData(16 * 1024 * 1024)
        let file = env.file("big.bin", data)
        let hold = Box(true)
        env.store.injector = { request, _ in
            request.operation == "UploadPart" && request.query["partNumber"] != "1" && hold.value ? .delay(30) : nil
        }
        let configure: (inout TransferConfiguration) -> Void = { $0.multipartThreshold = 6 * 1024 * 1024; $0.partSize = 5 * 1024 * 1024 }
        let first = env.engine(configure, journal: env.journal)
        let id = await first.upload([LocalLocation(url: file)], toBucket: "bucket", accountID: "acc")
        #expect(await eventually { await first.items(of: id).first?.item.multipart?.parts.count == 1 })
        await first.flushJournal()
        // Simulate a crash: snapshot the journal while the job is running, then stop the first engine.
        let crashed = env.directory.appendingPathComponent("crashed-journal")
        try FileManager.default.copyItem(at: env.journal, to: crashed)
        await first.pauseAll()
        hold.value = false

        let second = env.engine(configure, journal: crashed)
        #expect(await second.restore() == 1)
        let restored = try #require(await second.jobSnapshot(id))
        #expect(restored.state == .interrupted)
        #expect(restored.transferredBytes == 5 * 1024 * 1024)
        env.store.clearLog()
        await second.resume(id)
        let result = await second.waitUntilSettled(id)
        #expect(result?.state == .completed)
        #expect(env.store.requests("ListParts").count == 1)
        #expect(env.store.requests("CreateMultipartUpload").isEmpty)
        #expect(Set(env.store.requests("UploadPart").compactMap { $0.query["partNumber"] }) == ["2", "3", "4"])
        #expect(env.store.object("bucket", "big.bin")?.data == data)
    }

    @Test func changedLocalFileCannotResume() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let file = env.file("big.bin", randomData(12 * 1024 * 1024))
        env.store.injector = { request, _ in
            request.operation == "UploadPart" && request.query["partNumber"] != "1" ? .delay(30) : nil
        }
        let configure: (inout TransferConfiguration) -> Void = { $0.multipartThreshold = 6 * 1024 * 1024; $0.partSize = 5 * 1024 * 1024 }
        let first = env.engine(configure, journal: env.journal)
        let id = await first.upload([LocalLocation(url: file)], toBucket: "bucket", accountID: "acc")
        #expect(await eventually { await first.items(of: id).first?.item.multipart?.parts.count == 1 })
        await first.pause(id)
        await first.flushJournal()
        env.store.injector = nil
        try randomData(12 * 1024 * 1024 + 1).write(to: file)

        let second = env.engine(configure, journal: env.journal)
        await second.restore()
        #expect(await second.jobSnapshot(id)?.state == .paused)
        await second.resume(id)
        let result = await second.waitUntilSettled(id)
        #expect(result?.itemsWithChangedLocalFile == 1)
        #expect(await second.items(of: id).first?.item.state == .localFileChanged)

        await second.startOver(id)
        #expect(await second.waitUntilSettled(id)?.state == .completed)
        #expect(env.store.object("bucket", "big.bin")?.data.count == 12 * 1024 * 1024 + 1)
    }

    @Test func shutdownLeavesJobsInterrupted() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let folder = env.folder("q")
        for index in 0..<3 { env.file("q/\(index).txt", Data("\(index)".utf8)) }
        env.store.injector = { request, _ in request.operation == "PutObject" ? .delay(2) : nil }
        let first = env.engine({ $0.maxConcurrentFiles = 1 }, journal: env.journal)
        let id = await first.upload([LocalLocation(url: folder)], toBucket: "bucket", accountID: "acc")
        #expect(await eventually { await first.jobSnapshot(id)?.state == .running })
        await first.shutdown()
        env.store.injector = nil

        let second = env.engine(journal: env.journal)
        #expect(await second.restore() == 1)
        #expect(await second.jobSnapshot(id)?.state == .interrupted)
        await second.resumeAll()
        #expect(await second.waitUntilSettled(id)?.completedItems == 3)
    }

    @Test func historyIsPrunedAfterRetention() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let file = env.file("a.txt", Data("a".utf8))
        let first = env.engine(journal: env.journal)
        let id = await first.upload([LocalLocation(url: file)], toBucket: "bucket", accountID: "acc")
        #expect(await first.waitUntilSettled(id)?.state == .completed)
        await first.flushJournal()

        let kept = env.engine(journal: env.journal)
        await kept.restore()
        #expect(await kept.jobSnapshot(id)?.state == .completed)

        let pruned = env.engine({ $0.historyRetention = 0 }, journal: env.journal)
        await pruned.restore()
        #expect(await pruned.jobSnapshot(id) == nil)
        let files = try FileManager.default.contentsOfDirectory(atPath: env.journal.path)
        #expect(files.isEmpty)
    }

    @Test func limitedUploadStreamsTheBodyAtTheLimit() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let data = randomData(1_500_000)
        let file = env.file("limited.bin", data)
        let engine = env.engine { $0.uploadSpeedLimit = 500_000 }
        let start = Date()
        let id = await engine.upload([LocalLocation(url: file)], toBucket: "bucket", accountID: "acc")
        let result = await engine.waitUntilSettled(id)
        let elapsed = Date().timeIntervalSince(start)
        #expect(result?.state == .completed)
        #expect(env.store.object("bucket", "limited.bin")?.data == data)
        #expect(env.store.requests("PutObject").first?.header("Content-Length") == String(data.count))
        // 1.5 MB at 0.5 MB/s (1 s burst): ≥ 2 s. The body is paced at the source, so even a transport that
        // takes the whole body at once (this fake, a loopback socket buffer) can't run ahead of the limit.
        #expect(elapsed > 1.8)
    }

    @Test func snapshotsReportProgress() async throws {
        let env = FakeEnvironment()
        defer { env.cleanUp() }
        let file = env.file("a.bin", randomData(100_000))
        let engine = env.engine()
        let stream = await engine.snapshots()
        let id = await engine.upload([LocalLocation(url: file)], toBucket: "bucket", accountID: "acc")
        var sawCompleted = false
        for await snapshot in stream {
            if let job = snapshot.jobs.first(where: { $0.id == id }), job.state == .completed {
                #expect(job.fractionCompleted == 1)
                #expect(job.transferredBytes == 100_000)
                sawCompleted = true
                break
            }
        }
        #expect(sawCompleted)
    }
}
