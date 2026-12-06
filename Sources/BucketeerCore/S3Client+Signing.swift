import CryptoKit
import Foundation

// Payload hashing policy, pre-signed `URLRequest`s for the transfer engine, and small shared helpers.
extension S3Client {
    /// In-memory bodies larger than this are sent with `UNSIGNED-PAYLOAD` over HTTPS
    /// (TLS already protects integrity). Over plain HTTP the real SHA-256 is always signed.
    public static let unsignedPayloadThreshold = 8 * 1024 * 1024

    /// The `x-amz-content-sha256` value to use for an in-memory body.
    public static func payloadHash(for body: Data?, endpoint: S3Endpoint) -> String {
        guard let body, !body.isEmpty else { return SigV4.emptyPayloadHash }
        if endpoint.isTLS && body.count > unsignedPayloadThreshold { return SigV4.unsignedPayload }
        return SigV4.sha256Hex(body)
    }

    /// True when streamed bodies may be sent as `UNSIGNED-PAYLOAD` (HTTPS only).
    /// Over plain HTTP the caller must hash the body (see `sha256Hex(fileURL:range:)`).
    public var allowsUnsignedPayload: Bool { endpoint.isTLS }

    /// Produces a signed request without sending it, so the transfer engine can stream the body
    /// with its own `URLSession` (upload task from file, download task with progress).
    ///
    /// Uses the same bucket-region cache and endpoint logic as the built-in operations. The body is
    /// not attached; for uploads pass the body's SHA-256 (or `SigV4.unsignedPayload` over HTTPS).
    /// If the server answers with a region redirect, call `learnRegion(from:body:bucket:)` and
    /// build the request again.
    public func signedRequest(method: String, bucket: String?, key: String? = nil,
                              query: [URLQueryItem] = [], headers: [String: String] = [:],
                              payloadHash: String = SigV4.emptyPayloadHash) async throws -> URLRequest {
        let target = await endpointFor(bucket: bucket)
        if payloadHash == SigV4.unsignedPayload && !target.isTLS {
            throw S3ClientError.invalidResponse("UNSIGNED-PAYLOAD is not allowed over plain HTTP; sign the SHA-256 of the body")
        }
        return try await makeSignedRequest(target: target, method: method, bucket: bucket, key: key,
                                           query: query, headers: headers, payloadHash: payloadHash)
    }

    /// Inspects a failed response obtained outside the client (e.g. from a streamed transfer).
    /// If it is a region redirect, remembers the bucket's region and returns true (retry the request).
    @discardableResult
    public func learnRegion(from response: HTTPURLResponse, body: Data, bucket: String) async -> Bool {
        guard !(200..<300).contains(response.statusCode) else { return false }
        let error = S3ServiceError.from(operation: "", statusCode: response.statusCode,
                                        headers: response.allHeaderFields, body: body)
        let current = await endpointFor(bucket: bucket).region
        guard let region = Self.redirectRegion(error: error, response: response), region != current else { return false }
        await regions.set(region, for: bucket)
        return true
    }

    /// The region learned for a bucket (from redirects or `headBucket`), if any.
    public func cachedRegion(for bucket: String) async -> String? {
        await regions.region(for: bucket)
    }

    /// Base64 MD5 digest for the `Content-MD5` header.
    public static func contentMD5(_ data: Data) -> String {
        Data(Insecure.MD5.hash(data: data)).base64EncodedString()
    }

    /// Hex SHA-256 of a file (or a byte range of it), read in chunks. For signing streamed uploads over HTTP.
    public static func sha256Hex(fileURL: URL, range: Range<Int64>? = nil) throws -> String {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        var remaining: Int64 = .max
        if let range {
            try handle.seek(toOffset: UInt64(range.lowerBound))
            remaining = range.upperBound - range.lowerBound
        }
        let chunk = 1 << 20
        while remaining > 0 {
            let size = Int(min(Int64(chunk), remaining))
            guard let data = try handle.read(upToCount: size), !data.isEmpty else { break }
            hasher.update(data: data)
            remaining -= Int64(data.count)
        }
        return SigV4.hex(hasher.finalize())
    }

    /// Some operations (CopyObject, UploadPartCopy, CompleteMultipartUpload, DeleteObjects)
    /// can fail with HTTP 200 and an `<Error>` document.
    static func errorDocument(in data: Data, operation: String, statusCode: Int = 200) -> S3ServiceError? {
        guard let root = try? XMLElementNode.parse(data), root.name == "Error" else { return nil }
        return S3ServiceError(operation: operation, statusCode: statusCode, code: root.string("Code") ?? "InternalError",
                              message: root.string("Message") ?? "", requestID: root.string("RequestId"),
                              rawBody: String(decoding: data, as: UTF8.self))
    }

    static func trimETag(_ value: String?) -> String? {
        value?.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }
}

/// Serialises an `XMLElementNode` tree back to XML (used to keep unknown configuration verbatim).
extension XMLElementNode {
    /// Element-only XML (no declaration, no namespaces). Leaf text is escaped; whitespace between elements dropped.
    var xmlString: String {
        if children.isEmpty {
            return text.isEmpty ? "<\(name)></\(name)>" : "<\(name)>\(XMLWriter.escape(text))</\(name)>"
        }
        return "<\(name)>" + children.map(\.xmlString).joined() + "</\(name)>"
    }

    static func make(_ name: String, text: String = "", children: [XMLElementNode] = []) -> XMLElementNode {
        let node = XMLElementNode(name: name)
        node.text = text
        node.children = children
        return node
    }
}
