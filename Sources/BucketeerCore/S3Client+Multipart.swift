import Foundation

/// A part to list in `CompleteMultipartUpload`.
public struct CompletedPart: Sendable, Equatable, Hashable, Codable {
    public var partNumber: Int
    public var eTag: String

    public init(partNumber: Int, eTag: String) {
        self.partNumber = partNumber
        self.eTag = eTag
    }
}

/// A part already stored on the server (from `ListParts`).
public struct S3UploadedPart: Sendable, Equatable, Hashable {
    public var partNumber: Int
    public var eTag: String
    public var size: Int64
    public var lastModified: Date?

    public var completed: CompletedPart { CompletedPart(partNumber: partNumber, eTag: eTag) }

    public init(partNumber: Int, eTag: String, size: Int64, lastModified: Date? = nil) {
        self.partNumber = partNumber
        self.eTag = eTag
        self.size = size
        self.lastModified = lastModified
    }
}

/// One page of `ListParts`.
public struct S3PartListPage: Sendable, Equatable {
    public var parts: [S3UploadedPart]
    public var isTruncated: Bool
    /// Pass as `partNumberMarker` to fetch the next page.
    public var nextPartNumberMarker: Int?

    public init(parts: [S3UploadedPart], isTruncated: Bool = false, nextPartNumberMarker: Int? = nil) {
        self.parts = parts
        self.isTruncated = isTruncated
        self.nextPartNumberMarker = nextPartNumberMarker
    }
}

/// An in-progress multipart upload (from `ListMultipartUploads`).
public struct S3MultipartUpload: Sendable, Equatable, Hashable {
    public var key: String
    public var uploadID: String
    public var initiated: Date?
    public var storageClass: String

    public init(key: String, uploadID: String, initiated: Date? = nil, storageClass: String = "STANDARD") {
        self.key = key
        self.uploadID = uploadID
        self.initiated = initiated
        self.storageClass = storageClass
    }
}

/// What an incomplete multipart upload already occupies.
public struct S3UploadUsage: Sendable, Equatable, Hashable {
    public var partCount: Int
    public var bytes: Int64

    public init(partCount: Int, bytes: Int64) {
        self.partCount = partCount
        self.bytes = bytes
    }
}

/// One page of `ListMultipartUploads`.
public struct S3MultipartUploadListPage: Sendable, Equatable {
    public var uploads: [S3MultipartUpload]
    public var commonPrefixes: [String]
    public var isTruncated: Bool
    public var nextKeyMarker: String?
    public var nextUploadIDMarker: String?

    public init(uploads: [S3MultipartUpload], commonPrefixes: [String] = [], isTruncated: Bool = false, nextKeyMarker: String? = nil, nextUploadIDMarker: String? = nil) {
        self.uploads = uploads
        self.commonPrefixes = commonPrefixes
        self.isTruncated = isTruncated
        self.nextKeyMarker = nextKeyMarker
        self.nextUploadIDMarker = nextUploadIDMarker
    }
}

/// Result of `CompleteMultipartUpload`.
public struct S3CompletedUpload: Sendable, Equatable {
    public var location: String?
    public var eTag: String?
    public var versionID: String?

    public init(location: String? = nil, eTag: String? = nil, versionID: String? = nil) {
        self.location = location
        self.eTag = eTag
        self.versionID = versionID
    }
}

/// Result of `UploadPartCopy`.
public struct S3CopiedPart: Sendable, Equatable {
    public var eTag: String
    public var lastModified: Date?

    public init(eTag: String, lastModified: Date? = nil) {
        self.eTag = eTag
        self.lastModified = lastModified
    }
}

extension S3Client {
    /// Smallest allowed part size (except the last part).
    public static let minimumPartSize: Int64 = 5 * 1024 * 1024
    /// Largest allowed part size, and the largest object `CopyObject` can copy in one request.
    public static let maximumPartSize: Int64 = 5 * 1024 * 1024 * 1024
    public static let maximumPartCount = 10_000

    /// Starts a multipart upload and returns its upload ID.
    public func createMultipartUpload(bucket: String, key: String, options: PutOptions = PutOptions()) async throws -> String {
        let (data, _) = try await perform("CreateMultipartUpload", method: "POST", bucket: bucket, key: key,
                                          query: [URLQueryItem(name: "uploads", value: "")], headers: options.headers)
        let root = try XMLElementNode.parse(data)
        guard let uploadID = root.string("UploadId"), !uploadID.isEmpty else {
            throw S3ClientError.invalidResponse("CreateMultipartUpload returned no UploadId")
        }
        return uploadID
    }

    /// Uploads one part from memory and returns its ETag (without quotes).
    /// - Parameter partNumber: 1...10 000.
    public func uploadPart(bucket: String, key: String, uploadID: String, partNumber: Int, data: Data,
                           sendContentMD5: Bool = false) async throws -> String {
        var headers: [String: String] = [:]
        if sendContentMD5 { headers["Content-MD5"] = Self.contentMD5(data) }
        let (_, response) = try await perform("UploadPart", method: "PUT", bucket: bucket, key: key,
                                              query: Self.partQuery(uploadID: uploadID, partNumber: partNumber),
                                              headers: headers, body: data)
        guard let eTag = Self.trimETag(response.value(forHTTPHeaderField: "ETag")) else {
            throw S3ClientError.invalidResponse("UploadPart returned no ETag")
        }
        return eTag
    }

    /// Query items for an `UploadPart` request (useful with `signedRequest` for streamed parts).
    public static func partQuery(uploadID: String, partNumber: Int) -> [URLQueryItem] {
        [URLQueryItem(name: "partNumber", value: String(partNumber)), URLQueryItem(name: "uploadId", value: uploadID)]
    }

    /// Copies a byte range (or the whole source) server-side into a part. Use for copies larger than 5 GB.
    public func uploadPartCopy(sourceBucket: String, sourceKey: String, sourceVersionID: String? = nil,
                               range: ClosedRange<Int64>? = nil,
                               bucket: String, key: String, uploadID: String, partNumber: Int) async throws -> S3CopiedPart {
        var headers = ["x-amz-copy-source": Self.copySource(bucket: sourceBucket, key: sourceKey, versionID: sourceVersionID)]
        if let range { headers["x-amz-copy-source-range"] = "bytes=\(range.lowerBound)-\(range.upperBound)" }
        let (data, _) = try await perform("UploadPartCopy", method: "PUT", bucket: bucket, key: key,
                                          query: Self.partQuery(uploadID: uploadID, partNumber: partNumber),
                                          headers: headers)
        if let error = Self.errorDocument(in: data, operation: "UploadPartCopy") { throw error }
        let root = try XMLElementNode.parse(data)
        guard let eTag = Self.trimETag(root.string("ETag")) else {
            throw S3ClientError.invalidResponse("UploadPartCopy returned no ETag")
        }
        return S3CopiedPart(eTag: eTag, lastModified: S3DateParser.parse(root.string("LastModified")))
    }

    /// Assembles the uploaded parts into the final object. Parts are sent sorted by part number.
    /// The server may answer HTTP 200 and still fail (an `<Error>` body); that is thrown as `S3ServiceError`.
    @discardableResult
    public func completeMultipartUpload(bucket: String, key: String, uploadID: String,
                                        parts: [CompletedPart]) async throws -> S3CompletedUpload {
        var xml = XMLWriter()
        xml.open("CompleteMultipartUpload", xmlns: "http://s3.amazonaws.com/doc/2006-03-01/")
        for part in parts.sorted(by: { $0.partNumber < $1.partNumber }) {
            xml.open("Part")
            xml.element("PartNumber", String(part.partNumber))
            xml.element("ETag", "\"\(Self.trimETag(part.eTag) ?? part.eTag)\"")
            xml.close("Part")
        }
        xml.close("CompleteMultipartUpload")
        let (data, response) = try await perform("CompleteMultipartUpload", method: "POST", bucket: bucket, key: key,
                                                 query: [URLQueryItem(name: "uploadId", value: uploadID)],
                                                 headers: ["Content-Type": "application/xml"], body: xml.data)
        if let error = Self.errorDocument(in: data, operation: "CompleteMultipartUpload") { throw error }
        let root = try XMLElementNode.parse(data)
        return S3CompletedUpload(location: root.string("Location"), eTag: Self.trimETag(root.string("ETag")),
                                 versionID: response.value(forHTTPHeaderField: "x-amz-version-id"))
    }

    public func abortMultipartUpload(bucket: String, key: String, uploadID: String) async throws {
        _ = try await perform("AbortMultipartUpload", method: "DELETE", bucket: bucket, key: key,
                              query: [URLQueryItem(name: "uploadId", value: uploadID)])
    }

    /// One page of parts already uploaded (for resuming an interrupted upload).
    public func listParts(bucket: String, key: String, uploadID: String, partNumberMarker: Int? = nil,
                          maxParts: Int = 1000) async throws -> S3PartListPage {
        var query = [URLQueryItem(name: "uploadId", value: uploadID), URLQueryItem(name: "max-parts", value: String(maxParts))]
        if let partNumberMarker { query.append(URLQueryItem(name: "part-number-marker", value: String(partNumberMarker))) }
        let (data, _) = try await perform("ListParts", method: "GET", bucket: bucket, key: key, query: query)
        let root = try XMLElementNode.parse(data)
        let parts = root.children("Part").compactMap { node -> S3UploadedPart? in
            guard let number = Int(node.string("PartNumber") ?? ""), let eTag = Self.trimETag(node.string("ETag")) else { return nil }
            return S3UploadedPart(partNumber: number, eTag: eTag, size: Int64(node.string("Size") ?? "") ?? 0,
                                  lastModified: S3DateParser.parse(node.string("LastModified")))
        }
        let truncated = root.string("IsTruncated") == "true"
        return S3PartListPage(parts: parts, isTruncated: truncated,
                              nextPartNumberMarker: truncated ? Int(root.string("NextPartNumberMarker") ?? "") : nil)
    }

    /// All parts of an upload, following pagination.
    public func listAllParts(bucket: String, key: String, uploadID: String) async throws -> [S3UploadedPart] {
        var all: [S3UploadedPart] = []
        var marker: Int?
        repeat {
            let page = try await listParts(bucket: bucket, key: key, uploadID: uploadID, partNumberMarker: marker)
            all += page.parts
            marker = page.nextPartNumberMarker
        } while marker != nil
        return all
    }

    /// One page of in-progress multipart uploads in a bucket.
    public func listMultipartUploads(bucket: String, prefix: String = "", delimiter: String? = nil,
                                     keyMarker: String? = nil, uploadIDMarker: String? = nil,
                                     maxUploads: Int = 1000) async throws -> S3MultipartUploadListPage {
        var query = [URLQueryItem(name: "uploads", value: ""), URLQueryItem(name: "max-uploads", value: String(maxUploads)),
                     S3KeyEncoding.requestItem]
        if !prefix.isEmpty { query.append(URLQueryItem(name: "prefix", value: prefix)) }
        if let delimiter { query.append(URLQueryItem(name: "delimiter", value: delimiter)) }
        if let keyMarker { query.append(URLQueryItem(name: "key-marker", value: keyMarker)) }
        if let uploadIDMarker { query.append(URLQueryItem(name: "upload-id-marker", value: uploadIDMarker)) }
        let (data, _) = try await perform("ListMultipartUploads", method: "GET", bucket: bucket, query: query)
        let root = try XMLElementNode.parse(data)
        let decode = S3KeyEncoding.decoder(for: root)
        let uploads = root.children("Upload").compactMap { node -> S3MultipartUpload? in
            guard let key = node.child("Key").map({ decode($0.text) }), let uploadID = node.string("UploadId") else { return nil }
            return S3MultipartUpload(key: key, uploadID: uploadID, initiated: S3DateParser.parse(node.string("Initiated")),
                                     storageClass: node.string("StorageClass") ?? "STANDARD")
        }
        let truncated = root.string("IsTruncated") == "true"
        return S3MultipartUploadListPage(
            uploads: uploads,
            commonPrefixes: root.children("CommonPrefixes").compactMap { $0.child("Prefix").map({ decode($0.text) }) },
            isTruncated: truncated,
            nextKeyMarker: truncated ? root.child("NextKeyMarker").map({ decode($0.text) }) : nil,
            nextUploadIDMarker: truncated ? root.string("NextUploadIdMarker") : nil)
    }

    /// All in-progress multipart uploads under `prefix`, following pagination.
    public func listAllMultipartUploads(bucket: String, prefix: String = "") async throws -> [S3MultipartUpload] {
        var all: [S3MultipartUpload] = []
        var keyMarker: String?
        var uploadIDMarker: String?
        repeat {
            let page = try await listMultipartUploads(bucket: bucket, prefix: prefix, keyMarker: keyMarker,
                                                      uploadIDMarker: uploadIDMarker)
            all += page.uploads
            guard page.isTruncated, page.nextKeyMarker != nil || page.nextUploadIDMarker != nil else { break }
            keyMarker = page.nextKeyMarker
            uploadIDMarker = page.nextUploadIDMarker
        } while true
        return all
    }

    /// Parts and bytes already stored for an incomplete upload (sums `ListParts`), for the
    /// “incomplete uploads” list.
    public func uploadedSize(bucket: String, key: String, uploadID: String) async throws -> S3UploadUsage {
        let parts = try await listAllParts(bucket: bucket, key: key, uploadID: uploadID)
        return S3UploadUsage(partCount: parts.count, bytes: parts.reduce(0) { $0 + $1.size })
    }

    /// The `x-amz-copy-source` value (`/bucket/key?versionId=…`, URL-encoded).
    public static func copySource(bucket: String, key: String, versionID: String? = nil) -> String {
        var source = "/\(S3Encoding.encodePathComponent(bucket))/\(S3Encoding.encodeKey(key))"
        if let versionID { source += "?versionId=\(S3Encoding.encodePathComponent(versionID))" }
        return source
    }
}
