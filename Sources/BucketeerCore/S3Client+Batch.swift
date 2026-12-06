import Foundation

/// An object (optionally a specific version) to delete.
public struct S3ObjectIdentifier: Sendable, Equatable, Hashable {
    public var key: String
    public var versionID: String?

    public init(key: String, versionID: String? = nil) {
        self.key = key
        self.versionID = versionID
    }
}

/// A successfully deleted entry (only reported when not in quiet mode).
public struct S3DeletedObject: Sendable, Equatable, Hashable {
    public var key: String
    public var versionID: String?
    /// True when the delete created (or removed) a delete marker.
    public var deleteMarker: Bool
    public var deleteMarkerVersionID: String?

    public init(key: String, versionID: String? = nil, deleteMarker: Bool = false, deleteMarkerVersionID: String? = nil) {
        self.key = key
        self.versionID = versionID
        self.deleteMarker = deleteMarker
        self.deleteMarkerVersionID = deleteMarkerVersionID
    }
}

/// A per-key failure inside a `DeleteObjects` response.
public struct S3DeleteError: Sendable, Equatable, Hashable {
    public var key: String
    public var versionID: String?
    public var code: String
    public var message: String

    public init(key: String, versionID: String? = nil, code: String, message: String = "") {
        self.key = key
        self.versionID = versionID
        self.code = code
        self.message = message
    }
}

public struct S3DeleteObjectsResult: Sendable, Equatable {
    public var deleted: [S3DeletedObject] = []
    public var errors: [S3DeleteError] = []

    public init(deleted: [S3DeletedObject] = [], errors: [S3DeleteError] = []) {
        self.deleted = deleted
        self.errors = errors
    }
}

extension S3Client {
    /// S3 limit for keys in one `DeleteObjects` request.
    public static let maxKeysPerDeleteRequest = 1000

    /// Deletes many objects. Lists longer than 1000 entries are split into several `DeleteObjects` requests.
    /// In quiet mode the server reports only failures. Per-key failures are returned, not thrown.
    public func deleteObjects(bucket: String, objects: [S3ObjectIdentifier], quiet: Bool = true) async throws -> S3DeleteObjectsResult {
        var result = S3DeleteObjectsResult()
        var start = 0
        while start < objects.count {
            let end = min(start + Self.maxKeysPerDeleteRequest, objects.count)
            let batch = try await deleteObjectsBatch(bucket: bucket, objects: Array(objects[start..<end]), quiet: quiet)
            result.deleted += batch.deleted
            result.errors += batch.errors
            start = end
        }
        return result
    }

    /// One `DeleteObjects` request (at most 1000 entries).
    func deleteObjectsBatch(bucket: String, objects: [S3ObjectIdentifier], quiet: Bool) async throws -> S3DeleteObjectsResult {
        precondition(objects.count <= Self.maxKeysPerDeleteRequest)
        var xml = XMLWriter()
        xml.open("Delete", xmlns: "http://s3.amazonaws.com/doc/2006-03-01/")
        if quiet { xml.element("Quiet", "true") }
        for object in objects {
            xml.open("Object")
            xml.element("Key", object.key)
            if let versionID = object.versionID { xml.element("VersionId", versionID) }
            xml.close("Object")
        }
        xml.close("Delete")
        let body = xml.data
        let (data, _) = try await perform("DeleteObjects", method: "POST", bucket: bucket,
                                          query: [URLQueryItem(name: "delete", value: "")],
                                          headers: ["Content-MD5": Self.contentMD5(body), "Content-Type": "application/xml"],
                                          body: body)
        if let error = Self.errorDocument(in: data, operation: "DeleteObjects") { throw error }
        guard !data.isEmpty else { return S3DeleteObjectsResult() }
        let root = try XMLElementNode.parse(data)
        let deleted = root.children("Deleted").compactMap { node -> S3DeletedObject? in
            guard let key = node.child("Key")?.text else { return nil }
            return S3DeletedObject(key: key, versionID: node.string("VersionId"),
                                   deleteMarker: node.string("DeleteMarker") == "true",
                                   deleteMarkerVersionID: node.string("DeleteMarkerVersionId"))
        }
        let errors = root.children("Error").compactMap { node -> S3DeleteError? in
            guard let key = node.child("Key")?.text else { return nil }
            return S3DeleteError(key: key, versionID: node.string("VersionId"),
                                 code: node.string("Code") ?? "InternalError", message: node.string("Message") ?? "")
        }
        return S3DeleteObjectsResult(deleted: deleted, errors: errors)
    }
}
