import AppKit
import BucketeerCore
import BucketeerTransfer
import Foundation

/// An object (optionally one version) to download.
struct DownloadRequest: Sendable, Hashable {
    var accountID: UUID
    var bucket: String
    var key: String
    var versionID: String?
    /// For “Download This Version”: `name (2026-12-02 19.40).ext`.
    var fileNameOverride: String?
    var size: Int64?
}

/// Where a download goes.
enum DownloadDestination: Sendable, Hashable {
    /// “Save downloads to” from Settings ▸ Transfers (Downloads or a remembered folder).
    case settingsDefault
    /// A folder the user just picked (Download To…, file promise destination).
    case folder(URL)
}

/// Upload settings chosen in “Upload with Options…” or account / bucket defaults (spec 6.7).
struct UploadOptions: Sendable, Hashable, Codable {
    /// nil = bucket default (no header sent).
    var storageClass: String?
    var encryption: EncryptionChoice = .bucketDefault
    var kmsKeyID: String = ""
    var useBucketKey = false

    enum EncryptionChoice: String, Sendable, Hashable, Codable, CaseIterable {
        case bucketDefault, sseS3, sseKMS
    }

    var serverSideEncryption: ServerSideEncryption? {
        switch encryption {
        case .bucketDefault: nil
        case .sseS3: .s3
        case .sseKMS: .kms(keyID: kmsKeyID.isEmpty ? nil : kmsKeyID, bucketKey: useBucketKey)
        }
    }

    /// The engine's form of the options.
    var engineOptions: BucketeerTransfer.UploadOptions {
        let encryption: UploadEncryption? = switch self.encryption {
        case .bucketDefault: nil
        case .sseS3: .s3
        case .sseKMS: .kms(keyID: kmsKeyID.isEmpty ? nil : kmsKeyID, bucketKey: useBucketKey)
        }
        return BucketeerTransfer.UploadOptions(storageClass: storageClass?.isEmpty == true ? nil : storageClass,
                                               encryption: encryption)
    }

    init(storageClass: String? = nil, encryption: EncryptionChoice = .bucketDefault, kmsKeyID: String = "", useBucketKey: Bool = false) {
        self.storageClass = storageClass
        self.encryption = encryption
        self.kmsKeyID = kmsKeyID
        self.useBucketKey = useBucketKey
    }

    /// Back from the engine's form (“Change Options…” on a paused job).
    init(_ engine: BucketeerTransfer.UploadOptions) {
        storageClass = engine.storageClass
        switch engine.encryption {
        case nil: encryption = .bucketDefault
        case .s3: encryption = .sseS3
        case .kms(let keyID, let bucketKey):
            encryption = .sseKMS
            kmsKeyID = keyID ?? ""
            useBucketKey = bucketKey
        }
    }

    /// One line for the job details (“SSE-KMS · alias/prod-assets”).
    var summary: String? {
        var parts: [String] = []
        if let storageClass, !storageClass.isEmpty { parts.append(S3StorageClass.displayName(storageClass)) }
        switch encryption {
        case .bucketDefault: break
        case .sseS3: parts.append("SSE-S3")
        case .sseKMS: parts.append(kmsKeyID.isEmpty ? "SSE-KMS" : "SSE-KMS · \(kmsKeyID)")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}

/// Aggregate state for the toolbar Transfers button.
struct TransferSummary: Equatable, Sendable {
    var activeCount = 0
    /// 0…1, nil when nothing is running.
    var fractionCompleted: Double?
    var failedCount = 0
    var interruptedCount = 0
    var speed: Double = 0
}

/// Recursive / large server-side work that runs as a background job (spec 5.1, 5.2, 6.2).
enum BackgroundJob: Sendable {
    /// Objects (keys) and folders (prefixes) of one bucket.
    case delete(accountID: UUID, bucket: String, keys: [String], prefixes: [String])
    /// Copy or move keys and prefixes into `destination` (keeping their names).
    case copy(accountID: UUID, sourceBucket: String, keys: [String], prefixes: [String], destination: Location, move: Bool)
    /// Renames a folder (`from`/`to` end with `/`) or a single large object.
    case rename(accountID: UUID, bucket: String, from: String, to: String)
}

/// The seam between the UI and the transfer engine.
///
/// Everything long-running goes through here so it appears in the Transfers popover/window:
/// uploads, downloads, double-click “download to cache and open”, recursive copy/move/rename/delete.
@MainActor
protocol TransferService: AnyObject {
    var summary: TransferSummary { get }

    @discardableResult
    func upload(files: [URL], to destination: Location, options: UploadOptions?) async -> UUID?
    /// Objects and folders (prefixes ending with `/`) of one bucket.
    @discardableResult
    func download(accountID: UUID, bucket: String, keys: [String], prefixes: [String], to destination: DownloadDestination) async throws -> UUID?
    /// “Download This Version”: saved as `request.fileNameOverride`.
    func downloadVersion(_ request: DownloadRequest, to destination: DownloadDestination) async throws
    /// Double-click: download into the app's cache (read-only copy) and open in the default app.
    func downloadAndOpen(_ item: DownloadRequest) async throws
    /// Starts a background job. `preconfirmed`: the user already saw the large-operation sheet for it.
    @discardableResult
    func run(_ job: BackgroundJob, preconfirmed: Bool) async throws -> UUID
    /// Waits until a job stops running (finished, paused, failed…); nil if it was removed.
    func waitUntilSettled(_ id: UUID) async -> TransferJobSnapshot?
    func pauseAll()
    func resumeAll()
}
