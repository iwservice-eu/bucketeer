import Foundation

extension S3Client {
    /// The bucket's lifecycle rules; an empty configuration when none is set.
    public func getBucketLifecycle(bucket: String) async throws -> LifecycleConfiguration {
        do {
            let (data, _) = try await perform("GetBucketLifecycleConfiguration", method: "GET", bucket: bucket,
                                              query: [URLQueryItem(name: "lifecycle", value: "")])
            return try LifecycleConfiguration(xml: data)
        } catch let error as S3ServiceError where error.code == "NoSuchLifecycleConfiguration" {
            return LifecycleConfiguration()
        }
    }

    /// Replaces the bucket's lifecycle rules. An empty rule list deletes the configuration
    /// (S3 rejects a configuration without rules).
    public func putBucketLifecycle(bucket: String, configuration: LifecycleConfiguration) async throws {
        guard !configuration.rules.isEmpty else {
            try await deleteBucketLifecycle(bucket: bucket)
            return
        }
        let body = configuration.xmlData
        _ = try await perform("PutBucketLifecycleConfiguration", method: "PUT", bucket: bucket,
                              query: [URLQueryItem(name: "lifecycle", value: "")],
                              headers: ["Content-MD5": Self.contentMD5(body), "Content-Type": "application/xml"],
                              body: body)
    }

    public func deleteBucketLifecycle(bucket: String) async throws {
        _ = try await perform("DeleteBucketLifecycle", method: "DELETE", bucket: bucket,
                              query: [URLQueryItem(name: "lifecycle", value: "")])
    }
}
