import BucketeerCore
import Foundation

/// Loads one object's details for the inspector and buffers edits behind Apply (spec 4.3).
@MainActor @Observable
final class ObjectInspectorModel {
    struct Target: Hashable {
        var accountID: UUID
        var bucket: String
        var key: String
        var versionID: String?
    }

    struct Pair: Identifiable, Hashable {
        var id = UUID()
        var key: String
        var value: String
    }

    struct Draft: Equatable {
        var contentType = ""
        var cacheControl = ""
        var contentDisposition = ""
        var contentEncoding = ""
        var contentLanguage = ""
        var expires = ""
        var storageClass = ""
        var metadata: [Pair] = []

        static func == (lhs: Draft, rhs: Draft) -> Bool {
            lhs.contentType == rhs.contentType && lhs.cacheControl == rhs.cacheControl
                && lhs.contentDisposition == rhs.contentDisposition && lhs.contentEncoding == rhs.contentEncoding
                && lhs.contentLanguage == rhs.contentLanguage && lhs.expires == rhs.expires
                && lhs.storageClass == rhs.storageClass
                && lhs.metadata.map { [$0.key, $0.value] } == rhs.metadata.map { [$0.key, $0.value] }
        }
    }

    let target: Target
    private(set) var head: S3ObjectHead?
    private(set) var headError: AppError?
    private(set) var tags: [S3Tag]?
    private(set) var tagsError: AppError?
    private(set) var isApplying = false
    var draft = Draft()
    private(set) var original = Draft()
    var tagDraft: [Pair] = []
    private(set) var originalTags: [Pair] = []

    init(target: Target) { self.target = target }

    var isDirty: Bool { draft != original }
    var tagsDirty: Bool { tagDraft.map { [$0.key, $0.value] } != originalTags.map { [$0.key, $0.value] } }

    /// Bytes of user metadata as S3 counts them (keys + values), limit 2 KB.
    var metadataBytes: Int {
        draft.metadata.reduce(0) { $0 + $1.key.utf8.count + $1.value.utf8.count }
    }

    var metadataKeyProblem: String? {
        for pair in draft.metadata where !pair.key.isEmpty {
            if pair.key != pair.key.lowercased() || !pair.key.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == ".") }) {
                return String(localized: "Keys must be lowercase ASCII letters, digits, “-”, “_” or “.”.")
            }
        }
        if Set(draft.metadata.map(\.key)).count != draft.metadata.count { return String(localized: "Keys must be unique.") }
        if metadataBytes > 2048 { return String(localized: "User metadata can’t exceed 2 KB.") }
        return nil
    }

    func load() async {
        guard let session = AppModel.shared.session(target.accountID) else { return }
        guard let connection = try? session.connection() else { return }
        do {
            let head = try await connection.client.headObject(bucket: target.bucket, key: target.key, versionID: target.versionID)
            self.head = head
            let h = head.allHeaders
            original = Draft(contentType: head.contentType ?? "", cacheControl: h["cache-control"] ?? "",
                             contentDisposition: h["content-disposition"] ?? "", contentEncoding: h["content-encoding"] ?? "",
                             contentLanguage: h["content-language"] ?? "", expires: h["expires"] ?? "",
                             storageClass: head.storageClass,
                             metadata: head.userMetadata.sorted { $0.key < $1.key }.map { Pair(key: $0.key, value: $0.value) })
            draft = original
            session.noteStorageClasses([head.storageClass])
        } catch {
            headError = connection.appError(error)
        }
        do {
            let tags = try await connection.client.getObjectTagging(bucket: target.bucket, key: target.key, versionID: target.versionID)
            self.tags = tags
            originalTags = tags.map { Pair(key: $0.key, value: $0.value) }
            tagDraft = originalTags
        } catch {
            tagsError = connection.appError(error)
        }
    }

    func revert() {
        draft = original
        tagDraft = originalTags
    }

    /// CopyObject onto itself with REPLACE (headers + metadata + storage class), keeping encryption;
    /// tags are written separately with PutObjectTagging (no rewrite).
    func apply(browser: BrowserState?) async throws {
        guard let session = AppModel.shared.session(target.accountID), let head else { return }
        let connection = try session.connection()
        isApplying = true
        defer { isApplying = false }
        let previous = original
        let previousTags = originalTags
        do {
            if isDirty {
                try await connection.client.copyObject(sourceBucket: target.bucket, sourceKey: target.key,
                                                       bucket: target.bucket, key: target.key,
                                                       options: options(for: draft, head: head))
            }
            if tagsDirty {
                try await connection.client.putObjectTagging(bucket: target.bucket, key: target.key,
                                                       tags: tagDraft.filter { !$0.key.isEmpty }.map { S3Tag(key: $0.key, value: $0.value) })
            }
        } catch {
            throw connection.appError(error)
        }
        let appliedDraft = draft, appliedTags = tagDraft
        original = draft
        originalTags = tagDraft
        if let browser {
            browser.registerUndo(String(localized: "Metadata Change of “\(PathParser.lastSegment(target.key))”")) { _ in
                Task {
                    guard let connection = try? session.connection() else { return }
                    do {
                        if previous != appliedDraft {
                            try await connection.client.copyObject(sourceBucket: self.target.bucket, sourceKey: self.target.key,
                                                                   bucket: self.target.bucket, key: self.target.key,
                                                                   options: self.options(for: previous, head: head))
                        }
                        if previousTags.map({ [$0.key, $0.value] }) != appliedTags.map({ [$0.key, $0.value] }) {
                            try await connection.client.putObjectTagging(bucket: self.target.bucket, key: self.target.key,
                                                                   tags: previousTags.map { S3Tag(key: $0.key, value: $0.value) })
                        }
                        self.original = previous
                        self.draft = previous
                        self.originalTags = previousTags
                        self.tagDraft = previousTags
                    } catch {
                        browser.show(error)
                    }
                }
            }
            AppModel.shared.listings.invalidate(accountID: target.accountID, bucket: target.bucket,
                                                prefix: PathParser.parent(of: target.key.hasSuffix("/") ? target.key : target.key + "/"))
        }
    }

    /// Starts from the object's current headers (keeps encryption — otherwise CopyObject applies the bucket
    /// default) and applies the draft.
    private func options(for draft: Draft, head: S3ObjectHead) -> PutOptions {
        var options = PutOptions(preserving: head)
        func value(_ text: String) -> String? {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            return trimmed.isEmpty ? nil : trimmed
        }
        options.contentType = value(draft.contentType)
        options.cacheControl = value(draft.cacheControl)
        options.contentDisposition = value(draft.contentDisposition)
        options.contentEncoding = value(draft.contentEncoding)
        options.contentLanguage = value(draft.contentLanguage)
        options.expires = value(draft.expires)
        let storageClass = draft.storageClass.trimmingCharacters(in: .whitespaces)
        options.storageClass = !storageClass.isEmpty && (storageClass != "STANDARD" || head.storageClass != "STANDARD")
            ? storageClass : nil
        var metadata: [String: String] = [:]
        for pair in draft.metadata where !pair.key.isEmpty { metadata[pair.key.lowercased()] = pair.value }
        options.userMetadata = metadata
        return options
    }
}

/// Versions of one key for the inspector's Versions tab.
@MainActor @Observable
final class VersionHistoryModel {
    let target: ObjectInspectorModel.Target
    private(set) var versions: [S3ObjectVersion] = []
    private(set) var error: AppError?
    private(set) var isLoading = false

    init(target: ObjectInspectorModel.Target) { self.target = target }

    func load() async {
        guard let session = AppModel.shared.session(target.accountID), let connection = try? session.connection() else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            var all: [S3ObjectVersion] = []
            var keyMarker: String?, versionMarker: String?
            repeat {
                let page = try await connection.client.listObjectVersions(bucket: target.bucket, prefix: target.key, delimiter: nil,
                                                                          keyMarker: keyMarker, versionIDMarker: versionMarker)
                all += page.entries.filter { $0.key == target.key }
                keyMarker = page.nextKeyMarker
                versionMarker = page.nextVersionIDMarker
                if !page.isTruncated || page.entries.last.map({ $0.key > target.key }) == true { break }
            } while keyMarker != nil
            versions = all
            error = nil
        } catch {
            self.error = connection.appError(error)
        }
    }
}
