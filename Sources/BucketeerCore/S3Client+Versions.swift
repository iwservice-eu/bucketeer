import Foundation

/// One entry of `ListObjectVersions`: an object version or a delete marker.
public struct S3ObjectVersion: Sendable, Equatable, Hashable {
    public var key: String
    /// `"null"` for objects written while versioning was never enabled / suspended.
    public var versionID: String
    public var isLatest: Bool
    public var isDeleteMarker: Bool
    /// 0 for delete markers.
    public var size: Int64
    public var lastModified: Date?
    public var eTag: String?
    /// Raw storage class (`STANDARD` when omitted; nil for delete markers).
    public var storageClass: String?

    public init(key: String, versionID: String, isLatest: Bool, isDeleteMarker: Bool = false, size: Int64 = 0, lastModified: Date? = nil, eTag: String? = nil, storageClass: String? = "STANDARD") {
        self.key = key
        self.versionID = versionID
        self.isLatest = isLatest
        self.isDeleteMarker = isDeleteMarker
        self.size = size
        self.lastModified = lastModified
        self.eTag = eTag
        self.storageClass = storageClass
    }
}

/// One page of `ListObjectVersions`.
public struct S3VersionListPage: Sendable, Equatable {
    /// Versions and delete markers in server order (by key, newest first within a key).
    public var entries: [S3ObjectVersion]
    public var commonPrefixes: [String]
    public var isTruncated: Bool
    public var nextKeyMarker: String?
    public var nextVersionIDMarker: String?

    public var versions: [S3ObjectVersion] { entries.filter { !$0.isDeleteMarker } }
    public var deleteMarkers: [S3ObjectVersion] { entries.filter(\.isDeleteMarker) }

    public init(entries: [S3ObjectVersion], commonPrefixes: [String] = [], isTruncated: Bool = false, nextKeyMarker: String? = nil, nextVersionIDMarker: String? = nil) {
        self.entries = entries
        self.commonPrefixes = commonPrefixes
        self.isTruncated = isTruncated
        self.nextKeyMarker = nextKeyMarker
        self.nextVersionIDMarker = nextVersionIDMarker
    }
}

/// Bucket versioning state.
public enum BucketVersioningStatus: String, Sendable, Equatable, CaseIterable {
    /// Versioning has never been enabled on the bucket.
    case unversioned
    case enabled
    case suspended
}

/// MFA Delete state reported by `GetBucketVersioning` (absent on servers that don't support it).
public enum MFADeleteStatus: String, Sendable, Equatable, CaseIterable {
    case enabled = "Enabled"
    case disabled = "Disabled"
}

/// The full `GetBucketVersioning` answer.
public struct S3BucketVersioning: Sendable, Equatable {
    public var status: BucketVersioningStatus
    /// nil when the server didn't include `<MfaDelete>` (not every server supports it).
    public var mfaDelete: MFADeleteStatus?

    public init(status: BucketVersioningStatus, mfaDelete: MFADeleteStatus? = nil) {
        self.status = status
        self.mfaDelete = mfaDelete
    }
}

extension S3Client {
    /// One page of object versions and delete markers.
    public func listObjectVersions(bucket: String, prefix: String = "", delimiter: String? = "/",
                                   keyMarker: String? = nil, versionIDMarker: String? = nil,
                                   maxKeys: Int = 1000) async throws -> S3VersionListPage {
        var query = [URLQueryItem(name: "versions", value: ""), URLQueryItem(name: "max-keys", value: String(maxKeys)),
                     S3KeyEncoding.requestItem]
        if !prefix.isEmpty { query.append(URLQueryItem(name: "prefix", value: prefix)) }
        if let delimiter { query.append(URLQueryItem(name: "delimiter", value: delimiter)) }
        if let keyMarker { query.append(URLQueryItem(name: "key-marker", value: keyMarker)) }
        if let versionIDMarker { query.append(URLQueryItem(name: "version-id-marker", value: versionIDMarker)) }

        let (data, _) = try await perform("ListObjectVersions", method: "GET", bucket: bucket, query: query)
        let root = try XMLElementNode.parse(data)
        let decode = S3KeyEncoding.decoder(for: root)
        let entries = root.children.compactMap { node -> S3ObjectVersion? in
            let marker: Bool
            switch node.name {
            case "Version": marker = false
            case "DeleteMarker": marker = true
            default: return nil
            }
            guard let key = node.child("Key").map({ decode($0.text) }) else { return nil }
            return S3ObjectVersion(
                key: key,
                versionID: node.string("VersionId") ?? "null",
                isLatest: node.string("IsLatest") == "true",
                isDeleteMarker: marker,
                size: Int64(node.string("Size") ?? "") ?? 0,
                lastModified: S3DateParser.parse(node.string("LastModified")),
                eTag: Self.trimETag(node.string("ETag")),
                storageClass: marker ? nil : (node.string("StorageClass") ?? "STANDARD"))
        }
        let truncated = root.string("IsTruncated") == "true"
        return S3VersionListPage(
            entries: entries,
            commonPrefixes: root.children("CommonPrefixes").compactMap { $0.child("Prefix").map({ decode($0.text) }) },
            isTruncated: truncated,
            nextKeyMarker: truncated ? root.child("NextKeyMarker").map({ decode($0.text) }) : nil,
            nextVersionIDMarker: truncated ? root.string("NextVersionIdMarker") : nil)
    }

    public func getBucketVersioning(bucket: String) async throws -> BucketVersioningStatus {
        try await getBucketVersioningConfiguration(bucket: bucket).status
    }

    /// Versioning status plus MFA Delete (`<MfaDelete>`), when the server reports it.
    public func getBucketVersioningConfiguration(bucket: String) async throws -> S3BucketVersioning {
        let (data, _) = try await perform("GetBucketVersioning", method: "GET", bucket: bucket,
                                          query: [URLQueryItem(name: "versioning", value: "")])
        guard !data.isEmpty else { return S3BucketVersioning(status: .unversioned) }
        let root = try XMLElementNode.parse(data)
        let status: BucketVersioningStatus = switch root.string("Status") {
        case "Enabled": .enabled
        case "Suspended": .suspended
        default: .unversioned
        }
        // AWS spells it `MfaDelete` in responses; accept `MFADelete` too.
        let mfa = (root.string("MfaDelete") ?? root.string("MFADelete")).flatMap(MFADeleteStatus.init(rawValue:))
        return S3BucketVersioning(status: status, mfaDelete: mfa)
    }

    /// Enables (`true`) or suspends (`false`) versioning. Versioning can't be turned off once enabled.
    public func putBucketVersioning(bucket: String, enabled: Bool) async throws {
        var xml = XMLWriter()
        xml.open("VersioningConfiguration", xmlns: "http://s3.amazonaws.com/doc/2006-03-01/")
        xml.element("Status", enabled ? "Enabled" : "Suspended")
        xml.close("VersioningConfiguration")
        let body = xml.data
        _ = try await perform("PutBucketVersioning", method: "PUT", bucket: bucket,
                              query: [URLQueryItem(name: "versioning", value: "")],
                              headers: ["Content-MD5": Self.contentMD5(body), "Content-Type": "application/xml"],
                              body: body)
    }
}
