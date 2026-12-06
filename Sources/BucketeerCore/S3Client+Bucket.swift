import Foundation

/// Result of `HeadBucket`.
public struct S3BucketHead: Sendable, Equatable {
    /// From `x-amz-bucket-region` (not every server sends it).
    public var region: String?

    public init(region: String? = nil) {
        self.region = region
    }
}

/// A bucket's default server-side encryption.
public struct BucketEncryption: Sendable, Equatable {
    /// `AES256`, `aws:kms`, `aws:kms:dsse`, … (raw value).
    public var algorithm: String
    public var kmsKeyID: String?
    public var bucketKeyEnabled: Bool

    public init(algorithm: String, kmsKeyID: String? = nil, bucketKeyEnabled: Bool = false) {
        self.algorithm = algorithm
        self.kmsKeyID = kmsKeyID
        self.bucketKeyEnabled = bucketKeyEnabled
    }
}

extension S3Client {
    /// Checks that the bucket exists and is accessible; remembers its region for later requests.
    @discardableResult
    public func headBucket(_ bucket: String) async throws -> S3BucketHead {
        let (_, response) = try await perform("HeadBucket", method: "HEAD", bucket: bucket)
        let region = response.value(forHTTPHeaderField: "x-amz-bucket-region").flatMap { $0.isEmpty ? nil : $0 }
        if let region { await regions.set(region, for: bucket) }
        return S3BucketHead(region: region)
    }

    /// The bucket's default encryption, or nil when none is configured.
    public func getBucketEncryption(bucket: String) async throws -> BucketEncryption? {
        let data: Data
        do {
            (data, _) = try await perform("GetBucketEncryption", method: "GET", bucket: bucket,
                                          query: [URLQueryItem(name: "encryption", value: "")])
        } catch let error as S3ServiceError where error.code == "ServerSideEncryptionConfigurationNotFoundError" {
            return nil
        }
        let root = try XMLElementNode.parse(data)
        guard let rule = root.children("Rule").first,
              let defaults = rule.child("ApplyServerSideEncryptionByDefault"),
              let algorithm = defaults.string("SSEAlgorithm"), !algorithm.isEmpty else { return nil }
        return BucketEncryption(algorithm: algorithm,
                                kmsKeyID: defaults.string("KMSMasterKeyID").flatMap { $0.isEmpty ? nil : $0 },
                                bucketKeyEnabled: rule.string("BucketKeyEnabled") == "true")
    }
}
