import BucketeerCore
import Foundation

// MARK: - Configuration

/// Limits used to warn before large operations (spec 5.7). `nil` in the engine configuration disables the warning.
public struct LargeOperationThreshold: Sendable, Codable, Equatable {
    public var objects: Int
    public var bytes: Int64

    public init(objects: Int = 10_000, bytes: Int64 = 100 * 1_000_000_000) {
        self.objects = objects
        self.bytes = bytes
    }

    public static let `default` = LargeOperationThreshold()

    func isExceeded(by estimate: LargeOperationEstimate) -> Bool {
        estimate.objects > objects || estimate.totalBytes > bytes
    }
}

/// What to do when the destination of an upload, download or copy already exists.
public enum ConflictPolicy: String, Sendable, Codable, CaseIterable {
    case ask, replace, skip, keepBoth
}

/// Engine settings (Settings ▸ Transfers). Can be changed at runtime with `TransferEngine.updateConfiguration`.
public struct TransferConfiguration: Sendable, Equatable {
    /// Files transferred at the same time across all jobs (1–16).
    public var maxConcurrentFiles: Int = 4
    /// Parts of one large file transferred at the same time (1–16).
    public var maxConcurrentParts: Int = 4
    /// Files at or above this size use multipart upload.
    public var multipartThreshold: Int64 = 16 * 1024 * 1024
    /// Part size; `nil` = automatic (8 MiB, grown to fit 10,000 parts).
    public var partSize: Int64?
    /// Server-side copies above this size use UploadPartCopy (S3 limit for CopyObject: 5 GiB).
    public var multipartCopyThreshold: Int64 = 5 * 1024 * 1024 * 1024
    /// Part size for multipart copies (no data passes through the Mac, so parts are large).
    public var copyPartSize: Int64 = 512 * 1024 * 1024
    /// Automatic retries per request for transient errors.
    public var maxRetries: Int = 3
    /// First retry delay; doubles with every attempt (with jitter).
    public var retryBaseDelay: TimeInterval = 0.5
    /// Bytes per second, `nil` = unlimited.
    public var uploadSpeedLimit: Int64?
    public var downloadSpeedLimit: Int64?
    /// Verify MD5/ETag and sizes after transfers.
    public var verifyChecksums: Bool = true
    public var conflictPolicy: ConflictPolicy = .ask
    /// `nil` disables the large-operation confirmation.
    public var largeOperationThreshold: LargeOperationThreshold? = .default
    /// How long finished jobs stay in the history; `nil` = until removed manually.
    public var historyRetention: TimeInterval? = 24 * 60 * 60
    /// Guess `Content-Type` from the file extension when the job doesn't set one.
    public var guessContentType: Bool = true
    /// Skip `.DS_Store` files when uploading folders.
    public var skipDSStore: Bool = true
    /// Start new jobs immediately (otherwise they stay queued until `resume`).
    public var autoStartNewJobs: Bool = true
    /// Where “open” downloads are cached. `nil` = `<temporary>/BucketeerCache`.
    public var cacheDirectory: URL?
    /// Scratch space for part chunks. `nil` = `<temporary>/BucketeerTransfer`.
    public var temporaryDirectory: URL?

    public init() {}

    var effectiveCacheDirectory: URL {
        cacheDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("BucketeerCache", isDirectory: true)
    }

    var effectiveTemporaryDirectory: URL {
        temporaryDirectory ?? FileManager.default.temporaryDirectory.appendingPathComponent("BucketeerTransfer", isDirectory: true)
    }
}

// MARK: - Local locations (sandbox)

/// A local file or folder, persisted in the journal. `bookmark` is opaque to the engine
/// (typically a security-scoped bookmark created by the app) and handed back to the resolver.
public struct LocalLocation: Sendable, Codable, Hashable {
    public var path: String
    public var bookmark: Data?

    public init(path: String, bookmark: Data? = nil) {
        self.path = path
        self.bookmark = bookmark
    }

    public init(url: URL, bookmark: Data? = nil) {
        self.init(path: url.path(percentEncoded: false), bookmark: bookmark)
    }

    public var url: URL { URL(fileURLWithPath: path) }
}

/// Access to a resolved location. `release` is called when the engine no longer needs it
/// (e.g. `stopAccessingSecurityScopedResource`).
public struct LocalAccessGrant: Sendable {
    public var url: URL
    public var release: @Sendable () -> Void

    public init(url: URL, release: @escaping @Sendable () -> Void = {}) {
        self.url = url
        self.release = release
    }
}

public enum LocalAccessPurpose: String, Sendable {
    case readSource, writeDestination
}

// MARK: - Job specifications

/// An object or a whole prefix in a bucket.
public struct RemoteEntry: Sendable, Codable, Hashable {
    public var key: String
    public var versionID: String?
    /// True for “folders”: everything under `key` (which should end with `/`; empty = whole bucket).
    public var isPrefix: Bool

    public init(key: String, versionID: String? = nil, isPrefix: Bool = false) {
        self.key = key
        self.versionID = versionID
        self.isPrefix = isPrefix
    }

    public static func object(_ key: String, versionID: String? = nil) -> RemoteEntry {
        RemoteEntry(key: key, versionID: versionID)
    }

    public static func prefix(_ prefix: String) -> RemoteEntry {
        RemoteEntry(key: prefix, isPrefix: true)
    }
}

/// Codable mirror of `ServerSideEncryption`.
public enum UploadEncryption: Sendable, Codable, Hashable {
    case s3
    case kms(keyID: String?, bucketKey: Bool)

    public var serverSideEncryption: ServerSideEncryption {
        switch self {
        case .s3: .s3
        case .kms(let keyID, let bucketKey): .kms(keyID: keyID, bucketKey: bucketKey)
        }
    }

    public init(_ value: ServerSideEncryption) {
        switch value {
        case .s3: self = .s3
        case .kms(let keyID, let bucketKey): self = .kms(keyID: keyID, bucketKey: bucketKey)
        }
    }
}

/// Per-job upload options (spec 6.7). `nil` values mean “bucket default” (no header sent).
public struct UploadOptions: Sendable, Codable, Hashable {
    public var storageClass: String?
    public var encryption: UploadEncryption?
    /// Fixed content type for every file; `nil` = guess from extension (if enabled).
    public var contentType: String?
    public var userMetadata: [String: String]

    public init(storageClass: String? = nil, encryption: UploadEncryption? = nil, contentType: String? = nil,
                userMetadata: [String: String] = [:]) {
        self.storageClass = storageClass
        self.encryption = encryption
        self.contentType = contentType
        self.userMetadata = userMetadata
    }
}

public struct UploadSpec: Sendable, Codable, Hashable {
    /// Files and folders; folders upload as `prefix + folderName + "/" + relative path`.
    public var sources: [LocalLocation]
    public var bucket: String
    /// Destination prefix (`""` = bucket root; otherwise should end with `/`).
    public var prefix: String
    public var options: UploadOptions
}

public struct DownloadSpec: Sendable, Codable, Hashable {
    public var bucket: String
    public var entries: [RemoteEntry]
    public var destination: LocalLocation
    /// Downloads to the open-cache keep a sidecar ETag and always replace.
    public var isCache: Bool
}

/// One source → destination mapping of a copy/move.
public struct CopyEntry: Sendable, Codable, Hashable {
    public var source: RemoteEntry
    /// Full destination key for an object; destination prefix for a prefix source (contents are re-rooted).
    public var destination: String

    public init(source: RemoteEntry, destination: String) {
        self.source = source
        self.destination = destination
    }

    /// Copies `source` into `prefix`, keeping its name (`a/b.txt` → `prefix + "b.txt"`, `a/dir/` → `prefix + "dir/"`).
    public static func into(prefix: String, source: RemoteEntry) -> CopyEntry {
        CopyEntry(source: source, destination: prefix + RemotePaths.lastComponent(of: source.key, keepTrailingSlash: true))
    }
}

public struct CopySpec: Sendable, Codable, Hashable {
    public var sourceBucket: String
    public var destinationBucket: String
    public var entries: [CopyEntry]
    /// Move = copy, then delete the sources that were copied.
    public var isMove: Bool
}

public struct DeleteSpec: Sendable, Codable, Hashable {
    public var bucket: String
    public var entries: [RemoteEntry]
    /// For prefixes: delete every version and delete marker (permanent), not just the current objects.
    public var allVersions: Bool
}

public enum TransferJobSpec: Sendable, Codable, Hashable {
    case upload(UploadSpec)
    case download(DownloadSpec)
    case copy(CopySpec)
    case delete(DeleteSpec)
}

public enum TransferJobKind: String, Sendable, Codable {
    case upload, download, copy, move, delete, open
}

// MARK: - States

public enum TransferJobState: String, Sendable, Codable {
    case queued
    /// Listing / counting items.
    case preparing
    case running
    case paused
    /// Was unfinished when the engine stopped; waits for `resume`.
    case interrupted
    /// A local source or destination can't be accessed (Grant Access / Choose Another Folder).
    case needsAccess
    /// Obtaining credentials failed; all jobs of the account wait (Sign In Again / Retry).
    case needsSignIn
    case failed
    /// Finished; may still contain failed items (`TransferJobSnapshot.failedItems`).
    case completed
    case cancelled

    public var isFinished: Bool { self == .completed || self == .failed || self == .cancelled }
    public var isActive: Bool { self == .preparing || self == .running }
}

public enum TransferItemState: String, Sendable, Codable {
    case queued, running, completed, skipped, failed, cancelled
    case needsAccess
    /// The local file changed since the upload started; can't resume (offer Start Over).
    case localFileChanged

    var isDone: Bool { [.completed, .skipped, .failed, .cancelled, .localFileChanged].contains(self) }
}

/// Why a job is paused or waiting, for the row's status line.
public enum TransferPauseReason: String, Sendable, Codable {
    case user
    /// The server rejected the job's encryption / storage-class settings (spec 6.7).
    case encryptionRejected
}

/// A persisted error for “Show Details”.
public struct TransferErrorInfo: Sendable, Codable, Hashable {
    public var message: String
    public var operation: String?
    public var statusCode: Int?
    public var code: String?
    public var requestID: String?
    public var rawBody: String?

    public init(message: String, operation: String? = nil, statusCode: Int? = nil, code: String? = nil,
                requestID: String? = nil, rawBody: String? = nil) {
        self.message = message
        self.operation = operation
        self.statusCode = statusCode
        self.code = code
        self.requestID = requestID
        self.rawBody = rawBody
    }

    public init(_ error: any Error) {
        if let service = error as? S3ServiceError {
            self.init(message: service.message.isEmpty ? service.code : service.message, operation: service.operation,
                      statusCode: service.statusCode, code: service.code, requestID: service.requestID, rawBody: service.rawBody)
        } else if let transfer = error as? TransferError {
            self.init(message: transfer.description, code: transfer.code)
        } else if let client = error as? S3ClientError {
            switch client {
            case .invalidResponse(let text): self.init(message: text, code: "InvalidResponse")
            case .transport(let text): self.init(message: text, code: "Transport")
            case .network(_, let text): self.init(message: text, code: "Transport")
            }
        } else {
            self.init(message: (error as NSError).localizedDescription)
        }
    }

    /// The server error, when the failure came from S3.
    public var serviceError: S3ServiceError? {
        guard let statusCode, let code else { return nil }
        return S3ServiceError.make(operation: operation ?? "", statusCode: statusCode, code: code, message: message,
                              requestID: requestID, rawBody: rawBody ?? "")
    }
}

/// Engine-specific failures.
public enum TransferError: Error, Sendable, Equatable, CustomStringConvertible {
    case checksumMismatch(expected: String, actual: String)
    case sizeMismatch(expected: Int64, actual: Int64)
    case localFileChanged
    case localFileMissing(String)
    case noAccess(String)
    case objectTooLarge(Int64)
    case invalidKey(String)
    case stopped
    case missingETag
    /// The remote object changed while a download was being resumed.
    case sourceChanged

    public var description: String {
        switch self {
        case .checksumMismatch(let expected, let actual): "Checksum mismatch (expected \(expected), got \(actual))"
        case .sizeMismatch(let expected, let actual): "Size mismatch (expected \(expected) bytes, got \(actual))"
        case .localFileChanged: "The local file changed since the transfer started"
        case .localFileMissing(let path): "The file “\(path)” no longer exists"
        case .noAccess(let path): "Bucketeer can’t access “\(path)”"
        case .objectTooLarge(let size): "The file is too large for S3 (\(size) bytes)"
        case .invalidKey(let key): "“\(key)” can’t be used as a file name"
        case .stopped: "Stopped"
        case .missingETag: "The server didn’t return an ETag"
        case .sourceChanged: "The object changed on the server"
        }
    }

    var code: String {
        switch self {
        case .checksumMismatch: "ChecksumMismatch"
        case .sizeMismatch: "SizeMismatch"
        case .localFileChanged: "LocalFileChanged"
        case .localFileMissing: "LocalFileMissing"
        case .noAccess: "NoAccess"
        case .objectTooLarge: "ObjectTooLarge"
        case .invalidKey: "InvalidKey"
        case .stopped: "Stopped"
        case .missingETag: "MissingETag"
        case .sourceChanged: "SourceChanged"
        }
    }
}

// MARK: - Items (persisted)

/// A completed part of a multipart upload or copy.
public struct TransferPartRecord: Sendable, Codable, Hashable {
    public var number: Int
    public var eTag: String
    public var size: Int64
}

public struct MultipartRecord: Sendable, Codable, Hashable {
    public var uploadID: String
    public var partSize: Int64
    public var parts: [TransferPartRecord]
}

/// One file/object of a job. Stored in the journal.
public struct TransferItem: Sendable, Codable, Hashable, Identifiable {
    public var id: UUID
    public var state: TransferItemState
    /// Relative path or key shown in the UI.
    public var displayName: String
    /// Remote source (download, copy, delete).
    public var sourceKey: String?
    public var sourceVersionID: String?
    /// Remote destination (upload, copy). Updated by “Keep Both”.
    public var destinationKey: String?
    /// Upload: index into `UploadSpec.sources`.
    public var sourceRootIndex: Int?
    /// Upload: path relative to the source folder (`nil` when the source itself is the file).
    /// Download: path relative to the destination folder. Updated by “Keep Both”.
    public var localRelativePath: String?
    public var totalBytes: Int64
    public var transferredBytes: Int64
    /// Source ETag (download/copy), used for `If-Match` when resuming.
    public var eTag: String?
    public var storageClass: String?
    /// Upload: local file size and modification date when the upload started.
    public var localFileSize: Int64?
    public var localModificationDate: Date?
    public var multipart: MultipartRecord?
    /// Download: the `.part` file (relative to the destination folder).
    public var partialRelativePath: String?
    /// Conflict check done (don't ask again when resuming).
    public var conflictResolved: Bool
    /// Move: copied, source not deleted yet.
    public var sourceDeletePending: Bool
    public var isFolderMarker: Bool
    public var error: TransferErrorInfo?
    /// E.g. “Restarted — the unfinished upload was removed on the server”.
    public var note: String?

    init(displayName: String, totalBytes: Int64) {
        id = UUID()
        state = .queued
        self.displayName = displayName
        self.totalBytes = totalBytes
        transferredBytes = 0
        conflictResolved = false
        sourceDeletePending = false
        isFolderMarker = false
    }
}

// MARK: - Conflicts

public struct TransferConflict: Sendable {
    public var jobID: UUID
    public var jobKind: TransferJobKind
    /// Name of the existing item (last path component).
    public var name: String
    /// Folder or prefix that contains it (`bucket/prefix` or a local path).
    public var container: String
    /// True for objects in a bucket, false for local files.
    public var isRemote: Bool
    /// Other conflicts of this job waiting for an answer (for “Apply to all (N conflicts)”).
    public var pendingConflicts: Int
}

public enum ConflictResolution: String, Sendable, Codable {
    case replace, skip, keepBoth, stop
}

public struct ConflictDecision: Sendable {
    public var resolution: ConflictResolution
    public var applyToAll: Bool

    public init(_ resolution: ConflictResolution, applyToAll: Bool = false) {
        self.resolution = resolution
        self.applyToAll = applyToAll
    }
}

// MARK: - Large operations

public struct LargeOperationEstimate: Sendable, Equatable, Codable {
    public var objects: Int
    public var totalBytes: Int64
    public var listRequests: Int
    public var transferRequests: Int
    public var copyRequests: Int
    public var deleteRequests: Int
    /// False while listing is still running (“at least …”).
    public var isComplete: Bool

    public init(objects: Int = 0, totalBytes: Int64 = 0, listRequests: Int = 0, transferRequests: Int = 0,
                copyRequests: Int = 0, deleteRequests: Int = 0, isComplete: Bool = false) {
        self.objects = objects
        self.totalBytes = totalBytes
        self.listRequests = listRequests
        self.transferRequests = transferRequests
        self.copyRequests = copyRequests
        self.deleteRequests = deleteRequests
        self.isComplete = isComplete
    }

    public var estimatedRequests: Int { listRequests + transferRequests + copyRequests + deleteRequests }
}

/// Passed to the confirmation callback. `updates` keeps delivering larger estimates while listing continues
/// and finishes once counting is complete.
public struct LargeOperationPrompt: Sendable {
    public var jobID: UUID
    public var kind: TransferJobKind
    public var title: String
    public var estimate: LargeOperationEstimate
    public var updates: AsyncStream<LargeOperationEstimate>
}

// MARK: - Snapshots

public struct TransferItemSnapshot: Sendable, Identifiable, Hashable {
    public var id: UUID { item.id }
    public var item: TransferItem
    /// Multipart: parts done / total.
    public var completedParts: Int?
    public var totalParts: Int?
}

public struct TransferJobSnapshot: Sendable, Identifiable {
    public var id: UUID
    public var kind: TransferJobKind
    public var accountID: String
    public var title: String
    public var spec: TransferJobSpec
    public var state: TransferJobState
    public var pauseReason: TransferPauseReason?
    public var createdAt: Date
    public var finishedAt: Date?
    public var totalBytes: Int64
    public var transferredBytes: Int64
    public var totalItems: Int
    public var completedItems: Int
    public var skippedItems: Int
    public var failedItems: Int
    public var itemsNeedingAccess: Int
    public var itemsWithChangedLocalFile: Int
    /// Bytes per second (moving average).
    public var speed: Double
    /// Seconds remaining, when known.
    public var estimatedTimeRemaining: TimeInterval?
    public var error: TransferErrorInfo?
    /// The original error (only in memory; e.g. the credentials error for `needsSignIn`).
    public var underlyingError: (any Error)?
    /// A conflict question is waiting for the user.
    public var isAwaitingDecision: Bool
    /// Listing found this many items so far (state `preparing`).
    public var preparedItems: Int
    public var note: String?

    public var fractionCompleted: Double {
        if totalBytes > 0 { return min(1, Double(transferredBytes) / Double(totalBytes)) }
        guard totalItems > 0 else { return state == .completed ? 1 : 0 }
        return Double(completedItems + skippedItems + failedItems) / Double(totalItems)
    }

    public var hasErrors: Bool { failedItems > 0 || error != nil }
}

public struct TransferSnapshot: Sendable {
    public var jobs: [TransferJobSnapshot]
    public var activeJobs: Int
    public var interruptedJobs: Int
    public var jobsNeedingAttention: Int
    public var totalBytes: Int64
    public var transferredBytes: Int64
    public var speed: Double
    public var failedJobs: Int

    /// Aggregate progress of active jobs for the toolbar ring.
    public var fractionCompleted: Double {
        totalBytes > 0 ? min(1, Double(transferredBytes) / Double(totalBytes)) : 0
    }

    public static let empty = TransferSnapshot(jobs: [], activeJobs: 0, interruptedJobs: 0, jobsNeedingAttention: 0,
                                               totalBytes: 0, transferredBytes: 0, speed: 0, failedJobs: 0)
}

// MARK: - Path helpers

public enum RemotePaths {
    /// `a/b/c.txt` → `c.txt`; `a/b/` → `b/` (with `keepTrailingSlash`) or `b`.
    public static func lastComponent(of key: String, keepTrailingSlash: Bool = false) -> String {
        let trailing = key.hasSuffix("/")
        let trimmed = trailing ? String(key.dropLast()) : key
        let name = trimmed.split(separator: "/", omittingEmptySubsequences: false).last.map(String.init) ?? trimmed
        return trailing && keepTrailingSlash ? name + "/" : name
    }

    /// The folder part of a key (`a/b/c.txt` → `a/b/`).
    public static func parent(of key: String) -> String {
        let trimmed = key.hasSuffix("/") ? String(key.dropLast()) : key
        guard let index = trimmed.lastIndex(of: "/") else { return "" }
        return String(trimmed[...index])
    }

    /// “name 2.ext”, “name 3.ext”… (Finder style). `n` starts at 2.
    public static func numbered(_ name: String, _ n: Int) -> String {
        let isFolder = name.hasSuffix("/")
        let base = isFolder ? String(name.dropLast()) : name
        let ext = isFolder ? "" : (base as NSString).pathExtension
        let stem = (base as NSString).deletingPathExtension
        let renamed = ext.isEmpty || stem.isEmpty ? "\(base) \(n)" : "\(stem) \(n).\(ext)"
        return renamed + (isFolder ? "/" : "")
    }

    /// Converts a key-relative path into safe local path components (drops `.`, `..` and empty parts).
    static func safeLocalComponents(_ relative: String) -> [String] {
        relative.split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
            .filter { $0 != "." && $0 != ".." }
            .map { $0.replacingOccurrences(of: ":", with: "-") }
    }
}
