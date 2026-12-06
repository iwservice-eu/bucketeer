import Foundation
import Testing
import BucketeerCore

/// Tagging, header-preserving copies, CopyObject version IDs, MFA Delete and incomplete-upload sizes on Silo.
@Suite("Integration — tagging, copies, versioning details", .enabled(if: IntegrationConfig.enabled), .serialized)
struct SiloAPIImprovementsTests {
    let client = IntegrationConfig.client()
    let helper = SiloS3OperationsTests()

    @Test func taggingAndHeaderPreservingCopy() async throws {
        let bucket = try await helper.makeBucket()
        defer { Task { await helper.destroy(bucket) } }
        try await client.putBucketVersioning(bucket: bucket, enabled: true)
        let versioning = try await client.getBucketVersioningConfiguration(bucket: bucket)
        #expect(versioning.status == .enabled)

        let options = PutOptions(contentType: "text/plain", userMetadata: ["owner": "it"], cacheControl: "max-age=60",
                                 contentDisposition: "attachment; filename=\"a.txt\"", contentLanguage: "pl")
        try await client.putObject(bucket: bucket, key: "a.txt", data: Data("hello".utf8), options: options)

        try await client.putObjectTagging(bucket: bucket, key: "a.txt", tags: [S3Tag(key: "env", value: "dev")])
        #expect(try await client.getObjectTagging(bucket: bucket, key: "a.txt") == [S3Tag(key: "env", value: "dev")])
        try await client.deleteObjectTagging(bucket: bucket, key: "a.txt")
        #expect(try await client.getObjectTagging(bucket: bucket, key: "a.txt").isEmpty)

        let copy = try await client.copyObjectPreservingAttributes(sourceBucket: bucket, sourceKey: "a.txt", bucket: bucket, key: "b.txt")
        #expect(copy.versionID != nil)
        let head = try await client.headObject(bucket: bucket, key: "b.txt")
        #expect(head.allHeaders["cache-control"] == "max-age=60")
        #expect(head.allHeaders["content-language"] == "pl")
        #expect(head.userMetadata["owner"] == "it")

        // Edit one header, keep the rest.
        var edited = PutOptions(preserving: head)
        edited.cacheControl = "no-store"
        let replaced = try await client.copyObject(sourceBucket: bucket, sourceKey: "b.txt", bucket: bucket, key: "b.txt", options: edited)
        #expect(replaced.versionID != nil && replaced.versionID != copy.versionID)
        let after = try await client.headObject(bucket: bucket, key: "b.txt")
        #expect(after.allHeaders["cache-control"] == "no-store")
        #expect(after.allHeaders["content-disposition"] == "attachment; filename=\"a.txt\"")
        #expect(after.userMetadata["owner"] == "it")
    }

    @Test func incompleteUploadSize() async throws {
        let bucket = try await helper.makeBucket()
        defer { Task { await helper.destroy(bucket) } }
        let uploadID = try await client.createMultipartUpload(bucket: bucket, key: "big.bin")
        _ = try await client.uploadPart(bucket: bucket, key: "big.bin", uploadID: uploadID, partNumber: 1,
                                        data: Data(count: Int(S3Client.minimumPartSize)))
        let uploads = try await client.listAllMultipartUploads(bucket: bucket)
        #expect(uploads.count == 1)
        #expect(uploads.first?.initiated != nil)
        let usage = try await client.uploadedSize(bucket: bucket, key: "big.bin", uploadID: uploadID)
        #expect(usage == S3UploadUsage(partCount: 1, bytes: S3Client.minimumPartSize))
    }
}
