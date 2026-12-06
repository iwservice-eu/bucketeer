import Foundation

// Object tagging (GetObjectTagging / PutObjectTagging / DeleteObjectTagging).
extension S3Client {
    /// Tags of an object (or of one version). An object without tags returns `[]`.
    public func getObjectTagging(bucket: String, key: String, versionID: String? = nil) async throws -> [S3Tag] {
        let (data, _) = try await perform("GetObjectTagging", method: "GET", bucket: bucket, key: key,
                                          query: Self.taggingQuery(versionID: versionID))
        guard !data.isEmpty else { return [] }
        let root = try XMLElementNode.parse(data)
        return Self.parseTagSet(root)
    }

    /// Replaces the whole tag set. Returns the version ID the tags were written to, if the server reports it.
    @discardableResult
    public func putObjectTagging(bucket: String, key: String, versionID: String? = nil, tags: [S3Tag]) async throws -> String? {
        let body = Self.taggingXML(tags)
        let (_, response) = try await perform("PutObjectTagging", method: "PUT", bucket: bucket, key: key,
                                              query: Self.taggingQuery(versionID: versionID),
                                              headers: ["Content-MD5": Self.contentMD5(body), "Content-Type": "application/xml"],
                                              body: body)
        return response.value(forHTTPHeaderField: "x-amz-version-id")
    }

    /// Removes all tags of an object (or version).
    public func deleteObjectTagging(bucket: String, key: String, versionID: String? = nil) async throws {
        _ = try await perform("DeleteObjectTagging", method: "DELETE", bucket: bucket, key: key,
                              query: Self.taggingQuery(versionID: versionID))
    }

    static func taggingQuery(versionID: String?) -> [URLQueryItem] {
        var query = [URLQueryItem(name: "tagging", value: "")]
        if let versionID { query.append(URLQueryItem(name: "versionId", value: versionID)) }
        return query
    }

    /// `<Tagging><TagSet><Tag><Key>…</Key><Value>…</Value></Tag>…</TagSet></Tagging>`
    static func taggingXML(_ tags: [S3Tag]) -> Data {
        var xml = XMLWriter()
        xml.open("Tagging", xmlns: "http://s3.amazonaws.com/doc/2006-03-01/")
        xml.open("TagSet")
        for tag in tags {
            xml.open("Tag")
            xml.element("Key", tag.key)
            xml.element("Value", tag.value)
            xml.close("Tag")
        }
        xml.close("TagSet")
        xml.close("Tagging")
        return xml.data
    }

    /// Keys and values are taken verbatim (not trimmed): whitespace is significant in tags.
    static func parseTagSet(_ root: XMLElementNode) -> [S3Tag] {
        (root.child("TagSet")?.children("Tag") ?? []).compactMap { node in
            guard let key = node.child("Key")?.text else { return nil }
            return S3Tag(key: key, value: node.child("Value")?.text ?? "")
        }
    }
}
