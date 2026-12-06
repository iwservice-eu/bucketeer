import Foundation
import Testing
import BucketeerCore

/// Multipart, versioning, lifecycle and batch delete against a real S3-compatible server.
/// Disabled unless `BUCKETEER_IT=1` (see `IntegrationConfig`).
@Suite("Integration — multipart, versions, lifecycle", .enabled(if: IntegrationConfig.enabled), .serialized)
struct SiloS3OperationsTests {
    let client = IntegrationConfig.client()

    func makeBucket() async throws -> String {
        let bucket = "bucketeer-it-\(UUID().uuidString.prefix(8).lowercased())"
        try await client.createBucket(bucket)
        return bucket
    }

    /// Removes every version, delete marker and pending upload, then the bucket.
    func destroy(_ bucket: String) async {
        do {
            var uploads = try await client.listMultipartUploads(bucket: bucket)
            while true {
                for upload in uploads.uploads {
                    try? await client.abortMultipartUpload(bucket: bucket, key: upload.key, uploadID: upload.uploadID)
                }
                guard uploads.isTruncated else { break }
                uploads = try await client.listMultipartUploads(bucket: bucket, keyMarker: uploads.nextKeyMarker,
                                                                uploadIDMarker: uploads.nextUploadIDMarker)
            }
            var keyMarker: String?
            var versionMarker: String?
            repeat {
                let page = try await client.listObjectVersions(bucket: bucket, delimiter: nil,
                                                               keyMarker: keyMarker, versionIDMarker: versionMarker)
                let ids = page.entries.map { S3ObjectIdentifier(key: $0.key, versionID: $0.versionID) }
                if !ids.isEmpty { _ = try await client.deleteObjects(bucket: bucket, objects: ids) }
                keyMarker = page.nextKeyMarker
                versionMarker = page.nextVersionIDMarker
            } while keyMarker != nil
            try await client.deleteBucket(bucket)
        } catch {
            Issue.record("cleanup of \(bucket) failed: \(error)")
        }
    }

    @Test func multipartUploadListPartsComplete() async throws {
        let bucket = try await makeBucket()
        let key = "big/zażółć file.bin"
        let partSize = Int(S3Client.minimumPartSize)
        let part1 = Data((0..<partSize).map { UInt8($0 % 251) })
        let part2 = Data(repeating: 0x42, count: 1234)

        let head = try await client.headBucket(bucket)
        #expect(head.region == nil || head.region?.isEmpty == false)

        let uploadID = try await client.createMultipartUpload(bucket: bucket, key: key, options: PutOptions(
            contentType: "application/x-test", userMetadata: ["origin": "it"]))
        // AWS lists uploads under any prefix; MinIO-based servers only list them for the exact object key.
        let byPrefix = try await client.listMultipartUploads(bucket: bucket, prefix: "big/")
        let byKey = try await client.listMultipartUploads(bucket: bucket, prefix: key)
        #expect(byKey.uploads.contains { $0.uploadID == uploadID && $0.key == key })
        #expect(byPrefix.uploads.allSatisfy { $0.key.hasPrefix("big/") })

        let eTag1 = try await client.uploadPart(bucket: bucket, key: key, uploadID: uploadID, partNumber: 1, data: part1,
                                                sendContentMD5: true)
        let eTag2 = try await client.uploadPart(bucket: bucket, key: key, uploadID: uploadID, partNumber: 2, data: part2)

        // Resume scenario: list what is on the server, with paging (one part per page).
        let firstPage = try await client.listParts(bucket: bucket, key: key, uploadID: uploadID, maxParts: 1)
        #expect(firstPage.parts.map(\.partNumber) == [1])
        #expect(firstPage.isTruncated)
        let parts = try await client.listAllParts(bucket: bucket, key: key, uploadID: uploadID)
        #expect(parts.map(\.partNumber) == [1, 2])
        #expect(parts.map(\.eTag) == [eTag1, eTag2])
        #expect(parts.map(\.size) == [Int64(part1.count), Int64(part2.count)])

        let result = try await client.completeMultipartUpload(bucket: bucket, key: key, uploadID: uploadID,
                                                              parts: parts.reversed().map(\.completed))
        #expect(result.eTag?.hasSuffix("-2") == true)

        let object = try await client.headObject(bucket: bucket, key: key)
        #expect(object.size == Int64(part1.count + part2.count))
        #expect(object.contentType == "application/x-test")
        #expect(object.userMetadata["origin"] == "it")
        let tail = try await client.getObject(bucket: bucket, key: key, range: Int64(partSize - 2)...Int64(partSize + 1))
        #expect(tail == part1.suffix(2) + part2.prefix(2))

        // Server-side copy through UploadPartCopy with ranges.
        let copyKey = "big/copy.bin"
        let copyID = try await client.createMultipartUpload(bucket: bucket, key: copyKey)
        let c1 = try await client.uploadPartCopy(sourceBucket: bucket, sourceKey: key, range: 0...Int64(partSize - 1),
                                                 bucket: bucket, key: copyKey, uploadID: copyID, partNumber: 1)
        let c2 = try await client.uploadPartCopy(sourceBucket: bucket, sourceKey: key,
                                                 range: Int64(partSize)...Int64(partSize + part2.count - 1),
                                                 bucket: bucket, key: copyKey, uploadID: copyID, partNumber: 2)
        try await client.completeMultipartUpload(bucket: bucket, key: copyKey, uploadID: copyID, parts: [
            CompletedPart(partNumber: 1, eTag: c1.eTag), CompletedPart(partNumber: 2, eTag: c2.eTag),
        ])
        #expect(try await client.headObject(bucket: bucket, key: copyKey).size == object.size)

        // Completing with a wrong ETag is a clean service error.
        let badID = try await client.createMultipartUpload(bucket: bucket, key: "big/bad.bin")
        _ = try await client.uploadPart(bucket: bucket, key: "big/bad.bin", uploadID: badID, partNumber: 1, data: part2)
        let error = await #expect(throws: S3ServiceError.self) {
            try await client.completeMultipartUpload(bucket: bucket, key: "big/bad.bin", uploadID: badID,
                                                     parts: [CompletedPart(partNumber: 1, eTag: "0123456789abcdef0123456789abcdef")])
        }
        #expect(error?.code == "InvalidPart")
        try await client.abortMultipartUpload(bucket: bucket, key: "big/bad.bin", uploadID: badID)

        await destroy(bucket)
    }

    @Test func abortMultipartUpload() async throws {
        let bucket = try await makeBucket()
        let uploadID = try await client.createMultipartUpload(bucket: bucket, key: "a.bin")
        _ = try await client.uploadPart(bucket: bucket, key: "a.bin", uploadID: uploadID, partNumber: 1, data: Data("x".utf8))
        try await client.abortMultipartUpload(bucket: bucket, key: "a.bin", uploadID: uploadID)

        let uploads = try await client.listMultipartUploads(bucket: bucket)
        #expect(!uploads.uploads.contains { $0.uploadID == uploadID })
        let error = await #expect(throws: S3ServiceError.self) {
            _ = try await client.listParts(bucket: bucket, key: "a.bin", uploadID: uploadID)
        }
        #expect(error?.code == "NoSuchUpload")
        await destroy(bucket)
    }

    @Test func versioningLifecycle() async throws {
        let bucket = try await makeBucket()
        #expect(try await client.getBucketVersioning(bucket: bucket) == .unversioned)
        try await client.putBucketVersioning(bucket: bucket, enabled: true)
        #expect(try await client.getBucketVersioning(bucket: bucket) == .enabled)

        let key = "docs/report.txt"
        let v1 = try await client.putObject(bucket: bucket, key: key, data: Data("one".utf8))
        let v2 = try await client.putObject(bucket: bucket, key: key, data: Data("two!".utf8))
        #expect(v1 != nil && v2 != nil && v1 != v2)

        var page = try await client.listObjectVersions(bucket: bucket, prefix: "docs/")
        #expect(page.versions.map(\.versionID) == [v2!, v1!])
        #expect(page.versions.map(\.isLatest) == [true, false])
        #expect(page.versions.map(\.size) == [4, 3])
        #expect(page.deleteMarkers.isEmpty)

        let root = try await client.listObjectVersions(bucket: bucket)
        #expect(root.commonPrefixes == ["docs/"])
        #expect(root.entries.isEmpty)

        // Paging one entry at a time.
        let first = try await client.listObjectVersions(bucket: bucket, prefix: "docs/", maxKeys: 1)
        #expect(first.isTruncated)
        #expect(first.entries.map(\.versionID) == [v2!])
        let second = try await client.listObjectVersions(bucket: bucket, prefix: "docs/", keyMarker: first.nextKeyMarker,
                                                         versionIDMarker: first.nextVersionIDMarker, maxKeys: 1)
        #expect(second.entries.map(\.versionID) == [v1!])

        // A plain delete creates a delete marker.
        try await client.deleteObject(bucket: bucket, key: key)
        page = try await client.listObjectVersions(bucket: bucket, prefix: "docs/")
        #expect(page.deleteMarkers.count == 1)
        #expect(page.deleteMarkers.first?.isLatest == true)
        #expect(page.versions.count == 2)
        #expect(try await client.listObjects(bucket: bucket, prefix: "docs/").objects.isEmpty)

        // Old versions remain readable.
        #expect(try await client.getObject(bucket: bucket, key: key, versionID: v1) == Data("one".utf8))

        // Deleting a specific version removes it permanently.
        try await client.deleteObject(bucket: bucket, key: key, versionID: v1)
        page = try await client.listObjectVersions(bucket: bucket, prefix: "docs/")
        #expect(page.versions.map(\.versionID) == [v2!])

        // Removing the delete marker restores the latest version.
        try await client.deleteObject(bucket: bucket, key: key, versionID: page.deleteMarkers[0].versionID)
        #expect(try await client.getObject(bucket: bucket, key: key) == Data("two!".utf8))

        try await client.putBucketVersioning(bucket: bucket, enabled: false)
        #expect(try await client.getBucketVersioning(bucket: bucket) == .suspended)
        await destroy(bucket)
    }

    @Test func lifecycleRoundTrip() async throws {
        let bucket = try await makeBucket()
        #expect(try await client.getBucketLifecycle(bucket: bucket).rules.isEmpty)

        let rules: [LifecycleRule] = [
            .standard(StandardLifecycleRule(id: "expire-logs", filter: .prefix("logs/"),
                                            expiration: LifecycleExpiration(days: 30))),
            .standard(StandardLifecycleRule(id: "tagged", isEnabled: false,
                                            filter: .and(LifecycleFilterAnd(prefix: "tmp/", tags: [S3Tag(key: "kind", value: "scratch")])),
                                            expiration: LifecycleExpiration(days: 1))),
            .standard(StandardLifecycleRule(id: "noncurrent", filter: .prefix("docs/"),
                                            noncurrentVersionExpiration: NoncurrentVersionExpiration(noncurrentDays: 10))),
        ]
        try await client.putBucketLifecycle(bucket: bucket, configuration: LifecycleConfiguration(rules: rules))
        let stored = try await client.getBucketLifecycle(bucket: bucket)
        #expect(Set(stored.rules.map(\.id)) == Set(rules.map(\.id)))
        for rule in rules {
            let match = stored.rules.first { $0.id == rule.id }
            let label = rule.id ?? ""
            #expect(match == rule, "rule \(label) did not round-trip")
        }

        // Writing back what was read must be accepted unchanged.
        try await client.putBucketLifecycle(bucket: bucket, configuration: stored)
        #expect(try await client.getBucketLifecycle(bucket: bucket) == stored)

        // AbortIncompleteMultipartUpload alongside another action: AWS keeps it, MinIO-based servers drop it
        // silently (and reject a rule whose only action it is).
        let abort = StandardLifecycleRule(id: "abort", filter: .prefix("uploads/"), expiration: LifecycleExpiration(days: 90),
                                          abortIncompleteMultipartUploadDays: 7)
        try await client.putBucketLifecycle(bucket: bucket, configuration: LifecycleConfiguration(rules: [.standard(abort)]))
        let abortBack = try await client.getBucketLifecycle(bucket: bucket)
        #expect(abortBack.rules.count == 1)
        #expect(abortBack.rules.first?.id == "abort")

        // Transitions to a free-text storage class: accepted only if the server has such a tier.
        let transition = StandardLifecycleRule(id: "to-warm", filter: .prefix("cold/"),
                                               transitions: [LifecycleTransition(days: 30, storageClass: "WARM_TIER")])
        do {
            try await client.putBucketLifecycle(bucket: bucket, configuration: LifecycleConfiguration(rules: [.standard(transition)]))
            let back = try await client.getBucketLifecycle(bucket: bucket)
            #expect(back.rules == [.standard(transition)])
        } catch let error as S3ServiceError {
            // Clean, displayable server error (Silo/MinIO rejects unknown tiers).
            #expect(error.statusCode >= 400)
            #expect(!error.code.isEmpty && !error.message.isEmpty)
            #expect(error.operation == "PutBucketLifecycleConfiguration")
        }

        try await client.deleteBucketLifecycle(bucket: bucket)
        #expect(try await client.getBucketLifecycle(bucket: bucket).rules.isEmpty)
        await destroy(bucket)
    }

    @Test func deleteObjectsBatch() async throws {
        let bucket = try await makeBucket()
        let keys = (0..<25).map { "batch/\($0) & ü.txt" }
        for key in keys { try await client.putObject(bucket: bucket, key: key, data: Data(key.utf8)) }

        let loud = try await client.deleteObjects(bucket: bucket, objects: keys.prefix(5).map { S3ObjectIdentifier(key: $0) }, quiet: false)
        #expect(Set(loud.deleted.map(\.key)) == Set(keys.prefix(5)))
        #expect(loud.errors.isEmpty)

        let quiet = try await client.deleteObjects(bucket: bucket, objects: keys.dropFirst(5).map { S3ObjectIdentifier(key: $0) })
        #expect(quiet.deleted.isEmpty)
        #expect(quiet.errors.isEmpty)
        #expect(try await client.listObjects(bucket: bucket, delimiter: nil).objects.isEmpty)

        await destroy(bucket)
    }

    @Test func bucketEncryptionAndCapabilities() async throws {
        let bucket = try await makeBucket()
        let cache = CapabilityCache()
        do {
            let encryption = try await cache.run(.encryption, bucket: bucket) {
                try await client.getBucketEncryption(bucket: bucket)
            }
            #expect(encryption == nil)
        } catch let error as S3ServiceError {
            // Some servers don't implement bucket encryption without KMS; it must be recorded, not crash.
            #expect(await cache.isUnsupported(.encryption, bucket: bucket) == error.isNotImplemented)
        }
        let missingName = "bucketeer-it-missing-" + UUID().uuidString.prefix(6).lowercased()
        let missing = await #expect(throws: S3ServiceError.self) { try await client.headBucket(missingName) }
        #expect(missing?.statusCode == 404)
        await destroy(bucket)
    }
}
