import BucketeerCore
import Foundation

/// Thin compatibility layer over `S3Client`. Tagging and copies now come from BucketeerCore
/// (`getObjectTagging`, `putObjectTagging`, `copyObject(…, options:)`, `copyObjectPreservingAttributes`);
/// `send` remains as an escape hatch for requests the core doesn't model, signed with
/// `S3Client.signedRequest` and sent over the account's own transport (pinning / tunnel).
struct RawS3: Sendable {
    let client: S3Client
    let transport: any HTTPTransport

    @discardableResult
    func send(_ operation: String, method: String, bucket: String, key: String? = nil,
              query: [URLQueryItem] = [], headers: [String: String] = [:], body: Data? = nil) async throws -> (Data, HTTPURLResponse) {
        for attempt in 0..<2 {
            let hash = body.map { SigV4.sha256Hex($0) } ?? SigV4.emptyPayloadHash
            var request = try await client.signedRequest(method: method, bucket: bucket, key: key, query: query,
                                                         headers: headers, payloadHash: hash)
            request.httpBody = body
            let (data, response) = try await transport.send(request)
            if (200..<300).contains(response.statusCode) {
                // CopyObject can fail with HTTP 200 and an <Error> body.
                if let root = try? XMLElementNode.parse(data), root.name == "Error" {
                    throw Self.error(operation: operation, status: 200, root: root, data: data, response: response)
                }
                return (data, response)
            }
            if attempt == 0, await client.learnRegion(from: response, body: data, bucket: bucket) { continue }
            let root = try? XMLElementNode.parse(data)
            throw Self.error(operation: operation, status: response.statusCode, root: root, data: data, response: response)
        }
        throw S3ClientError.invalidResponse("Region redirect loop")
    }

    private static func error(operation: String, status: Int, root: XMLElementNode?, data: Data,
                              response: HTTPURLResponse) -> RawS3Error {
        let fallbackCode: String = switch status {
        case 403: "AccessDenied"
        case 404: "NotFound"
        case 501: "NotImplemented"
        default: "HTTP\(status)"
        }
        let isError = root?.name == "Error"
        return RawS3Error(operation: operation, statusCode: status,
                          code: (isError ? root?.string("Code") : nil) ?? fallbackCode,
                          message: (isError ? root?.string("Message") : nil) ?? HTTPURLResponse.localizedString(forStatusCode: status),
                          requestID: (isError ? root?.string("RequestId") : nil) ?? response.value(forHTTPHeaderField: "x-amz-request-id"),
                          rawBody: String(decoding: data, as: UTF8.self))
    }

    static func copySource(bucket: String, key: String, versionID: String? = nil) -> String {
        S3Client.copySource(bucket: bucket, key: key, versionID: versionID)
    }

    /// CopyObject onto itself (or elsewhere) with REPLACE and an explicit, complete header set.
    @discardableResult
    func copyReplacing(sourceBucket: String, sourceKey: String, sourceVersionID: String? = nil,
                       bucket: String, key: String, headers: [String: String]) async throws -> S3CopyObjectResult {
        try await client.copyObject(sourceBucket: sourceBucket, sourceKey: sourceKey, sourceVersionID: sourceVersionID,
                                    bucket: bucket, key: key, options: PutOptions(additionalHeaders: headers))
    }

    // MARK: Tagging

    func objectTags(bucket: String, key: String, versionID: String? = nil) async throws -> [S3Tag] {
        try await client.getObjectTagging(bucket: bucket, key: key, versionID: versionID)
    }

    func putObjectTags(bucket: String, key: String, tags: [S3Tag]) async throws {
        try await client.putObjectTagging(bucket: bucket, key: key, tags: tags)
    }
}
