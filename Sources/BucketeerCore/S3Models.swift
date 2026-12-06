import Foundation

public struct S3Bucket: Sendable, Equatable, Hashable {
    public var name: String
    public var creationDate: Date?

    public init(name: String, creationDate: Date? = nil) {
        self.name = name
        self.creationDate = creationDate
    }
}

public struct S3Object: Sendable, Equatable, Hashable {
    public var key: String
    public var size: Int64
    public var lastModified: Date?
    public var eTag: String?
    /// Raw storage class as returned by the server (`STANDARD` when omitted).
    public var storageClass: String

    public init(key: String, size: Int64, lastModified: Date? = nil, eTag: String? = nil, storageClass: String = "STANDARD") {
        self.key = key
        self.size = size
        self.lastModified = lastModified
        self.eTag = eTag
        self.storageClass = storageClass
    }
}

/// One page of a `ListObjectsV2` listing.
public struct S3ObjectListPage: Sendable, Equatable {
    public var objects: [S3Object]
    /// “Folders” at this level (full prefixes ending with the delimiter).
    public var commonPrefixes: [String]
    public var isTruncated: Bool
    public var nextContinuationToken: String?

    public init(objects: [S3Object], commonPrefixes: [String] = [], isTruncated: Bool = false, nextContinuationToken: String? = nil) {
        self.objects = objects
        self.commonPrefixes = commonPrefixes
        self.isTruncated = isTruncated
        self.nextContinuationToken = nextContinuationToken
    }
}

/// Result of `HeadObject`.
public struct S3ObjectHead: Sendable, Equatable {
    public var size: Int64
    public var lastModified: Date?
    public var eTag: String?
    public var contentType: String?
    public var storageClass: String
    public var versionID: String?
    public var serverSideEncryption: String?
    public var kmsKeyID: String?
    /// User metadata (`x-amz-meta-*`) without the prefix, lowercased keys.
    public var userMetadata: [String: String]
    public var allHeaders: [String: String]

    public init(size: Int64, lastModified: Date? = nil, eTag: String? = nil, contentType: String? = nil, storageClass: String = "STANDARD", versionID: String? = nil, serverSideEncryption: String? = nil, kmsKeyID: String? = nil, userMetadata: [String: String] = [:], allHeaders: [String: String] = [:]) {
        self.size = size
        self.lastModified = lastModified
        self.eTag = eTag
        self.contentType = contentType
        self.storageClass = storageClass
        self.versionID = versionID
        self.serverSideEncryption = serverSideEncryption
        self.kmsKeyID = kmsKeyID
        self.userMetadata = userMetadata
        self.allHeaders = allHeaders
    }
}

enum S3DateParser {
    /// ISO 8601 with or without fractional seconds (`2026-12-05T17:42:08.000Z`).
    static func parse(_ value: String?) -> Date? {
        guard let value, !value.isEmpty else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: value) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: value)
    }

    /// RFC 1123 dates used in HTTP headers (`Last-Modified`).
    static func parseHTTP(_ value: String?) -> Date? {
        guard let value else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: value)
    }
}
