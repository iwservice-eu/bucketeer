import Foundation

/// Server-side encryption to request on upload or copy.
public enum ServerSideEncryption: Sendable, Equatable {
    /// SSE-S3 (`AES256`).
    case s3
    /// SSE-KMS with an optional key ID / ARN / alias (nil = server default key).
    case kms(keyID: String?, bucketKey: Bool)

    var headers: [String: String] {
        switch self {
        case .s3:
            return ["x-amz-server-side-encryption": "AES256"]
        case .kms(let keyID, let bucketKey):
            var headers = ["x-amz-server-side-encryption": "aws:kms"]
            if let keyID, !keyID.isEmpty { headers["x-amz-server-side-encryption-aws-kms-key-id"] = keyID }
            if bucketKey { headers["x-amz-server-side-encryption-bucket-key-enabled"] = "true" }
            return headers
        }
    }
}

/// Options for `PutObject` / `CopyObject` (with REPLACE) / `CreateMultipartUpload`.
public struct PutOptions: Sendable, Equatable {
    public var contentType: String?
    public var storageClass: String?
    public var encryption: ServerSideEncryption?
    public var userMetadata: [String: String]
    /// Standard HTTP headers stored with the object.
    public var cacheControl: String?
    public var contentDisposition: String?
    public var contentEncoding: String?
    public var contentLanguage: String?
    /// Raw `Expires` header value (an HTTP date, see `PutOptions.httpDate(_:)`).
    public var expires: String?
    /// Any other request headers (e.g. `x-amz-website-redirect-location`, `x-amz-tagging`, raw SSE headers).
    /// Applied last, so they override the typed fields.
    public var additionalHeaders: [String: String]

    public init(contentType: String? = nil, storageClass: String? = nil,
                encryption: ServerSideEncryption? = nil, userMetadata: [String: String] = [:],
                cacheControl: String? = nil, contentDisposition: String? = nil, contentEncoding: String? = nil,
                contentLanguage: String? = nil, expires: String? = nil, additionalHeaders: [String: String] = [:]) {
        self.contentType = contentType
        self.storageClass = storageClass
        self.encryption = encryption
        self.userMetadata = userMetadata
        self.cacheControl = cacheControl
        self.contentDisposition = contentDisposition
        self.contentEncoding = contentEncoding
        self.contentLanguage = contentLanguage
        self.expires = expires
        self.additionalHeaders = additionalHeaders
    }

    /// The options that reproduce an existing object's headers, metadata, storage class and encryption
    /// (start from this, change what the user edited, then `copyObject(…, options:)`).
    public init(preserving head: S3ObjectHead) {
        let h = head.allHeaders
        func value(_ name: String) -> String? { h[name].flatMap { $0.isEmpty ? nil : $0 } }
        self.init(contentType: head.contentType,
                  storageClass: head.storageClass == "STANDARD" ? nil : head.storageClass,
                  encryption: ServerSideEncryption(headerValue: head.serverSideEncryption, kmsKeyID: head.kmsKeyID,
                                                   bucketKey: h["x-amz-server-side-encryption-bucket-key-enabled"] == "true"),
                  userMetadata: head.userMetadata,
                  cacheControl: value("cache-control"), contentDisposition: value("content-disposition"),
                  contentEncoding: value("content-encoding"), contentLanguage: value("content-language"),
                  expires: value("expires"))
        if let sse = head.serverSideEncryption, encryption == nil {
            // An algorithm without a typed case (e.g. `aws:kms:dsse`): pass it through verbatim.
            additionalHeaders["x-amz-server-side-encryption"] = sse
            if let key = head.kmsKeyID { additionalHeaders["x-amz-server-side-encryption-aws-kms-key-id"] = key }
        }
    }

    /// Formats a date for the `Expires` header (RFC 1123, GMT).
    public static func httpDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }

    /// The request headers these options produce.
    public var headers: [String: String] {
        var headers: [String: String] = [:]
        if let contentType { headers["Content-Type"] = contentType }
        if let cacheControl { headers["Cache-Control"] = cacheControl }
        if let contentDisposition { headers["Content-Disposition"] = contentDisposition }
        if let contentEncoding { headers["Content-Encoding"] = contentEncoding }
        if let contentLanguage { headers["Content-Language"] = contentLanguage }
        if let expires { headers["Expires"] = expires }
        if let storageClass { headers["x-amz-storage-class"] = storageClass }
        if let encryption { headers.merge(encryption.headers) { $1 } }
        for (key, value) in userMetadata { headers["x-amz-meta-\(key.lowercased())"] = value }
        for (name, value) in additionalHeaders {
            // Replace a typed header regardless of the spelling used.
            if let existing = headers.keys.first(where: { $0.caseInsensitiveCompare(name) == .orderedSame }) {
                headers[existing] = nil
            }
            headers[name] = value
        }
        return headers
    }
}

extension ServerSideEncryption {
    /// Maps `x-amz-server-side-encryption` from a response (nil for unknown algorithms or none).
    public init?(headerValue: String?, kmsKeyID: String? = nil, bucketKey: Bool = false) {
        switch headerValue {
        case "AES256": self = .s3
        case "aws:kms": self = .kms(keyID: kmsKeyID, bucketKey: bucketKey)
        default: return nil
        }
    }
}

/// Result of `CopyObject`.
public struct S3CopyObjectResult: Sendable, Equatable {
    /// Version ID of the new object (`x-amz-version-id`), in versioned buckets.
    public var versionID: String?
    /// Version ID of the copied source (`x-amz-copy-source-version-id`).
    public var sourceVersionID: String?
    public var eTag: String?
    public var lastModified: Date?

    public init(versionID: String? = nil, sourceVersionID: String? = nil, eTag: String? = nil, lastModified: Date? = nil) {
        self.versionID = versionID
        self.sourceVersionID = sourceVersionID
        self.eTag = eTag
        self.lastModified = lastModified
    }
}

/// A thin client for the S3 REST API, speaking only the protocol (no provider-specific APIs).
public final class S3Client: Sendable {
    public let endpoint: S3Endpoint
    let credentialsProvider: any CredentialsProvider
    let transport: any HTTPTransport
    let regions = BucketRegionCache()

    public init(endpoint: S3Endpoint, credentials: any CredentialsProvider,
                transport: any HTTPTransport = URLSessionTransport()) {
        self.endpoint = endpoint
        self.credentialsProvider = credentials
        self.transport = transport
    }

    // MARK: Buckets

    public func listBuckets() async throws -> [S3Bucket] {
        let (data, _) = try await perform("ListBuckets", method: "GET", bucket: nil)
        let root = try XMLElementNode.parse(data)
        return (root.child("Buckets")?.children("Bucket") ?? []).compactMap { node in
            guard let name = node.string("Name") else { return nil }
            return S3Bucket(name: name, creationDate: S3DateParser.parse(node.string("CreationDate")))
        }
    }

    public func createBucket(_ bucket: String) async throws {
        var body: Data?
        if endpoint.region != "us-east-1" {
            var xml = XMLWriter()
            xml.open("CreateBucketConfiguration", xmlns: "http://s3.amazonaws.com/doc/2006-03-01/")
            xml.element("LocationConstraint", endpoint.region)
            xml.close("CreateBucketConfiguration")
            body = xml.data
        }
        _ = try await perform("CreateBucket", method: "PUT", bucket: bucket, body: body)
    }

    public func deleteBucket(_ bucket: String) async throws {
        _ = try await perform("DeleteBucket", method: "DELETE", bucket: bucket)
    }

    // MARK: Objects

    /// One page of objects under `prefix`. With a delimiter, sub-“folders” come back as common prefixes.
    public func listObjects(bucket: String, prefix: String = "", delimiter: String? = "/",
                            continuationToken: String? = nil, maxKeys: Int = 1000) async throws -> S3ObjectListPage {
        var query = [URLQueryItem(name: "list-type", value: "2"), URLQueryItem(name: "max-keys", value: String(maxKeys)),
                     S3KeyEncoding.requestItem]
        if !prefix.isEmpty { query.append(URLQueryItem(name: "prefix", value: prefix)) }
        if let delimiter { query.append(URLQueryItem(name: "delimiter", value: delimiter)) }
        if let continuationToken { query.append(URLQueryItem(name: "continuation-token", value: continuationToken)) }

        let (data, _) = try await perform("ListObjectsV2", method: "GET", bucket: bucket, query: query)
        let root = try XMLElementNode.parse(data)
        let decode = S3KeyEncoding.decoder(for: root)
        let objects = root.children("Contents").compactMap { node -> S3Object? in
            guard let key = node.string("Key").map(decode) else { return nil }
            return S3Object(
                key: key,
                size: Int64(node.string("Size") ?? "") ?? 0,
                lastModified: S3DateParser.parse(node.string("LastModified")),
                eTag: node.string("ETag")?.trimmingCharacters(in: CharacterSet(charactersIn: "\"")),
                storageClass: node.string("StorageClass") ?? "STANDARD"
            )
        }
        let prefixes = root.children("CommonPrefixes").compactMap { $0.string("Prefix").map(decode) }
        let truncated = root.string("IsTruncated") == "true"
        return S3ObjectListPage(objects: objects, commonPrefixes: prefixes, isTruncated: truncated,
                                nextContinuationToken: truncated ? root.string("NextContinuationToken") : nil)
    }

    public func headObject(bucket: String, key: String, versionID: String? = nil) async throws -> S3ObjectHead {
        let query = versionID.map { [URLQueryItem(name: "versionId", value: $0)] } ?? []
        let (_, response) = try await perform("HeadObject", method: "HEAD", bucket: bucket, key: key, query: query)
        var headers: [String: String] = [:]
        for (name, value) in response.allHeaderFields {
            if let name = name as? String, let value = value as? String { headers[name.lowercased()] = value }
        }
        var metadata: [String: String] = [:]
        for (name, value) in headers where name.hasPrefix("x-amz-meta-") {
            metadata[String(name.dropFirst("x-amz-meta-".count))] = value
        }
        return S3ObjectHead(
            size: Int64(headers["content-length"] ?? "") ?? 0,
            lastModified: S3DateParser.parseHTTP(headers["last-modified"]),
            eTag: headers["etag"]?.trimmingCharacters(in: CharacterSet(charactersIn: "\"")),
            contentType: headers["content-type"],
            storageClass: headers["x-amz-storage-class"] ?? "STANDARD",
            versionID: headers["x-amz-version-id"],
            serverSideEncryption: headers["x-amz-server-side-encryption"],
            kmsKeyID: headers["x-amz-server-side-encryption-aws-kms-key-id"],
            userMetadata: metadata,
            allHeaders: headers
        )
    }

    /// Downloads an object (or a byte range) into memory. Large files go through the transfer engine.
    public func getObject(bucket: String, key: String, versionID: String? = nil, range: ClosedRange<Int64>? = nil) async throws -> Data {
        let query = versionID.map { [URLQueryItem(name: "versionId", value: $0)] } ?? []
        var headers: [String: String] = [:]
        if let range { headers["Range"] = "bytes=\(range.lowerBound)-\(range.upperBound)" }
        let (data, _) = try await perform("GetObject", method: "GET", bucket: bucket, key: key, query: query, headers: headers)
        return data
    }

    /// Uploads a small object in one request. Returns the new version ID, if any.
    @discardableResult
    public func putObject(bucket: String, key: String, data: Data, options: PutOptions = PutOptions()) async throws -> String? {
        let (_, response) = try await perform("PutObject", method: "PUT", bucket: bucket, key: key,
                                              headers: options.headers, body: data)
        return response.value(forHTTPHeaderField: "x-amz-version-id")
    }

    /// Server-side copy. Without `options` the object's metadata is copied (`COPY` directive);
    /// with options it is replaced by exactly those options (`REPLACE`).
    /// Returns the new version ID (versioned buckets) and the new ETag.
    @discardableResult
    public func copyObject(sourceBucket: String, sourceKey: String, sourceVersionID: String? = nil,
                           bucket: String, key: String, options: PutOptions? = nil) async throws -> S3CopyObjectResult {
        var headers = ["x-amz-copy-source": Self.copySource(bucket: sourceBucket, key: sourceKey, versionID: sourceVersionID)]
        if let options {
            headers["x-amz-metadata-directive"] = "REPLACE"
            headers.merge(options.headers) { $1 }
        }
        return try await sendCopy(headers: headers, bucket: bucket, key: key)
    }

    /// Server-side copy that keeps everything about the source: metadata and standard headers (copied by the
    /// server), plus storage class and server-side encryption, which S3 would otherwise reset to the
    /// destination's defaults. `storageClass` overrides the source's class.
    /// Pass `head` when the source was just read, to save a `HeadObject` request.
    @discardableResult
    public func copyObjectPreservingAttributes(sourceBucket: String, sourceKey: String, sourceVersionID: String? = nil,
                                               bucket: String, key: String, head: S3ObjectHead? = nil,
                                               storageClass: String? = nil) async throws -> S3CopyObjectResult {
        let source: S3ObjectHead
        if let head { source = head } else {
            source = try await headObject(bucket: sourceBucket, key: sourceKey, versionID: sourceVersionID)
        }
        var headers = ["x-amz-copy-source": Self.copySource(bucket: sourceBucket, key: sourceKey, versionID: sourceVersionID)]
        let preserved = PutOptions(preserving: source)
        for (name, value) in preserved.headers where name.lowercased().hasPrefix("x-amz-server-side-encryption") {
            headers[name] = value
        }
        if let storageClass = storageClass ?? (source.storageClass == "STANDARD" ? nil : source.storageClass) {
            headers["x-amz-storage-class"] = storageClass
        }
        return try await sendCopy(headers: headers, bucket: bucket, key: key)
    }

    private func sendCopy(headers: [String: String], bucket: String, key: String) async throws -> S3CopyObjectResult {
        let (data, response) = try await perform("CopyObject", method: "PUT", bucket: bucket, key: key, headers: headers)
        // CopyObject can fail with HTTP 200 and an <Error> body.
        if let error = Self.errorDocument(in: data, operation: "CopyObject") { throw error }
        let root = try? XMLElementNode.parse(data)
        return S3CopyObjectResult(versionID: response.value(forHTTPHeaderField: "x-amz-version-id"),
                                  sourceVersionID: response.value(forHTTPHeaderField: "x-amz-copy-source-version-id"),
                                  eTag: Self.trimETag(root?.string("ETag")),
                                  lastModified: S3DateParser.parse(root?.string("LastModified")))
    }

    public func deleteObject(bucket: String, key: String, versionID: String? = nil) async throws {
        let query = versionID.map { [URLQueryItem(name: "versionId", value: $0)] } ?? []
        _ = try await perform("DeleteObject", method: "DELETE", bucket: bucket, key: key, query: query)
    }

    // MARK: Request execution

    /// Signs and sends a request, following a single region redirect for the bucket.
    /// - Parameter payloadHash: Overrides the payload hash policy (see `payloadHash(for:endpoint:)`).
    func perform(_ operation: String, method: String, bucket: String?, key: String? = nil,
                 query: [URLQueryItem] = [], headers: [String: String] = [:],
                 body: Data? = nil, payloadHash: String? = nil) async throws -> (Data, HTTPURLResponse) {
        var redirected = false
        while true {
            let target = await endpointFor(bucket: bucket)
            let hash = payloadHash ?? Self.payloadHash(for: body, endpoint: target)
            var request = try await makeSignedRequest(target: target, method: method, bucket: bucket, key: key,
                                                      query: query, headers: headers, payloadHash: hash)
            request.httpBody = body

            let (data, response) = try await transport.send(request)
            if (200..<300).contains(response.statusCode) { return (data, response) }

            let error = S3ServiceError.from(operation: operation, statusCode: response.statusCode,
                                            headers: response.allHeaderFields, body: data)
            if !redirected, let bucket, let region = Self.redirectRegion(error: error, response: response),
               region != target.region {
                await regions.set(region, for: bucket)
                redirected = true
                continue
            }
            throw error
        }
    }

    /// Builds the URL for `target` and signs the request (no body attached).
    func makeSignedRequest(target: S3Endpoint, method: String, bucket: String?, key: String?,
                           query: [URLQueryItem], headers: [String: String],
                           payloadHash: String) async throws -> URLRequest {
        let url = target.url(bucket: bucket, key: key, query: query)
        let credentials = try await credentialsProvider.credentials()
        let signed = SigV4.sign(method: method, url: url, headers: headers, payloadHash: payloadHash,
                                credentials: credentials, region: target.region)
        var request = URLRequest(url: url)
        request.httpMethod = method
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        for (name, value) in signed.headers { request.setValue(value, forHTTPHeaderField: name) }
        return request
    }

    func endpointFor(bucket: String?) async -> S3Endpoint {
        guard let bucket, let region = await regions.region(for: bucket) else { return endpoint }
        if endpoint.isAWS {
            var regional = S3Endpoint.aws(region: region)
            regional.addressingStyle = endpoint.addressingStyle
            return regional
        }
        var copy = endpoint
        copy.region = region
        return copy
    }

    static func redirectRegion(error: S3ServiceError, response: HTTPURLResponse) -> String? {
        if let header = response.value(forHTTPHeaderField: "x-amz-bucket-region"),
           [301, 307, 400].contains(error.statusCode) {
            return header
        }
        if error.code == "AuthorizationHeaderMalformed" || error.code == "PermanentRedirect",
           let root = try? XMLElementNode.parse(Data(error.rawBody.utf8)) {
            return root.string("Region")
        }
        return nil
    }
}

/// Remembers which region each bucket lives in (learned from redirects).
actor BucketRegionCache {
    private var regions: [String: String] = [:]
    func region(for bucket: String) -> String? { regions[bucket] }
    func set(_ region: String, for bucket: String) { regions[bucket] = region }
}
