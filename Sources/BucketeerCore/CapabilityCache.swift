import Foundation

/// Optional S3 features a server may not implement.
public enum S3Feature: String, Sendable, Hashable, CaseIterable, Codable {
    case versioning
    case lifecycle
    case encryption
    case tagging
    case objectLock
    case multipartListing
}

/// Remembers, per bucket and feature, that the server answered “not implemented”
/// (`NotImplemented`, `MethodNotAllowed`, HTTP 501), so the UI can show e.g. “Lifecycle Isn't Available”
/// instead of retrying and failing again (UX spec 13.3).
///
/// - Persistence: with a `fileURL` the entries survive relaunches (JSON). Without one the cache is in-memory.
/// - Expiry: entries older than `maximumAge` (default 7 days) are ignored and dropped — servers get updated.
/// - Account-level operations use the bucket `""` (`CapabilityCache.accountScope`).
/// - `AccessDenied` is never recorded here: permissions change more often than server capabilities.
public actor CapabilityCache {
    /// Bucket name used for account-level (non-bucket) operations.
    public static let accountScope = ""
    public static let defaultMaximumAge: TimeInterval = 7 * 24 * 60 * 60

    /// One remembered limitation.
    public struct Limitation: Codable, Sendable, Hashable {
        public var bucket: String
        public var feature: S3Feature
        public var detectedAt: Date
        /// Raw server answer (`NotImplemented`, HTTP 501…) for `Show Details`.
        public var details: String?

        public init(bucket: String, feature: S3Feature, detectedAt: Date, details: String? = nil) {
            self.bucket = bucket
            self.feature = feature
            self.detectedAt = detectedAt
            self.details = details
        }
    }

    private struct Key: Hashable {
        var bucket: String
        var feature: S3Feature
    }

    private struct StoredFile: Codable {
        var version: Int
        var limitations: [Limitation]
    }

    public let fileURL: URL?
    public let maximumAge: TimeInterval
    private let now: @Sendable () -> Date
    private var entries: [Key: Limitation] = [:]

    /// - Parameters:
    ///   - fileURL: JSON file to load from and save to (nil = memory only).
    ///   - maximumAge: entries older than this are treated as unknown again.
    ///   - now: clock (tests).
    public init(fileURL: URL? = nil, maximumAge: TimeInterval = CapabilityCache.defaultMaximumAge,
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.fileURL = fileURL
        self.maximumAge = maximumAge
        self.now = now
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let file = try? JSONDecoder.capabilityCache.decode(StoredFile.self, from: data) {
            let current = now()
            for limitation in file.limitations where current.timeIntervalSince(limitation.detectedAt) < maximumAge {
                entries[Key(bucket: limitation.bucket, feature: limitation.feature)] = limitation
            }
        }
    }

    public func isUnsupported(_ feature: S3Feature, bucket: String) -> Bool {
        limitation(feature, bucket: bucket) != nil
    }

    /// The remembered limitation, if any and not expired.
    public func limitation(_ feature: S3Feature, bucket: String) -> Limitation? {
        let key = Key(bucket: bucket, feature: feature)
        guard let entry = entries[key] else { return nil }
        if now().timeIntervalSince(entry.detectedAt) >= maximumAge {
            entries[key] = nil
            persist()
            return nil
        }
        return entry
    }

    /// When the limitation was detected (“Detected 3 Dec”), nil when not known / expired.
    public func detectionDate(_ feature: S3Feature, bucket: String) -> Date? {
        limitation(feature, bucket: bucket)?.detectedAt
    }

    public func markUnsupported(_ feature: S3Feature, bucket: String, details: String? = nil) {
        entries[Key(bucket: bucket, feature: feature)] = Limitation(bucket: bucket, feature: feature,
                                                                    detectedAt: now(), details: details)
        persist()
    }

    /// Records `error` if it means the feature isn't implemented. Returns true when it did.
    @discardableResult
    public func record(_ error: any Error, feature: S3Feature, bucket: String) -> Bool {
        guard let error = error as? S3ServiceError, error.isNotImplemented else { return false }
        markUnsupported(feature, bucket: bucket, details: error.description)
        return true
    }

    /// Features known to be unsupported for a bucket.
    public func unsupportedFeatures(bucket: String) -> Set<S3Feature> {
        Set(S3Feature.allCases.filter { isUnsupported($0, bucket: bucket) })
    }

    /// All current (non-expired) limitations.
    public func allLimitations() -> [Limitation] {
        let current = now()
        return entries.values.filter { current.timeIntervalSince($0.detectedAt) < maximumAge }
            .sorted { ($0.bucket, $0.feature.rawValue) < ($1.bucket, $1.feature.rawValue) }
    }

    /// `Check Again` for one feature.
    public func reset(_ feature: S3Feature, bucket: String) {
        entries[Key(bucket: bucket, feature: feature)] = nil
        persist()
    }

    public func reset(bucket: String) {
        entries = entries.filter { $0.key.bucket != bucket }
        persist()
    }

    /// `Forget discovered server limitations`, endpoint change.
    public func reset() {
        entries.removeAll()
        persist()
    }

    /// Runs an operation; a “not implemented” failure is remembered and rethrown.
    public nonisolated func run<T: Sendable>(_ feature: S3Feature, bucket: String,
                                             _ operation: @Sendable () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch {
            await record(error, feature: feature, bucket: bucket)
            throw error
        }
    }

    private func persist() {
        guard let fileURL else { return }
        let file = StoredFile(version: 1, limitations: Array(entries.values))
        do {
            if file.limitations.isEmpty {
                try? FileManager.default.removeItem(at: fileURL)
                return
            }
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder.capabilityCache.encode(file).write(to: fileURL, options: .atomic)
        } catch {
            // A cache that can't be written only costs a repeated probe request.
        }
    }
}

private extension JSONEncoder {
    static var capabilityCache: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }
}

private extension JSONDecoder {
    static var capabilityCache: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
